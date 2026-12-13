{-# LANGUAGE DataKinds #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE DerivingStrategies #-}

module Api.Wai where

import Control.Exception (bracket)
import Control.Monad (void)
import Control.Monad.Catch (MonadCatch, MonadMask, MonadThrow)
import Control.Monad.Cont (runContT, ContT (..))
import Control.Monad.IO.Class (liftIO)

import Data.ByteString (ByteString)
import qualified Data.ByteString.Lazy as LBS
import qualified Data.Int as DI
import qualified Data.Text as DT
import Data.Text.Encoding (encodeUtf8, decodeUtf8)
import Data.List.NonEmpty (NonEmpty (..))


import qualified Network.Wai.Handler.Warp as Wrp
-- For the Host definition used by Wrp.setHost:
import Data.Streaming.Network.Internal (HostPreference (..))

import GHC.Generics
import Servant as Srv

import Servant.Server.Generic (AsServerT, genericServerT)
import System.Posix.Signals as Sgnl

import Options.Runtime as Ropt


-- TODO: move this into HttpSup section:
setupWai :: Int -> DT.Text -> IO () -> Wrp.Settings
setupWai port host shutdownCallback =
  Wrp.setPort port . Wrp.setHost (Host (DT.unpack host)) . Wrp.setGracefulShutdownTimeout (Just 5) . Wrp.setInstallShutdownHandler shutdownHandler
    $ Wrp.defaultSettings
  where
  shutdownHandler closeSocket = do
    void $ installHandler Sgnl.sigTERM (Catch $ shutdownCallback >> closeSocket) Nothing
    void $ installHandler Sgnl.sigINT (Catch $ shutdownCallback >> closeSocket) Nothing
