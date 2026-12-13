{-# LANGUAGE DeriveGeneric, DeriveAnyClass #-}
module NdMgr.Options (NdMgrOptions(..), defaultOptions, validateOptions) where
import Data.Aeson (FromJSON, ToJSON)
import Data.Text (Text)
import GHC.Generics (Generic)

-- Host/port, database, JWT, CORS and CLI parsing belong to the host scaffold.
data NdMgrOptions = NdMgrOptions
  { simulationEnabled :: Bool
  , maxTurnsPerDrive :: Int
  } deriving (Eq, Show, Generic, FromJSON, ToJSON)

defaultOptions :: NdMgrOptions
defaultOptions = NdMgrOptions False 48

validateOptions :: NdMgrOptions -> Either Text NdMgrOptions
validateOptions opts
  | maxTurnsPerDrive opts < 1 || maxTurnsPerDrive opts > 128 =
      Left "maxTurnsPerDrive must be in [1,128]"
  | otherwise = Right opts
