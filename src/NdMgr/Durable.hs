{-# LANGUAGE DataKinds, TypeOperators #-}
module NdMgr.Durable
  ( DurableOptions(..), defaultDurableOptions, validateDurableOptions
  , DurableAPI, durableAPI, FullAPI, fullAPI
  , DurableResources, initDurableResources, fullHandlers, serveDurableWith
  , withDurableWorkers, withDurableServeCmd, sweepDeadlines
  ) where
import Data.Proxy (Proxy(..))
import Hasql.Pool (Pool)
import Network.Wai (Application)
import Servant
import qualified NdMgr.Options as Base
import qualified NdMgr.API as Base
import qualified NdMgr.Server as Base
import NdMgr.Workflow.Machines (Machines)
import NdMgr.Durable.Types
import NdMgr.Durable.API
import NdMgr.Durable.Worker

-- No replacement of the existing NM-1/2 API or its serveCmd signature.
-- Explicit activation of NM-3 requires host-owned supervised lifetime.
type FullAPI = Base.NdMgrAPI :<|> DurableAPI
fullAPI :: Proxy FullAPI
fullAPI = Proxy

data DurableResources = DurableResources Base.Resources Pool DurableOptions Machines
initDurableResources :: Base.NdMgrOptions -> DurableOptions -> Pool -> IO DurableResources
initDurableResources base opts pool = do
  resources <- Base.initResources base pool
  machines <- prepareDurable pool opts
  pure (DurableResources resources pool opts machines)
fullHandlers :: DurableResources -> Server FullAPI
fullHandlers (DurableResources base pool opts _) = Base.handlers base :<|> durableHandlers pool opts
serveDurableWith :: DurableResources -> Application
serveDurableWith = serve fullAPI . fullHandlers
withDurableWorkers :: DurableResources -> IO a -> IO a
withDurableWorkers (DurableResources _ pool opts ms) = withDurableWorker pool opts ms
withDurableServeCmd :: Base.NdMgrOptions -> DurableOptions -> Pool -> (Application -> IO a) -> IO a
withDurableServeCmd base opts pool host = do
  r <- initDurableResources base opts pool
  withDurableWorkers r (host (serveDurableWith r))
