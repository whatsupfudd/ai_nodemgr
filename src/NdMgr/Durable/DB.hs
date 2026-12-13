{-# LANGUAGE QuasiQuotes, OverloadedStrings, OverloadedRecordDot, DuplicateRecordFields #-}
module NdMgr.Durable.DB where
import Control.Monad (unless)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Data.Aeson (Value, FromJSON, Result(..), fromJSON, toJSON)
import Data.Int (Int32, Int64)
import Data.Text (Text)
import qualified Data.Text as T
import Data.UUID (UUID)
import Data.Time (UTCTime)
import qualified Data.Vector as V
import qualified Hasql.Pool as P
import qualified Hasql.Session as H
import qualified Hasql.Transaction as Tx
import qualified Hasql.Transaction.Sessions as TS
import Hasql.Statement (Statement)
import Hasql.TH (singletonStatement, maybeStatement, resultlessStatement, vectorStatement)
import NdMgr.Durable.Types
import NdMgr.Workflow.Types (Signal)
import WfOrch.Runtime.Registry (machineKeyOf, MachineKey(..))
import WfOrch.Core.Name (machineNameText)
import WfOrch.Core.Version (machineVersionText)
import WfOrch.Core.Digest (specDigestText)
import NdMgr.Workflow.Machines (Machine)

type DB a = ExceptT Text Tx.Transaction a
query :: a -> Statement a b -> DB b
query x s = lift (Tx.statement x s)
require :: Text -> Maybe a -> DB a
require msg = maybe (throwE msg) pure
ensure :: Bool -> Text -> DB ()
ensure b msg = unless b (throwE msg)
decode :: FromJSON a => Value -> DB a
decode v = case fromJSON v of Success a -> pure a; Error e -> throwE (T.pack e)
transaction :: P.Pool -> DB a -> IO (Either Text a)
transaction pool action = do
  rez <- P.use pool $ TS.transactionNoRetry TS.ReadCommitted TS.Write $ do
    r <- runExceptT action
    case r of Left _ -> Tx.condemn; Right _ -> pure ()
    pure r
  pure $ either (Left . T.pack . show) id rez

session :: P.Pool -> a -> Statement a b -> IO (Either Text b)
session pool x s = fmap (either (Left . T.pack . show) Right) (P.use pool (H.statement x s))

-- Start requests are idempotent only for the same input. Options are captured
-- on first admission; retransmission never changes existing limits/deadlines.
insertRun :: Statement (UUID,Text,Bool,Int32,Int32,Int32,Int32) ()
insertRun = [resultlessStatement|
 INSERT INTO nodemgr.sim_run (run_id,scenario,auto_stop,capacity,max_turns,deadline,cleanup_deadline)
 VALUES($1 :: uuid,$2 :: text,$3 :: bool,$4 :: int4,$5 :: int4,
   clock_timestamp()+make_interval(secs => $6 :: int4),clock_timestamp()+make_interval(secs => $6 :: int4+$7 :: int4))
 ON CONFLICT (run_id) DO NOTHING
|]
lockRunS :: Statement UUID (Maybe Value)
lockRunS = [maybeStatement| SELECT to_jsonb(r)::jsonb FROM nodemgr.sim_run r WHERE run_id=$1 :: uuid FOR UPDATE |]
lockRun :: UUID -> DB RunRow
lockRun ident = query ident lockRunS >>= require "run not found" >>= decode

runView :: Statement UUID (Maybe Value)
runView = [maybeStatement|
 SELECT jsonb_build_object('run',to_jsonb(r),'allocation',
   (SELECT jsonb_build_object('status',i.status,'revision',i.revision,'stateRef',i.current_state_ref,'context',s.ctx)
      FROM hfsm.instance i JOIN hfsm.snapshot s ON s.id=i.current_snapshot_id WHERE i.id=r.allocation_id),
   'runtime',(SELECT jsonb_build_object('status',i.status,'revision',i.revision,'stateRef',i.current_state_ref,'context',s.ctx)
      FROM hfsm.instance i JOIN hfsm.snapshot s ON s.id=i.current_snapshot_id WHERE i.id=r.runtime_id),
   'receipts',(SELECT count(*) FROM nodemgr.sim_receipt c WHERE c.run_id=r.run_id),
   'relayed',(SELECT count(*) FROM nodemgr.outcome_relay c WHERE c.run_id=r.run_id),
   'activeLeases',(SELECT count(*) FROM nodemgr.runtime_lease l WHERE l.run_id=r.run_id AND l.released_at IS NULL AND l.expires_at>clock_timestamp()))::jsonb
 FROM nodemgr.sim_run r WHERE r.run_id=$1 :: uuid
|]
dueRuns :: Statement Int32 (V.Vector UUID)
dueRuns = [vectorStatement|
 SELECT run_id::uuid FROM nodemgr.sim_run WHERE status='active' AND next_tick<=clock_timestamp()
 ORDER BY next_tick,run_id LIMIT $1 :: int4
|]
schedule :: Statement (UUID,Int32) ()
schedule = [resultlessStatement|
 UPDATE nodemgr.sim_run SET next_tick=clock_timestamp()+($2 :: int4*interval '1 millisecond') WHERE run_id=$1 :: uuid
|]
setState :: Statement (UUID,Text,Maybe Text) ()
setState = [resultlessStatement|
 UPDATE nodemgr.sim_run SET status=$2 :: text,reason=$3 :: text?,gate_open=false,stop_requested=true WHERE run_id=$1 :: uuid
|]
closeGate :: Statement UUID Bool
closeGate = [singletonStatement| SELECT nodemgr.request_stop($1 :: uuid)::bool |]
openGate :: Statement UUID ()
openGate = [resultlessStatement|
 UPDATE nodemgr.sim_run SET gate_open=true WHERE run_id=$1 :: uuid AND status='active' AND NOT stop_requested AND NOT auto_stop AND deadline>clock_timestamp()
|]
activeLeases :: Statement UUID Int64
activeLeases = [singletonStatement|
 SELECT count(*)::int8 FROM nodemgr.runtime_lease WHERE run_id=$1 :: uuid AND released_at IS NULL AND expires_at>clock_timestamp()
|]
acquireLease :: Statement (UUID,UUID,Int32) Value
acquireLease = [singletonStatement| SELECT nodemgr.acquire_lease($1 :: uuid,$2 :: uuid,$3 :: int4)::jsonb |]
releaseLease :: Statement (UUID,UUID) Bool
releaseLease = [singletonStatement| SELECT nodemgr.release_lease($1 :: uuid,$2 :: uuid)::bool |]
nowS :: Statement () UTCTime
nowS = [singletonStatement| SELECT clock_timestamp()::timestamptz |]

-- Use CT06 managed enqueue inside the SAME transaction as domain relay/intent.
-- This is the SQL function used by Operations.Postgres.enqueueWithPolicy.
enqueueS :: Statement (UUID,Value,Text,UUID,Maybe UUID,Text) UUID
enqueueS = [singletonStatement|
 SELECT hfsm.ops_enqueue_signal($1 :: uuid,gen_random_uuid(),$2 :: jsonb,NULL::jsonb,$3 :: text,
   0::smallint,$4 :: uuid,$5 :: uuid? ,NULL::text,$6 :: text,clock_timestamp())::uuid
|]
releaseText :: Machine -> Text
releaseText m = let k=machineKeyOf m in machineNameText k.name<>"@"<>machineVersionText k.version<>"#"<>specDigestText k.digest
enqueue :: UUID -> UUID -> Machine -> Text -> Maybe UUID -> Signal -> DB UUID
enqueue run inst m key cause sig = query (inst,toJSON sig,key,run,cause,releaseText m) enqueueS

setTenant :: Statement () Text
setTenant = [singletonStatement| SELECT set_config('hfsm.tenant_id','00000000-0000-0000-0000-000000000300',true)::text |]
setGroup :: Statement () Text
setGroup = [singletonStatement| SELECT set_config('hfsm.group_key','default',true)::text |]

-- Snapshot read, no second source of lifecycle state.
instanceView :: Statement UUID (Maybe (Text,Int64,Int64,Value,Text,Text,Text,Bool,Bool))
instanceView = [maybeStatement|
 SELECT i.status::text,i.current_state_ref::int8,i.revision::int8,s.ctx::jsonb,
   i.machine_name::text,i.machine_version::text,i.spec_digest::text,
   EXISTS(SELECT 1 FROM hfsm.signal q WHERE q.instance_id=i.id AND q.status IN ('entered','leased'))::bool,
   EXISTS(SELECT 1 FROM hfsm.signal q WHERE q.instance_id=i.id AND q.status IN ('failed','rejected'))::bool
 FROM hfsm.instance i JOIN hfsm.snapshot s ON s.id=i.current_snapshot_id WHERE i.id=$1 :: uuid
|]
terminalEffects :: Statement (UUID,UUID) (V.Vector (UUID,UUID,Value,Text,Maybe Value))
terminalEffects = [vectorStatement|
 SELECT o.id::uuid,o.instance_id::uuid,o.payload::jsonb,o.status::text,o.result::jsonb?
 FROM hfsm.outbox o LEFT JOIN nodemgr.outcome_relay r ON r.effect_id=o.id
 WHERE o.instance_id IN ($1 :: uuid,$2 :: uuid) AND o.status IN ('done','failed') AND r.effect_id IS NULL
 ORDER BY o.uid LIMIT 4
|]
recordRelay :: Statement (UUID,UUID,UUID) ()
recordRelay = [resultlessStatement|
 INSERT INTO nodemgr.outcome_relay (effect_id,run_id,signal_id) VALUES($1 :: uuid,$2 :: uuid,$3 :: uuid)
|]
-- The synthetic provider transaction also verifies the current outbox fence.
-- The row lock prevents a new claim/settlement while the simulated effect commits.
lockEffect :: Statement (UUID,UUID,UUID,Text,Int32) (Maybe Value)
lockEffect = [maybeStatement|
 SELECT o.payload::jsonb FROM hfsm.outbox o WHERE o.id=$1 :: uuid AND o.instance_id=$2 :: uuid
 AND o.lease_id=$3 :: uuid AND o.effect_key=$4 :: text AND o.attempts=$5 :: int4
 AND o.status='leased' AND o.lease_until>clock_timestamp() FOR UPDATE
|]
lookupReceipt :: Statement UUID (Maybe (Text,UUID,UUID,Value,Value))
lookupReceipt = [maybeStatement|
 SELECT effect_key::text,run_id::uuid,instance_id::uuid,command::jsonb,observation::jsonb
 FROM nodemgr.sim_receipt WHERE effect_id=$1 :: uuid
|]
recordReceipt :: Statement (UUID,Text,UUID,UUID,Value,Value) ()
recordReceipt = [resultlessStatement|
 INSERT INTO nodemgr.sim_receipt (effect_id,effect_key,run_id,instance_id,command,observation)
 VALUES($1 :: uuid,$2 :: text,$3 :: uuid,$4 :: uuid,$5 :: jsonb,$6 :: jsonb)
|]
updateWorld :: Statement (UUID,Value) ()
updateWorld = [resultlessStatement| UPDATE nodemgr.sim_run SET world=$2 :: jsonb WHERE run_id=$1 :: uuid |]

-- Independent deadline sweep: can also be called from a separate trusted
-- supervisor when the worker loop is stopped. Never claims resource absence.
expireGates :: Statement () ()
expireGates = [resultlessStatement|
 UPDATE nodemgr.sim_run SET gate_open=false,stop_requested=true,next_tick=clock_timestamp()
 WHERE status='active' AND NOT stop_requested AND deadline<=clock_timestamp()
|]

-- Independent, read-only synthetic inventory reconciliation. Blocked is
-- unresolved responsibility, NOT evidence of absence. No provider calls here.
inventoryAudit :: Statement () Value
inventoryAudit = [singletonStatement|
 SELECT jsonb_build_object('mode','simulation-only','observedAt',clock_timestamp(),
 'blocked',coalesce((SELECT jsonb_agg(jsonb_build_object('runId',r.run_id,'reason',r.reason,'world',r.world))
     FROM nodemgr.sim_run r WHERE r.status='blocked'),'[]'::jsonb),
 'completeWithResources',coalesce((SELECT jsonb_agg(r.run_id) FROM nodemgr.sim_run r WHERE r.status='complete'
     AND (r.world->'liveNode'<>'null'::jsonb OR r.world->>'runtimeStage'<>'NoRuntime')),'[]'::jsonb),
 'expiredUnclosed',coalesce((SELECT jsonb_agg(r.run_id) FROM nodemgr.sim_run r WHERE r.status='active'
     AND NOT r.stop_requested AND r.deadline<=clock_timestamp()),'[]'::jsonb),
 'outstandingEffects', (SELECT count(*) FROM hfsm.outbox o JOIN nodemgr.sim_run r
     ON o.instance_id IN(r.allocation_id,r.runtime_id) WHERE o.status IN ('ready','leased')))::jsonb
|]
