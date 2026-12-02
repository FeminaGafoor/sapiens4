import io.CryptoWindow

open Lean
namespace Spec.SystemJobs

def preserveBrowserApplicationBehavior : IO Unit := IO.FS.withTempDir fun directory =>
  withHost directory fun host => withBrowserFixture host fun desktop browser => do
    let check := fun (operation : String) => do
      IO.ofExcept <| requireThat operation ((← browser (json% {operation: $(operation)})) == toJson true)
    let click := fun label => do desktop.activate (← desktop.button (.mk label)) (.mk label) .space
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
    desktop.activate link (.mk "Privacy Policy") .enter
    check "legal"

end Spec.SystemJobs
