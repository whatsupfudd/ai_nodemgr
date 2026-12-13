-- Read-only acceptance diagnostics. Run on the dedicated test DB.
SELECT run_id,scenario,status,gate_open,stop_requested,world,reason
FROM nodemgr.sim_run ORDER BY created_at DESC;
SELECT r.run_id, i.machine_name,i.status,i.revision,s.ctx
FROM nodemgr.sim_run r JOIN hfsm.instance i ON i.id IN(r.allocation_id,r.runtime_id)
JOIN hfsm.snapshot s ON s.id=i.current_snapshot_id ORDER BY r.created_at,i.machine_name;
SELECT r.run_id,o.id,o.status,o.effect_key,o.attempts,o.failure_class,
       c.observation,rr.signal_id
FROM nodemgr.sim_run r JOIN hfsm.outbox o ON o.instance_id IN(r.allocation_id,r.runtime_id)
LEFT JOIN nodemgr.sim_receipt c ON c.effect_id=o.id
LEFT JOIN nodemgr.outcome_relay rr ON rr.effect_id=o.id ORDER BY r.created_at,o.uid;
-- All counts below must be zero after the acceptance suite. Blocked runs can
-- intentionally retain synthetic nodes or pending outbox records.
SELECT 'complete_with_live_world' AS invariant,count(*) AS violations
FROM nodemgr.sim_run WHERE status='complete' AND (world->'liveNode'<>'null'::jsonb OR world->>'runtimeStage'<>'NoRuntime')
UNION ALL SELECT 'gate_open_after_stop',count(*) FROM nodemgr.sim_run WHERE gate_open AND (stop_requested OR status<>'active')
UNION ALL SELECT 'relay_without_matching_signal',count(*) FROM nodemgr.outcome_relay rr
JOIN hfsm.outbox o ON o.id=rr.effect_id JOIN hfsm.signal s ON s.id=rr.signal_id
WHERE s.instance_id<>o.instance_id OR s.dedupe_key IS DISTINCT FROM 'ndmgr/outcome/'||o.id::text
UNION ALL SELECT 'sim_receipt_wrong_owner',count(*) FROM nodemgr.sim_receipt c JOIN nodemgr.sim_run r ON r.run_id=c.run_id JOIN hfsm.outbox o ON o.id=c.effect_id
WHERE o.instance_id<>c.instance_id OR c.instance_id NOT IN(r.allocation_id,r.runtime_id) OR c.effect_key<>o.effect_key;
