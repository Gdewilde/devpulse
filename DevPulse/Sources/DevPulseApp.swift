import SwiftUI
import AppKit
import UserNotifications

// MARK: - App Entry Point

@main
struct DevPulseEntry {
    static func main() {
        // Dual-mode binary: when invoked with a recognized subcommand,
        // dispatch to the CLI and exit before NSApp setup.
        let args = CommandLine.arguments
        // Chrome starts this binary as the native messaging host of the
        // DevPulse Tabs extension, with the extension's origin as argument.
        if ChromeExtension.isHostLaunch(args: args) {
            exit(ChromeHost.run())
        }
        if CLI.shouldRun(args: args) {
            exit(CLI.run(args: args))
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

// MARK: - App Delegate

class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var refreshTimer: Timer?
    private let appState = AppState()
    private let ramAdvisor = RAMAdvisor()
    private var lastSnapshotTime: Date = .distantPast
    private var reportPanel: NSPanel?
    private var eventMonitor: Any?
    private let autoOptimizer = AutoOptimizer()
    private let memoryGuardrail = MemoryGuardrail(prefs: Preferences.shared)
    private let diskWatch = DiskWatch()
    private let timelineStore = TimelineStore()
    /// GPU load samples since the last timeline snapshot; the snapshot stores their average.
    private var gpuLoadSamples: [Int] = []
    private let cpuLoad = CPULoad()
    private let diskWriters = DiskWriters()
    private let swapTracker = SwapTracker()
    private let ollamaMonitor = OllamaMonitor()
    private var activePull: OllamaPullManager?
    private var previousZombiePids: Set<Int32> = []
    private var lastStatus: HealthStatus?
    private var lastHeavyCalcTime: Date = .distantPast
    private var lastDiskScanTime: Date = .distantPast
    private let diskScanInterval = PerformanceTuning.diskScanInterval
    private var lastProfileLearningTime: Date = .distantPast
    private let profileLearningInterval = PerformanceTuning.profileLearningInterval

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        // Popover
        popover = NSPopover()
        popover.contentSize = NSSize(width: 360, height: 560)
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(
            rootView: PopoverView(state: appState, onAction: { [weak self] action in
                self?.handleAction(action)
            })
        )

        // Status bar button
        if let button = statusItem.button {
            button.action = #selector(togglePopover)
            button.target = self
        }

        updateStatusBar()
        appState.battery = getBatteryStats()
        refreshData()

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.appState.stats = MemoryStats.current()
            self?.appState.battery = getBatteryStats()
            self?.appState.updateSwapTrend()
            self?.swapTracker.record(swapGB: self?.appState.stats.swapUsedGB ?? 0)
            self?.updateStatusBar()
            self?.refreshData(fromTimer: true)
        }

        // Detect local AI runtimes once at launch (presentation-neutral CTAs)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let runtimes = LocalAIRuntimes.detect()
            DispatchQueue.main.async { self?.appState.localAIRuntimes = runtimes }
        }

        // Start auto-optimizer
        autoOptimizer.appState = appState
        autoOptimizer.start()

        // Start memory guardrail (anti swap-death). Self-gates on preferences,
        // so it stays running but no-ops when the user disables it.
        memoryGuardrail.appState = appState
        memoryGuardrail.start()
        diskWatch.appState = appState
        diskWatch.seed(from: timelineStore.getSnapshots(hours: 6))
        diskWatch.start()
        ChurnWatch.shared.start()
        refreshTimelineChart()

        // Fetch SSD health once (slow operation)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let health = getSSDHealth()
            DispatchQueue.main.async { self?.appState.ssdHealth = health }
        }

        // Check for updates
        checkForUpdates()

        // Global hotkey: Cmd+Shift+M for RAM Report
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.modifierFlags.contains([.command, .shift]) && event.charactersIgnoringModifiers == "m" {
                DispatchQueue.main.async { self?.showRAMReport() }
            }
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.modifierFlags.contains([.command, .shift]) && event.charactersIgnoringModifiers == "m" {
                DispatchQueue.main.async { self?.showRAMReport() }
                return nil
            }
            return event
        }
    }

    // MARK: - Status Bar

    private func updateStatusBar() {
        guard let button = statusItem.button else { return }
        let stats = appState.stats

        // Only regenerate icon when health status changes
        if stats.status != lastStatus {
            lastStatus = stats.status

            let symbolName = stats.status.icon
            let tint: NSColor
            switch stats.status {
            case .healthy:  tint = .systemGreen
            case .warning:  tint = .systemOrange
            case .critical: tint = .systemRed
            }

            if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: stats.status.label) {
                let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
                let configured = image.withSymbolConfiguration(config) ?? image
                configured.isTemplate = false
                let colored = configured.copy() as! NSImage
                colored.lockFocus()
                tint.set()
                NSRect(origin: .zero, size: colored.size).fill(using: .sourceAtop)
                colored.unlockFocus()
                button.image = colored
                button.imagePosition = .imageLeading
            }
        }

        let swapSuffix = appState.swapTrend == .stable ? "" : " \(appState.swapTrend.rawValue)"
        button.title = " \(Int(stats.usedPercent))%\(swapSuffix)"
        button.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
    }

    // MARK: - Data Refresh

    /// Tasks of earlier refreshes that have not finished. A task that hangs
    /// (a `docker` call when Docker Desktop hangs) is not started again
    /// until it ends, so hung calls cannot pile up.
    private let refreshTasks = RefreshTasks()
    private var refreshInFlightSince: Date?
    private var refreshPending = false

    private func refreshData(fromTimer: Bool = false) {
        // One refresh at a time. If a refresh waits forever for all its
        // tasks, one hung `docker stats` stops every refresh, and calls pile up.
        // A refresh asked for while one runs (after a kill or a cleanup)
        // runs when that one ends. A timer tick is dropped: under memory
        // pressure refreshes take long, and must not run back to back.
        if let since = refreshInFlightSince, Date().timeIntervalSince(since) < 60 {
            if !fromTimer { refreshPending = true }
            return
        }
        refreshInFlightSince = Date()
        let tasks = refreshTasks
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }

            // Gather data in parallel
            let group = DispatchGroup()
            let lock = NSLock()
            var done = Set<String>()
            var procs: [ProcessInfo_Memory] = []
            var zombies: [ZombieGroup] = []
            var docker: DockerStats?
            var chrome: ChromeStats?
            var chromeTabs: [ChromeTab]?
            var inactive: [InactiveServerGroup] = []
            var gpu: GPUMemoryInfo?
            var ollama: OllamaStatus?
            var agentJobs: AgentJobsReport = .empty
            var pausedPids: Set<Int32> = []
            var agentSessions: [PressurePlanner.AgentSessionUsage] = []

            func run(_ name: String, _ work: @escaping () -> Void) {
                guard tasks.begin(name) else { return }
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    work()
                    lock.lock(); done.insert(name); lock.unlock()
                    tasks.end(name)
                    group.leave()
                }
            }

            run("processes") { let v = getTopProcesses(limit: 8); lock.lock(); procs = v; lock.unlock() }
            run("zombies") { let v = getZombieProcesses(); lock.lock(); zombies = v; lock.unlock() }
            run("docker") { let v = getDockerStats(); lock.lock(); docker = v; lock.unlock() }
            run("chrome") {
                let v = getChromeStats()
                let t = ChromeBridge.hosts().isEmpty ? nil : ChromeBridge.listTabs(timeout: 2)
                lock.lock(); chrome = v; chromeTabs = t; lock.unlock()
            }
            run("dev servers") { let v = getInactiveDevServers(); lock.lock(); inactive = v; lock.unlock() }
            run("gpu") { let v = getGPUMemoryInfo(); lock.lock(); gpu = v; lock.unlock() }
            run("ollama") { let v = self.ollamaMonitor.getStatus(); lock.lock(); ollama = v; lock.unlock() }
            run("agent jobs") {
                let rows = readPSTable()
                let j = getAgentJobs(rows: rows), p = PauseController.pausedPids()
                let s = getAgentSessionUsage(rows: rows)
                let w = self.diskWriters.sample(rows: rows)
                DispatchQueue.main.async { if self.appState.diskWriters != w { self.appState.diskWriters = w } }
                lock.lock(); agentJobs = j; pausedPids = p; agentSessions = s; lock.unlock()
            }

            if group.wait(timeout: .now() + 20) == .timedOut {
                let late = tasks.running.sorted().joined(separator: ", ")
                appendGuardrailLog("Refresh: no answer in 20 s from \(late) — kept their old values")
            }
            lock.lock()
            let finished = done
            let (procsNow, zombiesNow, dockerNow, chromeNow, inactiveNow, gpuNow, ollamaNow, jobsNow, pausedNow) =
                (procs, zombies, docker, chrome, inactive, gpu, ollama, agentJobs, pausedPids)
            let sessionsNow = agentSessions
            let tabsNow = chromeTabs
            lock.unlock()

            DispatchQueue.main.async {
                self.applyRefresh(finished: finished, procs: procsNow, zombies: zombiesNow, docker: dockerNow,
                                  chrome: chromeNow, inactive: inactiveNow, gpu: gpuNow, ollama: ollamaNow,
                                  agentJobs: jobsNow, pausedPids: pausedNow, agentSessions: sessionsNow,
                                  chromeTabs: tabsNow)
                self.refreshInFlightSince = nil
                if self.refreshPending {
                    self.refreshPending = false
                    self.refreshData()
                }
            }
        }
    }

    /// Put the refresh results on screen. A task that did not finish keeps
    /// its old value. Runs on main.
    private func applyRefresh(finished: Set<String>, procs procsIn: [ProcessInfo_Memory], zombies zombiesIn: [ZombieGroup],
                              docker dockerIn: DockerStats?, chrome chromeIn: ChromeStats?,
                              inactive inactiveIn: [InactiveServerGroup], gpu gpuIn: GPUMemoryInfo?,
                              ollama ollamaIn: OllamaStatus?, agentJobs agentJobsIn: AgentJobsReport,
                              pausedPids pausedIn: Set<Int32>,
                              agentSessions sessionsIn: [PressurePlanner.AgentSessionUsage],
                              chromeTabs tabsIn: [ChromeTab]?) {
        let procs = finished.contains("processes") ? procsIn : appState.processes
        let zombies = finished.contains("zombies") ? zombiesIn : appState.zombies
        let docker = finished.contains("docker") ? dockerIn : appState.dockerStats
        let chrome = finished.contains("chrome") ? chromeIn : appState.chromeStats
        let inactive = finished.contains("dev servers") ? inactiveIn : appState.inactiveServers
        let gpu = finished.contains("gpu") ? gpuIn : appState.gpuMemory
        let ollama = finished.contains("ollama") ? ollamaIn : appState.ollamaStatus
        let agentJobs = finished.contains("agent jobs") ? agentJobsIn : appState.agentJobs
        let pausedPids = finished.contains("agent jobs") ? pausedIn : appState.pausedPids
        let agentSessions = finished.contains("agent jobs") ? sessionsIn : appState.agentSessions
        let chromeTabs = finished.contains("chrome") ? tabsIn : appState.chromeTabs
        do {
            // electron depends on procs
            let electron = getElectronStats(processes: procs)
            let stats = self.appState.stats

            do {
                if gpu != self.appState.gpuMemory {
                    self.appState.gpuMemory = gpu
                }
                if let load = self.cpuLoad.next() { self.appState.cpuLoadPercent = load }
                if finished.contains("gpu"), let load = gpu?.loadPercent { self.gpuLoadSamples.append(load) }
                self.appState.ollamaStatus = ollama
                self.appState.aiMemoryBudget = AIMemoryBudget.calculate(
                    stats: stats, gpu: gpu, ollama: ollama
                )
                self.appState.claudeRouting = ClaudeRoutingDetector.detect()
                self.appState.processes = procs
                if agentJobs != self.appState.agentJobs { self.appState.agentJobs = agentJobs }
                if pausedPids != self.appState.pausedPids { self.appState.pausedPids = pausedPids }
                if agentSessions != self.appState.agentSessions { self.appState.agentSessions = agentSessions }
                if chromeTabs != self.appState.chromeTabs { self.appState.chromeTabs = chromeTabs }
                self.appState.zombies = zombies
                self.notifyNewZombies(zombies)
                self.appState.dockerStats = docker
                self.appState.electronStats = electron
                self.appState.chromeStats = chrome
                self.appState.inactiveServers = inactive

                // Record snapshot every 60s
                if Date().timeIntervalSince(self.lastSnapshotTime) >= 60 {
                    let zombieMB = zombies.reduce(0) { $0 + $1.totalMB }
                    let dockerWasteMB = docker?.wasteMB ?? 0
                    let electronWasteMB = electron?.duplicateWasteMB ?? 0
                    let inactiveMB = inactive.reduce(0) { $0 + $1.totalMB }
                    self.ramAdvisor.recordSnapshot(
                        stats: stats,
                        zombieMB: zombieMB,
                        dockerWasteMB: dockerWasteMB,
                        electronWasteMB: electronWasteMB,
                        inactiveServerMB: inactiveMB
                    )
                    self.lastSnapshotTime = Date()

                    // Timeline: record snapshot and detect events
                    self.timelineStore.recordSnapshot(stats: stats, topProcess: procs.first,
                                                      diskFreeMB: currentDiskStatus()?.freeMB,
                                                      gpuLoadPercent: TimelineStore.average(self.gpuLoadSamples))
                    self.gpuLoadSamples.removeAll()
                    self.refreshTimelineChart()
                    self.timelineStore.detectEvents(stats: stats, dockerRunning: docker?.isRunning ?? false)
                }

                // Heavy calculations only every 30s
                if Date().timeIntervalSince(self.lastHeavyCalcTime) >= 30 {
                    self.appState.verdict = self.ramAdvisor.getVerdict()
                    self.appState.modelResults = self.ramAdvisor.checkModels()
                    self.appState.appRecommendations = getAppRecommendations(processes: procs)
                    self.lastHeavyCalcTime = Date()
                }

                // Detect current session profile (cheap — just compares running app names)
                self.appState.detectedProfile = self.appState.sessionProfileManager.detectCurrentProfile()

                // Learning: recordSnapshot serializes the full history JSON and writes
                // to disk; detectPatterns is O(n^3) over running apps per snapshot.
                // Throttle to every 5 min and run off main.
                if Date().timeIntervalSince(self.lastProfileLearningTime) >= self.profileLearningInterval {
                    self.lastProfileLearningTime = Date()
                    let manager = self.appState.sessionProfileManager
                    DispatchQueue.global(qos: .utility).async { [weak self] in
                        manager.recordSnapshot()
                        guard manager.learnModeEnabled else { return }
                        let patterns = manager.detectPatterns()
                        DispatchQueue.main.async {
                            self?.appState.learnedPatterns = patterns
                        }
                    }
                }

                // Disk scans (du -sk on node_modules, Ollama models, caches, DerivedData)
                // are expensive — run on first refresh and then every 30 min.
                // Ports are cheaper (lsof) but bundled here so they refresh together.
                if Date().timeIntervalSince(self.lastDiskScanTime) >= self.diskScanInterval {
                    self.lastDiskScanTime = Date()
                    DispatchQueue.global(qos: .utility).async { [weak self] in
                        let scan = scanAllCleanups()
                        let ports = scanListeningPorts()
                        let oldServers = getOldDevServers()
                        let artifacts = scanDevArtifacts()
                        DispatchQueue.main.async {
                            self?.appState.cleanupScan = scan
                            self?.appState.portScan = ports
                            self?.appState.oldDevServers = oldServers
                            self?.appState.devArtifactScan = artifacts
                        }
                    }
                }
            }
        }
    }

    // MARK: - Zombie Notifications

    private func notifyNewZombies(_ zombies: [ZombieGroup]) {
        let currentPids = Set(zombies.flatMap(\.pids))
        let newPids = currentPids.subtracting(previousZombiePids)
        previousZombiePids = currentPids

        guard !newPids.isEmpty else { return }

        // Find the groups that contain new pids
        let newGroups = zombies.filter { group in
            group.pids.contains { newPids.contains($0) }
        }
        let newCount = newPids.count
        let newMB = newGroups.reduce(0) { $0 + $1.totalMB }
        let memStr = newMB >= 1024
            ? String(format: "%.1f GB", Double(newMB) / 1024)
            : "\(newMB) MB"

        // Build description
        var parts: [String] = []
        let orphanCount = newGroups.filter { $0.kind == .orphan }.reduce(0) { $0 + $1.count }
        let lspCount = newGroups.filter { $0.kind == .staleLSP }.reduce(0) { $0 + $1.count }
        let watcherCount = newGroups.filter { $0.kind == .staleWatcher }.reduce(0) { $0 + $1.count }
        if orphanCount > 0 { parts.append("\(orphanCount) orphaned") }
        if lspCount > 0 { parts.append("\(lspCount) stale LSP") }
        if watcherCount > 0 { parts.append("\(watcherCount) stale watcher") }
        let detail = parts.joined(separator: ", ")

        let projects = Set(newGroups.map(\.project)).joined(separator: ", ")

        let content = UNMutableNotificationContent()
        content.title = "\(newCount) zombie processes using \(memStr)"
        content.body = "\(detail) from \(projects). Open DevPulse to kill them."
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "devpulse-zombie-\(Date().timeIntervalSince1970)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Popover

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    // MARK: - Action Handler

    private func handleAction(_ action: AppAction) {
        switch action {
        case .quit(let proc):
            guard let bundleName = proc.appBundleName else { return }
            popover.performClose(nil)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let script = "tell application \"\(bundleName)\" to quit"
                let osa = Process()
                osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                osa.arguments = ["-e", script]
                try? osa.run()
                osa.waitUntilExit()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.refreshData() }
            }

        case .forceQuit(let proc):
            popover.performClose(nil)
            guard UserPrompt.confirm(
                title: "Force quit \(proc.name)?",
                message: "\(proc.displayName) uses \(proc.memoryFormatted). Force quit ends it at once: unsaved work in it is lost.",
                action: "Force Quit"
            ) else { return }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                for pid in proc.pids { kill(pid, SIGKILL) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.refreshData() }
            }

        case .pauseProcesses(let pids, let label):
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let result = PauseController.pause(roots: pids, label: label)
                let msg: String
                if result.stopped.isEmpty {
                    let why = result.refused.first.map { "\($0.name): \($0.reason)" } ?? "process gone"
                    msg = "Didn't pause \(label) — \(why)"
                } else {
                    let skipped = result.refused.isEmpty ? "" : " (skipped \(result.refused.count) protected)"
                    msg = "Paused \(label): \(result.stopped.count) process\(result.stopped.count == 1 ? "" : "es")\(skipped)"
                }
                DispatchQueue.main.async {
                    self?.appState.pauseMessage = msg
                    self?.refreshData()
                }
            }

        case .resumeProcesses(let pids, let label):
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let resumed = PauseController.resume(roots: pids)
                DispatchQueue.main.async {
                    self?.appState.pauseMessage = resumed.isEmpty
                        ? "Nothing to resume for \(label)"
                        : "Resumed \(label)"
                    self?.refreshData()
                }
            }

        case .killPids(let pids, let label):
            guard UserPrompt.confirm(
                title: "Kill \(label)?",
                message: "This ends \(pids.count) process\(pids.count == 1 ? "" : "es"). Unsaved work in them is lost.",
                action: "Kill"
            ) else { return }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                terminateThenKill(pids)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.refreshData() }
            }

        case .suspendIdleTabs:
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let msg: String
                if let tabs = ChromeBridge.listTabs() {
                    let idle = TabSuspend.candidates(tabs)
                    if idle.isEmpty {
                        msg = "No idle tabs: every tab was used in the last \(TabSuspend.idleText(TabSuspend.defaultIdleSec))"
                    } else {
                        let before = getChromeStats()?.totalMemoryMB ?? 0
                        let r = ChromeBridge.discard(idle)
                        let after = TabSuspend.settledChromeMB() ?? before
                        msg = "Suspended \(r.done) tabs. Chrome uses \(formatMB(max(0, before - after))) less. History stays; a click reloads a tab."
                        appendGuardrailLog("Suspended \(r.done) idle Chrome tabs from the popover (\(r.failed) refused)")
                    }
                } else {
                    msg = "Chrome is not connected. Set up tab suspend from the Chrome row."
                }
                DispatchQueue.main.async {
                    self?.appState.pauseMessage = msg
                    self?.refreshData()
                }
            }

        case .setupChromeTabs:
            popover.performClose(nil)
            do {
                try ChromeSetup.install()
                let dir = ChromeExtension.extensionDir.path
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(dir, forType: .string)
                if UserPrompt.confirm(
                    title: "Load the DevPulse Tabs extension",
                    message: "1. In chrome://extensions, turn on Developer mode (top right).\n2. Click \u{201C}Load unpacked\u{201D}, press Cmd-Shift-G, paste (the folder path is on the clipboard) and click Select.\n\nThe extension has no site access and cannot read pages. It lets DevPulse suspend tabs you do not use, with Chrome\u{2019}s own discard: history stays.",
                    action: "Open Chrome"
                ) {
                    CLI.openExtensionsPage()
                }
            } catch {
                appState.pauseMessage = "Tab suspend setup failed: \(error.localizedDescription)"
            }

        case .endAgentSessions(let chosen, let idleOnly):
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let sessions = AgentRoom.stillToEnd(chosen, now: getAgentSessionUsage(), idleOnly: idleOnly)
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard !sessions.isEmpty else {
                        self.appState.pauseMessage = "Ended nothing: the sessions work again or are gone"
                        self.refreshData()
                        return
                    }
                    let text = AgentRoom.endConfirmText(sessions)
                    guard UserPrompt.confirm(title: text.title, message: text.message,
                                             action: sessions.count == 1 ? "End session" : "End sessions") else { return }
                    let pids = sessions.flatMap(\.pids)
                    let names = sessions.map(AgentRoom.title).joined(separator: ", ")
                    appendGuardrailLog("Ended agent sessions from the popover: \(names)")
                    DispatchQueue.global(qos: .userInitiated).async {
                        terminateThenKill(pids)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.refreshData() }
                    }
                }
            }

        case .showReport:
            popover.performClose(nil)
            showRAMReport()

        case .removeWorktrees:
            popover.performClose(nil)
            removeWorktrees()

        case .showChurn:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("devpulse churn", forType: .string)
            appState.lastGuardrailEvent = "Copied \"devpulse churn\": paste it in a terminal to see which folders change most"

        case .showTimeline:
            popover.performClose(nil)
            showTimelinePanel()

        case .showBabysitDashboard:
            popover.performClose(nil)
            showBabysitDashboard()

        case .fullCheck:
            popover.performClose(nil)
            if let scriptPath = Bundle.main.path(forResource: "mem-check", ofType: "sh") {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                p.arguments = ["-a", "Terminal", scriptPath]
                try? p.run()
            }

        case .autoFix:
            popover.performClose(nil)
            if let scriptPath = Bundle.main.path(forResource: "mem-check", ofType: "sh") {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                p.arguments = ["-a", "Terminal", scriptPath, "--args", "--fix"]
                try? p.run()
            }

        case .restartHungDocker:
            let alert = NSAlert()
            alert.messageText = "Restart Docker Desktop?"
            alert.informativeText = "Docker Desktop does not answer. A hung app that watches files can make fseventsd keep its events in memory. "
                + "DevPulse asks Docker Desktop to quit. If it does not quit in 60 seconds, DevPulse stops its processes. Then it starts Docker Desktop again. Running containers stop."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Restart Docker Desktop")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            appendGuardrailLog("User chose: restart hung Docker Desktop")
            restartDockerVM { [weak self] _, message in
                notifyUser(title: "Docker Desktop", body: message)
                self?.appState.lastGuardrailEvent = message
                self?.refreshData()
            }

        case .restartDockerVM:
            guard UserPrompt.confirm(
                title: "Restart Docker Desktop?",
                message: "DevPulse asks Docker Desktop to quit. If it does not quit in 60 seconds, DevPulse stops its processes. Then it starts Docker Desktop again. Running containers stop.",
                action: "Restart Docker Desktop"
            ) else { return }
            restartDockerVM { [weak self] success, message in
                if success { self?.refreshData() }
            }

        case .quickClean:
            // Quick Clean also kills zombies: ask about that part first.
            var killZombies = false
            let zombies = appState.zombies
            if !zombies.isEmpty {
                let count = zombies.reduce(0) { $0 + $1.count }
                let mb = zombies.reduce(0) { $0 + $1.totalMB }
                let size = mb >= 1024 ? String(format: "%.1f GB", Double(mb) / 1024) : "\(mb) MB"
                let alert = NSAlert()
                alert.messageText = "Also kill \(count) zombie process\(count == 1 ? "" : "es")?"
                alert.informativeText = "Quick Clean can also kill dev processes with no parent session (\(size)): " +
                    zombies.map(\.project).joined(separator: ", ") + "."
                alert.alertStyle = .warning
                alert.addButton(withTitle: "Clean and Kill Zombies")
                alert.addButton(withTitle: "Clean Only")
                alert.addButton(withTitle: "Cancel")
                switch alert.runModal() {
                case .alertFirstButtonReturn: killZombies = true
                case .alertSecondButtonReturn: killZombies = false
                default: return
                }
            }
            appState.isCleaningUp = true
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let result = runQuickClean(killZombies: killZombies,
                                           approvedZombiePids: Set(zombies.flatMap(\.pids)))
                DispatchQueue.main.async {
                    self?.appState.lastCleanupResult = result
                    self?.appState.isCleaningUp = false
                    self?.refreshData()
                }
            }

        case .toggleAutoOptimizer:
            appState.autoOptimizerEnabled.toggle()
            if appState.autoOptimizerEnabled {
                autoOptimizer.start()
            } else {
                autoOptimizer.stop()
            }

        case .openURL(let urlString):
            if let url = URL(string: urlString) {
                NSWorkspace.shared.open(url)
            }

        case .copyToClipboard(let text):
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)

        case .chromeTaskManager:
            popover.performClose(nil)
            DispatchQueue.global(qos: .userInitiated).async {
                let script = """
                tell application "Google Chrome" to activate
                delay 0.3
                tell application "System Events"
                    key code 53 using shift down
                end tell
                """
                let osa = Process()
                osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                osa.arguments = ["-e", script]
                try? osa.run()
                osa.waitUntilExit()
            }

        case .chromeMemorySaver:
            popover.performClose(nil)
            DispatchQueue.global(qos: .userInitiated).async {
                let script = """
                tell application "Google Chrome"
                    activate
                    open location "chrome://settings/performance"
                end tell
                """
                let osa = Process()
                osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                osa.arguments = ["-e", script]
                try? osa.run()
                osa.waitUntilExit()
            }

        case .confirmSwitchProfile(let profile):
            let runningApps = NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular }
            let runningNames = Set(runningApps.compactMap { $0.localizedName })
            let profileAppSet = Set(profile.apps)
            let toClose = runningNames.subtracting(profileAppSet).subtracting(["Finder", "DevPulse"]).sorted()
            let toLaunch = profileAppSet.subtracting(runningNames).sorted()
            appState.pendingSwitchProfile = profile
            appState.appsToClose = toClose
            appState.appsToLaunch = toLaunch

        case .executeSwitchProfile(let profile):
            appState.pendingSwitchProfile = nil
            appState.isSwitchingProfile = true
            appState.profileSwitchResult = nil
            popover.performClose(nil)
            appState.sessionProfileManager.switchTo(profile) { [weak self] msg in
                self?.appState.profileSwitchResult = msg
                self?.appState.isSwitchingProfile = false
                self?.appState.detectedProfile = self?.appState.sessionProfileManager.detectCurrentProfile()
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                    self?.appState.profileSwitchResult = nil
                }
            }

        case .cancelSwitchProfile:
            appState.pendingSwitchProfile = nil
            appState.appsToClose = []
            appState.appsToLaunch = []

        case .showSettings:
            popover.performClose(nil)
            showSettingsPanel()

        case .addProfile(let profile):
            appState.sessionProfileManager.addProfile(profile)
            appState.objectWillChange.send()

        case .deleteProfile(let id):
            appState.sessionProfileManager.deleteProfile(id: id)
            appState.objectWillChange.send()

        case .updateProfile(let profile):
            appState.sessionProfileManager.updateProfile(profile)
            appState.objectWillChange.send()

        case .toggleLearnMode:
            appState.sessionProfileManager.learnModeEnabled.toggle()
            appState.objectWillChange.send()

        case .acceptLearnedPattern(let pattern):
            let profile = SessionProfile(
                id: pattern.id,
                name: pattern.suggestedName,
                apps: pattern.apps,
                estimatedRAMGB: Double(pattern.apps.count) * 2,
                icon: pattern.suggestedIcon,
                isBuiltIn: false
            )
            appState.sessionProfileManager.addProfile(profile)
            appState.learnedPatterns.removeAll { $0.id == pattern.id }
            appState.objectWillChange.send()

        case .dismissLearnedPattern(let pattern):
            appState.learnedPatterns.removeAll { $0.id == pattern.id }

        case .ollamaUnloadModel(let name):
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                _ = self?.ollamaMonitor.unloadModel(name)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.refreshData() }
            }

        case .ollamaUnloadAll:
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                _ = self?.ollamaMonitor.unloadAllModels()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.refreshData() }
            }

        case .ollamaLoadModel(let name):
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                _ = self?.ollamaMonitor.loadModel(name)
                DispatchQueue.main.async { self?.refreshData() }
            }

        case .ollamaDeleteModel(let name):
            let alert = NSAlert()
            alert.messageText = "Delete \(name)?"
            alert.informativeText = "This removes the model from disk. You can re-pull it later with `ollama pull \(name)`."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Delete")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    _ = self?.ollamaMonitor.deleteModel(name)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.refreshData() }
                }
            }

        case .ollamaPullModel(let slug):
            // One pull at a time. If a pull is already running, ignore.
            if activePull != nil { break }
            let manager = OllamaPullManager(
                modelName: slug,
                baseURL: "http://127.0.0.1:11434"
            ) { [weak self] state in
                guard let self = self else { return }
                self.appState.ollamaPull = state
                if state.isComplete {
                    self.activePull = nil
                    // Refresh installed-list to surface the new model.
                    self.refreshData()
                    // Auto-clear the success row after a short delay.
                    if state.error == nil {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                            if self.appState.ollamaPull?.modelName == state.modelName,
                               self.appState.ollamaPull?.isComplete == true {
                                self.appState.ollamaPull = nil
                            }
                        }
                    }
                }
            }
            activePull = manager
            manager.start()

        case .ollamaCancelPull:
            activePull?.cancel()
            activePull = nil

        case .ollamaDeleteStale:
            let stale = appState.ollamaStatus?.staleInstalledModels ?? []
            guard !stale.isEmpty else { break }
            let alert = NSAlert()
            let totalMB = stale.reduce(0) { $0 + $1.sizeMB }
            let totalStr = totalMB >= 1024 ? String(format: "%.1f GB", Double(totalMB) / 1024) : "\(totalMB) MB"
            alert.messageText = "Delete \(stale.count) stale model\(stale.count == 1 ? "" : "s")?"
            alert.informativeText = "Reclaims \(totalStr) by removing models unused for 30+ days:\n\n" +
                stale.map { "• \($0.name) (\($0.sizeFormatted))" }.joined(separator: "\n")
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Delete All")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    for m in stale {
                        _ = self?.ollamaMonitor.deleteModel(m.name)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.refreshData() }
                }
            }

        case .killPort(let pid, let label):
            guard UserPrompt.confirm(
                title: "Kill \(label)?",
                message: "This ends the process that holds the port (pid \(pid)). Unsaved work in it is lost.",
                action: "Kill"
            ) else { return }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                killPortProcess(pid)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.refreshData() }
            }

        case .stopDevServers(let servers):
            let one = servers.count == 1
            let list = servers.prefix(12).map { "• \($0.project) \($0.portText), \(formatElapsed($0.ageSec)), \(formatMB($0.memoryMB))\($0.inUse ? ", in use now" : "")" }
            let more = servers.count > 12 ? "\n…and \(servers.count - 12) more" : ""
            guard !servers.isEmpty, UserPrompt.confirm(
                title: one ? "Stop the dev server in \(servers[0].project)?" : "Stop \(servers.count) dev servers?",
                message: list.joined(separator: "\n") + more + "\n\nYour files stay. You can start a server again from its folder.",
                action: "Stop"
            ) else { return }
            appState.isStoppingDevServers = true
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                stopDevServers(servers)
                let left = getOldDevServers()
                let ports = scanListeningPorts()
                DispatchQueue.main.async {
                    self?.appState.oldDevServers = left
                    self?.appState.portScan = ports
                    self?.appState.isStoppingDevServers = false
                    self?.refreshData()
                }
            }

        case .showAgentSession(let s):
            SessionLink.show(s)

        case .cleanArtifacts(let artifacts):
            let text = devArtifactCleanText(artifacts)
            guard UserPrompt.confirm(title: text.title, message: text.message, action: "Delete") else { return }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let busy = WorktreeScanner.processWorkingFolders()
                if busy == nil {
                    appendGuardrailLog("Clean folders: nothing deleted, lsof gave no answer")
                    notifyUser(title: "No folder deleted",
                               body: "DevPulse could not check which folders are in use. Try again in a minute.")
                }
                _ = cleanDevArtifacts(devArtifactsNotInUse(artifacts, workingFolders: busy))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.refreshData() }
            }

        case .debugWeeklySummary:
            ramAdvisor.debugTriggerWeeklySummary()

        case .quitApp:
            NSApplication.shared.terminate(nil)
        }
    }

    // MARK: - Settings Panel

    private var settingsPanel: NSPanel?

    private func showSettingsPanel() {
        if let existing = settingsPanel {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 460),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "DevPulse Settings"
        panel.isFloatingPanel = true
        panel.center()

        let settingsView = SettingsView(
            state: appState,
            prefs: Preferences.shared,
            onAction: { [weak self] action in
                self?.handleAction(action)
            }
        )
        panel.contentView = NSHostingView(rootView: settingsView)
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsPanel = panel
    }

    // MARK: - Update Check

    private func checkForUpdates() {
        guard let url = URL(string: "https://api.github.com/repos/Gdewilde/devpulse/releases/latest") else { return }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 10

        URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tagName = json["tag_name"] as? String,
                  let htmlURL = json["html_url"] as? String else { return }

            let version = tagName.hasPrefix("v") ? String(tagName.dropFirst()) : tagName
            DispatchQueue.main.async {
                self?.appState.latestVersion = version
                self?.appState.latestReleaseURL = htmlURL
            }
        }.resume()
    }

    // MARK: - Babysit Dashboard

    private var babysitPanel: NSPanel?

    private func showBabysitDashboard() {
        if let existing = babysitPanel {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "Babysit Dashboard"
        panel.isFloatingPanel = false
        panel.center()
        panel.contentView = NSHostingView(rootView: BabysitDashboardView())
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        babysitPanel = panel
    }

    // MARK: - Worktrees

    /// Confirm, then remove the worktrees that can go and thin the local
    /// snapshots. Runs from a click in the popover.
    private func removeWorktrees() {
        let watch = diskWatch
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let report = WorktreeScanner.cached(maxAge: 3600)
            let snapshots = localSnapshotCount()
            DispatchQueue.main.async {
                guard let self = self, !report.removable.isEmpty else { return }
                let byRepo = Dictionary(grouping: report.removable, by: { ($0.repo as NSString).lastPathComponent })
                    .map { "\($0.key) \($0.value.count)" }.sorted().joined(separator: ", ")
                var msg = "Remove \(report.removable.count) worktrees (\(formatMB(report.removableMB))): \(byRepo).\n\n"
                msg += "Each one is merged or idle, with all work in commits. The branches stay: only the checkout folders go. Ignored files other than caches and build output match the main checkout. DevPulse checks each one again just before it goes."
                if snapshots > 0 {
                    msg += "\n\nDevPulse also thins the Time Machine local snapshots, so that the space comes back now. The backups on your backup disk stay."
                }
                guard UserPrompt.confirm(title: "Remove old worktrees?", message: msg,
                                         action: "Remove \(report.removable.count) Worktrees") else { return }
                DispatchQueue.global(qos: .userInitiated).async {
                    let r = WorktreeCleaner.clean(report)
                    let thinned = snapshots > 0 && !r.removed.isEmpty && thinLocalSnapshots()
                    var text = "Removed \(r.removed.count) worktrees (\(formatMB(r.freedMB)))"
                    if !r.failed.isEmpty { text += ", kept \(r.failed.count) (changed files or in use)" }
                    if thinned { text += ", local snapshots thinned" }
                    appendGuardrailLog("User chose clean — \(text)")
                    notifyUser(title: "Worktrees removed", body: text + ".")
                    watch.rescanWorktrees()
                    DispatchQueue.main.async { self.appState.lastGuardrailEvent = text }
                }
            }
        }
    }

    // MARK: - Timeline Panel

    private var timelinePanel: NSPanel?
    private let timelineQueue = DispatchQueue(label: "devpulse.timeline", qos: .utility)

    /// Read the last 24 hours and the guardrail events for the chart.
    func refreshTimelineChart() {
        // The SQLite connection is used on the main thread only.
        dispatchPrecondition(condition: .onQueue(.main))
        let points = timelineStore.getSnapshots(hours: 24)
        let ram = appState.stats.totalGB
        timelineQueue.async { [weak self] in
            let marks = GuardrailLogEvents.load(since: Date().addingTimeInterval(-24 * 3600))
            let data = TimelineChartData.build(points: points, marks: marks, totalRAMGB: ram)
            DispatchQueue.main.async {
                if self?.appState.timelineChart != data { self?.appState.timelineChart = data }
            }
        }
    }

    private func showTimelinePanel() {
        if let existing = timelinePanel {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 600),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "DevPulse Timeline"
        panel.isFloatingPanel = true
        panel.center()
        refreshTimelineChart()
        panel.contentView = NSHostingView(rootView: TimelinePanelView(state: appState))
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        timelinePanel = panel
    }

    // MARK: - RAM Report Panel

    @objc private func showRAMReport() {
        if let existing = reportPanel {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 640),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "DevPulse RAM Report"
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.center()

        let scrollView = NSScrollView(frame: panel.contentView!.bounds)
        scrollView.autoresizingMask = [.width, .height]
        scrollView.hasVerticalScroller = true

        let textView = NSTextView(frame: scrollView.bounds)
        textView.isEditable = false
        textView.isSelectable = true
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 24, height: 24)
        textView.backgroundColor = .textBackgroundColor

        let report = buildReportText()
        textView.textStorage?.setAttributedString(report)

        scrollView.documentView = textView
        panel.contentView = scrollView

        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        reportPanel = panel
    }

    private func buildReportText() -> NSAttributedString {
        let result = NSMutableAttributedString()
        let stats = appState.stats

        func heading(_ text: String) {
            result.append(NSAttributedString(string: "\(text)\n", attributes: [
                .font: NSFont.systemFont(ofSize: 20, weight: .bold),
                .foregroundColor: NSColor.labelColor
            ]))
        }
        func subheading(_ text: String) {
            result.append(NSAttributedString(string: "\n\(text)\n", attributes: [
                .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
                .foregroundColor: NSColor.labelColor
            ]))
        }
        func body(_ text: String) {
            result.append(NSAttributedString(string: "\(text)\n", attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor
            ]))
        }
        func mono(_ text: String) {
            result.append(NSAttributedString(string: "\(text)\n", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor.labelColor
            ]))
        }

        heading("RAM Report")
        body("Generated \(DateFormatter.localizedString(from: Date(), dateStyle: .long, timeStyle: .short))")

        subheading("System Memory")
        mono("\(String(format: "%.0f", stats.usedGB)) / \(String(format: "%.0f", stats.totalGB)) GB used (\(Int(stats.usedPercent))%)")
        mono("Free: \(String(format: "%.1f", stats.freeGB)) GB  Compressed: \(String(format: "%.1f", stats.compressedGB)) GB  Swap: \(String(format: "%.1f", stats.swapUsedGB)) GB")
        mono("Memory pressure: \(stats.pressureLevel.label)")
        if let event = appState.lastGuardrailEvent {
            mono("Guardrail: \(event)")
        }

        if let gpu = appState.gpuMemory {
            subheading("GPU / Unified Memory (for Local AI)")
            if let load = gpu.loadPercent { mono("GPU load:            \(load)%") }
            mono("GPU allocated:       \(gpu.allocatedFormatted)")
            mono("Recommended max:     \(String(format: "%.1f GB", gpu.recommendedMaxGB))")
            mono("Available for AI:    \(gpu.availableForAIFormatted)")
        }

        if let verdict = appState.verdict {
            subheading("Verdict: \(verdict.headline)")
            body(verdict.detail)

            let w = verdict.waste
            if w.totalMB > 0 {
                subheading("Waste Breakdown")
                if w.zombieMB > 0 { mono("  Zombie processes:     \(w.zombieMB) MB") }
                if w.dockerMB > 0 { mono("  Docker overhead:      \(w.dockerMB) MB") }
                if w.electronMB > 0 { mono("  Electron duplicates:  \(w.electronMB) MB") }
                if w.inactiveServerMB > 0 { mono("  Idle dev servers:     \(w.inactiveServerMB) MB") }
                mono("  Total reclaimable:    \(w.totalMB) MB")
            }
        }

        subheading("Top Processes")
        for proc in appState.processes {
            mono("  \(proc.displayName.padding(toLength: 24, withPad: " ", startingAt: 0)) \(proc.memoryFormatted)")
        }

        if !appState.modelResults.isEmpty {
            subheading("Can I Run AI Models?")
            for r in appState.modelResults.prefix(15) {
                let icon: String
                switch r.feasibility {
                case .runsGreat:   icon = "+"
                case .runsOk:      icon = "~"
                case .afterCleanup: icon = "o"
                case .tooHeavy:    icon = "x"
                }
                let ramGB = r.bestQuant.ramRequiredMB / 1024
                mono("  \(icon) \(r.model.name.padding(toLength: 22, withPad: " ", startingAt: 0)) \(r.bestQuant.level.padding(toLength: 8, withPad: " ", startingAt: 0)) \(ramGB) GB")
            }
        }

        return result
    }
}

/// The names of refresh tasks that run now. Thread-safe.
final class RefreshTasks {
    private let lock = NSLock()
    private var names = Set<String>()

    /// False when the task from an earlier refresh still runs.
    func begin(_ name: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return names.insert(name).inserted
    }

    func end(_ name: String) {
        lock.lock(); defer { lock.unlock() }
        names.remove(name)
    }

    var running: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return names
    }
}
