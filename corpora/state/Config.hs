module Config (boxKeyBytes, identityFileVersion, yokeFirstTerm, yokeHistoryLimit, yokeReplicaFolder, yokeReplicaTicks, yokeStart) where

yokeHistoryLimit :: Int
yokeHistoryLimit = 100

yokeStart :: Integer
yokeStart = 0

yokeFirstTerm :: Integer
yokeFirstTerm = 1

yokeReplicaTicks :: Num a => a
yokeReplicaTicks = 10

yokeReplicaFolder :: FilePath
yokeReplicaFolder = "yoke"

identityFileVersion :: Int
identityFileVersion = 1

boxKeyBytes :: Int
boxKeyBytes = 32
