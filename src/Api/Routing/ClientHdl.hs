{-# LANGUAGE DataKinds #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE DeriveAnyClass #-}

module Api.Routing.ClientHdl where

import Control.Monad.Except (throwError)
import Control.Monad.IO.Class (liftIO)
import qualified Control.Monad.Reader as Gm

import qualified Data.ByteString.Lazy as Lbs
import Data.Maybe (fromMaybe)
import Data.UUID (UUID)
import qualified Data.UUID as Uu
import Data.ByteString (ByteString)
import Data.Text (Text, unpack, pack)

import GHC.Generics (Generic)

import qualified Data.Aeson as Ae

import Servant.API.Generic
import Servant.API (JSON, PlainText, ReqBody, Get, Post, Delete, OctetStream, (:>), Capture, NoContent, Header, Raw, addHeader, Headers)
import Servant.Auth.Server (Auth, JWT, BasicAuth, AuthResult (..))
import Servant.Server.Generic (AsServerT, genericServerT)

import qualified Api.Routing.ClientRts as Cr
import Api.Types (NodeMgrApp, Html (..))


-- Anonymous Handlers:
publicHandlers :: ToServant Cr.PublicRoutes (AsServerT NodeMgrApp)
publicHandlers = genericServerT $ Cr.PublicRoutes {
    testPR = testHandler
  }


testHandler :: NodeMgrApp Html
testHandler  = do
  pure . Html . Lbs.toStrict $ "@[testHandler] GOT IT."
