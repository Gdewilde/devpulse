import Foundation

// MARK: - devpulse doctor

enum DoctorRules {
    /// The dates in `tmutil listlocalsnapshotdates /` output (yyyy-MM-dd-HHmmss).
    static func parseSnapshotDates(_ text: String) -> [Date] {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        return text.split(separator: "\n").compactMap { f.date(from: $0.trimmingCharacters(in: .whitespaces)) }
    }

    /// Much swap in use while much memory is free: pages from an earlier
    /// peak that never came back. Harmless for speed, but the swap files
    /// hold disk space.
    static func isStaleSwap(swapUsedGB: Double, freeGB: Double, totalGB: Double) -> Bool {
        swapUsedGB >= 8 && totalGB > 0 && freeGB / totalGB >= 0.3
    }
}

extension CLI {

    struct DoctorFinding {
        enum Level: String { case ok = "OK", watch = "WATCH", act = "ACT" }
        let level: Level
        let area: String
        let text: String
        var fix: String? = nil
    }

    /// `devpulse doctor [--json]`: memory pressure, swap room, disk and time
    /// to full, fseventsd, file changes, Docker, repeat offenders and rules,
    /// in one list. Each item is OK, WATCH or ACT, with the fix.
    static func runDoctor(flags: [String], json: Bool) -> Int32 {
        var out: [DoctorFinding] = []
        let ramMB = Int(ProcessInfo.processInfo.physicalMemory / 1_048_576)

        // Memory pressure and swap room
        let pressure = currentMemoryPressureLevel()
        let swap = MemoryStats.getSwapUsage()
        let swapDisk = swapDiskFreeMB()
        let swapLow = swapDisk.map {
            PressurePlanner.swapRoomIsLow(swapUsedMB: Int(swap.used), swapTotalMB: Int(swap.total), diskFreeMB: $0, totalRAMMB: ramMB)
        } ?? false
        let swapText = String(format: "swap %.1f of %.1f GB used", swap.used / 1024, swap.total / 1024)
        switch (pressure, swapLow) {
        case (_, true):
            out.append(.init(level: .act, area: "Memory", text: "Pressure \(pressure.label.lowercased()), \(swapText), and the disk has too little room to grow swap.",
                             fix: "Free disk space first: devpulse disk"))
        case (.critical, _):
            out.append(.init(level: .act, area: "Memory", text: "Pressure critical, \(swapText).", fix: "See the largest processes: devpulse processes"))
        case (.warning, _):
            out.append(.init(level: .watch, area: "Memory", text: "Pressure elevated, \(swapText)."))
        default:
            let m = MemoryStats.current()
            if DoctorRules.isStaleSwap(swapUsedGB: m.swapUsedGB, freeGB: m.freeGB, totalGB: m.totalGB) {
                out.append(.init(level: .watch, area: "Memory",
                                 text: String(format: "Pressure normal, but %.1f GB of swap is in use while %.0f GB of memory is free. These are old pages from an earlier peak. The swap files also take %.0f GB of disk.",
                                              m.swapUsedGB, m.freeGB, swap.total / 1024),
                                 fix: "Swap shrinks when the processes that own those pages quit. Quit long-running apps you do not use (browsers, Docker Desktop, old dev servers), or restart the Mac."))
            } else {
                out.append(.init(level: .ok, area: "Memory", text: "Pressure normal, \(swapText)."))
            }
        }

        // Disk and time to full (from the timeline the app records)
        if let d = currentDiskStatus() {
            let growth = diskGrowthFromTimeline(totalMB: d.totalMB)
            let level = DiskRules.effectiveLevel(freeMB: d.freeMB, totalMB: d.totalMB, usedGrowthMBPerHour: growth)
            var text = "\(formatMB(d.freeMB)) free of \(formatMB(d.totalMB))"
            text += d.purgeableMB >= 1024 ? ", and \(formatMB(d.purgeableMB)) purgeable." : "."
            let hours = DiskRules.hoursUntilFull(freeMB: d.freeMB, usedGrowthMBPerHour: growth)
            if let h = hours {
                text += String(format: " It falls %@ per hour: full in about %.0f hours.", formatMB(Int(growth ?? 0)), max(1, h))
            }
            var fixes: [String] = []
            if level != .ok || (hours ?? 99) < 24 { fixes.append("devpulse disk, and devpulse worktrees --clean") }
            let snaps = DoctorRules.parseSnapshotDates(runTool("/usr/bin/tmutil", ["listlocalsnapshotdates", "/"]))
            if d.purgeableMB >= 10 * 1024, let oldest = snaps.min() {
                let df = DateFormatter()
                df.dateFormat = "d MMM HH:mm"
                text += " \(snaps.count) Time Machine local snapshots (oldest \(df.string(from: oldest))) hold old copies of changed and deleted files."
                fixes.append("macOS deletes local snapshots when it needs the space. To free it now: tmutil thinlocalsnapshots / 999999999999 4")
            }
            let fix = fixes.isEmpty ? nil : fixes.joined(separator: "\n            ")
            out.append(.init(level: level == .ok ? ((hours ?? 99) < 24 ? .watch : .ok)
                                                 : (level == .critical ? .act : .watch),
                             area: "Disk", text: text, fix: fix))
        }

        // Folders that take the disk space
        if let grew = ChurnWatch.shared.growthLine(hours: 2) {
            out.append(.init(level: .watch, area: "Disk growth", text: grew,
                             fix: "See all measured folders: devpulse churn"))
        }

        // fseventsd and file changes
        let footprints = daemonFootprintsMB()
        for (name, mb) in footprints.sorted(by: { $0.key < $1.key }) {
            let limit = PressurePlanner.daemonRemedies[name]?.thresholdMB ?? Int.max
            if mb >= limit {
                out.append(.init(level: .act, area: name, text: "\(name) uses \(formatMB(mb)). Normally it uses less than \(formatMB(limit)).",
                                 fix: "Restart it from the DevPulse prompt, or: sudo killall \(name)"))
            } else if name == "fseventsd" {
                out.append(.init(level: .ok, area: name, text: "fseventsd uses \(formatMB(mb))."))
            }
        }
        if let top = ChurnWatch.shared.topChangesLine(hours: 1) {
            let busy = ChurnRules.top(ChurnWatch.load().filter { $0.start >= ChurnRules.hourStart(Date().addingTimeInterval(-3600)) }, limit: 1)
                .first.map { $0.count >= 20_000 } ?? false
            out.append(.init(level: busy ? .watch : .ok, area: "File changes",
                             text: top.replacingOccurrences(of: "in the last 1 hours", with: "in the last hour"),
                             fix: busy ? "A burst of file changes makes fseventsd grow. See more with: devpulse churn" : nil))
        }

        // Screen capture (replayd)
        let rows = readPSTable()
        let replayd = rows.filter { $0.name == "replayd" }.reduce(0) { $0 + $1.cpuPercent }
        if replayd >= ReplayKitRules.busyCPU {
            let s = ReplayKitRules.suspect(rows: rows)
            out.append(.init(level: .watch, area: "replayd",
                             text: "Screen capture (replayd) uses \(Int(replayd))% CPU." + (s.map { " Most likely client: \($0.name), \(Int($0.cpu))%." } ?? ""),
                             fix: ReplayKitRules.fix(for: s?.name)))
        }

        // Docker
        if dockerDesktopRuns() {
            if dockerAnswers() {
                out.append(.init(level: .ok, area: "Docker", text: "Docker Desktop answers."))
            } else {
                out.append(.init(level: .act, area: "Docker", text: "Docker Desktop runs but does not answer in 5 s.",
                                 fix: "Quit Docker Desktop and start it again. A hung app that watches files can make fseventsd grow."))
            }
        }

        // Repeat offenders and rules
        for o in OffenderLog.shared.repeatOffenders() {
            out.append(.init(level: .watch, area: "Repeat", text: "\(o.name): \(o.episodes) times in \(OffenderRules.repeatDays) days.",
                             fix: OffenderRules.hints[o.name]))
        }
        let rules = StandingRules.shared.rules
        if !rules.isEmpty {
            out.append(.init(level: .ok, area: "Rules", text: "DevPulse does without asking: " + rules.map(\.label).joined(separator: "; ") + "."))
        }

        let order: [DoctorFinding.Level: Int] = [.act: 0, .watch: 1, .ok: 2]
        out.sort { order[$0.level]! < order[$1.level]! }

        if json {
            printJSON(["findings": out.map { f -> [String: Any] in
                var d: [String: Any] = ["level": f.level.rawValue, "area": f.area, "text": f.text]
                if let fix = f.fix { d["fix"] = fix }
                return d
            }])
        } else {
            for f in out {
                print("\(f.level.rawValue.padding(toLength: 5, withPad: " ", startingAt: 0))  \(f.area): \(f.text)")
                if let fix = f.fix { print("       Fix: \(fix)") }
            }
        }
        return out.contains { $0.level == .act } ? 1 : 0
    }

    /// Disk used growth in MB per hour over the last 6 hours of the timeline.
    private static func diskGrowthFromTimeline(totalMB: Int) -> Double? {
        var trend = MemoryTrend()
        for p in TimelineStore().getSnapshots(hours: 6) {
            if let free = p.diskFreeMB { trend.record(name: "disk", mb: totalMB - free, at: p.timestamp.timeIntervalSince1970) }
        }
        return trend.growthMBPerHour("disk", now: Date().timeIntervalSince1970)
    }

    private static func dockerDesktopRuns() -> Bool {
        !runTool("/usr/bin/pgrep", ["-f", "Docker Desktop.app/Contents/MacOS"]).isEmpty
    }

    private static func dockerAnswers() -> Bool {
        let p = Process()
        guard let docker = dockerCLIPath() else { return true }  // no CLI: nothing to ask
        p.executableURL = URL(fileURLWithPath: docker)
        p.arguments = ["version", "--format", "{{.Server.Version}}"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        killAfter(p, seconds: 5)
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}
