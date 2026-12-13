{-# LANGUAGE OverloadedStrings #-}
module Main (main) where
import Control.Monad (forM_, unless)
import NdMgr.Options
import NdMgr.Simulation
import qualified NdMgr.Simulation.Admission as Gate
import NdMgr.Simulation.Planner
import NdMgr.Simulation.Provider (World(..), RuntimeStage(..))
import NdMgr.Workflow.Machines
import NdMgr.Workflow.Types

assert :: String -> Bool -> IO ()
assert name condition = unless condition (fail name)
require :: Show e => Either e a -> IO a
require = either (fail . show) pure

main :: IO ()
main = do
  machines <- require buildMachines
  assert "options bounds" (case validateOptions (NdMgrOptions True 129) of Left _ -> True; _ -> False)
  forM_ allScenarios $ \sc -> do
    report <- require (runScenario machines 48 sc)
    report2 <- require (runScenario machines 48 sc)
    assert "deterministic replay of simulation" (report == report2)
    let w = finalWorld report
        phases = map toPhase (allocationTrace report <> runtimeTrace report)
        has p = p `elem` phases
    case sc of
      ProviderOutage -> do
        assert "outage not terminal" (unresolved report && allocationPhase report == "AAcquireUnknown")
        assert "unknown allocation not repeated" (allocationCalls w == 1 && liveNode w /= Nothing)
      _ -> do
        assert (show sc <> ": no unresolved state") (not (unresolved report))
        assert "no live synthetic node or runtime" (liveNode w == Nothing && runtimeStage w == NoRuntime)
    case sc of
      HappyPath -> assert "qualified and released" (qualified report && allocationPhase report == "AReleased" && runtimePhase report == Just "RStopped")
      NoCapacity -> assert "no allocate" (allocationCalls w == 0 && allocationPhase report == "ARejected")
      AllocationRejected -> assert "explicit rejection" (allocationCalls w == 1 && allocationPhase report == "ARejected")
      AcquireLostCreated -> assert "reconcile creation" (has "AAcquireUnknown" && allocationCalls w == 1 && qualified report)
      AcquireLostAbsent -> assert "reconcile absence, no speculative retry" (has "AAcquireUnknown" && allocationCalls w == 1 && allocationPhase report == "ARejected")
      DelayedAvailability -> assert "delayed availability" (inspectCalls w == 3 && qualified report)
      ModelLoadFailure -> assert "load failure cleanup" (not (qualified report) && has "RStopping" && not (has "RReady"))
      ReleaseLost -> assert "lost release acknowledgement" (has "AReleaseUnknown" && releaseCalls w == 1)
      ReleaseLostStillPresent -> assert "release after verified presence" (has "AReleaseUnknown" && releaseCalls w == 2)
      StopLost -> assert "runtime stop reconciled" (has "RStopUnknown" && stopCalls w == 1)
      CancelBeforeRuntime -> assert "cancel before runtime" (runtimePhase report == Nothing && releaseCalls w == 1)
      ProviderOutage -> pure ()
    putStrLn ("PASS " <> show sc)
  a <- require (newCursor 1 (allocationMachine machines) (initialContext Nothing))
  (a1,_) <- require (advance a Begin)
  assert "stale effect rejection" (case advance a1 (Outcome 999 OfferAvailable) of Left _ -> True; _ -> False)
  assert "unsolicited Stop rejected" (case advance a1 Stop of Left _ -> True; _ -> False)
  (a2,_) <- require (advance a1 (Outcome 1 OfferAvailable))
  assert "negative provider node rejected" (case advance a2 (Outcome 2 (AllocationCreated 0)) of Left _ -> True; _ -> False)
  low <- require (runScenario machines 1 HappyPath)
  assert "bounded unresolved not falsely successful" (unresolved low && allocationCalls (finalWorld low) == 0)
  gate <- require (Gate.acquire 0 1 5 (Gate.openGate 1))
  assert "capacity" (Gate.acquire 0 2 5 gate == Left Gate.Full)
  let draining = Gate.beginDrain gate
  assert "admission closed" (Gate.acquire 0 2 5 draining == Left Gate.Closed)
  assert "no stop with active lease" (not (Gate.canStop 4 draining))
  assert "expiry allows stop" (Gate.canStop 5 draining)
  assert "explicit release allows stop" (Gate.canStop 0 (Gate.release 1 draining))
  putStrLn "PASS stale outcomes, bounded execution, admission gate"
