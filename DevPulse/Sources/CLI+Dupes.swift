import Foundation

// MARK: - devpulse dupes

extension CLI {
    /// `devpulse dupes [path…] [--min-mb N] [--clone] [--json]`: identical
    /// large files; --clone makes each copy a clone of the oldest one.
    static func runDupes(flags: [String], json: Bool) -> Int32 {
        let home = NSHomeDirectory()
        let minMB = parseIntFlag(flags, name: "--min-mb").map { max(1, $0) } ?? DuplicateRules.minMB
        var roots: [String] = []
        var skip = false
        for f in flags {
            if skip { skip = false; continue }
            if f == "--min-mb" { skip = true; continue }
            if !f.hasPrefix("--") { roots.append((f as NSString).expandingTildeInPath) }
        }
        if roots.isEmpty { roots = DuplicateRules.defaultRoots(home: home).filter { FileManager.default.fileExists(atPath: $0) } }
        let clone = flags.contains("--clone")

        if !json { print("Looking for identical files of \(minMB) MB or more in \(roots.map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: ", "))…"); fflush(stdout) }
        let groups = Duplicates.find(roots: roots, minMB: minMB)

        var cloned = 0, savedMB = 0
        var problems: [String] = []
        if clone {
            guard let lock = WorktreeCleaner.takeCleanLock() else {
                fputs("devpulse: another clean runs now. Try again when it ends.\n", stderr); return 1
            }
            defer { close(lock) }
            let now = Date()
            for g in groups {
                for f in g.copyFacts {
                    if now.timeIntervalSince(f.mtime) < DuplicateRules.quietSec { problems.append("\(f.path): changed in the last 10 minutes"); continue }
                    switch Duplicates.replaceWithClone(keep: g.keep, copy: f.path, expectedSize: f.size, expectedMtime: f.mtime, expectedHash: g.hash) {
                    case .cloned: cloned += 1; savedMB += Int(f.size / 1_048_576)
                    case .changed: problems.append("\(f.path): changed during the scan, not touched")
                    case .failed(let why): problems.append("\(f.path): \(why)")
                    }
                }
            }
            appendGuardrailLog("Dupes --clone: \(cloned) copies became clones, \(formatMB(savedMB)) shared")
        }

        if json {
            printJSON([
                "groups": groups.map { ["sizeMB": Int($0.sizeBytes / 1_048_576), "keep": $0.keep, "copies": $0.copies,
                                        "alreadyClones": $0.alreadyClones, "savesMB": $0.savesMB] as [String: Any] },
                "cloned": cloned, "savedMB": savedMB, "problems": problems,
            ])
            return 0
        }
        let open = groups.filter { !$0.copies.isEmpty }
        guard !groups.isEmpty else { print("No identical files found."); return 0 }
        print("")
        for g in groups.prefix(20) {
            let state = g.copies.isEmpty ? "already clones" : "copies use \(formatMB(g.savesMB)) extra"
            print("  \(formatMB(Int(g.sizeBytes / 1_048_576))) × \(1 + g.copies.count + g.alreadyClones.count): \(state)")
            print("      keep  \((g.keep as NSString).abbreviatingWithTildeInPath)")
            for c in g.copies { print("      copy  \((c as NSString).abbreviatingWithTildeInPath)") }
            for c in g.alreadyClones { print("      clone \((c as NSString).abbreviatingWithTildeInPath)") }
        }
        if groups.count > 20 { print("  and \(groups.count - 20) more groups: devpulse dupes --json") }
        let total = open.reduce(0) { $0 + $1.savesMB }
        print("")
        if clone {
            print("Made \(cloned) copies into clones: \(formatMB(savedMB)) now shared.")
            if localSnapshotCount() > 0 { print("Time Machine local snapshots hold the old blocks until macOS removes them (within 24 h).") }
            for p in problems.prefix(10) { print("Not changed: \(p)") }
        } else if total > 0 {
            print("The copies use \(formatMB(total)) that clones would share. Every file stays, with its own name and dates.")
            print("Make them clones: devpulse dupes --clone" + (flags.contains { !$0.hasPrefix("--") } ? " " + roots.joined(separator: " ") : ""))
        }
        return 0
    }
}
