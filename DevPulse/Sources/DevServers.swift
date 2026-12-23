import Foundation
import Darwin

// MARK: - Old dev servers
//
// Agents and terminals start dev servers and do not stop them. After some days
// macOS moves such a server to swap: `ps` then shows 6 MB, but the server still
// holds up to 3 GB. So this scan uses the physical footprint (swap included),
// the working folder from the kernel, and the age. It does not use RSS or a
// path in the arguments.
//
// What is never listed (`DevServerRules`, unit-tested):
//   - a server that launchd or a normal app keeps alive (it would start again)
//   - a process tree with an agent CLI, a terminal or a system process in it
//   - a process that is not a known dev server command

struct OldDevServer: Identifiable, Equatable {
    /// The top of the server's own tree: `npm exec next dev`, or the server.
    let rootPid: Int32
    let ports: [Int]
    /// Short name: "Next.js", "Vite", "http.server".
    let kind: String
    let folder: String
    let ageSec: Int
    /// A client has a connection open now, such as a browser tab.
    let inUse: Bool
    /// The whole tree, root first.
    let pids: [Int32]
    var memoryMB: Int = 0
    /// Start time of each pid, so a recycled pid is never signalled.
    var startTimes: [Int32: UInt64] = [:]

    var id: Int32 { rootPid }
    var project: String { DevServerRules.projectName(folder) }
    var portText: String { ports.map { ":\($0)" }.joined(separator: " ") }
}

struct TCPSocketRow: Equatable {
    let pid: Int32
    let localPort: Int
    let listening: Bool
}

enum DevServerRules {
    static let minAgeSec = 86_400

    private static let kinds: [(name: String, pattern: String)] = [
        ("Next.js", #"^next-(server|router-worker)|\bnext(/dist/bin/next)? (dev|start)\b"#),
        ("Astro", #"\bastro(\.m?js)? (dev|preview)\b"#),
        ("Nuxt", #"\bnuxi?t?(\.mjs)? (dev|preview)\b"#),
        ("Storybook", #"\bstorybook(\.js)? dev\b|\bstart-storybook\b"#),
        ("Wrangler", #"\bwrangler(\.js)? (pages )?dev\b"#),
        ("Angular", #"\bng(\.js)? serve\b"#),
        ("webpack", #"\bwebpack(-dev-server|(\.js)? serve)\b"#),
        ("React", #"\breact-scripts(/scripts/start\.js|(\.js)? start)\b"#),
        ("Vite", #"/(\.bin/vite|vite/bin/vite\.js)( |$)|^(node )?vite( |$)"#),
        ("http.server", #" -m http\.server\b"#),
        ("Django", #"\bmanage\.py runserver\b"#),
        ("Flask", #"\bflask( --?\S+( [^- ]\S*)?)* run\b"#),
        ("Uvicorn", #"\buvicorn \S"#),
        ("PHP", #"\bphp -S \S"#),
        ("Rails", #"\brails (s|server)\b"#),
    ]

    static func kind(args: String) -> String? {
        kinds.first { args.range(of: $0.pattern, options: .regularExpression) != nil }?.name
    }

    /// npm, npx, pnpm, yarn, bun and safe-chain only start the server.
    static func isRunner(_ r: PSRow) -> Bool {
        let runners: Set<String> = ["npm", "npx", "pnpm", "yarn", "bun", "bunx", "safe-chain"]
        if runners.contains(r.name) { return true }
        guard r.name == "node" else { return false }
        let script = r.args.split(separator: " ").dropFirst().first.map { (String($0) as NSString).lastPathComponent } ?? ""
        return runners.contains(script.replacingOccurrences(of: "-cli.js", with: ""))
    }

    /// Apps in which the user or an agent starts servers by hand. A server
    /// below another app or a LaunchAgent belongs to that program.
    static func isWorkspaceHost(_ r: PSRow) -> Bool {
        let hosts = PauseSafety.workspaceNames.union(["Orca", "Claude", "Codex"])
        return hosts.contains(r.name) || extractAppBundleName(from: r.args).map { hosts.contains($0) } == true
    }

    /// Last folder name; "poc-bank/site" when the last part says nothing.
    static func projectName(_ folder: String) -> String {
        let parts = folder.split(separator: "/").map(String.init)
        guard let last = parts.last else { return "unknown folder" }
        let vague: Set<String> = ["dist", "site", "public", "out", "build", "app", "web", "www", "frontend", "dashboard"]
        return vague.contains(last) && parts.count > 1 ? parts.suffix(2).joined(separator: "/") : last
    }

    /// `lsof -FpnT`: "p<pid>", then per socket "n<local>[-><remote>]" and "TST=<state>".
    static func parseSockets(_ out: String) -> [TCPSocketRow] {
        var rows: [TCPSocketRow] = []
        var pid: Int32 = 0
        var port: Int?
        for line in out.split(separator: "\n") {
            if line.hasPrefix("p") {
                pid = Int32(line.dropFirst()) ?? 0
                port = nil
            } else if line.hasPrefix("n") {
                let local = String(line.dropFirst()).components(separatedBy: "->")[0]
                port = local.split(separator: ":").last.flatMap { Int($0) }
            } else if line.hasPrefix("TST="), let p = port, pid > 1 {
                let state = line.dropFirst(4)
                if state == "LISTEN" || state == "ESTABLISHED" {
                    rows.append(TCPSocketRow(pid: pid, localPort: p, listening: state == "LISTEN"))
                }
            }
        }
        return rows
    }

    /// Pure: takes the process table, the sockets and the launchd pids.
    static func find(rows: [PSRow], sockets: [TCPSocketRow], services: Set<Int32>, selfPid: Int32, uid: UInt32,
                     minAgeSec: Int = minAgeSec, folderOf: (Int32) -> String?) -> [OldDevServer] {
        let byPid = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        var found: [Int32: OldDevServer] = [:]

        for pid in Set(sockets.filter(\.listening).map(\.pid)).sorted() {
            guard let row = byPid[pid], row.elapsedSec >= minAgeSec, !isRunner(row) else { continue }

            // Climb from the server to the command that started it. A shell is
            // passed only between a runner and its server (npm uses `sh -c`).
            var chain = [row]
            var cur = row
            while let parent = byPid[cur.ppid], parent.pid > 1, chain.count < 16 {
                if isRunner(parent) || kind(args: parent.args) != nil && !PauseSafety.shells.contains(parent.name)
                    && AgentCLI.kind(name: parent.name, args: parent.args) == nil {
                    chain.append(parent)
                    cur = parent
                } else if PauseSafety.shells.contains(parent.name), let up = byPid[parent.ppid], isRunner(up) {
                    chain += [parent, up]
                    cur = up
                } else { break }
            }
            guard let kind = chain.lazy.compactMap({ kind(args: $0.args) }).first else { continue }
            let root = cur.pid
            guard found[root] == nil, !isManaged(root, byPid: byPid, services: services) else { continue }

            let tree = [root] + AgentJobAttribution.descendants(of: root, rows: rows).filter { $0 != root }
            let safe = tree.allSatisfy { p in
                guard let r = byPid[p] else { return true }
                return PauseSafety.refusal(
                    for: PauseCandidate(pid: p, uid: r.uid, name: r.name, args: r.args, parentName: byPid[r.ppid]?.name ?? ""),
                    selfPid: selfPid, userUID: uid) == nil
            }
            guard safe else { continue }

            // safe-chain opens a proxy port of its own. That is not the server.
            let servers = Set(tree.filter { p in byPid[p].map { !isRunner($0) } ?? false })
            let ports = Set(sockets.filter { $0.listening && servers.contains($0.pid) }.map(\.localPort))
            found[root] = OldDevServer(
                rootPid: root, ports: ports.sorted(), kind: kind, folder: folderOf(pid) ?? "",
                ageSec: row.elapsedSec,
                inUse: sockets.contains { !$0.listening && servers.contains($0.pid) && ports.contains($0.localPort) },
                pids: tree)
        }
        return found.values.sorted { $0.rootPid < $1.rootPid }
    }

    /// True when launchd or a normal app keeps this process alive.
    private static func isManaged(_ pid: Int32, byPid: [Int32: PSRow], services: Set<Int32>) -> Bool {
        var cur = pid
        for _ in 0..<32 {
            guard let r = byPid[cur] else { return false }
            if services.contains(cur) { return !isWorkspaceHost(r) }
            guard r.ppid > 1 else { return false }
            cur = r.ppid
        }
        return false
    }
}

// MARK: - Live system

/// Physical footprint in MB: what Activity Monitor shows, swap included.
func processFootprintMB(_ pid: Int32) -> Int {
    var info = rusage_info_v4()
    let ok = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    return ok == 0 ? Int(info.ri_phys_footprint / 1_048_576) : 0
}

/// Dev servers older than `minAgeSec`, largest first. Uses two short tools
/// (`ps`, `lsof`) and `launchctl list`: call off main.
func getOldDevServers(minAgeSec: Int = DevServerRules.minAgeSec) -> [OldDevServer] {
    let services = launchdServicePids()
    // Without the launchd list, a managed server looks like a leftover.
    guard !services.isEmpty else { return [] }
    let sockets = DevServerRules.parseSockets(SessionLink.runToolLimited(
        "/usr/sbin/lsof", ["-nP", "-a", "-u", String(getuid()), "-iTCP", "-sTCP:LISTEN,ESTABLISHED", "-FpnT"], seconds: 15))
    return DevServerRules.find(
        rows: readPSTable(), sockets: sockets, services: services, selfPid: getpid(), uid: getuid(),
        minAgeSec: minAgeSec, folderOf: processCwd
    ).map { s in
        var s = s
        s.memoryMB = s.pids.reduce(0) { $0 + processFootprintMB($1) }
        for p in s.pids { s.startTimes[p] = processStartAndStopped(p)?.start }
        return s
    }.sorted { $0.memoryMB > $1.memoryMB }
}

/// SIGTERM, wait up to `grace`, then SIGKILL what is left. Only signals a pid
/// that is still the scanned process. A paused process gets SIGCONT, because
/// it cannot act on SIGTERM. Returns the servers that are gone. Blocks: call
/// off main.
@discardableResult
func stopDevServers(_ servers: [OldDevServer], grace: TimeInterval = 4) -> [OldDevServer] {
    func alive(_ s: OldDevServer) -> [Int32] {
        s.pids.filter { p in
            guard let start = s.startTimes[p] else { return false }
            return processStartAndStopped(p)?.start == start
        }
    }
    for s in servers {
        for p in alive(s) {
            kill(p, SIGTERM)
            if processStartAndStopped(p)?.stopped == true { kill(p, SIGCONT) }
        }
    }
    let deadline = Date().addingTimeInterval(grace)
    while Date() < deadline, servers.contains(where: { !alive($0).isEmpty }) { Thread.sleep(forTimeInterval: 0.2) }
    let left = servers.flatMap(alive)
    if !left.isEmpty {
        for p in left { kill(p, SIGKILL) }
        Thread.sleep(forTimeInterval: 0.5)
    }
    return servers.filter { alive($0).isEmpty }
}
