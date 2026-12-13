module NdMgr.Simulation.Admission
  ( Gate, GateError(..), openGate, acquire, release, beginDrain, canStop ) where
import qualified Data.Map.Strict as M

-- Pure specification of the later transactional admission gate. Ticks are
-- logical times, not WfOrch activity leases. Not a database implementation.
data Gate = Gate Bool Int (M.Map Int Int) deriving (Eq, Show)
data GateError = Closed | Full | InvalidLease | DuplicateLease deriving (Eq, Show)
openGate :: Int -> Gate
openGate capacity = Gate True (max 0 capacity) M.empty

acquire :: Int -> Int -> Int -> Gate -> Either GateError Gate
acquire now leaseId expires (Gate isOpen cap leases)
  | not isOpen = Left Closed
  | leaseId <= 0 || expires <= now = Left InvalidLease
  | M.member leaseId active = Left DuplicateLease
  | M.size active >= cap = Left Full
  | otherwise = Right (Gate True cap (M.insert leaseId expires active))
 where active = M.filter (> now) leases

release :: Int -> Gate -> Gate
release leaseId (Gate o c leases) = Gate o c (M.delete leaseId leases)

beginDrain :: Gate -> Gate
beginDrain (Gate _ c leases) = Gate False c leases

canStop :: Int -> Gate -> Bool
canStop now (Gate o _ leases) = not o && M.null (M.filter (> now) leases)
