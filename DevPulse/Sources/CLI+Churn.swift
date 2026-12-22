import Foundation

// MARK: - devpulse churn

extension CLI {

    /// `devpulse churn [--hours N] [--json]`: the folders with the most file
    /// changes, and the hours in which fseventsd grew. The DevPulse app
    /// records the data; the CLI reads it.
    static func runChurn(flags: [String], json: Bool) -> Int32 {
        var hoursBack = 24
        if let i = flags.firstIndex(of: "--hours"), i + 1 < flags.count, let h = Int(flags[i + 1]), h > 0 { hoursBack = h }
        let all = ChurnWatch.load()
        let since = ChurnRules.hourStart(Date().addingTimeInterval(-Double(hoursBack - 1) * 3600))
        let hours = all.filter { $0.start >= since }.sorted { $0.start < $1.start }
        let top = ChurnRules.top(hours, limit: 15)
        let growth = ChurnRules.growthHours(all)
            .filter { $0.hour.start >= since }

        if json {
            let iso = ISO8601DateFormatter()
            let out: [String: Any] = [
                "hours": hoursBack,
                "top": top.map { t -> [String: Any] in
                    ["group": t.group, "changes": t.count, "kind": ChurnRules.describe(t.group) ?? NSNull()]
                },
                "fseventsdGrowth": growth.map { g -> [String: Any] in
                    ["hour": iso.string(from: g.hour.start), "growthMB": g.growthMB, "fseventsdMB": g.hour.fseventsdMB ?? 0,
                     "top": ChurnRules.top([g.hour], limit: 5).map { t -> [String: Any] in ["group": t.group, "changes": t.count] }]
                },
                "folderSizes": ChurnWatch.loadSizes().mapValues { list in
                    list.map { ["time": iso.string(from: $0.time), "mb": $0.mb] as [String: Any] }
                },
                "fseventsdMB": hours.compactMap { h -> [String: Any]? in
                    h.fseventsdMB.map { ["hour": iso.string(from: h.start), "mb": $0] }
                },
            ]
            printJSON(out)
            return 0
        }

        guard !hours.isEmpty else {
            print("No data yet. The DevPulse app records file changes while it runs. Look again in an hour.")
            return 0
        }
        let df = DateFormatter()
        df.dateFormat = "EEE HH:mm"
        print("Folders with the most file changes in the last \(hoursBack) hours (one change = a folder changed in a 5 s window):")
        print("")
        let width = top.map(\.group.count).max() ?? 0
        for t in top {
            let kind = ChurnRules.describe(t.group).map { "  \($0)" } ?? ""
            print("  \(String(repeating: " ", count: max(0, 8 - String(t.count).count)))\(t.count)  \(t.group.padding(toLength: width, withPad: " ", startingAt: 0))\(kind)")
        }

        let measured = ChurnWatch.loadSizes()
        if !measured.isEmpty {
            print("")
            print("Sizes of the busiest folders (measured each 30 minutes):")
            let now = Date()
            let grew = Dictionary(uniqueKeysWithValues: ChurnRules.growth(measured, hours: Double(hoursBack), now: now, minGrowthMB: Int.min)
                .map { ($0.group, $0) })
            let w = measured.keys.map(\.count).max() ?? 0
            for (g, list) in measured.sorted(by: { ($0.value.last?.mb ?? 0) > ($1.value.last?.mb ?? 0) }) {
                guard let last = list.last else { continue }
                var line = "  \(formatMB(last.mb).padding(toLength: 9, withPad: " ", startingAt: 0)) \(g.padding(toLength: w, withPad: " ", startingAt: 0))"
                if let d = grew[g] {
                    line += String(format: "  %@%@ in %.1f h", d.growthMB >= 0 ? "+" : "-", formatMB(abs(d.growthMB)), d.hours)
                }
                print(line)
            }
        }

        let sizes = hours.compactMap(\.fseventsdMB)
        if let first = sizes.first, let last = sizes.last {
            print("")
            print("fseventsd: \(formatMB(first)) at the start, \(formatMB(last)) now, largest \(formatMB(sizes.max() ?? last)).")
        }
        if growth.isEmpty {
            print("fseventsd did not grow by 256 MB or more in any hour.")
        } else {
            print("Hours in which fseventsd grew, and what changed most in them:")
            for g in growth {
                let list = ChurnRules.top([g.hour], limit: 3).map { "\($0.group) (\($0.count))" }.joined(separator: ", ")
                print("  \(df.string(from: g.hour.start))  +\(formatMB(g.growthMB))  \(list)")
            }
        }
        return 0
    }
}
