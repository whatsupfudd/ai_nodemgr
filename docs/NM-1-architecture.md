# NM-1 — Architecture and WfOrch qualification

Status: implementation and source-level qualification deliverable; build/run qualification pending team environment. Naming: `NdMgr` module namespace, `ai_nodemgr` repo nickname; no padded workstream numbers.

## Decisions and implementation boundaries

The previously approved decision identifiers NM-WF-D01 through NM-WF-D15 are retained unchanged for traceability. New workstream names use NM-1, NM-2, etc. without padding. NM-WF-D16 is **deferred**, not rejected; AiSrvAdmin is not modified or planned in detail in this release.

| Decision | Application in this release |
|---|---|
| NM-WF-D01 WfOrch as durable control engine | Compile, validate and register actual WfOrch machine specs; exercise its pure `planStep` in NM-2. Durable runtime integration in NM-3. |
| NM-WF-D02 no duplicate workflow runtime | No independent transition dispatcher or generic Store implementation. Simulation cursor only applies planner results in memory. |
| NM-WF-D03 separate lifecycles | Separate allocation and runtime specs. Sessions, cache and qualification later. |
| NM-WF-D04 CT-04 activities | Typed commands and generic envelope decoded in simulator; actual worker delivery deferred to NM-3. |
| NM-WF-D05 explicit uncertainty | Acquire/release/stop reconciliation states. No blind reallocation. |
| NM-WF-D06 direct inference path | No inference streaming in WfOrch; no inference engine calls yet. |
| NM-WF-D07 native lease transactions | Pure admission-gate contract/test, not SQL. |
| NM-WF-D08 separate persistence | AI Server owns logical grants and request outcomes; NdMgr owns physical identity, lease/budget and observations; WfOrch owns its turns/effects. No SQL until NM-3. |
| NM-WF-D09 CT-06 production APIs | Planned for NM-3; no unsupervised worker enabled in NM-1/2. |
| NM-WF-D10 independent supervision | Unresolved state is explicit in report; independent provider reconciliation required before live providers. |
| NM-WF-D11 selective DF | No use of dataflow for simple lifecycle. Benchmark workflows later. |
| NM-WF-D12 GPU scheduling belongs to NdMgr | Synthetic discovery only; future workload-driven selector. |
| NM-WF-D13 shared machine type family | `Phase`, `Signal`, `Handoff`, `Context`, `Command`, `ChildKey` shared by two specs and one `Registry`. |
| NM-WF-D14 simulation first | All provider actions are pure synthetic observations. |
| NM-WF-D15 avoid premature engine changes | No WfOrch patches. Verify source contracts; identify needed future extension precisely. |
| NM-WF-D16 | Deferred at CTO direction. No AiSrvAdmin deliverables. |

## Source review and qualification target

Reviewed `ai_wrkforch` main, current package name **wforch** (not the earlier `thfsm` name). Reviewed source target: [6b48b234984d343b2f3c129a440ee418a7ec636b](https://github.com/whatsupfudd/ai_wrkforch/commit/6b48b234984d343b2f3c129a440ee418a7ec636b). This is a source-review baseline, not a proven build lock; use the team's pinned revision and verify any API drift.

| Source | Consequence |
|---|---|
| [package.yaml](https://github.com/whatsupfudd/ai_wrkforch/blob/main/package.yaml) | Dependency `wforch`; library, no requirement to run an extra workflow daemon. |
| [Spec.Def](https://github.com/whatsupfudd/ai_wrkforch/blob/main/src/WfOrch/Spec/Def.hs), [Spec.Case](https://github.com/whatsupfudd/ai_wrkforch/blob/main/src/WfOrch/Spec/Case.hs), [Spec.Route](https://github.com/whatsupfudd/ai_wrkforch/blob/main/src/WfOrch/Spec/Route.hs) | Pure reactions, explicit handoffs, structural routes. |
| [Compile](https://github.com/whatsupfudd/ai_wrkforch/blob/main/src/WfOrch/Compile.hs), [Validate.Report](https://github.com/whatsupfudd/ai_wrkforch/blob/main/src/WfOrch/Validate/Report.hs) | Startup compiles both specs, rejects invalid graph reports; warnings are returned for inspection. |
| [Registry](https://github.com/whatsupfudd/ai_wrkforch/blob/main/src/WfOrch/Runtime/Registry.hs) | One common type family; two independent registered graphs. |
| [Engine.Step](https://github.com/whatsupfudd/ai_wrkforch/blob/main/src/WfOrch/Runtime/Engine/Step.hs) | Planner accepts instance/snapshot/leased signal; generates new snapshot and outbox. Actual `buildCmdOutboxAppends` uses outer `kind: cmd`, inner `payload`. |
| [Store.Postgres.Bootstrap](https://github.com/whatsupfudd/ai_wrkforch/blob/main/src/WfOrch/Store/Postgres/Bootstrap.hs) | `initialLeaf` used in simulation initialization; no SQL execution. |
| [Activity.Types](https://github.com/whatsupfudd/ai_wrkforch/blob/main/src/WfOrch/Activity/Types.hs), [Activity.Policy](https://github.com/whatsupfudd/ai_wrkforch/blob/main/src/WfOrch/Activity/Policy.hs) | Provider kind and persisted replay safety govern retries, not inner payload semantics by default. |
| [Operations.Runtime](https://github.com/whatsupfudd/ai_wrkforch/blob/main/src/WfOrch/Operations/Runtime.hs) | Production CT-06 workers to be integrated in NM-3. |
| [AI Server Commands.Server](https://github.com/whatsupfudd/ai_server/blob/main/src/Commands/Server.hs), [SilverCtrl Commands.Server](https://github.com/whatsupfudd/ai_silverctrl/blob/main/src/Commands/Server.hs) | Host constructs pool, initializes shared resources, creates WAI handler, runs Warp and brackets worker lifetimes. NdMgr exposes library boundaries only. |

## Architectural refinement: command kinds and delivery

The previously proposed provider-specific outer kinds (`nm.vast.allocate`, etc.) are **not** emitted directly by the current WfOrch planner: it serializes `{"kind":"cmd","payload":<encoded Command>}`. The simulator explicitly decodes this envelope and tests command/context agreement. Do not register multiple activity providers expecting to receive `nm.*` at the outer level unless a qualified WfOrch change supports such routing.

NM-3 conservative option: a single NdMgr `cmd` provider with `supportsIdempotency=False`, dispatching by the typed inner operation. This means generic automatic replay is disabled even for safe reads; issue explicit new read commands after confirmed failures or reconciliation. A future narrowly scoped typed command-kind/operation-specific policy extension could improve efficiency if justified. Never mark the generic `cmd` kind replay-safe merely because some operations are safe. If sharing a CT-06 claim domain with other applications, ensure worker admission isolates the NdMgr effects and machine family; a `cmd` kind alone is not an isolation boundary.

## Authoritative control vs reality

Each graph has its own state and instance ID. Context contains node reference, command sequence, pending command and last observed fault; graph state is authoritative for control phase. The instance-local sequence is a simulator correlation number, not a globally unique external idempotency key. Durable execution will use instance identity plus WfOrch effect key and a persisted operation intent. Provider observations—not workflow transitions alone—establish physical node identity/absence.

The simulation intentionally uses one pending effect per machine. Complex parallel workflows, multiple runtimes per allocation, cancellation during an outstanding external operation, and late/out-of-order effects are not implemented as production workflows. An unrecognized/uncorrelated event is rejected rather than silently accepted. NM-3 must qualify durable outcome relay and define how stale and duplicate events are audited and acknowledged.

## Admission and terminal invariants

- Allocation may terminate as rejected only without an unresolved known financial obligation, or released following authoritative absence. Unknown acquisition is reconciled; no speculative second allocation.
- Runtime may enter ready only after prepare, load and qualification signals; no engine actually runs in simulation.
- Stop admission before drain, and drain/stop runtime before release of its allocation. Pure gate tests describe lease expiry and close semantics, not transactional concurrency guarantees. Gate model is independent of simulated lifecycle and is not yet connected to production runtime admissions.
- External release confirmation in simulation means authoritative absence, not merely accepted deletion. Real provider adapters must establish what constitutes authoritative absence and account for eventual consistency, ownership and billing; a single 404 may be insufficient.
- Unresolved cleanup stays active/nonterminal. A simulation budget limit is not a production hard deadline or a durable timer. Real cleanup must be supervised independently, including during DB outage.

## NM-3 boundary

Implement WfOrch CT-01/02/03/04/05/06-backed stores/workers, pinned releases, persistent typed outcome delivery and identity/dedupe, per-instance/provider reconciliation, atomic lease admission vs drain, independent expenditure supervisor, qualified retry policy and timer delivery. Separate persistent allocation/runtime entities from the workflow projections. Use the simulator to qualify actual durable crash boundaries before introducing static runtime or cloud provider integration. Select one authoritative operation owner and ensure bounded workers never monopolize cleanup capacity. No real provider is enabled by the delivered files.
