module NdMgr.Simulation.Planner
  ( Cursor, newCursor, cursorPhase, cursorContext, cursorDone, advance, Trace(..) ) where
import Control.Monad (unless)
import Data.Aeson (Value, object, toJSON, FromJSON, ToJSON, withObject, (.:))
import qualified Data.Aeson as A
import Data.Aeson.Types (parseEither)
import Data.Bifunctor (first)
import qualified Data.IntMap.Strict as IM
import Data.Text (Text)
import qualified Data.Text as T
import Data.Time (UTCTime(..), Day(..), addUTCTime)
import qualified Data.UUID as U
import Data.Word (Word32)
import NdMgr.Workflow.Machines (Machine)
import NdMgr.Workflow.Types
import WfOrch.Compile (CompiledMachine(..))
import qualified WfOrch.Graph.Def as G
import WfOrch.Core.Name (stateNameText)
import WfOrch.Core.Ref (stateRefWord32)
import qualified WfOrch.Runtime.Model.Instance as I
import qualified WfOrch.Runtime.Model.Snapshot as S
import qualified WfOrch.Runtime.Model.Signal as Q
import WfOrch.Runtime.Engine.Step (StepInput(..), StepPlan(..), planStep)
import WfOrch.Runtime.Registry (machineKeyOf)
import WfOrch.Store.Postgres.Bootstrap (initialLeaf)
import qualified WfOrch.Store.Class as Store

-- Pure planner harness, NOT an implementation of the durable Store contract.
-- No wall clock, network, database, forked thread, or random UUID is involved.
data Cursor = Cursor Machine I.InstanceRw S.SnapshotRw Word32

data Trace = Trace
  { fromPhase :: Text, toPhase :: Text, inputSignal :: Signal
  , emitted :: [Command], contextAfter :: Context, plannedOutbox :: [Value]
  } deriving (Eq, Show)
instance ToJSON Trace where
  toJSON t = object ["from" A..= fromPhase t,"to" A..= toPhase t,
    "signal" A..= inputSignal t,"commands" A..= emitted t,
    "context" A..= contextAfter t,"outbox" A..= plannedOutbox t]

baseTime :: UTCTime
baseTime = UTCTime (ModifiedJulianDay 60000) 0

newCursor :: Word32 -> Machine -> Context -> Either Text Cursor
newCursor namespace machine ctx = do
  leaf <- initialLeaf machine.graph
  let inst = U.fromWords namespace 0 0 1
      snap = U.fromWords namespace 0 0 2
      s = S.SnapshotRw 1 snap inst leaf.ref leaf.path (toJSON ctx) Nothing
            (object []) machine.graph.version machine.digest baseTime
      i = I.InstanceRw 1 inst machine.graph.machine machine.graph.version machine.digest
            I.RunningIs leaf.ref leaf.path snap 0 1 Nothing baseTime baseTime
  pure (Cursor machine i s namespace)

cursorPhase :: Cursor -> Either Text Text
cursorPhase (Cursor m _ s _) =
  maybe (Left "snapshot phase absent from compiled graph") (\node -> Right (stateNameText node.name))
    (IM.lookup (fromIntegral (stateRefWord32 s.state)) m.graph.states)

cursorContext :: Cursor -> Either Text Context
cursorContext (Cursor _ _ s _) = decode s.ctx

cursorDone :: Cursor -> Bool
cursorDone (Cursor _ i _ _) = i.status == I.DoneIs

advance :: Cursor -> Signal -> Either Text (Cursor, Trace)
advance old@(Cursor m i s namespace) signal = do
  unless (not (cursorDone old)) (Left "terminal workflow cannot advance")
  let ordinal = i.revision + 1
      n = fromIntegral ordinal
      now = addUTCTime (fromIntegral ordinal) baseTime
      q = Q.SignalRw ordinal (U.fromWords namespace 1 0 n) i.uuid ordinal Q.LeasedSs
            (toJSON signal) Nothing (Just (U.fromWords namespace 2 0 n))
            (Just (U.fromWords namespace 3 0 1)) (Just (addUTCTime 30 now)) 1 now now now
  -- The actual WfOrch engine resolves cases/routes and constructs the outbox.
  plan <- first (T.pack . show) (planStep m (StepInput (machineKeyOf m) i s q))
  let newSnap = plan.snapshot
      newInst = i { I.state = newSnap.state, I.path = newSnap.path,
                    I.snap = newSnap.uuid, I.status = plan.nextStatus,
                    I.revision = ordinal, I.nextSignalOrdinal = ordinal + 1,
                    I.updatedAt = now }
      new = Cursor m newInst newSnap namespace
      payloads = map (\o -> o.payload) plan.outbox
  cmds <- traverse decodeEnvelope payloads
  ctx <- cursorContext new
  unless (cmds == maybe [] pure (pendingCommand ctx)) (Left "outbox/context disagreement")
  a <- cursorPhase old
  b <- cursorPhase new
  pure (new, Trace a b signal cmds ctx payloads)

-- Source-verified WfOrch generic command envelope; do not dispatch based on
-- an invented provider-specific outer kind.
decodeEnvelope :: Value -> Either Text Command
decodeEnvelope = first T.pack . parseEither (withObject "WfOrch command" $ \o -> do
  kind <- o .: "kind"
  unless ((kind :: Text) == "cmd") (fail "unexpected outbox kind")
  o .: "payload")

decode :: FromJSON a => Value -> Either Text a
decode v = case A.fromJSON v of
  A.Error e -> Left (T.pack e)
  A.Success x -> Right x
