{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE DeriveGeneric #-}

module Api.Serve where

import Control.Monad.Except (ExceptT, MonadError, withExceptT)
import Control.Monad.Reader (runReaderT)
import Control.Monad.IO.Class (liftIO)

import Data.List.NonEmpty (NonEmpty (..))
import Data.Text (unpack)
import qualified Data.Map as Mp
import GHC.Generics

import Servant (Proxy (..), Context (..), hoistServerWithContext, serveWithContext, Handler (..))
import Servant.Server.Generic (AsServerT, genericServerT)
import Servant.Auth.Server (Auth, AuthResult (..), IsSecure (NotSecure)
            -- , BasicAuth, BasicAuthCfg, FromBasicAuthData
            , CookieSettings (..), defaultCookieSettings
            , JWT, JWTSettings, FromJWT (..), ToJWT (..), defaultJWTSettings )
import qualified Servant.Auth.Server as Sauth
import Servant.API.Generic ((:-), ToServantApi, ToServant)

import Network.Wai (Application)
import Network.Wai.Middleware.RequestLogger (logStdout)

import Hasql.Pool (Pool)

import Api.Routing.TopDefs (TopRoutes)
import Api.Routing.TopHandlers (serverApiT)
import qualified Options.Runtime as Rt
import Api.Types


-- Root handling definition:
type MainApi = ToServantApi TopRoutes

endpointsProxy :: Proxy MainApi
endpointsProxy = Proxy


launchServant :: Rt.RunOptions -> Pool -> IO Application
launchServant rtOpts pgPool = do
  putStrLn $ "@[launchServant] starting."

  let
    linkUp :: NonEmpty (a -> a) -> a -> a
    linkUp = foldr1 (.)

    cookieSettings = defaultCookieSettings
    apiContext = cookieSettings :. EmptyContext
    apiContextP = Proxy :: Proxy '[CookieSettings]

    middlewares = linkUp $ id :| [ logStdout ]
    appEnv = AppEnv { config_Ctxt = rtOpts
          , pgPool_Ctxt = pgPool
        }
    server = hoistServerWithContext endpointsProxy apiContextP (apiAsHandler appEnv) serverApiT

  putStrLn $ "@[serveApi] listening on port " <> show rtOpts.serverPort <> "."
  pure $ middlewares $ serveWithContext endpointsProxy apiContext server


-- Manages the application environment and projects to the Handler after a request processing. It is invoked
-- each request.
apiAsHandler :: AppEnv -> NodeMgrApp api -> Handler api
apiAsHandler env = do
  Handler . withExceptT asServantError . flip runReaderT env . apiHandler
