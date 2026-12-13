{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE TypeFamilies #-}

module Api.Types where

import Control.Monad.Catch (MonadCatch, MonadMask, MonadThrow)

import Control.Monad.Except (ExceptT, withExceptT, MonadError)
import Control.Monad.IO.Class (MonadIO)
import Control.Monad.Reader (MonadReader, ReaderT)

import qualified Data.ByteString as Bs
import qualified Data.ByteString.Lazy as Lbs
import Data.Int (Int32)
import qualified Data.Map as Mp
import Data.Text (Text)
import Data.Time (UTCTime, getCurrentTime)
import Data.Text.Encoding (encodeUtf8)
import Data.UUID (UUID)
import Data.UUID.V4 (nextRandom)

import GHC.Generics

import Data.Aeson (FromJSON, ToJSON)
import qualified Data.Aeson as Ae

import Network.HTTP.Media ((//), (/:))

import Servant.Auth.Server (Auth, AuthResult
          , JWT, JWTSettings, FromJWT, ToJWT
          -- , BasicAuth, BasicAuthData, BasicAuthCfg, FromBasicAuthData (..)
        )
import Servant.Server
import Servant.Server.Generic (AsServerT, genericServerT)
import Servant.API.Generic ((:-), ToServantApi, ToServant)
import Servant.API ((:>), ReqBody, JSON, Capture, Post, Get)
import Servant.API.ContentTypes (Accept (..), MimeRender (..), PlainText)

import Hasql.Pool (Pool)

import qualified Options.Runtime as Rt


data HTML = HTML
newtype Html = Html { html :: Bs.ByteString }


instance Accept HTML where
  contentType _ = "text" // "html" /: ("charset", "utf-8")

instance MimeRender HTML Html where
  mimeRender _ = Lbs.fromStrict . html

instance MimeRender PlainText Html where
  mimeRender _ = Lbs.fromStrict . html

-- Context to all API handlers (ReaderT)

data AppEnv = AppEnv {
    config_Ctxt :: Rt.RunOptions
    , pgPool_Ctxt :: Pool
  }


-- Error management:
data ApiError =
  DoesNotExistAE Text
  | InternalErrorAE Text
  | UnauthorizedAE
  | UnknownSituationAE Text
  | ServiceReplyAE Int Ae.Value
  deriving stock (Generic, Show, Eq)
  deriving anyclass (ToJSON, FromJSON)


asServantError :: ApiError -> ServerError
asServantError error =
  case error of
    DoesNotExistAE  msg-> err404 { errBody = Lbs.fromStrict . encodeUtf8 $ msg }
    InternalErrorAE msg -> err500 { errBody = Lbs.fromStrict . encodeUtf8 $ msg }
    UnauthorizedAE -> err401 { errBody = "Unauthorized access." }
    UnknownSituationAE msg -> err500 { errBody = Lbs.fromStrict . encodeUtf8 $ msg }
    ServiceReplyAE code body -> err500 { errHTTPCode = code, errReasonPhrase = serviceReason code, errBody = Ae.encode body, errHeaders = [("Content-Type","application/json"),("Cache-Control","no-store")] }
  where
    serviceReason 400 = "Bad Request"
    serviceReason 404 = "Not Found"
    serviceReason 409 = "Conflict"
    serviceReason 413 = "Payload Too Large"
    serviceReason 422 = "Unprocessable Entity"
    serviceReason 501 = "Not Implemented"
    serviceReason 503 = "Service Unavailable"
    serviceReason _ = "Internal Server Error"


-- Main Application / handler for the API:
newtype NodeMgrApp api = NodeMgrApp {
     -- apiHandler :: RWST AppEnv (Set Ws.ErrMessage) Ws.WappState (ExceptT ApiError IO) api
     apiHandler :: ReaderT AppEnv (ExceptT ApiError IO) api
  }
  deriving newtype (
      Functor,
      Applicative,
      Monad,
      MonadMask,
      MonadCatch,
      MonadThrow,
      MonadReader AppEnv,
      MonadIO,
      MonadError ApiError
      -- , MonadState Ws.WappState
    )
