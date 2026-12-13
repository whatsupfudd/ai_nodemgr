{-# LANGUAGE DeriveGeneric, DeriveAnyClass #-}
module NdMgr.Simulation (Scenario(..), Report(..), runScenario, allScenarios) where
import Data.Aeson (ToJSON)
import Data.Text (Text)
import GHC.Generics (Generic)
import NdMgr.Workflow.Types
import NdMgr.Workflow.Machines
import NdMgr.Simulation.Planner
import NdMgr.Simulation.Provider

data Report = Report
  { scenario :: Scenario, allocationPhase :: Text, runtimePhase :: Maybe Text
  , finalWorld :: World, allocationTrace :: [Trace], runtimeTrace :: [Trace]
  , unresolved :: Bool, qualified :: Bool
  } deriving (Eq, Show, Generic, ToJSON)

allScenarios :: [Scenario]
allScenarios = [minBound..maxBound]

data Driven = Driven Cursor World [Trace] Bool

-- Bounded driver. Each command is interpreted ONLY after an actual WfOrch
-- plan has emitted it; no alternate lifecycle transition interpreter.
drive :: Int -> Scenario -> Cursor -> World -> Signal -> Either Text Driven
drive limit sc cursor world firstSignal = go limit cursor world [] firstSignal
 where
  go 0 c w ts _ = Right (Driven c w (reverse ts) True)
  go n c w ts signal = do
    (c', trace) <- advance c signal
    case emitted trace of
      [] -> Right (Driven c' w (reverse (trace:ts)) False)
      [cmd] | n == 1 -> Right (Driven c' w (reverse (trace:ts)) True)
            | otherwise -> let (w', observation) = execute sc w cmd
                           in go (n-1) c' w' (trace:ts) (Outcome (commandSeq cmd) observation)
      _ -> Left "simulation supports exactly one pending command per machine"

runScenario :: Machines -> Int -> Scenario -> Either Text Report
runScenario machines limit sc
  | limit < 1 || limit > 128 = Left "invalid turn limit"
  | otherwise = do
      a <- newCursor 1 (allocationMachine machines) (initialContext Nothing)
      Driven a1 w1 at1 blocked <- drive limit sc a emptyWorld Begin
      ap <- cursorPhase a1
      if blocked || ap /= "AAllocated" then finish a1 Nothing w1 at1 [] False
      else if sc == CancelBeforeRuntime then release a1 Nothing w1 at1 [] False
      else do
        b <- newCursor 2 (runtimeMachine machines) (initialContext (liveNode w1))
        Driven b1 w2 bt1 rb <- drive limit sc b w1 Begin
        bp <- cursorPhase b1
        if rb then finish a1 (Just b1) w2 at1 bt1 False
        else if bp == "RReady" then do
          Driven b2 w3 bt2 _ <- drive limit sc b1 w2 Stop
          if cursorDone b2 then release a1 (Just b2) w3 at1 (bt1<>bt2) True
          else finish a1 (Just b2) w3 at1 (bt1<>bt2) True
        else if cursorDone b1 then release a1 (Just b1) w2 at1 bt1 False
        else finish a1 (Just b1) w2 at1 bt1 False
 where
  release a b w at bt wasQualified = do
    Driven a2 w2 at2 _ <- drive limit sc a w Stop
    finish a2 b w2 (at<>at2) bt wasQualified
  finish a b w at bt wasQualified = do
    ap <- cursorPhase a
    bp <- traverse cursorPhase b
    let complete = cursorDone a && maybe True cursorDone b && liveNode w == Nothing
                   && runtimeStage w == NoRuntime
    pure (Report sc ap bp w at bt (not complete) wasQualified)
