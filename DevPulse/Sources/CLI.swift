import Foundation

// MARK: - CLI Entry Point
//
// Single binary, dual-mode: when launched with a recognized subcommand, the
// app dispatches here and exits before NSApp setup. Otherwise it boots as
// the normal menu bar app.
//
// This is the GTM wedge against TUI tools — exposes the same intelligence
// the menu bar app has (zombies, idle dev servers, ports, AI memory budget)
// in a scriptable, JSON-emitting form usable from tmux/zellij/CI.

enum CLI {
    /// Recognized subcommand strings. If the first arg matches, run as CLI.
    static let subcommands: Set<String> = [
        "status", "processes", "zombies", "ports", "servers", "ai", "clean", "watch",
        "babysit", "route", "jobs", "pause", "resume", "budget", "disk", "prune", "size", "quarantine", "undo", "agent-files", "show", "dupes", "offenders", "rules", "worktrees", "churn", "writers", "timeline", "doctor", "chrome", "tabs", "onetab-import",
        "render-popover", "help", "--help", "-h", "version", "--version",
    ]

    /// Returns true if argv looks like a CLI invocation. The app's @main
    /// entry point checks this and exits via `run` before booting NSApp.
    ///
    /// Heuristics:
    ///   1. A recognized subcommand as the first arg → CLI.
    ///   2. argv[0] basename is "devpulse" (the lowercase symlink) → CLI.
    ///   3. stdout is a TTY (running in a terminal) → CLI.
    /// Otherwise we're launched as an app bundle and should boot NSApp.
    static func shouldRun(args: [String]) -> Bool {
        if args.count >= 2, subcommands.contains(args[1]) { return true }
        if let arg0 = args.first {
            let base = (arg0 as NSString).lastPathComponent
            if base == "devpulse" { return true }
        }
        if isatty(fileno(stdout)) != 0 { return true }
        return false
    }

    static func run(args: [String]) -> Int32 {
        let cmd = args.count >= 2 ? args[1] : "help"
        let flags = Array(args.dropFirst(2))
        let json = flags.contains("--json")

        if let code = stopForArguments(cmd, flags) { return code }

        switch cmd {
        case "status":            return runStatus(json: json)
        case "processes":         return runProcesses(flags: flags, json: json)
        case "zombies":           return runZombies(flags: flags, json: json)
        case "ports":             return runPorts(json: json)
        case "servers":           return runServers(flags: flags, json: json)
        case "ai":                return runAI(json: json, flags: flags)
        case "clean":             return runClean(flags: flags, json: json)
        case "watch":             return runWatch(flags: flags)
        case "babysit":           return runBabysit(flags: flags)
        case "route":             return runRoute(flags: flags, json: json)
        case "jobs":              return runJobs(json: json)
        case "pause":             return runPause(flags: flags, json: json)
        case "resume":            return runResume(flags: flags, json: json)
        case "budget":            return runBudget(flags: flags, json: json)
        case "disk":              return runDisk(flags: flags, json: json)
        case "prune":             return runPrune(flags: flags, json: json)
        case "size":              return runSize(flags: flags, json: json)
        case "quarantine":        return runQuarantine(flags: flags, json: json)
        case "undo":              return runUndo(flags: flags, json: json)
        case "agent-files":       return runAgentFiles(flags: flags, json: json)
        case "show":              return runShow(flags: flags, json: json)
        case "dupes":             return runDupes(flags: flags, json: json)
        case "offenders":         return runOffenders(flags: flags, json: json)
        case "rules":             return runRules(flags: flags, json: json)
        case "worktrees":         return runWorktrees(flags: flags, json: json)
        case "churn":             return runChurn(flags: flags, json: json)
        case "writers":           return runWriters(flags: flags, json: json)
        case "timeline":          return runTimeline(flags: flags, json: json)
        case "render-popover":    return runRenderPopover(flags: flags)
        case "chrome":            return runChrome(flags: flags, json: json)
        case "tabs":              return runTabs(flags: flags, json: json)
        case "onetab-import":     return runOneTabImport(flags: flags)
        case "doctor":            return runDoctor(flags: flags, json: json)
        case "version", "--version":
            print(versionString())
            return 0
        case "help", "--help", "-h":
            printHelp()
            return 0
        default:
            printHelp()
            return 1
        }
    }

    // MARK: - Commands

    /// The "gpu" object of `status --json` and `watch`.
    static func gpuJSON(_ gpu: GPUMemoryInfo) -> [String: Any] {
        var out: [String: Any] = ["allocatedMB": gpu.allocatedMB, "ceilingMB": gpu.recommendedMaxMB]
        if let load = gpu.loadPercent { out["loadPercent"] = load }
        return out
    }

    static func runStatus(json: Bool) -> Int32 {
        let stats = MemoryStats.current()
        let cpu = CPULoad()
        _ = cpu.next()
        Thread.sleep(forTimeInterval: 0.5)
        let cpuPercent = cpu.next()
        let gpu = getGPUMemoryInfo()
        let battery = getBatteryStats()
        let zombies = getZombieProcesses()
        let inactive = getInactiveDevServers()

        if json {
            var out: [String: Any] = [
                "memory": [
                    "totalGB": stats.totalGB,
                    "usedGB": stats.usedGB,
                    "freeGB": stats.freeGB,
                    "compressedGB": stats.compressedGB,
                    "swapGB": stats.swapUsedGB,
                    "usedPercent": stats.usedPercent,
                    "status": stats.status.rawValue,
                ],
                "zombies": [
                    "count": zombies.reduce(0) { $0 + $1.count },
                    "totalMB": zombies.reduce(0) { $0 + $1.totalMB },
                    "projects": zombies.map(\.project),
                ],
                "idleServers": [
                    "count": inactive.reduce(0) { $0 + $1.processes.count },
                    "totalMB": inactive.reduce(0) { $0 + $1.totalMB },
                    "projects": inactive.map(\.project),
                ],
            ]
            if let cpuPercent { out["cpu"] = ["loadPercent": cpuPercent] }
            if let gpu {
                out["gpu"] = gpuJSON(gpu)
            }
            if let b = battery {
                var bd: [String: Any] = [
                    "percent": b.percent,
                    "onAC": b.onAC,
                    "isCharging": b.isCharging,
                    "lowPowerMode": b.lowPowerMode,
                ]
                if let m = b.timeToEmptyMinutes { bd["timeToEmptyMinutes"] = m }
                out["battery"] = bd
            }
            printJSON(out)
            return 0
        }

        print(String(format: "memory  %.1f / %.1f GB  (%.0f%%)  [%@]",
                     stats.usedGB, stats.totalGB, stats.usedPercent, stats.status.rawValue))
        print(String(format: "swap    %.1f GB", stats.swapUsedGB))
        if let cpuPercent { print("cpu     load \(cpuPercent)%") }
        if let gpu {
            print(String(format: "gpu     %.1f / %.1f GB", gpu.allocatedGB, gpu.recommendedMaxGB)
                  + (gpu.loadPercent.map { "  load \($0)%" } ?? ""))
        }
        if let b = battery {
            let charge = b.onAC ? (b.isCharging ? "charging" : "AC") : "battery"
            var line = String(format: "battery %d%%  [%@]", b.percent, charge)
            if let m = b.timeToEmptyMinutes, m > 0 {
                line += "  \(m / 60)h \(m % 60)m to empty"
            }
            if b.lowPowerMode { line += "  · low-power mode" }
            print(line)
        }

        let zombieMB = zombies.reduce(0) { $0 + $1.totalMB }
        let zombieCount = zombies.reduce(0) { $0 + $1.count }
        if zombieCount > 0 {
            print("")
            print("⚠  \(zombieCount) zombie procs using \(formatMB(zombieMB)) — run: devpulse zombies --kill")
        }
        let idleMB = inactive.reduce(0) { $0 + $1.totalMB }
        let idleCount = inactive.reduce(0) { $0 + $1.processes.count }
        if idleCount > 0 {
            let projects = inactive.map(\.project).joined(separator: ", ")
            print("⚠  \(idleCount) idle dev servers using \(formatMB(idleMB)) — \(projects)")
        }
        return 0
    }

    /// Text cut and padded to a column. Not `String(format: "%s")`: that needs
    /// a C string and crashes with a Swift String.
    static func column(_ text: String, _ width: Int, right: Bool = false) -> String {
        let t = String(text.prefix(width))
        let pad = String(repeating: " ", count: width - t.count)
        return right ? pad + t : t + pad
    }

    static func runProcesses(flags: [String], json: Bool) -> Int32 {
        let limit = parseIntFlag(flags, name: "-n") ?? 8
        let procs = getTopProcesses(limit: limit)

        if json {
            let out = procs.map { p -> [String: Any] in
                [
                    "name": p.name,
                    "memoryMB": p.memoryMB,
                    "childCount": p.childCount,
                    "pids": p.pids,
                ]
            }
            printJSON(out)
            return 0
        }

        for p in procs {
            print(column(p.displayName, 25) + " " + column(formatMB(p.memoryMB), 8, right: true)
                  + "  (\(p.childCount) procs)")
            if let bd = p.breakdownSummary {
                print("    \(bd)")
            }
        }
        return 0
    }

    static func runZombies(flags: [String], json: Bool) -> Int32 {
        let minMB = parseIntFlag(flags, name: "--min-mb") ?? 0
        let zombies = getZombieProcesses().filter { $0.totalMB >= minMB }
        let shouldKill = flags.contains("--kill")

        if json {
            let out = zombies.map { z -> [String: Any] in
                [
                    "project": z.project,
                    "kind": z.kind.rawValue,
                    "count": z.count,
                    "totalMB": z.totalMB,
                    "pids": z.pids,
                ]
            }
            printJSON(out)
            return 0
        }

        if zombies.isEmpty {
            print("no zombies detected")
            return 0
        }

        for z in zombies {
            print(column(z.project, 20) + " " + column(z.kind.rawValue, 12) + " "
                  + column("\(z.count)", 5, right: true) + " procs  " + formatMB(z.totalMB))
        }
        let totalMB = zombies.reduce(0) { $0 + $1.totalMB }
        let totalCount = zombies.reduce(0) { $0 + $1.count }
        print("")
        print("total: \(totalCount) procs, \(formatMB(totalMB))")

        if shouldKill {
            let allPids = zombies.flatMap(\.pids)
            for pid in allPids { kill(pid, SIGTERM) }
            Thread.sleep(forTimeInterval: 2)
            for pid in allPids { kill(pid, SIGKILL) }
            print("killed \(allPids.count) procs (\(formatMB(totalMB)) reclaimed)")
        }
        return 0
    }

    static func runPorts(json: Bool) -> Int32 {
        let scan = scanListeningPorts()

        if json {
            let out: [String: Any] = [
                "ports": scan.ports.map { p in
                    [
                        "port": p.port,
                        "pid": p.pid,
                        "process": p.processName,
                        "project": p.project as Any,
                        "isDevPort": p.isDevPort,
                    ]
                },
                "conflicts": scan.conflicts.map { c in
                    [
                        "port": c.port,
                        "holders": c.holders.map(\.displayName),
                    ]
                },
                "systemConflicts": scan.systemConflicts.map { p in
                    ["port": p.port, "process": p.processName]
                },
            ]
            printJSON(out)
            return 0
        }

        if !scan.conflicts.isEmpty {
            print("conflicts:")
            for c in scan.conflicts {
                print("  :\(c.port)  \(c.holders.map(\.displayName).joined(separator: " vs "))")
            }
            print("")
        }
        if !scan.systemConflicts.isEmpty {
            print("system service on dev port:")
            for p in scan.systemConflicts {
                print("  :\(p.port)  \(p.processName)")
            }
            print("")
        }
        for p in scan.ports.filter(\.isDevPort) {
            let proj = p.project.map { " (\($0))" } ?? ""
            print(String(format: "  :%-5d  %@%@", p.port, p.processName, proj))
        }
        return 0
    }

    static func runAI(json: Bool, flags: [String] = []) -> Int32 {
        let monitor = OllamaMonitor()
        let status = monitor.getStatus()
        let gpu = getGPUMemoryInfo()
        let stats = MemoryStats.current()
        let budget = AIMemoryBudget.calculate(stats: stats, gpu: gpu, ollama: status)

        // Pre-flight predicate: agents pass --before-load <MB> and branch on
        // exit code. Exit 0 = fits, 1 = won't fit at all, 2 = fits after
        // unloading idle models. With --auto-clean, perform the cleanup
        // (unload idle Ollama models, kill zombies) and re-evaluate; the
        // final exit code reflects the post-cleanup state.
        if let beforeLoadMB = parseIntFlag(flags, name: "--before-load") {
            let autoClean = flags.contains("--auto-clean")
            let prediction = budget.predictLoadImpact(modelSizeMB: beforeLoadMB)
            let (code, verdict) = beforeLoadVerdict(prediction)

            // Auto-clean path: only useful if cleanup could help — we need
            // either reclaimable idle models or zombies to act on.
            if autoClean, code != 0 {
                // --auto-clean is the user's explicit opt-in for the zombie kill.
                let actions = autoCleanForLoad(
                    monitor: monitor,
                    ollama: status,
                    json: json,
                    killZombies: true
                )
                // Re-evaluate after cleanup.
                let stats2 = MemoryStats.current()
                let gpu2 = getGPUMemoryInfo()
                let ollama2 = monitor.getStatus()
                let budget2 = AIMemoryBudget.calculate(stats: stats2, gpu: gpu2, ollama: ollama2)
                let prediction2 = budget2.predictLoadImpact(modelSizeMB: beforeLoadMB)
                let (code2, verdict2) = beforeLoadVerdict(prediction2)

                if json {
                    var out: [String: Any] = [
                        "modelSizeMB": beforeLoadMB,
                        "autoClean": true,
                        "before": ["verdict": verdict, "exitCode": code, "description": prediction.description],
                        "actions": actions,
                        "after": [
                            "verdict": verdict2,
                            "exitCode": code2,
                            "description": prediction2.description,
                            "availableForAIMB": budget2.availableForAIMB,
                        ],
                    ]
                    out["exitCode"] = code2
                    out["verdict"] = verdict2
                    printJSON(out)
                } else {
                    print("before: \(prediction.description)")
                    for a in actions { print("  - \(a)") }
                    print("after:  \(prediction2.description)")
                }
                return code2
            }

            if json {
                var out: [String: Any] = [
                    "modelSizeMB": beforeLoadMB,
                    "verdict": verdict,
                    "exitCode": code,
                    "description": prediction.description,
                    "availableForAIMB": budget.availableForAIMB,
                    "reclaimableFromIdleMB": budget.reclaimableFromIdleMB,
                ]
                if let s = status, !s.idleModels.isEmpty {
                    out["unloadCandidates"] = s.idleModels.map { ["name": $0.name, "sizeMB": $0.sizeMB] }
                }
                printJSON(out)
            } else {
                print(prediction.description)
                if code == 2, let s = status {
                    let candidates = s.idleModels.map { "\($0.name) (\($0.sizeFormatted))" }.joined(separator: ", ")
                    if !candidates.isEmpty {
                        print("unload: \(candidates)")
                    }
                }
            }
            return code
        }

        if json {
            var out: [String: Any] = [
                "budget": [
                    "totalRAMMB": budget.totalRAMMB,
                    "gpuCeilingMB": budget.gpuCeilingMB,
                    "gpuAllocatedMB": budget.gpuAllocatedMB,
                    "ollamaModelsMB": budget.ollamaModelsMB,
                    "availableForAIMB": budget.availableForAIMB,
                    "reclaimableFromIdleMB": budget.reclaimableFromIdleMB,
                ],
            ]
            if let s = status {
                out["ollama"] = [
                    "running": s.isRunning,
                    "totalVRAMMB": s.totalVRAMMB,
                    "installedDiskMB": s.installedDiskMB,
                    "staleDiskMB": s.staleDiskMB,
                    "models": s.loadedModels.map { m in
                        [
                            "name": m.name,
                            "sizeMB": m.sizeMB,
                            "isIdle": m.isIdle,
                        ]
                    },
                    "installed": s.installedModels.map { m in
                        [
                            "name": m.name,
                            "sizeMB": m.sizeMB,
                            "quantization": m.quantization,
                            "parameterSize": m.parameterSize,
                            "daysSinceModified": m.daysSinceModified,
                        ]
                    },
                ]
            }
            printJSON(out)
            return 0
        }

        if let s = status, s.isRunning {
            print("ollama: \(s.loadedModels.count) loaded (\(s.totalVRAMFormatted) VRAM), \(s.installedModels.count) installed (\(s.installedDiskFormatted) disk)")
            for m in s.loadedModels {
                let idleMark = m.isIdle ? " (idle)" : ""
                print("  loaded   \(m.name)  \(m.sizeFormatted)\(idleMark)")
            }
            for m in s.unloadedInstalledModels {
                let staleMark = m.daysSinceModified >= 30 ? " (\(m.daysSinceModified)d old)" : ""
                print("  on-disk  \(m.name)  \(m.sizeFormatted)\(staleMark)")
            }
            print("")
        } else {
            print("ollama: not running")
            print("")
        }
        print("ai memory budget:")
        print("  available  \(formatMB(budget.availableForAIMB))")
        print("  reclaimable from idle  \(formatMB(budget.reclaimableFromIdleMB))")
        print("  gpu allocated  \(formatMB(budget.gpuAllocatedMB)) / \(formatMB(budget.gpuCeilingMB))")
        return 0
    }

    static func runClean(flags: [String], json: Bool) -> Int32 {
        let dryRun = flags.contains("--dry-run")

        if dryRun {
            let scan = scanAllCleanups()
            let artifacts = scanDevArtifacts()
            if json {
                let out: [String: Any] = [
                    "dryRun": true,
                    "derivedDataStaleMB": scan.derivedData.staleMB,
                    "spotlightIssueCount": scan.spotlightIssues.issueCount,
                    "dockerCacheMB": scan.dockerCache.totalMB,
                    "totalReclaimableMB": scan.totalReclaimableMB,
                    "devArtifactStaleMB": artifacts.staleMB,
                ]
                printJSON(out)
                return 0
            }
            print("would reclaim:")
            print("  stale DerivedData       \(formatMB(scan.derivedData.staleMB))")
            print("  spotlight fixes         \(scan.spotlightIssues.issueCount) dirs")
            print("  docker reclaimable      \(formatMB(scan.dockerCache.totalMB))")
            print("  stale dev artifacts     \(formatMB(artifacts.staleMB))")
            print("  ─────────")
            print("  total                   \(formatMB(scan.totalReclaimableMB + artifacts.staleMB))")
            print("")
            print("rerun without --dry-run to apply")
            return 0
        }

        // Zombies die only with an explicit --kill, as in `devpulse zombies --kill`.
        let result = runQuickClean(killZombies: flags.contains("--kill"))
        if json {
            let out: [String: Any] = [
                "freedMB": result.totalFreedMB,
                "actions": result.results.map { ["action": $0.action, "freedMB": $0.freedMB, "detail": $0.detail] },
            ]
            printJSON(out)
            return 0
        }
        for r in result.results {
            print("\(r.action): \(r.detail) (\(formatMB(r.freedMB)))")
        }
        print("")
        print("freed: \(result.freedFormatted)")
        return 0
    }

    // MARK: - Watch (streaming NDJSON)

    static func runWatch(flags: [String]) -> Int32 {
        let interval = parseIntFlag(flags, name: "--interval") ?? 15
        let monitor = OllamaMonitor()

        // Line-buffered stdout so each tick reaches the consumer immediately.
        setlinebuf(stdout)

        // Clean exit on SIGINT/SIGTERM so callers can pipe into agents.
        signal(SIGINT) { _ in exit(0) }
        signal(SIGTERM) { _ in exit(0) }

        while true {
            let stats = MemoryStats.current()
            let gpu = getGPUMemoryInfo()
            let zombies = getZombieProcesses()
            let inactive = getInactiveDevServers()
            let ollama = monitor.getStatus()
            let battery = getBatteryStats()
            let budget = AIMemoryBudget.calculate(stats: stats, gpu: gpu, ollama: ollama)

            var batteryDict: [String: Any]? = nil
            if let b = battery {
                var d: [String: Any] = [
                    "percent": b.percent,
                    "onAC": b.onAC,
                    "isCharging": b.isCharging,
                    "lowPowerMode": b.lowPowerMode,
                ]
                if let m = b.timeToEmptyMinutes { d["timeToEmptyMinutes"] = m }
                batteryDict = d
            }

            let tick: [String: Any] = [
                "ts": ISO8601DateFormatter().string(from: Date()),
                "memory": [
                    "usedGB": stats.usedGB,
                    "totalGB": stats.totalGB,
                    "swapGB": stats.swapUsedGB,
                    "usedPercent": stats.usedPercent,
                    "status": stats.status.rawValue,
                ],
                "gpu": gpu.map(gpuJSON) as Any,
                "battery": batteryDict as Any,
                "zombies": [
                    "count": zombies.reduce(0) { $0 + $1.count },
                    "totalMB": zombies.reduce(0) { $0 + $1.totalMB },
                ],
                "idleServers": [
                    "count": inactive.reduce(0) { $0 + $1.processes.count },
                    "totalMB": inactive.reduce(0) { $0 + $1.totalMB },
                ],
                "ai": [
                    "availableForAIMB": budget.availableForAIMB,
                    "reclaimableFromIdleMB": budget.reclaimableFromIdleMB,
                    "ollamaModelsMB": budget.ollamaModelsMB,
                ],
            ]

            // Single-line JSON (NDJSON), not pretty-printed.
            if let data = try? JSONSerialization.data(withJSONObject: tick, options: [.sortedKeys]),
               let line = String(data: data, encoding: .utf8) {
                print(line)
            }

            Thread.sleep(forTimeInterval: TimeInterval(interval))
        }
    }

    // MARK: - Babysit (long-run watchdog)
    //
    // Built for the literal "70B model on an 11-hour transatlantic flight"
    // pattern: long-running local AI workload, no internet, intermittent
    // power. Babysit watches free VRAM + battery, auto-cleans when pressure
    // builds, and emits NDJSON events the caller can checkpoint on.

    static func runBabysit(flags: [String]) -> Int32 {
        let interval = parseIntFlag(flags, name: "--interval") ?? 30
        let durationMin = parseIntFlag(flags, name: "--duration")
        // Free VRAM threshold (MB). Below this we trigger auto-clean.
        let targetFreeMB = parseIntFlag(flags, name: "--target-free-mb") ?? 2048
        let json = flags.contains("--json")
        // Kill zombies only with the user's explicit yes (--kill), like
        // `zombies --kill` and `clean --kill`. Without it, babysit only
        // unloads idle models and reports the zombies it found.
        let killZombies = flags.contains("--kill")

        setlinebuf(stdout)
        signal(SIGINT) { _ in exit(0) }
        signal(SIGTERM) { _ in exit(0) }

        let monitor = OllamaMonitor()
        let started = Date()
        var ticks = 0
        var cleanupRuns = 0
        var totalReclaimedMB = 0

        // Session log: always write NDJSON to the standard path so the
        // menu bar app's Babysit Dashboard can replay sessions, regardless
        // of whether --json was passed for stdout.
        let sessionLogURL = BabysitSessionStore.newSessionLogURL(startedAt: started)
        let sessionLogHandle = BabysitSessionStore.openSessionLog(at: sessionLogURL)

        func emit(event: String, payload: [String: Any]) {
            var p = payload
            p["ts"] = ISO8601DateFormatter().string(from: Date())
            p["event"] = event

            // Always write to the session log (one NDJSON line per event).
            if let data = try? JSONSerialization.data(withJSONObject: p, options: [.sortedKeys]),
               let line = String(data: data, encoding: .utf8),
               let lineData = (line + "\n").data(using: .utf8) {
                sessionLogHandle?.write(lineData)
            }

            // Stdout: JSON or human-readable depending on flag.
            if json {
                if let data = try? JSONSerialization.data(withJSONObject: p, options: [.sortedKeys]),
                   let line = String(data: data, encoding: .utf8) {
                    print(line)
                }
            } else {
                let stamp = ISO8601DateFormatter().string(from: Date())
                let detail = payload.map { "\($0)=\($1)" }.sorted().joined(separator: " ")
                print("[\(stamp)] \(event)  \(detail)")
            }
        }

        emit(event: "started", payload: [
            "intervalSec": interval,
            "targetFreeMB": targetFreeMB,
            "durationMin": durationMin as Any,
            "killZombies": killZombies,
        ])

        while true {
            ticks += 1
            let stats = MemoryStats.current()
            let gpu = getGPUMemoryInfo()
            let ollama = monitor.getStatus()
            let battery = getBatteryStats()
            let budget = AIMemoryBudget.calculate(stats: stats, gpu: gpu, ollama: ollama)

            var pressureReasons: [String] = []
            if budget.availableForAIMB < targetFreeMB {
                pressureReasons.append("free<\(targetFreeMB)MB")
            }
            if let b = battery, !b.onAC, b.percent <= 20 {
                pressureReasons.append("battery<=20%")
            }
            if stats.swapUsedGB > 10 {
                pressureReasons.append("swap>10GB")
            }

            emit(event: "tick", payload: [
                "tickNum": ticks,
                "availableForAIMB": budget.availableForAIMB,
                "swapGB": stats.swapUsedGB,
                "memUsedPercent": Int(stats.usedPercent),
                "batteryPercent": battery?.percent as Any,
                "onAC": battery?.onAC as Any,
                "pressure": pressureReasons.joined(separator: ","),
            ])

            // Trigger auto-clean only when there's something to reclaim and
            // we're under pressure. Avoid noise on healthy ticks.
            let zombies = getZombieProcesses()
            let canReclaim = (ollama?.hasIdleModels ?? false) || !zombies.isEmpty
            if !pressureReasons.isEmpty && canReclaim {
                let plan = zombieCleanupPlan(zombies, killAllowed: killZombies)
                let actions = autoCleanForLoad(
                    monitor: monitor, ollama: ollama, json: json, killZombies: killZombies
                )
                cleanupRuns += 1

                let after = MemoryStats.current()
                let afterGPU = getGPUMemoryInfo()
                let afterBudget = AIMemoryBudget.calculate(stats: after, gpu: afterGPU, ollama: monitor.getStatus())
                let reclaimed = afterBudget.availableForAIMB - budget.availableForAIMB
                if reclaimed > 0 { totalReclaimedMB += reclaimed }

                emit(event: "cleanup", payload: [
                    "reasons": pressureReasons.joined(separator: ","),
                    "actions": actions,
                    "reclaimedMB": max(reclaimed, 0),
                    "availableForAIMB": afterBudget.availableForAIMB,
                    "zombieProcs": plan.procCount,
                    "zombieMB": plan.totalMB,
                    "zombiesKilled": plan.kill,
                ])
            }

            // Duration cap.
            if let mins = durationMin, Date().timeIntervalSince(started) >= TimeInterval(mins * 60) {
                emit(event: "done", payload: [
                    "ticks": ticks,
                    "cleanupRuns": cleanupRuns,
                    "totalReclaimedMB": totalReclaimedMB,
                    "elapsedMin": Int(Date().timeIntervalSince(started) / 60),
                ])
                return 0
            }

            Thread.sleep(forTimeInterval: TimeInterval(interval))
        }
    }

    // MARK: - Route (hybrid local + cloud)
    //
    // Single-call routing decision for hybrid AI agents. Caller passes
    // hints (--task, --privacy-only, --max-latency-ms, --prefer); CLI
    // returns local/cloud/either with a reason. Exit codes let agents
    // branch in shell without parsing.

    static func runRoute(flags: [String], json: Bool) -> Int32 {
        let taskRaw = parseStringFlag(flags, name: "--task") ?? "unknown"
        let task = RoutingPolicy.TaskClass(rawValue: taskRaw) ?? .unknown
        let modelSizeMB = parseIntFlag(flags, name: "--model-size-mb")
        let privacyOnly = flags.contains("--privacy-only")
        let maxLatencyMs = parseIntFlag(flags, name: "--max-latency-ms")
        let preferRaw = parseStringFlag(flags, name: "--prefer")
        let prefer = preferRaw.flatMap { RoutingPolicy.Request.Preference(rawValue: $0) }

        // Snapshot capacity if we have a model size to evaluate against.
        var budget: AIMemoryBudget? = nil
        if modelSizeMB != nil {
            let stats = MemoryStats.current()
            let gpu = getGPUMemoryInfo()
            let ollama = OllamaMonitor().getStatus()
            budget = AIMemoryBudget.calculate(stats: stats, gpu: gpu, ollama: ollama)
        }

        let request = RoutingPolicy.Request(
            taskClass: task,
            modelSizeMB: modelSizeMB,
            privacyOnly: privacyOnly,
            maxLatencyMs: maxLatencyMs,
            prefer: prefer
        )
        let outcome = RoutingPolicy.decide(request, budget: budget)

        if json {
            var out: [String: Any] = [
                "decision": outcome.decision.rawValue,
                "reason": outcome.reason,
                "exitCode": outcome.exitCode,
                "task": task.rawValue,
            ]
            if let m = modelSizeMB { out["modelSizeMB"] = m }
            if let b = budget {
                out["availableForAIMB"] = b.availableForAIMB
                out["reclaimableFromIdleMB"] = b.reclaimableFromIdleMB
            }
            printJSON(out)
        } else {
            print(outcome.decision.rawValue)
            print("# \(outcome.reason)")
        }
        return outcome.exitCode
    }

    static func parseStringFlag(_ flags: [String], name: String) -> String? {
        guard let idx = flags.firstIndex(of: name), idx + 1 < flags.count else { return nil }
        return flags[idx + 1]
    }

    /// Map a load prediction to a CLI exit code + short verdict tag.
    /// 0 = fits, 1 = won't fit, 2 = fits after unloading idle models, 3 = tight.
    static func beforeLoadVerdict(_ p: LoadPrediction) -> (code: Int32, verdict: String) {
        switch p {
        case .comfortable:     return (0, "fits")
        case .tight:           return (3, "tight")
        case .fitsAfterUnload: return (2, "fits-after-unload")
        case .willNotFit:      return (1, "wont-fit")
        }
    }

    /// What to do with zombie procs during an auto-clean. DevPulse never
    /// kills a process without the user's yes: `kill` is true only when the
    /// caller passed an explicit opt-in flag and there is something to kill.
    struct ZombieCleanupPlan: Equatable {
        let pids: [Int32]
        let procCount: Int
        let totalMB: Int
        let kill: Bool
        /// Human-readable action line, or nil when there are no zombies.
        let action: String?
    }

    static func zombieCleanupPlan(_ zombies: [ZombieGroup], killAllowed: Bool) -> ZombieCleanupPlan {
        let pids = zombies.flatMap(\.pids)
        let totalMB = zombies.reduce(0) { $0 + $1.totalMB }
        guard !pids.isEmpty else {
            return ZombieCleanupPlan(pids: [], procCount: 0, totalMB: 0, kill: false, action: nil)
        }
        let action = killAllowed
            ? "killed \(pids.count) zombie procs (\(formatMB(totalMB)) reclaimed)"
            : "found \(pids.count) zombie procs (\(formatMB(totalMB))), not killed: pass --kill to kill them"
        return ZombieCleanupPlan(pids: pids, procCount: pids.count, totalMB: totalMB,
                                 kill: killAllowed, action: action)
    }

    /// Perform the safe cleanup actions before loading a large model:
    /// unload idle Ollama models and, only when `killZombies` is true (the
    /// user's explicit opt-in), kill orphaned dev procs. Returns
    /// human-readable action strings for reporting back to the caller.
    static func autoCleanForLoad(
        monitor: OllamaMonitor,
        ollama: OllamaStatus?,
        json: Bool,
        killZombies: Bool
    ) -> [String] {
        var actions: [String] = []
        var freed = false

        // 1. Unload idle Ollama models (frees VRAM directly).
        if let s = ollama {
            for model in s.idleModels {
                if monitor.unloadModel(model.name) {
                    freed = true
                    actions.append("unloaded idle ollama model: \(model.name) (\(model.sizeFormatted))")
                }
            }
        }

        // 2. Zombie procs (orphaned dev tools, stale LSPs, watchers):
        // kill only with the user's opt-in, else report them.
        let plan = zombieCleanupPlan(getZombieProcesses(), killAllowed: killZombies)
        if plan.kill {
            for pid in plan.pids { kill(pid, SIGTERM) }
            Thread.sleep(forTimeInterval: 1)
            for pid in plan.pids { kill(pid, SIGKILL) }
        }
        if let action = plan.action { actions.append(action) }

        // Give the kernel a moment to reflect freed memory before re-eval.
        if freed || plan.kill {
            Thread.sleep(forTimeInterval: 1)
        }

        return actions
    }

    // MARK: - Helpers

    static func printHelp() {
        print("""
        devpulse — system intelligence for developers

        usage: devpulse <command> [flags]

        commands:
          status                       overall: memory, swap, GPU, top issues
          processes [-n N]             top memory consumers grouped by app
          zombies [--kill] [--min-mb N]  orphaned procs / stale LSPs / watchers
          ports                        listening dev ports + conflicts
          servers [--days N] [--stop [PORT]]
                                       dev servers older than a day, with the
                                       memory they hold (swap included); --stop
                                       ends all that have no open connection
          ai [--before-load <MB>]      Ollama + AI memory budget; pre-flight check
                                       add --auto-clean to unload idle models and
                                       kill zombies, then re-evaluate
          clean [--dry-run] [--kill]   reclaim DerivedData / docker / dev caches (--kill: zombies too)
          watch [--interval SECS]      stream NDJSON ticks (default 15s)
          babysit [--target-free-mb N] [--duration MIN] [--kill] [--json]
                                       long-run watchdog: unloads idle models when
                                       VRAM/battery/swap cross thresholds and
                                       reports zombies (--kill: kill them too)
          route [--task X] [--model-size-mb N] [--privacy-only]
                [--max-latency-ms N] [--prefer cost|quality|latency]
                                       hybrid local/cloud routing decision.
                                       Exits 0=local, 1=cloud, 2=either, 3=can't
          jobs                         heavy processes started by agent CLIs
                                       (claude, codex…), grouped per session
          pause <pid|name>             SIGSTOP a process and its children
                                       (never system procs, terminals/editors,
                                       DevPulse, or an agent CLI itself)
          resume <pid|name|all>        SIGCONT what was paused
          budget [--cpu N] [--mem 8G] [--swap-max 80%|8G] [--idle 5m]
                 [--wait] [--timeout 2h] [--interval 30s]
                                       admission check before heavy work.
                                       Exits 0=fits, 1=doesn't, 2=timed out
          disk [--clean] [--node-modules] [--test-builds]
                                       free disk space and quick wins; --clean
                                       deletes only the safe ones (package
                                       caches, Docker build cache, old DerivedData);
                                       add --node-modules for ones idle 30+ days,
                                       --test-builds for old test builds
                                       (.cache/test-builds) in idle projects
          prune [--clean] [--only a,b] each tool's own cache prune (docker, pnpm,
                                       uv, brew, npm, yarn, bun, go, pip,
                                       simulators); skips a tool that is
                                       working; --clean runs them and measures
          size <path>…                 what a folder uses, and what deleting it
                                       frees at least (APFS clones counted once)
          quarantine <path>…           move to ~/.devpulse-quarantine (a rename,
                                       no copy); deleted after 7 days.
                     [--list] [--purge [--days N]]
          undo [id]                    move a quarantine entry back (default:
                                       the newest)
          agent-files [--clean] [--old-sessions] [--orca] [--days N]
                                       Claude Code temp files, old Codex and
                                       Grok session logs, large tool databases;
                                       --clean moves the safe ones to the
                                       quarantine
          dupes [path…] [--min-mb N] [--clone]
                                       identical files of 100 MB or more;
                                       --clone makes each copy an APFS clone
                                       (files stay; the space is shared)
          show <pid|words>             bring an agent session forward: its Orca
                                       terminal, or the app that started it
          doctor                       one list: memory, swap room, disk and time
                                       to full, fseventsd, file changes, Docker,
                                       repeat offenders. Exits 1 when to act
          chrome setup|status          set up the DevPulse Tabs extension; see
                                       which Chrome profiles are connected
          tabs [--suspend] [--hours N] Chrome tabs not used for 2 h; --suspend
                                       discards them (history stays)
               [--saved] [--export FILE]
                                       open the saved tabs, or write them to a
                                       backup file
          onetab-import [FILE]         OneTab "Export URLs" text (clipboard,
                        [--bookmarks]  file or stdin) or a backup file to the
                                       saved tabs, or to Chrome bookmarks
          offenders [--days N]         processes that keep causing memory or
                                       disk trouble, with the usual fix
          worktrees [--clean] [--all]  git worktrees under ~/Apps that are merged
                    [--thin-snapshots] or idle and fully committed; --clean
                                       removes them (branches stay);
                                       --thin-snapshots frees the space now
          writers [--seconds N]        programs that write most to the disk
          churn [--hours N]            folders with the most file changes, and
                                       the hours in which fseventsd grew
          timeline [--hours N] [--png FILE] [--dark]
                                       memory, swap, free disk and DevPulse's
                                       events; --png saves the chart
          rules [--remove NAME]        actions DevPulse does without asking,
                                       because you chose "Always" in a prompt
          version                      print version

        global flags:
          --json             emit machine-readable output

        exit codes (--before-load):
          0 fits  •  1 won't fit  •  2 fits after unloading idle  •  3 tight

        examples:
          devpulse status --json | jq .memory.usedGB
          devpulse zombies --json --min-mb 100
          devpulse ai --before-load 8000 || devpulse zombies --kill
          devpulse ai --before-load 42000 --auto-clean --json
          devpulse watch --interval 30 | your-agent
          devpulse babysit --duration 660 --json > flight.log
          devpulse route --task autocomplete --max-latency-ms 100  # → exit 0 (local)
          devpulse route --task complex-reasoning --prefer quality # → exit 1 (cloud)
          devpulse jobs --json | jq '.sessions[].jobs[].label'
          devpulse pause python && devpulse resume all
          devpulse budget --cpu 6 --mem 8G --wait --timeout 2h && python heavy.py
        """)
    }

    static func versionString() -> String {
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String { return v }
        // Started through the ~/.local/bin/devpulse symlink: Bundle.main looks
        // next to the symlink. Read the Info.plist of the real app.
        if let v = appBundle()?.infoDictionary?["CFBundleShortVersionString"] as? String { return v }
        return "dev"
    }

    /// The .app that holds this executable, after symlinks.
    static func appBundle() -> Bundle? {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var buf = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&buf, &size) == 0 else { return nil }
        var url = URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath()
        while url.path != "/" {
            if url.pathExtension == "app" { return Bundle(url: url) }
            url.deleteLastPathComponent()
        }
        return nil
    }

    static func parseIntFlag(_ flags: [String], name: String) -> Int? {
        guard let idx = flags.firstIndex(of: name), idx + 1 < flags.count else { return nil }
        return Int(flags[idx + 1])
    }

    static func formatMB(_ mb: Int) -> String {
        mb >= 1024 ? String(format: "%.1f GB", Double(mb) / 1024) : "\(mb) MB"
    }

    static func printJSON(_ obj: Any) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: data, encoding: .utf8) else { return }
        print(str)
    }
}
