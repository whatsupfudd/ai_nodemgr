{-# LANGUAGE DataKinds           #-}
{-# LANGUAGE TypeOperators       #-}
{-# LANGUAGE DeriveGeneric       #-}
{-# LANGUAGE FlexibleContexts    #-}

module Api.Routing.ClientRts where

import Data.ByteString (ByteString)
import Data.Text (Text)
import Data.UUID (UUID)

import GHC.Generics (Generic)

import Servant.API.Generic
import Servant.API (JSON, PlainText, ReqBody, Get, Post, Delete, OctetStream
          , (:>), Capture, QueryParam,QueryParam', Optional, Raw, Header, Headers)
import Servant.Auth.Server (Auth, JWT, BasicAuth)

import Api.Types (HTML, Html)

data PublicRoutes route = PublicRoutes {
    testPR :: route :- "test" :> Get '[HTML] Html
  }
  deriving (Generic)
