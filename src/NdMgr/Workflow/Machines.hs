{-# LANGUAGE DuplicateRecordFields, TypeApplications #-}
module NdMgr.Workflow.Machines
  ( Spec, Machine, Machines(..), buildMachines, allocationSpec, runtimeSpec
  , Rule(..), rules, reactRule, terminalPhase
  ) where
import Control.Monad (unless)
import Data.Bifunctor (first)
import Data.List (nub)
import Data.Text (Text)
import qualified Data.Text as T
import NdMgr.Workflow.Types
import WfOrch.Core (mkMachineName, mkMachineVersion, mkRegionName, mkStateName,
                    mkCaseName, mkCodecSet, jsonCodec, emptyMetaSpec)
import WfOrch.Spec.Def (MachineSpec(..), RegionSpec(..), StateSpec(..), StateKind(..))
import WfOrch.Spec.Case (CaseSpec(..), ReactRez(..), ReactErr(..))
import WfOrch.Spec.Route (mkRouteSpec, gotoPlan, stayPlan)
import WfOrch.Compile (CompiledMachine(..), compile)
import WfOrch.Validate.Report (validate, ok, ValidateReport)
import WfOrch.Runtime.Registry (Registry, emptyRegistry, register)

type Spec = MachineSpec Phase Signal Handoff Context Command ChildKey
type Machine = CompiledMachine Phase Signal Handoff Context Command ChildKey
type NMRegistry = Registry Phase Signal Handoff Context Command ChildKey

data Machines = Machines
  { allocationMachine :: Machine
  , runtimeMachine :: Machine
  , machineRegistry :: NMRegistry
  , allocationValidation :: ValidateReport
  , runtimeValidation :: ValidateReport
  }

data Rule = Rule EventTag Phase (Maybe Operation) deriving (Eq, Show)

r :: EventTag -> Phase -> Operation -> Rule
r e p o = Rule e p (Just o)
end :: EventTag -> Phase -> Rule
end e p = Rule e p Nothing

-- Finite control specification; each rule declares its structural target and
-- the next intended effect. Unknown write outcomes go to observation, not retry.
rules :: Phase -> [Rule]
rules p = case p of
  ARequested -> [r BeginE ASelecting Discover]
  ASelecting -> [r OfferE AAllocating Allocate, end NoOfferE ARejected,
                 end FailureE ARejected, end UnavailableE ARejected,
                 end UnknownE ARejected]
  AAllocating -> [r CreatedE AWaiting InspectAllocation,
                   end FailureE ARejected, r UnknownE AAcquireUnknown ReconcileAcquire,
                   r UnavailableE AAcquireUnknown ReconcileAcquire]
  AAcquireUnknown -> [r FoundE AWaiting InspectAllocation, end AbsentE ARejected,
                       r UnavailableE AAcquireUnknown ReconcileAcquire,
                       r UnknownE AAcquireUnknown ReconcileAcquire,
                       r FailureE AAcquireUnknown ReconcileAcquire]
  AWaiting -> [end AvailableE AAllocated, r PendingE AWaiting InspectAllocation,
               end AbsentE AReleased, r FailureE ADraining DrainAllocation,
               r UnknownE AWaiting InspectAllocation, r UnavailableE AWaiting InspectAllocation]
  AAllocated -> [r StopE ADraining DrainAllocation]
  ADraining -> [r AllocationDrainedE AReleasing Release,
                end FailureE ADrainBlocked, end UnknownE ADrainBlocked,
                end UnavailableE ADrainBlocked]
  ADrainBlocked -> [r StopE ADraining DrainAllocation]
  AReleasing -> [end AbsentE AReleased, r UnknownE AReleaseUnknown ReconcileRelease,
                 r FailureE AReleaseUnknown ReconcileRelease,
                 r UnavailableE AReleaseUnknown ReconcileRelease]
  AReleaseUnknown -> [end AbsentE AReleased, r FoundE AReleasing Release,
                      r UnavailableE AReleaseUnknown ReconcileRelease,
                      r UnknownE AReleaseUnknown ReconcileRelease,
                      r FailureE AReleaseUnknown ReconcileRelease]
  AReleased -> []
  ARejected -> []
  RRequested -> [r BeginE RPreparing Prepare]
  RPreparing -> [r PreparedE RLoading Load, r FailureE RStopping StopRuntime,
                 r UnknownE RStopping StopRuntime, r UnavailableE RStopping StopRuntime]
  RLoading -> [r LoadedE RQualifying Qualify, r FailureE RStopping StopRuntime,
               r UnknownE RStopping StopRuntime, r UnavailableE RStopping StopRuntime]
  RQualifying -> [end QualifiedE RReady, r FailureE RStopping StopRuntime,
                   r UnknownE RStopping StopRuntime, r UnavailableE RStopping StopRuntime]
  RReady -> [r StopE RDraining DrainRuntime]
  RDraining -> [r RuntimeDrainedE RStopping StopRuntime, end FailureE RDrainBlocked,
                 end UnknownE RDrainBlocked, end UnavailableE RDrainBlocked]
  RDrainBlocked -> [r StopE RDraining DrainRuntime]
  RStopping -> [end RuntimeAbsentE RStopped, r UnknownE RStopUnknown ReconcileRuntime,
                 r FailureE RStopUnknown ReconcileRuntime, r UnavailableE RStopUnknown ReconcileRuntime]
  RStopUnknown -> [end RuntimeAbsentE RStopped, r PresentE RStopping StopRuntime,
                   r UnknownE RStopUnknown ReconcileRuntime, r FailureE RStopUnknown ReconcileRuntime,
                   r UnavailableE RStopUnknown ReconcileRuntime]
  RStopped -> []

terminalPhase :: Phase -> Bool
terminalPhase p = p `elem` [AReleased,ARejected,RStopped]

-- Reject stale/unsolicited results and node identity mismatches; no effects
-- are executed here. The graph, not the context, owns the current phase.
reactRule :: Rule -> Signal -> Context -> Either ReactErr (ReactRez Context Handoff Command)
reactRule (Rule tag dest nextOp) sig ctx = do
  unless (tag == eventTag sig) (Left (RejectREr "signal tag mismatch"))
  case sig of
    Outcome seqNo _ -> unless (maybe False ((==seqNo) . commandSeq) (pendingCommand ctx))
                        (Left (RejectREr "stale or unsolicited outcome"))
    _ -> unless (pendingCommand ctx == Nothing) (Left (RejectREr "command still pending"))
  let observed = case sig of
        Outcome _ (AllocationCreated n) -> Just n
        Outcome _ (AllocationFound n) -> Just n
        _ -> Nothing
  case observed of
    Just n -> unless (n > 0 && maybe True (==n) (nodeRef ctx))
                    (Left (InvariantEr "invalid or conflicting allocation identity"))
    Nothing -> pure ()
  let n = case observed of Just k -> Just k; Nothing -> nodeRef ctx
      n' = if dest `elem` [AReleased,ARejected] then Nothing else n
      bad = case sig of
        Outcome _ ConfirmedFailure -> Just "confirmed failure"
        Outcome _ OutcomeUnknown -> Just "uncertain outcome"
        Outcome _ ObservationUnavailable -> Just "observation unavailable"
        Outcome _ NoOffer -> Just "no offer"
        _ -> fault ctx
      cmd = fmap (\op -> Command (nextCommandSeq ctx) op n') nextOp
      updated = Context n' (nextCommandSeq ctx + maybe 0 (const 1) cmd) cmd bad
  unless (maybe True (\c -> operation c `elem` [Discover,Allocate,ReconcileAcquire]
                              || targetNode c /= Nothing) cmd)
         (Left (InvariantEr "operation requires a node identity"))
  pure ReactRez { next = updated, handoff = ToPhase dest,
                  cmds = maybe [] pure cmd, note = [T.pack (show tag)] }

allocationSpec, runtimeSpec :: Either Text Spec
allocationSpec = makeSpec "ndmgr.allocation" ARequested [ARequested .. ARejected]
runtimeSpec = makeSpec "ndmgr.runtime" RRequested [RRequested .. RStopped]

makeSpec :: Text -> Phase -> [Phase] -> Either Text Spec
makeSpec label initialPhase phases = do
  nm <- first showT (mkMachineName label)
  ver <- first showT (mkMachineVersion "1.0.0")
  rn <- first showT (mkRegionName "root")
  ss <- traverse makeState phases
  pure MachineSpec { name=nm, version=ver,
    root=RegionSpec {name=Just rn, initial=initialPhase, states=ss, meta=emptyMetaSpec},
    codecs=mkCodecSet (jsonCodec @Context) (jsonCodec @Signal) (jsonCodec @Command),
    meta=emptyMetaSpec }

makeState :: Phase -> Either Text (StateSpec Phase Signal Handoff Context Command ChildKey)
makeState p = do
  nm <- first showT (mkStateName (showT p))
  cs <- traverse makeCase (rules p)
  let destinations = nub [dest | Rule _ dest _ <- rules p]
  pure StateSpec {key=p,name=nm,kind=if terminalPhase p then TerminalSk else AtomicSk,
    entry=Nothing,cases=cs,routes=[mkRouteSpec (ToPhase dest)
       (if dest == p then stayPlan else gotoPlan dest) | dest <- destinations],
    child=Nothing,meta=emptyMetaSpec}
 where
  makeCase rule@(Rule tag _ _) = do
    nm <- first showT (mkCaseName (showT p <> "-" <> showT tag))
    pure CaseSpec {name=Just nm, match=((==tag) . eventTag),
                   react = \_ -> reactRule rule, meta=emptyMetaSpec}

buildMachines :: Either Text Machines
buildMachines = do
  a <- allocationSpec >>= first showT . compile
  b <- runtimeSpec >>= first showT . compile
  let av = validate a.graph; bv = validate b.graph
  unless (ok av) (Left (showT av))
  unless (ok bv) (Left (showT bv))
  reg <- first showT (register a emptyRegistry >>= register b)
  pure (Machines a b reg av bv)

showT :: Show a => a -> Text
showT = T.pack . show
