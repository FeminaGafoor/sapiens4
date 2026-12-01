module Config
 ( boxKeyBytes, contactMessageSeconds, contactNameLimit, contactRetryTicks, contactWelcomeLimit, identityFileVersion
 , yokeHistoryLimit, yokeStart ) where

yokeHistoryLimit :: Int
yokeHistoryLimit = 100

yokeStart :: Integer
yokeStart = 0

identityFileVersion :: Int
identityFileVersion = 1

boxKeyBytes :: Int
boxKeyBytes = 32

contactMessageSeconds :: Double
contactMessageSeconds = 3600

contactNameLimit :: Int
contactNameLimit = 80

contactWelcomeLimit :: Int
contactWelcomeLimit = 500

contactRetryTicks :: Num a => a
contactRetryTicks = 10
