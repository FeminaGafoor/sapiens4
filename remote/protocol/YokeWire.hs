module YokeWire (CatchUp(..), HistoryPage(..), Writer(..), decodePage, decodeWriter, encodeCatchUp) where

import qualified Append4.KV as K
import Data.Aeson
import qualified Data.ByteString.Lazy as BL
import Data.Text (Text)
import Environment (EnvironmentId(..))
import Yoke (WriterClaim)

data Writer = Writer Text (Maybe EnvironmentId)
instance FromJSON Writer where
 parseJSON = withObject "Corpora"
  (\o -> Writer <$> o .: "id" <*> (o .: "environment" >>= withObject "Environment" (.:? "id")))

data HistoryPage = HistoryPage
 { pageEnvironment :: EnvironmentId, pageWriter :: Maybe WriterClaim, pageAppends :: [K.Append] }
instance FromJSON HistoryPage where
 parseJSON = withObject "History page"
  (\o -> HistoryPage <$> o .: "environment" <*> o .:? "writer" <*> o .: "appends")

data CatchUp = CatchUp
 { caughtSource :: EnvironmentId, caughtApplied :: Integer, caughtSkipped :: Integer, caughtAfter :: Integer
 , caughtFilesMissing :: Integer }
instance ToJSON CatchUp where
 toJSON c = object
  [ "source" .= caughtSource c, "applied" .= caughtApplied c
  , "skipped" .= caughtSkipped c, "after" .= caughtAfter c, "files_missing" .= caughtFilesMissing c ]

decodeWriter :: BL.ByteString -> Either String Writer
decodeWriter = eitherDecode

decodePage :: BL.ByteString -> Either String HistoryPage
decodePage = eitherDecode

encodeCatchUp :: CatchUp -> BL.ByteString
encodeCatchUp = encode
