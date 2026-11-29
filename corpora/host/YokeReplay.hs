module YokeReplay (catchUpMain) where

import qualified Append4.KV as K
import qualified AppStorage as A
import Control.Exception (bracket)
import Control.Monad (join, unless)
import Data.Aeson (FromJSON, parseJSON)
import Data.Aeson.Types (parseEither)
import qualified Data.ByteString.Lazy.Char8 as BL
import Data.List (genericLength)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Migrations
import Network.HTTP.Client
import qualified Network.HTTP.Types as H
import System.Directory (createDirectoryIfMissing, doesFileExist, makeAbsolute)
import System.Exit (ExitCode(..))
import System.FilePath ((</>))
import Config (identityFileVersion, yokeStart)
import Environment (EnvironmentId(..), EnvironmentRecord(..))
import Population (environmentKey)
import Types (at, failure, num, obj, readJSON, str, writeJSON)
import Yoke (Refusal(..), ReplayStep(..), cursorKey, echoOf, followable, planPage, replayStep, writerKey)
import YokeWire (CatchUp(..), HistoryPage(..), Writer(..), decodePage, decodeWriter, encodeCatchUp)

catchUpMain :: Text -> FilePath -> IO ExitCode
catchUpMain from directory = do
 root <- makeAbsolute directory
 manager <- newManager defaultManagerSettings
 Writer corpora named <- fetch decodeWriter manager (from <> "/api/corpora")
 source <- maybe (failure (H.statusCode H.conflict409) writerNotReady) pure named
 adoptCorpora root corpora
 result <- bracket (Migrations.openCorpora root) K.closeStore
  (\store -> catchUp manager from store source yokeStart yokeStart)
 BL.putStrLn (encodeCatchUp result)
 pure ExitSuccess

writerNotReady :: Text
writerNotReady = "The writer has no environment yet. Open its Sapiens4 window once."

refusal :: Refusal -> Text
refusal NotTheWriter = "That machine is no longer the writer. Catch up from the current writer."
refusal StaleTerm = "That writer is older than the one this machine already follows."

adoptCorpora :: FilePath -> Text -> IO ()
adoptCorpora root corpora = do
 createDirectoryIfMissing True root
 let identityPath = root </> "corpora-identity.json"
 exists <- doesFileExist identityPath
 if exists then do
  saved <- readJSON identityPath (obj [])
  unless (at saved "corpora_id" == corpora) (failure (H.statusCode H.conflict409) "This data folder belongs to another corpora")
 else writeJSON identityPath (obj [("version",num identityFileVersion),("corpora_id",str corpora)])

fetch :: (BL.ByteString -> Either String a) -> Manager -> Text -> IO a
fetch decoder manager url = do
 request <- parseUrlThrow (T.unpack url)
 response <- httpLbs request { requestHeaders = [("X-Sapiens-Local", "1")] } manager
 either (failure (H.statusCode H.badGateway502) . T.pack) pure (decoder (responseBody response))

storedValue :: FromJSON a => K.Store -> Text -> IO (Maybe a)
storedValue store key = A.getValue store key >>= fmap join . traverse decodeStored
 where
  decodeStored raw = either (failure (H.statusCode H.internalServerError500) . T.pack) pure (parseEither parseJSON raw)

catchUp :: Manager -> Text -> K.Store -> EnvironmentId -> Integer -> Integer -> IO CatchUp
catchUp manager from store source applied skipped = do
 after <- K.getValue store (cursorKey source) >>= maybe (pure yokeStart) K.integerValue
 page <- fetch decodePage manager (from <> "/api/yoke/history?after=" <> T.pack (show after))
 unless (pageEnvironment page == source) (failure (H.statusCode H.conflict409) "The writer changed while catching up")
 followed <- storedValue store writerKey
 either (failure (H.statusCode H.conflict409) . refusal) pure (followable source (pageWriter page) followed)
 if null (pageAppends page) then pure (CatchUp source applied skipped after) else do
  place <- storedValue store environmentKey
  let self = environmentId <$> place
      echoes = genericLength (filter (echoOf self) (pageAppends page))
      copied = genericLength (pageAppends page) - echoes
  mapM_ (apply store) (planPage self source (pageAppends page))
  catchUp manager from store source (applied + copied) (skipped + echoes)

apply :: K.Store -> K.Transaction -> IO ()
apply store step = do
 outcome <- K.submit store step >>= K.await
 case replayStep outcome of
  Replayed -> pure ()
  ReplayRejected rejected -> failure (H.statusCode H.conflict409) (T.pack ("Replay stopped: " <> show rejected))
