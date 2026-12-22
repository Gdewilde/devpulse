import Foundation

// MARK: - devpulse worktrees

extension CLI {

    /// `devpulse worktrees [--clean [--thin-snapshots]] [--all] [--root DIR] [--json]`:
    /// git worktrees under ~/Apps that can go, and why the others stay. --clean
    /// removes them (the flag is the yes). --thin-snapshots also thins the
    /// Time Machine local snapshots, which still hold the removed files.
    static func runWorktrees(flags: [String], json: Bool) -> Int32 {
        // Line-buffered: output stays when the run is stopped.
        setvbuf(stdout, nil, _IOLBF, 0)
        WorktreeCleaner.holdsSignals = true
        let clean = flags.contains("--clean")
        let showAll = flags.contains("--all")
        let thin = flags.contains("--thin-snapshots")
        var root = NSHomeDirectory() + "/Apps"
        if let i = flags.firstIndex(of: "--root"), i + 1 < flags.count { root = flags[i + 1] }
        if !json { print("Checking the git worktrees of the repos in \(root). This can take a few minutes...") }
        let report = WorktreeScanner.scan(root: root)
        let home = NSHomeDirectory()
        func short(_ p: String) -> String { p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p }

        if json && !clean {
            printJSON([
                "removable": report.removable.count,
                "removableMB": report.removableMB,
                "worktrees": report.items.map { i -> [String: Any] in
                    var d: [String: Any] = ["repo": i.repo, "path": i.path, "branch": i.branch ?? NSNull()]
                    switch i.verdict {
                    case .remove(let r): d["verdict"] = "remove"; d["reason"] = r
                    case .prune: d["verdict"] = "prune"; d["reason"] = WorktreeVerdict.pruneReason(i.path)
                    case .keep(let r): d["verdict"] = "keep"; d["reason"] = r
                    }
                    if let s = i.sizeMB { d["sizeMB"] = s }
                    return d
                },
            ])
            return 0
        }

        let byRepo = Dictionary(grouping: report.items.filter { !$0.verdict.isMain }, by: \.repo)
        if !json {
            print("")
            for repo in byRepo.keys.sorted() {
                let list = byRepo[repo]!
                let rem = list.filter { $0.verdict.isRemovable }
                let mb = rem.reduce(0) { $0 + ($1.sizeMB ?? 0) }
                print("\(short(repo)): \(list.count) worktrees, \(rem.count) can go (\(formatMB(mb)))")
                for i in list {
                    switch i.verdict {
                    case .remove(let r):
                        print("    remove  \(short(i.path))  \(formatMB(i.sizeMB ?? 0))  \(r)")
                    case .prune:
                        print("    stale   \(short(i.path))  \(WorktreeVerdict.pruneReason(i.path)). DevPulse does not prune; check it, then: git worktree prune")
                    case .keep(let r):
                        if showAll { print("    keep    \(short(i.path))  \(r)") }
                    }
                }
            }
            let keeps = Dictionary(grouping: report.items.compactMap { i -> String? in
                if case .keep(let r) = i.verdict, r != "main checkout" { return r }
                return nil
            }, by: { $0 }).mapValues(\.count).sorted { $0.value > $1.value }
            print("")
            print("Can go: \(report.removable.count) worktrees, \(formatMB(report.removableMB)).")
            if !keeps.isEmpty {
                print("Kept: " + keeps.map { "\($0.value) \($0.key)" }.joined(separator: "; ") + ".")
            }
            print("A removed worktree keeps its branch and commits. Only the checkout folder goes.")
        }

        guard clean else {
            if !json && !report.removable.isEmpty {
                print("Remove them with: devpulse worktrees --clean   (add --all to see why each one stays)")
            }
            return 0
        }

        let result = WorktreeCleaner.clean(report) { line in if !json { print("  \(line)") } }
        let snapshots = localSnapshotCount()
        var thinned = false
        if thin && !result.removed.isEmpty && snapshots > 0 {
            if !json { print("Thinning \(snapshots) Time Machine local snapshots, so that the space comes back...") }
            thinned = thinLocalSnapshots()
        }
        if json {
            printJSON([
                "removed": result.removed, "freedMB": result.freedMB,
                "failed": result.failed.map { ["path": $0.path, "reason": $0.reason] },
                "snapshotsThinned": thinned,
            ])
        } else {
            print("")
            print("Removed \(result.removed.count) worktrees (\(formatMB(result.freedMB))).")
            for f in result.failed { print("  kept \(short(f.path)): \(f.reason)") }
            if snapshots > 0 && !result.removed.isEmpty {
                if !thin {
                    print("\(snapshots) Time Machine local snapshots still hold the removed files. To free the space now, run: devpulse worktrees --clean --thin-snapshots")
                } else {
                    print(thinned ? "Time Machine local snapshots thinned." : "Could not thin the Time Machine local snapshots: the space comes back when macOS thins them.")
                }
            }
        }
        return result.failed.isEmpty ? 0 : 1
    }
}

extension WorktreeVerdict {
    var isMain: Bool { self == .keep("main checkout") }

    /// Why git data is pruned: the folder is gone, or only its .git file.
    static func pruneReason(_ path: String) -> String {
        FileManager.default.fileExists(atPath: path)
            ? "its .git file is missing"
            : "folder is missing"
    }
}
