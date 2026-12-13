-- NM-3: apply once after WfOrch CT-01..CT-06 migrations 001..004.
-- Transaction and migration ledger owned by deployment tooling. PostgreSQL 16+.
CREATE SCHEMA nodemgr;
INSERT INTO hfsm.tenant(id,tenant_key,max_active_instances,max_pending_signals,max_signal_inflight,max_activity_inflight,max_signal_attempts)
 VALUES ('00000000-0000-0000-0000-000000000300','ndmgr-nm3-simulation',512,2048,16,16,8);
INSERT INTO hfsm.concurrency_group(tenant_id,group_key,max_signals,max_activities)
 VALUES ('00000000-0000-0000-0000-000000000300','default',16,16);

-- Stable request ID reserves BOTH instance IDs before any effect. No FK to
-- hfsm.instance until bootstrap, because the identities precede creation.
CREATE TABLE nodemgr.sim_run (
 run_id uuid PRIMARY KEY CHECK(run_id <> '00000000-0000-0000-0000-000000000000'),
 allocation_id uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
 allocation_snapshot uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
 runtime_id uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
 runtime_snapshot uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
 scenario text NOT NULL CHECK(scenario IN ('HappyPath','NoCapacity','AllocationRejected','AcquireLostCreated','AcquireLostAbsent','DelayedAvailability','ModelLoadFailure','ReleaseLost','ReleaseLostStillPresent','StopLost','ProviderOutage','CancelBeforeRuntime')),
 auto_stop boolean NOT NULL,
 world jsonb NOT NULL DEFAULT '{"liveNode":null,"runtimeStage":"NoRuntime","allocationCalls":0,"releaseCalls":0,"inspectCalls":0,"stopCalls":0,"operationCalls":0}'::jsonb CHECK(jsonb_typeof(world)='object'),
 status text NOT NULL DEFAULT 'active' CHECK(status IN ('active','complete','blocked')),
 stop_requested boolean NOT NULL DEFAULT false,
 gate_open boolean NOT NULL DEFAULT false,
 capacity int NOT NULL CHECK(capacity BETWEEN 1 AND 64),
 max_turns int NOT NULL CHECK(max_turns BETWEEN 16 AND 256),
 deadline timestamptz NOT NULL,
 cleanup_deadline timestamptz NOT NULL CHECK(cleanup_deadline>deadline),
 reason text,
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 next_tick timestamptz NOT NULL DEFAULT clock_timestamp(),
 CHECK(allocation_id<>runtime_id),
 CHECK(NOT gate_open OR (status='active' AND NOT stop_requested AND NOT auto_stop))
);
CREATE INDEX sim_run_due ON nodemgr.sim_run(next_tick,run_id) WHERE status='active';

-- Independent simulated provider journal. Updating world and appending the
-- receipt happens in one transaction; retry with same effect key is read-only.
CREATE TABLE nodemgr.sim_receipt (
 effect_id uuid PRIMARY KEY REFERENCES hfsm.outbox(id),
 effect_key text NOT NULL UNIQUE,
 run_id uuid NOT NULL REFERENCES nodemgr.sim_run(run_id),
 instance_id uuid NOT NULL REFERENCES hfsm.instance(id),
 command jsonb NOT NULL,
 observation jsonb NOT NULL,
 recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
-- Relaying the outcome and recording its signal ID is a single SQL transaction.
CREATE TABLE nodemgr.outcome_relay (
 effect_id uuid PRIMARY KEY REFERENCES hfsm.outbox(id),
 run_id uuid NOT NULL REFERENCES nodemgr.sim_run(run_id),
 signal_id uuid NOT NULL UNIQUE REFERENCES hfsm.signal(id),
 recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER sim_receipt_immutable BEFORE UPDATE OR DELETE ON nodemgr.sim_receipt
 FOR EACH ROW EXECUTE FUNCTION hfsm.reject_history_mutation();
CREATE TRIGGER outcome_relay_immutable BEFORE UPDATE OR DELETE ON nodemgr.outcome_relay
 FOR EACH ROW EXECUTE FUNCTION hfsm.reject_history_mutation();

-- Lease IDs are not recycled; retry an acquire with the same ID and duration
-- to recover its original expiry. Never extend an expired/released lease.
CREATE TABLE nodemgr.runtime_lease (
 run_id uuid NOT NULL REFERENCES nodemgr.sim_run(run_id),
 lease_id uuid NOT NULL,
 requested_seconds int NOT NULL CHECK(requested_seconds BETWEEN 1 AND 3600),
 expires_at timestamptz NOT NULL,
 released_at timestamptz,
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(run_id,lease_id), CHECK(expires_at>created_at)
);
CREATE INDEX runtime_lease_active ON nodemgr.runtime_lease(run_id,expires_at) WHERE released_at IS NULL;

CREATE FUNCTION nodemgr.acquire_lease(p_run uuid,p_lease uuid,p_seconds int)
 RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r nodemgr.sim_run%ROWTYPE; l nodemgr.runtime_lease%ROWTYPE; n timestamptz; until_at timestamptz;
BEGIN
 SELECT * INTO r FROM nodemgr.sim_run WHERE run_id=p_run FOR UPDATE;
 IF NOT FOUND THEN RETURN jsonb_build_object('status','missing'); END IF;
 n:=clock_timestamp();
 IF p_seconds NOT BETWEEN 1 AND 3600 OR p_lease='00000000-0000-0000-0000-000000000000' THEN
   RETURN jsonb_build_object('status','invalid'); END IF;
 SELECT * INTO l FROM nodemgr.runtime_lease WHERE run_id=p_run AND lease_id=p_lease;
 IF FOUND THEN
   IF l.requested_seconds<>p_seconds THEN RETURN jsonb_build_object('status','conflict'); END IF;
   RETURN jsonb_build_object('status',CASE WHEN l.released_at IS NOT NULL THEN 'released' WHEN l.expires_at<=n THEN 'expired' ELSE 'existing' END,'expiresAt',l.expires_at);
 END IF;
 IF r.status<>'active' OR NOT r.gate_open OR r.stop_requested OR n>=r.deadline THEN
   RETURN jsonb_build_object('status','closed'); END IF;
 IF (SELECT count(*) FROM nodemgr.runtime_lease WHERE run_id=p_run AND released_at IS NULL AND expires_at>n)>=r.capacity THEN
   RETURN jsonb_build_object('status','full'); END IF;
 until_at:=least(n+make_interval(secs=>p_seconds),r.deadline);
 INSERT INTO nodemgr.runtime_lease(run_id,lease_id,requested_seconds,expires_at,created_at)
 VALUES(p_run,p_lease,p_seconds,until_at,n);
 RETURN jsonb_build_object('status','granted','expiresAt',until_at);
END $$;
CREATE FUNCTION nodemgr.release_lease(p_run uuid,p_lease uuid)
 RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
 PERFORM 1 FROM nodemgr.sim_run WHERE run_id=p_run FOR UPDATE;
 IF NOT FOUND THEN RETURN false; END IF;
 UPDATE nodemgr.runtime_lease SET released_at=coalesce(released_at,clock_timestamp())
 WHERE run_id=p_run AND lease_id=p_lease;
 RETURN FOUND;
END $$;
CREATE FUNCTION nodemgr.request_stop(p_run uuid) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
 UPDATE nodemgr.sim_run SET stop_requested=true,gate_open=false,next_tick=CASE WHEN stop_requested THEN next_tick ELSE clock_timestamp() END
 WHERE run_id=p_run;
 RETURN FOUND;
END $$;
-- No destructive cleanup of unresolved rows, no fake provider confirmations.
-- All tables/functions owned by trusted service roles; grant explicitly as needed.
REVOKE ALL ON SCHEMA nodemgr FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA nodemgr FROM PUBLIC;
