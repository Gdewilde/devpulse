import Foundation
import Darwin

// MARK: - Pause / Resume (SIGSTOP / SIGCONT)
//
// Pausing is the non-destructive answer to a runaway job: the process keeps
// its state, stops using CPU at once, and its memory becomes the cheapest to
// compress or page out because nothing touches it. Resume picks up where it
// left off. Killing an 8-hour training run to save the Mac is a bad trade.
//
// What is never paused (`PauseSafety`, unit-tested):
//   - launchd / the kernel, and processes owned by another user (root daemons)
//   - system binaries (/System, /usr/libexec, /usr/sbin, /sbin) and the
//     guardrail's hard-protected names (WindowServer, Finder, Dock…)
//   - DevPulse itself
//   - the user's terminals, editors, multiplexers and interactive shells
//   - an agent CLI itself (claude, codex…): pausing the agent would freeze the
//     conversation, so only its children are paused
//   - anything on the user's guardrail "never touch" list
//
// Paused pids are recorded in ~/Library/Application Support/DevPulse/paused.json
// with each process's start time, so the menu bar app and the CLI share state,
// a refresh still shows "Paused", and a recycled pid is never mistaken for one
// we paused.

struct PauseCandidate {
    let pid: Int32
    let uid: UInt32
    let name: String
    let args: String
    /// Name of the parent process ("" when unknown).
    let parentName: String
}

enum PauseSafety {
    static let systemNames: Set<String> = [
        "DevPulse", "WindowServer", "kernel_task", "launchd", "loginwindow",
        "Finder", "Dock", "SystemUIServer", "ControlCenter", "coreaudiod", "logind",
        "mds", "mds_stores", "mdworker", "cfprefsd", "distnoted", "UserEventAgent",
        "sshd", "sshd-session", "login", "securityd", "trustd", "notifyd",
    ]

    static let systemPathPrefixes = [
        "/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/",
    ]

    /// Terminals, editors, IDEs and multiplexers: the user's own workspace.
    /// Matched against the process name and the outer .app bundle name, so
    /// helpers ("Cursor Helper (Renderer)") are covered too.
    static let workspaceNames: Set<String> = [
        "Terminal", "iTerm2", "iTerm", "Ghostty", "ghostty", "Warp", "stable", "Alacritty",
        "alacritty", "kitty", "WezTerm", "wezterm-gui", "Hyper", "Tabby", "Rio",
        "Code", "Visual Studio Code", "Cursor", "Windsurf", "Xcode", "Zed", "zed",
        "Sublime Text", "IntelliJ IDEA", "PyCharm", "WebStorm", "GoLand", "RustRover",
        "CLion", "Android Studio", "Nova", "BBEdit", "nvim", "vim", "vi", "emacs", "hx",
        "tmux", "tmux: server", "screen", "zellij", "mosh-server",
    ]

    static let shells: Set<String> = ["zsh", "bash", "sh", "fish", "dash", "tcsh", "ksh", "nu"]

    /// Why `c` must not be paused, or nil if it may be.
    static func refusal(
        for c: PauseCandidate,
        selfPid: Int32,
        userUID: UInt32,
        userProtected: [String] = []
    ) -> String? {
        if c.pid <= 1 { return "launchd / kernel" }
        if c.pid == selfPid || c.name == "DevPulse" || c.args.contains("/DevPulse.app/") {
            return "DevPulse itself"
        }
        if c.uid != userUID { return "system process (owned by another user)" }
        if systemNames.contains(c.name) { return "system process" }
        if systemPathPrefixes.contains(where: { c.args.hasPrefix($0) }) { return "system process" }

        if AgentCLI.kind(name: c.name, args: c.args) != nil {
            return "agent CLI itself; pause its jobs instead"
        }

        let bundle = extractAppBundleName(from: c.args)
        if workspaceNames.contains(c.name) || bundle.map({ workspaceNames.contains($0) }) == true {
            return "your terminal / editor"
        }
        if c.name.hasPrefix("-") { return "your login shell" }
        if shells.contains(c.name),
           workspaceNames.contains(c.parentName) || c.parentName == "login" || c.parentName.hasPrefix("-") {
            return "your interactive shell"
        }
        if userProtected.contains(c.name) || bundle.map({ userProtected.contains($0) }) == true {
            return "on your never-touch list"
        }
        return nil
    }

    /// Split a root's tree into what may be stopped and what is refused.
    /// Pure: takes the ps table.
    static func plan(
        roots: [Int32],
        rows: [PSRow],
        selfPid: Int32,
        userUID: UInt32,
        userProtected: [String] = []
    ) -> (allowed: [Int32], refused: [(pid: Int32, name: String, reason: String)]) {
        let byPid = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var allowed: [Int32] = []
        var refused: [(pid: Int32, name: String, reason: String)] = []
        var seen: Set<Int32> = []
        for root in roots {
            for pid in [root] + AgentJobAttribution.descendants(of: root, rows: rows) {
                guard seen.insert(pid).inserted, let r = byPid[pid] else { continue }
                let c = PauseCandidate(
                    pid: pid, uid: r.uid, name: r.name, args: r.args,
                    parentName: byPid[r.ppid]?.name ?? ""
                )
                if let why = refusal(for: c, selfPid: selfPid, userUID: userUID, userProtected: userProtected) {
                    refused.append((pid, r.name, why))
                } else {
                    allowed.append(pid)
                }
            }
        }
        return (allowed, refused)
    }
}

// MARK: - Persisted state

struct PausedEntry: Codable, Equatable {
    let pid: Int32
    let name: String
    /// Process start time (seconds since epoch) — guards against pid reuse.
    let startTime: UInt64
    /// What the user paused (an agent job, an app family) — for display.
    let label: String
    let pausedAt: Date
    /// Id of the guardrail pause. Nil when the user paused it: then only the
    /// user resumes it.
    var guardrailPause: String? = nil
    /// Memory of the whole job when the guardrail paused it.
    var memoryMB: Int? = nil
}

/// Start time and stopped state of a live process, via libproc.
func processStartAndStopped(_ pid: Int32) -> (start: UInt64, stopped: Bool)? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return (info.pbi_start_tvsec, info.pbi_status == UInt32(SSTOP))
}

enum PauseStore {
    /// Tests set this, so that they do not change the real file.
    static var testPath: URL?

    static var path: URL {
        if let testPath { return testPath }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = support.appendingPathComponent("DevPulse")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("paused.json")
    }

    static func load() -> [PausedEntry] {
        guard let data = try? Data(contentsOf: path) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([PausedEntry].self, from: data)) ?? []
    }

    static func save(_ entries: [PausedEntry]) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(entries) else { return }
        try? data.write(to: path, options: .atomic)
    }

    /// Entries whose process is still the same process. Drops exited and
    /// recycled pids; keeps processes resumed by someone else out of "paused".
    static func live() -> [PausedEntry] {
        let all = load()
        let alive = all.filter { e in
            guard let s = processStartAndStopped(e.pid) else { return false }
            return s.start == e.startTime
        }
        if alive.count != all.count { save(alive) }
        return alive
    }
}

// MARK: - Controller (sends signals)

struct PauseResult {
    var stopped: [(pid: Int32, name: String)] = []
    var refused: [(pid: Int32, name: String, reason: String)] = []
}

enum PauseController {
    /// paused.json is read, changed and written back: one change at a time.
    private static let lock = NSRecursiveLock()

    /// The entries after a pause of `new`. A process that the user paused
    /// stays the user's, also when the guardrail pauses its parent.
    static func merge(_ old: [PausedEntry], stillStopped: Set<Int32>, adding new: [PausedEntry]) -> [PausedEntry] {
        var out = old
        for n in new {
            if n.guardrailPause != nil, stillStopped.contains(n.pid),
               out.contains(where: { $0.pid == n.pid && $0.guardrailPause == nil }) { continue }
            out.removeAll { $0.pid == n.pid }
            out.append(n)
        }
        return out
    }

    /// Resume one guardrail pause: exactly the processes it stopped, children
    /// first. Not their other children, which the user may have paused.
    static func resume(guardrailPause id: String) -> [(pid: Int32, name: String)] {
        lock.lock(); defer { lock.unlock() }
        let live = PauseStore.live()
        var resumed: [(pid: Int32, name: String)] = []
        for e in live.reversed() where e.guardrailPause == id {
            guard processStartAndStopped(e.pid)?.stopped == true, kill(e.pid, SIGCONT) == 0 else { continue }
            resumed.append((e.pid, e.name))
        }
        PauseStore.save(live.filter { $0.guardrailPause != id })
        return resumed
    }

    /// Guardrail pauses with at least one process that is still stopped.
    static func guardrailPauses() -> [GuardrailPause] {
        lock.lock(); defer { lock.unlock() }
        return GuardrailPause.groups(PauseStore.live().filter {
            $0.guardrailPause != nil && processStartAndStopped($0.pid)?.stopped == true
        })
    }

    /// SIGSTOP `roots` and their descendants, skipping anything `PauseSafety`
    /// refuses. Parents are stopped before children so a supervisor can't
    /// react by respawning workers.
    @discardableResult
    static func pause(roots: [Int32], label: String, rows: [PSRow]? = nil, guardrailMB: Int? = nil) -> PauseResult {
        lock.lock(); defer { lock.unlock() }
        let rows = rows ?? readPSTable()
        let byPid = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let plan = PauseSafety.plan(
            roots: roots, rows: rows, selfPid: getpid(), userUID: getuid(),
            userProtected: Preferences.shared.guardrailProtectedApps
        )
        var result = PauseResult(refused: plan.refused)
        let old = PauseStore.live()
        let stillStopped = Set(old.map(\.pid).filter { processStartAndStopped($0)?.stopped == true })
        let id = guardrailMB == nil ? nil : UUID().uuidString
        var new: [PausedEntry] = []
        for pid in plan.allowed {
            guard let start = processStartAndStopped(pid)?.start, kill(pid, SIGSTOP) == 0 else { continue }
            let name = byPid[pid]?.name ?? "pid \(pid)"
            result.stopped.append((pid, name))
            new.append(PausedEntry(pid: pid, name: name, startTime: start, label: label, pausedAt: Date(),
                                   guardrailPause: id, memoryMB: guardrailMB))
        }
        PauseStore.save(merge(old, stillStopped: stillStopped, adding: new))
        return result
    }

    /// SIGCONT `roots` and their descendants (children first, then parents).
    /// Resumes only processes that are stopped; a no-op on running ones.
    @discardableResult
    static func resume(roots: [Int32], rows: [PSRow]? = nil) -> [(pid: Int32, name: String)] {
        lock.lock(); defer { lock.unlock() }
        let rows = rows ?? readPSTable()
        let byPid = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var order: [Int32] = []
        var seen: Set<Int32> = []
        for root in roots {
            for pid in [root] + AgentJobAttribution.descendants(of: root, rows: rows) where seen.insert(pid).inserted {
                order.append(pid)
            }
        }
        var resumed: [(pid: Int32, name: String)] = []
        for pid in order.reversed() {
            guard let s = processStartAndStopped(pid), s.stopped, kill(pid, SIGCONT) == 0 else { continue }
            resumed.append((pid, byPid[pid]?.name ?? "pid \(pid)"))
        }
        let resumedSet = Set(resumed.map(\.pid))
        PauseStore.save(PauseStore.live().filter { !resumedSet.contains($0.pid) && !seen.contains($0.pid) })
        return resumed
    }

    /// Resume everything DevPulse paused.
    @discardableResult
    static func resumeAll() -> [(pid: Int32, name: String)] {
        let pids = PauseStore.live().map(\.pid)
        guard !pids.isEmpty else { return [] }
        return resume(roots: pids)
    }

    /// Pids DevPulse paused that are still stopped — what the UI marks "Paused".
    static func pausedPids() -> Set<Int32> {
        lock.lock(); defer { lock.unlock() }
        return Set(PauseStore.live().filter { processStartAndStopped($0.pid)?.stopped == true }.map(\.pid))
    }
}
