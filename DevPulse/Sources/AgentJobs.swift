import Foundation
import Darwin

// MARK: - Agent Jobs
//
// Coding agents (Claude Code, Codex, Gemini CLI, aider…) start background work
// through their shell tool: a COLMAP reconstruction, a scene trainer, an
// ffmpeg encode, a test matrix. When that work runs away the Mac crawls, and
// the process list shows "Python 712%" with no hint of which session started
// it. This file attributes heavy processes to the agent session that spawned
// them.
//
// Attribution, most to least certain:
//   1. Ancestry  — walk the parent-pid chain (python → node → zsh → claude).
//                  Exact.
//   2. Folder    — the job was nohup'd / disowned and reparented to launchd,
//                  so the chain is broken. If its working directory is inside
//                  a live session's working directory, it is attributed to
//                  that session and marked as matched by folder (a guess, said
//                  so in the UI).
//   3. Detached  — reparented to launchd, no session folder matches. Whether
//                  an agent started it is unknowable after the fact, so it is
//                  listed as "detached, parent unknown" rather than blamed on
//                  anyone. Only the user's own non-app processes qualify.
//
// The attribution itself is pure (`AgentJobAttribution.attribute`) and runs on
// a parsed `ps` table, so it is unit-tested with fake tables.

/// One row of `ps -Ao pid=,ppid=,uid=,pcpu=,rss=,etime=,stat=,args=`.
struct PSRow: Equatable {
    let pid: Int32
    let ppid: Int32
    let uid: UInt32
    let cpuPercent: Double
    /// `readPSTable` puts the footprint here when it can read it, RSS if not.
    var rssKB: Int
    let elapsedSec: Int
    let stat: String
    let args: String

    /// Executable basename. Handles `.app/Contents/MacOS/<name with spaces>`.
    var name: String { processName(fromArgs: args) }
    var rssMB: Int { rssKB / 1024 }
    /// `T` in the state column: stopped by SIGSTOP (ours or anyone's).
    var isStopped: Bool { stat.hasPrefix("T") }
}

/// Executable basename from a full `args` string.
func processName(fromArgs args: String) -> String {
    if let r = args.range(of: ".app/Contents/MacOS/") {
        let rest = args[r.upperBound...]
        // Bundle executables may contain spaces ("Google Chrome Helper (Renderer)");
        // stop at the first flag or absolute-path argument.
        var end = rest.endIndex
        for sep in [" -", " /"] {
            if let s = rest.range(of: sep), s.lowerBound < end { end = s.lowerBound }
        }
        return String(rest[..<end])
    }
    let first = args.split(separator: " ", maxSplits: 1).first.map(String.init) ?? args
    return (first as NSString).lastPathComponent
}

/// Parse `ps` elapsed time: `[[dd-]hh:]mm:ss`.
func parseElapsed(_ s: String) -> Int {
    var days = 0
    var clock = Substring(s)
    if let dash = s.firstIndex(of: "-") {
        days = Int(s[..<dash]) ?? 0
        clock = s[s.index(after: dash)...]
    }
    let parts = clock.split(separator: ":").map { Int($0) ?? 0 }
    var secs = 0
    for p in parts { secs = secs * 60 + p }
    return days * 86_400 + secs
}

/// Parse the output of `ps -Ao pid=,ppid=,uid=,pcpu=,rss=,etime=,stat=,args=`.
func parsePSTable(_ output: String) -> [PSRow] {
    var rows: [PSRow] = []
    for line in output.split(separator: "\n") {
        let parts = line.split(separator: " ", maxSplits: 7, omittingEmptySubsequences: true)
        guard parts.count == 8,
              let pid = Int32(parts[0]),
              let ppid = Int32(parts[1]),
              let uid = UInt32(parts[2]),
              let cpu = Double(parts[3]),
              let rss = Int(parts[4]) else { continue }
        rows.append(PSRow(
            pid: pid, ppid: ppid, uid: uid, cpuPercent: cpu, rssKB: rss,
            elapsedSec: parseElapsed(String(parts[5])), stat: String(parts[6]),
            args: parts[7].trimmingCharacters(in: .whitespaces)
        ))
    }
    return rows
}

// MARK: - Agent CLI detection

enum AgentCLI {
    /// Executable names of agent CLIs. Lowercase on purpose: "Claude" (capital)
    /// is the desktop app, "claude" is Claude Code.
    static let names: Set<String> = [
        "claude", "codex", "gemini", "aider", "goose", "opencode", "amp",
        "cursor-agent", "qwen", "crush", "droid", "copilot",
    ]
    private static let launchers: Set<String> = ["node", "bun", "deno", "python", "python3"]

    /// The agent kind ("claude", "codex"…) if this process is an agent CLI.
    /// Catches `node /opt/homebrew/bin/codex` style launches too.
    static func kind(name: String, args: String) -> String? {
        if names.contains(name) { return name }
        guard launchers.contains(name) else { return nil }
        let tokens = args.split(separator: " ")
        guard tokens.count >= 2 else { return nil }
        let script = (String(tokens[1]) as NSString).lastPathComponent
        let bare = script.replacingOccurrences(of: ".js", with: "")
            .replacingOccurrences(of: ".mjs", with: "")
        return names.contains(bare) ? bare : nil
    }
}

// MARK: - Model

enum JobAttribution: String {
    case descendant  // parent chain reaches the agent
    case folder      // reparented to launchd; cwd inside the session's cwd
    case detached    // reparented to launchd; parent unknowable
}

struct AgentJob: Identifiable, Equatable {
    var id: Int32 { pid }
    let pid: Int32
    let name: String
    /// Readable label: "python scene-sfm.py", "brush_app", "ffmpeg".
    let label: String
    let cpuPercent: Double
    let rssMB: Int
    let elapsedSec: Int
    let attribution: JobAttribution
    /// The job plus everything under it: what Pause stops.
    let treePids: [Int32]
    let isStopped: Bool

    var elapsedFormatted: String { formatElapsed(elapsedSec) }
    var rssFormatted: String {
        rssMB >= 1024 ? String(format: "%.1f GB", Double(rssMB) / 1024) : "\(rssMB) MB"
    }
}

struct AgentSession: Identifiable, Equatable {
    var id: Int32 { pid }
    let pid: Int32
    let kind: String
    let cwd: String?
    let label: String
    var jobs: [AgentJob]
}

struct AgentJobsReport: Equatable {
    /// Sessions that have at least one heavy job, heaviest first.
    var sessions: [AgentSession]
    /// All live agent sessions (for "N sessions, none busy").
    var sessionCount: Int
    /// Heavy jobs reparented to launchd whose parent is unknowable.
    var detached: [AgentJob]

    static let empty = AgentJobsReport(sessions: [], sessionCount: 0, detached: [])

    var allJobs: [AgentJob] { sessions.flatMap(\.jobs) + detached }
    var isEmpty: Bool { sessions.isEmpty && detached.isEmpty }
}

func formatElapsed(_ secs: Int) -> String {
    if secs >= 86_400 { return "\(secs / 86_400)d \((secs % 86_400) / 3600)h" }
    if secs >= 3600 { return "\(secs / 3600)h \((secs % 3600) / 60)m" }
    if secs >= 60 { return "\(secs / 60)m" }
    return "\(secs)s"
}

// MARK: - Attribution (pure)

enum AgentJobAttribution {
    struct Thresholds {
        var cpuPercent: Double = 50
        var rssMB: Int = 1024
    }

    private static let interpreters: Set<String> = [
        "python", "python3", "Python", "node", "bun", "deno", "ruby", "perl", "java",
    ]
    /// Roots of the user's own interactive work: a heavy job under these is
    /// the user's, not a detached agent job.
    private static let userSessionHosts: Set<String> = [
        "tmux", "tmux: server", "screen", "zellij", "sshd", "sshd-session", "login", "mosh-server",
    ]
    private static let shells: Set<String> = ["zsh", "bash", "sh", "fish", "dash", "-zsh", "-bash"]

    static func isHeavy(_ row: PSRow, _ t: Thresholds) -> Bool {
        row.cpuPercent >= t.cpuPercent || row.rssMB >= t.rssMB
    }

    /// "python scene-sfm.py" for interpreters, the executable name otherwise.
    static func label(for row: PSRow) -> String {
        let name = row.name
        let base = name.lowercased().hasPrefix("python") ? "python" : name
        guard interpreters.contains(name) || base == "python" else { return name }
        let tokens = row.args.split(separator: " ").dropFirst()
        if let script = tokens.first(where: { !$0.hasPrefix("-") }) {
            return "\(base) \((String(script) as NSString).lastPathComponent)"
        }
        return base
    }

    /// Whether `path` is `root` or inside it.
    static func isInside(_ path: String, _ root: String) -> Bool {
        guard root != "/" else { return false }
        return path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// Everything below `root` in the process tree (excluding `root`).
    static func descendants(of root: Int32, rows: [PSRow]) -> [Int32] {
        var children: [Int32: [Int32]] = [:]
        for r in rows { children[r.ppid, default: []].append(r.pid) }
        var out: [Int32] = []
        var queue = children[root] ?? []
        var seen: Set<Int32> = [root]
        while !queue.isEmpty {
            let p = queue.removeFirst()
            guard seen.insert(p).inserted else { continue }
            out.append(p)
            queue.append(contentsOf: children[p] ?? [])
        }
        return out
    }

    /// Attribute heavy processes to agent sessions.
    ///
    /// - Parameters:
    ///   - rows: parsed `ps` table.
    ///   - cwds: working directories by pid. Needed for agent sessions and for
    ///     reparented heavy processes; missing entries just disable the folder
    ///     match for that pid.
    ///   - userUID: only this user's processes can be detached jobs.
    ///   - selfPid: DevPulse's own pid, never listed.
    static func attribute(
        rows: [PSRow],
        cwds: [Int32: String],
        userUID: UInt32,
        selfPid: Int32,
        thresholds: Thresholds = Thresholds()
    ) -> AgentJobsReport {
        let byPid = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })

        var agentKinds: [Int32: String] = [:]
        for r in rows {
            if let k = AgentCLI.kind(name: r.name, args: r.args) { agentKinds[r.pid] = k }
        }

        var sessions: [Int32: AgentSession] = [:]
        for (pid, kind) in agentKinds {
            let row = byPid[pid]!
            let cwd = cwds[pid]
            var label = kind
            if let cwd {
                label += " · " + (cwd as NSString).lastPathComponent
            } else if let s = claudeSessionLabel(name: row.name, args: row.args) {
                label += " · " + s
            } else {
                label += " · pid \(pid)"
            }
            sessions[pid] = AgentSession(pid: pid, kind: kind, cwd: cwd, label: label, jobs: [])
        }

        var detached: [AgentJob] = []

        for r in rows where isHeavy(r, thresholds) {
            guard r.pid != selfPid, r.pid > 1, agentKinds[r.pid] == nil else { continue }

            // 1. Ancestry. Also remember the topmost ancestor below launchd:
            //    the root of a reparented tree, whose cwd we may match.
            var current = r.ppid
            var topBelowLaunchd = r.pid
            var owner: Int32? = nil
            var hops = 0
            while current > 1, hops < 64, let parent = byPid[current] {
                if agentKinds[current] != nil { owner = current; break }
                topBelowLaunchd = current
                current = parent.ppid
                hops += 1
            }

            var attribution = JobAttribution.descendant
            if owner == nil {
                // Only trees that end at launchd are "reparented". A chain that
                // ends at a live non-agent process (Terminal, Chrome) is not an
                // agent job.
                guard current == 1 || byPid[current] == nil else { continue }
                let root = byPid[topBelowLaunchd] ?? r
                guard r.uid == userUID, !isAppOrSystem(r), !isAppOrSystem(root),
                      !userSessionHosts.contains(root.name) else { continue }

                // 2. Folder match: the job's cwd (or its detached root's) inside
                //    a session's cwd. Deepest session cwd wins.
                let jobCwd = cwds[r.pid] ?? cwds[topBelowLaunchd]
                if let jobCwd {
                    let match = sessions.values
                        .filter { s in s.cwd.map { isInside(jobCwd, $0) } ?? false }
                        .max { ($0.cwd?.count ?? 0, $1.pid) < ($1.cwd?.count ?? 0, $0.pid) }
                    if let match { owner = match.pid; attribution = .folder }
                }
                if owner == nil { attribution = .detached }
            }

            // Shells are plumbing, not jobs (a shell is never the heavy one).
            if shells.contains(r.name) { continue }

            let job = AgentJob(
                pid: r.pid,
                name: r.name,
                label: label(for: r),
                cpuPercent: r.cpuPercent,
                rssMB: r.rssMB,
                elapsedSec: r.elapsedSec,
                attribution: attribution,
                treePids: [r.pid] + descendants(of: r.pid, rows: rows),
                isStopped: r.isStopped
            )
            if let owner {
                sessions[owner]?.jobs.append(job)
            } else {
                detached.append(job)
            }
        }

        func weight(_ j: AgentJob) -> Double { j.cpuPercent * 10 + Double(j.rssMB) }
        var busy = sessions.values.filter { !$0.jobs.isEmpty }.map { s -> AgentSession in
            var s = s
            s.jobs.sort { weight($0) > weight($1) }
            return s
        }
        busy.sort { a, b in
            a.jobs.reduce(0) { $0 + weight($1) } > b.jobs.reduce(0) { $0 + weight($1) }
        }
        detached.sort { weight($0) > weight($1) }
        return AgentJobsReport(sessions: busy, sessionCount: sessions.count, detached: detached)
    }

    /// GUI apps, system daemons: never "detached agent jobs".
    static func isAppOrSystem(_ r: PSRow) -> Bool {
        let a = r.args
        if a.contains("/Applications/") || a.hasPrefix("/System/") || a.hasPrefix("/usr/libexec/")
            || a.hasPrefix("/usr/sbin/") || a.hasPrefix("/sbin/") || a.hasPrefix("/Library/Apple/") {
            return true
        }
        return a.range(of: #"/(Apps|Applications)/[^/]+\.app/"#, options: .regularExpression) != nil
    }
}

// MARK: - Live system

/// Working directory of a process via libproc (no subprocess, same-user only).
func processCwd(_ pid: Int32) -> String? {
    var vpi = proc_vnodepathinfo()
    let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vpi, size) == size else { return nil }
    let path = withUnsafePointer(to: &vpi.pvi_cdir.vip_path) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
    }
    return path.isEmpty ? nil : path
}

/// Run `ps` once for the full table used by agent jobs and pause.
func readPSTable() -> [PSRow] {
    let pipe = Pipe()
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/ps")
    proc.arguments = ["-Ao", "pid=,ppid=,uid=,pcpu=,rss=,etime=,stat=,args="]
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    do { try proc.run() } catch { return [] }
    killAfter(proc, seconds: 15)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    return parsePSTable(String(data: data, encoding: .utf8) ?? "").map { r in
        var r = r
        r.rssKB = processMemoryKB(r.pid, rssKB: r.rssKB)
        return r
    }
}

/// Each agent CLI session of this user, with its process tree, memory, CPU
/// and idle time. An agent CLI started by another one is part of the outer
/// session. Idle time comes from the newest Claude Code transcript in the
/// session's folder; for other kinds it is unknown, so they count as busy.
func getAgentSessionUsage(rows: [PSRow]? = nil, now: Date = Date()) -> [PressurePlanner.AgentSessionUsage] {
    let rows = rows ?? readPSTable()
    let uid = getuid()
    let byPid = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
    func kind(_ r: PSRow) -> String? { AgentCLI.kind(name: r.name, args: r.args) }
    func hasAgentAncestor(_ r: PSRow) -> Bool {
        var cur = r.ppid
        var hops = 0
        while cur > 1, hops < 64, let p = byPid[cur] {
            if kind(p) != nil { return true }
            cur = p.ppid
            hops += 1
        }
        return false
    }
    // Read Orca's terminals only when an agent runs (it starts a process).
    var orca: [OrcaTerminal]?
    return rows.compactMap { r -> PressurePlanner.AgentSessionUsage? in
        guard r.uid == uid, r.pid != getpid(), let k = kind(r), !hasAgentAncestor(r) else { return nil }
        let tree = [r.pid] + AgentJobAttribution.descendants(of: r.pid, rows: rows)
        let treeRows = tree.compactMap { byPid[$0] }
        let cwd = processCwd(r.pid)
        let folder = cwd.map { ($0 as NSString).lastPathComponent } ?? "unknown folder"
        let label = claudeSessionLabel(name: r.name, args: r.args).map { "\(folder), \($0)" } ?? folder
        var idle: Int?
        let record = k == "claude" ? readClaudeSessionRecord(pid: r.pid) : nil
        if let record {
            // Claude Code's own status is exact for this one session.
            idle = record.status == "idle" ? max(0, Int(now.timeIntervalSince(record.statusSince))) : 0
        } else if k == "claude", let cwd, let last = newestClaudeTranscript(cwd: cwd) {
            idle = max(0, Int(now.timeIntervalSince(last)))
        }
        if orca == nil { orca = SessionLink.orcaTerminals(now: now) }
        let term = cwd.flatMap { OrcaRules.match(cwd: $0, in: orca ?? []) }
        // No status of its own: the terminal's last output is the better
        // idle time (a session in Orca prints while it works).
        if record == nil, let last = term?.lastOutputAt {
            let orcaIdle = max(0, Int(now.timeIntervalSince(last)))
            idle = idle.map { min($0, orcaIdle) } ?? orcaIdle
        }
        return .init(pid: r.pid, kind: k, label: label, pids: tree,
                     memoryMB: treeRows.reduce(0) { $0 + $1.rssMB },
                     cpuPercent: treeRows.reduce(0) { $0 + $1.cpuPercent },
                     idleSec: idle, name: record?.name ?? term.flatMap { $0.title.isEmpty ? nil : $0.title },
                     status: record?.status, orcaHandle: term?.handle, orcaTitle: term?.title, cwd: cwd)
    }
}

/// What Claude Code records about one running session.
struct ClaudeSessionRecord: Equatable {
    let name: String?
    /// "busy", "idle", "shell" (runs a command), "waiting"…
    let status: String
    let statusSince: Date
}

/// Claude Code (2.1 and later) keeps ~/.claude/sessions/<pid>.json for each
/// running session, with its name and a live status. nil when there is none.
func readClaudeSessionRecord(pid: Int32, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> ClaudeSessionRecord? {
    let url = home.appendingPathComponent(".claude/sessions/\(pid).json")
    guard let data = try? Data(contentsOf: url) else { return nil }
    return parseClaudeSessionRecord(data, pid: pid)
}

func parseClaudeSessionRecord(_ data: Data, pid: Int32) -> ClaudeSessionRecord? {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          (obj["pid"] as? NSNumber)?.int32Value == pid,
          let status = obj["status"] as? String,
          let ms = (obj["statusUpdatedAt"] as? NSNumber)?.doubleValue else { return nil }
    let name = (obj["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    return ClaudeSessionRecord(name: name, status: status, statusSince: Date(timeIntervalSince1970: ms / 1000))
}

/// When a Claude Code session in `cwd` last wrote a transcript. Used only
/// when Claude Code keeps no session record (versions before 2.1). Claude Code
/// keeps them in ~/.claude/projects/<cwd with every non-alphanumeric
/// character as "-">/. Two sessions in one folder share the newest time, so
/// both count as active when either one is: the safe side.
func newestClaudeTranscript(cwd: String) -> Date? {
    let encoded = String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/projects/\(encoded)")
    guard let files = try? FileManager.default.contentsOfDirectory(
        at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
    return files.filter { $0.pathExtension == "jsonl" }
        .compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        .max()
}

/// Current agent jobs. One `ps` call plus a libproc cwd lookup for each agent
/// session and each reparented heavy process: cheap enough for every refresh.
func getAgentJobs(rows: [PSRow]? = nil) -> AgentJobsReport {
    let rows = rows ?? readPSTable()
    let t = AgentJobAttribution.Thresholds()
    var cwds: [Int32: String] = [:]
    let byPid = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
    for r in rows {
        let isAgent = AgentCLI.kind(name: r.name, args: r.args) != nil
        let heavyOrphanCandidate = AgentJobAttribution.isHeavy(r, t)
        guard isAgent || heavyOrphanCandidate else { continue }
        if let c = processCwd(r.pid) { cwds[r.pid] = c }
        // For a reparented heavy job, also its root below launchd.
        if heavyOrphanCandidate {
            var cur = r.ppid
            var top = r.pid
            var hops = 0
            while cur > 1, hops < 64, let p = byPid[cur] { top = cur; cur = p.ppid; hops += 1 }
            if top != r.pid, cwds[top] == nil, let c = processCwd(top) { cwds[top] = c }
        }
    }
    return AgentJobAttribution.attribute(
        rows: rows, cwds: cwds, userUID: getuid(), selfPid: getpid(), thresholds: t
    )
}
