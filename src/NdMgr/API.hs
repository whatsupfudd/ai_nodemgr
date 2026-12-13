{-# LANGUAGE DataKinds, TypeOperators #-}
{-# LANGUAGE DeriveGeneric, DeriveAnyClass #-}
module NdMgr.API (NdMgrAPI, ndMgrAPI, Health(..), Qualification(..), SimulationRequest(..)) where
import Data.Aeson (FromJSON, ToJSON)
import Data.Proxy (Proxy(..))
import GHC.Generics (Generic)
import Servant.API
import NdMgr.Simulation (Scenario, Report)
import WfOrch.Validate.Report (ValidateReport)

-- Host owns authentication/middleware. No provider control endpoints exist.
type NdMgrAPI = "ndmgr" :> "v1" :>
  ( "health" :> Get '[JSON] Health
  :<|> "qualification" :> Get '[JSON] Qualification
  :<|> "scenarios" :> Get '[JSON] [Scenario]
  :<|> "simulate" :> ReqBody '[JSON] SimulationRequest :> Post '[JSON] Report
  )

ndMgrAPI :: Proxy NdMgrAPI
ndMgrAPI = Proxy

data Health = Health { mode :: String, simulationEnabled :: Bool }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

data Qualification = Qualification
  { allocation :: ValidateReport, runtime :: ValidateReport }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)

newtype SimulationRequest = SimulationRequest { scenario :: Scenario }
  deriving (Eq, Show, Generic, FromJSON, ToJSON)
