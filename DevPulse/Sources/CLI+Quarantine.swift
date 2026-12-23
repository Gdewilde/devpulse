import Foundation

// MARK: - devpulse quarantine / undo / agent-files

extension CLI {

    /// `devpulse quarantine <path>…`, `--list`, `--purge [--days N]`.
    static func runQuarantine(flags: [String], json: Bool) -> Int32 {
        if flags.contains("--purge") {
            var days = QuarantineRules.keepDays
            if let i = flags.firstIndex(of: "--days"), i + 1 < flags.count, let d = Int(flags[i + 1]), d >= 0 { days = d }
            let gone = Quarantine.purge(days: days)
            if json { printJSON(["deleted": gone.map(\.id), "freedMB": gone.reduce(0) { $0 + $1.usesMB }]); return 0 }
            print(gone.isEmpty ? "Nothing in the quarantine is older than \(days) days."
                               : "Deleted \(gone.count) entries, \(formatMB(gone.reduce(0) { $0 + $1.usesMB })).")
            return 0
        }
        var paths: [String] = []
        var skipNext = false
        for f in flags {
            if skipNext { skipNext = false; continue }
            if f == "--days" { skipNext = true; continue }
            if !f.hasPrefix("--") { paths.append((f as NSString).expandingTildeInPath) }
        }
        if paths.isEmpty || flags.contains("--list") { return printQuarantineList(json: json) }

        let absolute = paths.map { $0.hasPrefix("/") ? $0 : FileManager.default.currentDirectoryPath + "/" + $0 }
        let r = Quarantine.move(absolute)
        if json {
            var d: [String: Any] = ["refused": r.refused.map { ["path": $0.path, "why": $0.why] }]
            if let e = r.entry { d["id"] = e.id; d["usesMB"] = e.usesMB; d["moved"] = e.items.map(\.original) }
            printJSON(d)
            return r.entry == nil ? 1 : 0
        }
        if let e = r.entry {
            print("Moved \(e.items.count == 1 ? e.items[0].original : "\(e.items.count) items") to the quarantine (\(formatMB(e.usesMB))).")
            print("Undo: devpulse undo \(e.id)")
            print("DevPulse deletes it for real after \(QuarantineRules.keepDays) days. To free the space now: devpulse quarantine --purge --days 0")
        }
        for f in r.refused { print("Not moved: \(f.path): \(f.why)") }
        return r.entry == nil ? 1 : 0
    }

    private static func printQuarantineList(json: Bool) -> Int32 {
        let all = Quarantine.list()
        if json {
            let iso = ISO8601DateFormatter()
            printJSON(["entries": all.map { ["id": $0.id, "movedAt": iso.string(from: $0.movedAt), "usesMB": $0.usesMB,
                                             "items": $0.items.map(\.original)] as [String: Any] }])
            return 0
        }
        guard !all.isEmpty else { print("The quarantine is empty."); return 0 }
        let rel = RelativeDateTimeFormatter()
        print("In the quarantine (deleted for real after \(QuarantineRules.keepDays) days):")
        for e in all.reversed() {
            print("  \(e.id)  \(formatMB(e.usesMB))  \(rel.localizedString(for: e.movedAt, relativeTo: Date()))  \(e.title)")
        }
        print("")
        print("Undo one: devpulse undo <id>   Free the space now: devpulse quarantine --purge --days 0")
        return 0
    }

    /// `devpulse undo [id]`: move a quarantine entry back (default: the newest).
    static func runUndo(flags: [String], json: Bool) -> Int32 {
        let id = flags.first { !$0.hasPrefix("--") }
        let r = Quarantine.undo(id: id)
        if json {
            var d: [String: Any] = ["restored": r.restored, "kept": r.kept.map { ["path": $0.path, "why": $0.why] }]
            if let e = r.entry { d["id"] = e.id }
            if let err = r.error { d["error"] = err }
            printJSON(d)
            return r.error == nil && r.kept.isEmpty ? 0 : 1
        }
        if let err = r.error { fputs("devpulse: \(err)\n", stderr); return 1 }
        print("Moved back \(r.restored.count) item\(r.restored.count == 1 ? "" : "s")\(r.restored.count == 1 ? ": " + r.restored[0] : "").")
        for k in r.kept { print("Still in the quarantine: \(k.path): \(k.why)") }
        return r.kept.isEmpty ? 0 : 1
    }

    /// `devpulse agent-files [--clean] [--old-sessions] [--days N] [--json]`.
    /// --clean moves the safe items to the quarantine; --old-sessions also
    /// moves the old session logs.
    static func runAgentFiles(flags: [String], json: Bool) -> Int32 {
        var days = AgentDataRules.sessionDays
        if let i = flags.firstIndex(of: "--days"), i + 1 < flags.count, let d = Int(flags[i + 1]), d >= 7 { days = d }
        let finds = AgentData.scan(sessionDays: days)
        let clean = flags.contains("--clean")
        let withSessions = flags.contains("--old-sessions")
        var moved: [QuarantineEntry] = []
        var refused: [(path: String, why: String)] = []
        if clean {
            let paths = finds.filter { $0.tier == .safe || ($0.tier == .review && withSessions) }.flatMap(\.paths)
            if !paths.isEmpty {
                let r = Quarantine.move(paths)
                if let e = r.entry { moved.append(e) }
                refused = r.refused
            }
        }
        var orcaDone: [(String, Bool)] = []
        if flags.contains("--orca"), let f = finds.first(where: { $0.id == "orca-worktrees" }) {
            for w in f.orcaWorktrees {
                if !json { print("orca worktree rm \(w.path)") }
                orcaDone.append((w.path, SessionLink.removeOrcaWorktree(w).ok))
            }
        }
        if json {
            printJSON([
                "orcaRemoved": orcaDone.filter(\.1).map(\.0),
                "orcaRefused": orcaDone.filter { !$0.1 }.map(\.0),
                "finds": finds.map { ["id": $0.id, "title": $0.title, "sizeMB": $0.sizeMB, "tier": $0.tier.rawValue,
                                      "detail": $0.detail, "count": $0.paths.count] as [String: Any] },
                "quarantined": moved.map { ["id": $0.id, "usesMB": $0.usesMB, "count": $0.items.count] as [String: Any] },
                "refused": refused.map { ["path": $0.path, "why": $0.why] },
            ])
            return 0
        }
        if finds.isEmpty { print("No agent data to clean."); return 0 }
        print("Agent data (credentials, settings, plugins, skills, memory and jobs are never touched):")
        // After --orca the scan of the worktrees is out of date: the result below replaces it.
        for f in finds where orcaDone.isEmpty || f.id != "orca-worktrees" {
            let mark = f.tier == .safe ? "safe  " : f.tier == .review ? "review" : "report"
            print("  \(mark) \(formatMB(f.sizeMB).padding(toLength: 9, withPad: " ", startingAt: 0)) \(f.title)")
            print("                   \(f.detail)")
        }
        if !orcaDone.isEmpty {
            print("")
            print("Orca removed \(orcaDone.filter(\.1).count) worktrees; it refused \(orcaDone.filter { !$0.1 }.count) (uncommitted work, or still in use).")
            for (path, ok) in orcaDone where !ok { print("  Kept: \(path)") }
        }
        if clean {
            print("")
            for e in moved { print("Moved \(e.items.count) items to the quarantine (\(formatMB(e.usesMB))). Undo: devpulse undo \(e.id)") }
            if moved.isEmpty { print("Nothing moved.") }
            if !refused.isEmpty { print("Not moved: \(refused.count) items, for example \(refused[0].path): \(refused[0].why)") }
        } else {
            print("")
            if finds.contains(where: { $0.tier == .safe }) { print("Move the safe items to the quarantine: devpulse agent-files --clean") }
            if finds.contains(where: { $0.id.hasSuffix("-sessions") }) { print("Also the old session logs: devpulse agent-files --clean --old-sessions") }
            if orcaDone.isEmpty, let f = finds.first(where: { $0.id == "orca-worktrees" }) {
                for w in f.orcaWorktrees.prefix(10) { print("  Orca: \(w.name)  \(w.path)") }
                if f.orcaWorktrees.count > 10 { print("  and \(f.orcaWorktrees.count - 10) more") }
                print("Remove them with Orca's own command: devpulse agent-files --orca")
            }
        }
        return 0
    }
}

// MARK: - devpulse show

extension CLI {
    /// `devpulse show <pid|words>`: show an agent session (Orca terminal or
    /// its app). Without arguments: list the sessions and where they run.
    static func runShow(flags: [String], json: Bool) -> Int32 {
        let sessions = getAgentSessionUsage()
        let query = flags.filter { !$0.hasPrefix("--") }.joined(separator: " ").lowercased()
        if query.isEmpty {
            if json {
                printJSON(["sessions": sessions.map { s -> [String: Any] in
                    var d: [String: Any] = ["pid": Int(s.pid), "kind": s.kind, "label": s.label, "memoryMB": s.memoryMB]
                    if let n = s.name { d["name"] = n }
                    if let h = s.orcaHandle { d["orcaTerminal"] = h }
                    if let i = s.idleSec { d["idleSec"] = i }
                    return d
                }])
                return 0
            }
            for s in sessions {
                let where_ = s.orcaHandle != nil ? "Orca: \(s.orcaTitle ?? "")" : (SessionLink.hostApp(of: s.pid)?.localizedName ?? "?")
                print("  \(s.pid)  \(formatMB(s.memoryMB).padding(toLength: 8, withPad: " ", startingAt: 0))  \(s.name ?? s.label)  (\(where_))")
            }
            print("")
            print("Show one: devpulse show <pid or words from its name>")
            return 0
        }
        let hits = sessions.filter {
            String($0.pid) == query || ($0.name ?? "").lowercased().contains(query) || $0.label.lowercased().contains(query)
        }
        guard hits.count == 1, let s = hits.first else {
            fputs(hits.isEmpty ? "devpulse: no agent session matches \"\(query)\"\n"
                               : "devpulse: \(hits.count) sessions match; use the PID: \(hits.map { String($0.pid) }.joined(separator: ", "))\n", stderr)
            return 1
        }
        let did = SessionLink.show(s)
        if json { printJSON(["pid": Int(s.pid), "shown": did]) } else { print("Showed \(did).") }
        return 0
    }
}
