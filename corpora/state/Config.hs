module Config (boxKeyBytes, identityFileVersion, yokeFirstTerm, yokeHistoryLimit, yokeStart) where

yokeHistoryLimit :: Int
yokeHistoryLimit = 100

yokeStart :: Integer
yokeStart = 0

yokeFirstTerm :: Integer
yokeFirstTerm = 1

identityFileVersion :: Int
identityFileVersion = 1

boxKeyBytes :: Int
boxKeyBytes = 32
