import Std

namespace YokeFiles

/-
<?why>a file attached on one machine opens on every yoked machine
<?what>the main db holds a yoked card per file and a current only files store holds the bytes by fingerprint
<?how>a machine missing bytes fetches them from a machine that holds them starting with the previous writer and keeps them only when the fingerprint matches, and every machine opens a file from its own files store
-/

abbrev Fingerprint := String

abbrev ByteCount := Nat

abbrev FileName := String

abbrev MachinePath := String

abbrev DeviceId := String

structure Config where
  maxFileBytes : {value : ByteCount // 0 < value}

inductive FileKind where
  | image
  | document
  | voice

structure FileCard where
  name : FileName
  kind : FileKind
  byteCount : ByteCount
  fingerprint : Fingerprint
  machinePath : Option MachinePath

structure StoredFile where
  fingerprint : Fingerprint
  byteCount : ByteCount
  bytesFingerprint : Fingerprint

inductive ViewReply where
  | shown (fingerprint : Fingerprint)
  | stillArriving
  | notViewable

inductive CardStatus where
  | ready
  | waitingFor (writerId : DeviceId)

structure Machine where
  deviceId : DeviceId
  writerId : DeviceId
  previousWriterId : Option DeviceId
  holderReachable : Bool
  cards : List FileCard
  storedFiles : List StoredFile
  filesStoreKeepsHistory : Bool

/-<proposition>a machine misses the bytes of a card when no stored file has its fingerprint-/
def BytesMissing (machine : Machine) (card : FileCard) : Prop :=
  ∀ stored ∈ machine.storedFiles, stored.fingerprint ≠ card.fingerprint

/-<proposition>a file card never exceeds the file size limit-/
def FileWithinLimit (config : Config) (card : FileCard) : Prop :=
  card.byteCount ≤ config.maxFileBytes.val

/-<proposition>a file card never holds a machine path-/
def NoDiskPaths (card : FileCard) : Prop :=
  card.machinePath = none

/-<proposition>a follower that caught up with yoking has the same cards as the writer-/
def CardIsYoked (writerMachine followerMachine : Machine) (yokeCaughtUp : Bool) : Prop :=
  let caughtUp : Prop := yokeCaughtUp = true
  let sameCards : Prop := followerMachine.cards = writerMachine.cards
  caughtUp → sameCards

/-<proposition>the files store keeps only the latest bytes and no history-/
def BytesLatestOnly (machine : Machine) : Prop :=
  machine.filesStoreKeepsHistory = false

/-<proposition>stored bytes always match the fingerprint they are stored under-/
def HashMatchesBytes (machine : Machine) : Prop :=
  ∀ stored ∈ machine.storedFiles, stored.bytesFingerprint = stored.fingerprint

/-<proposition>the writer accepts a new card only together with its bytes-/
def WriterAcceptsOnlyWithBytes (machineBefore machineAfter : Machine) (card : FileCard) : Prop :=
  let isWriter : Prop := machineAfter.deviceId = machineAfter.writerId
  let newlyAccepted : Prop := card ∉ machineBefore.cards ∧ card ∈ machineAfter.cards
  let acceptedByWriter : Prop := isWriter ∧ newlyAccepted
  let bytesPresent : Prop := ¬ BytesMissing machineAfter card
  acceptedByWriter → bytesPresent

/-<proposition>a machine with a card but no bytes fetches them from a reachable holder starting with the previous writer-/
def MissingBytesFetched (machine : Machine) (card : FileCard) (holderIds : List DeviceId) (fetchRequestedFrom : Option DeviceId) : Prop :=
  let cardKnown : Prop := card ∈ machine.cards
  let holderReachable : Prop := holderIds ≠ []
  let needsFetch : Prop := cardKnown ∧ holderReachable ∧ BytesMissing machine card
  let fromHolder : Prop := ∃ holderId ∈ holderIds, fetchRequestedFrom = some holderId
  let previousWriterFirst : Prop := ∀ previousId, machine.previousWriterId = some previousId → previousId ∈ holderIds → fetchRequestedFrom = some previousId
  needsFetch → fromHolder ∧ previousWriterFirst

/-<proposition>fetched bytes are kept only when fingerprint and size match the card-/
def FetchVerified (card : FileCard) (fetched : StoredFile) (fetchedKept : Bool) : Prop :=
  let kept : Prop := fetchedKept = true
  let fingerprintMatches : Prop := fetched.bytesFingerprint = card.fingerprint
  let sizeMatches : Prop := fetched.byteCount = card.byteCount
  let fetchValid : Prop := fingerprintMatches ∧ sizeMatches
  kept → fetchValid

/-<proposition>a missing file is fetched again when a holder becomes reachable without a timer-/
def RetryOnReconnect (machineBefore machineAfter : Machine) (card : FileCard) (fetchRequested waitedForTimer : Bool) : Prop :=
  let reconnected : Prop := machineBefore.holderReachable = false ∧ machineAfter.holderReachable = true
  let stillMissing : Prop := card ∈ machineAfter.cards ∧ BytesMissing machineAfter card
  let retryNeeded : Prop := reconnected ∧ stillMissing
  let fetchesNow : Prop := fetchRequested = true ∧ waitedForTimer = false
  retryNeeded → fetchesNow

/-<proposition>a card shows the machine it waits for until its bytes arrive-/
def WaitingShown (machine : Machine) (card : FileCard) (status : CardStatus) : Prop :=
  let awaitedId : DeviceId := if machine.deviceId = machine.writerId then machine.previousWriterId.getD machine.writerId else machine.writerId
  let showsWaiting : Prop := status = .waitingFor awaitedId
  let showsReady : Prop := status = .ready
  let missingShown : Prop := BytesMissing machine card → showsWaiting
  let presentShown : Prop := ¬ BytesMissing machine card → showsReady
  missingShown ∧ presentShown

/-<proposition>bytes that no card points to are removed-/
def UnreferencedRemoved (machine : Machine) : Prop :=
  ∀ stored ∈ machine.storedFiles, ∃ card ∈ machine.cards, card.fingerprint = stored.fingerprint

/-<proposition>cards with the same fingerprint share one stored copy-/
def SameBytesStoredOnce (machine : Machine) : Prop :=
  (machine.storedFiles.map (·.fingerprint)).Nodup

/-<proposition>only image and document cards open in the file viewer-/
def Viewable (card : FileCard) : Prop :=
  card.kind = .image ∨ card.kind = .document

/-<proposition>a machine holding the bytes opens the file from its own files store without asking another machine-/
def OpensWhereBytesHeld (machine : Machine) (card : FileCard) (reply : ViewReply) (answeredBy : DeviceId) : Prop :=
  let canOpen : Prop := card ∈ machine.cards ∧ Viewable card ∧ ¬ BytesMissing machine card
  let opensLocally : Prop := reply = .shown card.fingerprint ∧ answeredBy = machine.deviceId
  canOpen → opensLocally

/-<proposition>opening a file whose bytes have not arrived says it is still arriving-/
def OpenWaitsForBytes (machine : Machine) (card : FileCard) (reply : ViewReply) : Prop :=
  let arriving : Prop := card ∈ machine.cards ∧ Viewable card ∧ BytesMissing machine card
  arriving → reply = .stillArriving

/-<proposition>a voice card never opens in the file viewer-/
def OnlyFilesOpen (card : FileCard) (reply : ViewReply) : Prop :=
  ¬ Viewable card → reply = .notViewable

end YokeFiles
