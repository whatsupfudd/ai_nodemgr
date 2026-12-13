# NM-3 integration guide

## 1. Merge and migrate

No existing `NdMgr` module is replaced. Merge `src/NdMgr/Durable.hs`, `src/NdMgr/Durable/*`, `test/nm3`, and the supporting files. Add missing package dependencies/test stanza from `Support/hpack-merge.yaml`. The current WfOrch library is `wforch`, not `thfsm`. Use the existing FUDD GHC/Stack configuration, aligned with the local Hasql versions of the pinned WfOrch checkout. Confirm the team has integrated NM-1/NM-2 before building; this delivery imports their real `Workflow.*` and `Simulation.Provider` modules. If team modifications change their public contract, adapt these imports explicitly.

Use the approved PostgreSQL version for WfOrch (documented 16+; no PostgreSQL 15 qualification performed). **Do not apply to production**. Install the WfOrch migrations on an isolated test DB before building Hasql-TH code. For a fresh DB:

```sh
export PGDATABASE=ndmgr_nm3_test
# Set PGHOST, PGPORT, PGUSER, PGPASSWORD via normal secret handling.
# WFORCH points to the actual local ai_wrkforch checkout.
for f in 001_hfsm_runtime.sql 002_hfsm_activity.sql \
         003_hfsm_history_migration.sql 004_hfsm_operations.sql; do
  psql -X -v ON_ERROR_STOP=1 -1 -f "$WFORCH/Support/$f" || exit 1
done
# The complete wforch library may also compile modules which use DF-01/02 SQL.
# Apply 005_hfsm_finite_flow.sql and 006_hfsm_dynamic_scatter_aggregation.sql
# if required by that library build, in the normal WfOrch migration order.
psql -X -v ON_ERROR_STOP=1 -1 -f Support/003_ndmgr_durable.sql
```

Use the team's migration ledger, not reapplying the same migrations. `003_ndmgr_durable.sql` is an NM workstream migration number; it is not a WfOrch migration. It does not modify WfOrch functions or tables, other than inserting the dedicated tenant/group records. The migration assumes the schema `nodemgr` is new; if a private preliminary schema already exists, review and merge this migration instead of dropping anything. The initial schema/tenant identifier is a proposed namespace; resolve conflicts explicitly, not by `IF NOT EXISTS` hiding mismatches. Hasql-TH must connect to an appropriately migrated development DB using its own build-time configuration; merely exporting PG* variables may not be sufficient for the team's setup.

The SQL migration revokes PUBLIC access to the new schema/functions. For this sandbox run as its trusted owner role or grant the service appropriate schema usage, table access and execute privileges including relevant WfOrch functions. Do not grant broad access to application users. The worker's lifecycle depends on DB access; do not expose API endpoints publicly.

## 2. Launch configuration and FUDD scaffold integration

Existing `NdMgrOptions` is unchanged. `NdMgr.Durable.DurableOptions` is a separate record. The host can map `nodeManagerDurable` in its own YAML parser to `Maybe DurableOptions`, with `Nothing` preserving NM-1/NM-2 behavior. `defaultDurableOptions` takes an immutable build identifier. Set it to a CI artifact/release identity covering WfOrch machine reaction/codec implementation. Do not use a random ID at each process launch; identical builds must share the same ID. If existing pinned machine version conflicts with a different build, use a new development DB or qualify an explicit WfOrch version migration. Do not update pinned release records in SQL.

The original `NdMgr.serveCmd :: NdMgrOptions -> Pool -> IO Application` remains unchanged and does **not** start workers. With durable mode enabled, the host must use the bracketed startup boundary (like SilverCtrl's `withWorkflowWorker`):

```haskell
import qualified NdMgr as NM
import qualified NdMgr.Durable as NMD
import qualified Network.Wai.Handler.Warp as Wrp

-- Inside existing mainAction pgPool; settings are the host's WAI settings.
case nodeManagerDurableOptions of
  Nothing -> NM.serveCmd nodeManagerOptions pgPool >>= Wrp.runSettings settings
  Just durable -> NMD.withDurableServeCmd nodeManagerOptions durable pgPool
                    (Wrp.runSettings settings)
```

Or explicitly initialise before entering WAI:

```haskell
resources <- NMD.initDurableResources nodeManagerOptions durableOptions pgPool
NMD.withDurableWorkers resources $
  Wrp.runSettings settings (NMD.serveDurableWith resources)
```

If using the host's own authenticated Servant router, compose `NMD.FullAPI` / `NMD.fullHandlers` instead of replacing it with bare `serveDurableWith`. The host must authenticate/authorize and protect both endpoint branches, supply the pool, own Warp settings, and release the pool after workers stop. Do not start unbracketed forkIO workers inside the old serveCmd. `sweepDeadlines :: Pool -> IO ()` is exported for an independent trusted maintenance process; it only closes expired simulated admissions.

## 3. Tests

Merge `ndmgr-nm3` into the existing Hpack test stanza. Use the actual package name in place of `YOUR_EXISTING_PACKAGE_NAME`. Run old tests first, then the new DB test; neither old options constructor nor old source files change.

```sh
stack build
stack test YOUR_EXISTING_PACKAGE_NAME:test:ndmgr-nm1-nm2
export NDMGR_NM3_TEST=1
export NDMGR_IMPLEMENTATION_ID='YOUR_IMMUTABLE_BUILD_ID'
# PGDATABASE must start with ndmgr_nm3_test; PGHOST/PGUSER/PGPASSWORD required.
stack test YOUR_EXISTING_PACKAGE_NAME:test:ndmgr-nm3
psql -X -v ON_ERROR_STOP=1 -f Support/tests/inspect.sql
```

The suite appends workflow history, including an intentionally blocked ProviderOutage run. Use a fresh dedicated database; do not delete immutable WfOrch history to clean it up. The tests use real CT06 registration/claims and actual CT04 fence expiry; the lease/drain check races independent DB sessions. Test durations include real lease expiry and a ten-second run deadline. No external GPU operations. The test DB identity guard checks an explicit environment flag and prefix, not server-side sandbox identity; ensure the actual connection is disposable.

Additional process-level qualification (not run by this harness): launch host in dedicated DB; submit a manual HappyPath run; poll until gate_open=true; acquire a short lease; abruptly terminate the actual host process (not the DB); restart same build/pool; verify same reserved IDs/world and no duplicate allocation, lease expiry, stop/release. To qualify the provider settlement crash window in a separate process, use a debugger/test-only barrier immediately after `deliverSimulation` transaction returns and before WfOrch `store.finish`; kill process, restart after lease expiry, inspect same receipt and new attempt. Do not ship a crash-injection HTTP endpoint. Check logs, `hfsm.activity_attempt`, relay receipts and snapshots. Use a fresh database for each incompatible release test. Test two host processes with same implementation ID and verify only scoped effects, drain race, and bounded blocked behavior before using charge-incurring providers.

## 4. Service API

All paths below under `/ndmgr/v1/durable` and enabled only via the new bracketed startup. Existing simulation endpoints unchanged (their health still describes their own branch, not the durable worker). Start/lease IDs are client supplied UUIDs. Responses are JSON; start returns HTTP 202, ID conflict 409, DB failure 503, missing run inspection/stop 404. Lease admission statuses are JSON business outcomes (HTTP 200 for valid JSON and in-range duration, 400 for invalid duration). No external providers or credentials.

| Method | Path | Semantics |
|---|---|---|
| GET | `/inventory` | Read-only synthetic reconciliation inventory |
| POST | `/runs` | Reserve idempotent run; async lifecycle |
| GET | `/runs/{runId}` | Run, allocation and runtime snapshots, counts |
| POST | `/runs/{runId}/stop` | Idempotent close gate, request safe cleanup |
| POST | `/runs/{runId}/leases` | Obtain lease on manual qualified runtime |
| DELETE | `/runs/{runId}/leases/{leaseId}` | Release lease; idempotent |

```sh
BASE=http://127.0.0.1:YOUR_PORT/ndmgr/v1/durable
RUN=$(uuidgen)
LEASE=$(uuidgen)
curl --fail-with-body -H 'Content-Type: application/json' \
  -d "{\"requestId\":\"$RUN\",\"requestedScenario\":\"HappyPath\",\"requestedAutoStop\":false}" \
  "$BASE/runs"
curl --fail-with-body "$BASE/runs/$RUN"
# Wait for run.gate_open=true; a closed/not-ready admission is not a lease.
curl --fail-with-body -H 'Content-Type: application/json' \
  -d "{\"leaseId\":\"$LEASE\",\"seconds\":30}" "$BASE/runs/$RUN/leases"
curl --fail-with-body -X POST "$BASE/runs/$RUN/stop"
curl --fail-with-body -X DELETE "$BASE/runs/$RUN/leases/$LEASE"
curl --fail-with-body "$BASE/runs/$RUN"
curl --fail-with-body "$BASE/inventory"
```

`requestedAutoStop:true` drives through qualification and cleanup without opening lease admission. `ProviderOutage` intentionally blocks on the turn budget or cleanup deadline; it retains unresolved world. `complete` is cleanup completion, not necessarily inference success. Inspect the WfOrch states and context. `stateRef` is a compiled graph ref, not the authored enum ordinal. The underlying snapshots, steps, outbox and activity attempts are queryable using the inspection SQL. A future read-model UI can decode the refs through WfOrch graph/projection modules; no AiSrvAdmin changes included.
