module Yoke
 ( ReplayStep(..), Refusal(..), WriterClaim(..)
 , claimNext, cursorKey, echoOf, followable, planApply, planPage, readAfter, replayStep, shareable, writerKey ) where

import qualified Append4.KV as K
import Data.Aeson (FromJSON(..), ToJSON(..), object, withObject, (.:), (.=))
import Data.Maybe (listToMaybe, maybeToList)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Read as R
import Config (yokeFirstTerm)
import Environment (EnvironmentId(..))

afterPrefix :: Text
afterPrefix = "?after="

devicePrefix :: Text
devicePrefix = "local/"

yokePrefix :: Text
yokePrefix = "yoke/"

cursorSuffix :: Text
cursorSuffix = "/after"

writerName :: Text
writerName = "writer"

readAfter :: Text -> Maybe Integer
readAfter query = T.stripPrefix afterPrefix query >>= whole . R.decimal
 where
  whole (Right (number, rest)) = if T.null rest then Just number else Nothing
  whole (Left _) = Nothing

deviceOnly :: Text -> Bool
deviceOnly = T.isPrefixOf devicePrefix

shareable :: K.Append -> K.Append
shareable item = item { K.transactions = map shared (K.transactions item) }
 where
  shared tx = tx
   { K.mutations = filter (not . deviceOnly . K.keyOf) (K.mutations tx)
   , K.conditions = filter (not . deviceOnly . fst) (K.conditions tx) }

cursorKey :: EnvironmentId -> Text
cursorKey (EnvironmentId source) = devicePrefix <> yokePrefix <> source <> cursorSuffix

writerKey :: Text
writerKey = yokePrefix <> writerName

replayPrefix :: EnvironmentId -> Text
replayPrefix (EnvironmentId name) = yokePrefix <> name <> "/"

replayId :: EnvironmentId -> K.Append -> Text
replayId source item = replayPrefix source <> T.pack (show (K.appendId item))

cursorSet :: EnvironmentId -> K.Append -> K.Mutation
cursorSet source item = K.Set (cursorKey source) (K.integerAtom (K.appendId item))

planApply :: EnvironmentId -> K.Append -> K.Transaction
planApply source item = K.Transaction (replayId source item) [] (shared ++ [cursorSet source item])
 where
  shared = concatMap K.mutations (K.transactions (shareable item))

cursorOnly :: EnvironmentId -> K.Append -> K.Transaction
cursorOnly source item = K.Transaction (replayId source item) [] [cursorSet source item]

echoOf :: Maybe EnvironmentId -> K.Append -> Bool
echoOf self item = maybe False mirrored self
 where
  steps = K.transactions item
  mirrored place = not (null steps) && all (T.isPrefixOf (replayPrefix place) . K.transactionId) steps

planPage :: Maybe EnvironmentId -> EnvironmentId -> [K.Append] -> [K.Transaction]
planPage self source page = map (planApply source) kept ++ closing
 where
  kept = filter (not . echoOf self) page
  closing = [cursorOnly source final | final <- maybeToList (listToMaybe (reverse page)), echoOf self final]

data WriterClaim = WriterClaim { claimEnvironment :: EnvironmentId, claimTerm :: Integer } deriving (Eq, Show)

instance ToJSON WriterClaim where
 toJSON claim = object ["environment" .= claimEnvironment claim, "term" .= claimTerm claim]

instance FromJSON WriterClaim where
 parseJSON = withObject "Writer claim" (\o -> WriterClaim <$> o .: "environment" <*> o .: "term")

claimNext :: EnvironmentId -> Maybe WriterClaim -> WriterClaim
claimNext holder known = case known of
 Just held | claimEnvironment held == holder -> held
 Just held -> WriterClaim holder (succ (claimTerm held))
 Nothing -> WriterClaim holder yokeFirstTerm

data Refusal = NotTheWriter | StaleTerm deriving (Eq, Show)

followable :: EnvironmentId -> Maybe WriterClaim -> Maybe WriterClaim -> Either Refusal ()
followable source theirs followed
 | maybe False ((/= source) . claimEnvironment) theirs = Left NotTheWriter
 | fmap claimTerm theirs < fmap claimTerm followed = Left StaleTerm
 | otherwise = Right ()

data ReplayStep = Replayed | ReplayRejected K.Outcome deriving (Eq, Show)

replayStep :: K.Outcome -> ReplayStep
replayStep outcome = case outcome of
 K.Accepted{} -> Replayed
 K.NoChange -> Replayed
 K.Conflict -> ReplayRejected outcome
 K.Duplicate -> ReplayRejected outcome
 K.Empty -> ReplayRejected outcome
