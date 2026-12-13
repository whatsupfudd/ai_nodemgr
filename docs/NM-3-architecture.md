# NM-3 — Durable execution integration

## 1. Architectural scope

Use the actual WfOrch machine family produced in NM-1/NM-2. Do not change its states, signals, reactions, handoffs, machine names, codecs or versions in this milestone. `NdMgr.Workflow.Machines` is the only machine source. The pure NM-2 harness remains useful for fast tests but is not the durable execution path. No AiSrvAdmin change (NM-WF-D16 deferred). No new general-purpose FSM engine or message broker.

### Dependencies and reviewed contracts

Baseline: [ai_wrkforch 6b48b234](https://github.com/whatsupfudd/ai_wrkforch/commit/6b48b234984d343b2f3c129a440ee418a7ec636b), package `wforch`. Reviewed modules: `Operations.Postgres`, `Operations.Types`, `Operations.Runtime`, `Store.Postgres.Types`, `Store.Postgres.Transaction`, `History.Release`, `Activity.Worker`, `Activity.Types`, `Activity.Policy`, `Runtime.Engine.Worker`, `Runtime.Engine.Step`, `Store.Postgres.Activity.Statements`, SQL migrations 001–004. The actual source exports `productionStoreForInstance`. The production store and activity claim wrappers retain CT-06 admission, CT-03 fencing and CT-04 attempts. The runtime emits generic `{"kind":"cmd","payload":<typed command>}`. CT-06 capability names are `hfsm:signal` and `activity:cmd`. The managed enqueue SQL function is `hfsm.ops_enqueue_signal` with eleven arguments, including expected release and ready time. `createInstanceTx` uses CT-06 tenant/group insert triggers when transaction-local configuration is set.

## 2. Execution and authority boundaries

| Domain | Authority |
|---|---|
| Current allocation/runtime control phase, pending command, historical transitions | WfOrch instance + snapshot + steps |
| Effect intent, attempts, settlement, failure classification | WfOrch outbox + activity_attempt |
| Reserved allocation and runtime IDs, immutable start request/policy parameters | nodemgr.sim_run |
| Synthetic external reality | nodemgr.sim_run.world, only mutated by the simulated provider transaction |
| Stable effect receipt | nodemgr.sim_receipt |
| Outcome relay admission | nodemgr.outcome_relay + hfsm.signal |
| Admission/draining and lease capacity/expiry | nodemgr.sim_run gate + runtime_lease |
| Production AI request/result | AI Server, not yet connected |

No duplicate copy of the WfOrch control phase is stored in the domain table. The gate is a domain authority, not an eventually consistent copy of the workflow state. The gate can open only after the coordinator observes `RReady`; it closes under the same run lock used for acquisition **before** a Stop signal is admitted. Since only the coordinator sends Stop and the trusted worker owns outcomes, a stale read of Ready does not reopen an already closed gate. This milestone trusts the service/database boundary and does not allow arbitrary external signals.

## 3. Execution topology

```text
Host FUDD startup → existing pool → validate/compile/register both releases
                                → bracket supervised worker around Warp
  POST run → reserve run UUID + two stable workflow/snapshot UUID pairs
                                ↓
                 Coordinator (short transaction, run row lock)
           ┌── create instance + Begin via CT06 managed enqueue ──┐
           │                                                      │
           ▼                                                      │
   instance-scoped CT06 signal worker → atomic WfOrch commitTurn    │
           │                                                      │
           ▼                                                      │
   instance-scoped CT06 activity worker → synthetic provider TX    │
           │                   world + immutable receipt            │
           ▼                                                      │
   fenced WfOrch settlement → terminal outbox → atomic relay ──────┘
```

Both machines are compiled and validated at startup. `registerPinnedRelease` requires an immutable executable identifier at least 12 characters, supplied from CI. It must identify the reaction functions/codecs/build, not merely the structural graph hash or a deployment name. An incompatible build or release registration fails startup; no migration or overwrite is attempted. Deployment of changed machine semantics requires a new version or explicit WfOrch migration. During this qualification phase, use an isolated database per incompatible build. A shared DB can host other WfOrch tenants, but the signal claims must be explicitly instance-filtered. Upstream CT-06 global housekeeping (exhausted signals/cancelled effects reaping) still runs, even with scoped claims; this is not tenant isolation.

### Worker policy

A supervised worker uses a fresh worker UUID, registers with CT-06 and maintains a heartbeat via `withRegisteredWorker`. One signal and one activity per run/instance tick; small batches and polling reduce starvation. `dueRuns` ordered by next tick, with configurable batch cap and polling period. `tickRun` is also used directly by qualification tests. The worker loop does not use the global unfiltered `runSignalWorker`/`runActivityWorker` helper because the signal registry is homogeneous and other workflows may exist. It instead uses the same production stores through `runTick` with an instance filter. Registration and linked worker lifetime are bracketed. Worker error causes the host to fail rather than silently continue accepting runs without progress. Ordinary database outages require supervisor restart. No real GPU provider can be enabled by config.

The implementation uses one sequential supervisor per host; the short synthetic transactions make that suitable for this milestone. Multiple processes can run against the same compatible schema and releases; coordinator run locks serialize domain decisions and WfOrch fences worker claims. Throughput, fairness under high contention, separate cleanup worker pools, cancellation of in-flight HTTP operations and multi-process kill/recovery must be qualified before real providers are enabled. WfOrch's activity `runTick` internally forks delivery tasks: host cancellation does not certify those child threads were interrupted; the synthetic receipt/fence remains authoritative. Do not assume that will cancel real external effects.

## 4. Run lifecycle and atomic bootstrap

`POST runs` accepts a caller-supplied non-nil UUID, scenario, and auto-stop mode. A duplicate UUID with the identical input returns the same run. Conflicting scenario or mode rejects; original capacity, deadlines and budget are not changed on retries. The run transaction reserves IDs for both machines before any activity. The coordinator locks that run, invokes `createInstanceTx` with the reserved UUIDs, sets the CT-06 tenant/group transaction-local settings, and invokes managed enqueue for Begin in the same transaction. A crash before commit leaves no half-created workflow. A crash after commit does not create a duplicate instance. The runtime is created only after allocation is confirmed, with that synthetic node identity as input. Allocation and runtime remain independent WfOrch instances (no implicit parent-child join), related through their domain run.

A stop request before bootstrap completes without effects. During allocation/loading, cancellation closes future admission and waits for existing effects and reconciliation; it does not pretend to undo in-flight commands. When runtime is qualified, auto-stop initiates drain immediately. A manual run opens admission and stays Ready until a stop request or deadline. Once all leases have been released/expired, Stop is enqueued exactly once for the observed stable revision. `RDrainBlocked`/`ADrainBlocked` can retry with a new revision-scoped Stop, only after checking preconditions. Runtime terminal and no leases precede allocation drain. `complete` requires both existing machines to be terminal and synthetic world empty, or a stop before any bootstrap. A run may be `complete` with an unsuccessful model qualification/no capacity; inspect workflow status/phase, context fault and synthetic world to distinguish outcome from cleanup completion. `blocked` means unresolved responsibility requiring inspection; it is not evidence of release.

## 5. Effect execution and lost acknowledgements

A provider receives WfOrch `ActivityLease`, extracts typed command from the actual `cmd` envelope, locks the owning run then the leased outbox row, verifies stable key, instance, attempt, lease token and expiry, checks current pending command and no pending signal, then interprets the previous NM-2 synthetic provider. Mutation of `world` and insertion of `sim_receipt(effect_id, effect_key, run_id, instance_id, command, observation)` are atomic. A re-delivery with the same stable effect key returns the original receipt, never executes the command twice. An old worker that loses its fence cannot create a new synthetic receipt. WfOrch settlement occurs in a separate fenced transaction. Thus the process may crash after synthetic provider commit but before WfOrch settlement without duplicating the simulated allocation.

**This exactly-once synthetic-provider property is not transferable to an arbitrary external API.** `supportsIdempotency=True` is justified only by this fully transactional synthetic provider. In NM-4/NM-5 the generic command dispatcher must advertise false unless every command admitted under that kind has a qualified stable-key guarantee, or WfOrch is extended for operation-specific replay safety. External allocation timeout or expired worker cannot justify blindly repeating a paid request.

The relay reads only terminal `done`/`failed` outbox rows for this run whose effect ID is not yet in `outcome_relay`. It validates the effect against the current sole pending command. `done` decodes the typed observation; `failed` conservatively becomes `OutcomeUnknown`, regardless of failure class. It uses CT-06 `ops_enqueue_signal` with exact release identity, correlation run UUID and causation effect UUID, and inserts `outcome_relay` in the same transaction. This avoids the crash gap between enqueue and receipt. There is no high-watermark cursor and no process-local delivery bookkeeping. OutcomeUnknown transitions enter the appropriate reconciliation route; a terminal failed drain is retried only after re-establishing the drain precondition. Invalid receipt or invariant failure rolls back the transaction and fails the supervised host; no fabricated observation is injected. The run remains inspectable for manual diagnosis.

## 6. Leases and admission

This milestone uses one synthetic runtime per run. `runtime_lease` has a composite key `(run_id, lease_id)`; lease IDs are not recycled. Acquire/release/close all serialize on the run row. Database time determines expiry. Acquire validates requested duration, checks gate/deadline and capacity, caps expiry at absolute run deadline and records original requested duration. Retransmission returns original expiry and status rather than renewing. After gate closes, existing leases remain valid until expiry or explicit release, but new IDs are rejected. Expired and released leases cannot be resurrected. Acquire returns `granted`, `existing`, `released`, `expired`, `conflict`, `closed`, `full`, `invalid` or `missing`. Release is idempotent. There is no real inference session credential or active-stream cancellation yet. A production runtime must bind a lease to identity, authorize invocation, and handle admitted in-flight requests separately; expiry alone is insufficient evidence that GPU execution stopped.

The synthetic provider checks closed gate and zero active leases again before drain, stop or release. A lease transaction can never pass after drain authority has closed the gate. In-flight domain operations share the same run lock, not a WfOrch activity lease. Expiry is calculated using DB time, not process-local time.

## 7. Deadlines and reconciliation

Absolute `deadline` closes admission, `cleanup_deadline` allows a bounded additional interval to finish reconciliation/cleanup. The coordinator also checks a run-level turn budget. `sweepDeadlines` can run independently of the control worker and closes expired gates without pretending to release infrastructure. `acquire_lease` refuses new leases after deadline even if the sweep is unavailable. If cleanup deadline or turn budget is exhausted, mark `blocked`, close gate and preserve world/history. A provider outage may intentionally leave an unresolved synthetic allocation. No arbitrary force-delete or workflow `cancelInstance` is used. `inventoryAudit` exposes unresolved runs, outstanding effects, deadline anomalies and completed runs with residual synthetic resources. SQL diagnostics provide evidence cross-checks.

Turn budget is a bound at coordinator checkpoints, not a hard distributed revision limit: a racing already admitted WfOrch turn may settle after blocking. The synthetic provider rechecks status and cleanup deadline under the run lock, so it cannot create new simulated effects after a block is committed. A blocked run is not automatically redriven or resumed; future operational redrive must reconcile and authorise further actions. This is deliberate simulation-only behavior. NM-5 must implement real provider inventory reconciliation and provider-side lifetime/spending limits or an independent emergency reconciler; a PostgreSQL-only deadline sweep cannot control a cloud provider during DB/network outages. No actual expenditure accounting exists yet; no resource is billed in NM-3.

## 8. Qualification matrix

| Test | Acceptance invariant |
|---|---|
| Twelve baseline scenarios | Actual DB-backed workflows finish/reject or explicitly block on outage, no duplicate synthetic allocation |
| Same request ID | Same run/limits; differing scenario/mode refused |
| Crash before provider transaction | Activity claim expires; later worker executes exactly once |
| Crash after provider transaction before settlement | Same stable key replays receipt; one allocation only |
| Stale activity acknowledgement | Rejected by WfOrch fence |
| Relay before next turn | Repeated relay does not enqueue twice; fresh worker advances committed input |
| Terminal uncertain activity | OutcomeUnknown reaches reconciliation; no second allocation |
| Lease vs stop race | No new lease after gate closure, no teardown during live lease |
| Capacity/expiry | Capacity enforced; expiry frees slot; expired IDs not regranted |
| Independent deadline sweep | Admission closes without worker driving lifecycle; restart drains |
| Scoped claims | Another run's pending signal is not consumed by target run tick |
| SQL inspection | No completed run with resources, no invalid relay linkage, no admission after closure |

Tests simulate worker disappearance by withholding actual fenced settlements and registering new workers after lease expiry, not by killing a separate process. See integration guide for additional host-level kill tests. All tests need team-side GHC/PostgreSQL execution. NM-3 does not claim provider-level operational qualification.

## 9. Open points for NM-4/NM-5

- Actual static runtime, model artefact identity, deployment-to-runtime mapping and AI Server adapter belong to NM-4.
- Generic `cmd` provider-kind replay safety requires further attention when real providers are added; the simulation guarantee is purposely isolated.
- Durable real operation intent/receipt and independent inventory reconciliation with provider ownership tags, provider-enforced expiry/financial limits belong to NM-5. Do not lift the simulated `World` into an external provider adapter.
- Heterogeneous worker registry, general WfOrch timer integration, per-kind dispatch, notification wakeups, and separate priority pools are not needed to qualify these two machines. Current schedule uses persisted due times and DB server clocks, not WfOrch timer delivery.
- User authorization, secure credential references, tenant-scoped API ownership and rate limits remain prerequisites for broader exposure; no new auth framework is introduced. Trusted internal simulation endpoints only.
- AiSrvAdmin integration intentionally deferred. Inventory endpoint is service-level development inspection, not a Wapp change.
