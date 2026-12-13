{-# LANGUAGE OverloadedStrings #-}
module NdMgr.Durable.Worker
  ( prepareDurable, withDurableWorker, tickRun, tickSignal, tickActivity
  , withRegistered, sweepDeadlines, required ) where
import Control.Concurrent (threadDelay, newEmptyMVar, putMVar, takeMVar)
import Control.Concurrent.Async (withAsync, link)
import Control.Monad (forever, forM_, void)
import Data.Text (Text)
import Data.UUID (UUID)
import qualified Data.UUID.V4 as U4
import qualified Data.Vector as V
import qualified Hasql.Pool as P
import qualified WfOrch.Operations.Postgres as Ops
import qualified WfOrch.Operations.Types as OpsT
import qualified WfOrch.Operations.Runtime as OpsR
import qualified WfOrch.Runtime.Engine.Worker as E
import qualified WfOrch.Activity.Worker as A
import qualified WfOrch.Activity.Types as AT
import WfOrch.Store.Postgres.Types (runWithPool)
import WfOrch.History.Release (registerPinnedRelease)
import NdMgr.Workflow.Machines
import NdMgr.Durable.Types
import NdMgr.Durable.DB
import NdMgr.Durable.Coordinator (coordinate)
import NdMgr.Durable.Provider (simulatedProvider)

required :: Show e => Either e a -> IO a
required = either (fail . show) pure

-- Register both exact immutable releases before accepting any API requests.
-- implementationId must identify the built executable/closure semantics.
prepareDurable :: P.Pool -> DurableOptions -> IO Machines
prepareDurable pool opts = do
  _ <- required (validateDurableOptions opts)
  ms <- required buildMachines
  let runner=runWithPool pool
  forM_ [allocationMachine ms,runtimeMachine ms] $ \m ->
    required =<< registerPinnedRelease runner m (implementationId opts)
  -- Verify our migration is reachable before starting Warp.
  void (required =<< session pool 1 dueRuns)
  pure ms

withRegistered :: P.Pool -> DurableOptions -> (UUID -> IO a) -> IO a
withRegistered pool opts action = do
  wid <- U4.nextRandom
  let reg=OpsT.WorkerRegistration wid ["hfsm:signal","activity:cmd"]
               (max 10 (workerLeaseSeconds opts)) 1 1
  OpsR.withRegisteredWorker (runWithPool pool) reg (action wid)

-- The filter is ESSENTIAL: a shared DB may host unrelated workflow families.
-- Only NdMgr-owned instance IDs (returned by coordinate) are used by workers.
tickSignal :: P.Pool -> DurableOptions -> Machines -> UUID -> UUID -> IO ()
tickSignal pool opts ms wid iid =
  E.runTick (E.WorkerCfg 1 (pollMs opts) (workerLeaseSeconds opts) wid)
    (Ops.productionStoreForInstance (runWithPool pool) iid) (machineRegistry ms)

tickActivity :: P.Pool -> DurableOptions -> Machines -> UUID -> UUID -> UUID -> IO ()
tickActivity pool opts ms wid rid iid = void $ required =<<
  A.runTick (AT.WorkerCfg wid 1 (workerLeaseSeconds opts) (pollMs opts) (Just iid))
    (Ops.productionActivityStore (runWithPool pool)) [simulatedProvider pool ms rid]

tickRun :: P.Pool -> DurableOptions -> Machines -> UUID -> UUID -> IO ()
tickRun pool opts ms wid rid = do
  ids <- required =<< coordinate pool opts ms rid
  forM_ ids $ \iid -> do
    tickSignal pool opts ms wid iid
    tickActivity pool opts ms wid rid iid

sweepDeadlines :: P.Pool -> IO ()
sweepDeadlines pool = required =<< session pool () expireGates

-- Supervision is bracketed by the host's Wai loop, not a detached forkIO.
-- Fail fast on DB/engine/invariant error; the link takes down the server so
-- the normal service supervisor can restart from persisted state.
withDurableWorker :: P.Pool -> DurableOptions -> Machines -> IO a -> IO a
withDurableWorker pool opts ms host = do
  ready <- newEmptyMVar
  withAsync (withRegistered pool opts $ \wid -> do
      putMVar ready ()
      forever $ do
        sweepDeadlines pool
        ids <- required =<< session pool (fromIntegral (runsPerTick opts)) dueRuns
        forM_ (V.toList ids) (tickRun pool opts ms wid)
        threadDelay (1000*pollMs opts)) $ \worker -> do
    link worker
    takeMVar ready
    host
