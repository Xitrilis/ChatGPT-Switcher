"""Exercise the Swift model and layout with a temporary store and offline test doubles."""
from pathlib import Path
import subprocess
import tempfile

source = (Path(__file__).resolve().parents[1] / "src/Switcher.swift").read_text()


def between(start, end):
    return source[source.index(start):source.index(end)]


program = r"""
import AppKit
import SwiftUI
let support = URL(fileURLWithPath: CommandLine.arguments[1])
let suite = "test.switcher." + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
enum Vault {
    static var reads: [Int] = []
    static func read(_ id: Int) throws -> Credentials { reads.append(id); return Credentials() }
    static func save(_ value: Credentials, _ id: Int) throws {}
    static func remove(_ id: Int) throws { fatalError("unexpected deletion") }
}
final class BrowserWorker {
    static var requests: [Int] = []
    static var latest: BrowserWorker?
    let process = Process()
    let report: (String) -> Void
    let id: Int
    init(id: Int, report: @escaping (String) -> Void) throws {
        self.id = id
        self.report = report
    }
    func send(_ mode: String, _ url: URL, _ credentials: Credentials, browser: LoginBrowser) throws {
        Self.requests.append(id)
        Self.latest = self
    }
    func stop() {}
}
"""
program += between("private let codexID", "private let support")
program += between("private let webURL", "struct VaultError")
program += between("private func validSeed", "// A child process")
program += between("struct Budget:", "struct BudgetBar:")
program += between("enum LoginBrowser:", "struct Editor:").replace("UserDefaults.standard", "defaults")
program += between("private enum SwitcherLayout", "private struct Periods")
program += between("private func deviceLimitNotice", "private class BrowserAX")
program += r"""
func row(_ id: Int) -> Slot { Slot(id: id, label: "Test", configured: true) }
defaults.set([1, 22], forKey: "deviceLimits30")
defaults.set(["3":"nativeYandex", "6":"yandex"], forKey: "loginBrowsers31")
let m = Model()
m.slots = [row(1), row(3), Slot(id: 4), row(6), row(22)]
m.persist()
precondition(m.ids == [3,6,22] && m.limited == [22])
m.choose(.safari, 1)
m.choose(.safari, 4)
precondition(m.choices["1"] == nil && m.choices["4"] == nil)
precondition(m.browser(6) == .yandex)
m.choose(.safari, 6)
precondition(Model().browser(6) == .safari && Model().browser(3) == .nativeYandex)
m.add()
precondition(m.editing?.id == 23)
m.editing = nil
precondition(Model().slots.count == 5 && m.slots.count == 5)
m.add()
try m.save(slot: m.editing!, value: Credentials(), label: "Saved")
precondition(Model().ids == [3,6,22,23] && Model().slots.last?.label == "Saved")
try m.save(slot: m.slots[2], value: Credentials(), label: "Filled")
precondition(Model().ids == [3,4,6,22,23] && m.slots.count == 6)
print("Slot creation, cancellation, sparse IDs and saved browser choices OK")

let large = NSRect(x: -1200, y: 80, width: 1200, height: 800)
let start = NSRect(x: -1100, y: 110, width: 792, height: 474)
for n in [0, 1, 3, 4, 5, 6, 7, 8, 20, 1000] {
    let f = SwitcherLayout.fittedFrame(start, rows: n, screen: large)
    precondition(large.contains(f) && f.width == start.width && f.minX == start.minX)
    precondition(f.height >= 338 && f.height <= 776)
    if n == 4 { precondition(f.height == 474 && f.maxY == start.maxY) }
    if n == 5 { precondition(f.height == 560) }
    if n >= 8 { precondition(f.height == 776) }
}
print("Window height, screen edges and long lists OK")

m.slots = (1...45).map(row)
for id in 1...44 {
    let path = support.appendingPathComponent("Limits/\(id)")
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    try Data().write(to: path.appendingPathComponent("verified.sha256"))
}
let statusBeforePoll = m.status
m.refreshLimits()
precondition(m.busy == [2,3,4])
while let id = m.busy.min() {
    precondition(m.busy.count <= 3)
    m.monitors[id]!.report("END:empty")
}
precondition(BrowserWorker.requests == (2...44).filter { $0 != 22 })
precondition(Vault.reads.isEmpty && m.notes[45] == "Нет подключения")
precondition(m.notes[22] == nil && m.status == statusBeforePoll && m.failedLoginRow == nil)
print("Background checks bounded, linked rows only, no access to account 1 OK")

precondition(deviceLimitNotice("Достигнут лимит платных учётных записей"))
precondition(deviceLimitNotice("Device limit reached"))
precondition(!deviceLimitNotice("Weekly limit reached"))
precondition(!deviceLimitNotice("Исчерпан лимит на 5 часов"))
m.connect([6,7,8])
let worker = m.monitors[6]!
worker.report("DEVICE_LIMIT")
worker.report("END:OK:CHANGED:late")
precondition(m.busy.isEmpty && m.links.isEmpty && m.pending == nil)
precondition(m.limited.contains(6) && Model().limited.contains(6))
precondition(m.status.isEmpty && m.failedLoginRow == 6 && m.notes[6] == nil)
precondition(!m.verified && !m.restarting && Vault.reads == [6])
m.select(row(9))
let direct = BrowserWorker.latest!
direct.report("DEVICE_LIMIT")
direct.report("END:OK:CHANGED:late")
precondition(!m.verified && !m.restarting && m.pending == nil && m.limited.contains(9))
precondition(m.status.isEmpty && m.failedLoginRow == 9 && m.notes[9] == nil)
precondition(Model().limited == [6,9,22] && Model().failedLoginRow == nil)
print("Unsuccessful sign-in stops pending actions without a permanent banner or restart OK")
let previousReads = Vault.reads
let previousRequests = BrowserWorker.requests
// A previous device notice and an unlinked monitor must not lock the menu.
m.choose(.safariPrivate, 6)
m.choose(.safariPrivate, 1)
m.choose(.safariPrivate, 45)
precondition(m.browser(6) == .safariPrivate && m.choices["1"] == nil && m.browser(45) == .safariPrivate)
precondition(m.limited.contains(6) && m.usage["6"] == nil)
m.notes[3] = "Войти снова"
m.choose(.safariPrivate, 3)
precondition(Model().browser(3) == .safariPrivate && m.browser(3).title == "Safari · инкогнито")
precondition(m.pending == nil && m.links.isEmpty && !m.verified && !m.restarting)
RunLoop.main.run(until: Date().addingTimeInterval(3.2))
precondition(m.failedLoginRow == nil && m.status.isEmpty && m.notes[3] == "Войти снова")
precondition(Vault.reads == previousReads && BrowserWorker.requests == previousRequests)
precondition(Model().browser(3) == .safariPrivate && Model().browser(6) == .safariPrivate)
m.choose(.nativeYandex, 3)
precondition(Model().browser(3) == .nativeYandex)
print("Per-account browser availability and temporary feedback OK")
"""
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "accounts.swift"
    path.write_text(program)
    subprocess.run(["swift", "-swift-version", "5", str(path), directory], check=True)
