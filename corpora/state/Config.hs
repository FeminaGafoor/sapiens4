module Config
 ( boxKeyBytes, contactMessageSeconds, contactNameLimit, contactRetryTicks, contactTextLimit, contactWelcomeLimit
 , fileCacheFolder, filesMapCeilingBytes, filesMapInitialBytes, filesStoreFolder, maxFileBytes
 , identityFileVersion, yokeFirstTerm, yokeHistoryLimit, yokeReplicaFolder, yokeReplicaTicks, yokeStandbySeconds, yokeStart
 , yokeTakeoverRounds ) where

yokeHistoryLimit :: Int
yokeHistoryLimit = 100

yokeStart :: Integer
yokeStart = 0

yokeFirstTerm :: Integer
yokeFirstTerm = 1

yokeReplicaTicks :: Num a => a
yokeReplicaTicks = 10

yokeTakeoverRounds :: Num a => a
yokeTakeoverRounds = 6

yokeStandbySeconds :: Double
yokeStandbySeconds = 30

yokeReplicaFolder :: FilePath
yokeReplicaFolder = "yoke"

identityFileVersion :: Int
identityFileVersion = 1

boxKeyBytes :: Int
boxKeyBytes = 32

contactMessageSeconds :: Double
contactMessageSeconds = 82800

contactNameLimit :: Int
contactNameLimit = 80

contactWelcomeLimit :: Int
contactWelcomeLimit = 500

contactTextLimit :: Int
contactTextLimit = 4000

contactRetryTicks :: Num a => a
contactRetryTicks = 10

maxFileBytes :: Int
maxFileBytes = 10 * 1024 * 1024

filesStoreFolder :: FilePath
filesStoreFolder = "files.lmdb"

fileCacheFolder :: FilePath
fileCacheFolder = "file-cache"

filesMapInitialBytes :: Integer
filesMapInitialBytes = 16 * 1024 * 1024

filesMapCeilingBytes :: Integer
filesMapCeilingBytes = 64 * 1024 * 1024 * 1024
