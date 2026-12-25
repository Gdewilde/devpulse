import Foundation

// MARK: - devpulse servers

extension CLI {

    /// `devpulse servers [--days N] [--stop [PORT]] [--json]`: dev servers that
    /// are older than one day. `--stop PORT` stops one. `--stop` stops all that
    /// have no open connection.
    static func runServers(flags: [String], json: Bool) -> Int32 {
        if let extra = unknownServersArgument(flags) {
            fputs("devpulse: unknown or repeated argument \"\(extra)\". Nothing was stopped. Usage: devpulse servers [--days N] [--stop [PORT]] [--json]\n", stderr)
            return 2
        }
        var days = 1
        if let i = flags.firstIndex(of: "--days") {
            guard i + 1 < flags.count, let d = Int(flags[i + 1]), d >= 1 else {
                fputs("devpulse: --days needs a number of 1 or more\n", stderr)
                return 2
            }
            days = d
        }
        var port: Int?
        if let i = flags.firstIndex(of: "--stop"), i + 1 < flags.count, !flags[i + 1].hasPrefix("--") {
            guard let p = Int(flags[i + 1]) else {
                fputs("devpulse: --stop takes a port number\n", stderr)
                return 2
            }
            port = p
        }

        let servers = getOldDevServers(minAgeSec: days * 86_400)
        var stopped: [OldDevServer] = []
        var targets: [OldDevServer] = []
        if flags.contains("--stop") {
            targets = port.map { p in servers.filter { $0.ports.contains(p) } } ?? servers.filter { !$0.inUse }
            if let p = port, targets.isEmpty {
                fputs("devpulse: no dev server older than \(days) day\(days == 1 ? "" : "s") on port \(p)\n", stderr)
                return 1
            }
            stopped = stopDevServers(targets)
        }
        let code: Int32 = stopped.count == targets.count ? 0 : 1

        if json {
            printJSON(servers.map { s -> [String: Any] in
                ["ports": s.ports, "kind": s.kind, "folder": s.folder, "ageSec": s.ageSec, "memoryMB": s.memoryMB,
                 "inUse": s.inUse, "pids": s.pids, "stopped": stopped.contains(s)]
            })
            return code
        }
        guard !servers.isEmpty else {
            print("No dev server is older than \(days) day\(days == 1 ? "" : "s").")
            return 0
        }
        func pad(_ s: String, _ n: Int) -> String { s.padding(toLength: max(n, s.count), withPad: " ", startingAt: 0) }
        let home = NSHomeDirectory()
        for s in servers {
            let folder = s.folder.hasPrefix(home + "/") ? "~" + s.folder.dropFirst(home.count) : s.folder
            let note = stopped.contains(s) ? "  stopped" : targets.contains(s) ? "  NOT STOPPED" : s.inUse ? "  in use" : ""
            print("  \(pad(s.portText, 7)) \(pad(s.kind, 12)) \(pad(formatElapsed(s.ageSec), 8)) \(pad(formatMB(s.memoryMB), 8)) \(folder)\(note)")
        }
        print("")
        if flags.contains("--stop") {
            print("Stopped \(stopped.count) of \(targets.count). They held \(formatMB(stopped.reduce(0) { $0 + $1.memoryMB })).")
        } else {
            print("\(servers.count) servers hold \(formatMB(servers.reduce(0) { $0 + $1.memoryMB })). Stop one: devpulse servers --stop PORT. Stop all that are not in use: devpulse servers --stop")
        }
        return code
    }

    /// The first argument that `servers` does not know or that comes twice, or
    /// nil. A misplaced port (`servers 3000 --stop`) must be an error: if it is
    /// ignored, `--stop` stops every server that is not in use.
    static func unknownServersArgument(_ flags: [String]) -> String? {
        var i = 0
        var seen: Set<String> = []
        while i < flags.count {
            guard seen.insert(flags[i]).inserted else { return flags[i] }
            let hasValue = i + 1 < flags.count && !flags[i + 1].hasPrefix("--")
            switch flags[i] {
            case "--json": i += 1
            case "--days", "--stop": i += hasValue ? 2 : 1
            default: return flags[i]
            }
        }
        return nil
    }
}
