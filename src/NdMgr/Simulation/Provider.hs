{-# LANGUAGE DeriveGeneric, DeriveAnyClass #-}
module NdMgr.Simulation.Provider where
import Data.Aeson (ToJSON, FromJSON)
import GHC.Generics (Generic)
import NdMgr.Workflow.Types

-- All effects are synthetic; no cloud credentials or networking exist here.
data Scenario = HappyPath | NoCapacity | AllocationRejected | AcquireLostCreated
  | AcquireLostAbsent | DelayedAvailability | ModelLoadFailure | ReleaseLost
  | ReleaseLostStillPresent | StopLost | ProviderOutage | CancelBeforeRuntime
  deriving (Eq, Ord, Show, Enum, Bounded, Generic, FromJSON, ToJSON)

data RuntimeStage = NoRuntime | Prepared | Loaded | Qualified
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data World = World
  { liveNode :: Maybe Int, runtimeStage :: RuntimeStage
  , allocationCalls :: Int, releaseCalls :: Int, inspectCalls :: Int
  , stopCalls :: Int, operationCalls :: Int
  } deriving (Eq, Show, Generic, FromJSON, ToJSON)

emptyWorld :: World
emptyWorld = World Nothing NoRuntime 0 0 0 0 0

-- Returns provider reality and a possibly incomplete observation separately.
execute :: Scenario -> World -> Command -> (World, Observation)
execute scenario original cmd =
  let w = original {operationCalls = operationCalls original + 1}
      nodeMatches = liveNode w /= Nothing && liveNode w == targetNode cmd
  in case operation cmd of
    Discover -> (w, if scenario == NoCapacity then NoOffer else OfferAvailable)
    Allocate ->
      let x = w {allocationCalls = allocationCalls w + 1}
          created = x {liveNode = Just (allocationCalls x)}
      in if liveNode w /= Nothing then (x, ConfirmedFailure) else case scenario of
        AllocationRejected -> (x, ConfirmedFailure)
        AcquireLostAbsent -> (x, OutcomeUnknown)
        AcquireLostCreated -> (created, OutcomeUnknown)
        ProviderOutage -> (created, OutcomeUnknown)
        _ -> (created, AllocationCreated (allocationCalls x))
    ReconcileAcquire -> if scenario == ProviderOutage then (w, ObservationUnavailable)
      else (w, maybe AllocationAbsent AllocationFound (liveNode w))
    InspectAllocation ->
      let x = w {inspectCalls = inspectCalls w + 1}
      in (x, if not nodeMatches then AllocationAbsent
             else if scenario == DelayedAvailability && inspectCalls x <= 2
                  then AllocationPending else AllocationAvailable)
    DrainAllocation -> (w, if nodeMatches && runtimeStage w == NoRuntime
                             then AllocationDrained else ConfirmedFailure)
    Release ->
      let x = w {releaseCalls = releaseCalls w + 1}
          cleared = x {liveNode = Nothing, runtimeStage = NoRuntime}
      in if liveNode x == Nothing then (x, AllocationAbsent)
         else if not nodeMatches || runtimeStage x /= NoRuntime then (x, ConfirmedFailure)
         else case scenario of
           ReleaseLost | releaseCalls x == 1 -> (cleared, OutcomeUnknown)
           ReleaseLostStillPresent | releaseCalls x == 1 -> (x, OutcomeUnknown)
           _ -> (cleared, AllocationAbsent)
    ReconcileRelease -> if not nodeMatches && liveNode w /= Nothing
      then (w, ObservationUnavailable) else (w, maybe AllocationAbsent AllocationFound (liveNode w))
    Prepare -> if nodeMatches then (w {runtimeStage=Prepared}, RuntimePrepared) else (w, ConfirmedFailure)
    Load -> if nodeMatches && runtimeStage w == Prepared && scenario /= ModelLoadFailure
      then (w {runtimeStage=Loaded}, RuntimeLoaded) else (w, ConfirmedFailure)
    Qualify -> if nodeMatches && runtimeStage w == Loaded
      then (w {runtimeStage=Qualified}, RuntimeQualified) else (w, ConfirmedFailure)
    DrainRuntime -> (w, if nodeMatches then RuntimeDrained else ConfirmedFailure)
    StopRuntime ->
      let x = w {stopCalls=stopCalls w+1}
      in if not nodeMatches && liveNode x /= Nothing then (x, ObservationUnavailable)
         else (x {runtimeStage=NoRuntime}, if scenario == StopLost && stopCalls x == 1
                                           then OutcomeUnknown else RuntimeAbsent)
    ReconcileRuntime -> (w, if not nodeMatches && liveNode w /= Nothing then ObservationUnavailable
      else if runtimeStage w == NoRuntime then RuntimeAbsent else RuntimePresent)
