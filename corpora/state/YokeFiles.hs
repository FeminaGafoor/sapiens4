{-# LANGUAGE DataKinds, KindSignatures #-}
{-
<?why> a file attached on one machine opens on every yoked machine with no disk paths
<?what> fingerprinted cards, a latest-only lmdb files store, verified fetches, the fetch route and the sapi cache copy
<?how> uploads hash bytes into the files store; followers fetch missing bytes over the relay and keep only matching ones
-}
module YokeFiles
 ( AgentKey(..), ByteCount, CacheRoot(..), Card, CardId(..), Check(..), FetchFile, FetchReply(..), FileBytes, FileCount(..)
 , FileName, FileRefusal(..), FilesStore, Fingerprint, RouteReply(..), SendCheck(..), StoredKind(..)
 , byteLimit, bytesOf, cachePath, cardValue, cardsIn, fileName, fingerprintOf, fingerprintText, newCard, parseFingerprint, readCard
 , receivedBytes, uploadBytes, verifyFetched
 , closeFilesStore, fetchMissing, getBytes, holdsBytes, openFilesStore, putBytes, sendCheck, serveFile, writeCacheCopy
 , MimeType(..), ViewReply(..), cardFor, mimeOf, mimeText, viewFile
 ) where

import qualified Append4.LMDB as DB
import Config (filesMapCeilingBytes, filesMapInitialBytes, filesStoreFolder)
import Control.Concurrent (runInBoundThread)
import Control.Concurrent.MVar (MVar, newMVar, withMVar)
import Control.Concurrent.STM (TVar, atomically, modifyTVar', newTVarIO, readTVar, retry, writeTVar)
import Control.Exception (bracket, bracket_, onException)
import Control.Monad (when)
import Crypto.Hash.SHA256 (hash)
import Data.Aeson (Value, object, withObject, (.:), (.=))
import Data.Aeson.Types (parseMaybe)
import qualified Data.ByteString as B
import Data.IORef (IORef, newIORef)
import Data.Char (ord)
import Data.Either (rights)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Numeric (showHex)
import System.Directory (createDirectoryIfMissing, renameFile)
import System.FilePath (takeDirectory, takeExtension, takeFileName, (</>))

-- pure code.

{-<constraint>64 lowercase hex characters, the sha256 of the bytes. contract FingerprintFormat, FingerprintIsSha256.-}
newtype Fingerprint = Fingerprint Text

{-<constraint>1 byte up to Config.maxFileBytes. spec FileWithinLimit, contract SizeOutOfRangeRefused.-}
newtype ByteCount = ByteCount Int

newtype FileName = FileName Text

newtype CardId = CardId Text

newtype AgentKey = AgentKey Text

newtype FileCount = FileCount Int

newtype CacheRoot = CacheRoot FilePath

{-<constraint>link, filepath and voice are not stored kinds; voice is later.-}
data StoredKind = Image | Document

data Check = Unverified | Verified

{-<constraint>only uploadBytes and verifyFetched make Verified bytes; only Verified bytes reach the store.-}
newtype FileBytes (check :: Check) = FileBytes B.ByteString

{-<constraint>id agent kind name size fingerprint, no value and no disk path. contract StoredCardShape, spec NoDiskPaths.-}
data Card = Card
 { cardId :: CardId, cardAgent :: AgentKey, cardKind :: StoredKind, cardName :: FileName
 , cardSize :: ByteCount, cardFingerprint :: Fingerprint }

{-<contract>{empty or over limit} -> 413, {bad fingerprint} -> 400, {bytes still arriving} -> 409-}
data FileRefusal
 = EmptyFile | FileTooLarge | BadFileName | BadFingerprint | NotAStoredCard | HashMismatch | SizeMismatch | BadLimit
 | BytesMissing

{-<constraint>transport failure stays apart from not held there. rule: transport vs domain.-}
data FetchReply = Fetched (FileBytes 'Unverified) | NotHeldThere | FetchFailed Text

{-<contract>{held} -> 200 bytes, {bad format} -> 400, {not held} -> 404. contract FetchRouteReply.-}
data RouteReply = RouteFound (FileBytes 'Verified) | RouteBadRequest | RouteMissing

{-<constraint>still arriving answers 409; naming the awaited machine is later. contract SendCheckReply.-}
data SendCheck = Ready | StillArriving

type FetchFile = Fingerprint -> IO FetchReply

{-<signature>validate the configured limit from Config.maxFileBytes; zero is refused. contract Config.-}
byteLimit :: Int -> Either FileRefusal ByteCount
byteLimit limit
 | limit > 0 = Right (ByteCount limit)
 | otherwise = Left BadLimit

{-<signature>the raw bytes, for the fetch route reply.-}
bytesOf :: FileBytes check -> B.ByteString
bytesOf (FileBytes bytes) = bytes

{-<signature>lowercase hex sha256 of the bytes.-}
fingerprintOf :: B.ByteString -> Fingerprint
fingerprintOf bytes = Fingerprint (T.pack (concatMap twoDigits (B.unpack (hash bytes))))
 where
 twoDigits byte = let digits = showHex byte "" in if length digits == 1 then '0':digits else digits

{-<signature>accept only 64 lowercase hex characters.-}
parseFingerprint :: Text -> Either FileRefusal Fingerprint
parseFingerprint raw
 | T.length raw == 64 && T.all (`elem` ("0123456789abcdef" :: String)) raw = Right (Fingerprint raw)
 | otherwise = Left BadFingerprint

fingerprintText :: Fingerprint -> Text
fingerprintText (Fingerprint raw) = raw

{-<signature>same filename rule Workspace.createAttachment uses today.-}
fileName :: Text -> Either FileRefusal FileName
fileName raw
 | sameName && raw `notElem` [".",".."] && not (T.any badChar raw) = Right (FileName raw)
 | otherwise = Left BadFileName
 where
 sameName = takeFileName (T.unpack raw) == T.unpack raw
 badChar c = c == '\\' || ord c < 32

{-<signature>check size against the configured limit and mark upload bytes verified.-}
uploadBytes :: ByteCount -> B.ByteString -> Either FileRefusal (FileBytes 'Verified)
uploadBytes (ByteCount limit) bytes
 | B.null bytes = Left EmptyFile
 | B.length bytes > limit = Left FileTooLarge
 | otherwise = Right (FileBytes bytes)

receivedBytes :: B.ByteString -> FileBytes 'Unverified
receivedBytes = FileBytes

{-<signature>keep fetched bytes only when hash and size match the card. spec FetchVerified.-}
verifyFetched :: Card -> FileBytes 'Unverified -> Either FileRefusal (FileBytes 'Verified)
verifyFetched card (FileBytes bytes)
 | fingerprintText (fingerprintOf bytes) /= fingerprintText (cardFingerprint card) = Left HashMismatch
 | B.length bytes /= expected = Left SizeMismatch
 | otherwise = Right (FileBytes bytes)
 where
 ByteCount expected = cardSize card

newCard :: CardId -> AgentKey -> StoredKind -> FileName -> FileBytes 'Verified -> Card
newCard identity agent kind name (FileBytes bytes) =
 Card identity agent kind name (ByteCount (B.length bytes)) (fingerprintOf bytes)

{-<contract>{card} -> {id, agent, kind, name, size, fingerprint}-}
cardValue :: Card -> Value
cardValue card = object
 [ "id" .= identity, "agent" .= agent, "kind" .= kindText (cardKind card), "name" .= name, "size" .= size
 , "fingerprint" .= fingerprintText (cardFingerprint card) ]
 where
 CardId identity = cardId card
 AgentKey agent = cardAgent card
 FileName name = cardName card
 ByteCount size = cardSize card
 kindText Image = "image" :: Text
 kindText Document = "document"

{-<signature>decode a stored card row; link, filepath and voice rows are NotAStoredCard.-}
readCard :: Value -> Either FileRefusal Card
readCard value = case parseMaybe fields value of
 Nothing -> Left NotAStoredCard
 Just (identity,agent,kind,name,size,raw) ->
  Card (CardId identity) (AgentKey agent) <$> storedKind kind <*> fileName name <*> positive size <*> parseFingerprint raw
 where
 fields = withObject "Card" $ \o -> (,,,,,) <$> o .: "id" <*> o .: "agent" <*> o .: "kind" <*> o .: "name" <*> o .: "size" <*> o .: "fingerprint"
 storedKind :: Text -> Either FileRefusal StoredKind
 storedKind "image" = Right Image
 storedKind "document" = Right Document
 storedKind _ = Left NotAStoredCard
 positive :: Int -> Either FileRefusal ByteCount
 positive size = if size > 0 then Right (ByteCount size) else Left EmptyFile

{-<signature>the stored cards among attachment rows read from the main db.-}
cardsIn :: [Value] -> [Card]
cardsIn = rights . map readCard

{-<constraint><cacheRoot>/<fingerprint>/<name>. contract PromptUsesCachePath.-}
cachePath :: CacheRoot -> Card -> FilePath
cachePath (CacheRoot root) card = root </> T.unpack (fingerprintText (cardFingerprint card)) </> T.unpack name
 where
 FileName name = cardName card

{-<added>viewer.-}
{-<constraint>only these eight types are ever named. contract ViewMimeType.-}
data MimeType = Png | Jpeg | Gif | Webp | Pdf | PlainText | Csv | OctetStream

{-<added>viewer.-}
{-<contract>{file, bytes} -> 200, {still arriving} -> 409, {unknown, other owner, not viewable} -> 404. contract ViewRouteReply.-}
data ViewReply = ViewFile MimeType (FileBytes 'Verified) | ViewArriving | ViewMissing

{-<added>viewer.-}
{-<contract>{Png} -> "image/png", {OctetStream} -> "application/octet-stream"-}
mimeText :: MimeType -> Text
mimeText Png = "image/png"
mimeText Jpeg = "image/jpeg"
mimeText Gif = "image/gif"
mimeText Webp = "image/webp"
mimeText Pdf = "application/pdf"
mimeText PlainText = "text/plain"
mimeText Csv = "text/csv"
mimeText OctetStream = "application/octet-stream"

{-<added>viewer.-}
{-<signature>image magic bytes first, then a pdf, txt or csv name, else octet-stream.-}
mimeOf :: Card -> FileBytes 'Verified -> MimeType
mimeOf card (FileBytes bytes)
 | "\x89PNG\r\n\x1a\n" `B.isPrefixOf` bytes = Png
 | "\xff\xd8\xff" `B.isPrefixOf` bytes = Jpeg
 | "GIF87a" `B.isPrefixOf` bytes || "GIF89a" `B.isPrefixOf` bytes = Gif
 | "RIFF" `B.isPrefixOf` bytes && B.take 4 (B.drop 8 bytes) == "WEBP" = Webp
 | otherwise = fromMaybe OctetStream (lookup extension [(".pdf",Pdf),(".txt",PlainText),(".csv",Csv)])
 where
 FileName name = cardName card
 extension = T.toLower (T.pack (takeExtension (T.unpack name)))

{-<added>viewer.-}
{-<signature>a stored image or document card of this owner, else nothing.-}
{-<constraint>spec Viewable, OnlyFilesOpen; owner part of contract ViewRouteReply.-}
cardFor :: AgentKey -> Value -> Maybe Card
cardFor (AgentKey owner) row = either (const Nothing) ownedBy (readCard row)
 where
 ownedBy card = let AgentKey agent = cardAgent card in if agent == owner then Just card else Nothing

-- io.

{-<signature>latest-only lmdb files store in <root>/Config.filesStoreFolder, keyed by fingerprint. spec BytesLatestOnly.-}
{-<constraint>one writer at a time; the map grows only while no read is open, as append4 does.-}
data FilesStore = FilesStore
 { filesEnv :: DB.Env, filesDB :: DB.DB, filesReaders :: TVar DB.ReaderGate, filesCapacity :: IORef DB.Bytes
 , filesWriter :: MVar () }

openFilesStore :: FilePath -> IO FilesStore
openFilesStore root = do
 let limits = DB.MapLimits (DB.Bytes filesMapInitialBytes) (DB.Bytes filesMapCeilingBytes)
 (env,mapped) <- DB.openSized (root </> filesStoreFolder) limits
 flip onException (DB.close env) $ do
  db <- runInBoundThread (DB.write env (\txn -> DB.openDB txn "files"))
  FilesStore env db <$> newTVarIO (DB.ReaderGate False 0) <*> newIORef mapped <*> newMVar ()

closeFilesStore :: FilesStore -> IO ()
closeFilesStore = DB.close . filesEnv

{-<constraint>key is the bytes' own fingerprint, so equal bytes are stored once. spec SameBytesStoredOnce, HashMatchesBytes.-}
putBytes :: FilesStore -> FileBytes 'Verified -> IO Fingerprint
putBytes store (FileBytes bytes) = do
 let stored = fingerprintOf bytes
     key = TE.encodeUtf8 (fingerprintText stored)
     env = filesEnv store
     attempt = DB.write env (\txn -> DB.put txn (filesDB store) key bytes)
 withMVar (filesWriter store) $ \_ -> runInBoundThread $
  DB.growOnFull env (filesReaders store) (filesCapacity store) (DB.Bytes filesMapCeilingBytes) attempt
 pure stored

getBytes :: FilesStore -> Fingerprint -> IO (Maybe (FileBytes 'Verified))
getBytes store wanted = bracket_ enter leave $ fmap FileBytes <$> bracket (DB.begin (filesEnv store) True) DB.abort
 (\txn -> DB.get txn (filesDB store) (TE.encodeUtf8 (fingerprintText wanted)))
 where
 gate = filesReaders store
 enter = atomically $ do
  current <- readTVar gate
  when (DB.resizing current) retry
  writeTVar gate current { DB.active = DB.active current + 1 }
 leave = atomically (modifyTVar' gate (\current -> current { DB.active = DB.active current - 1 }))

{-<signature>held when key and size match the card. contract BytesStoredFor.-}
holdsBytes :: FilesStore -> Card -> IO Bool
holdsBytes store card = do
 found <- getBytes store (cardFingerprint card)
 let ByteCount expected = cardSize card
 pure (maybe False (\(FileBytes bytes) -> B.length bytes == expected) found)

{-<signature>answer GET /api/yoke/file/<fingerprint>. contract FetchRoute, FetchRouteReply.-}
serveFile :: FilesStore -> Text -> IO RouteReply
serveFile store raw = case parseFingerprint raw of
 Left _ -> pure RouteBadRequest
 Right wanted -> maybe RouteMissing RouteFound <$> getBytes store wanted

{-<signature>fetch missing bytes from the writer, keep verified ones, count what is still missing.-}
{-<constraint>spec MissingBytesFetched, contract FilesMissingReported. previous writer first with several holders is later.-}
fetchMissing :: FilesStore -> FetchFile -> [Card] -> IO FileCount
fetchMissing store fetch cards = FileCount . sum <$> mapM missingAfterFetch cards
 where
 missingAfterFetch card = do
  held <- holdsBytes store card
  if held then pure 0 else do
   reply <- fetch (cardFingerprint card)
   case reply of
    Fetched bytes -> either (const (pure 1)) (\kept -> putBytes store kept >> pure (0 :: Int)) (verifyFetched card bytes)
    NotHeldThere -> pure 1
    FetchFailed _ -> pure 1

sendCheck :: FilesStore -> Card -> IO SendCheck
sendCheck store card = (\held -> if held then Ready else StillArriving) <$> holdsBytes store card

{-<signature>copy bytes from the files store to the cache path.-}
{-<constraint>the cache is never the only copy. contract CacheCopyMatches, CacheIsNotTruth.-}
writeCacheCopy :: FilesStore -> CacheRoot -> Card -> IO (Either FileRefusal FilePath)
writeCacheCopy store root card = do
 found <- getBytes store (cardFingerprint card)
 case found of
  Nothing -> pure (Left BytesMissing)
  Just (FileBytes bytes) -> do
   let target = cachePath root card
       partial = target <> ".part"
   createDirectoryIfMissing True (takeDirectory target)
   B.writeFile partial bytes
   renameFile partial target
   pure (Right target)

{-<added>viewer.-}
{-<signature>answer GET /api/{agents|groups}/<owner>/attachments/<id>/file from this machine's files store.-}
{-<constraint>never asks another machine. spec OpensWhereBytesHeld, OpenWaitsForBytes; contract ViewRoute, ViewRouteReply.-}
viewFile :: FilesStore -> AgentKey -> Maybe Value -> IO ViewReply
viewFile store owner row = maybe (pure ViewMissing) open (row >>= cardFor owner)
 where
 open card = do
  found <- getBytes store (cardFingerprint card)
  pure (maybe ViewArriving (\held -> ViewFile (mimeOf card held) held) (found >>= sized card))
 sized card held = let ByteCount expected = cardSize card in if B.length (bytesOf held) == expected then Just held else Nothing
