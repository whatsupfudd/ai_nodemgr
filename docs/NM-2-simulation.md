# NM-2 — Simulated infrastructure lifecycle

## Execution design

`NdMgr.Workflow.Machines` is the single source of lifecycle rules. `makeSpec` compiles rule tables into typed WfOrch cases/handoffs/routes; `buildMachines` uses the real compiler and validator and registers both machines. `NdMgr.Simulation.Planner` supplies deterministic synthetic `InstanceRw`, `SnapshotRw`, and `SignalRw` inputs to **the actual `WfOrch.Runtime.Engine.Step.planStep`**. It applies the returned snapshot to a local cursor and decodes the returned outbox, verifying that the command equals the pending command in the snapshot. It does not call `commitTurn` or implement a Store. There is no alternate transition interpreter.

The synthetic provider is pure. It models independent external reality (`World`) and the potentially incomplete observations delivered to the machine. A reported timeout can occur before or after an actual synthetic allocation. The driver applies a command only when emitted by the planner. It runs allocation to ready, then runtime to ready or cleanup, then runtime stop and allocation release. It uses a fixed synthetic clock and IDs; repeated runs produce equal reports. It stops with an unresolved report at the bounded limit rather than executing an unobserved final command or inventing success. It does not persist/resume a partial simulation across HTTP requests.

### Allocation machine

```mermaid
stateDiagram-v2
    [*] --> ARequested
    ARequested --> ASelecting
    ASelecting --> AAllocating
    ASelecting --> ARejected
    AAllocating --> AWaiting: receipt
    AAllocating --> AAcquireUnknown: unknown
    AAllocating --> ARejected: definitive reject
    AAcquireUnknown --> AWaiting: found
    AAcquireUnknown --> ARejected: authoritative absence
    AAcquireUnknown --> AAcquireUnknown: unavailable
    AWaiting --> AWaiting: pending/unavailable
    AWaiting --> AAllocated: available
    AWaiting --> AReleased: authoritative absence
    AWaiting --> ADraining: definitive preparation failure
    AAllocated --> ADraining: stop
    ADraining --> ADrainBlocked: drain failed
    ADrainBlocked --> ADraining: explicit retry
    ADraining --> AReleasing: drained
    AReleasing --> AReleased: authoritative absence
    AReleasing --> AReleaseUnknown: unknown/failure
    AReleaseUnknown --> AReleasing: same node verified present
    AReleaseUnknown --> AReleased: authoritative absence
    AReleaseUnknown --> AReleaseUnknown: unavailable
    AReleased --> [*]
    ARejected --> [*]
```

### Runtime machine

```mermaid
stateDiagram-v2
    [*] --> RRequested
    RRequested --> RPreparing
    RPreparing --> RLoading: prepared
    RLoading --> RQualifying: loaded
    RQualifying --> RReady: qualified
    RPreparing --> RStopping: failure/unknown
    RLoading --> RStopping: failure/unknown
    RQualifying --> RStopping: failure/unknown
    RReady --> RDraining: stop
    RDraining --> RDrainBlocked: drain failed
    RDrainBlocked --> RDraining: explicit retry
    RDraining --> RStopping: drained
    RStopping --> RStopped: authoritative absence
    RStopping --> RStopUnknown: unknown/failure
    RStopUnknown --> RStopping: present
    RStopUnknown --> RStopped: absent
    RStopUnknown --> RStopUnknown: unavailable
    RStopped --> [*]
```

Diagrams are explanatory projections, not a second executable specification. The exact rule table in `Machines.hs` is authoritative.

## Test scenarios

| Scenario | Expected final allocation | Expected runtime | Key assertion |
|---|---|---|---|
| HappyPath | AReleased | RStopped | readiness passed, no live synthetic resource |
| NoCapacity | ARejected | absent | no allocation command executed |
| AllocationRejected | ARejected | absent | definitive rejection; one attempt |
| AcquireLostCreated | AReleased | RStopped | uncertain allocation found; exactly one allocation call |
| AcquireLostAbsent | ARejected | absent | reconciliation confirms absence; no speculative retry |
| DelayedAvailability | AReleased | RStopped | two pending inspections, third available |
| ModelLoadFailure | AReleased | RStopped | never enters ready; cleanup still runs |
| ReleaseLost | AReleased | RStopped | lost ACK after deletion; no duplicate release |
| ReleaseLostStillPresent | AReleased | RStopped | same allocation verified present before another release |
| StopLost | AReleased | RStopped | stop ACK lost; runtime absence verified |
| ProviderOutage | AAcquireUnknown | absent | unresolved, synthetic node still live, one allocation call |
| CancelBeforeRuntime | AReleased | absent | release after allocation, no runtime started |

Tests also cover deterministic reports, rejection of stale/unsolicited signals and invalid node identity, bounded execution, and pure runtime gate capacity/close/lease expiry. The test runner checks actual results at runtime; these expected outcomes are not claims that tests were executed in the delivery environment.

## Limits and scope

One allocation, one runtime, single pending effect per machine, sequential simulation. The pure admission gate models only lease capacity/expiry/drain, separately from simulated provider state. No simulated token generation, real time, worker crash persistence, multi-process concurrency, cloud money or actual hardware. The simulator's turn bound (default 48, 1–128 per drive) limits test computation, not rental duration. Unknown provider outage intentionally leaves a synthetic resource live and unresolved; future reconciliation must ensure it is not forgotten. No automatic retries on uncertain writes. The `ReleaseLostStillPresent` preset allows a further release only after a positive observation of the same synthetic node; real adapters must qualify whether this is safe in their provider's protocol.

All reported IDs and observations are synthetic, and replay means deterministic re-execution of the simulation—not WfOrch CT-05 strict durable replay. Durable tests and real provider reconciliation remain for NM-3 and NM-5 respectively.
