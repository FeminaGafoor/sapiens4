module Contacts
 ( Contacts, ContactState(..), Side(..)
 , acceptContact, closeContacts, contactsView, declineContact, inviteContact, joinContact, messagesView, newContacts, sendText
 , startContacts ) where

import Types
import Crypto
import BrowserCrypto
import Bridge (Bridge(..), deleteRoom, expiry, hostKeys, rethrowAsync)
import Client (validateInvitation)
import qualified Clock
import Config (contactMessageSeconds, contactNameLimit, contactRetryTicks, contactTextLimit, contactWelcomeLimit)
import HostKeys (HostKeys(..))
import Registry (Registry(..), registryLock, selectedConnection)
import Setup (connectionFormat, validateConnection)
import Transport
import qualified Service as Service
import Control.Concurrent
import Control.Concurrent.Async
import Control.Exception
import Control.Monad
import Data.Aeson hiding (pairs)
import Data.Char (isPrint, isSpace)
import Data.IORef
import Data.Maybe (isJust)
import qualified Data.Map.Strict as M
import qualified Data.Text as T
import Data.Text (Text)
import qualified Network.HTTP.Types as H

contactsKey :: Text
contactsKey = "local/contacts"

messagesKey :: Text -> Text
messagesKey room = "local/dm/" <> room

unknownContact :: Text
unknownContact = "Unknown contact"

data ContactState = Invited | Waiting | Pending | Accepted deriving (Eq, Show, Enum, Bounded)

instance Wire ContactState where
 wireName state = case state of
  Invited -> "invited"
  Waiting -> "waiting"
  Pending -> "pending"
  Accepted -> "accepted"

data Side = Inviter | Guest deriving (Eq, Show, Enum, Bounded)

instance Wire Side where
 wireName side = case side of
  Inviter -> "inviter"
  Guest -> "guest"

data ContactKind = ContactRequest | ContactAccepted | ContactMessage deriving (Eq, Show, Enum, Bounded)

instance Wire ContactKind where
 wireName kind = case kind of
  ContactRequest -> "contact"
  ContactAccepted -> "accepted"
  ContactMessage -> "message"

data Author = Mine | Theirs deriving (Eq, Show, Enum, Bounded)

instance Wire Author where
 wireName author = case author of
  Mine -> "me"
  Theirs -> "them"

readWire :: (Wire a, Enum a, Bounded a) => Text -> Maybe a
readWire value = lookup value [(wireName item, item) | item <- [minBound .. maxBound]]

stateOf :: Value -> Maybe ContactState
stateOf contact = readWire (at contact "state")

sideOf :: Value -> Maybe Side
sideOf contact = readWire (at contact "side")

kindOf :: Value -> Maybe ContactKind
kindOf message = readWire (at message "kind")

inbound :: Side -> Direction
inbound Inviter = PhoneToDesktop
inbound Guest = DesktopToPhone

outbound :: Side -> Direction
outbound Inviter = DesktopToPhone
outbound Guest = PhoneToDesktop

cleaned :: Int -> Text -> Text
cleaned limit = T.take limit . T.strip . T.filter isPrint

cleanedText :: Text -> Text
cleanedText = T.take contactTextLimit . T.strip . T.filter (\c -> isPrint c || isSpace c)

proposal :: Double -> Bool -> Value -> Value -> Value -> Validation Value
proposal time proof contact peer message = do
 let expected = kindOf message == Just ContactRequest && stateOf contact == Just Invited
     fresh = expiry (get contact "expires") > time
 check (expected && fresh && proof) (H.statusCode H.badRequest400) "Invalid contact request"
 let name = cleaned contactNameLimit (at message "name")
 check (not (T.null name)) (H.statusCode H.badRequest400) "The contact request has no name"
 pure (merge contact (obj
  [("peer",peer),("name",str name),("welcome",str (cleaned contactWelcomeLimit (at message "welcome")))
  ,("state",str (wireName Pending))]))

acceptance :: Value -> Value -> Validation Value
acceptance contact message = do
 let expected = kindOf message == Just ContactAccepted && stateOf contact == Just Waiting
 check expected (H.statusCode H.badRequest400) "Unexpected contact reply"
 pure (merge contact (obj [("name",str (cleaned contactNameLimit (at message "name"))),("state",str (wireName Accepted))]))

incoming :: Value -> Value -> Validation Value
incoming contact message = do
 let text = cleanedText (at message "text")
     ident = at message "message_id"
 check (stateOf contact == Just Accepted) (H.statusCode H.conflict409) "Message before the contact was accepted"
 check (not (T.null text) && not (T.null ident)) (H.statusCode H.badRequest400) "Empty message"
 pure (obj [("id",str ident),("author",str (wireName Theirs)),("text",str text),("sent_at",get message "sent_at")])

publicView :: Value -> Text -> Value
publicView contact code = obj (
 [("id",get contact "room"),("name",get contact "name"),("state",get contact "state"),("side",get contact "side")
 ,("welcome",get contact "welcome"),("code",if T.null code then Null else str code)]
 ++ [("invitation",get contact "invitation") | stateOf contact == Just Invited])

data Contacts = Contacts
 { contactsBridge :: Bridge, contactsGuard :: MVar ()
 , contactsListeners :: MVar (M.Map Text (Async ())), contactsTicker :: MVar (Maybe (Async ())) }

newContacts :: Bridge -> IO Contacts
newContacts bridge = Contacts bridge <$> newMVar () <*> newMVar M.empty <*> newMVar Nothing

savedContacts :: Contacts -> IO (M.Map Text Value)
savedContacts contacts = loadValue (bridgeService (contactsBridge contacts)) contactsKey M.empty

storeContact :: Contacts -> Text -> Maybe Value -> IO ()
storeContact contacts room entry = do
 saved <- savedContacts contacts
 saveValue (bridgeService (contactsBridge contacts)) contactsKey (M.alter (const entry) room saved)

findContact :: Contacts -> Text -> IO Value
findContact contacts room =
 savedContacts contacts >>= maybe (failure (H.statusCode H.notFound404) unknownContact) pure . M.lookup room

savedMessages :: Contacts -> Text -> IO [Value]
savedMessages contacts room = loadValue (bridgeService (contactsBridge contacts)) (messagesKey room) []

appendMessage :: Contacts -> Text -> Value -> IO ()
appendMessage contacts room entry = do
 saved <- savedMessages contacts room
 let known = any (\item -> get item "id" == get entry "id") saved
 unless known (saveValue (bridgeService (contactsBridge contacts)) (messagesKey room) (saved ++ [entry]))

validName :: Text -> IO Text
validName raw = do
 let name = cleaned contactNameLimit raw
 require (not (T.null name)) (H.statusCode H.badRequest400) "Enter your name"
 pure name

contactCode :: Value -> IO Text
contactCode contact
 | get contact "peer" == Null = pure T.empty
 | sideOf contact == Just Inviter = confirmationCode (get contact "public") (get contact "peer") (at contact "room")
 | otherwise = confirmationCode (get contact "peer") (get contact "public") (at contact "room")

contactsView :: Contacts -> IO Value
contactsView contacts = do
 saved <- savedContacts contacts
 rows <- forM (M.elems saved) $ \contact -> publicView contact <$> contactCode contact
 pure (obj [("contacts",arr rows)])

sealFor :: Contacts -> Value -> Value -> IO Value
sealFor contacts contact body = do
 side <- maybe (failure (H.statusCode H.conflict409) unknownContact) pure (sideOf contact)
 ident <- newId
 expires <- (+ contactMessageSeconds) <$> seconds
 pack (bridgeCrypto (contactsBridge contacts)) (get contact "private") (get contact "peer") (at contact "room") (outbound side)
  (merge (obj [("id",str ident),("expires",toJSON expires)]) body)

deliver :: Value -> Value -> IO ()
deliver contact frame =
 void (request (at contact "relay") ("/api/rooms/" <> at contact "room" <> "/messages") (at contact "token") "POST" (Just frame))

inviteContact :: Contacts -> Registry -> Value -> IO Value
inviteContact contacts registry input = do
 let bridge = contactsBridge contacts
 me <- validName (at input "name")
 connection <- registryLock registry $ do
  saved <- readIORef (registrySaved registry)
  if has saved "relay_servers" then selectedConnection registry
  else validateConnection (put "format" (str connectionFormat) input)
 requireBrowser (bridgeCrypto bridge)
 HostKeys private public _ <- hostKeys bridge
 identity <- Service.corporaIdentity (bridgeService bridge)
 address <- publicId (at identity "id")
 let relay = at connection "relay"
     path = if boolean (get connection "beta") then "/beta/api/rooms" else "/api/rooms"
 room <- request relay path (at connection "token") "POST"
  (Just (obj [("public_id",str address),("corpora_id",get identity "id"),("public_key",str public),("contact",Bool True)]))
 secret <- browserToken (bridgeCrypto bridge)
 time <- seconds
 let expires = time + fromIntegral pairingTTL
     invitation = obj
      [("v",str protocol),("relay",str relay),("room",get room "room"),("token",get room "phone"),("desktop",str public)
      ,("secret",str secret),("expires",toJSON expires),("public_id",str address)]
     contact = obj
      [("side",str (wireName Inviter)),("state",str (wireName Invited)),("relay",str relay),("room",get room "room")
      ,("token",get room "desktop"),("private",str private),("public",str public),("peer",Null),("secret",str secret)
      ,("expires",toJSON expires),("me",str me),("invitation",invitation)]
 void (validated (validateInvitation time invitation))
 withMVar (contactsGuard contacts) (const (storeContact contacts (at room "room") (Just contact)))
 listen contacts (at room "room")
 pure (obj [("id",get room "room"),("invitation",invitation)])

joinContact :: Contacts -> Value -> IO Value
joinContact contacts input = do
 let bridge = contactsBridge contacts
     invitation = get input "invitation"
     room = at invitation "room"
 me <- validName (at input "name")
 time <- seconds
 relay <- validated (validateInvitation time invitation)
 requireBrowser (bridgeCrypto bridge)
 HostKeys private public _ <- hostKeys bridge
 require (str public /= get invitation "desktop") (H.statusCode H.conflict409) "This invitation is your own"
 let contact = obj
      [("side",str (wireName Guest)),("state",str (wireName Waiting)),("relay",str relay),("room",str room)
      ,("token",get invitation "token"),("private",str private),("public",str public),("peer",get invitation "desktop")
      ,("expires",get invitation "expires"),("me",str me)]
 frame <- sealFor contacts contact (obj
  [("kind",str (wireName ContactRequest)),("secret",get invitation "secret"),("name",str me)
  ,("welcome",str (cleaned contactWelcomeLimit (at input "welcome")))])
 withMVar (contactsGuard contacts) (const (storeContact contacts room (Just contact)))
 deliver contact frame
 listen contacts room
 publicView contact <$> contactCode contact

acceptContact :: Contacts -> Text -> IO Value
acceptContact contacts room = do
 contact <- findContact contacts room
 require (stateOf contact == Just Pending && sideOf contact == Just Inviter)
  (H.statusCode H.conflict409) "Nothing to accept for this contact"
 void (request (at contact "relay") ("/api/rooms/" <> room <> "/trust") (at contact "token") "POST" (Just empty))
 frame <- sealFor contacts contact (obj [("kind",str (wireName ContactAccepted)),("name",get contact "me")])
 deliver contact frame
 let accepted = merge (remove ["secret","invitation"] contact) (obj [("state",str (wireName Accepted))])
 withMVar (contactsGuard contacts) (const (storeContact contacts room (Just accepted)))
 publicView accepted <$> contactCode accepted

declineContact :: Contacts -> Text -> IO Value
declineContact contacts room = do
 contact <- findContact contacts room
 when (sideOf contact == Just Inviter) (void (deleteRoom contact))
 withMVar (contactsGuard contacts) $ \_ -> do
  storeContact contacts room Nothing
  saveValue (bridgeService (contactsBridge contacts)) (messagesKey room) ([] :: [Value])
 stopListening contacts room
 pure (obj [("id",str room),("removed",Bool True)])

sendText :: Contacts -> Text -> Value -> IO Value
sendText contacts room input = do
 contact <- findContact contacts room
 require (stateOf contact == Just Accepted) (H.statusCode H.conflict409) "Accept the contact before sending messages"
 let text = cleanedText (at input "text")
 require (not (T.null text)) (H.statusCode H.badRequest400) "Write a message first"
 ident <- newId
 sentAt <- seconds
 frame <- sealFor contacts contact (obj
  [("kind",str (wireName ContactMessage)),("message_id",str ident),("text",str text),("sent_at",toJSON sentAt)])
 deliver contact frame
 let entry = obj [("id",str ident),("author",str (wireName Mine)),("text",str text),("sent_at",toJSON sentAt)]
 withMVar (contactsGuard contacts) (const (appendMessage contacts room entry))
 pure entry

messagesView :: Contacts -> Text -> IO Value
messagesView contacts room = do
 void (findContact contacts room)
 messages <- savedMessages contacts room
 pure (obj [("messages",arr messages)])

handleFrame :: Contacts -> Text -> Value -> IO ()
handleFrame contacts room frame = do
 withMVar (contactsGuard contacts) $ \_ -> storeFrame contacts room frame
 notifyChange (bridgeService (contactsBridge contacts))

storeFrame :: Contacts -> Text -> Value -> IO ()
storeFrame contacts room frame = do
 contact <- findContact contacts room
 side <- maybe (failure (H.statusCode H.conflict409) unknownContact) pure (sideOf contact)
 let peer = fallback (get contact "peer") (get frame "sender")
 message <- unpack (bridgeCrypto (contactsBridge contacts)) (get contact "private") peer room (inbound side) frame
 time <- seconds
 case kindOf message of
  Just ContactMessage -> validated (incoming contact message) >>= appendMessage contacts room
  _ -> do
   updated <- case side of
    Inviter -> do
     proof <- constantEqual (at message "secret") (at contact "secret")
     validated (proposal time proof contact peer message)
    Guest -> validated (acceptance contact message)
   storeContact contacts room (Just updated)

receiveFrames :: Contacts -> Text -> SocketClient -> IO ()
receiveFrames contacts room client = forever $ do
 item <- socketReceive client
 forM_ item $ \delivery -> do
  handled <- try (handleFrame contacts room (get delivery "frame"))
  either (\(problem :: SomeException) -> rethrowAsync problem) pure handled
  void (socketCall client (AckMessage (get delivery "id")))

connectOnce :: Contacts -> Text -> IO ()
connectOnce contacts room = do
 awaitBrowser (bridgeCrypto (contactsBridge contacts))
 contact <- findContact contacts room
 let clock = cryptoClock (bridgeCrypto (contactsBridge contacts))
 result <- try (bracket (openSocket clock contact) closeSocket (receiveFrames contacts room))
 either (\(problem :: SomeException) -> rethrowAsync problem) pure result

listen :: Contacts -> Text -> IO ()
listen contacts room = modifyMVar_ (contactsListeners contacts) $ \running -> do
 finished <- maybe (pure True) (fmap isJust . poll) (M.lookup room running)
 if not finished then pure running else do
  worker <- async (connectOnce contacts room)
  pure (M.insert room worker running)

listenAll :: Contacts -> IO ()
listenAll contacts = savedContacts contacts >>= mapM_ (listen contacts) . M.keys

stopListening :: Contacts -> Text -> IO ()
stopListening contacts room = do
 worker <- modifyMVar (contactsListeners contacts) (\running -> pure (M.delete room running, M.lookup room running))
 mapM_ cancel worker

startContacts :: Contacts -> IO ()
startContacts contacts = do
 listenAll contacts
 modifyMVar_ (contactsTicker contacts) $ \running -> case running of
  Just _ -> pure running
  Nothing -> Just <$> Clock.subscribe (serviceClock (bridgeService (contactsBridge contacts)))
   (\tick -> when (tick `mod` contactRetryTicks == 0) (listenAll contacts))

closeContacts :: Contacts -> IO ()
closeContacts contacts = do
 modifyMVar_ (contactsTicker contacts) (\task -> mapM_ cancel task >> pure Nothing)
 modifyMVar_ (contactsListeners contacts) (\running -> mapM_ cancel running >> pure M.empty)
