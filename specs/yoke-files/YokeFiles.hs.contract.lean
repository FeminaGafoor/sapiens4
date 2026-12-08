import Std

namespace YokeFilesContract

/-
<?why>attachments keep working on every yoked machine with no disk paths
<?what>exact shapes of the card row the files store entry the fetch route the view route the send check and the sapi prompt
<?how>uploads hash bytes into the files store and cards carry the fingerprint while the sapi reads a cache copy written at send time
-/

abbrev Fingerprint := String

abbrev ByteCount := Nat

abbrev AgentId := String

abbrev AttachmentId := String

abbrev DeviceId := String

abbrev StatusCode := Nat

abbrev Base64Text := String

abbrev StoreKey := String

abbrev RoutePath := String

abbrev HttpMethod := String

abbrev CachePath := String

abbrev FileName := String

abbrev FileCount := Nat

structure Config where
  maxFileBytes : {value : ByteCount // 0 < value}

inductive AttachmentKind where
  | image
  | document
  | filepath
  | link

structure UploadRequest where
  kind : AttachmentKind
  name : Option FileName
  data : Option Base64Text
  value : Option String

structure CardRow where
  id : AttachmentId
  agent : AgentId
  kind : AttachmentKind
  name : FileName
  size : Option ByteCount
  fingerprint : Option Fingerprint
  value : Option String

structure StoredBytes where
  key : Fingerprint
  bytesFingerprint : Fingerprint
  byteCount : ByteCount

inductive UploadReply where
  | created (card : CardRow)
  | forwarded (card : CardRow)
  | refused (status : StatusCode)

inductive FetchReply where
  | found (stored : StoredBytes)
  | refused (status : StatusCode)

inductive FileViewReply where
  | file (mimeType : String) (stored : StoredBytes)
  | refused (status : StatusCode)

inductive SendCheck where
  | ready
  | stillArriving (status : StatusCode) (awaitedId : DeviceId)

structure YokeStatus where
  files_missing : FileCount

structure PromptEntry where
  kind : AttachmentKind
  name : FileName
  value : String

/-<proposition>a fingerprint is 64 lowercase hex characters-/
def FingerprintFormat (fingerprint : Fingerprint) : Prop :=
  let rightLength : Prop := fingerprint.length = 64
  let onlyHex : Prop := ∀ c ∈ fingerprint.toList, c ∈ "0123456789abcdef".toList
  rightLength ∧ onlyHex

/-<proposition>a fingerprint is the lowercase hex sha256 of the bytes-/
def FingerprintIsSha256 (fingerprint bytesSha256Hex : Fingerprint) : Prop :=
  fingerprint = bytesSha256Hex

/-<proposition>the files store holds the bytes of a card when key and size match-/
def BytesStoredFor (filesStore : List StoredBytes) (card : CardRow) : Prop :=
  ∃ stored ∈ filesStore, card.fingerprint = some stored.key ∧ card.size = some stored.byteCount

/-<proposition>a card lives under attachments agent id in the main db-/
def CardKey (card : CardRow) (key : StoreKey) : Prop :=
  key = "attachments/" ++ card.agent ++ "/" ++ card.id

/-<proposition>a stored file card has size and fingerprint and no value-/
def StoredCardShape (card : CardRow) : Prop :=
  let storedKind : Prop := card.kind ≠ .link
  let hasSize : Prop := card.size.isSome = true
  let hasFingerprint : Prop := ∃ fingerprint, card.fingerprint = some fingerprint ∧ FingerprintFormat fingerprint
  let noValue : Prop := card.value = none
  let shapeRight : Prop := hasSize ∧ hasFingerprint ∧ noValue
  storedKind → shapeRight

/-<proposition>a link card keeps its url as value and has no fingerprint-/
def LinkCardShape (card : CardRow) : Prop :=
  let isLink : Prop := card.kind = .link
  let keepsUrl : Prop := card.value.isSome = true ∧ card.fingerprint = none
  isLink → keepsUrl

/-<proposition>a files store entry is keyed by the fingerprint of its bytes-/
def StoredBytesKey (stored : StoredBytes) : Prop :=
  stored.key = stored.bytesFingerprint

/-<proposition>an accepted upload of a stored kind puts its bytes in the files store-/
def UploadStoresBytes (reply : UploadReply) (filesStore : List StoredBytes) : Prop :=
  ∀ card, (reply = .created card ∨ reply = .forwarded card) → card.kind ≠ .link → BytesStoredFor filesStore card

/-<proposition>an upload on a follower answers forwarded with the full card or a refusal-/
def ForwardedUploadReply (onFollower : Bool) (reply : UploadReply) : Prop :=
  let follower : Prop := onFollower = true
  let forwardedCard : Prop := ∃ card, reply = .forwarded card ∧ StoredCardShape card
  let refused : Prop := ∃ status, reply = .refused status
  follower → forwardedCard ∨ refused

/-<proposition>an empty or oversized upload is refused with 413-/
def SizeOutOfRangeRefused (config : Config) (request : UploadRequest) (byteCount : ByteCount) (reply : UploadReply) : Prop :=
  let storedKind : Prop := request.kind ≠ .link
  let sizeOutOfRange : Prop := byteCount = 0 ∨ config.maxFileBytes.val < byteCount
  let badUpload : Prop := storedKind ∧ sizeOutOfRange
  let refusedTooLarge : Prop := reply = .refused 413
  badUpload → refusedTooLarge

/-<proposition>the fetch route is a get on yoke file with the fingerprint-/
def FetchRoute (askedFingerprint : Fingerprint) (method : HttpMethod) (path : RoutePath) : Prop :=
  let isGet : Prop := method = "GET"
  let rightPath : Prop := path = "/api/yoke/file/" ++ askedFingerprint
  isGet ∧ rightPath

/-<proposition>the fetch route answers found 404 or 400 by what the files store holds-/
def FetchRouteReply (askedFingerprint : Fingerprint) (filesStore : List StoredBytes) (reply : FetchReply) : Prop :=
  let badFormat : Prop := ¬ FingerprintFormat askedFingerprint
  let held : Prop := ∃ stored ∈ filesStore, stored.key = askedFingerprint
  let answersBadRequest : Prop := badFormat → reply = .refused 400
  let answersFound : Prop := ¬ badFormat ∧ held → ∃ stored ∈ filesStore, stored.key = askedFingerprint ∧ reply = .found stored
  let answersMissing : Prop := ¬ badFormat ∧ ¬ held → reply = .refused 404
  answersBadRequest ∧ answersFound ∧ answersMissing

/-<proposition>the view route is a get on the file of an agent or group attachment-/
def ViewRoute (ownerKind : String) (owner : AgentId) (attachment : AttachmentId) (method : HttpMethod) (path : RoutePath) : Prop :=
  let isGet : Prop := method = "GET"
  let knownOwner : Prop := ownerKind = "agents" ∨ ownerKind = "groups"
  let rightPath : Prop := path = "/api/" ++ ownerKind ++ "/" ++ owner ++ "/attachments/" ++ attachment ++ "/file"
  isGet ∧ knownOwner ∧ rightPath

/-<proposition>the view route answers the bytes from the files store 404 or 409-/
def ViewRouteReply (owner : AgentId) (card : Option CardRow) (filesStore : List StoredBytes) (reply : FileViewReply) : Prop :=
  let opens : CardRow → Prop := fun c => c.agent = owner ∧ (c.kind = .image ∨ c.kind = .document)
  let answersUnknown : Prop := (∀ c, card = some c → ¬ opens c) → reply = .refused 404
  let answersFile : Prop := ∀ c, card = some c → opens c → BytesStoredFor filesStore c → ∃ stored ∈ filesStore, c.fingerprint = some stored.key ∧ ∃ mime, reply = .file mime stored
  let answersArriving : Prop := ∀ c, card = some c → opens c → ¬ BytesStoredFor filesStore c → reply = .refused 409
  answersUnknown ∧ answersFile ∧ answersArriving

/-<proposition>the view reply names one of the known file types-/
def ViewMimeType (reply : FileViewReply) : Prop :=
  ∀ mime stored, reply = .file mime stored → mime ∈ ["image/png", "image/jpeg", "image/gif", "image/webp", "application/pdf", "text/plain", "text/csv", "application/octet-stream"]

/-<proposition>sending a stored file card needs its bytes or answers 409 naming the machine it waits for-/
def SendCheckReply (card : CardRow) (filesStore : List StoredBytes) (awaitedId : DeviceId) (check : SendCheck) : Prop :=
  let storedKind : Prop := card.kind ≠ .link
  let present : Prop := BytesStoredFor filesStore card
  let readyWhenPresent : Prop := present → check = .ready
  let waitsWhenMissing : Prop := ¬ present → check = .stillArriving 409 awaitedId
  let checkMatches : Prop := readyWhenPresent ∧ waitsWhenMissing
  storedKind → checkMatches

/-<proposition>the yoke status reports how many cards still miss their bytes-/
def FilesMissingReported (status : YokeStatus) (cardsWithoutBytes : FileCount) : Prop :=
  status.files_missing = cardsWithoutBytes

/-<proposition>the sapi gets a cache path named by fingerprint and file name-/
def PromptUsesCachePath (cacheRoot : CachePath) (card : CardRow) (entry : PromptEntry) : Prop :=
  let storedKind : Prop := card.kind ≠ .link
  let sameCard : Prop := entry.kind = card.kind ∧ entry.name = card.name
  let cachePathGiven : Prop := ∃ fingerprint, card.fingerprint = some fingerprint ∧ entry.value = cacheRoot ++ "/" ++ fingerprint ++ "/" ++ card.name
  let entryRight : Prop := sameCard ∧ cachePathGiven
  storedKind → entryRight

/-<proposition>a cache copy holds the same bytes as its card-/
def CacheCopyMatches (card : CardRow) (cacheWritten : Bool) (cacheBytesFingerprint : Fingerprint) : Prop :=
  let written : Prop := cacheWritten = true
  let sameBytes : Prop := card.fingerprint = some cacheBytesFingerprint
  written → sameBytes

/-<proposition>the cache is never the only copy of a file-/
def CacheIsNotTruth (card : CardRow) (filesStore : List StoredBytes) (cacheHasFile : Bool) : Prop :=
  let cached : Prop := cacheHasFile = true
  let inFilesStore : Prop := BytesStoredFor filesStore card
  cached → inFilesStore

end YokeFilesContract
