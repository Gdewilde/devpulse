import Foundation

// MARK: - devpulse disk / devpulse offenders

extension CLI {

    /// `devpulse disk [--clean [--node-modules] [--test-builds]] [--json]`: free space, quick
    /// wins, and with --clean the safe ones deleted (the flag is the yes).
    /// --node-modules also deletes node_modules not touched in 30 days.
    /// --test-builds also empties .cache/test-builds in idle projects.
    static func runDisk(flags: [String], json: Bool) -> Int32 {
        guard let s = currentDiskStatus() else {
            fputs("devpulse: cannot read disk space\n", stderr)
            return 1
        }
        let level = DiskRules.level(freeMB: s.freeMB, totalMB: s.totalMB)
        let wins = scanQuickWins()
        let clean = flags.contains("--clean")
        var results = clean ? cleanSafeQuickWins(wins) : []
        // Stale node_modules need an install afterwards: only with their own flag.
        if clean, flags.contains("--node-modules"),
           let nm = wins.first(where: { $0.kind == .staleNodeModules }) {
            var freed = 0
            for p in nm.paths {
                let mb = directorySizeMB(p)
                if (try? FileManager.default.removeItem(atPath: p)) != nil { freed += mb }
            }
            results.append(CleanupResult(action: "Stale node_modules", freedMB: freed,
                                         detail: "Removed \(nm.paths.count) folders", success: freed > 0))
        }
        if clean, flags.contains("--test-builds"), let b = wins.first(where: { $0.kind == .testBuilds }) {
            results.append(TestBuilds.clean(projects: b.paths))
        }
        if clean {
            let freed = results.reduce(0) { $0 + $1.freedMB }
            appendGuardrailLog("CLI disk --clean — \(formatMB(freed)) freed")
        }

        if json {
            printJSON([
                "freeMB": s.freeMB,
                "totalMB": s.totalMB,
                "level": level.label.lowercased(),
                "quickWins": wins.map { w -> [String: Any] in
                    var d: [String: Any] = ["kind": w.kind.rawValue, "title": w.title, "detail": w.detail, "safe": w.safe]
                    if let mb = w.sizeMB { d["sizeMB"] = mb }
                    if !w.items.isEmpty {
                        d["items"] = w.items.map { ["path": $0.path, "sizeMB": $0.sizeMB, "note": $0.note] }
                    }
                    return d
                },
                "cleaned": results.map { ["action": $0.action, "freedMB": $0.freedMB, "detail": $0.detail] },
            ])
            return 0
        }

        print("Disk: \(formatMB(s.freeMB)) free of \(formatMB(s.totalMB)) (\(level.label))")
        if wins.isEmpty {
            print("No quick wins found.")
        } else {
            print("")
            print("Quick wins (safe = comes back by itself):")
            for w in wins {
                let size = w.sizeMB.map(formatMB) ?? "?"
                let padded = String(repeating: " ", count: max(0, 9 - size.count)) + size
                print("  \(w.safe ? "safe" : "    ") \(padded)  \(w.title)")
                print("                  \(w.detail)")
                for i in w.items.prefix(10) {
                    let s = formatMB(i.sizeMB)
                    print("                  \(String(repeating: " ", count: max(0, 8 - s.count)))\(s)  \(i.path)  (\(i.note))")
                }
                if w.items.count > 10 { print("                  and \(w.items.count - 10) more: devpulse disk --json") }
            }
        }
        if clean {
            print("")
            for r in results { print("Cleaned \(r.action): \(formatMB(r.freedMB)). \(r.detail)") }
            if let after = currentDiskStatus() { print("Disk now: \(formatMB(after.freeMB)) free") }
        } else if wins.contains(where: \.safe) {
            print("")
            print("Delete the safe items with: devpulse disk --clean")
        }
        if let line = OffenderLog.shared.repeatLine(for: "Disk") { print(""); print(line) }
        return 0
    }

    /// `devpulse offenders [--days N] [--json]`: what keeps causing trouble.
    static func runOffenders(flags: [String], json: Bool) -> Int32 {
        var days = OffenderRules.repeatDays
        if let i = flags.firstIndex(of: "--days"), i + 1 < flags.count, let d = Int(flags[i + 1]), d > 0 { days = d }
        let list = OffenderLog.shared.offenders(days: days)
        let iso = ISO8601DateFormatter()

        if json {
            printJSON([
                "days": days,
                "offenders": list.map { o -> [String: Any] in
                    var d: [String: Any] = [
                        "name": o.name, "episodes": o.episodes, "kinds": o.kinds,
                        "peakMB": o.peakMB, "lastSeen": iso.string(from: o.lastSeen),
                        "repeat": o.episodes >= OffenderRules.repeatEpisodes,
                    ]
                    if let h = OffenderRules.hints[o.name] { d["hint"] = h }
                    return d
                },
            ])
            return 0
        }

        guard !list.isEmpty else {
            print("No trouble recorded in the last \(days) days.")
            return 0
        }
        print("Trouble in the last \(days) days (episodes = separate times, at least 1 hour apart):")
        print("")
        let rel = RelativeDateTimeFormatter()
        for o in list {
            let mark = o.episodes >= OffenderRules.repeatEpisodes ? "REPEAT" : "      "
            let peak = o.name == "Disk" ? "\(formatMB(o.peakMB)) free at lowest" : "peak \(formatMB(o.peakMB))"
            print("  \(mark) \(o.name): \(o.episodes)×, \(peak), last \(rel.localizedString(for: o.lastSeen, relativeTo: Date()))")
            print("         \(o.kinds.joined(separator: ", "))")
            if o.episodes >= OffenderRules.repeatEpisodes, let h = OffenderRules.hints[o.name] {
                print("         Fix: \(h)")
            }
        }
        return 0
    }
}
