import io.Desktop

open Lean
namespace Spec.User

def pauseAndResumeFromTheDesktop : IO Unit := IO.FS.withTempDir fun directory => do
  withDesktop directory fun desktop => do
    desktop.clickButton (.mk "Active")
    desktop.clickButton (.mk "Pause")
    discard <| desktop.button (.mk "Paused")
  withHost directory fun host => do
    IO.ofExcept <| fieldsMatch (← host.api "GET" "/api/corpora") (json% {status: "paused"})
  withDesktop directory fun desktop => do
    desktop.clickButton (.mk "Paused")
    desktop.clickButton (.mk "Activate")
    discard <| desktop.button (.mk "Active")
  withHost directory fun host => do
    IO.ofExcept <| fieldsMatch (← host.api "GET" "/api/corpora") (json% {status: "active"})

def sendAndReadOneDesktopReply : IO Unit := IO.FS.withTempDir fun directory => do
  let message := if System.Platform.isWindows || System.Platform.isOSX then
    "Review the café plan from my desktop" else "Review the cafe plan from my desktop"
  withDesktop directory fun desktop => do
    let editor ← desktop.control [.textInput] (.mk "Message ChiefSapi")
    desktop.perform (.input editor.path (.mk message))
    desktop.perform (.submit editor.path (.mk message))
    discard <| untilSome "the assistant's reply in the conversation" do
      let nodes ← desktop.withRoles [.staticText]
      return if nodes.any (·.mentions (.mk "The review is ready.")) then some () else none
  withHost directory fun host => do
    let turns ← IO.ofExcept <| (← host.state).getObjValAs? (Array Json) "turns"
    let #[turn] := turns | throw <| IO.userError "Expected one submitted desktop message"
    IO.ofExcept <| fieldsMatch turn (json% {input: $(message), output: "The review is ready.", status: "done"})

end Spec.User
