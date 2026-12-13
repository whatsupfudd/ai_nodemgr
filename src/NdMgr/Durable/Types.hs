{-# LANGUAGE DeriveGeneric, DeriveAnyClass, OverloadedStrings #-}
module NdMgr.Durable.Types where
import Data.Aeson (FromJSON(..), ToJSON(..), genericParseJSON, genericToJSON, defaultOptions, Options(..))
import Data.Aeson.Types (camelTo2)
import Data.Text (Text)
import qualified Data.Text as T
import Data.UUID (UUID)
import Data.Time (UTCTime)
import GHC.Generics (Generic)
import NdMgr.Simulation.Provider (Scenario, World)

-- Separate options preserve the NM-1/2 NdMgrOptions constructor and host CLI.
-- Explicitly enable via withDurableServeCmd. No live backend exists.
data DurableOptions = DurableOptions
  { implementationId :: Text, pollMs :: Int, workerLeaseSeconds :: Int
  , runSeconds :: Int, cleanupSeconds :: Int, turnBudget :: Int, leaseCapacity :: Int
  , runsPerTick :: Int
  } deriving (Eq, Show, Generic, FromJSON, ToJSON)

defaultDurableOptions :: Text -> DurableOptions
defaultDurableOptions buildId = DurableOptions buildId 100 30 120 60 96 2 16

validateDurableOptions :: DurableOptions -> Either Text DurableOptions
validateDurableOptions o
  | T.length (implementationId o) < 12 = Left "immutable implementationId required (>=12 characters)"
  | not (bounded 25 5000 (pollMs o) && bounded 2 3600 (workerLeaseSeconds o)
      && bounded 10 86400 (runSeconds o) && bounded 5 3600 (cleanupSeconds o)
      && bounded 16 256 (turnBudget o) && bounded 1 64 (leaseCapacity o)
      && bounded 1 100 (runsPerTick o)) = Left "durable option out of range"
  | otherwise = Right o
 where bounded lo hi x = lo<=x && x<=hi

data StartRequest = StartRequest { requestId :: UUID, requestedScenario :: Scenario, requestedAutoStop :: Bool }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
data LeaseRequest = LeaseRequest { leaseId :: UUID, seconds :: Int }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

-- SQL row decoding; to_jsonb(sim_run) has snake_case keys.
data RunRow = RunRow
  { runId :: UUID, allocationId :: UUID, allocationSnapshot :: UUID
  , runtimeId :: UUID, runtimeSnapshot :: UUID, scenario :: Scenario
  , autoStop :: Bool, world :: World, status :: Text, stopRequested :: Bool
  , gateOpen :: Bool, capacity :: Int, maxTurns :: Int, deadline :: UTCTime
  , cleanupDeadline :: UTCTime, reason :: Maybe Text
  } deriving (Eq, Show, Generic)
instance FromJSON RunRow where
  parseJSON = genericParseJSON defaultOptions {fieldLabelModifier=camelTo2 '_'}
instance ToJSON RunRow where
  toJSON = genericToJSON defaultOptions {fieldLabelModifier=camelTo2 '_'}
