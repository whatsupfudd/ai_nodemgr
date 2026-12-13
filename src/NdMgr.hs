module NdMgr
  ( NdMgrOptions(..), defaultOptions, validateOptions
  , NdMgrAPI, ndMgrAPI, Resources, initResources, handlers, serveWith, serveCmd
  ) where
import NdMgr.Options
import NdMgr.API (NdMgrAPI, ndMgrAPI)
import NdMgr.Server
