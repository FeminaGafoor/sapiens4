import io.Relay
import io.CryptoWindow

open Lean
namespace Spec.Founder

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

def approveOneDeviceThenRevokeItsMailbox : IO Unit := withRelay fun relay admin =>
  IO.FS.withTempDir fun authorityDir => IO.FS.withTempDir fun deviceDir => do
    withCryptoHost authorityDir fun authority => do
      let marker := "UnlistedReviewer"
      discard <| authority.agent marker
      let identity ← IO.ofExcept <| stringField (← authority.api "GET" "/api/corpora") "id"
      let qr ← invitationFor authority relay admin
      let mailbox ← IO.ofExcept <| stringField qr "room"
      let token ← IO.ofExcept <| stringField qr "token"
      let secret ← IO.ofExcept <| stringField qr "secret"
      let discoveryPath := "/api/corpora/" ++ (← IO.ofExcept <| stringField qr "public_id")
      let discover ← request relay "GET" discoveryPath
      IO.ofExcept do
        requireThat "discovery should be available" (discover.status == 200)
        let publicInfo ← Json.parse discover.body
        discard <| publicInfo.getObjValAs? Float "expires"
        let keys := (← publicInfo.getObj?).toList.map Prod.fst
        requireThat "unexpected public discovery fields" (keys == ["desktop", "expires", "public_id"])
        fieldsMatch publicInfo (json% {desktop: $(← qr.getObjVal? "desktop"), public_id: $(← qr.getObjVal? "public_id")})
        requireThat "discovery leaked private data" ([marker, admin, token, secret].all (!discover.body.contains ·))
        requireThat "invitation exposed relay administration" (!qr.compress.contains admin)
      let route := "/api/host/corpora/" ++ identity
      withCryptoHost deviceDir fun device => do
        let (pairing, pending) ← requestPairing authority device qr
        let registry := do IO.ofExcept <| (← device.api "GET" "/api/host").getObjVal? "corpora"
        let before ← registry
        let denied ← request device.url "GET" (route ++ "/api/state")
        IO.ofExcept <| verifyDenial "pending device" 404 denied before (← registry) [marker, admin, token, secret]
        let peer ← IO.ofExcept <| pending.getObjVal? "peer"
        let mismatch ← authority.api "POST" "/api/remote/approve" (json% {peer: "different-pending-device"}) 409
        let unchanged ← authority.api "GET" "/api/remote"
        IO.ofExcept do
          fieldsMatch unchanged (json% {paired: false, pending: $(pending)})
          requireThat "denied approval disclosed credentials" ([admin, token, secret].all (!mismatch.compress.contains ·))
        approvePairing authority device pairing peer
        let remoteState ← device.api "GET" (route ++ "/api/state")
        IO.ofExcept do
          discard <| uniqueRecord (← remoteState.getObjVal? "agents") "name" (toJson marker)
          fieldsMatch (← remoteState.getObjVal? "corpora") (json% {id: $(identity)})
        let before ← authority.api "GET" "/api/remote"
        let refused ← request device.url "POST" (route ++ "/api/remote/revoke") (json% {})
        let after ← authority.api "GET" "/api/remote"
        IO.ofExcept do
          fieldsMatch before (json% {paired: true, invitation: null})
          requireThat "paired status disclosed credentials" ([admin, token, secret].all (!before.compress.contains ·))
          verifyDenial "remote cannot administer pairing" 403 refused (← before.getObjVal? "fingerprint")
            (← after.getObjVal? "fingerprint") [marker, admin, token, secret]
        let hidden ← request relay "GET" discoveryPath
        IO.ofExcept <| requireThat "paired device remained discoverable" (hidden.status == 404)
      withCryptoHost deviceDir fun device => do
        let saved ← device.api "GET" (route ++ "/api/corpora")
        IO.ofExcept <| fieldsMatch saved (json% {id: $(identity)})
        let revoked ← authority.api "POST" "/api/remote/revoke" (json% {})
        IO.ofExcept <| fieldsMatch revoked (json% {revoked: true, relay_deleted: true})
        let before ← authority.api "GET" "/api/corpora"
        let denied ← request relay "GET" ("/api/rooms/" ++ mailbox ++ "/messages") none #[s!"Authorization: Bearer {token}"]
        IO.ofExcept <| verifyDenial "revoked mailbox" 401 denied before (← authority.api "GET" "/api/corpora") [marker, admin, token, secret]
    withCryptoHost authorityDir fun authority => do
      IO.ofExcept <| fieldsMatch (← authority.api "GET" "/api/remote") (json% {paired: false, enabled: false, invitation: null})

def withdrawConsentBeforeTheOtherDeviceApproves : IO Unit := withRelay fun relay admin =>
  IO.FS.withTempDir fun hostDir => IO.FS.withTempDir fun deviceDir => do
    withCryptoHost hostDir fun authority => withCryptoHost deviceDir fun device => do
      let qr ← invitationFor authority relay admin
      let (pairing, pending) ← requestPairing authority device qr
      let path := "/api/host/pair/" ++ (← IO.ofExcept <| stringField pairing "id")
      let cancelled ← device.api "POST" path (json% {})
      IO.ofExcept do fieldsMatch cancelled (json% {state: "cancelled", code: $(← pairing.getObjVal? "code")})
      let peer ← IO.ofExcept <| pending.getObjVal? "peer"
      discard <| authority.api "POST" "/api/remote/approve" (json% {peer: $(peer)})
      IO.ofExcept <| requireThat "late approval replaced cancellation" ((← device.api "GET" path) == cancelled)
      IO.ofExcept <| requireThat "repeat cancellation changed the receipt" ((← device.api "POST" path (json% {})) == cancelled)
    withCryptoHost deviceDir fun device => do
      let registered ← IO.ofExcept <| (← device.api "GET" "/api/host").getObjValAs? (Array Json) "corpora"
      let locations ← IO.ofExcept <| registered.mapM (fun corpora => stringField corpora "location")
      IO.ofExcept <| requireThat "cancelled device registered a remote corpora" (locations.toList == ["Local"])

def keepOneHostKeyAcrossPairings : IO Unit := withRelay fun relay admin =>
  IO.FS.withTempDir fun directory => do
    let original ← withCryptoHost directory fun host => do
      let key ← IO.ofExcept <| stringField (← invitationFor host relay admin) "desktop"
      let revoked ← host.api "POST" "/api/remote/revoke" (json% {})
      IO.ofExcept <| fieldsMatch revoked (json% {revoked: true})
      let again ← IO.ofExcept <| stringField (← invitationFor host relay admin) "desktop"
      IO.ofExcept <| requireThat "pairing made a new host key" (again == key)
      let cleared ← host.api "POST" "/api/remote/revoke" (json% {})
      IO.ofExcept <| fieldsMatch cleared (json% {revoked: true})
      return key
    withCryptoHost directory fun host => do
      let restarted ← IO.ofExcept <| stringField (← invitationFor host relay admin) "desktop"
      IO.ofExcept <| requireThat "restart made a new host key" (restarted == original)

private def awaitReplica (device : Host) (identity : String) : IO Json :=
  untilSome "replica pull through the relay" do
    let status ← device.api "GET" "/api/host/yoke"
    let some entry := (status.getObjVal? identity).toOption | return none
    let some applied := (entry.getObjValAs? Nat "applied").toOption | return none
    return if applied > 0 then some entry else none

def keepReplicaThroughRelay : IO Unit := withRelay fun relay admin =>
  IO.FS.withTempDir fun authorityDir => IO.FS.withTempDir fun deviceDir => do
    let (owner, identity) ← withCryptoHost authorityDir fun authority => do
      let owner ← authority.agent "Replicated"
      let identity ← IO.ofExcept <| stringField (← authority.api "GET" "/api/corpora") "id"
      let qr ← invitationFor authority relay admin
      withCryptoHost deviceDir fun device => do
        let (pairing, pending) ← requestPairing authority device qr
        approvePairing authority device pairing (← IO.ofExcept <| pending.getObjVal? "peer")
        let enabled ← device.api "POST" ("/api/host/yoke/" ++ identity) (Json.mkObj [])
        IO.ofExcept <| fieldsMatch enabled (json% {corpora: $(identity), yoke: true})
        IO.ofExcept <| fieldsMatch (← awaitReplica device identity) (json% {skipped: 0})
      return (owner, identity)
    withHost (deviceDir / "yoke" / identity) fun replica => do
      let agents ← IO.ofExcept <| (← replica.state).getObjVal? "agents"
      IO.ofExcept <| fieldsMatch (← IO.ofExcept <| uniqueRecord agents "id" (toJson owner)) (json% {name: "Replicated"})

def takeOverWhenTheWriterGoesAway : IO Unit := withRelay fun relay admin =>
  IO.FS.withTempDir fun authorityDir => IO.FS.withTempDir fun deviceDir => do
    let (owner, identity) ← withCryptoHost authorityDir fun authority => do
      let owner ← authority.agent "Replicated"
      let identity ← IO.ofExcept <| stringField (← authority.api "GET" "/api/corpora") "id"
      let qr ← invitationFor authority relay admin
      withCryptoHost deviceDir fun device => do
        let (pairing, pending) ← requestPairing authority device qr
        approvePairing authority device pairing (← IO.ofExcept <| pending.getObjVal? "peer")
        let enabled ← device.api "POST" ("/api/host/yoke/" ++ identity) (Json.mkObj [])
        IO.ofExcept <| fieldsMatch enabled (json% {corpora: $(identity), yoke: true})
        IO.ofExcept <| fieldsMatch (← awaitReplica device identity) (json% {skipped: 0})
      return (owner, identity)
    withCryptoHost deviceDir fun device => do
      let requested ← device.api "POST" ("/api/host/yoke/" ++ identity ++ "/takeover") (Json.mkObj []) 202
      IO.ofExcept <| fieldsMatch requested (json% {corpora: $(identity), takeover: "requested"})
      let route := "/api/host/corpora/" ++ identity
      let writer ← untilSome "local writer after takeover" (limit := 180) do
        let records ← IO.ofExcept <| (← device.api "GET" "/api/host").getObjValAs? (Array Json) "corpora"
        let some record := records.find? (fun item => (item.getObjVal? "id").toOption == some (toJson identity)) | return none
        if (stringField record "location").toOption != some "Local" then return none
        let page ← device.api "GET" (route ++ "/api/yoke/history?after=0")
        let some claim := (page.getObjVal? "writer").toOption | return none
        return if claim == Json.null then none else some claim
      let place ← IO.ofExcept <| (← device.api "GET" (route ++ "/api/corpora")).getObjVal? "environment"
      let added ← device.api "POST" (route ++ "/api/agents") (json% {name: "Planner", role: "Research"}) 201
      let planner ← IO.ofExcept <| stringField added "id"
      let agents ← IO.ofExcept <| (← device.api "GET" (route ++ "/api/state")).getObjVal? "agents"
      IO.ofExcept do
        fieldsMatch writer (json% {environment: $(← place.getObjVal? "id"), term: 1})
        fieldsMatch (← uniqueRecord agents "id" (toJson owner)) (json% {name: "Replicated"})
        fieldsMatch (← uniqueRecord agents "id" (toJson planner)) (json% {name: "Planner"})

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

private def hasSapi (host : Host) (route : String) (sapi : String) : IO Bool := do
  let agents ← IO.ofExcept <| (← host.api "GET" (route ++ "/api/state")).getObjVal? "agents"
  return (uniqueRecord agents "id" (toJson sapi)).toOption.isSome

private def hasNamedSapi (host : Host) (route : String) (name : String) : IO Bool := do
  let agents ← IO.ofExcept <| (← host.api "GET" (route ++ "/api/state")).getObjVal? "agents"
  return (uniqueRecord agents "name" (toJson name)).toOption.isSome

private def locationOf (host : Host) (identity : String) : IO (Option String) := do
  let records ← IO.ofExcept <| (← host.api "GET" "/api/host").getObjValAs? (Array Json) "corpora"
  let some record := records.find? (fun item => (item.getObjVal? "id").toOption == some (toJson identity)) | return none
  return (stringField record "location").toOption

def handACorporaBackAndForth : IO Unit := withRelay fun relay admin =>
  IO.FS.withTempDir fun authorityDir => IO.FS.withTempDir fun deviceDir => do
    let (owner, identity) ← withCryptoHost authorityDir fun authority => do
      let owner ← authority.agent "Replicated"
      let identity ← IO.ofExcept <| stringField (← authority.api "GET" "/api/corpora") "id"
      let qr ← invitationFor authority relay admin
      withCryptoHost deviceDir fun device => do
        let (pairing, pending) ← requestPairing authority device qr
        approvePairing authority device pairing (← IO.ofExcept <| pending.getObjVal? "peer")
        let enabled ← device.api "POST" ("/api/host/yoke/" ++ identity) (Json.mkObj [])
        IO.ofExcept <| fieldsMatch enabled (json% {corpora: $(identity), yoke: true})
        IO.ofExcept <| fieldsMatch (← awaitReplica device identity) (json% {skipped: 0})
      return (owner, identity)
    let route := "/api/host/corpora/" ++ identity
    let (devicePlace, planner) ← withCryptoHost deviceDir fun device => do
      let requested ← device.api "POST" ("/api/host/yoke/" ++ identity ++ "/takeover") (Json.mkObj []) 202
      IO.ofExcept <| fieldsMatch requested (json% {takeover: "requested"})
      let claim ← untilSome "the takeover claim" (writerOf device route) (limit := 180)
      let place ← placeOf device route
      IO.ofExcept <| fieldsMatch claim (json% {environment: $(place), term: 1})
      let added ← device.api "POST" (route ++ "/api/agents") (json% {name: "Planner", role: "Research"}) 201
      return (place, ← IO.ofExcept <| stringField added "id")
    let closer ← withCryptoHost authorityDir fun authority => do
      let authorityPlace ← placeOf authority ""
      withCryptoHost deviceDir fun device => do
        let followed ← untilSome "the old writer to follow the new one" (limit := 180) do
          let some claim ← writerOf authority "" | return none
          if (claim.getObjVal? "environment").toOption != some devicePlace then return none
          return if (← hasSapi authority "" planner) then some claim else none
        let forwarded ← authority.api "POST" "/api/agents" (json% {name: "Forwarded", role: "Research"}) 202
        IO.ofExcept do
          fieldsMatch followed (json% {term: 1})
          fieldsMatch forwarded (json% {forwarded: true})
        let mirrored ← untilSome "the follower's edit back on the follower" (limit := 180) do
          return if (← hasNamedSapi authority "" "Forwarded") && (← hasNamedSapi device route "Forwarded") then some true else none
        IO.ofExcept <| requireThat "the forwarded edit is missing on one machine" mirrored
        IO.ofExcept <| requireThat "the new writer lost its link" ((← locationOf device identity) == some "Local")
      let reclaimed ← untilSome "the old writer to take back over" (limit := 240) do
        let some claim ← writerOf authority "" | return none
        return if (claim.getObjVal? "environment").toOption == some authorityPlace then some claim else none
      IO.ofExcept <| fieldsMatch reclaimed (json% {term: 2})
      let closer ← authority.agent "Closer"
      withCryptoHost deviceDir fun device => do
        let stepped ← untilSome "the new writer to step down" (limit := 180) do
          let place ← locationOf device identity
          return if place == some "Remote" then place else none
        let pulled ← awaitReplica device identity
        IO.ofExcept do
          requireThat "the new writer did not step down" (stepped == "Remote")
          fieldsMatch pulled (json% {source: $(authorityPlace)})
      return closer
    withHost (deviceDir / "yoke" / identity) fun replica => do
      for sapi in [owner, planner, closer] do
        IO.ofExcept <| requireThat s!"the replica missed {sapi}" (← hasSapi replica "" sapi)
      IO.ofExcept <| requireThat "the replica missed the forwarded edit" (← hasNamedSapi replica "" "Forwarded")

private def contactInState (host : Host) (state : String) : IO (Option Json) := do
  let contacts ← IO.ofExcept <| (← host.api "GET" "/api/host/contacts").getObjValAs? (Array Json) "contacts"
  return contacts.find? (fun item => (stringField item "state").toOption == some state)

private def messagesWith (host : Host) (contact text : String) : IO (Option (Array Json)) := do
  let thread ← host.api "GET" ("/api/host/contacts/" ++ contact ++ "/messages")
  let messages ← IO.ofExcept <| thread.getObjValAs? (Array Json) "messages"
  return if messages.any (fun item => (stringField item "text").toOption == some text) then some messages else none

def inviteAContactAndExchangeMessages : IO Unit := withRelay fun relay admin =>
  IO.FS.withTempDir fun inviterDir => IO.FS.withTempDir fun guestDir =>
    withCryptoHost inviterDir fun inviter => withCryptoHost guestDir fun guest => do
      let invited ← inviter.api "POST" "/api/host/contacts/invite" (json% {relay: $(relay), token: $(admin), name: "Fem"}) 201
      let invitation ← IO.ofExcept <| invited.getObjVal? "invitation"
      let welcome := "hi Fem, it's Sam"
      let joined ← guest.api "POST" "/api/host/contacts/join" (json% {invitation: $(invitation), name: "Sam", welcome: $(welcome)}) 202
      let pending ← untilSome "the contact request on the inviter" (contactInState inviter "pending")
      IO.ofExcept do
        fieldsMatch pending (json% {name: "Sam", welcome: $(welcome), side: "inviter"})
        fieldsMatch joined (json% {state: "waiting", side: "guest", code: $(← pending.getObjVal? "code")})
        requireThat "the invitation exposed relay administration" (!invitation.compress.contains admin)
      let contact ← IO.ofExcept <| stringField pending "id"
      let accepted ← inviter.api "POST" ("/api/host/contacts/" ++ contact ++ "/accept") (json% {})
      IO.ofExcept <| fieldsMatch accepted (json% {state: "accepted", name: "Sam"})
      let confirmed ← untilSome "the acceptance on the guest" (contactInState guest "accepted")
      IO.ofExcept <| fieldsMatch confirmed (json% {name: "Fem", id: $(contact)})
      let route := "/api/host/contacts/" ++ contact ++ "/messages"
      let hello := "hello Sam"
      let sent ← inviter.api "POST" route (json% {text: $(hello)}) 201
      IO.ofExcept <| fieldsMatch sent (json% {author: "me", text: $(hello)})
      let arrived ← untilSome "the message on the guest" (messagesWith guest contact hello)
      let #[first] := arrived | throw <| IO.userError "The guest received more than one message"
      IO.ofExcept do fieldsMatch first (json% {author: "them", text: $(hello), id: $(← sent.getObjVal? "id")})
      let reply := "hi Fem, got it"
      let replied ← guest.api "POST" route (json% {text: $(reply)}) 201
      IO.ofExcept <| fieldsMatch replied (json% {author: "me", text: $(reply)})
      let thread ← untilSome "the reply on the inviter" (messagesWith inviter contact reply)
      IO.ofExcept do
        let texts ← thread.mapM (fun item => stringField item "text")
        let authors ← thread.mapM (fun item => stringField item "author")
        requireThat "the conversation is out of order" (texts.toList == [hello, reply])
        requireThat "the messages have the wrong authors" (authors.toList == ["me", "them"])

private structure Mailbox where
  relay : String
  path : String
  deviceToken : String

private def Mailbox.entries (box : Mailbox) (token : String) : IO (Array Json) := do
  let reply ← request box.relay "GET" box.path none #[s!"Authorization: Bearer {token}"]
  IO.ofExcept do
    requireThat "fixture mailbox unavailable" (reply.status == 200)
    (← Json.parse reply.body).getObjValAs? (Array Json) "messages"

private def Mailbox.awaitEnvelope (box : Mailbox) (token : String) (privateText : List String) : IO Json :=
  untilSome "one encrypted delivery" do
    let messages ← box.entries token
    if messages.isEmpty then return none
    IO.ofExcept do
      let #[message] := messages | throw "Unexpected additional mailbox delivery"
      let frame ← message.getObjVal? "frame"
      requireThat "public envelope contains additional fields"
        ((← frame.getObj?).toList.map Prod.fst == ["ciphertext", "nonce", "sender"])
      for key in ["ciphertext", "nonce", "sender"] do
        requireThat s!"missing {key}" (!(← stringField frame key).isEmpty)
      requireThat "private content visible to relay" (privateText.all (!message.compress.contains ·))
      return some frame

private def Mailbox.acknowledge (box : Mailbox) : IO Unit := do
  for entry in ← box.entries box.deviceToken do
    let id ← IO.ofExcept <| entry.getObjVal? "id"
    let reply ← request box.relay "DELETE" (box.path ++ "/" ++ id.compress) none
      #[s!"Authorization: Bearer {box.deviceToken}"]
    IO.ofExcept <| requireThat "relay refused acknowledgement" (reply.status == 200)

private def fixturePhone (authority : Host) (browser : CryptoWindow) (qr : Json) : IO (Mailbox × Json × String) := do
  let keys ← browser (json% {operation: "keypair"})
  let config := qr.mergeObj (json% {"private": $(keys.getObjValD "secretKey"), "public": $(keys.getObjValD "publicKey")})
  let box ← IO.ofExcept do
    return Mailbox.mk (← stringField qr "relay")
      ("/api/rooms/" ++ (← stringField qr "room") ++ "/messages") (← stringField qr "token")
  let frame ← browser (json% {operation: "request", config: $(config), body: {kind: "pair", secret: $(qr.getObjValD "secret")}})
  let sent ← request box.relay "POST" box.path frame #["Content-Type: application/json", s!"Authorization: Bearer {box.deviceToken}"]
  IO.ofExcept <| requireThat "relay refused pairing" (sent.status == 200)
  discard <| untilSome "fixture phone consent" do
    let pending := (← authority.api "GET" "/api/remote").getObjValD "pending"
    return if pending.getObjValD "peer" == keys.getObjValD "publicKey" then some () else none
  discard <| authority.api "POST" "/api/remote/approve" (json% {peer: $(keys.getObjValD "publicKey")})
  let accepted ← box.awaitEnvelope box.deviceToken []
  let plain ← browser (json% {operation: "response", config: $(config), frame: $(accepted)})
  IO.ofExcept <| fieldsMatch (plain.getObjValD "result") (json% {paired: true})
  box.acknowledge
  let identity ← IO.ofExcept <| stringField (← authority.api "GET" "/api/corpora") "id"
  return (box,config,identity)

def resumeRemoteWorkWhenBrowserReopens : IO Unit := withRelay fun relay admin =>
  IO.FS.withTempDir fun hostDir => IO.FS.withTempDir fun deviceDir =>
    withHost hostDir fun authority => withHost deviceDir fun device => withCryptoSession device fun browser => do
      let (box, config, identity) ← withCryptoWindow authority do
        fixturePhone authority browser (← invitationFor authority relay admin)
      discard <| untilSome "host browser disconnected" do
        return if (← authority.api "GET" "/api/host/crypto").getObjValD "connected" == toJson false then some () else none
      let route := "/api/agents/" ++ (← authority.chief) ++ "/messages"
      let message := "Wait for the host browser"
      let frame ← browser (json% {operation: "request", config: $(config), body: {
        kind: "request", op: "api", method: "POST", path: $(route), corpora_id: $(identity), data: {text: $(message)}}})
      let queued ← request relay "POST" box.path frame
        #["Content-Type: application/json", s!"Authorization: Bearer {box.deviceToken}"]
      IO.ofExcept <| requireThat "relay refused queued work" (queued.status == 200)
      discard <| untilSome "bridge waiting for the host browser" do
        return if (← authority.api "GET" "/api/remote").getObjValD "state" == toJson "awaiting_browser" then some () else none
      let state ← authority.state
      IO.ofExcept <| requireThat "closed browser executed remote work" ((← IO.ofExcept <| state.getObjValAs? (Array Json) "turns").isEmpty)
      IO.ofExcept <| requireThat "closed browser replied to encrypted work" (← box.entries box.deviceToken).isEmpty
      withCryptoWindow authority do
        let response ← box.awaitEnvelope box.deviceToken [message, admin]
        let plain ← browser (json% {operation: "response", config: $(config), frame: $(response)})
        let receipt ← IO.ofExcept <| plain.getObjVal? "result"
        IO.ofExcept <| fieldsMatch receipt (json% {status: 202})
        let turnId ← IO.ofExcept <| (receipt.getObjValD "body").getObjVal? "id"
        let turn ← authority.awaitTurn turnId "done"
        IO.ofExcept <| fieldsMatch turn (json% {input: $(message), output: "The review is ready."})

def processRedeliveredRemoteWorkOnce : IO Unit := withRelay fun relay admin =>
  IO.FS.withTempDir fun hostDir => IO.FS.withTempDir fun deviceDir =>
    withHost deviceDir fun device => withCryptoSession device fun browser => do
      let message := "Private review 9831"
      let (box, config, identity, path) ← withCryptoHost hostDir fun authority => do
        let (box, config, identity) ← fixturePhone authority browser (← invitationFor authority relay admin)
        return (box, config, identity, "/api/agents/" ++ (← authority.chief) ++ "/messages")
      let frame ← browser (json% {operation: "request", config: $(config), body: {
        kind: "request", op: "api", method: "POST", path: $(path), corpora_id: $(identity), data: {text: $(message)}}})
      let enqueue := do
        let queued ← request relay "POST" box.path frame
          #["Content-Type: application/json", s!"Authorization: Bearer {box.deviceToken}"]
        IO.ofExcept <| requireThat "relay refused encrypted delivery" (queued.status == 200)
      enqueue
      let (turnId, original) ← withCryptoHost hostDir fun authority => do
        let response ← box.awaitEnvelope box.deviceToken [message, admin]
        let plain ← browser (json% {operation: "response", config: $(config), frame: $(response)})
        let result ← IO.ofExcept <| plain.getObjVal? "result"
        IO.ofExcept <| fieldsMatch result (json% {status: 202})
        let turnId ← IO.ofExcept do (← result.getObjVal? "body").getObjVal? "id"
        let turn ← authority.awaitTurn turnId "done"
        IO.ofExcept <| fieldsMatch turn (json% {input: $(message), output: "The review is ready."})
        return (turnId, response)
      box.acknowledge
      IO.ofExcept <| requireThat "original receipt was not acknowledged" (← box.entries box.deviceToken).isEmpty
      enqueue
      withCryptoHost hostDir fun authority => do
        let replayed ← box.awaitEnvelope box.deviceToken [message, "The review is ready.", admin]
        IO.ofExcept <| requireThat "redelivery did not return the stored encrypted receipt" (replayed == original)
        let turns ← IO.ofExcept <| (← authority.state).getObjValAs? (Array Json) "turns"
        let #[turn] := turns | throw <| IO.userError "Redelivery repeated a remote command"
        IO.ofExcept <| fieldsMatch turn (json% {id: $(turnId), input: $(message), status: "done"})
        IO.ofExcept <| requireThat "redelivery repeated the provider call" ((← (hostDir / "fixture-prompts").readDir).size == 1)

end Spec.Founder
