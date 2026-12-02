import io.Host
import pure.Accessibility

open Lean System
namespace Spec

private def tokens : List Char → Bool → List Char → List String → Except String (List String)
  | [], false, current, done => .ok (finished current done).reverse
  | [], true, _, _ => .error "Unterminated string in the accessibility outline"
  | '\\' :: c :: rest, true, current, done => tokens rest true (c :: '\\' :: current) done
  | '"' :: rest, quoted, current, done => tokens rest (!quoted) ('"' :: current) done
  | ' ' :: rest, false, current, done => tokens rest false [] (finished current done)
  | c :: rest, quoted, current, done => tokens rest quoted (c :: current) done
where
  finished : List Char → List String → List String
    | [], done => done
    | current, done => String.ofList current.reverse :: done

private def literal (text : List Char) : Except String AccessibleText :=
  match Json.parse (String.ofList text) with
  | .ok (.str decoded) => .ok (.mk decoded)
  | _ => .error s!"Invalid string in the accessibility outline: {String.ofList text}"

private def flagged (element : Element) (flags : List String) : Element :=
  { element with enabled := !flags.contains "disabled", focused := flags.contains "focused" }

private def withField (element : Element) (token : String) : Except String Element :=
  match token.toList with
  | text@('"' :: _) => return { element with title := some (← literal text) }
  | 'd' :: 'e' :: 's' :: 'c' :: '=' :: text => return { element with description := some (← literal text) }
  | 'v' :: 'a' :: 'l' :: 'u' :: 'e' :: '=' :: text =>
    if text == "<redacted>".toList then return element
    else return { element with value := some (← literal text) }
  | 'i' :: 'd' :: '=' :: _ => return element
  | '[' :: flags => return flagged element ((String.ofList flags.dropLast).splitOn ",")
  | '{' :: actions => return { element with pressable := ((String.ofList actions.dropLast).splitOn ",").contains "press" }
  | '@' :: _ => return element
  | _ => throw s!"Unknown accessibility outline field: {token}"

private def parseElement (line : String) : Except String Element := do
  let fields ← tokens line.toList false [] []
  let (path, rest) := match fields with
    | first :: rest => if first.toList.all (fun c => c.isDigit || c == '.') then (first, rest) else ("", fields)
    | [] => ("", [])
  let role :: attributes := rest | throw s!"Accessibility outline line without a role: {line}"
  attributes.foldlM withField ({ path := .mk path, role := .mk role } : Element)

private inductive Outline where
  | complete (elements : List Element)
  | truncated

private def parseOutline (output : String) : Except String Outline :=
  match ((output.splitOn "\n").filter (· ≠ "")).reverse with
  | "… truncated" :: _ => .ok .truncated
  | shown => .complete <$> shown.reverse.mapM parseElement

#guard (parseElement "application \"Google Chrome\" {show-menu,scroll-to} @0.0,0.0,0.0,0.0").toOption ==
  some { path := .mk "", role := .mk "application", title := some (.mk "Google Chrome") }
#guard (parseElement ("0.4.1 entry \"Fixture request\" value=\"{\\\"id\\\":1} a\" id=spec-request " ++
    "[focused] {press,show-menu,scroll-to} @319.0,70.0,183.0,36.0")).toOption.map (·.value) ==
  some (some (.mk "{\"id\":1} a"))
#guard (parseElement "0.4.1 entry \"Fixture request\" [focused]").toOption.map (·.focused) == some true
#guard (parseElement "0.5 hyperlink \"Privacy Policy\" {press,show-menu}").toOption.map (·.pressable) == some true
#guard (parseElement "0.6 checkbox \"Accept terms\" {show-menu,scroll-to}").toOption.map (·.pressable) == some false
#guard (parseElement "0.2 push-button \"Mute\" desc=\"Mute tab\" [disabled,selected]").toOption.map
  (fun element => (element.description, element.enabled)) == some (some (.mk "Mute tab"), false)
#guard (parseElement "0.3 entry \"Password\" value=<redacted>").toOption.map (·.value) == some none
#guard (parseElement "0 frame \"unterminated").toOption == none
#guard match parseOutline "application\n0 frame \"Window\"\n… truncated\n" with
  | .ok .truncated => true
  | _ => false
#guard match parseOutline "0 frame \"Window\"\n" with
  | .ok (.complete [element]) => element.path == .mk "0"
  | _ => false

inductive Key where
  | space
  | enter

inductive Query where
  | everything
  | focused

inductive Action where
  | activate
  | focus (path : ElementPath)
  | press (path : ElementPath) (description : Option AccessibleText)
  | key (key : Key)
  | submit (path : ElementPath) (draft : AccessibleText)
  | input (path : ElementPath) (draft : AccessibleText)

private def Key.word : Key → String
  | .space => "space"
  | .enter => "enter"

private def pathWord : ElementPath → String
  | .mk indices => indices

private def textWord : AccessibleText → String
  | .mk text => text

private structure TextArgument where
  option : String
  text : AccessibleText

private structure Invocation where
  command : String
  args : Array String
  text : Option TextArgument := none

private def Action.invocation : Action → Invocation
  | .activate => { command := "activate", args := #[] }
  | .focus path => { command := "focus", args := #["--path", pathWord path] }
  | .press path none => { command := "press", args := #["--path", pathWord path] }
  | .press path (some description) =>
    { command := "press", args := #["--path", pathWord path, "--expect-description", textWord description] }
  | .key chord => { command := "key", args := #["--key", chord.word] }
  | .submit path draft =>
    { command := "key", args := #["--key", "return", "--target-path", pathWord path], text := some ⟨"--require-value-file", draft⟩ }
  | .input path draft => { command := "input", args := #["--path", pathWord path], text := some ⟨"--text-file", draft⟩ }

private def Action.pulses : Action → Nat
  | .input _ draft =>
    max 40 ((5000 + 25 * (textWord draft).length + Pulse.periodMs.toNat - 1) / Pulse.periodMs.toNat)
  | _ => 40

private def Action.receipt : Action → Json
  | .input _ _ => json% {ok: true, verified: true}
  | _ => json% {ok: true}

private def Query.arguments : Query → Array String
  | .everything => #[]
  | .focused => #["--focused"]

private structure Refusal where
  code : String
  error : String
  next : String
  deriving FromJson

private def Refusal.failure (refusal : Refusal) (command : String) : IO.Error :=
  IO.userError s!"Blindly4 {command}: {refusal.code}: {refusal.error} (next: {refusal.next})"

structure Desktop where
  driver : FilePath
  pid : UInt32

private def withTextFile : Option TextArgument → (Array String → IO α) → IO α
  | none, use => use #[]
  | some argument, use => IO.FS.withTempDir fun directory => do
    let file := directory / "text.txt"
    IO.FS.writeBinFile file (textWord argument.text).toUTF8
    use #[argument.option, file.toString]

private def Desktop.run (desktop : Desktop) (invocation : Invocation) (pulses : Nat) :
    IO (Except Refusal String) := withTextFile invocation.text fun text => do
  let command := invocation.command
  let child ← IO.Process.spawn {
    cmd := desktop.driver.toString, args := #[command, "--pid", toString desktop.pid] ++ invocation.args ++ text
    stdin := .null, stdout := .piped, stderr := .piped }
  let stdout ← IO.asTask child.stdout.readToEnd .dedicated
  let stderr ← IO.asTask child.stderr.readToEnd .dedicated
  let exited ← IO.asTask child.wait .dedicated
  try
    let status ← untilSome s!"Blindly4 {command}" (limit := pulses) do
      if ← IO.hasFinished exited then return some (← IO.ofExcept exited.get)
      return none
    let response ← IO.ofExcept (← IO.wait stdout)
    if status == 0 then return .ok response
    match Json.parse response >>= fromJson? with
    | .ok refusal => return .error refusal
    | .error _ =>
      let diagnostic ← IO.ofExcept (← IO.wait stderr)
      throw <| IO.userError s!"Blindly4 {command} exited with {status}: {diagnostic} {response}"
  finally
    unless ← IO.hasFinished exited do
      child.kill
      discard <| IO.ofExcept (← IO.wait exited)

def Desktop.perform (desktop : Desktop) (action : Action) : IO Unit := do
  let invocation := action.invocation
  match ← desktop.run invocation action.pulses with
  | .ok response => IO.ofExcept <| fieldsMatch (← IO.ofExcept <| Json.parse response) action.receipt
  | .error refusal => throw <| refusal.failure invocation.command

private def Desktop.observe (desktop : Desktop) (query : Query) : IO (Option (List Element)) := do
  match ← desktop.run { command := "find", args := query.arguments ++ #["--depth", "50", "--limit", "10000"] } 40 with
  | .ok output =>
    match ← IO.ofExcept <| parseOutline output with
    | .complete elements => return some elements
    | .truncated => throw <| IO.userError "Blindly4 find: truncated accessibility snapshot"
  | .error refusal =>
    if refusal.code == "stale_path" then return none
    throw <| refusal.failure "find"

def Desktop.find (desktop : Desktop) (query : Query) : IO (List Element) :=
  untilSome "a stable accessibility snapshot" (desktop.observe query)

def Desktop.withRoles (desktop : Desktop) (roles : List Role) : IO (List Element) :=
  return (← desktop.find .everything).filter (·.hasRole roles)

private def enabledControl (elements : List Element) (label : AccessibleText) : Except String (Option Element) :=
  match elements.filter (fun element => element.enabled &&
      [element.title, element.description, element.value].contains (some label)) with
  | [] => .ok none
  | [control] => .ok (some control)
  | _ => .error s!"Ambiguous accessible control: {textWord label}"

def Desktop.control (desktop : Desktop) (roles : List Role) (label : AccessibleText) : IO Element :=
  untilSome (textWord label) do
    IO.ofExcept <| enabledControl (← desktop.withRoles roles) label

def Desktop.button (desktop : Desktop) (label : AccessibleText) : IO Element :=
  desktop.control [.button, .checkBox] label

def Desktop.pressControl (desktop : Desktop) (control : Element) (label : AccessibleText) : IO Unit := do
  try
    desktop.perform (.press control.path control.description)
  catch error => throw <| IO.userError s!"Press {textWord label}: {error}"

private def Desktop.keyControl (desktop : Desktop) (control : Element) (label : AccessibleText) (key : Key) : IO Unit := do
  desktop.perform (.focus control.path)
  discard <| untilSome s!"focus on {textWord label}" do
    let focused ← desktop.find .focused
    return if focused.any (·.path == control.path) then some () else none
  desktop.perform (.key key)

def Desktop.clickButton (desktop : Desktop) (label : AccessibleText) : IO Unit := do
  let control ← desktop.button label
  if control.pressable then desktop.pressControl control label else desktop.keyControl control label .space

def Desktop.activate (desktop : Desktop) (control : Element) (label : AccessibleText) (key : Key) : IO Unit :=
  match DesktopPlatform.current, control.pressable with
  | .linux, _ | _, false => desktop.keyControl control label key
  | _, true => desktop.pressControl control label

def withDesktopConfig (use : FilePath → IO α) : IO α := do
  let config ← IO.FS.createTempDir
  try use config
  finally
    discard <| untilSome "profile cleanup" (do
      try
        if ← config.pathExists then IO.FS.removeDirAll config
        return some ()
      catch error =>
        let message := error.toString
        let settling := message.contains "resource busy" || message.contains "no such file or directory" ||
            message.contains "directory not empty"
        if settling then return none
        throw error)

def withWindow (executable : FilePath) (arguments : Array String)
    (env : Array (String × Option String)) (use : Desktop → IO α) : IO α := do
  let root ← repoRoot
  let driver := ((← IO.getEnv "SAPIENS_TEST_BLINDLY4").map FilePath.mk).getD (binary root "blindly4")
  let child ← IO.Process.spawn {
    cmd := executable.toString, args := arguments, cwd := root
    env,
    stdin := .piped, stdout := .null }
  let desktop := Desktop.mk driver child.pid
  let exited ← IO.asTask child.wait .dedicated
  let poll := do
    if ← IO.hasFinished exited then return some (← IO.ofExcept exited.get)
    return none
  try
    if Platform.isOSX && arguments.contains "--fixture" then
      child.stdin.putStrLn (json% {width: 900, height: 680}).compress
      child.stdin.flush
    discard <| untilSome "fixture window" do
      if let some status ← poll then throw <| IO.userError s!"Desktop exited with {status}"
      let some elements ← desktop.observe .everything | return none
      return if elements.any (·.hasRole [.window]) then some () else none
    desktop.perform .activate
    use desktop
  finally
    if (← poll).isNone then
      if Platform.isWindows then
        try
          let closed ← IO.Process.output {
            cmd := "powershell.exe"
            args := #["-NoProfile", "-Command", s!"(Get-Process -Id {child.pid}).CloseMainWindow() | Out-Null"],
            env := #[("PSModulePath", none)]}
          unless closed.exitCode == 0 do throw <| IO.userError closed.stderr
          discard <| untilSome "desktop shutdown" poll
        catch error =>
          child.kill
          throw error
      else child.kill
    discard <| untilSome "desktop shutdown" poll

def withDesktop (directory : FilePath) (use : Desktop → IO Unit) : IO Unit := withDesktopConfig fun config => do
  let root ← repoRoot
  withHost directory fun _ => pure ()
  let launch := fun executable arguments session => do
    withWindow executable arguments ((← fixtureEnvironment directory).push ("SAPIENS_CONFIG_DIR", some config.toString)) session
  if Platform.isOSX then
    let bundle ← IO.getEnv "SAPIENS_TEST_MACOS_APP"
    let executable := bundle.map (fun path => FilePath.mk path / "Contents/MacOS/Sapiens4")
    withHost directory fun host => launch (executable.getD (binary root "sapiens-macos")) #["--fixture", host.url ++ "/workspace/"] use
  else if Platform.isWindows then
    launch (binary root "sapiens-windows") #["--data-dir", directory.toString, "--runtime-dir", root.toString] fun desktop => do
      let terms := AccessibleText.mk "I agree to the Terms of Service and Privacy Policy."
      desktop.activate (← desktop.control [.checkBox] terms) terms .space
      desktop.clickButton (.mk "Continue")
      use desktop
  else
    launch (binary root "sapiens-linux") #["--data-dir", directory.toString] use

end Spec
