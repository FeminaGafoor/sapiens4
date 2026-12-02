module Config
 ( boxKeyBytes, contactMessageSeconds, contactNameLimit, contactRetryTicks, contactTextLimit, contactWelcomeLimit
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
