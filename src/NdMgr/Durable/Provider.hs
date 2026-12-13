{-# LANGUAGE OverloadedStrings, OverloadedRecordDot #-}
module NdMgr.Durable.Provider (simulatedProvider, deliverSimulation) where
import Data.Aeson (Value, toJSON)
import Data.Text (Text)
import Data.UUID (UUID)
import qualified Hasql.Pool as P
import qualified WfOrch.Activity.Types as A
import NdMgr.Durable.Types
import NdMgr.Durable.DB
import NdMgr.Durable.Coordinator (current, Current(..), decodeEnvelope)
import NdMgr.Workflow.Machines
import NdMgr.Workflow.Types
import NdMgr.Simulation.Provider (execute)
import Control.Monad.Trans.Except (throwE)

-- This provider is replay-safe ONLY because it mutates an isolated synthetic
-- World and inserts its stable-key receipt in the SAME PostgreSQL transaction.
-- NEVER reuse the True assertion for a mixed or real cloud cmd dispatcher.
simulatedProvider :: P.Pool -> Machines -> UUID -> A.Provider
simulatedProvider pool ms rid = A.Provider "cmd" True (deliverSimulation pool ms rid)

deliverSimulation :: P.Pool -> Machines -> UUID -> A.ActivityLease -> IO (Either A.ProviderFailure Value)
deliverSimulation pool ms rid eff = do
  result <- transaction pool $ do
    r <- lockRun rid
    now <- query () nowS
    ensure (status r=="active" && now<cleanupDeadline r) "run is not active or cleanup deadline exhausted"
    let iid=eff.instanceId; eid=eff.effectId; key=eff.effectKey
    ensure (iid==allocationId r || iid==runtimeId r) "foreign instance"
    payload <- query (eid,iid,eff.leaseId,key,fromIntegral eff.attempt) lockEffect >>= require "effect fence lost"
    ensure (payload==eff.payload) "effect payload mismatch"
    cmd <- either throwE pure (decodeEnvelope payload)
    old <- query eid lookupReceipt
    case old of
      Just (k,rr,ii,c,obs) -> do
        ensure (k==key && rr==rid && ii==iid && c==toJSON cmd) "receipt identity conflict"
        pure obs
      Nothing -> do
        let m=if iid==allocationId r then allocationMachine ms else runtimeMachine ms
        c <- current m iid >>= require "missing instance"
        ensure (pendingCommand (context c)==Just cmd && not (signalPending c) && wfStatus c `elem` ["running","waiting"])
          "effect does not match current pending command"
        leases <- query rid activeLeases
        let shuttingDown=operation cmd `elem` [DrainRuntime,StopRuntime,DrainAllocation,Release]
        ensure (not shuttingDown || (not (gateOpen r) && leases==0)) "resource still admitted or leased"
        let (w,obs)=execute (scenario r) (world r) cmd
            receipt=toJSON obs
        query (rid,toJSON w) updateWorld
        query (eid,key,rid,iid,toJSON cmd,receipt) recordReceipt
        pure receipt
  pure $ case result of
    Left _ -> Left (A.ProviderFailure "synthetic provider transaction failed or fenced" True True)
    Right obs -> Right obs
