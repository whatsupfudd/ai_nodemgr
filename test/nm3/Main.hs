{-# LANGUAGE OverloadedStrings, OverloadedRecordDot #-}
module Main where
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (concurrently)
import Control.Exception (bracket)
import Control.Monad (forM_, unless, void)
import Data.Aeson (Value, withObject, (.:))
import Data.Aeson.Types (parseEither)
import Data.Text (Text)
import qualified Data.Text as T
import Data.UUID (UUID)
import qualified Data.UUID.V4 as U4
import System.Environment (getEnv, lookupEnv)
import Text.Read (readMaybe)
import qualified Hasql.Pool as P
import qualified Hasql.Pool.Config as PC
import qualified Hasql.Connection.Setting as CS
import qualified Hasql.Connection.Setting.Connection as C
import qualified Hasql.Connection.Setting.Connection.Param as CP
import qualified WfOrch.Activity.Types as A
import qualified WfOrch.Operations.Postgres as Ops
import WfOrch.Store.Postgres.Types (runWithPool)
import NdMgr.Durable.Types
import NdMgr.Durable.DB
import NdMgr.Durable.Coordinator (startRun, coordinate, current, Current(..), decodeEnvelope)
import NdMgr.Durable.Provider (deliverSimulation)
import NdMgr.Durable.Worker
import NdMgr.Workflow.Machines
import NdMgr.Workflow.Types (operation, Operation(..))
import NdMgr.Simulation.Provider

assert :: String -> Bool -> IO ()
assert msg b = unless b (fail msg)
readRun :: P.Pool -> UUID -> IO RunRow
readRun pool rid = required =<< transaction pool (lockRun rid)

newRun :: P.Pool -> DurableOptions -> Scenario -> Bool -> IO UUID
newRun pool opts sc auto = do
  rid <- U4.nextRandom
  let req=StartRequest rid sc auto
  assert "start" =<< (required =<< startRun pool opts req)
  assert "idempotent start" =<< (required =<< startRun pool opts req)
  assert "conflicting start rejected" . not =<< (required =<< startRun pool opts (StartRequest rid sc (not auto)))
  pure rid

untilRun :: P.Pool -> DurableOptions -> Machines -> UUID -> UUID -> (RunRow -> Bool) -> IO RunRow
untilRun pool opts ms wid rid done = go (300::Int)
 where
  go 0 = fail "bounded durable drive exhausted"
  go n = do
    r <- readRun pool rid
    if done r then pure r else do
      tickRun pool opts ms wid rid
      threadDelay 10000
      go (n-1)
finishRun :: P.Pool -> DurableOptions -> Machines -> UUID -> UUID -> IO RunRow
finishRun pool opts ms wid rid = untilRun pool opts ms wid rid ((/= "active") . status)

checkScenario :: P.Pool -> DurableOptions -> Machines -> UUID -> Scenario -> IO ()
checkScenario pool opts ms wid sc = do
  rid <- newRun pool opts sc True
  r <- finishRun pool opts ms wid rid
  let w=world r
  if sc==ProviderOutage then do
    assert "outage must remain blocked, not falsely released" (status r=="blocked" && liveNode w/=Nothing && allocationCalls w==1)
  else do
    assert (show sc<>" not complete") (status r=="complete" && liveNode w==Nothing && runtimeStage w==NoRuntime)
    assert "duplicate allocation" (allocationCalls w<=1)
    if sc==ReleaseLostStillPresent then assert "confirmed-present release retry" (releaseCalls w==2) else pure ()
    if sc==ReleaseLost then assert "lost release ack should not repeat release" (releaseCalls w==1) else pure ()
  putStrLn ("PASS scenario "<>show sc)

leaseStatus :: Value -> IO Text
leaseStatus = required . parseEither (withObject "lease result" (\o -> o .: "status"))
checkDrain :: P.Pool -> DurableOptions -> Machines -> UUID -> IO ()
checkDrain pool opts ms wid = do
  rid <- newRun pool opts HappyPath False
  _ <- untilRun pool opts ms wid rid gateOpen
  lid <- U4.nextRandom
  let acquireFor ident n = required =<< session pool (rid,ident,n) acquireLease
  first <- acquireFor lid 60
  assert "first lease" . (=="granted") =<< leaseStatus first
  assert "retry same lease" . (=="existing") =<< (leaseStatus =<< acquireFor lid 60)
  assert "lease duration mismatch" . (=="conflict") =<< (leaseStatus =<< acquireFor lid 61)
  lid2 <- U4.nextRandom
  -- race a second acquisition against a stop request. Both outcomes are legal;
  -- the subsequent third acquisition MUST be closed, and no drain may occur
  -- until the still-live first lease has been released.
  (v,closed) <- concurrently (acquireFor lid2 60) (required =<< session pool rid closeGate)
  st <- leaseStatus v
  assert "race outcome" (closed && st `elem` ["closed","granted"])
  lid3 <- U4.nextRandom
  assert "no admission after close" . (=="closed") =<< (leaseStatus =<< acquireFor lid3 60)
  forM_ [1..5::Int] $ \_ -> tickRun pool opts ms wid rid
  after <- readRun pool rid
  assert "runtime still qualified while leased" (runtimeStage (world after)==Qualified && releaseCalls (world after)==0 && not (gateOpen after))
  assert "release lease" =<< (required =<< session pool (rid,lid) releaseLease)
  whenGranted st $ void (required =<< session pool (rid,lid2) releaseLease)
  assert "released ID cannot be renewed" . (=="released") =<< (leaseStatus =<< acquireFor lid 60)
  final <- finishRun pool opts ms wid rid
  assert "drain completes" (status final=="complete" && liveNode (world final)==Nothing)
  putStrLn "PASS lease/drain race, admission gate and idempotency"
 where whenGranted st io = if st=="granted" then io else pure ()

-- Qualify capacity and expiry independently of drain. A short lease cannot
-- be renewed by retransmitting its original identity after expiry.
checkExpiry :: P.Pool -> DurableOptions -> Machines -> UUID -> IO ()
checkExpiry pool opts ms wid = do
  rid <- newRun pool (opts {leaseCapacity=1}) HappyPath False
  _ <- untilRun pool opts ms wid rid gateOpen
  one <- U4.nextRandom
  two <- U4.nextRandom
  let acquireFor ident n = required =<< session pool (rid,ident,n) acquireLease
  assert "short lease granted" . (=="granted") =<< (leaseStatus =<< acquireFor one 2)
  assert "capacity enforced" . (=="full") =<< (leaseStatus =<< acquireFor two 30)
  threadDelay 2200000
  assert "expired identity not regranted" . (=="expired") =<< (leaseStatus =<< acquireFor one 2)
  assert "expired capacity reclaimed" . (=="granted") =<< (leaseStatus =<< acquireFor two 30)
  void (required =<< session pool rid closeGate)
  void (required =<< session pool (rid,two) releaseLease)
  r <- finishRun pool opts ms wid rid
  assert "expiry fixture releases" (status r=="complete")
  putStrLn "PASS capacity and lease expiry"

-- Deadline authority does not require an active orchestration worker. The
-- independent sweep closes admission; the next worker completes cleanup.
checkDeadline :: P.Pool -> DurableOptions -> Machines -> UUID -> IO ()
checkDeadline pool opts ms wid = do
  rid <- newRun pool (opts {runSeconds=10}) HappyPath False
  _ <- untilRun pool opts ms wid rid gateOpen
  let waitUntilClosed 0 = fail "deadline was not reached"
      waitUntilClosed n = do
        sweepDeadlines pool
        s <- readRun pool rid
        if stopRequested s then pure () else threadDelay 250000 >> waitUntilClosed (n-1)
  waitUntilClosed (60::Int)
  lid <- U4.nextRandom
  v <- required =<< session pool (rid,lid,10) acquireLease
  assert "deadline closes gate" . (=="closed") =<< leaseStatus v
  done <- finishRun pool opts ms wid rid
  assert "deadline cleanup" (status done=="complete" && liveNode (world done)==Nothing)
  putStrLn "PASS independent deadline sweep"

-- Claim the actual Allocate effect and optionally execute its synthetic side
-- effect without ACK, then leave the registered worker. No in-memory World is
-- used when recovering; another registered worker reads only PostgreSQL.
claimAllocate :: P.Pool -> DurableOptions -> Machines -> UUID -> UUID -> IO A.ActivityLease
claimAllocate pool opts ms wid rid = do
  tickRun pool opts ms wid rid  -- bootstrap, Begin, Discover, settle Discover
  _ <- required =<< coordinate pool opts ms rid -- relay Discover
  row <- readRun pool rid
  tickSignal pool opts ms wid (allocationId row) -- creates Allocate
  let store=Ops.productionActivityStore (runWithPool pool)
  xs <- required =<< store.claim (A.ClaimRq wid 1 2 (Just (allocationId row)) ["cmd"] ["cmd"])
  case xs of
    [e] -> do
      cmd <- required (decodeEnvelope e.payload)
      assert "crash fixture targets Allocate" (operation cmd==Allocate)
      pure e
    _ -> fail "expected sole allocation activity"

checkCrash :: P.Pool -> DurableOptions -> Machines -> Bool -> IO ()
checkCrash pool opts ms mutateFirst = do
  rid <- newRun pool opts HappyPath True
  (oldWid,oldEffect) <- withRegistered pool opts $ \wid -> do
    e <- claimAllocate pool opts ms wid rid
    if mutateFirst then void (required =<< deliverSimulation pool ms rid e) else pure ()
    r <- readRun pool rid
    assert "pre-crash external reality" (allocationCalls (world r)==if mutateFirst then 1 else 0)
    pure (wid,e)
  threadDelay 2500000 -- expiry of the actual CT04 lease
  withRegistered pool opts $ \wid -> do
    r <- readRun pool rid
    tickActivity pool opts ms wid rid (allocationId r) -- reclaim; same stable effect key
    after <- readRun pool rid
    assert "exactly one synthetic allocation after replay" (allocationCalls (world after)==1)
    let store=Ops.productionActivityStore (runWithPool pool)
    stale <- store.finish (A.FinishRq oldEffect.effectId oldEffect.leaseId oldWid oldEffect.attempt (A.PermanentFailure "unknown" "stale ACK"))
    assert "stale settlement fenced" (case stale of Left _ -> True; Right _ -> False)
    -- Settle-to-signal relay committed; repeat coordinator without running next
    -- turn. No duplicate signal or receipt can be inserted.
    _ <- required =<< coordinate pool opts ms rid
    v1 <- required =<< session pool rid runView
    _ <- required =<< coordinate pool opts ms rid
    v2 <- required =<< session pool rid runView
    assert "relay count stable" =<< ((==) <$> relayed v1 <*> relayed v2)
  -- New worker generation resumes from committed signal and snapshot.
  withRegistered pool opts $ \wid -> do
    final <- finishRun pool opts ms wid rid
    assert "restart completes without duplicate allocation" (status final=="complete" && allocationCalls (world final)==1 && liveNode (world final)==Nothing)
  putStrLn ("PASS crash/reclaim (side effect committed="<>show mutateFirst<>") and relay restart")
 where
  relayed Nothing = fail "missing run view"
  relayed (Just v) = required (parseEither (withObject "view" (\o -> o .: "relayed")) v :: Either String Int)

checkUnknown :: P.Pool -> DurableOptions -> Machines -> UUID -> IO ()
checkUnknown pool opts ms wid = do
  rid <- newRun pool opts HappyPath True
  e <- claimAllocate pool opts ms wid rid
  _ <- required =<< deliverSimulation pool ms rid e
  let store=Ops.productionActivityStore (runWithPool pool)
  _ <- required =<< store.finish (A.FinishRq e.effectId e.leaseId wid e.attempt (A.PermanentFailure "unknown" "injected ambiguous delivery"))
  final <- finishRun pool opts ms wid rid
  assert "unknown delivery reconciles, no second allocation" (status final=="complete" && allocationCalls (world final)==1 && liveNode (world final)==Nothing)
  putStrLn "PASS terminal ambiguous activity outcome relay"

checkScoped :: P.Pool -> DurableOptions -> Machines -> UUID -> IO ()
checkScoped pool opts ms wid = do
  a <- newRun pool opts NoCapacity True
  b <- newRun pool opts NoCapacity True
  _ <- required =<< coordinate pool opts ms b
  tickRun pool opts ms wid a
  rowB <- readRun pool b
  cb <- required =<< transaction pool (current (allocationMachine ms) (allocationId rowB))
  assert "run A must not consume B's queued Begin" (maybe False ((==0) . revision) cb)
  void (finishRun pool opts ms wid a)
  void (finishRun pool opts ms wid b)
  putStrLn "PASS scoped claims"

main :: IO ()
main = do
  -- Deliberate isolation guard; tests append immutable history and leave one
  -- blocked synthetic allocation. Never use an operational DB.
  db <- getEnv "PGDATABASE"
  allow <- lookupEnv "NDMGR_NM3_TEST"
  assert "use NDMGR_NM3_TEST=1 and a fresh ndmgr_nm3_test* DB" (allow==Just "1" && "ndmgr_nm3_test" `T.isPrefixOf` T.pack db)
  host <- T.pack <$> getEnv "PGHOST"
  user <- T.pack <$> getEnv "PGUSER"
  pass <- T.pack <$> getEnv "PGPASSWORD"
  portStr <- maybe "5432" id <$> lookupEnv "PGPORT"
  port <- maybe (fail "invalid PGPORT") pure (readMaybe portStr)
  impl <- T.pack <$> getEnv "NDMGR_IMPLEMENTATION_ID"
  let conn=CS.connection (C.params [CP.host host, CP.port port, CP.user user, CP.password pass, CP.dbname (T.pack db)])
      cfg=PC.settings [PC.staticConnectionSettings [conn],PC.size 8,PC.acquisitionTimeout 5,PC.agingTimeout 60,PC.idlenessTimeout 300]
      opts=(defaultDurableOptions impl) {pollMs=25,workerLeaseSeconds=2,turnBudget=48}
  bracket (P.acquire cfg) P.release $ \pool -> do
    ms <- prepareDurable pool opts
    withRegistered pool opts $ \wid -> do
      forM_ [minBound..maxBound] (checkScenario pool opts ms wid)
      checkDrain pool opts ms wid
      checkExpiry pool opts ms wid
      checkDeadline pool opts ms wid
      checkUnknown pool opts ms wid
      checkScoped pool opts ms wid
    checkCrash pool opts ms False
    checkCrash pool opts ms True
    putStrLn "NM-3 durable regression completed"
