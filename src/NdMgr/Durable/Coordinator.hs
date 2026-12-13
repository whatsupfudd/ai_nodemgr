{-# LANGUAGE OverloadedStrings, OverloadedRecordDot, DuplicateRecordFields #-}
module NdMgr.Durable.Coordinator (startRun, coordinate, current, Current(..), decodeEnvelope) where
import Control.Monad (forM_, void)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (throwE)
import Data.Aeson (Value, object, toJSON, withObject, (.:))
import Data.Aeson.Types (parseEither)
import Data.Int (Int64)
import qualified Data.IntMap.Strict as IM
import Data.Text (Text)
import qualified Data.Text as T
import Data.UUID (UUID)
import qualified Data.UUID as U
import qualified Hasql.Pool as P
import NdMgr.Durable.Types
import NdMgr.Durable.DB
import NdMgr.Workflow.Machines
import NdMgr.Workflow.Types
import NdMgr.Simulation.Provider (Scenario(..), World(..), RuntimeStage(..))
import qualified WfOrch.Compile as C
import qualified WfOrch.Graph.Def as G
import WfOrch.Core.Name (stateNameText, machineNameText)
import WfOrch.Core.Version (machineVersionText)
import WfOrch.Core.Digest (specDigestText)
import WfOrch.Runtime.Registry (machineKeyOf, MachineKey(..))
import WfOrch.Runtime.Model.Instance (InstanceStatus(..))
import WfOrch.Store.Postgres.Bootstrap (initialLeaf)
import qualified WfOrch.Store.Postgres.Types as Pg
import WfOrch.Store.Postgres.Transaction (createInstanceTx)

-- Reserved run IDs are stable across API retransmission and worker restart.
startRun :: P.Pool -> DurableOptions -> StartRequest -> IO (Either Text Bool)
startRun pool opts req
  | requestId req == U.nil = pure (Right False)
  | otherwise = transaction pool $ do
      query (requestId req,T.pack (show (requestedScenario req)),requestedAutoStop req,
        fromIntegral (leaseCapacity opts),fromIntegral (turnBudget opts),
        fromIntegral (runSeconds opts),fromIntegral (cleanupSeconds opts)) insertRun
      r <- lockRun (requestId req)
      pure (scenario r == requestedScenario req && autoStop r == requestedAutoStop req)

data Current = Current
  { phase :: Text, revision :: Int64, context :: Context, wfStatus :: Text
  , signalPending :: Bool, failedSignal :: Bool
  } deriving (Eq, Show)

current :: Machine -> UUID -> DB (Maybe Current)
current m iid = do
  row <- query iid instanceView
  traverse (\(st,ref,rev,ctx,n,v,d,pending,failed) -> do
    let k = machineKeyOf m
    ensure (n == machineNameText k.name && v == machineVersionText k.version && d == specDigestText k.digest)
      "instance identity differs from registered release"
    sn <- require "unknown persisted state reference" (IM.lookup (fromIntegral ref) m.graph.states)
    c <- decode ctx
    pure (Current (stateNameText sn.name) rev c st pending failed)) row

-- Create the actual WfOrch instance and enqueue Begin atomically while the run
-- is locked. CT06 tenant/group triggers and managed enqueue remain active.
bootstrap :: UUID -> Machine -> UUID -> UUID -> Context -> DB ()
bootstrap rid m iid sid ctx = do
  leaf <- either throwE pure (initialLeaf m.graph)
  now <- query () nowS
  void (query () setTenant)
  void (query () setGroup)
  let new = Pg.NewInstance iid sid (machineKeyOf m) RunningIs leaf.ref leaf.path
              (toJSON ctx) Nothing (object []) Nothing now
  res <- lift (createInstanceTx new)
  either (throwE . T.pack . show) (\i -> ensure (i==iid) "wrong bootstrap identity") res
  void (enqueue rid iid m "ndmgr/begin" Nothing Begin)

decodeEnvelope :: Value -> Either Text Command
decodeEnvelope val = either (Left . T.pack) Right $ parseEither (withObject "command envelope" $ \o -> do
  kind <- o .: "kind"
  if (kind :: Text) /= "cmd" then fail "unsupported WfOrch envelope" else o .: "payload") val

-- Terminal delivery result and enqueue are coupled in one DB transaction.
-- Treat ANY terminal failed delivery conservatively as an uncertain external
-- outcome. The synthetic provider receipt may exist even if CT04 ACK was lost.
relay :: RunRow -> Machines -> DB ()
relay r ms = do
  rows <- query (allocationId r,runtimeId r) terminalEffects
  forM_ rows $ \(eid,iid,payload,st,result) -> do
    cmd <- either throwE pure (decodeEnvelope payload)
    let m = if iid==allocationId r then allocationMachine ms else runtimeMachine ms
    c <- current m iid >>= require "effect instance missing"
    ensure (pendingCommand (context c)==Just cmd && not (signalPending c) && wfStatus c `elem` ["running","waiting"])
      "terminal effect does not match sole pending command"
    obs <- if st=="done" then require "missing delivered observation" result >>= decode else pure OutcomeUnknown
    sig <- enqueue (runId r) iid m ("ndmgr/outcome/"<>U.toText eid) (Just eid) (Outcome (commandSeq cmd) obs)
    query (eid,runId r,sig) recordRelay

-- A stop command is issued only after closing the domain admission gate and
-- observing zero live leases. The run lock serializes all admission operations.
stopAt :: RunRow -> Machine -> UUID -> Current -> DB ()
stopAt r m iid c = do
  actual <- lockRun (runId r)
  ensure (not (gateOpen actual) && stopRequested actual) "drain gate still open"
  void (enqueue (runId r) iid m ("ndmgr/stop/"<>T.pack (show (revision c))) Nothing Stop)

idle :: Current -> Bool
idle c = not (signalPending c) && pendingCommand (context c)==Nothing
bad :: Current -> Bool
bad c = failedSignal c || wfStatus c `notElem` ["running","waiting","done"]
terminal :: Current -> Bool
terminal c = wfStatus c=="done"

-- One short transaction per coordinator pass. A pair of scoped worker ticks
-- follows it outside the transaction. Multiple processes may race safely:
-- run-row lock serializes domain decisions, WfOrch leases fence the workers.
coordinate :: P.Pool -> DurableOptions -> Machines -> UUID -> IO (Either Text [UUID])
coordinate pool opts ms rid = transaction pool $ do
  r0 <- lockRun rid
  if status r0 /= "active" then pure [] else do
    now <- query () nowS
    if now >= deadline r0 && not (stopRequested r0) then void (query rid closeGate) else pure ()
    query (rid,fromIntegral (pollMs opts)) schedule
    r <- lockRun rid
    a0 <- current am (allocationId r)
    b0 <- current rm (runtimeId r)
    let block why = query (rid,"blocked",Just why) setState >> pure []
        complete = query (rid,"complete",Nothing) setState >> pure []
        ticks = pure ([allocationId r | a0/=Nothing] <> [runtimeId r | b0/=Nothing])
        count = sum (map revision ([c | Just c <- [a0,b0]]))
        cleared = liveNode (world r)==Nothing && runtimeStage (world r)==NoRuntime
    if maybe False terminal a0 && maybe True terminal b0
      then if cleared then complete else block "terminal workflows with unresolved simulated infrastructure"
      else if any bad [c | Just c <- [a0,b0]] then block "workflow failed/rejected signal; inspect history"
      else if now >= cleanupDeadline r then block "cleanup deadline exhausted; responsibility unresolved"
      else if count >= fromIntegral (maxTurns r) then block "turn budget exhausted; responsibility unresolved"
      else do
        relay r ms
        -- Relays may have inserted an input; reload current pending flags.
        a <- current am (allocationId r)
        b <- current rm (runtimeId r)
        nleases <- query rid activeLeases
        case (a,b) of
          (Nothing,Nothing) | stopRequested r -> complete
          (Nothing,Nothing) -> do
            bootstrap rid am (allocationId r) (allocationSnapshot r) (initialContext Nothing)
            pure [allocationId r]
          (Just ac,Nothing) | phase ac=="AAllocated" && idle ac ->
            if stopRequested r || scenario r==CancelBeforeRuntime then do
              void (query rid closeGate)
              stopAt r am (allocationId r) ac
              ticks
            else do
              n <- require "allocated machine missing node identity" (nodeRef (context ac))
              ensure (liveNode (world r)==Just n) "allocation observation/world mismatch"
              bootstrap rid rm (runtimeId r) (runtimeSnapshot r) (initialContext (Just n))
              pure [allocationId r,runtimeId r]
          (Just ac,Just bc) | terminal bc && phase ac=="AAllocated" && idle ac -> do
            void (query rid closeGate)
            ensure (nleases==0) "runtime terminal with active leases"
            stopAt r am (allocationId r) ac
            ticks
          (Just _,Just bc) | phase bc=="RReady" && idle bc -> do
            if autoStop r || stopRequested r then do
              void (query rid closeGate)
              if nleases==0 then stopAt r rm (runtimeId r) bc else pure ()
            else query rid openGate
            ticks
          (Just _,Just bc) | phase bc=="RDrainBlocked" && idle bc && nleases==0 -> do
            void (query rid closeGate)
            stopAt r rm (runtimeId r) bc
            ticks
          (Just ac,_) | phase ac=="ADrainBlocked" && idle ac -> do
            void (query rid closeGate)
            if nleases==0 && maybe True terminal b then stopAt r am (allocationId r) ac else pure ()
            ticks
          (Nothing,Just _) -> block "runtime exists without allocation"
          _ -> ticks
 where
  am = allocationMachine ms
  rm = runtimeMachine ms
