import io.Relay
import io.CryptoWindow

open Lean
namespace Spec.YokeFiles

private def maxFileBytes : Nat := 10 * 1024 * 1024

private def fingerprintLength : Nat := 64

private def hexDigits : List Char := "0123456789abcdef".toList

private def notAFingerprint : String := "not-a-fingerprint"

private def unknownFingerprint : String := "".pushn '0' fingerprintLength

private def planText : String := "Quarterly plan, third draft"

private def planBase64 : String := "UXVhcnRlcmx5IHBsYW4sIHRoaXJkIGRyYWZ0"

private def budgetText : String := "Shared budget sheet"

private def budgetBase64 : String := "U2hhcmVkIGJ1ZGdldCBzaGVldA=="

private def fileRoute (fingerprint : String) : String := "/api/yoke/file/" ++ fingerprint

private def attachmentsOf (owner : String) : String := "/api/agents/" ++ owner ++ "/attachments"

private def zeroBytesBase64 (count : Nat) : String :=
  let padding := match count % 3 with
    | 1 => "AA=="
    | 2 => "AAA="
    | _ => ""
  "".pushn 'A' (4 * (count / 3)) ++ padding

private def wellFormed (fingerprint : String) : Bool :=
  fingerprint.length == fingerprintLength && fingerprint.toList.all hexDigits.contains

private def upload (host : Host) (owner name data : String) : IO Json :=
  host.api "POST" (attachmentsOf owner) (json% {kind: "document", name: $(name), data: $(data)}) 201

private def storedCard (card : Json) (owner name : String) (size : Nat) (directory : System.FilePath) : Except String String := do
  fieldsMatch card (json% {agent: $(owner), kind: "document", name: $(name), size: $(size)})
  let fingerprint ← stringField card "fingerprint"
  requireThat "the fingerprint is not 64 lowercase hex characters" (wellFormed fingerprint)
  requireThat "the card still carries a value" (card.getObjVal? "value").toOption.isNone
  requireThat "the card names a disk path" (!card.compress.contains directory.toString)
  return fingerprint

private def fetchStatus (host : Host) (fingerprint : String) : IO Nat := do
  return (← request host.url "GET" (fileRoute fingerprint)).status

private def reviewRequest : String := "Review the attached file"

private def pathStops : List Char := [' ', '"', '\'', '\n', '`', '(', '<', '[']

private def corporaRoute (identity : String) : String := "/api/host/corpora/" ++ identity

private def messagesOf (owner : String) : String := "/api/agents/" ++ owner ++ "/messages"

private def requestPairing (authority device : Host) (qr : Json) : IO (Json × Json) := do
  let pairing ← device.api "POST" "/api/host/pair" qr 202
  let pending ← untilSome "host consent prompt" do
    let status ← authority.api "GET" "/api/remote"
    let pending ← IO.ofExcept <| status.getObjVal? "pending"
    return if pending == .null then none else some pending
  let code ← IO.ofExcept <| stringField pending "confirmation_code"
  IO.ofExcept do
    requireThat "confirmation code missing" (!code.isEmpty)
    fieldsMatch pairing (json% {code: $(code)})
  return (pairing, pending)

private def invitationFor (authority : Host) (relay admin : String) : IO Json := do
  let invitation ← authority.api "POST" "/api/remote/pair" (json% {relay: $(relay), token: $(admin)}) 201
  IO.ofExcept <| invitation.getObjVal? "qr"

private def approvePairing (authority device : Host) (pairing peer : Json) : IO Unit := do
  discard <| authority.api "POST" "/api/remote/approve" (json% {peer: $(peer)})
  let pairId ← IO.ofExcept <| stringField pairing "id"
  discard <| untilSome "approved device registration" do
    let state ← device.api "GET" ("/api/host/pair/" ++ pairId)
    return if (← IO.ofExcept <| stringField state "state") == "approved" then some () else none

private def awaitReplica (device : Host) (identity : String) : IO Json :=
  untilSome "replica pull through the relay" do
    let status ← device.api "GET" "/api/host/yoke"
    let some entry := (status.getObjVal? identity).toOption | return none
    let some applied := (entry.getObjValAs? Nat "applied").toOption | return none
    return if applied > 0 then some entry else none

private def writerOf (host : Host) (route : String) : IO (Option Json) := do
  let attempt ← (request host.url "GET" (route ++ "/api/yoke/history?after=0")).toBaseIO
  let .ok reply := attempt | return none
  if reply.status != 200 then return none
  let some page := (Json.parse reply.body).toOption | return none
  let some claim := (page.getObjVal? "writer").toOption | return none
  return if claim == Json.null then none else some claim

private def placeOf (host : Host) (route : String) : IO Json := do
  let corpora ← host.api "GET" (route ++ "/api/corpora")
  IO.ofExcept do (← corpora.getObjVal? "environment").getObjVal? "id"

private def locationOf (host : Host) (identity : String) : IO (Option String) := do
  let records ← IO.ofExcept <| (← host.api "GET" "/api/host").getObjValAs? (Array Json) "corpora"
  let some record := records.find? (fun item => (item.getObjVal? "id").toOption == some (toJson identity)) | return none
  return (stringField record "location").toOption

private def yokeDevice (authority device : Host) (relay admin identity : String) : IO Nat := do
  let qr ← invitationFor authority relay admin
  let (pairing, pending) ← requestPairing authority device qr
  approvePairing authority device pairing (← IO.ofExcept <| pending.getObjVal? "peer")
  let enabled ← device.api "POST" ("/api/host/yoke/" ++ identity) (Json.mkObj [])
  IO.ofExcept <| fieldsMatch enabled (json% {corpora: $(identity), yoke: true})
  let entry ← awaitReplica device identity
  IO.ofExcept do
    fieldsMatch entry (json% {skipped: 0})
    entry.getObjValAs? Nat "after"

private def awaitBytesHeld (device : Host) (identity : String) (positionBefore : Nat) : IO Unit :=
  discard <| untilSome "the card and its bytes on the follower" (limit := 180) do
    let status ← device.api "GET" "/api/host/yoke"
    let some entry := (status.getObjVal? identity).toOption | return none
    let position := (entry.getObjValAs? Nat "after").toOption.getD 0
    let missing := (entry.getObjValAs? Nat "files_missing").toOption
    return if positionBefore < position && missing == some 0 then some () else none

private def takeOver (device : Host) (identity : String) : IO Json := do
  let requested ← device.api "POST" ("/api/host/yoke/" ++ identity ++ "/takeover") (Json.mkObj []) 202
  IO.ofExcept <| fieldsMatch requested (json% {corpora: $(identity), takeover: "requested"})
  let route := corporaRoute identity
  let claim ← untilSome "the takeover claim" (writerOf device route) (limit := 180)
  IO.ofExcept <| fieldsMatch claim (json% {environment: $(← placeOf device route), term: 1})
  return claim

private def sendWith (host : Host) (route owner cardId : String) : IO Reply :=
  request host.url "POST" (route ++ messagesOf owner) (json% {text: $(reviewRequest), attachments: [$(cardId)]})

private def awaitSendAccepted (host : Host) (route owner cardId : String) : IO Unit :=
  discard <| untilSome "the send to be accepted" (limit := 180) do
    let reply ← sendWith host route owner cardId
    if reply.status == 202 then return some ()
    if reply.status == 409 then return none
    throw <| IO.userError s!"send answered {reply.status}"

private def promptWith (directory : System.FilePath) (marker : String) : IO (Option String) := do
  let prompts := directory / "fixture-prompts"
  unless ← prompts.pathExists do return none
  for entry in ← prompts.readDir do
    let text ← IO.FS.readFile entry.path
    if text.contains marker then return some text
  return none

private def pathEnding (text suffix : String) : Option String :=
  match text.splitOn suffix with
  | before :: _ :: _ =>
    let start := before.toList.reverse.takeWhile (fun c => !pathStops.contains c)
    some (String.ofList start.reverse ++ suffix)
  | _ => none

/-- Given an authority holding an uploaded document and a device yoked to it that holds the card and its bytes
When the authority goes away, the device takes over and sends a message with the document
Then the send is accepted and the Sapi prompt on the device names a cache copy whose bytes match the upload
Checks: CardIsYoked, MissingBytesFetched, FetchVerified, NoDiskPaths, FilesMissingReported, PromptUsesCachePath, CacheCopyMatches -/
def attachOnOneMachineOpensOnTheOther : IO Unit := withRelay fun relay admin =>
  IO.FS.withTempDir fun authorityDir => IO.FS.withTempDir fun deviceDir => do
    let (owner, identity, card) ← withCryptoHost authorityDir fun authority => do
      let owner ← authority.chief
      let identity ← IO.ofExcept <| stringField (← authority.api "GET" "/api/corpora") "id"
      withCryptoHost deviceDir fun device => do
        let positionBefore ← yokeDevice authority device relay admin identity
        let card ← upload authority owner "plan.txt" planBase64
        awaitBytesHeld device identity positionBefore
        return (owner, identity, card)
    let fingerprint ← IO.ofExcept <| storedCard card owner "plan.txt" planText.utf8ByteSize authorityDir
    let cardId ← IO.ofExcept <| stringField card "id"
    withCryptoHost deviceDir fun device => do
      discard <| takeOver device identity
      let sent ← sendWith device (corporaRoute identity) owner cardId
      IO.ofExcept <| requireThat s!"the send answered {sent.status}" (sent.status == 202)
      let suffix := "/" ++ fingerprint ++ "/plan.txt"
      let prompt ← untilSome "the Sapi prompt with the attachment" (promptWith deviceDir suffix) (limit := 180)
      let some cached := pathEnding prompt suffix | throw <| IO.userError "The prompt does not name the cache copy"
      IO.ofExcept <| requireThat "the cache copy differs from the upload" ((← IO.FS.readFile cached) == planText)

/-- Given a device that took over as writer and an authority that follows it
When the authority uploads a document
Then the upload is forwarded with its full card, the writer holds the bytes, and the writer can send it
Checks: ForwardedUploadReply, UploadStoresBytes, WriterAcceptsOnlyWithBytes, StoredCardShape, SendCheckReply -/
def attachOnFollowerReachesEveryone : IO Unit := withRelay fun relay admin =>
  IO.FS.withTempDir fun authorityDir => IO.FS.withTempDir fun deviceDir => do
    let (owner, identity) ← withCryptoHost authorityDir fun authority => do
      let owner ← authority.chief
      let identity ← IO.ofExcept <| stringField (← authority.api "GET" "/api/corpora") "id"
      withCryptoHost deviceDir fun device => discard <| yokeDevice authority device relay admin identity
      return (owner, identity)
    let route := corporaRoute identity
    let devicePlace ← withCryptoHost deviceDir fun device => do
      discard <| takeOver device identity
      placeOf device route
    withCryptoHost authorityDir fun authority => withCryptoHost deviceDir fun device => do
      discard <| untilSome "the old writer to follow the new one" (limit := 180) do
        let some claim ← writerOf authority "" | return none
        return if (claim.getObjVal? "environment").toOption == some devicePlace then some () else none
      let forwarded ← authority.api "POST" (attachmentsOf owner)
        (json% {kind: "document", name: "budget.txt", data: $(budgetBase64)}) 202
      let (cardId, fingerprint) ← IO.ofExcept do
        fieldsMatch forwarded (json% {forwarded: true})
        let fingerprint ← storedCard forwarded owner "budget.txt" budgetText.utf8ByteSize authorityDir
        return (← stringField forwarded "id", fingerprint)
      awaitSendAccepted device route owner cardId
      let held ← request device.url "GET" (route ++ fileRoute fingerprint)
      IO.ofExcept <| requireThat "the writer does not hold the forwarded bytes" (held.status == 200)
      IO.ofExcept <| requireThat "the new writer lost its link" ((← locationOf device identity) == some "Local")

/-- Given a host holding one uploaded document
When the fetch route is asked for that document, for a malformed fingerprint, and for a well formed unknown one
Then it answers 200, 400 and 404
Checks: FetchRoute, FetchRouteReply, FingerprintFormat, UploadStoresBytes -/
def refuseBytesThatDoNotMatch : IO Unit := IO.FS.withTempDir fun directory =>
  withHost directory fun host => do
    let owner ← host.chief
    let card ← upload host owner "plan.txt" planBase64
    let fingerprint ← IO.ofExcept <| storedCard card owner "plan.txt" planText.utf8ByteSize directory
    let found ← fetchStatus host fingerprint
    let malformed ← fetchStatus host notAFingerprint
    let unknown ← fetchStatus host unknownFingerprint
    IO.ofExcept do
      requireThat "a stored document was not found" (found == 200)
      requireThat "a malformed fingerprint was not refused as a bad request" (malformed == 400)
      requireThat "an unknown fingerprint was not reported missing" (unknown == 404)

/-- Given a host with the file size limit
When an empty file, a file exactly at the limit, and a file one byte over the limit are uploaded
Then the empty and oversize files are refused with 413 and get no card, and the file at the limit is accepted
Checks: SizeOutOfRangeRefused, FileWithinLimit, StoredCardShape -/
def refuseEmptyAndOversizeFiles : IO Unit := IO.FS.withTempDir fun directory =>
  withHost directory fun host => do
    let owner ← host.chief
    for (name, size) in [("empty.txt", 0), ("too-large.bin", maxFileBytes + 1)] do
      let refused ← request host.url "POST" (attachmentsOf owner)
        (json% {kind: "document", name: $(name), data: $(zeroBytesBase64 size)})
      IO.ofExcept do
        requireThat s!"{name} was not refused with 413" (refused.status == 413)
        requireThat s!"{name} got a card" (!refused.body.contains "fingerprint")
    let atLimit ← upload host owner "at-limit.bin" (zeroBytesBase64 maxFileBytes)
    discard <| IO.ofExcept <| storedCard atLimit owner "at-limit.bin" maxFileBytes directory

/-- Given a host
When the same document is uploaded twice under two names and a different document once
Then both copies of the same document share one fingerprint, the other document has its own,
every reply has size and fingerprint and no value or disk path, and the shared bytes can be fetched
Checks: SameBytesStoredOnce, NoDiskPaths, StoredCardShape, FingerprintFormat, FetchRouteReply -/
def sameFileStoredOnceWithoutDiskPaths : IO Unit := IO.FS.withTempDir fun directory =>
  withHost directory fun host => do
    let owner ← host.chief
    let first ← upload host owner "budget.txt" budgetBase64
    let second ← upload host owner "budget copy.txt" budgetBase64
    let other ← upload host owner "plan.txt" planBase64
    let firstPrint ← IO.ofExcept <| storedCard first owner "budget.txt" budgetText.utf8ByteSize directory
    let secondPrint ← IO.ofExcept <| storedCard second owner "budget copy.txt" budgetText.utf8ByteSize directory
    let otherPrint ← IO.ofExcept <| storedCard other owner "plan.txt" planText.utf8ByteSize directory
    let shared ← fetchStatus host firstPrint
    IO.ofExcept do
      requireThat "the same bytes got two fingerprints" (firstPrint == secondPrint)
      requireThat "different bytes share a fingerprint" (firstPrint != otherPrint)
      requireThat "two uploads share one card id" ((← stringField first "id") != (← stringField second "id"))
      requireThat "the shared bytes cannot be fetched" (shared == 200)

private def knownFileTypes : List String :=
  ["image/png", "image/jpeg", "image/gif", "image/webp", "application/pdf", "text/plain", "text/csv", "application/octet-stream"]

private def nullDevice : String := if System.Platform.isWindows then "NUL" else "/dev/null"

private def viewRoute (owner cardId : String) : String := attachmentsOf owner ++ "/" ++ cardId ++ "/file"

private def fileTypeOf (host : Host) (path : String) : IO String := do
  let output ← IO.Process.output {cmd := "curl", args := #["--disable", "--noproxy", "*", "--silent", "--show-error",
    "--max-time", "12", "--header", "X-Sapiens-Local: 1", "--output", nullDevice, "--write-out", "%{content_type}", host.url ++ path]}
  unless output.exitCode == 0 do throw <| IO.userError s!"GET {path}: {output.stderr}"
  return ((output.stdout.splitOn ";").headD "").trimAscii.toString

/-- Given two yoked machines, the writer and a follower, caught up, and a second agent on the writer
When a document is uploaded on the writer and the follower's yoke status shows no files missing
Then the follower's own copy, opened after the writer is gone, answers the file route with 200,
the exact uploaded bytes and a known file type, and the same route for the other agent answers 404 without the bytes.
The still arriving answer (409) needs a way to hold the file fetch, so it is covered at the code step.
Checks: OpensWhereBytesHeld, Viewable, ViewRoute, ViewRouteReply, ViewMimeType -/
def attachedOnHostOpensOnFollower : IO Unit := withRelay fun relay admin =>
  IO.FS.withTempDir fun authorityDir => IO.FS.withTempDir fun deviceDir => do
    let (owner, colleague, identity, card) ← withCryptoHost authorityDir fun authority => do
      let owner ← authority.chief
      let colleague ← authority.agent "Colleague"
      let identity ← IO.ofExcept <| stringField (← authority.api "GET" "/api/corpora") "id"
      withCryptoHost deviceDir fun device => do
        let positionBefore ← yokeDevice authority device relay admin identity
        let card ← upload authority owner "plan.txt" planBase64
        awaitBytesHeld device identity positionBefore
        return (owner, colleague, identity, card)
    let cardId ← IO.ofExcept <| stringField card "id"
    withHost (deviceDir / "yoke" / identity) fun follower => do
      let opened ← request follower.url "GET" (viewRoute owner cardId)
      let fileType ← fileTypeOf follower (viewRoute owner cardId)
      let refused ← request follower.url "GET" (viewRoute colleague cardId)
      IO.ofExcept do
        requireThat s!"the follower answered {opened.status} for the owner's file" (opened.status == 200)
        requireThat "the follower's copy differs from the upload" (opened.body == planText)
        requireThat s!"{fileType} is not a known file type" (knownFileTypes.contains fileType)
        requireThat s!"another agent's request answered {refused.status}" (refused.status == 404)
        requireThat "another agent's request leaked the bytes" (!refused.body.contains planText)

end Spec.YokeFiles
