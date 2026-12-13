{-# LANGUAGE DataKinds, TypeOperators, OverloadedStrings #-}
module NdMgr.Durable.API (DurableAPI, durableAPI, durableHandlers) where
import Data.Aeson (Value, object, (.=))
import Data.Proxy (Proxy(..))
import Data.UUID (UUID)
import Data.Text (Text)
import qualified Hasql.Pool as P
import Servant
import Control.Monad.IO.Class (liftIO)
import NdMgr.Durable.Types
import NdMgr.Durable.DB
import NdMgr.Durable.Coordinator (startRun)

-- Trusted development endpoints only. No provider credentials, actual GPU
-- provisioning, or AI traffic. Host MUST protect both API branches together.
type DurableAPI = "ndmgr" :> "v1" :> "durable" :>
 ( "inventory" :> Get '[JSON] Value
 :<|> "runs" :> ReqBody '[JSON] StartRequest :> PostAccepted '[JSON] Value
 :<|> "runs" :> Capture "runId" UUID :> Get '[JSON] Value
 :<|> "runs" :> Capture "runId" UUID :> "stop" :> Post '[JSON] Value
 :<|> "runs" :> Capture "runId" UUID :> "leases" :> ReqBody '[JSON] LeaseRequest :> Post '[JSON] Value
 :<|> "runs" :> Capture "runId" UUID :> "leases" :> Capture "leaseId" UUID :> Delete '[JSON] Value
 )
durableAPI :: Proxy DurableAPI
durableAPI = Proxy

durableHandlers :: P.Pool -> DurableOptions -> Server DurableAPI
durableHandlers pool opts = db (session pool () inventoryAudit) :<|> start :<|> inspect :<|> stop :<|> acquire :<|> release
 where
  db :: IO (Either Text a) -> Handler a
  db io = do
    r <- liftIO io
    either (const (throwError err503)) pure r
  inspect rid = db (session pool rid runView) >>= maybe (throwError err404) pure
  start req = do
    same <- db (startRun pool opts req)
    if same then inspect (requestId req) else throwError err409
  stop rid = do
    ok <- db (session pool rid closeGate)
    if ok then pure (object ["status" .= ("stop-requested"::String)]) else throwError err404
  acquire rid req
    | seconds req < 1 || seconds req > 3600 = throwError err400
    | otherwise = db (session pool (rid,leaseId req,fromIntegral (seconds req)) acquireLease)
  release rid lid = do
    ok <- db (session pool (rid,lid) releaseLease)
    if ok then pure (object ["status" .= ("released"::String)]) else throwError err404
