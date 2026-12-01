module Yoke
 ( Forwarded(..), Outbox, ReplayStep(..), Refusal(..), WriterClaim(..)
 , acceptFollow, claimNext, cursorKey, echoOf, environmentKey, followable, freshAppends, forwardedKey, mayWrite
 , needsRollback, outboxKey, outranked
 , pendingEdits, planApply, planPage, planRollback, readAfter, replayStep, rolledAtKey, rolledTermKey, shareable
 , stillPending, withoutEdits, writerElsewhere, writerKey ) where

import qualified Append4.Key as Key
import qualified Append4.KV as K
import Data.Aeson (FromJSON(..), ToJSON(..), object, withObject, (.:), (.=))
import qualified Data.Map.Strict as M
import qualified Data.Set as S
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

receiptPrefix :: Text
receiptPrefix = "receipts/"

yokePrefix :: Text
yokePrefix = "yoke/"

cursorSuffix :: Text
cursorSuffix = "/after"

writerName :: Text
writerName = "writer"

rolledTermSuffix :: Text
rolledTermSuffix = "/rolled_term"

rolledAtSuffix :: Text
rolledAtSuffix = "/rolled_at"

readAfter :: Text -> Maybe Integer
readAfter query = T.stripPrefix afterPrefix query >>= whole . R.decimal
 where
  whole (Right (number, rest)) = if T.null rest then Just number else Nothing
  whole (Left _) = Nothing

deviceOnly :: Text -> Bool
deviceOnly key = T.isPrefixOf devicePrefix key || T.isPrefixOf receiptPrefix key

shareable :: K.Append -> K.Append
shareable item = item { K.transactions = map shared (K.transactions item) }
 where
  shared tx = tx
   { K.mutations = filter (not . deviceOnly . K.keyOf) (K.mutations tx)
   , K.conditions = filter (not . deviceOnly . fst) (K.conditions tx) }

cursorKey :: EnvironmentId -> Text
cursorKey = peerKey cursorSuffix

writerKey :: Text
writerKey = yokePrefix <> writerName

writerCell :: Text -> Bool
writerCell key = key == writerKey || T.isPrefixOf (writerKey <> "/") key

environmentKey :: Text
environmentKey = devicePrefix <> "environment"

outboxKey :: Text
outboxKey = devicePrefix <> "outbox"

forwardedKey :: Text
forwardedKey = devicePrefix <> "forwarded"

data Forwarded = Forwarded { forwardedMethod :: Text, forwardedTarget :: Text, forwardedBody :: Text } deriving (Eq, Show)

instance ToJSON Forwarded where
 toJSON edit = object ["method" .= forwardedMethod edit, "target" .= forwardedTarget edit, "body" .= forwardedBody edit]

instance FromJSON Forwarded where
 parseJSON = withObject "Forwarded edit" (\o -> Forwarded <$> o .: "method" <*> o .: "target" <*> o .: "body")

type Outbox = M.Map Text Forwarded

pendingEdits :: S.Set Text -> Outbox -> [(Text, Forwarded)]
pendingEdits done queued = M.toAscList (M.withoutKeys queued done)

withoutEdits :: [Text] -> Outbox -> Outbox
withoutEdits acknowledged queued = M.withoutKeys queued (S.fromList acknowledged)

stillPending :: Outbox -> S.Set Text -> S.Set Text
stillPending queued done = S.intersection done (M.keysSet queued)

peerKey :: Text -> EnvironmentId -> Text
peerKey suffix (EnvironmentId peer) = devicePrefix <> yokePrefix <> peer <> suffix

rolledTermKey :: EnvironmentId -> Text
rolledTermKey = peerKey rolledTermSuffix

rolledAtKey :: EnvironmentId -> Text
rolledAtKey = peerKey rolledAtSuffix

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

acceptFollow :: EnvironmentId -> Maybe WriterClaim -> WriterClaim -> Either Refusal ()
acceptFollow self held incoming
 | claimEnvironment incoming == self = Left NotTheWriter
 | fmap claimTerm held > Just (claimTerm incoming) = Left StaleTerm
 | otherwise = Right ()

writerElsewhere :: Maybe EnvironmentId -> Maybe WriterClaim -> Bool
writerElsewhere self held = maybe False ((/= self) . Just . claimEnvironment) held

mayWrite :: Maybe EnvironmentId -> Maybe WriterClaim -> Text -> Bool
mayWrite self held key = not (writerElsewhere self held) || deviceOnly key || writerCell key

outranked :: Maybe WriterClaim -> Maybe WriterClaim -> Bool
outranked mine theirs = fmap claimTerm theirs > fmap claimTerm mine

needsRollback :: Maybe Integer -> WriterClaim -> Bool
needsRollback done claim = maybe True (< claimTerm claim) done

planRollback :: WriterClaim -> Integer -> M.Map Text K.Value -> M.Map Text K.Value -> [K.Mutation]
planRollback claim landing before now = undo ++ notes
 where
  peer = claimEnvironment claim
  notes = [K.Set (rolledTermKey peer) (K.integerAtom (claimTerm claim)), K.Set (rolledAtKey peer) (K.integerAtom landing)]
  shared = M.filterWithKey (\key _ -> not (deviceOnly key))
  wanted = M.union (Key.flatten writerKey (toJSON claim)) (M.filterWithKey (\key _ -> not (writerCell key)) (shared before))
  present = shared now
  undo = [K.Delete key | key <- M.keys (M.difference present wanted)]
   ++ [K.Set key value | (key, value) <- M.toList wanted, M.lookup key present /= Just value]

freshAppends :: Integer -> [K.Append] -> [K.Append]
freshAppends after = filter ((> after) . K.appendId)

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
