import AppKit
import Foundation

// MARK: - Where an agent session runs, and a way to show it
//
// Orca runs agents in its own terminals. `orca terminal list --json` gives
// each terminal's worktree, tab title and last output time, but no PID. An
// agent works in its worktree, so DevPulse matches a session to an Orca
// terminal by its folder, when exactly one terminal has that folder.
// `orca terminal switch --terminal <handle>` then shows that terminal.
// In Ghostty (1.3 and later), AppleScript lists each terminal with its
// title and folder and can focus one. Claude Code puts its session name in
// the title, so DevPulse matches by name, and by folder when two titles are
// the same. Elsewhere (Terminal, iTerm, VS Code…) DevPulse brings forward
// the app that started the session.

struct OrcaTerminal: Equatable {
    let handle: String
    let worktreePath: String
    let title: String
    let lastOutputAt: Date?
}

enum OrcaRules {
    /// Parse `orca terminal list --json`.
    static func parseTerminals(_ data: Data) -> [OrcaTerminal] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let list = result["terminals"] as? [[String: Any]] else { return [] }
        return list.compactMap { t in
            guard let h = t["handle"] as? String, let p = t["worktreePath"] as? String,
                  (t["orphaned"] as? Bool) != true else { return nil }
            let last = (t["lastOutputAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
            return OrcaTerminal(handle: h, worktreePath: p, title: cleanTitle(t["title"] as? String ?? ""), lastOutputAt: last)
        }
    }

    /// The terminals for a cleanup. Nil when the answer is an error, not JSON,
    /// or cut short: then the open terminals are unknown.
    static func parseAllTerminals(_ data: Data) -> [OrcaTerminal]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["ok"] as? Bool != false,
              let result = root["result"] as? [String: Any], result["terminals"] is [[String: Any]],
              result["truncated"] as? Bool != true else { return nil }
        return parseTerminals(data)
    }

    /// Orca puts a spinner (braille signs, ✳) before the title of a working
    /// agent. Drop it, so the title stays the same while it works.
    static func cleanTitle(_ t: String) -> String {
        String(t.drop { c in
            c.unicodeScalars.allSatisfy { (0x2800...0x28FF).contains($0.value) || $0 == "✳" || $0 == "·" || $0 == "*" }
                || c.isWhitespace
        })
    }

    /// The one terminal whose worktree is `cwd` or holds it. Nil when none or
    /// more than one: a wrong link is worse than none.
    static func match(cwd: String, in terminals: [OrcaTerminal]) -> OrcaTerminal? {
        let hits = terminals.filter { cwd == $0.worktreePath || cwd.hasPrefix($0.worktreePath + "/") }
        // The deepest worktree wins (a worktree inside another's folder).
        let deepest = hits.map(\.worktreePath.count).max()
        let best = hits.filter { $0.worktreePath.count == deepest }
        return best.count == 1 ? best[0] : nil
    }

    /// A handle Orca issued: letters, digits, `_` and `-` only, so it is
    /// safe as one argument.
    static func validHandle(_ h: String) -> Bool {
        !h.isEmpty && h.count < 200 && h.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }
}

struct GhosttyTerminal: Equatable {
    let id: String
    let cwd: String
    let title: String
}

enum GhosttyRules {
    static let bundleID = "com.mitchellh.ghostty"

    /// Lists every terminal as "id<TAB>folder<TAB>title" lines.
    static let listScript = """
    tell application "Ghostty"
    set out to ""
    repeat with t in terminals
    set out to out & (id of t) & tab & (working directory of t) & tab & (name of t) & linefeed
    end repeat
    return out
    end tell
    """

    static func parse(_ out: String) -> [GhosttyTerminal] {
        out.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard f.count == 3, validID(f[0]) else { return nil }
            return GhosttyTerminal(id: f[0], cwd: f[1], title: f[2])
        }
    }

    /// Claude Code puts a status sign before the session name in the title:
    /// ✳ when idle, ◐ ◓ ◑ ◒ or braille signs while it works.
    static func cleanTitle(_ t: String) -> String {
        String(t.drop { c in
            c.isWhitespace || c.unicodeScalars.allSatisfy {
                (0x2800...0x28FF).contains($0.value) || (0x25D0...0x25D3).contains($0.value) || "✳·*".unicodeScalars.contains($0)
            }
        })
    }

    /// The one terminal of the session: its title is the session name; when
    /// several have that title, the one in the session folder. Nil when none
    /// or still more than one: a wrong tab is worse than none.
    static func match(name: String, cwd: String?, in terminals: [GhosttyTerminal]) -> GhosttyTerminal? {
        let want = cleanTitle(name)
        guard !want.isEmpty else { return nil }
        var hits = terminals.filter { cleanTitle($0.title) == want }
        if hits.count > 1, let cwd {
            let norm = { (p: String) in (p.hasSuffix("/") ? String(p.dropLast()) : p).lowercased() }
            hits = hits.filter { norm($0.cwd) == norm(cwd) }
        }
        return hits.count == 1 ? hits[0] : nil
    }

    /// Ghostty's terminal IDs are UUIDs. Only these go into a script.
    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isHexDigit || $0 == "-" }
    }
}

enum SessionLink {
    /// Ghostty's terminals. Read only when a session is shown, so macOS asks
    /// for the Automation permission at a click, not at a random refresh.
    static func ghosttyTerminals() -> [GhosttyTerminal] {
        GhosttyRules.parse(runToolLimited("/usr/bin/osascript", ["-e", GhosttyRules.listScript], seconds: 5))
    }

    static let orcaPaths = ["/usr/local/bin/orca", "/opt/homebrew/bin/orca", NSHomeDirectory() + "/.local/bin/orca"]

    private static let lock = NSLock()
    private static var cache: (at: Date, list: [OrcaTerminal])?

    /// Orca's live terminals, at most 30 s old. Empty when Orca does not run.
    static func orcaTerminals(now: Date = Date()) -> [OrcaTerminal] {
        lock.lock()
        if let c = cache, now.timeIntervalSince(c.at) < 30 { lock.unlock(); return c.list }
        lock.unlock()
        var list: [OrcaTerminal] = []
        if NSRunningApplication.runningApplications(withBundleIdentifier: "com.stablyai.orca").isEmpty == false
            || !runTool("/usr/bin/pgrep", ["-x", "Orca"]).isEmpty,
           let orca = orcaPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            list = OrcaRules.parseTerminals(Data(runToolLimited(orca, ["terminal", "list", "--json"], seconds: 5).utf8))
        }
        lock.lock(); cache = (now, list); lock.unlock()
        return list
    }

    /// Orca's terminals for a cleanup, read now (no cache). Nil when Orca does
    /// not answer in 10 s or answers with an error.
    static func orcaTerminalsForCleanup() -> [OrcaTerminal]? {
        guard let orca = orcaPath() else { return nil }
        return OrcaRules.parseAllTerminals(Data(runToolLimited(orca, ["terminal", "list", "--json"], seconds: 10).utf8))
    }

    /// Show the session: its Orca terminal, or the app that started it.
    /// Returns what it did, for the log and the CLI.
    @discardableResult
    static func show(_ s: PressurePlanner.AgentSessionUsage) -> String {
        if let h = s.orcaHandle, OrcaRules.validHandle(h),
           let orca = orcaPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            _ = runToolLimited(orca, ["terminal", "switch", "--terminal", h], seconds: 5)
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.stablyai.orca").first {
                app.activate()
            } else {
                _ = runToolLimited("/usr/bin/open", ["-a", "Orca"], seconds: 5)
            }
            return "Orca terminal \(s.orcaTitle ?? h)"
        }
        if let app = hostApp(of: s.pid) {
            if app.bundleIdentifier == GhosttyRules.bundleID, let name = s.name,
               let t = GhosttyRules.match(name: name, cwd: s.cwd, in: ghosttyTerminals()) {
                _ = runToolLimited("/usr/bin/osascript",
                                   ["-e", "tell application \"Ghostty\" to focus (terminal id \"\(t.id)\")"], seconds: 5)
                app.activate()
                return "Ghostty tab \(GhosttyRules.cleanTitle(t.title))"
            }
            app.activate()
            return app.localizedName ?? "its app"
        }
        return "nothing: no app found for PID \(s.pid)"
    }

    /// The first GUI app above `pid` in the process tree.
    static func hostApp(of pid: Int32) -> NSRunningApplication? {
        let rows = readPSTable()
        let byPid = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var cur = byPid[pid]?.ppid ?? 0
        var hops = 0
        while cur > 1, hops < 64 {
            if let app = NSRunningApplication(processIdentifier: cur), app.activationPolicy == .regular { return app }
            cur = byPid[cur]?.ppid ?? 0
            hops += 1
        }
        return nil
    }

    /// Run a tool; stop it after `seconds`. Returns stdout.
    static func runToolLimited(_ path: String, _ args: [String], seconds: Double) -> String {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        killAfter(p, seconds: seconds)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Orca worktrees

struct OrcaWorktree: Equatable {
    /// The full id ("<repo>::<path>"); `orca worktree rm --worktree id:<id>`.
    let id: String
    let path: String
    let name: String
    let lastActivity: Date?
    let archived: Bool
    let pinned: Bool
    let main: Bool
}

extension OrcaRules {
    static let idleDays = 14

    static func parseWorktrees(_ data: Data) -> [OrcaWorktree] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let list = result["worktrees"] as? [[String: Any]] else { return [] }
        return list.compactMap { w in
            guard let id = w["id"] as? String, let path = w["path"] as? String else { return nil }
            return OrcaWorktree(id: id, path: path, name: w["displayName"] as? String ?? (path as NSString).lastPathComponent,
                                lastActivity: (w["lastActivityAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) },
                                archived: w["isArchived"] as? Bool ?? false, pinned: w["isPinned"] as? Bool ?? false,
                                main: w["isMainWorktree"] as? Bool ?? false)
        }
    }

    /// Worktrees Orca made that can go: not the main checkout, not pinned,
    /// no live terminal, no process working in it, and archived or idle for
    /// `idleDays`. Only folders under `root` (Orca's own workspaces). None when
    /// the terminals or the working folders are unknown (nil).
    static func idleWorktrees(_ all: [OrcaWorktree], terminals: [OrcaTerminal]?, workingFolders: [String]?,
                              root: String, now: Date, idleDays: Int = idleDays) -> [OrcaWorktree] {
        guard let terminals, let workingFolders else { return [] }
        return all.filter { w in
            guard !w.main, !w.pinned, w.path.hasPrefix(root + "/") else { return false }
            if terminals.contains(where: { $0.worktreePath == w.path || $0.worktreePath.hasPrefix(w.path + "/") }) { return false }
            if workingFolders.contains(where: { $0 == w.path || $0.hasPrefix(w.path + "/") }) { return false }
            if w.archived { return true }
            guard let last = w.lastActivity else { return false }
            return now.timeIntervalSince(last) > Double(idleDays) * 86400
        }
    }
}

extension SessionLink {
    static func orcaPath() -> String? { orcaPaths.first { FileManager.default.isExecutableFile(atPath: $0) } }

    /// Orca's worktrees. Empty when Orca does not answer in 10 s.
    static func orcaWorktrees() -> [OrcaWorktree] {
        guard let orca = orcaPath() else { return [] }
        return OrcaRules.parseWorktrees(Data(runToolLimited(orca, ["worktree", "list", "--json"], seconds: 10).utf8))
    }

    /// Remove with Orca's own command. Without --force Orca refuses a
    /// worktree with uncommitted work; the branch stays.
    static func removeOrcaWorktree(_ w: OrcaWorktree) -> (ok: Bool, output: String) {
        guard let orca = orcaPath() else { return (false, "orca not found") }
        let out = runToolLimited(orca, ["worktree", "rm", "--worktree", "id:" + w.id, "--json"], seconds: 120)
        let ok = (try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any])?["ok"] as? Bool ?? false
        appendGuardrailLog("Orca worktree rm \(w.path): \(ok ? "removed" : "refused: " + out.prefix(200))")
        return (ok, out)
    }
}
