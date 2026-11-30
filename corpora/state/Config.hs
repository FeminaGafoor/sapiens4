module Config
 ( boxKeyBytes, identityFileVersion, yokeFirstTerm, yokeHistoryLimit, yokeReplicaFolder, yokeReplicaTicks
 , yokeStandbySeconds, yokeStart, yokeTakeoverRounds ) where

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
