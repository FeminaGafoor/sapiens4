import Lean.Data.Json

open Lean System
namespace Spec

inductive Role where
  | button
  | checkBox
  | textInput
  | staticText
  | window
  | link

inductive DesktopPlatform where
  | macos
  | windows
  | linux

def DesktopPlatform.current : DesktopPlatform :=
  match Platform.isOSX, Platform.isWindows with
  | true, _ => .macos
  | _, true => .windows
  | _, _ => .linux

private def Role.names : Role → DesktopPlatform → List String
  | .button, .linux => ["push-button", "toggle-button", "push-button-menu"]
  | .button, _ => ["button"]
  | .checkBox, .linux => ["check-box", "switch"]
  | .checkBox, _ => ["checkbox"]
  | .textInput, .macos => ["textarea", "textfield"]
  | .textInput, .windows => ["edit", "document"]
  | .textInput, .linux => ["entry", "text"]
  | .staticText, .macos => ["statictext"]
  | .staticText, .windows => ["text"]
  | .staticText, .linux => ["label", "static", "text", "paragraph"]
  | .window, .linux => ["frame", "window", "dialog", "file-chooser"]
  | .window, _ => ["window"]
  | .link, .windows => ["hyperlink"]
  | .link, _ => ["link"]

inductive ElementPath where
  | mk (indices : String)
  deriving BEq, Repr

inductive RoleName where
  | mk (name : String)
  deriving BEq, Repr

inductive AccessibleText where
  | mk (text : String)
  deriving BEq, Repr

structure Element where
  path : ElementPath
  role : RoleName
  title : Option AccessibleText := none
  description : Option AccessibleText := none
  value : Option AccessibleText := none
  enabled : Bool := true
  focused : Bool := false
  pressable : Bool := false
  deriving BEq, Repr

def Element.hasRole (element : Element) (roles : List Role) : Bool :=
  let .mk name := element.role
  roles.any fun role => (role.names DesktopPlatform.current).contains name

def Element.labelled (element : Element) (label : AccessibleText) : Bool :=
  element.title == some label || element.description == some label

private def AccessibleText.includes (fragment : AccessibleText) : Option AccessibleText → Bool
  | some (.mk text) => let .mk part := fragment; text.contains part
  | none => false

def Element.mentions (element : Element) (fragment : AccessibleText) : Bool :=
  [element.title, element.value, element.description].any fragment.includes

end Spec
