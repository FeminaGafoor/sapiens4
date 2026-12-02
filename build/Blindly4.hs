module Main where

import Control.Monad
import System.Directory
import System.Environment
import System.FilePath
import System.Info
import System.Process

main :: IO ()
main = do
 root <- getCurrentDirectory
 let source = root </> "submodules/blindly4"
     installation = root </> ".build/bin"
     macos = os=="darwin"
 exists <- doesFileExist (source </> "blindly4.cabal")
 unless exists (callProcess "git" ["submodule","update","--init","--","submodules/blindly4"])
 when macos $ setEnv "MACOSX_DEPLOYMENT_TARGET" "13.0"
 createDirectoryIfMissing True installation
 withCurrentDirectory source $ callProcess "cabal" $
  ["install","exe:blindly4","--install-method=copy","--overwrite-policy=always","--installdir="<>installation]
  ++ ["--ghc-options=-optc-mmacosx-version-min=13.0 -optl-mmacosx-version-min=13.0" | macos]
