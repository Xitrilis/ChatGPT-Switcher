import AppKit
import SwiftUI
import Security
import ApplicationServices
import CoreServices

// SDK 27 exposes a macro named State as well as the original property wrapper.
// A distinct generic alias explicitly selects the wrapper, so Command Line
// Tools can compile this view without the Xcode-only SwiftUIMacros plugin.
private typealias StoredState<Value> = SwiftUI.State<Value>

private let bundleID = "local.accountswitcher.chatgpt"
private let codexID = "com.openai.codex"
private let support = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/ChatGPT Switcher", isDirectory: true)
private let webURL = URL(string: "https://chatgpt.com/")!

struct Credentials: Codable {
    var email = ""
    var password = ""
    var totp = ""
}
struct Slot: Codable, Identifiable {
    var id: Int
    var label: String = ""
    var configured: Bool = false

    // №1 belongs to the main client. IDs are stable even when a row is removed.
    static func supportsLimits(_ id: Int) -> Bool { id > 1 }
    var monitored: Bool { configured && Self.supportsLimits(id) }
}
struct VaultError: LocalizedError {
    let status: OSStatus
    var errorDescription: String? { "Связка ключей: \(status)" }
}
struct Vault {
    static func query(_ id: Int) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: bundleID,
         kSecAttrAccount as String: String(id)]
    }
    static func read(_ id: Int) throws -> Credentials {
        var q = query(id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        guard status == errSecSuccess else { throw VaultError(status: status) }
        guard let data = result as? Data else { throw VaultError(status: errSecDecode) }
        return try JSONDecoder().decode(Credentials.self, from: data)
    }
    static func save(_ value: Credentials, _ id: Int) throws {
        let q = query(id)
        let data = try JSONEncoder().encode(value)
        var status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = q
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "ChatGPT Switcher — №\(id)"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw VaultError(status: status) }
    }
    static func remove(_ id: Int) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw VaultError(status: status) }
    }
}

private func validSeed(_ raw: String) -> Bool {
    var seed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if seed.lowercased().hasPrefix("otpauth://") {
        guard let c = URLComponents(string: seed), c.host?.lowercased() == "totp" else { return false }
        let values = c.queryItems ?? []
        func value(_ key: String, _ fallback: String) -> String { values.first(where: { $0.name == key })?.value ?? fallback }
        guard value("algorithm", "SHA1").uppercased() == "SHA1", value("digits", "6") == "6", value("period", "30") == "30" else { return false }
        seed = value("secret", "")
    }
    seed = seed.uppercased().filter { !$0.isWhitespace }
    while seed.last == "=" { seed.removeLast() }
    return seed.count >= 16 && [0, 2, 4, 5, 7].contains(seed.count % 8) && seed.allSatisfy { "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".contains($0) }
}

// A child process uses a private pipe, never the command line, for credentials.
final class BrowserWorker {
    let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private let slotID:Int
    private var yandexPassword=""
    private var yandexEmail=""
    private var yandexSeed=""
    private var helper:YandexHelper?
    private var nativeYandex = false
    private var safariRoute: LoginBrowser?
    private var privateLauncher: PrivateSafariWindow?
    private var safariEntry: SafariEntry?
    private var safariCreds: Credentials?
    private var stopped = false
    private let report: (String) -> Void
    init(id: Int, report: @escaping (String) -> Void) throws {
        slotID=id
        self.report = report
        process.executableURL = support.appendingPathComponent("venv/bin/python3")
        process.arguments = ["-B", Bundle.main.resourceURL!.appendingPathComponent("browser.py").path,
                             support.appendingPathComponent("profiles/\(id)").path]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        env["PLAYWRIGHT_BROWSERS_PATH"] = support.appendingPathComponent("browsers").path
        env["PYTHONUNBUFFERED"] = "1"
        env.removeValue(forKey: "DEBUG")
        env.removeValue(forKey: "PWDEBUG")
        process.environment = env
        try process.run()
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async { self?.consume(data) }
        }
    }
    private func consume(_ data: Data) {
        buffer.append(data)
        while let end = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<end])
            buffer.removeSubrange(...end)
            guard let dict = try? JSONSerialization.jsonObject(with: line) as? [String: String] else { continue }
            if let message = dict["status"] { report(message); continue }
            guard !stopped, let route = nativeYandex ? LoginBrowser.nativeYandex : safariRoute,
                  let raw = dict[route.rawValue] else { continue }
            safariRoute = nil
            if nativeYandex {
                nativeYandex = false
                let appURL = URL(fileURLWithPath: "/Applications/Yandex.app")
                guard Bundle(url: appURL)?.bundleIdentifier == "ru.yandex.desktop.yandex-browser",
                      let url = URL(string:raw), url.scheme == "https", url.host == "auth.openai.com",
                      url.path == "/oauth/authorize", url.user == nil, url.password == nil, url.port == nil else {
                    stop(); report("END:Не удалось проверить Яндекс или адрес входа."); continue
                }
                report("Выполняю вход. Оставьте вкладку Яндекса активной.")
                NSWorkspace.shared.open([url], withApplicationAt:appURL, configuration:NSWorkspace.OpenConfiguration()) { [weak self] app,error in
                    DispatchQueue.main.async {
                        guard let self, !self.stopped else {return}
                        guard error == nil, let app, app.bundleIdentifier=="ru.yandex.desktop.yandex-browser" else {
                            self.stop()
                            self.report("END:Яндекс не открыл страницу входа.")
                            return
                        }
                        self.helper=YandexHelper(id:self.slotID,email:self.yandexEmail,password:self.yandexPassword,seed:self.yandexSeed,app:app) { [weak self] in
                            self?.report("DEVICE_LIMIT")
                        }
                        self.yandexSeed=""; self.yandexPassword=""
                    }
                }
                continue
            }
            let safari = URL(fileURLWithPath: "/Applications/Safari.app")
            guard Bundle(url: safari)?.bundleIdentifier == "com.apple.Safari",
                  let url = URL(string: raw), url.scheme == "https", url.host == "auth.openai.com",
                  url.path == "/oauth/authorize", url.user == nil, url.password == nil, url.port == nil else {
                stop(); report("END:Не удалось проверить Safari или адрес входа."); continue
            }
            if route == .safariPrivate {
                openPrivateSafari(safari, url)
                continue
            }
            NSWorkspace.shared.open([url], withApplicationAt: safari, configuration: NSWorkspace.OpenConfiguration()) { [weak self] app, error in
                DispatchQueue.main.async {
                    guard let self, !self.stopped else { return }
                    if app == nil || error != nil {
                        self.stop(); self.report("END:Safari не открыл страницу входа.")
                    } else if let app, let creds = self.safariCreds {
                        self.report("Проверяю форму входа Safari…")
                        self.safariEntry=SafariEntry(app,creds,self.report)
                        self.safariEntry?.start()
                    }
                }
            }
        }
    }
    private func openPrivateSafari(_ safari: URL, _ url: URL) {
        report("Открываю частное окно Safari…")
        // Opening the URL via LaunchServices would use whichever window Safari prefers.
        NSWorkspace.shared.openApplication(at: safari, configuration: .init()) { [weak self] app, error in
            DispatchQueue.main.async {
                guard let self, !self.stopped else { return }
                guard error == nil, let app, app.bundleIdentifier == "com.apple.Safari" else {
                    self.stop()
                    self.report("END:Не удалось запустить Safari.")
                    return
                }
                let launcher = PrivateSafariWindow()
                self.privateLauncher = launcher
                launcher.open(app, url) { [weak self] window in
                    guard let self, !self.stopped else { return }
                    self.privateLauncher = nil
                    guard let window, let creds = self.safariCreds else {
                        self.stop()
                        self.report("END:Не удалось подтвердить частное окно Safari. Вход остановлен.")
                        return
                    }
                    self.report("Safari · оставьте частное окно активным.")
                    self.safariEntry = SafariEntry(app, creds, self.report, boundWindow: window)
                    self.safariEntry?.start()
                }
            }
        }
    }
    func send(_ mode: String, _ url: URL, _ credentials: Credentials, browser: LoginBrowser = .safari) throws {
        struct Command: Encodable { let mode: String; let url: String; let credentials: Credentials; let browser: String }
        let nativeSafari = (mode == "codex" || mode == "link") && (browser == .safari || browser == .safariPrivate)
        safariRoute = nativeSafari ? browser : nil
        safariCreds = nativeSafari ? credentials : nil
        nativeYandex = (mode == "codex" || mode == "link") && browser == .nativeYandex
        yandexPassword = nativeYandex ? credentials.password : ""
        yandexEmail = nativeYandex ? credentials.email : ""
        yandexSeed = nativeYandex ? credentials.totp : ""
        let payload = (nativeSafari || nativeYandex) ? Credentials(email: credentials.email) : credentials
        var data = try JSONEncoder().encode(Command(mode: mode, url: url.absoluteString, credentials: payload, browser: browser.rawValue))
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
    }
    func stop() {
        stopped = true
        privateLauncher?.cancel()
        privateLauncher = nil
        safariRoute = nil
        safariEntry = nil
        safariCreds = nil
        helper = nil
        yandexSeed = ""
        yandexPassword = ""
        try? input.fileHandleForWriting.close()
    }
    deinit { output.fileHandleForReading.readabilityHandler = nil; stop() }
}

struct Budget: Codable {
    let left:Int
    let minutes:Int?
    let reset:Double?
    var title:String {
        guard let m=minutes else{return "Лимит"}
        if m==10080 {return "Неделя"}
        return m%1440==0 ? "\(m/1440) д." : m%60==0 ? "\(m/60) ч" : "\(m) мин"
    }
}
struct Usage:Codable {
    let at:Double
    let windows:[Budget]
}
struct BudgetBar: View {
    let item: Budget
    let now: Double
    var inlineTitle = false
    var updated: Double?
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @Environment(\.colorSchemeContrast) private var contrast

    @Environment(\.colorScheme) private var scheme
    private var expired: Bool { (item.reset ?? .infinity) <= now }
    private var tint: Color {
        if item.left < 10 { return .red }
        if item.left < 30 { return .orange }
        return Color(red: 0.045, green: 0.68, blue: 0.64)
    }
    private var timing: String {
        if expired { return "Обновление" }
        if item.reset == nil { return "—" }
        return interval
    }
    private var details: String {
        var lines = [expired ? "Период завершён" : "Остаток за период «\(item.title)» — \(item.left)%"]
        if let r = item.reset {
            lines.append("Сброс " + Date(timeIntervalSince1970:r).formatted(date:.abbreviated,time:.shortened))
        }
        if let updated {
            lines.append("Обновлено " + Date(timeIntervalSince1970:updated).formatted(date:.omitted,time:.shortened))
        }
        return lines.joined(separator:"\n")
    }
    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if inlineTitle { Text(item.title).font(.caption.weight(.medium)).lineLimit(1) }
                Text(expired ? "—" : "\(item.left)%")
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(item.left < 10 && !expired ? (scheme == .dark ? Color(red:1,green:0.43,blue:0.4) : Color(red:0.78,green:0.16,blue:0.19)) : Color.primary)
                Spacer(minLength: 0)
                HStack(spacing: 4) {
                    if !inlineTitle && !expired && item.reset != nil {
                        Image(systemName: "clock.arrow.circlepath").font(.system(size: 11, weight: .medium))
                    }
                    Text(timing).font(.system(size: 11.5)).lineLimit(1).minimumScaleFactor(0.86)
                }.foregroundStyle(Color.primary.opacity(contrast == .increased ? 0.85 : 0.6))
            }.monospacedDigit()
            GeometryReader { box in
                Capsule().fill(Color.primary.opacity(contrast == .increased ? 0.20 : 0.085))
                    .overlay(alignment: .leading) {
                        let fraction = CGFloat(min(100,max(0,item.left))) / 100
                        let length = fraction > 0 && !expired ? max(3,box.size.width * fraction) : 0
                        Capsule().fill(LinearGradient(colors: [tint, tint.opacity(0.84)], startPoint: .leading, endPoint: .trailing))
                            .frame(width: min(box.size.width, length))
                            .animation(reducedMotion ? nil : .easeInOut(duration: 0.26), value: item.left)
                    }
            }.frame(height: 5)
        }
        .help(details)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(item.title)
        .accessibilityValue(expired ? countdown : "Осталось \(item.left)%. Сброс \(countdown.lowercased())")
        .accessibilityHint(details)
    }
    private var interval: String {
        guard let r = item.reset else {return "Дата неизвестна"}
        let m = Int(ceil((r-now)/60))
        if m <= 0 {return "Ожидается обновление"}
        if m >= 1440 {return "\(m/1440) д \(m%1440/60) ч \(m%60) мин"}
        if m >= 60 {return "\(m/60) ч \(m%60) мин"}
        return "\(m) мин"
    }
    var countdown: String {
        item.reset == nil || expired ? interval : "Через " + interval
    }
}

enum LoginBrowser:String,CaseIterable {
    case safari,safariPrivate,yandex,nativeYandex,chrome,testing
    var title:String {
        switch self {
        case .safari:return "Safari"
        case .safariPrivate:return "Safari · инкогнито"
        case .yandex:return "Яндекс"
        case .nativeYandex:return "Яндекс · обычный"
        case .chrome:return "Chrome"
        case .testing:return "Chrome Test"
        }
    }
    var available:Bool {
        switch self {
        case .safari,.safariPrivate:return Bundle(url: URL(fileURLWithPath:"/Applications/Safari.app"))?.bundleIdentifier == "com.apple.Safari"
        case .yandex,.nativeYandex:return FileManager.default.isExecutableFile(atPath:"/Applications/Yandex.app/Contents/MacOS/Yandex")
        case .chrome:return FileManager.default.isExecutableFile(atPath:"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        case .testing:return ((try? FileManager.default.contentsOfDirectory(atPath:support.appendingPathComponent("browsers").path)) ?? []).contains{$0.hasPrefix("chromium-") && !$0.contains("headless")}
        }
    }
}
final class Model: ObservableObject {
    @Published var usage:[String:Usage]=[:]
    @Published var notes:[Int:String]=[:]
    @Published var busy=Set<Int>()
    @Published var now=Date().timeIntervalSince1970
    @Published var limited=Set((UserDefaults.standard.array(forKey:"deviceLimits30") as? [Int] ?? []).filter(Slot.supportsLimits)) {
        didSet { prefs.set(Array(limited),forKey:"deviceLimits30") }
    }
    var links=[Int]()
    var monitors=[Int:BrowserWorker]()
    var pollTimer:Timer?
    var pollDeferred=false
    var clockTimer:Timer?
    var linking:Int?
    private var pollQueue = [Int]()
    private var dispatchingPolls = false
    private static let parallelPolls = 3
    var ids: [Int] { slots.filter(\.monitored).map(\.id) }
    @Published private(set) var failedLoginRow: Int?
    private var failureTimer: Timer?
    private func showFailedLogin(_ id: Int) {
        status = ""
        failureTimer?.invalidate()
        failedLoginRow = id
        failureTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            self?.failedLoginRow = nil
            self?.failureTimer = nil
        }
    }
    private func markDeviceLimit(_ id: Int) {
        limited.insert(id)
        notes[id] = nil
        showFailedLogin(id)
    }
    func startLimits(){
        if let d=prefs.data(forKey:"limits30"),let cached=try? JSONDecoder().decode([String:Usage].self,from:d){usage=cached}
        refreshLimits()
        pollTimer=Timer.scheduledTimer(withTimeInterval:300,repeats:true){[weak self] _ in self?.refreshLimits()}
        clockTimer=Timer.scheduledTimer(withTimeInterval:15,repeats:true){[weak self] _ in
            guard let self else{return}
            self.now=Date().timeIntervalSince1970
            if self.pollDeferred {self.refreshLimits()}
            else if !self.pollQueue.isEmpty { self.dispatchPolls() }
        }
    }
    func refreshLimits(){
        guard pending==nil,!restarting,links.isEmpty else{pollDeferred=true;return}
        pollDeferred=false
        guard busy.isEmpty else { return }
        pollQueue = ids.reversed()
        dispatchPolls()
    }
    // Limit background processes, irrespective of the number of saved rows.
    // A row without an existing link never starts a browser or requests credentials.
    private func dispatchPolls() {
        guard !dispatchingPolls, pending == nil, !restarting, links.isEmpty else { return }
        dispatchingPolls = true
        defer { dispatchingPolls = false }
        while busy.count < Self.parallelPolls, let id = pollQueue.popLast() {
            guard slots.contains(where: { $0.id == id && $0.monitored }) else { continue }
            if limited.contains(id) { continue }
            let marker = support.appendingPathComponent("Limits/\(id)/verified.sha256")
            guard FileManager.default.fileExists(atPath: marker.path) else {
                if notes[id] != "Нет подключения" { notes[id] = "Нет подключения" }
                continue
            }
            fetch(id, false)
        }
    }
    func connect(_ list:[Int]){
        guard pending==nil,busy.isEmpty,!restarting else{return}
        let eligible = Set(ids)
        links = list.filter { eligible.contains($0) && (list.count == 1 || !limited.contains($0)) }
        nextLink()
    }
    func nextLink(){
        guard !links.isEmpty else{return}
        fetch(links.removeFirst(),true)
    }
    func fetch(_ id:Int,_ link:Bool){
        guard ids.contains(id), !busy.contains(id) else{return}
        let selectedBrowser=browser(id)
        if link && selectedBrowser == .safariPrivate && !AXIsProcessTrusted() {
            links.removeAll()
            status = Self.accessHint
            return
        }
        if link && !selectedBrowser.available {
            status="Выбранный браузер недоступен."
            notes[id]="Нет браузера"
            nextLink()
            return
        }
        busy.insert(id)
        if link { pending=id;linking=id;status="№\(id) · Подключаю лимиты через \(selectedBrowser.title)…" }
        do {
            let c=link ? try Vault.read(id) : Credentials()
            let worker=try BrowserWorker(id:id){[weak self] line in
                guard let self,self.monitors[id] != nil else{return}
                if line.hasPrefix("END:"){self.finished(id,String(line.dropFirst(4)))}
                else if link && line=="DEVICE_LIMIT" {
                    self.links.removeAll()
                    self.finished(id, "device")
                }
                else if link {self.status="№\(id) · "+line}
            }
            monitors[id]=worker
            try worker.send(link ? "link":"poll",webURL,c,browser:selectedBrowser)
            DispatchQueue.main.asyncAfter(deadline:.now()+(link ? 305:46)){[weak self,weak worker] in
                guard let self,let worker,self.monitors[id]===worker else{return}
                self.finished(id,link ? "login:Время подключения истекло. Повторите вход.":"offline")
            }
        }catch{finished(id,link ? "login:Нет доступа к данным входа.":"offline")}
    }
    func finished(_ id:Int,_ result:String){
        monitors.removeValue(forKey:id)?.stop()
        busy.remove(id)
        now=Date().timeIntervalSince1970
        defer { if !pollQueue.isEmpty { dispatchPolls() } }
        // A previous background poll cannot supersede a newer sign-in result.
        if linking != id && limited.contains(id) { return }
        if result == "device" {
            linking = nil
            pending = nil
            markDeviceLimit(id)
            return
        }
        if result.hasPrefix("data:"),let u=try? JSONDecoder().decode(Usage.self,from:Data(result.dropFirst(5).utf8)){
            limited.remove(id)
            usage[String(id)]=u
            prefs.set(try? JSONEncoder().encode(usage),forKey:"limits30")
            notes[id]=nil
        }else{
            notes[id]=["unlinked":"Нет подключения","login":"Войти снова","wrong":"Проверьте аккаунт","empty":"Нет данных","offline":"Нет ответа"][result] ?? "Вход не завершён"
        }
        if linking==id {
            linking=nil;pending=nil
            status="№\(id) · \(browser(id).title) · "+(result.hasPrefix("login:") ? String(result.dropFirst(6)) : notes[id] ?? "Лимиты получены")
            if notes[id] == nil { notify("Лимиты №\(id) подключены") }
            if !links.isEmpty {nextLink()} else {NSApp.activate(ignoringOtherApps:true)}
        }
    }

    @Published var slots: [Slot] = []
    @Published var mode = "codex"
    // Successful actions fade away. A newer status always supersedes the timer.
    private var noticeTimer: Timer?
    var briefNotice: Bool { noticeTimer != nil }
    @Published var status = "" {
        didSet {
            noticeTimer?.invalidate()
            noticeTimer = nil
        }
    }
    private func notify(_ text: String) {
        status = text
        noticeTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            self?.status = ""
        }
    }
    @Published var editing: Slot?
    @Published var pending: Int?
    @Published var choices=UserDefaults.standard.dictionary(forKey:"loginBrowsers31") as? [String:String] ?? [:] {
        didSet { prefs.set(choices,forKey:"loginBrowsers31") }
    }
    func browser(_ id:Int)->LoginBrowser {
        if let value=choices[String(id)],let b=LoginBrowser(rawValue:value){return b}
        return (prefs.object(forKey:"safari023") as? Bool) == false ? .yandex : .safari
    }
    func choose(_ b:LoginBrowser,_ id:Int){
        guard ids.contains(id), b.available,pending==nil else{return}
        choices[String(id)]=b.rawValue
        status=""
    }
    static let accessHint = "Разрешите Switcher управлять Safari в настройках macOS. Если доступ уже включён, выключите и включите его снова."
    @Published var verified = false
    @Published var autoRestart = (UserDefaults.standard.object(forKey:"restartOnChange") as? Bool) ?? true {
        didSet { prefs.set(autoRestart,forKey:"restartOnChange") }
    }
    @Published var restarting = false
    @Published var checking = false
    @Published var keyStates = UserDefaults.standard.dictionary(forKey:"keyStates") as? [String:String] ?? [:] {
        didSet { prefs.set(keyStates,forKey:"keyStates") }
    }
    private var cancelled=false
    var restartTimer:Timer?
    private static func keyState(_ c:Credentials)->String {
        if c.totp.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {return "2FA · нет ключа"}
        return validSeed(c.totp) ? "2FA · ключ сохранён" : "2FA · проверьте формат"
    }
    func checkKeys(){
        guard !checking, pending==nil, !restarting else{return}
        checking=true
        let ids=slots.filter{$0.configured}.map{$0.id}
        status="Проверяю ключи в Связке ключей macOS…"
        DispatchQueue.global(qos:.userInitiated).async {
            for id in ids {
                let badge=(try? Self.keyState(Vault.read(id))) ?? "2FA · доступ не получен"
                DispatchQueue.main.async {self.keyStates[String(id)]=badge}
            }
            DispatchQueue.main.async {
                self.checking=false
                let count = ids.filter { self.keyStates[String($0)] == "2FA · ключ сохранён" }.count
                self.notify("Ключи 2FA в верном формате · \(count) из \(ids.count)")
            }
        }
    }
    func scheduleRestart(_ id:Int){
        restarting=true
        var left=10
        status="№\(id) · Перезапуск ChatGPT через 10 с."
        restartTimer=Timer.scheduledTimer(withTimeInterval:1,repeats:true){[weak self] t in
            guard let self else{t.invalidate();return}
            left-=1
            if left>0 {self.status="№\(id) · Перезапуск ChatGPT через \(left) с.";return}
            t.invalidate(); self.restartTimer=nil
            self.restart(automatic:true)
        }
    }
    func stopRestart(){
        restartTimer?.invalidate();restartTimer=nil;restarting=false
        notify("Перезапуск отменён")
    }
    private var workers: [Int: BrowserWorker] = [:]
    private let prefs = UserDefaults.standard
    init() {
        if let d = prefs.data(forKey: "slots"), let values = try? JSONDecoder().decode([Slot].self, from: d) { slots = values }
        else { slots = [Slot(id: 2), Slot(id: 3), Slot(id: 4)] }
    }
    func persist() { if let d = try? JSONEncoder().encode(slots) { prefs.set(d, forKey: "slots") } }
    func add() {
        guard editing == nil else { return }
        let last = max(1, slots.map(\.id).max() ?? 1)
        guard last < Int.max else { status = "Не удалось назначить номер аккаунта."; return }
        // A cancelled sheet should not leave a new empty row in a long list.
        editing = Slot(id: last + 1)
    }
    func save(slot: Slot, value: Credentials, label: String) throws {
        if slot.configured {
            let old = try Vault.read(slot.id)
            guard old.email.caseInsensitiveCompare(value.email) == .orderedSame else {
                throw NSError(domain: "Switcher", code: 1, userInfo: [NSLocalizedDescriptionKey: "Для другого email добавьте новый номер. Это защищает отдельную сессию браузера."])
            }
        }
        try Vault.save(value, slot.id)
        keyStates[String(slot.id)]=Self.keyState(value)
        storeRow(id: slot.id, label: label)
        notify("Аккаунт №\(slot.id) сохранён")
    }
    private func storeRow(id: Int, label: String) {
        let row = Slot(id: id, label: label, configured: true)
        if let i = slots.firstIndex(where: { $0.id == id }) { slots[i] = row }
        else { slots.append(row) }
        persist()
        editing = nil
    }
    func remove(_ slot: Slot) {
        let alert = NSAlert()
        alert.messageText = "Удалить настройки аккаунта №\(slot.id)?"
        alert.informativeText = "Будут удалены учётные данные из Связки ключей и изолированный профиль браузера этого приложения. Это не удаляет аккаунт ChatGPT."
        alert.addButton(withTitle: "Отмена"); alert.addButton(withTitle: "Удалить")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        if let worker = workers[slot.id], worker.process.isRunning {
            worker.stop(); status = "Закрываю браузер №\(slot.id). Повторите удаление после закрытия окна."; return
        }
        do {
            guard !busy.contains(slot.id) else{status="Дождитесь обновления лимитов.";return}
            if Slot.supportsLimits(slot.id) {
                let dir=support.appendingPathComponent("Limits/\(slot.id)")
                if FileManager.default.fileExists(atPath:dir.path){try FileManager.default.removeItem(at:dir)}
                usage[String(slot.id)]=nil;notes[slot.id]=nil
                prefs.set(try? JSONEncoder().encode(usage),forKey:"limits30")
            }
            try Vault.remove(slot.id)
            pollQueue.removeAll { $0 == slot.id }
            choices[String(slot.id)]=nil
            limited.remove(slot.id)
            keyStates[String(slot.id)]=nil
            let dir = support.appendingPathComponent("profiles/\(slot.id)")
            if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
            slots.removeAll { $0.id == slot.id }; persist(); notify("Настройки №\(slot.id) удалены")
        } catch { status = "Не удалось удалить настройки: \(error.localizedDescription)" }
    }
    func resetBrowser(_ slot: Slot) {
        let alert = NSAlert(); alert.messageText = "Сбросить сессию браузера №\(slot.id)?"
        alert.informativeText = "В следующий раз будет выполнен обычный вход. Настройки и аккаунт останутся."
        alert.addButton(withTitle: "Отмена"); alert.addButton(withTitle: "Сбросить")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        if let worker = workers[slot.id], worker.process.isRunning { worker.stop(); status = "Закрываю браузер. Повторите сброс после закрытия."; return }
        let dir = support.appendingPathComponent("profiles/\(slot.id)")
        do {
            if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
            notify("Сессия №\(slot.id) сброшена")
        } catch { status = "Не удалось сбросить сессию: \(error.localizedDescription)" }
    }

    func select(_ slot: Slot) {
        guard pending == nil else { return }
        guard slot.configured else { editing = slot; return }
        cancelled=false
        verified = false
        openBrowser(id: slot.id, mode: mode, url: webURL)
    }
    func cancel() {
        if let id=linking {
            links.removeAll()
            monitors[id]?.stop()
            status="Останавливаю подключение…"
            return
        }
        cancelled=true
        if let id = pending { workers[-id]?.stop() }
        status = "Отменяю запрос входа…"
    }
    func restart(automatic:Bool=false) {
        let apps=NSRunningApplication.runningApplications(withBundleIdentifier:codexID)
        guard apps.count<=1,let url=apps.first?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier:codexID),Bundle(url:url)?.bundleIdentifier==codexID else {
            restarting=false;status="Не удалось однозначно определить ChatGPT.";return
        }
        if !automatic && !apps.isEmpty {
            let alert=NSAlert()
            alert.messageText="Перезапустить ChatGPT?"
            alert.informativeText="Активные задачи могут прерваться."
            alert.addButton(withTitle:"Отмена");alert.addButton(withTitle:"Перезапустить")
            guard alert.runModal() == .alertSecondButtonReturn else{return}
        }
        restarting=true
        status="Завершаю ChatGPT…"
        if let app=apps.first,!app.terminate() {
            restarting=false;status="ChatGPT отклонил завершение.";return
        }
        func launch(_ tries:Int){
            if apps.allSatisfy({$0.isTerminated}){
                NSWorkspace.shared.openApplication(at:url,configuration:NSWorkspace.OpenConfiguration()){app,error in
                    DispatchQueue.main.async {
                        self.restarting=false
                        self.status=error==nil && app?.bundleIdentifier==codexID ? "" : "Не удалось открыть ChatGPT."
                    }
                }
            } else if tries>0 {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.5){launch(tries-1)}
            } else {restarting=false;status="ChatGPT не завершился. Проверьте открытые окна."}
        }
        launch(60)
    }
    func openBrowser(id: Int, mode: String, url: URL) {
        do {
            if mode == "codex" && browser(id) == .safariPrivate {
                guard ids.contains(id) else { return }
                guard AXIsProcessTrusted() else { status = Self.accessHint; return }
            }
            if mode=="codex" && !browser(id).available {
                status="Выбранный браузер не установлен. Выберите другой в строке аккаунта."
                return
            }
            let creds = try Vault.read(id)
            keyStates[String(id)]=Self.keyState(creds)
            let worker: BrowserWorker
            if mode == "codex" {
                pending = id
                worker = try BrowserWorker(id: id) { [weak self] text in
                    guard let self, self.pending == id else { return }
                    if text.hasPrefix("END:") {
                        self.pending = nil
                        self.verified = text.hasPrefix("END:OK:")
                        if self.verified { self.limited.remove(id); self.failedLoginRow = nil }
                        if !self.verified { self.status = "№\(id) · " + String(text.dropFirst(4)) }
                        self.workers.removeValue(forKey: -id)?.stop()
                        if text.hasPrefix("END:OK:CHANGED:") {
                            self.notify("Вход в аккаунт №\(id) выполнен")
                            if self.autoRestart && !self.cancelled {self.scheduleRestart(id)}
                        } else if self.verified {
                            self.notify("Аккаунт №\(id) уже выбран")
                        }
                        NSApp.activate(ignoringOtherApps: true)
                    } else if text=="DEVICE_LIMIT" {
                        self.pending = nil
                        self.verified = false
                        self.workers.removeValue(forKey: -id)?.stop()
                        self.markDeviceLimit(id)
                    } else { self.status = "№\(id) · " + text }
                }
                workers[-id] = worker
                DispatchQueue.main.asyncAfter(deadline: .now()+330) { [weak self, weak worker] in
                    guard let self, let worker, self.workers[-id] === worker else { return }
                    worker.stop(); self.workers[-id] = nil; self.pending = nil
                    self.status = "Время ожидания истекло. Проверьте аккаунт в ChatGPT перед повторным входом."
                }
            } else if let existing = workers[id], existing.process.isRunning { worker = existing }
            else {
                worker = try BrowserWorker(id: id) { [weak self] text in
                    if self?.pending == nil { self?.status = "№\(id) · \(text)" }
                }
                workers[id] = worker
            }
            try worker.send(mode, url, creds, browser:browser(id))
            status = mode == "codex" ? "Проверяю сессию Codex…" : "Открываю изолированный профиль №\(id)…"
        } catch { workers[-id]?.stop(); workers[-id] = nil; pending = nil; status = "Не удалось запустить профиль: \(error.localizedDescription)" }
    }
    func stop() { pollTimer?.invalidate();clockTimer?.invalidate();failureTimer?.invalidate();pollQueue.removeAll();links.removeAll();monitors.values.forEach{$0.stop()};workers.values.forEach { $0.stop() } }
}

struct Editor: View {
    @ObservedObject var model: Model
    let slot: Slot
    @StoredState private var creds = Credentials()
    @StoredState private var label = ""
    @StoredState private var warning = ""
    @StoredState private var loaded = false
    @StoredState private var allowTOTP = false

    init(model: Model, slot: Slot) {
        self.model = model
        self.slot = slot
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 12) {
                AccountMark(id: slot.id, configured: true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(slot.configured ? "Данные аккаунта" : "Новый аккаунт").font(.title2.bold())
                    Label("Пароль и ключ 2FA хранятся в Связке ключей",systemImage: "lock.fill")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            VStack(spacing: 10) {
                TextField("Название (необязательно)", text: $label)
                TextField("Email", text: $creds.email).disabled(slot.configured)
                SecureField("Пароль (необязательно)", text: $creds.password)
            }.textFieldStyle(.roundedBorder).controlSize(.large)
            Toggle("Автоввод кода 2FA", isOn: $allowTOTP).toggleStyle(.switch).controlSize(.small)
            if allowTOTP {
                SecureField("Секрет Base32 или otpauth://…", text: $creds.totp).textFieldStyle(.roundedBorder).controlSize(.large)
                Text("Пароль и ключ 2FA будут на одном устройстве. Используйте автоввод только на доверенном Mac.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !warning.isEmpty { Text(warning).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer(); Button("Отмена") { model.editing = nil }.keyboardShortcut(.cancelAction)
                Button("Сохранить") {
                    creds.email = creds.email.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard creds.email.contains("@"), !creds.email.contains(" ") else { warning = "Введите корректный email."; return }
                    if !allowTOTP { creds.totp = "" }
                    if allowTOTP && !validSeed(creds.totp) { warning = "Нужен корректный секрет Base32 или TOTP URI (6 цифр, SHA1, 30 секунд), не текущий код."; return }
                    do { try model.save(slot: slot, value: creds, label: label.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    catch { warning = error.localizedDescription }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!loaded)
            }
        }.padding(24).frame(width: 440).onAppear {
            label = slot.label
            if slot.configured {
                do { creds = try Vault.read(slot.id); allowTOTP = !creds.totp.isEmpty; loaded = true }
                catch { warning = error.localizedDescription }
            } else { loaded = true }
        }
    }
}
private enum SwitcherLayout {
    static let inset: CGFloat = 20
    static let rowPadding: CGFloat = 16
    static let gap: CGFloat = 27
    static let actions: CGFloat = 28
    static let height: CGFloat = 76
    static let spacing: CGFloat = 10
    static let minimumHeight: CGFloat = 338
    // Match the original four-card window. Reserve room for the title bar,
    // toolbar, column names and the list's shadow insets.
    static func preferredHeight(rows: Int) -> CGFloat {
        max(minimumHeight, 474 + (CGFloat(rows) - 4) * (height + spacing))
    }

    static func fittedFrame(_ frame: NSRect, rows: Int, screen: NSRect) -> NSRect {
        let bounds = screen.insetBy(dx: 0, dy: 12)
        var result = frame
        result.size.height = min(preferredHeight(rows: rows), max(minimumHeight, bounds.height))
        // Keep the toolbar still when possible, lifting the window above the Dock when needed.
        result.origin.y = max(bounds.minY, min(frame.maxY, bounds.maxY) - result.height)
        return result
    }

    static func accountWidth(_ width: CGFloat) -> CGFloat {
        min(290, max(205, (width - inset * 2) * 0.30))
    }
}

// Use a shared header only when the server reports the same periods.
// A single weekly limit must stay in the weekly column.
private struct Periods {
    let standard: Bool
    init(_ windows: [Budget]) {
        standard = windows.allSatisfy { $0.minutes == 300 || $0.minutes == 10080 }
    }
    func cells(_ windows: [Budget]) -> [Budget?] {
        if standard {
            return [300,10080].map { minutes in windows.first { $0.minutes == minutes } }
        }
        return [windows.first, windows.dropFirst().first]
    }
}

private struct AccountMark: View {
    let id: Int
    let configured: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    private var color: Color {
        guard configured else {return .secondary}
        switch id % 6 {
        case 2: return Color(red:0.27, green:0.42, blue:0.89)
        case 3: return Color(red:0.025, green:0.56, blue:0.53)
        case 4: return Color(red:0.54, green:0.32, blue:0.84)
        case 5: return Color(red:0.89, green:0.39, blue:0.17)
        case 0: return .blue
        default: return .pink
        }
    }
    var body: some View {
        let tile = RoundedRectangle(cornerRadius: 13, style: .continuous)
        Text("\(id)")
            .font(.system(size: 20, weight: .semibold, design: .rounded))
            .lineLimit(1).minimumScaleFactor(0.65)
            .foregroundStyle(contrast == .increased ? Color.primary : color)
            .brightness(scheme == .dark ? 0.27 : -0.075)
            .frame(width: 42, height: 42)
            .background(tile.fill(LinearGradient(colors:[color.opacity(0.13), color.opacity(0.21)],
                                                startPoint:.topLeading,endPoint:.bottomTrailing)))
            .overlay(tile.strokeBorder(color.opacity(0.12), lineWidth: 0.75))
            .accessibilityHidden(true)
    }
}

private struct AccountPress: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(!reducedMotion && configuration.isPressed ? 0.98 : 1, anchor: .leading)
            .opacity(configuration.isPressed ? 0.65 : 1)
            .animation(reducedMotion ? nil : .smooth(duration: 0.15), value: configuration.isPressed)
    }
}

private struct AccountRow: View {
    @ObservedObject var model: Model
    let slot: Slot
    let accountWidth: CGFloat
    let periods: Periods
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @StoredState private var hovering = false

    private var id: Int { slot.id }
    private var name: String { slot.label.isEmpty ? "Аккаунт" : slot.label }
    private var tracked: Bool { model.mode == "codex" && slot.monitored }
    private var usage: Usage? { model.limited.contains(id) ? nil : model.usage[String(id)] }
    private var note: String? { model.notes[id] }
    private var stale: Bool { usage.map { model.now - $0.at > 660 || note != nil } ?? false }
    private var locked: Bool { model.pending != nil || model.restarting || model.checking }
    private var keyInfo: String { model.keyStates[String(id)] ?? "2FA · не проверено" }
    private var action: String {
        if !slot.configured {return "Настроить аккаунт №\(id)"}
        return model.mode == "codex" ? "Войти в аккаунт №\(id)" : "Открыть аккаунт №\(id) в браузере"
    }
    private var connectLabel: String {
        usage == nil ? "Подключить лимиты" : "Войти снова"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        HStack(spacing: SwitcherLayout.gap) {
            identity
                .frame(maxWidth: model.mode == "web" ? .infinity : accountWidth, alignment: .leading)
            if model.mode == "codex" {
                if tracked { limits }
                else { Spacer(minLength: 0) }
            }
            actions.frame(width: SwitcherLayout.actions)
        }
        .padding(.horizontal, SwitcherLayout.rowPadding)
        .frame(height: SwitcherLayout.height)
        .frame(maxWidth: .infinity)
        .background {
            let base = scheme == .dark ? Color(white:0.205) : .white
            shape.fill(base.opacity(opaque || hovering ? 1 : 0.84))
                .overlay(shape.strokeBorder(contrast == .increased ? Color.secondary :
                        Color.primary.opacity(scheme == .dark ? 0.085 : 0.055), lineWidth: 0.8))
                .shadow(color: .black.opacity(scheme == .dark ? 0.09 : 0.04), radius: 3, y: 1.5)
        }
        .overlay {
            if model.pending == id || (hovering && !locked) {
                shape.strokeBorder(Color.accentColor.opacity(model.pending == id ? 0.8 : 0.38),lineWidth: 1.2)
                    .allowsHitTesting(false)
            }
        }
    }

    private var identity: some View {
        ZStack(alignment:.bottomLeading) {
            Button { model.select(slot) } label: {
                HStack(spacing: 12) {
                    AccountMark(id: id, configured: slot.configured)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name).font(.system(size: 15, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                        if tracked { Color.clear.frame(height: 18) }
                        else if !slot.configured { Text("Настроить").font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .opacity(hovering || model.mode == "web" ? 1 : 0)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(hovering ? Color.accentColor : Color.secondary.opacity(0.55))
                        .accessibilityHidden(true)
                }
                .frame(height: 44).contentShape(Rectangle())
            }
            .buttonStyle(AccountPress()).disabled(locked)
            .accessibilityLabel("\(action), \(name)")
            .help(slot.configured ? action + " · " + name + "\n" + keyInfo : action)
            .onHover { hovering = $0 }
            if tracked {
                browserMenu.padding(.leading, 51).padding(.bottom, 2)
            }
        }
    }

    private var browserMenu: some View {
        Menu {
            // An inline macOS Picker ignores disabled() on individual choices.
            ForEach(LoginBrowser.allCases, id: \.self) { b in
                let installed = b.available
                Toggle(isOn: Binding(get: { model.browser(id) == b }, set: { selected in
                    if selected { model.choose(b,id) }
                })) {
                    Text(installed ? b.title : b.title + " · нет")
                }
                .disabled(!installed)
            }
        } label: {
            Text(model.browser(id).title).font(.system(size: 12)).lineLimit(1)
        }
        .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize()
        .font(.system(size: 12))
        .opacity(0.72)
        .disabled(locked)
        .accessibilityLabel("Браузер №\(id)")
        .accessibilityValue(model.browser(id).title)
        .help("Выбрать браузер для аккаунта №\(id)")
    }

    @ViewBuilder private var limits: some View {
        if model.failedLoginRow == id && model.pending == nil {
            Text("Вход не выполнен").font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
        } else if let usage, !usage.windows.isEmpty {
            let cells = periods.cells(usage.windows)
            HStack(spacing: SwitcherLayout.gap) {
                ForEach(cells.indices,id: \.self) { index in
                    Group {
                        if let budget = cells[index] {
                            BudgetBar(item: budget, now: model.now, inlineTitle: !periods.standard, updated: usage.at)
                        } else {
                            Text("—").foregroundStyle(.tertiary)
                        }
                    }.frame(maxWidth: .infinity)
                }
            }.opacity(stale ? 0.52 : 1)
        } else if model.busy.contains(id) {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
        } else {
            HStack(spacing: 8) {
                if let note, note != "Нет подключения" && note != "Войти снова" {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
                Button(connectLabel) { model.connect([id]) }.controlSize(.small)
                    .disabled(locked || !model.busy.isEmpty)
            }.frame(maxWidth: .infinity)
        }
    }

    private var actions: some View {
        Menu {
            if tracked, let usage {
                Text("Обновлено " + Date(timeIntervalSince1970:usage.at).formatted(date:.omitted,time:.shortened))
                if stale { Text(note ?? "Данные устарели") }
                if note != nil {
                    Button(connectLabel) { model.connect([id]) }.disabled(!model.busy.isEmpty)
                }
                Divider()
            }
            if slot.configured { Text(keyInfo) }
            Button { model.editing = slot } label: { Label("Изменить данные", systemImage: "pencil") }
            Button { model.resetBrowser(slot) } label: { Label("Сбросить браузерную сессию",systemImage: "arrow.counterclockwise") }
            Divider()
            Button(role:.destructive) { model.remove(slot) } label: { Label("Удалить настройки",systemImage:"trash") }
        } label: {
            Image(systemName: tracked && stale ? "exclamationmark.circle" : "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tracked && stale ? Color.orange : Color.secondary)
                .frame(width: SwitcherLayout.actions,height: SwitcherLayout.actions)
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .disabled(locked)
        .accessibilityLabel("Действия с аккаунтом №\(id)")
        .help(tracked && stale ? (note ?? "Данные устарели") : "Действия с аккаунтом №\(id)")
    }
}

private struct ModeSwitch: View {
    @Binding var mode: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Namespace private var indicator

    var body: some View {
        HStack(spacing: 0) {
            segment("Codex", value:"codex", icon:"terminal")
            segment("В браузере", value:"web", icon:"globe")
        }
        .padding(3)
        .background(Capsule().fill(Color.primary.opacity(0.065)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.04),lineWidth:0.75))
        .accessibilityElement(children:.contain)
        .accessibilityLabel("Режим")
    }
    private func segment(_ title: String, value: String, icon: String) -> some View {
        let selected = mode == value
        return Button {
            withAnimation(reduceMotion ? nil : .smooth(duration:0.22)) { mode = value }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size:12,weight:.medium))
                Text(title).font(.system(size:13,weight: selected ? .semibold : .medium))
            }
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .frame(width: value=="codex" ? 98 : 124, height: 29)
            .contentShape(Capsule())
            .background {
                if selected {
                    Capsule().fill(scheme == .dark ? Color(white:0.34) : .white)
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16),lineWidth:0.8))
                        .shadow(color:.black.opacity(0.08),radius:2,y:1)
                        .matchedGeometryEffect(id:"mode", in:indicator)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(value=="codex" ? "Codex" : "ChatGPT в браузере")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private extension View {
    @ViewBuilder func toolbarSurface() -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: Capsule())
        } else {
            self.background(.regularMaterial, in: Capsule())
        }
        #else
        self.background(.regularMaterial, in: Capsule())
        #endif
    }
}

struct MainView: View {
    @ObservedObject var model: Model
    var fitWindow: () -> Void = {}
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @StoredState private var needsAccess = !AXIsProcessTrusted()

    private var codex: Bool { model.mode == "codex" }
    private var locked: Bool { model.pending != nil || model.restarting || model.checking }
    private var missing: [Int] {
        model.ids.filter{!model.limited.contains($0) && (model.usage[String($0)] == nil || model.notes[$0]=="Войти снова")}
    }
    private var warnAccess: Bool {
        needsAccess && codex && model.ids.contains { [.safari,.safariPrivate,.nativeYandex].contains(model.browser($0)) }
    }
    private var periods: Periods {
        Periods(model.ids.filter { !model.limited.contains($0) }.flatMap { model.usage[String($0)]?.windows ?? [] })
    }
    var body: some View {
        GeometryReader { box in
            let width = SwitcherLayout.accountWidth(box.size.width)
            let columns = periods
            VStack(spacing: 0) {
                Group {
                    if locked || model.briefNotice { feedback }
                    else { toolbar }
                }.frame(minHeight: 36).padding(.horizontal, SwitcherLayout.inset).padding(.top, 10).padding(.bottom, 16)
                if !locked && !model.briefNotice && !model.status.isEmpty {
                    feedback.padding(.horizontal,SwitcherLayout.inset).padding(.bottom,10)
                }
                if codex && !model.slots.isEmpty {
                    headings(width, columns).padding(.horizontal, SwitcherLayout.inset + SwitcherLayout.rowPadding)
                        .padding(.bottom, 4)
                }
                if model.slots.isEmpty {
                    ContentUnavailableView {
                        Label("Нет аккаунтов", systemImage: "person.2")
                    } actions: {
                        Button("Добавить аккаунт") {model.add()}.buttonStyle(.borderedProminent).disabled(locked)
                    }
                } else {
                    ScrollViewReader { reader in
                        ScrollView(.vertical) {
                            LazyVStack(spacing: SwitcherLayout.spacing) {
                                ForEach(model.slots) { slot in
                                    AccountRow(model:model,slot:slot,accountWidth:width,periods:columns)
                                }
                                // Scroll to the margin, not the edge of the final card.
                                Color.clear.frame(height: 18 - SwitcherLayout.spacing)
                                    .accessibilityHidden(true).id("accountListEnd")
                            }.padding(.horizontal,SwitcherLayout.inset).padding(.top, 6)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .scrollIndicatorsFlash(onAppear: true)
                        .onChange(of: model.slots.count) { old, new in
                            if new > old { reader.scrollTo("accountListEnd", anchor: .bottom) }
                        }
                    }
                }
            }
        }
        .frame(minWidth: 700, idealWidth: 792, minHeight: SwitcherLayout.minimumHeight,
               idealHeight: SwitcherLayout.preferredHeight(rows: model.slots.count))
        .onChange(of: model.slots.count) { fitWindow() }
        .background {
            ZStack {
                if !opaque { Rectangle().fill(.ultraThinMaterial) }
                LinearGradient(colors: scheme == .dark
                               ? [Color(red:0.16,green:0.16,blue:0.19),Color(red:0.11,green:0.11,blue:0.125)]
                               : [Color(red:0.935,green:0.946,blue:0.976),Color(red:0.951,green:0.955,blue:0.966)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .opacity(opaque ? 1 : 0.73)
            }.ignoresSafeArea()
        }
        .sheet(item: $model.editing) { slot in Editor(model: model, slot: slot) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            needsAccess = !AXIsProcessTrusted()
            if !needsAccess && model.status == Model.accessHint { model.status = "" }
        }

    }

    private func headings(_ width: CGFloat, _ columns: Periods) -> some View {
        HStack(spacing: SwitcherLayout.gap) {
            Text("Аккаунт").frame(width:width,alignment:.leading)
            if columns.standard {
                Text("5 часов").frame(maxWidth:.infinity,alignment:.leading)
                Text("Неделя").frame(maxWidth:.infinity,alignment:.leading)
            } else {
                Text("Лимиты").frame(maxWidth:.infinity,alignment:.leading)
            }
            Color.clear.frame(width: SwitcherLayout.actions, height: 1)
        }.font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            ModeSwitch(mode:$model.mode).disabled(locked)
            Spacer(minLength: 4)
            if codex {
                HStack(spacing: 9) {
                    Text("Каждые 5 мин").font(.system(size: 12)).foregroundStyle(.secondary)
                    Button { model.refreshLimits() } label: {
                        ZStack {
                            Image(systemName: "arrow.clockwise").opacity(model.busy.isEmpty ? 1 : 0)
                            if !model.busy.isEmpty { ProgressView().controlSize(.small) }
                        }.frame(width: 27,height: 27).contentShape(Circle())
                    }
                    .buttonStyle(.plain).keyboardShortcut("r",modifiers:.command)
                    .disabled(locked || !model.busy.isEmpty)
                    .accessibilityLabel("Обновить лимиты").help("Обновить лимиты сейчас (⌘R)")
                }
            }
            HStack(spacing: 6) {
                Button { model.add() } label: {
                    Image(systemName:"plus").frame(width: 27,height: 27).contentShape(Circle())
                }.buttonStyle(.plain).disabled(locked).keyboardShortcut("n",modifiers:.command)
                    .accessibilityLabel("Добавить аккаунт").help("Добавить аккаунт (⌘N)")
                Divider().frame(height: 14)
                settings
            }
            .padding(.horizontal, 7).padding(.vertical, 4)
            .toolbarSurface()
        }
        .font(.system(size:15,weight:.medium))
        .frame(height: 36)
    }
    private func showAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
    private var settings: some View {
        Menu {
            if warnAccess {
                Button("Разрешить автоввод в macOS…", action: showAccessSettings)
                Divider()
            }
            Toggle("Перезапускать ChatGPT после смены аккаунта",isOn:$model.autoRestart)
            if model.verified {Button("Перезапустить ChatGPT…") { model.restart() }}
            if codex && !missing.isEmpty {
                Button(missing.count == 1 ? "Подключить лимиты №\(missing[0])" : "Подключить все лимиты") {
                    model.connect(missing)
                }.disabled(!model.busy.isEmpty)
            }
            Button("Проверить ключи 2FA") { model.checkKeys() }.disabled(!model.slots.contains { $0.configured })
            Divider()
            Button("О приложении") { NSApp.orderFrontStandardAboutPanel(nil) }
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 16,weight:.medium))
                .frame(width: 27,height: 27).contentShape(Circle())

        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .disabled(locked)
        .overlay(alignment:.topTrailing) {
            if warnAccess {Circle().fill(.orange).frame(width: 7,height:7).allowsHitTesting(false)}
        }
        .help(warnAccess ? "Для автоввода требуется Универсальный доступ" : "Настройки")
        .accessibilityLabel("Настройки")
    }
    private var feedback: some View {
        HStack(spacing: 10) {
            if locked { ProgressView().controlSize(.small) }
            else {
                Image(systemName: model.briefNotice ? "checkmark.circle.fill" : "info.circle")
                    .foregroundStyle(model.briefNotice ? Color.green : Color.secondary)
            }
            Text(model.status).font(.system(size:13)).monospacedDigit()
                .fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading)
            if model.pending != nil {
                Button("Отменить") { model.cancel() }
            } else if model.restarting {
                Button("Отменить перезапуск") { model.stopRestart() }.disabled(model.restartTimer == nil)
            } else if !model.checking {
                if model.status == Model.accessHint {
                    Button("Открыть настройки…", action: showAccessSettings)
                }
                Button { model.status="" } label: {Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary)}
                    .buttonStyle(.plain).accessibilityLabel("Скрыть сообщение")
            }
        }.padding(.vertical, 6).padding(.horizontal, 12)
        .background(.regularMaterial, in:RoundedRectangle(cornerRadius:12,style:.continuous))
    }
}
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = Model()
    var window: NSWindow?
    private var manualHeight = false

    private func fitWindow() {
        guard let w = window, let screen = w.screen ?? NSScreen.main,
              !manualHeight, !w.inLiveResize, !w.styleMask.contains(.fullScreen),
              w.attachedSheet == nil else { return }
        let frame = SwitcherLayout.fittedFrame(w.frame, rows: model.slots.count, screen: screen.visibleFrame)
        if frame != w.frame { w.setFrame(frame, display: true) }
    }
    func windowDidEndLiveResize(_ notification: Notification) {
        guard let w = window, let screen = w.screen else { return }
        let fit = SwitcherLayout.fittedFrame(w.frame, rows: model.slots.count, screen: screen.visibleFrame)
        manualHeight = abs(w.frame.height - fit.height) > 1
    }
    func windowDidChangeScreen(_ notification: Notification) { fitWindow() }
    func windowDidEndSheet(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.fitWindow() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let view = MainView(model: model, fitWindow: { [weak self] in self?.fitWindow() })
        let w = NSWindow(contentViewController: NSHostingController(rootView: view))
        w.title = "ChatGPT Switcher"; w.titlebarAppearsTransparent = true
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        w.titlebarSeparatorStyle = .none
        w.setContentSize(NSSize(width: 792, height: SwitcherLayout.minimumHeight))
        w.isReleasedWhenClosed = false
        window = w
        w.delegate = self
        fitWindow()
        w.center()
        let menu = NSMenu(); let item = NSMenuItem(); menu.addItem(item)
        let appMenu = NSMenu(); item.submenu = appMenu
        appMenu.addItem(withTitle: "О ChatGPT Switcher", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Завершить ChatGPT Switcher", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let editItem = NSMenuItem(); menu.addItem(editItem)
        let editMenu = NSMenu(title: "Правка"); editItem.submenu = editMenu
        editMenu.addItem(withTitle: "Вырезать", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Скопировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Выбрать всё", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = menu
        show()
        model.startLimits()
    }
    func show() { window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { show(); return true }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) { model.stop() }
}
@main struct SwitcherMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate; app.setActivationPolicy(.regular); app.run()
        withExtendedLifetime(delegate) {}
    }
}

import CryptoKit

private func tokenForSafari(_ raw:String, now:Int) -> String? {
    guard validSeed(raw), now % 30 < 25 else {return nil}
    var seed=raw.trimmingCharacters(in:.whitespacesAndNewlines)
    if seed.lowercased().hasPrefix("otpauth://") {
        seed=URLComponents(string:seed)?.queryItems?.first(where:{$0.name=="secret"})?.value ?? ""
    }
    let alphabet=Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
    var key=Data(), bits=0, value=0
    for ch in seed.uppercased() where !ch.isWhitespace && ch != "=" {
        guard let n=alphabet.firstIndex(of:ch) else{return nil}
        value=(value<<5)|n
        bits+=5
        if bits>=8 {
            bits-=8
            key.append(UInt8(value>>bits))
            value &= (1<<bits)-1
        }
    }
    var count=UInt64(now/30).bigEndian
    let bytes=Array(HMAC<Insecure.SHA1>.authenticationCode(for:withUnsafeBytes(of:&count){Data($0)},using:SymmetricKey(data:key)))
    let i=Int(bytes.last! & 15)
    let number=bytes[i..<i+4].reduce(0){($0<<8)|Int($1)} & 0x7fffffff
    return String(format:"%06d",number%1000000)
}

private func mfaStatus(_ text:String, sent:Bool)->String? {
    let t=text.lowercased()
    if ["неверный код","недействительный код","incorrect code","invalid code","code is incorrect"].contains(where:t.contains) {
        return "OpenAI отклонил код. Проверьте ключ 2FA этого номера или выберите другой способ в Safari."
    }
    if t.contains("выберите способ подтверждения") || t.contains("choose a verification method") {
        return "Выберите способ подтверждения в Safari."
    }
    return sent ? "Код отправлен. Ожидаю подтверждения OpenAI…" : nil
}

private func deviceLimitNotice(_ message: String) -> Bool {
    let text = message.lowercased().replacingOccurrences(of: "ё", with: "е")
    return text.contains("достигнут лимит платных") ||
        text.contains("лимит учетных записей с платной подпиской") ||
        text.contains("device limit reached") ||
        (text.contains("paid account") && text.contains("limit"))
}

private class BrowserAX {
    func attr(_ el:AXUIElement,_ name:String)->CFTypeRef? {
        var v:CFTypeRef?
        guard AXUIElementCopyAttributeValue(el,name as CFString,&v) == .success else{return nil}
        return v
    }
    func str(_ el:AXUIElement,_ name:String)->String {attr(el,name) as? String ?? ""}
    func nodes(_ root:AXUIElement, stop:String)->[AXUIElement] {
        var q=[root],i=0
        while i<q.count && q.count<240 {
            let el=q[i];i+=1
            if str(el,"AXRole") != stop {q += attr(el,"AXChildren") as? [AXUIElement] ?? []}
        }
        return q
    }
    func origin(_ web:AXUIElement)->URL? {
        guard let u=attr(web,"AXURL") as? URL, u.scheme=="https",u.host=="auth.openai.com",u.port==nil,u.user==nil,u.password==nil else{return nil}
        return u
    }
}

private final class SafariEntry: BrowserAX {
    let app:NSRunningApplication
    private let boundWindow:AXUIElement?
    let creds:Credentials
    let status:(String)->Void
    var sent=Set<String>()
    var prepared=Set<String>()
    var retried=Set<String>()
    var last=""
    var timer:Timer?
    var tab:AXUIElement?
    init(_ app:NSRunningApplication,_ creds:Credentials,_ status:@escaping(String)->Void, boundWindow:AXUIElement? = nil) {
        self.app=app;self.creds=creds;self.status=status
        self.boundWindow=boundWindow
    }
    deinit { timer?.invalidate() }
    func start(){
        if !AXIsProcessTrusted() {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt":true] as CFDictionary)
        }
        timer=Timer.scheduledTimer(withTimeInterval:0.7,repeats:true){[weak self] _ in self?.tick()}
    }
    func note(_ s:String){if s != last {last=s;status(s)}}
    func tick(){
        guard AXIsProcessTrusted() else {note("Для автоматического входа Safari нужен Универсальный доступ для ChatGPT Switcher.");return}
        guard app.isActive,app.bundleIdentifier=="com.apple.Safari" else{return}
        let root=AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root,0.35)
        guard let w=attr(root,"AXFocusedWindow"),CFGetTypeID(w)==AXUIElementGetTypeID() else{return}
        if let boundWindow, !CFEqual(boundWindow,w) {
            note("Вернитесь в частное окно Safari. Автоввод приостановлен.")
            return
        }
        let webs=nodes(w as! AXUIElement,stop:"AXWebArea").filter{str($0,"AXRole")=="AXWebArea"}
        guard webs.count==1,let web=webs.first,let u=origin(web) else{return}
        let pageTitle=(str(web,"AXTitle")+" "+str(web,"AXDescription")+str(w as! AXUIElement,"AXTitle")).lowercased()
        if deviceLimitNotice(pageTitle) {
            note("DEVICE_LIMIT");return
        }
        let path=u.path.lowercased()
        guard path.hasPrefix("/log-in") || path.hasPrefix("/mfa") || path.contains("choose-account") || path.contains("choose-an-account") || path.contains("account-picker") || path.contains("select-account") || (path.contains("codex") && path.contains("consent")) else {note("Ожидаю подтверждения OpenAI в Safari.");return}
        if let tab, !CFEqual(tab,web) {note("Вкладка изменилась. Автоввод приостановлен.");return}
        if !path.contains("consent") {tab=web}
        // Only direct page content; never descend into embedded documents.
        let items=(attr(web,"AXChildren") as? [AXUIElement] ?? []).flatMap{nodes($0,stop:"AXWebArea")}
        guard items.count<240 else{return}
        let fields=items.filter{str($0,"AXRole")=="AXTextField"}
        let buttons=items.filter{["AXButton","AXLink"].contains(str($0,"AXRole"))}
        func label(_ e:AXUIElement)->String {
            let title=str(e,"AXTitle")
            return (title.isEmpty ? str(e,"AXDescription"):title).lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        }
        let text=items.filter{["AXStaticText","AXButton","AXHeading","AXTextField"].contains(str($0,"AXRole")) && str($0,"AXSubrole") != "AXSecureTextField"}.map{str($0,"AXValue")+" "+label($0)}.joined(separator:" ").lowercased()
        if deviceLimitNotice(text) { note("DEVICE_LIMIT"); return }
        let emails=Set(text.split{ $0.isWhitespace || ",;()<>".contains($0) }.map{String($0)}.filter{$0.contains("@")})
        let target=creds.email.lowercased()
        func press(_ names:[String],_ step:String) {
            let hits=buttons.filter{names.contains(label($0))}
            guard !sent.contains(step),hits.count==1,app.isActive,origin(web)==u else{return}
            if AXUIElementPerformAction(hits[0],"AXPress" as CFString) == .success {
                sent.insert(step); note(step=="Пароль отправлен" ? "Safari · ожидаю проверки пароля OpenAI…" : "Safari · "+step)
            }
        }
        if !emails.isEmpty && emails != [target] {
            press(["продолжить с другим аккаунтом","продолжить с другой учетной записью","продолжить с другой учётной записью","войти в другой аккаунт","использовать другой аккаунт","войти с другим аккаунтом","другой аккаунт","use a different account","use another account","continue with another account"],"Выбран другой аккаунт")
            return
        }
        if text.contains("требуется пароль") || text.contains("password is required") {note("Safari оставил поле пароля пустым.");return}
        if text.contains("неверный пароль") || text.contains("incorrect email") || text.contains("неверный адрес") {note("OpenAI отклонил данные входа.");return}
        if path.hasPrefix("/mfa"), let message=mfaStatus(text,sent:sent.contains("Код отправлен")) {
            note(message)
            return
        }
        let next=["продолжить","continue"]
        if fields.isEmpty && emails==[target] {
            if path.contains("consent") && text.contains("codex") && !items.contains(where:{["AXRadioButton","AXPopUpButton"].contains(str($0,"AXRole"))}) {
                press(next,"Адрес подтверждён для Codex")
            } else {
                press(["да, это мой аккаунт","да, это я","yes, this is my account","yes, that's me",target],"Адрес подтверждён")
            }
            return
        }
        let editable=fields.filter{f in
            var b:DarwinBoolean=false
            return AXUIElementIsAttributeSettable(f,"AXValue" as CFString,&b) == .success && b.boolValue
        }
        guard editable.count==1,let field=editable.first else{return}
        let value:String,step:String
        if path=="/log-in",label(field).contains("почт") || label(field).contains("email"){
            value=creds.email;step="Адрес отправлен"
        } else if path=="/log-in/password",emails==[target],str(field,"AXSubrole")=="AXSecureTextField" {
            value=creds.password;step="Пароль отправлен"
        } else if path.hasPrefix("/mfa"),sent.contains("Пароль отправлен"),text.contains("аутентификатор") || text.contains("authenticator app") || text.contains("приложение для аутентификации") || text.contains("приложении для аутентификации") {
            guard validSeed(creds.totp) else {note("Для этого номера нет действующего ключа приложения-аутентификатора.");return}
            guard let code=tokenForSafari(creds.totp,now:Int(Date().timeIntervalSince1970)) else {note("Ожидаю свежий код аутентификатора…");return}
            value=code;step="Код отправлен"
        } else{return}
        guard !sent.contains(step),!value.isEmpty,app.isActive,origin(web)==u else{return}

        if !prepared.contains(step) {
            guard AXUIElementSetAttributeValue(field,"AXFocused" as CFString,kCFBooleanTrue) == .success else {note("Safari не дал выбрать поле.");return}
            if step=="Пароль отправлен" || step=="Код отправлен" {
                guard let focus=attr(root,"AXFocusedUIElement"),CFEqual(focus,field),origin(web)==u,app.isActive,
                      !value.contains(where:{$0.isNewline || $0=="\t"}) else{return}
                // Secure Safari fields may silently ignore AXValue. Deliver text to
                // Safari only, without using the shared pasteboard.
                let pid=app.processIdentifier
                func stroke(_ key:CGKeyCode, _ flags:CGEventFlags, _ chars:[UniChar]) {
                    for down in [true,false] {
                        guard let e=CGEvent(keyboardEventSource:nil,virtualKey:key,keyDown:down) else{return}
                        e.flags=flags
                        if !chars.isEmpty {e.keyboardSetUnicodeString(stringLength:chars.count,unicodeString:chars)}
                        e.postToPid(pid)
                    }
                }
                stroke(0,.maskCommand,[])
                Thread.sleep(forTimeInterval:0.08)
                for c in value {
                    guard app.isActive,let f=attr(root,"AXFocusedUIElement"),CFEqual(f,field),origin(web)==u else {
                        sent.insert(step); note("Фокус изменился. Ввод остановлен.");return
                    }
                    stroke(0,[],Array(String(c).utf16))
                    Thread.sleep(forTimeInterval:0.045)
                }
            } else {
                guard AXUIElementSetAttributeValue(field,"AXValue" as CFString,value as CFString) == .success else {note("Safari не разрешил заполнить поле.");return}
            }
            prepared.insert(step)
            note("Safari · проверяю заполненную форму…")
            return
        }
        if step=="Код отправлен" || step=="Пароль отправлен" {
            let codeField=step=="Код отправлен"
            let current=str(field,"AXValue")
            let incomplete=codeField ? current != value : (!current.isEmpty && current.utf16.count != value.utf16.count)
            if incomplete {
                if retried.insert(step).inserted {
                    prepared.remove(step)
                    note("Safari пропустил символ. Заполняю поле заново…")
                } else { note("Поле заполнено не полностью. Отправка остановлена.") }
                return
            }
        }
        press(next+["войти","log in","verify","подтвердить"],step)
    }
}

// Only a freshly created private window is eligible. An ordinary tab, a window
// restored by Safari or an existing private window must never receive the URL.
private final class PrivateSafariWindow: BrowserAX {
    private var timer: Timer?
    private var previous: [AXUIElement]?
    private var candidate: AXUIElement?
    private var deadline = ProcessInfo.processInfo.systemUptime

    deinit { cancel() }
    func cancel() { timer?.invalidate(); timer = nil }

    static func isPrivate(title: String, fieldLabel: String) -> Bool {
        let title = title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let label = fieldLabel.lowercased()
        return (title.hasSuffix("частный доступ") && label.contains("частном окне")) ||
            (title.hasSuffix("private browsing") && label.contains("private"))
    }

    func open(_ app: NSRunningApplication, _ url: URL, completion: @escaping (AXUIElement?) -> Void) {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.35)
        deadline = ProcessInfo.processInfo.systemUptime + 10
        timer = Timer.scheduledTimer(withTimeInterval: 0.18, repeats: true) { [weak self] _ in
            guard let self else { return }
            func finish(_ window: AXUIElement?) {
                self.cancel()
                completion(window)
            }
            guard ProcessInfo.processInfo.systemUptime < self.deadline,
                  !app.isTerminated, app.bundleIdentifier == "com.apple.Safari",
                  AXIsProcessTrusted() else { finish(nil); return }
            guard app.isActive, let windows = self.attr(root,"AXWindows") as? [AXUIElement] else { return }
            guard let previous = self.previous else {
                guard let command = self.privateCommand(root) else { return }
                self.previous = windows
                if AXUIElementPerformAction(command, kAXPressAction as CFString) != .success { finish(nil) }
                return
            }
            let fresh = windows.filter { w in !previous.contains { CFEqual($0, w) } }
            if fresh.isEmpty && self.candidate == nil { return }
            guard fresh.count == 1, let window = fresh.first else { finish(nil); return }
            if let candidate = self.candidate, !CFEqual(candidate, window) { finish(nil); return }
            self.candidate = window
            guard let field = self.privateAddressField(window),
                  self.focused(root, app, window, field) else { return }
            guard let value = self.attr(field,"AXValue") as? String, value.isEmpty,
                  AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, url.absoluteString as CFString) == .success,
                  self.str(field,"AXValue") == url.absoluteString,
                  self.focused(root, app, window, field) else { finish(nil); return }
            // No clipboard, URL on the command line or system-wide key events.
            guard let down = CGEvent(keyboardEventSource:nil,virtualKey:36,keyDown:true),
                  let up = CGEvent(keyboardEventSource:nil,virtualKey:36,keyDown:false) else { finish(nil); return }
            down.flags = []; up.flags = []
            down.postToPid(app.processIdentifier)
            up.postToPid(app.processIdentifier)
            finish(window)
        }
    }

    private func focused(_ root: AXUIElement, _ app: NSRunningApplication,
                         _ window: AXUIElement, _ field: AXUIElement) -> Bool {
        guard app.isActive, let active = attr(root, "AXFocusedWindow"), CFEqual(active, window),
              attr(field,"AXFocused") as? Bool == true else { return false }
        return true
    }

    private func children(_ element: AXUIElement) -> [AXUIElement] {
        attr(element,"AXChildren") as? [AXUIElement] ?? []
    }

    private func privateCommand(_ root: AXUIElement) -> AXUIElement? {
        guard let bar = attr(root,"AXMenuBar"), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return nil }
        let menus = children(bar as! AXUIElement).flatMap(children).filter { str($0,"AXIdentifier") == "SafariFileMenu" }
        let commands = menus.flatMap(children).filter {
            str($0,"AXRole") == "AXMenuItem" && str($0,"AXIdentifier") == "NewPrivateWindow" &&
            attr($0,"AXEnabled") as? Bool == true
        }
        return commands.count == 1 ? commands.first : nil
    }

    private func privateAddressField(_ window: AXUIElement) -> AXUIElement? {
        let toolbars = children(window).filter { str($0,"AXRole") == "AXToolbar" }
        let fields = toolbars.flatMap { nodes($0,stop:"AXWebArea") }.filter {
            str($0,"AXRole") == "AXTextField" && str($0,"AXIdentifier") == "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD"
        }
        guard fields.count == 1, let field = fields.first else { return nil }
        let label = ["AXDescription","AXTitle","AXHelp","AXRoleDescription"].map { str(field,$0) }.joined(separator:" ")
        return Self.isPrivate(title: str(window,"AXTitle"), fieldLabel: label) ? field : nil
    }
}

private func yandexOTPPage(_ url:URL, text:String, label:String) -> Bool {
    guard url.scheme=="https", url.host=="auth.openai.com", url.port==nil,
          url.user==nil, url.password==nil,
          url.path=="/mfa" || url.path.hasPrefix("/mfa/") || url.path.hasPrefix("/mfa-challenge/"),
          label.contains("код") || label.contains("code"),
          mfaStatus(text,sent:false)==nil else { return false }
    let other=["sms","смс","recovery code","резервный код","email code","код из письма","по электронной почте"]
    let totp=["аутентификатор","приложение для аутентификации","приложении для аутентификации","приложения для аутентификации","authenticator app","authentication app"]
    return !other.contains(where:text.contains) && totp.contains(where:text.contains)
}

private final class YandexEntry: BrowserAX {
    let email:String
    private var verifiedTab:AXUIElement?
    private var attempted=false
    private var pendingField:AXUIElement?
    private var pendingTime=0
    private let password:String
    private var submitted=Set<String>()
    private var prepared=false
    private var menuSelected=false
    private var waitingForMenu=0

    // Yandex may acknowledge AXPress without dispatching a browser click.
    private func click(_ button:AXUIElement,root:AXUIElement,app:NSRunningApplication,web:AXUIElement,url:URL)->Bool {
        var point=CGPoint.zero, size=CGSize.zero
        guard let p=attr(button,"AXPosition"),let z=attr(button,"AXSize"),
              CFGetTypeID(p)==AXValueGetTypeID(),CFGetTypeID(z)==AXValueGetTypeID(),
              AXValueGetValue(p as! AXValue,.cgPoint,&point),AXValueGetValue(z as! AXValue,.cgSize,&size),
              size.width>0,size.height>0 else{return false}
        point.x+=size.width/2
        point.y+=size.height/2
        var hit:AXUIElement?
        guard let down=CGEvent(mouseEventSource:nil,mouseType:.leftMouseDown,mouseCursorPosition:point,mouseButton:.left),
              let up=CGEvent(mouseEventSource:nil,mouseType:.leftMouseUp,mouseCursorPosition:point,mouseButton:.left),
              origin(web)==url,app.isActive,
              AXUIElementCopyElementAtPosition(root,Float(point.x),Float(point.y),&hit) == .success,
              let hit,CFEqual(hit,button) else{return false}
        down.post(tap:.cghidEventTap)
        up.post(tap:.cghidEventTap)
        return true
    }
    init(email:String,password:String="") { self.password=password; self.email=email.trimmingCharacters(in:.whitespacesAndNewlines).lowercased() }

    func fill(_ app:NSRunningApplication, seed:String) -> String? {
        guard !email.isEmpty, app.isActive,
              app.bundleIdentifier=="ru.yandex.desktop.yandex-browser" else{return nil}
        guard AXIsProcessTrusted() else{return "Нужен Универсальный доступ"}
        let root=AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root,0.15)
        AXUIElementSetAttributeValue(root,"AXManualAccessibility" as CFString,kCFBooleanTrue)
        guard let w=attr(root,"AXFocusedWindow"),CFGetTypeID(w)==AXUIElementGetTypeID() else{return nil}
        let webs=nodes(w as! AXUIElement,stop:"AXWebArea").filter{str($0,"AXRole")=="AXWebArea"}
        guard webs.count==1,let web=webs.first,let url=origin(web) else{return nil}
        if deviceLimitNotice(str(web,"AXTitle") + " " + str(web,"AXDescription")) { return "DEVICE_LIMIT" }
        guard url.path.hasPrefix("/log-in") || url.path.hasPrefix("/mfa") || (url.path.contains("codex") && url.path.contains("consent")) else{return nil}
        let items=(attr(web,"AXChildren") as? [AXUIElement] ?? []).flatMap {nodes($0,stop:"AXWebArea")}
        guard items.count<240 else{return nil}
        let fields=items.filter{str($0,"AXRole")=="AXTextField"}
        let text=items.filter{["AXStaticText","AXHeading"].contains(str($0,"AXRole"))}.map{
            str($0,"AXValue")+" "+str($0,"AXTitle")+" "+str($0,"AXDescription")
        }.joined(separator:" ").lowercased()
        if deviceLimitNotice(text) { return "DEVICE_LIMIT" }
        var addresses=Set(text.split{ $0.isWhitespace || ",;()<>".contains($0) }.map(String.init).filter{$0.contains("@")})
        if url.path=="/log-in" || url.path=="/log-in/password" {
            for f in fields where str(f,"AXSubrole") != "AXSecureTextField" {
                let value=str(f,"AXValue").lowercased()
                if value.contains("@") {addresses.insert(value)}
            }
        }
        if !addresses.isEmpty {
            guard addresses==[email] else {verifiedTab=nil;return "Проверьте почту аккаунта"}
            verifiedTab=web
        }
        func proceed(_ step:String)->String? {
            let buttons=items.filter{str($0,"AXRole")=="AXButton" && ["продолжить","continue","verify","подтвердить","log in","войти"].contains(str($0,"AXTitle").lowercased())}
            guard !submitted.contains(step),buttons.count==1,app.isActive,origin(web)==url,
                  attr(buttons[0],"AXEnabled") as? Bool == true else{return nil}
            if click(buttons[0],root:root,app:app,web:web,url:url) {
                submitted.insert(step)
                return step+" · ожидаю ответ"
            }
            return nil
        }
        if url.path.contains("consent"), addresses==[email],text.contains("codex"),fields.isEmpty,
           !items.contains(where:{["AXRadioButton","AXPopUpButton"].contains(str($0,"AXRole"))}) {return proceed("Codex")}
        let candidates=url.path=="/log-in/password" ? fields.filter{str($0,"AXSubrole")=="AXSecureTextField"} : fields
        guard candidates.count==1,let field=candidates.first,app.isActive,origin(web)==url else{return nil}
        let title=str(field,"AXTitle").lowercased()
        if url.path=="/log-in",title.contains("почт") || title.contains("email") {
            if str(field,"AXValue").lowercased()==email {return proceed("Почта")}
            if str(field,"AXValue").isEmpty && !submitted.contains("Почта") {
                _=AXUIElementSetAttributeValue(field,"AXValue" as CFString,email as CFString)
            }
            return "Проверяю почту"
        }
        if url.path=="/log-in/password",addresses==[email],str(field,"AXSubrole")=="AXSecureTextField",!submitted.contains("Пароль") {
            if !str(field,"AXValue").isEmpty {return proceed("Пароль")}
            if attr(field,"AXFocused") as? Bool != true {
                _=AXUIElementSetAttributeValue(field,"AXFocused" as CFString,kCFBooleanTrue)
                return "Выбираю поле пароля"
            }
            if !prepared && !menuSelected {
                let windows=attr(root,"AXWindows") as? [AXUIElement] ?? []
                let options=windows.flatMap{nodes($0,stop:"AXWebArea")}.filter{
                    str($0,"AXRole")=="AXMenuItem" && str($0,"AXTitle").lowercased()==email
                }
                if let option=options.first,app.isActive,origin(web)==url,
                   attr(field,"AXFocused") as? Bool == true,
                   AXUIElementPerformAction(option,"AXPress" as CFString) == .success {
                    menuSelected=true
                    waitingForMenu=0
                    return "Выбран пароль Яндекса"
                }
            }
            waitingForMenu+=1
            if waitingForMenu<3 {return "Ожидаю автозаполнение"}
            if !prepared && !password.isEmpty && app.isActive && origin(web)==url && str(field,"AXValue").isEmpty {
                prepared=AXUIElementSetAttributeValue(field,"AXValue" as CFString,password as CFString) == .success
            }
            return "Проверяю поле пароля"
        }
        guard url.path.hasPrefix("/mfa") else{return nil}
        if submitted.contains("2FA") {
            if mfaStatus(text,sent:false) != nil {return "Проверьте ответ OpenAI"}
            return nil
        }
        if let pendingField {
            guard let verifiedTab,CFEqual(web,verifiedTab),CFEqual(field,pendingField),
                  let expected=tokenForSafari(seed,now:pendingTime),
                  str(field,"AXValue")==expected,Int(Date().timeIntervalSince1970)/30==pendingTime/30 else{return "Проверьте код в поле"}
            return proceed("2FA")
        }
        guard !attempted else{return nil}
        if attr(field,"AXFocused") as? Bool != true { _=AXUIElementSetAttributeValue(field,"AXFocused" as CFString,kCFBooleanTrue) }
        guard let verifiedTab,CFEqual(verifiedTab,web) else{return "Почта не подтверждена · ввод вручную"}
        guard fields.count==1,CFEqual(fields[0],field),str(field,"AXSubrole") != "AXSecureTextField",
              let existing=attr(field,"AXValue") as? String,existing.isEmpty else{return nil}
        let label=(str(field,"AXTitle")+" "+str(field,"AXDescription")+" "+str(field,"AXPlaceholderValue")).lowercased()
        guard yandexOTPPage(url,text:text,label:label) else{return "Проверьте способ подтверждения"}
        guard validSeed(seed) else{return "Нет ключа 2FA"}
        pendingTime=Int(Date().timeIntervalSince1970)
        guard pendingTime%30<21 else{return "Жду свежий код…"}
        guard let code=tokenForSafari(seed,now:pendingTime) else{return "Жду свежий код…"}
        var writable:DarwinBoolean=false
        guard AXUIElementIsAttributeSettable(field,"AXValue" as CFString,&writable) == .success,writable.boolValue,
              origin(web)==url,app.isActive,let focused=attr(root,"AXFocusedUIElement"),CFEqual(focused,field),
              (attr(field,"AXValue") as? String)=="" else{return "Заполните код вручную"}
        attempted=true
        guard AXUIElementSetAttributeValue(field,"AXValue" as CFString,code as CFString) == .success else{return "Заполните код вручную"}
        pendingField=field
        return "Проверяю поле кода…"
    }
}

private final class YandexHelper {
    private let entry:YandexEntry
    private let onDeviceLimit: () -> Void
    private var message="Сверьте почту и адрес auth.openai.com"
    private var nextScan=Date.distantPast
    private let panel = NSPanel(contentRect: NSRect(x:0,y:0,width:318,height:120),
                                styleMask:[.titled,.nonactivatingPanel,.utilityWindow],
                                backing:.buffered, defer:false)
    private let code = NSButton(title:"Показать код",target:nil,action:nil)
    private let hint = NSTextField(labelWithString:"Сверьте почту и адрес auth.openai.com")
    private let app:NSRunningApplication
    private let seed:String
    private var timer:Timer?
    private var observer:NSObjectProtocol?
    private var waiting=false
    private var until = 0

    init(id:Int, email:String, password:String="", seed:String, app:NSRunningApplication,
         onDeviceLimit: @escaping () -> Void = {}) {
        self.onDeviceLimit = onDeviceLimit
        entry=YandexEntry(email:email,password:password)
        if validSeed(seed) && !AXIsProcessTrusted() {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt":true] as CFDictionary)
        }
        self.app=app
        self.seed=seed
        panel.title="Яндекс · Вход №\(id)"
        panel.isFloatingPanel=true
        panel.hidesOnDeactivate=false
        panel.isReleasedWhenClosed=false
        panel.collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary,.transient]
        panel.isExcludedFromWindowsMenu=true
        if let frame=NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x:frame.maxX-338,y:frame.maxY-20))
        }
        code.target=self
        code.action=#selector(reveal)
        code.isEnabled=validSeed(seed)
        if !code.isEnabled { code.title="Нет ключа 2FA" }
        code.widthAnchor.constraint(equalToConstant:145).isActive=true
        let passwords=NSButton(title:"Пароли",target:self,action:#selector(openPasswords))
        if !FileManager.default.fileExists(atPath:"/System/Applications/Passwords.app") {
            passwords.isEnabled=false
            passwords.toolTip="Системные настройки → Пароли"
        }
        let hide=NSButton(title:"Скрыть",target:self,action:#selector(close))
        let buttons=NSStackView(views:[code,passwords])
        let stack=NSStackView(views:[hint,buttons,hide])
        stack.orientation = .vertical
        stack.frame=panel.contentView!.bounds
        stack.autoresizingMask=[.width,.height]
        panel.contentView!.addSubview(stack)
        observer=NSWorkspace.shared.notificationCenter.addObserver(forName:NSWorkspace.didActivateApplicationNotification,object:nil,queue:.main){[weak self] _ in self?.update()}
        timer=Timer.scheduledTimer(withTimeInterval:0.25,repeats:true){[weak self] _ in self?.update()}
        update()
    }
    @objc private func reveal() {
        guard app.isActive, code.isEnabled else{return}
        let now=Int(Date().timeIntervalSince1970)
        if until>now { until=0 }
        else {
            guard let value=tokenForSafari(seed,now:now) else {
                waiting=true
                update()
                return
            }
            until=min(now+15,now+30-now%30)
            code.title=value
        }
        update()
    }
    private func update() {
        let now=Int(Date().timeIntervalSince1970)
        if app.isActive && Date()>=nextScan {
            nextScan=Date().addingTimeInterval(0.75)
            if let result=entry.fill(app,seed:seed) {
                if result == "DEVICE_LIMIT" {
                    close()
                    onDeviceLimit()
                    return
                }
                message=result
            }
        }
        if !app.isActive || now>=until || until-now>15 {
            until=0
            if code.isEnabled { code.title="Показать код" }
            if now%30<25 || !app.isActive { waiting=false }
            hint.stringValue=waiting ? "Через \(30-now%30) с нажмите ещё раз" : message
        } else { hint.stringValue="Код скроется через \(until-now) с" }
        if app.isActive && !panel.isVisible { panel.orderFrontRegardless() }
        if !app.isActive && panel.isVisible { panel.orderOut(nil) }
    }
    @objc private func openPasswords() {
        until=0
        update()
        let url=URL(fileURLWithPath:"/System/Applications/Passwords.app")
        if !FileManager.default.fileExists(atPath:url.path) || !NSWorkspace.shared.open(url) {
            let alert=NSAlert()
            alert.messageText="Откройте «Пароли» вручную."
            alert.runModal()
        }
    }
    @objc func close() {
        timer?.invalidate()
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observer=nil
        panel.orderOut(nil)
        code.title=""
    }
    deinit { close() }
}

