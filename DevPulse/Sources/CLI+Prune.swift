import Foundation

// MARK: - devpulse prune / devpulse size

extension CLI {

    /// `devpulse prune [--clean] [--only a,b] [--json]`: each tool's own
    /// prune command. Without --clean it only shows what would run.
    static func runPrune(flags: [String], json: Bool) -> Int32 {
        var only: [String]? = nil
        if let i = flags.firstIndex(of: "--only"), i + 1 < flags.count {
            only = flags[i + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        }
        let (tasks, unknown) = PruneRules.select(PruneCatalog.tasks(), only: only)
        if !unknown.isEmpty {
            fputs("devpulse: unknown: \(unknown.joined(separator: ", ")). Known: \(PruneCatalog.tasks().map(\.id).joined(separator: ", "))\n", stderr)
            return 1
        }
        let clean = flags.contains("--clean")

        if !json { print(clean ? "Measuring, then pruning…" : "Measuring…") }
        let plans = tasks.map { OwnerPrune.plan($0) }

        var results: [PruneResult] = []
        if clean {
            guard let lock = WorktreeCleaner.takeCleanLock() else {
                fputs("devpulse: another clean runs now. Try again when it ends.\n", stderr)
                return 1
            }
            defer { close(lock) }
            for p in plans where p.state == .ready {
                if !json { print("  \(p.task.commandLine)") }
                results.append(OwnerPrune.execute(p))
            }
        }

        if json {
            printJSON([
                "plans": plans.map { p -> [String: Any] in
                    var d: [String: Any] = ["id": p.task.id, "title": p.task.title, "command": p.task.commandLine,
                                            "state": "\(p.state)", "keeps": p.task.keeps]
                    if let f = p.folderPath { d["folder"] = f }
                    if let s = p.size { d["usesMB"] = s.usesMB; d["freesAtLeastMB"] = s.freesMB }
                    if let mb = p.dockerCacheMB { d["dockerBuildCacheMB"] = mb }
                    if !p.busyPIDs.isEmpty { d["busyPIDs"] = p.busyPIDs.map(Int.init) }
                    return d
                },
                "results": results.map { r -> [String: Any] in
                    var d: [String: Any] = ["id": r.task.id, "ran": r.ran, "exitCode": Int(r.exitCode),
                                            "diskFreedMB": r.diskFreedMB, "note": r.note]
                    if let f = r.folderFreedMB { d["folderFreedMB"] = f }
                    return d
                },
            ])
            return results.contains { $0.ran && $0.exitCode != 0 } ? 2 : 0
        }

        print("")
        print("Tool caches (each tool's own prune command):")
        for p in plans {
            let size: String
            if let s = p.size {
                size = s.sharedMB >= 100 ? "\(formatMB(s.usesMB)), frees ≥ \(formatMB(s.freesMB))" : formatMB(s.usesMB)
            } else if let mb = p.dockerCacheMB {
                size = "\(formatMB(mb)) (all ages)"
            } else { size = "" }
            let state: String
            switch p.state {
            case .notInstalled: state = "not installed"
            case .busy: state = "skipped: \(p.task.tool) is working (PID \(p.busyPIDs.map(String.init).joined(separator: ", ")))"
            case .empty: state = "empty"
            case .ready: state = clean ? "" : "would run: \(p.task.commandLine)"
            }
            if p.state == .notInstalled { continue }
            print("  \(p.task.title): " + [size, state].filter { !$0.isEmpty }.joined(separator: ". "))
        }
        if plans.contains(where: { ($0.size?.sharedMB ?? 0) >= 100 }) {
            print("")
            print("\"frees ≥\": what a delete frees now. \(sharedReason())")
        }

        if clean {
            print("")
            var total = 0
            for r in results {
                guard r.ran else { print("  \(r.task.title): \(r.note)"); continue }
                if r.exitCode != 0 { print("  \(r.task.title): \(r.note)"); continue }
                let freed = r.folderFreedMB ?? max(0, r.diskFreedMB)
                total += freed
                print("  \(r.task.title): \(formatMB(freed)) freed. It \(r.note).")
            }
            if results.isEmpty { print("Nothing to prune.") }
            else {
                appendGuardrailLog("CLI prune --clean — \(formatMB(total)) freed")
                if let after = currentDiskStatus() { print(""); print("Disk now: \(formatMB(after.freeMB)) free (measured).") }
                if localSnapshotCount() > 0 {
                    print("Time Machine local snapshots still hold the old files. To get the space back now: devpulse worktrees --thin-snapshots")
                }
            }
            return results.contains { $0.ran && $0.exitCode != 0 } ? 2 : 0
        }
        if plans.contains(where: { $0.state == .ready }) {
            print("")
            print("Run them with: devpulse prune --clean   (one tool: --only pnpm,uv)")
        }
        return 0
    }

    /// Why deleting frees less than the folder uses.
    static func sharedReason() -> String {
        let n = localSnapshotCount()
        let snaps = n > 0 ? "Time Machine local snapshots (\(n) now) hold files older than the newest one, until macOS removes them (within 24 h). " : ""
        return snaps + "APFS clones and hard links share their space with another copy."
    }

    /// `devpulse size <path>… [--json]`: what a folder uses and what deleting
    /// it frees at least (clones and hard links counted once).
    static func runSize(flags: [String], json: Bool) -> Int32 {
        let paths = flags.filter { !$0.hasPrefix("--") }
        guard !paths.isEmpty else {
            fputs("usage: devpulse size <path>… [--json]\n", stderr)
            return 1
        }
        var rows: [[String: Any]] = []
        for raw in paths {
            let path = (raw as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: path) else {
                fputs("devpulse: no such file or folder: \(raw)\n", stderr)
                return 1
            }
            let s = FileSizer.measure(path)
            if json {
                rows.append(["path": path, "usesMB": s.usesMB, "freesAtLeastMB": s.freesMB, "files": s.files,
                             "unreadable": s.unreadable, "dataless": s.dataless])
                continue
            }
            print("\(path)")
            print("  uses \(formatMB(s.usesMB)) in \(s.files) files; deleting frees at least \(formatMB(s.freesMB))")
            if s.sharedMB >= 1 { print("  \(formatMB(s.sharedMB)) does not come back now. \(sharedReason())") }
            if s.unreadable > 0 { print("  \(s.unreadable) folders could not be read (permission or Full Disk Access)") }
            if s.dataless > 0 { print("  \(s.dataless) iCloud items are not on this Mac: skipped") }
        }
        if json { printJSON(["sizes": rows]) }
        return 0
    }
}
