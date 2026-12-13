{-# LANGUAGE DeriveGeneric, DeriveAnyClass #-}
module NdMgr.Workflow.Types where
import Data.Aeson (FromJSON, ToJSON)
import Data.Text (Text)
import GHC.Generics (Generic)

-- Shared outer type family; allocation and runtime have distinct specs.
data Phase
  = ARequested | ASelecting | AAllocating | AAcquireUnknown | AWaiting
  | AAllocated | ADraining | ADrainBlocked | AReleasing | AReleaseUnknown
  | AReleased | ARejected
  | RRequested | RPreparing | RLoading | RQualifying | RReady
  | RDraining | RDrainBlocked | RStopping | RStopUnknown | RStopped
  deriving (Eq, Ord, Show, Enum, Bounded, Generic, FromJSON, ToJSON)

data Operation
  = Discover | Allocate | ReconcileAcquire | InspectAllocation
  | DrainAllocation | Release | ReconcileRelease
  | Prepare | Load | Qualify | DrainRuntime | StopRuntime | ReconcileRuntime
  deriving (Eq, Ord, Show, Generic, FromJSON, ToJSON)

-- The sequence is instance-local; a real adapter must combine it with the
-- durable workflow instance identity and WfOrch effect key.
data Command = Command
  { commandSeq :: Int
  , operation :: Operation
  , targetNode :: Maybe Int
  } deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Observation
  = OfferAvailable | NoOffer | AllocationCreated Int | AllocationFound Int
  | AllocationAvailable | AllocationPending | AllocationAbsent
  | AllocationDrained | RuntimePrepared | RuntimeLoaded | RuntimeQualified
  | RuntimeDrained | RuntimePresent | RuntimeAbsent
  | ConfirmedFailure | OutcomeUnknown | ObservationUnavailable
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Signal = Begin | Stop | Outcome Int Observation
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data EventTag
  = BeginE | StopE | OfferE | NoOfferE | CreatedE | FoundE | AvailableE
  | PendingE | AbsentE | AllocationDrainedE | PreparedE | LoadedE
  | QualifiedE | RuntimeDrainedE | PresentE | RuntimeAbsentE
  | FailureE | UnknownE | UnavailableE
  deriving (Eq, Ord, Show)

eventTag :: Signal -> EventTag
eventTag Begin = BeginE
eventTag Stop = StopE
eventTag (Outcome _ obs) = case obs of
  OfferAvailable -> OfferE
  NoOffer -> NoOfferE
  AllocationCreated _ -> CreatedE
  AllocationFound _ -> FoundE
  AllocationAvailable -> AvailableE
  AllocationPending -> PendingE
  AllocationAbsent -> AbsentE
  AllocationDrained -> AllocationDrainedE
  RuntimePrepared -> PreparedE
  RuntimeLoaded -> LoadedE
  RuntimeQualified -> QualifiedE
  RuntimeDrained -> RuntimeDrainedE
  RuntimePresent -> PresentE
  RuntimeAbsent -> RuntimeAbsentE
  ConfirmedFailure -> FailureE
  OutcomeUnknown -> UnknownE
  ObservationUnavailable -> UnavailableE

newtype Handoff = ToPhase Phase deriving (Eq, Ord, Show)
data ChildKey = NoChild deriving (Eq, Ord, Show)

data Context = Context
  { nodeRef :: Maybe Int
  , nextCommandSeq :: Int
  , pendingCommand :: Maybe Command
  , fault :: Maybe Text
  } deriving (Eq, Show, Generic, FromJSON, ToJSON)

initialContext :: Maybe Int -> Context
initialContext n = Context n 1 Nothing Nothing
