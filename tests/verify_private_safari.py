"""Run the Swift window launcher against an in-memory Safari accessibility tree."""
from pathlib import Path
import subprocess
import tempfile

source = (Path(__file__).resolve().parents[1] / "src/Switcher.swift").read_text()
launcher = source[source.index("private final class PrivateSafariWindow"):source.index("private func yandexOTPPage")]
# Framework stand-ins only. The harness has no AppKit, real keyboard or browser.
program = r'''
import Foundation
final class NSRunningApplication {
    var isTerminated = false, isActive = true
    var bundleIdentifier = "com.apple.Safari"
    let processIdentifier: Int32 = 123
}
final class Timer {
    static var current: Timer?
    var callback: ((Timer) -> Void)?
    static func scheduledTimer(withTimeInterval: Double, repeats: Bool, block: @escaping (Timer) -> Void) -> Timer {
        let timer = Timer()
        timer.callback = block
        current = timer
        return timer
    }
    func invalidate() { callback = nil }
    static func tick() { if let timer = current { timer.callback?(timer) } }
}
final class AXUIElement: NSObject {
    var data: [String:AnyObject] = [:]
    init(_ role: String, _ id: String = "", _ children: [AXUIElement] = []) {
        super.init()
        data = ["AXRole":role as NSString, "AXIdentifier":id as NSString,
                "AXChildren":children as NSArray, "AXEnabled":true as NSNumber]
    }
}
class BrowserAX {
    func attr(_ e: AXUIElement, _ key: String) -> AnyObject? { e.data[key] }
    func str(_ e: AXUIElement, _ key: String) -> String { e.data[key] as? String ?? "" }
    func nodes(_ e: AXUIElement, stop: String) -> [AXUIElement] {
        [e] + (e.data["AXChildren"] as? [AXUIElement] ?? []).flatMap { nodes($0,stop:stop) }
    }
}
let kAXPressAction = "AXPress", kAXValueAttribute = "AXValue"
let app = NSRunningApplication()
let root = AXUIElement("AXApplication")
let menu = AXUIElement("AXMenuItem", "NewPrivateWindow")
let old = AXUIElement("AXWindow")
let field = AXUIElement("AXTextField", "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD")
let window = AXUIElement("AXWindow", "", [AXUIElement("AXToolbar", "", [AXUIElement("AXGroup", "", [field])])])
let bar = AXUIElement("AXMenuBar", "", [AXUIElement("AXMenuBarItem", "", [AXUIElement("AXMenu","SafariFileMenu",[menu])])])
var presses = 0, writes = 0, returns = [Bool](), loseFocus = false, truncated = false, trusted = true
enum ResultCode { case success, failure }
func AXUIElementCreateApplication(_ pid: Int32) -> AXUIElement { root }
func AXUIElementSetMessagingTimeout(_ app: AXUIElement, _ timeout: Double) {}
func AXIsProcessTrusted() -> Bool { trusted }
func AXUIElementGetTypeID() -> CFTypeID { CFGetTypeID(bar) }
func AXUIElementPerformAction(_ e: AXUIElement, _ action: CFString) -> ResultCode {
    precondition(e === menu && action as String == "AXPress")
    presses += 1
    return .success
}
func AXUIElementSetAttributeValue(_ e: AXUIElement, _ key: CFString, _ value: CFString) -> ResultCode {
    precondition(e === field && key as String == "AXValue" && value as String == "about:blank")
    writes += 1
    e.data["AXValue"] = (truncated ? "about" : "about:blank") as NSString
    if loseFocus { root.data["AXFocusedWindow"] = old }
    return .success
}
final class CGEvent {
    var flags = [Int]()
    var down: Bool
    init?(keyboardEventSource: NSObject?, virtualKey: Int, keyDown: Bool) {
        precondition(virtualKey == 36)
        down = keyDown
    }
    func postToPid(_ pid: Int32) { precondition(pid == app.processIdentifier); returns.append(down) }
}
'''
program += launcher
program += r'''
precondition(PrivateSafariWindow.isPrivate(title:"Start Page, Private Browsing", fieldLabel:"Private Smart Search field"))
precondition(!PrivateSafariWindow.isPrivate(title:"Start Page", fieldLabel:"Private Smart Search field"))
for scenario in ["success", "old", "ambiguous", "normal", "plainField", "busy", "unfocused", "lost",
                 "truncated", "cancel", "untrusted", "inactive", "wrongApp", "disabled", "replaced"] {
    presses = 0; writes = 0; returns = []; loseFocus = scenario == "lost"; truncated = scenario == "truncated"
    trusted = scenario != "untrusted"
    app.bundleIdentifier = scenario == "wrongApp" ? "invalid" : "com.apple.Safari"
    app.isActive = scenario != "inactive"
    menu.data["AXEnabled"] = (scenario != "disabled") as NSNumber
    root.data["AXMenuBar"] = bar
    root.data["AXWindows"] = [old] as NSArray
    root.data["AXFocusedWindow"] = old
    window.data["AXTitle"] = (scenario == "normal" ? "Начальная страница" : "Начальная страница, частный доступ") as NSString
    field.data["AXDescription"] = (scenario == "plainField" ? "поле смарт-поиска" : "поле смарт-поиска в частном окне") as NSString
    field.data["AXValue"] = (scenario == "busy" ? "user typing" : "") as NSString
    field.data["AXFocused"] = (scenario != "unfocused") as NSNumber
    var completions = 0, accepted = false
    let launcher = PrivateSafariWindow()
    launcher.open(app,URL(string:"about:blank")!) { result in completions += 1; accepted = result === window }
    Timer.tick()
    if scenario == "cancel" { launcher.cancel() }
    if scenario != "old" {
        root.data["AXWindows"] = (scenario == "ambiguous" ? [old,window,AXUIElement("AXWindow")] : [old,window]) as NSArray
        root.data["AXFocusedWindow"] = window
    }
    if scenario == "replaced" {
        field.data["AXFocused"] = false as NSNumber
        Timer.tick()
        field.data["AXFocused"] = true as NSNumber
        root.data["AXWindows"] = [old,AXUIElement("AXWindow")] as NSArray
    }
    Timer.tick(); Timer.tick()
    app.isTerminated = true; Timer.tick(); app.isTerminated = false
    precondition(completions == (scenario == "cancel" ? 0 : 1), scenario)
    precondition(accepted == (scenario == "success"), scenario)
    precondition(presses == (["inactive","untrusted","wrongApp","disabled"].contains(scenario) ? 0 : 1), scenario)
    precondition(writes == (["success","lost","truncated"].contains(scenario) ? 1 : 0), scenario)
    precondition(returns == (scenario == "success" ? [true,false] : []), scenario)
}
print("Private Safari window identity, focus, cancellation, permission and routing checks OK")
'''
with tempfile.TemporaryDirectory() as tmp:
    swift = Path(tmp) / "private-window.swift"
    swift.write_text(program)
    subprocess.run(["swift", "-swift-version", "5", str(swift)], check=True)
