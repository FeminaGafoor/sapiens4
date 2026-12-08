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
 ) where

import qualified Append4.LMDB as DB
import Control.Concurrent.MVar (MVar)
import Control.Concurrent.STM (TVar)
import Data.Aeson (Value)
import qualified Data.ByteString as B
import Data.IORef (IORef)
import Data.Text (Text)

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

{-<signature>the raw bytes, for the fetch route reply.-}
bytesOf :: FileBytes check -> B.ByteString

{-<signature>lowercase hex sha256 of the bytes.-}
fingerprintOf :: B.ByteString -> Fingerprint

{-<signature>accept only 64 lowercase hex characters.-}
parseFingerprint :: Text -> Either FileRefusal Fingerprint

fingerprintText :: Fingerprint -> Text

{-<signature>same filename rule Workspace.createAttachment uses today.-}
fileName :: Text -> Either FileRefusal FileName

{-<signature>check size against the configured limit and mark upload bytes verified.-}
uploadBytes :: ByteCount -> B.ByteString -> Either FileRefusal (FileBytes 'Verified)

receivedBytes :: B.ByteString -> FileBytes 'Unverified

{-<signature>keep fetched bytes only when hash and size match the card. spec FetchVerified.-}
verifyFetched :: Card -> FileBytes 'Unverified -> Either FileRefusal (FileBytes 'Verified)

newCard :: CardId -> AgentKey -> StoredKind -> FileName -> FileBytes 'Verified -> Card

{-<contract>{card} -> {id, agent, kind, name, size, fingerprint}-}
cardValue :: Card -> Value

{-<signature>decode a stored card row; link, filepath and voice rows are NotAStoredCard.-}
readCard :: Value -> Either FileRefusal Card

{-<signature>the stored cards among attachment rows read from the main db.-}
cardsIn :: [Value] -> [Card]

{-<constraint><cacheRoot>/<fingerprint>/<name>. contract PromptUsesCachePath.-}
cachePath :: CacheRoot -> Card -> FilePath

-- io.

{-<signature>latest-only lmdb files store in <root>/Config.filesStoreFolder, keyed by fingerprint. spec BytesLatestOnly.-}
{-<constraint>one writer at a time; the map grows only while no read is open, as append4 does.-}
data FilesStore = FilesStore
 { filesEnv :: DB.Env, filesDB :: DB.DB, filesReaders :: TVar DB.ReaderGate, filesCapacity :: IORef DB.Bytes
 , filesWriter :: MVar () }

openFilesStore :: FilePath -> IO FilesStore

closeFilesStore :: FilesStore -> IO ()

{-<constraint>key is the bytes' own fingerprint, so equal bytes are stored once. spec SameBytesStoredOnce, HashMatchesBytes.-}
putBytes :: FilesStore -> FileBytes 'Verified -> IO Fingerprint

getBytes :: FilesStore -> Fingerprint -> IO (Maybe (FileBytes 'Verified))

{-<signature>held when key and size match the card. contract BytesStoredFor.-}
holdsBytes :: FilesStore -> Card -> IO Bool

{-<signature>answer GET /api/yoke/file/<fingerprint>. contract FetchRoute, FetchRouteReply.-}
serveFile :: FilesStore -> Text -> IO RouteReply

{-<signature>fetch missing bytes from the writer, keep verified ones, count what is still missing.-}
{-<constraint>spec MissingBytesFetched, contract FilesMissingReported. previous writer first with several holders is later.-}
fetchMissing :: FilesStore -> FetchFile -> [Card] -> IO FileCount

sendCheck :: FilesStore -> Card -> IO SendCheck

{-<signature>copy bytes from the files store to the cache path.-}
{-<constraint>the cache is never the only copy. contract CacheCopyMatches, CacheIsNotTruth.-}
writeCacheCopy :: FilesStore -> CacheRoot -> Card -> IO (Either FileRefusal FilePath)
