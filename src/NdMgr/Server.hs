module NdMgr.Server (Resources, initResources, handlers, serveWith, serveCmd) where

import qualified Data.ByteString.Lazy as BL
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE

import Hasql.Pool (Pool)

import Network.Wai (Application)
import Servant

import qualified NdMgr.API as API
import qualified NdMgr.Options as Opt
import NdMgr.Simulation (Report (..), allScenarios, runScenario)
import NdMgr.Workflow.Machines


data Resources = Resources Opt.NdMgrOptions Machines

-- Pool is supplied by the existing FUDD scaffold, not created or released
-- by NdMgr. NM-1/NM-2 intentionally perform no SQL or worker startup.
initResources :: Opt.NdMgrOptions -> Pool -> IO Resources
initResources opts _pool = do
  valid <- either (fail . T.unpack) pure (Opt.validateOptions opts)
  machines <- either (fail . T.unpack) pure buildMachines
  pure (Resources valid machines)

handlers :: Resources -> Server API.NdMgrAPI
handlers (Resources opts machines) =
  pure (API.Health "simulation-only" (Opt.simulationEnabled opts))
  :<|> pure (API.Qualification (allocationValidation machines) (runtimeValidation machines))
  :<|> pure allScenarios
  :<|> simulate
 where
  simulate :: API.SimulationRequest -> Handler Report
  simulate request
    | not (Opt.simulationEnabled opts) = throwError err403
    | otherwise = either (\msg -> throwError err500 {errBody = BL.fromStrict (TE.encodeUtf8 msg)})
                       pure (runScenario machines (Opt.maxTurnsPerDrive opts) (API.scenario request))

serveWith :: Resources -> Application
serveWith = serve API.ndMgrAPI . handlers

-- Equivalent in ownership to the existing launchServant pattern; the host
-- calls Warp.runSettings and supplies its own shutdown / middleware.
serveCmd :: Opt.NdMgrOptions -> Pool -> IO Application
serveCmd opts pool = serveWith <$> initResources opts pool
