import Foundation
import Darwin

// MARK: - Chrome bridge
//
// DevPulse suspends idle Chrome tabs with Chrome's own discard: the tab stays
// in the tab strip, its back/forward history and scroll position stay, and a
// click reloads it. Only an extension can discard a tab, so DevPulse ships a
// small one ("DevPulse Tabs", Resources/ChromeExtension). It has no host
// permissions and no content scripts: it cannot read any page.
//
//   DevPulse app/CLI ──unix socket──▶ host (this binary, started by Chrome)
//                                     ──native messaging──▶ extension
//
// Chrome starts one host for each profile that has the extension. Each host
// listens on ~/Library/Application Support/DevPulse/chrome/<pid>.sock and
// ends when Chrome closes the connection.

enum ChromeExtension {
    /// Fixed by the "key" in the extension's manifest.json.
    static let id = "oijafbdfojlokamjgbnndddbodkikief"
    static let hostName = "com.devpulse.chrome"
    static var origin: String { "chrome-extension://\(id)/" }

    static var supportDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DevPulse")
    }
    static var socketDir: URL { supportDir.appendingPathComponent("chrome") }
    /// Where `devpulse chrome setup` puts the extension for "Load unpacked".
    static var extensionDir: URL { supportDir.appendingPathComponent("ChromeExtension") }

    /// Chromium browsers and their folders under ~/Library/Application Support.
    static let browsers: [(name: String, folder: String)] = [
        ("Google Chrome", "Google/Chrome"),
        ("Google Chrome Beta", "Google/Chrome Beta"),
        ("Google Chrome Canary", "Google/Chrome Canary"),
        ("Chromium", "Chromium"),
        ("Brave", "BraveSoftware/Brave-Browser"),
        ("Microsoft Edge", "Microsoft Edge"),
    ]

    /// True when Chrome started this binary as the native messaging host.
    static func isHostLaunch(args: [String]) -> Bool {
        args.dropFirst().contains { $0.hasPrefix("chrome-extension://") }
    }
}

// MARK: Native messaging framing

/// Chrome's native messaging format: a 32-bit length in native byte order
/// (little-endian on every Mac), then that many bytes of UTF-8 JSON.
enum NativeMessage {
    /// Chrome refuses a message from the host above 1 MB.
    static let maxToChrome = 1_000_000

    static func encode(_ obj: [String: Any]) throws -> Data {
        let body = try JSONSerialization.data(withJSONObject: obj)
        var len = UInt32(body.count).littleEndian
        var out = Data(bytes: &len, count: 4)
        out.append(body)
        return out
    }

    static func length(of header: Data) -> Int? {
        guard header.count == 4 else { return nil }
        let b = [UInt8](header)
        return Int(UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24)
    }
}

// MARK: Tabs

struct ChromeTab: Equatable {
    let id: Int
    let windowId: Int
    let title: String
    let url: String
    let active: Bool
    let pinned: Bool
    let audible: Bool
    let discarded: Bool
    let autoDiscardable: Bool
    /// Restored after a restart and never opened: it has no process and
    /// holds no memory, so suspending it frees nothing.
    let unloaded: Bool
    /// When the tab was last used. nil: Chrome did not say.
    let lastAccessed: Date?
    /// The host (Chrome profile) the tab belongs to: its socket path.
    var host: String = ""

    init(id: Int, windowId: Int = 1, title: String = "", url: String, active: Bool = false, pinned: Bool = false,
         audible: Bool = false, discarded: Bool = false, autoDiscardable: Bool = true, unloaded: Bool = false,
         lastAccessed: Date?, host: String = "") {
        self.id = id; self.windowId = windowId; self.title = title; self.url = url
        self.active = active; self.pinned = pinned; self.audible = audible; self.discarded = discarded
        self.autoDiscardable = autoDiscardable; self.unloaded = unloaded; self.lastAccessed = lastAccessed; self.host = host
    }

    init?(json d: [String: Any], host: String) {
        guard let id = (d["id"] as? NSNumber)?.intValue else { return nil }
        let ms = (d["lastAccessed"] as? NSNumber)?.doubleValue ?? 0
        self.init(id: id,
                  windowId: (d["windowId"] as? NSNumber)?.intValue ?? 0,
                  title: d["title"] as? String ?? "",
                  url: d["url"] as? String ?? "",
                  active: d["active"] as? Bool ?? false,
                  pinned: d["pinned"] as? Bool ?? false,
                  audible: d["audible"] as? Bool ?? false,
                  discarded: d["discarded"] as? Bool ?? false,
                  autoDiscardable: d["autoDiscardable"] as? Bool ?? true,
                  unloaded: (d["status"] as? String) == "unloaded",
                  lastAccessed: ms > 0 ? Date(timeIntervalSince1970: ms / 1000) : nil,
                  host: host)
    }
}

enum TabSuspend {
    /// A tab not used for this long is idle.
    static let defaultIdleSec = 2 * 3600

    /// The tabs to suspend, longest unused first. Never the tab you see in a
    /// window, a pinned tab, a tab that plays sound, a tab you told Chrome to
    /// keep, a tab that is not loaded (it holds no memory), or a page that is
    /// not a web page (chrome://, file:).
    static func candidates(_ tabs: [ChromeTab], now: Date = Date(), idleSec: Int = defaultIdleSec) -> [ChromeTab] {
        tabs.filter { t in
            guard !t.active, !t.pinned, !t.audible, !t.discarded, !t.unloaded, t.autoDiscardable,
                  t.url.hasPrefix("http://") || t.url.hasPrefix("https://"),
                  let last = t.lastAccessed else { return false }
            return now.timeIntervalSince(last) >= Double(idleSec)
        }
        .sorted { ($0.lastAccessed ?? .distantPast) < ($1.lastAccessed ?? .distantPast) }
    }

    /// About how much memory suspending `count` tabs frees: the average
    /// renderer memory of a live tab. Tabs of one site share a renderer, so
    /// this is an estimate; the action measures the real change.
    static func estimateMB(count: Int, liveTabs: Int, rendererMB: Int) -> Int {
        guard count > 0, liveTabs > 0, rendererMB > 0 else { return 0 }
        return min(rendererMB * 9 / 10, rendererMB * count / liveTabs)
    }

    /// Tabs that hold a process: not suspended and not unloaded.
    static func loadedCount(_ tabs: [ChromeTab]) -> Int {
        tabs.filter { !$0.discarded && !$0.unloaded }.count
    }

    /// Chrome's memory a few seconds after a suspend. Chrome needs some
    /// seconds to end the processes of discarded tabs: measure every 2 s for
    /// `seconds` and take the lowest value.
    static func settledChromeMB(seconds: Int = 10) -> Int? {
        var low: Int? = nil
        for _ in 0..<max(1, seconds / 2) {
            Thread.sleep(forTimeInterval: 2)
            if let mb = getChromeStats()?.totalMemoryMB { low = min(low ?? mb, mb) }
        }
        return low
    }

    static func idleText(_ idleSec: Int) -> String {
        idleSec % 3600 == 0 ? "\(idleSec / 3600) h" : "\(idleSec / 60) min"
    }
}

// MARK: OneTab import

/// OneTab's "Export URLs" text: one "url | title" line for each tab, and a
/// blank line between groups. OneTab keeps its own store encoded, so the
/// export is the one reliable way in. Group names are not in the export.
enum OneTabImport {
    struct Item: Equatable { let url: String; let title: String }
    struct Group: Equatable {
        var name: String
        var items: [Item]
        /// Set when the source has them (a OneTab backup, a DevPulse Tabs file).
        var id: String? = nil
        var createdAt: Double? = nil
        var color: String? = nil
    }

    /// A OneTab backup (its local backup, unpacked) or a DevPulse Tabs backup
    /// file. Both keep group names, dates and colors. Nil: another format.
    static func parseBackup(_ data: Data) -> [Group]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func item(_ d: [String: Any]) -> Item? {
            (d["url"] as? String).map { Item(url: $0, title: d["title"] as? String ?? "") }
        }
        func date(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        if root["format"] as? String == "devpulse-tabs", let groups = root["groups"] as? [[String: Any]] {
            return groups.map { g in
                Group(name: g["name"] as? String ?? "", items: (g["tabs"] as? [[String: Any]] ?? []).compactMap(item),
                      id: g["id"] as? String, createdAt: date(g["createdAt"]), color: g["color"] as? String)
            }.filter { !$0.items.isEmpty }
        }
        guard let items = root["items"] as? [[String: Any]] else { return nil }
        var tabs: [String: Item] = [:]
        for d in items where d["type"] as? String == "tab" {
            if let id = d["id"] as? String, let i = item(d) { tabs[id] = i }
        }
        // A folder holds groups, not tabs, so it gives no items here.
        return items.filter { $0["type"] as? String == "group" }.map { g in
            Group(name: g["label"] as? String ?? "", items: (g["childIds"] as? [String] ?? []).compactMap { tabs[$0] },
                  id: g["id"] as? String, createdAt: date(g["createDate"]),
                  color: g["groupType"] as? String == "tabGroup" ? (g["color"] as? String ?? "grey") : nil)
        }.filter { !$0.items.isEmpty }.sorted { ($0.createdAt ?? 0) > ($1.createdAt ?? 0) }
    }

    /// Groups ready for the saved list. An id joins the parts of a group that
    /// was split over two requests; a date keeps the order.
    static func forSavedList(_ groups: [Group], fromText: Bool, now: Date = Date()) -> [Group] {
        groups.enumerated().map { i, g in
            var g = g
            if fromText { g.name = "" }  // "Group 1" is a bookmark folder name
            g.id = g.id ?? UUID().uuidString
            g.createdAt = g.createdAt ?? (now.timeIntervalSince1970 * 1000).rounded() - Double(i)
            return g
        }
    }

    static func parse(_ text: String) -> [Group] {
        var groups: [Group] = []
        var current: [Item] = []
        func close() {
            if !current.isEmpty { groups.append(Group(name: "Group \(groups.count + 1)", items: current)) }
            current = []
        }
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { close(); continue }
            let parts = line.components(separatedBy: " | ")
            let url = parts[0].trimmingCharacters(in: .whitespaces)
            guard url.range(of: #"^[a-zA-Z][a-zA-Z0-9+.-]*://\S+$"#, options: .regularExpression) != nil else { continue }
            let title = parts.dropFirst().joined(separator: " | ").trimmingCharacters(in: .whitespaces)
            current.append(Item(url: url, title: title))
        }
        close()
        return groups
    }

    /// Requests of at most `maxBytes` of JSON each: Chrome refuses a message
    /// from the host above 1 MB. A large group is split; its parts go to the
    /// same bookmark folder.
    static func batches(_ groups: [Group], maxBytes: Int = 600_000) -> [[Group]] {
        var out: [[Group]] = []
        var batch: [Group] = []
        var size = 0
        for g in groups {
            var part = g
            part.items = []
            for item in g.items {
                let n = item.url.utf8.count + item.title.utf8.count + 40
                if size + n > maxBytes {
                    if !part.items.isEmpty { batch.append(part) }
                    if !batch.isEmpty { out.append(batch) }
                    batch = []; size = 0
                    part.items = []
                }
                part.items.append(item)
                size += n
            }
            if !part.items.isEmpty { batch.append(part) }
        }
        if !batch.isEmpty { out.append(batch) }
        return out
    }

    static func json(_ groups: [Group]) -> [[String: Any]] {
        groups.map { g in
            var d: [String: Any] = ["name": g.name, "items": g.items.map { ["url": $0.url, "title": $0.title] }]
            if let id = g.id { d["id"] = id }
            if let t = g.createdAt { d["createdAt"] = t }
            if let c = g.color { d["color"] = c }
            return d
        }
    }
}

// MARK: Saved tabs backup

/// Chrome deletes the data of an extension when you remove the extension. So
/// the host writes the saved tabs to a file once a day.
enum SavedTabsBackup {
    static let keep = 7
    static var dir: URL { ChromeExtension.supportDir.appendingPathComponent("saved-tabs") }

    /// The backup files of this profile to delete: all but the newest `keep`.
    static func expired(_ names: [String], profile: String) -> [String] {
        Array(names.filter { $0.hasPrefix("\(profile)-") && $0.hasSuffix(".json") }.sorted(by: >).dropFirst(keep))
    }

    /// The backup file for an "exportGroups" reply.
    static func file(from reply: [String: Any], now: Date = Date()) -> Data? {
        guard let groups = reply["groups"] as? [[String: Any]], !groups.isEmpty else { return nil }
        return try? JSONSerialization.data(withJSONObject: [
            "format": "devpulse-tabs", "date": (now.timeIntervalSince1970 * 1000).rounded(), "groups": groups])
    }

    /// Write one backup a day for each profile. An empty list writes nothing,
    /// so it never pushes out a good backup.
    static func write(_ reply: [String: Any], to dir: URL = dir, now: Date = Date()) {
        guard let profile = reply["profileId"] as? String,
              profile.range(of: #"^[0-9a-zA-Z]+$"#, options: .regularExpression) != nil,
              let data = file(from: reply, now: now) else { return }
        let fm = FileManager.default
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX"); df.dateFormat = "yyyy-MM-dd"
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = dir.appendingPathComponent("\(profile)-\(df.string(from: now)).json")
        guard (try? data.write(to: file, options: .atomic)) != nil else { return }
        chmod(file.path, 0o600)
        for name in expired((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [], profile: profile) {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }
}

// MARK: - Host (started by Chrome)

enum ChromeHost {
    private final class Waiters {
        private let lock = NSLock()
        private var slots: [String: (DispatchSemaphore, [String: Any]?)] = [:]
        func register(_ id: String) -> DispatchSemaphore {
            let sem = DispatchSemaphore(value: 0)
            lock.lock(); slots[id] = (sem, nil); lock.unlock()
            return sem
        }
        func fulfill(_ id: String, _ reply: [String: Any]) {
            lock.lock(); defer { lock.unlock() }
            guard let slot = slots[id] else { return }
            slots[id] = (slot.0, reply)
            slot.0.signal()
        }
        func take(_ id: String) -> [String: Any]? {
            lock.lock(); defer { lock.unlock() }
            return slots.removeValue(forKey: id)?.1
        }
    }

    private static let stdoutLock = NSLock()

    static func run() -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let dir = ChromeExtension.socketDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let path = dir.appendingPathComponent("\(getpid()).sock").path
        unlink(path)
        guard let server = UnixSocket.listen(path: path) else { return 1 }
        chmod(path, 0o600)

        let waiters = Waiters()
        Thread.detachNewThread {
            // Messages from the extension. EOF: Chrome closed the port.
            while let header = readExactly(fd: 0, count: 4), let len = NativeMessage.length(of: header),
                  let body = readExactly(fd: 0, count: len) {
                if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let id = obj["id"] as? String {
                    waiters.fulfill(id, obj)
                }
            }
            unlink(path)
            exit(0)
        }
        Thread.detachNewThread {
            // The first backup waits until Chrome has started.
            sleep(60)
            while true {
                let reply = ask(["cmd": "exportGroups"], waiters: waiters, seconds: 60)
                SavedTabsBackup.write(reply)
                sleep(6 * 3600)
            }
        }
        while true {
            let client = accept(server, nil, nil)
            if client < 0 { if errno == EINTR { continue }; break }
            Thread.detachNewThread { serve(client: client, waiters: waiters) }
        }
        unlink(path)
        return 0
    }

    private static func serve(client: Int32, waiters: Waiters) {
        defer { close(client) }
        UnixSocket.setTimeout(client, seconds: 30)
        guard let line = UnixSocket.readLine(client, max: 4_000_000),
              let req = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        UnixSocket.writeLine(client, ask(req, waiters: waiters, seconds: 25))
    }

    /// Send one request to the extension and wait for its answer.
    private static func ask(_ request: [String: Any], waiters: Waiters, seconds: Double) -> [String: Any] {
        var req = request
        let id = UUID().uuidString
        req["id"] = id
        let sem = waiters.register(id)
        guard let msg = try? NativeMessage.encode(req), msg.count - 4 <= NativeMessage.maxToChrome else {
            _ = waiters.take(id)
            return ["error": "Request too large for Chrome"]
        }
        stdoutLock.lock()
        let ok = writeAll(fd: 1, data: msg)
        stdoutLock.unlock()
        if ok, sem.wait(timeout: .now() + seconds) == .success, let r = waiters.take(id) { return r }
        _ = waiters.take(id)
        return ["error": "Chrome did not answer"]
    }
}

// MARK: - Client (DevPulse app and CLI)

enum ChromeBridge {
    /// Sockets of the hosts that run now, one for each Chrome profile with the
    /// extension. A socket whose host has ended is removed.
    static func hosts() -> [String] {
        let dir = ChromeExtension.socketDir
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return names.filter { $0.hasSuffix(".sock") }.sorted().compactMap { name in
            let path = dir.appendingPathComponent(name).path
            if let pid = Int32(name.dropLast(5)), kill(pid, 0) != 0, errno == ESRCH {
                unlink(path)
                return nil
            }
            return path
        }
    }

    static func request(_ obj: [String: Any], host: String, timeout: Int = 10) -> [String: Any]? {
        guard let fd = UnixSocket.connect(path: host) else { return nil }
        defer { close(fd) }
        UnixSocket.setTimeout(fd, seconds: timeout)
        guard UnixSocket.writeLine(fd, obj), let line = UnixSocket.readLine(fd, max: 64_000_000) else { return nil }
        return try? JSONSerialization.jsonObject(with: line) as? [String: Any]
    }

    /// All tabs of all connected profiles. nil when no host answers: the
    /// extension is not set up, or Chrome does not run.
    static func listTabs(timeout: Int = 3) -> [ChromeTab]? {
        var out: [ChromeTab]? = nil
        for host in hosts() {
            guard let reply = request(["cmd": "list"], host: host, timeout: timeout),
                  let tabs = reply["tabs"] as? [[String: Any]] else { continue }
            out = (out ?? []) + tabs.compactMap { ChromeTab(json: $0, host: host) }
        }
        return out
    }

    /// Discard these tabs. Returns how many Chrome discarded and how many it refused.
    static func discard(_ tabs: [ChromeTab]) -> (done: Int, failed: Int) {
        var done = 0, failed = 0
        for (host, group) in Dictionary(grouping: tabs, by: \.host) {
            let reply = request(["cmd": "discard", "ids": group.map(\.id)], host: host, timeout: 60)
            done += (reply?["done"] as? [Any])?.count ?? 0
            failed += (reply?["failed"] as? [Any])?.count ?? (reply == nil ? group.count : 0)
        }
        return (done, failed)
    }
}

// MARK: - Setup

enum ChromeSetup {
    /// The DevPulse binary Chrome should start: the installed app when there
    /// is one, else this binary.
    static func hostBinary() -> String {
        let installed = "/Applications/DevPulse.app/Contents/MacOS/DevPulse"
        if FileManager.default.isExecutableFile(atPath: installed) { return installed }
        return URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
    }

    /// The extension files in the app bundle.
    static func bundledExtension() -> URL? {
        let binary = URL(fileURLWithPath: hostBinary()).resolvingSymlinksInPath()
        let inBundle = binary.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/ChromeExtension")
        if FileManager.default.fileExists(atPath: inBundle.appendingPathComponent("manifest.json").path) { return inBundle }
        return nil
    }

    static func hostManifest(binary: String) -> [String: Any] {
        ["name": ChromeExtension.hostName,
         "description": "DevPulse: suspend idle tabs",
         "path": binary,
         "type": "stdio",
         "allowed_origins": [ChromeExtension.origin]]
    }

    /// Copy the extension to a fixed folder and register the host with each
    /// installed Chromium browser. Returns the browsers that got the host.
    @discardableResult
    static func install() throws -> [String] {
        let fm = FileManager.default
        guard let source = bundledExtension() else {
            throw NSError(domain: "DevPulse", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "The Chrome extension is not in the app bundle. Install DevPulse.app with build.sh first."])
        }
        try fm.createDirectory(at: ChromeExtension.supportDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: ChromeExtension.extensionDir.path) {
            try fm.removeItem(at: ChromeExtension.extensionDir)
        }
        try fm.copyItem(at: source, to: ChromeExtension.extensionDir)

        let data = try JSONSerialization.data(withJSONObject: hostManifest(binary: hostBinary()),
                                              options: [.prettyPrinted, .sortedKeys])
        let appSupport = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        var done: [String] = []
        for b in ChromeExtension.browsers {
            let root = appSupport.appendingPathComponent(b.folder)
            guard fm.fileExists(atPath: root.path) else { continue }
            let dir = root.appendingPathComponent("NativeMessagingHosts")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: dir.appendingPathComponent("\(ChromeExtension.hostName).json"))
            done.append(b.name)
        }
        return done
    }

    static var isInstalled: Bool {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome/NativeMessagingHosts/\(ChromeExtension.hostName).json")
        return FileManager.default.fileExists(atPath: path.path)
    }
}

// MARK: - Unix socket helpers

enum UnixSocket {
    private static func address(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return addr
    }

    static func listen(path: String) -> Int32? {
        guard var addr = address(path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard ok, Darwin.listen(fd, 16) == 0 else { close(fd); return nil }
        return fd
    }

    static func connect(path: String) -> Int32? {
        guard var addr = address(path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard ok else { close(fd); return nil }
        return fd
    }

    static func setTimeout(_ fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Read up to the first newline (not included), or to EOF.
    static func readLine(_ fd: Int32, max: Int) -> Data? {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while out.count < max {
            let n = read(fd, &buf, buf.count)
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { break }
            if let nl = buf[0..<n].firstIndex(of: 10) {
                out.append(contentsOf: buf[0..<nl])
                return out
            }
            out.append(contentsOf: buf[0..<n])
        }
        return out.isEmpty ? nil : out
    }

    @discardableResult
    static func writeLine(_ fd: Int32, _ obj: [String: Any]) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        data.append(10)
        return writeAll(fd: fd, data: data)
    }
}

func readExactly(fd: Int32, count: Int) -> Data? {
    var out = Data(count: count)
    var got = 0
    while got < count {
        let n = out.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
        if n < 0 { if errno == EINTR { continue }; return nil }
        if n == 0 { return nil }
        got += n
    }
    return out
}

@discardableResult
func writeAll(fd: Int32, data: Data) -> Bool {
    var sent = 0
    while sent < data.count {
        let n = data.withUnsafeBytes { write(fd, $0.baseAddress! + sent, data.count - sent) }
        if n < 0 { if errno == EINTR { continue }; return false }
        sent += n
    }
    return true
}
