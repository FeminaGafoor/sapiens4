import io.CryptoWindow

open Lean
namespace Spec.SystemJobs

def preserveBrowserApplicationBehavior : IO Unit := IO.FS.withTempDir fun directory =>
  withHost directory fun host => withBrowserFixture host fun desktop browser => do
    let check := fun (operation : String) => do
      IO.ofExcept <| requireThat operation ((← browser (json% {operation: $(operation)})) == toJson true)
    let activate := fun (control : Element) (label : String) (key : Key) => do
      match DesktopPlatform.current, control.pressable with
      | .linux, _ | _, false =>
        desktop.perform (.focus control.path)
        discard <| untilSome s!"focus on {label}" do
          let focused ← desktop.find .focused
          return if focused.any (·.path == control.path) then some () else none
        desktop.perform (.key key)
      | _, true => desktop.pressControl control (.mk label)
    let click := fun label => do activate (← desktop.button (.mk label)) label .space
    check "verify"
    check "application"
    check "setup"
    click "Accept terms"
    check "accepted"
    click "Use another folder"
    check "picking"
    check "picked"
    click "Continue"
    check "submitted"
    check "error"
    click "Accept terms"
    check "revoked"
    let link ← desktop.control [.link] (.mk "Privacy Policy")
    activate link "Privacy Policy" .enter
    check "legal"

end Spec.SystemJobs
