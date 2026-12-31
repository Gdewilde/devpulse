import Foundation
import ServiceManagement

// MARK: - App Preferences (persisted to UserDefaults)

class Preferences: ObservableObject {
    static let shared = Preferences()
    private let defaults = UserDefaults.standard

    // MARK: - General

    @Published var launchAtLogin: Bool {
        didSet {
            defaults.set(launchAtLogin, forKey: "launchAtLogin")
            updateLoginItem()
        }
    }

    @Published var refreshIntervalSec: Int {
        didSet { defaults.set(refreshIntervalSec, forKey: "refreshIntervalSec") }
    }

    @Published var showPercentInMenuBar: Bool {
        didSet { defaults.set(showPercentInMenuBar, forKey: "showPercentInMenuBar") }
    }

    @Published var showSwapInMenuBar: Bool {
        didSet { defaults.set(showSwapInMenuBar, forKey: "showSwapInMenuBar") }
    }

    // MARK: - Notifications

    @Published var notifyZombies: Bool {
        didSet { defaults.set(notifyZombies, forKey: "notifyZombies") }
    }

    @Published var notifyMemoryPressure: Bool {
        didSet { defaults.set(notifyMemoryPressure, forKey: "notifyMemoryPressure") }
    }

    @Published var memoryPressureThresholdPct: Int {
        didSet { defaults.set(memoryPressureThresholdPct, forKey: "memoryPressureThresholdPct") }
    }

    @Published var notifySwapGrowth: Bool {
        didSet { defaults.set(notifySwapGrowth, forKey: "notifySwapGrowth") }
    }

    // MARK: - Auto-Optimizer

    @Published var optimizerIntervalMin: Int {
        didSet { defaults.set(optimizerIntervalMin, forKey: "optimizerIntervalMin") }
    }

    @Published var zombieMinAgeMin: Int {
        didSet { defaults.set(zombieMinAgeMin, forKey: "zombieMinAgeMin") }
    }

    @Published var chromeWarnGB: Double {
        didSet { defaults.set(chromeWarnGB, forKey: "chromeWarnGB") }
    }

    @Published var autoKillZombies: Bool {
        didSet { defaults.set(autoKillZombies, forKey: "autoKillZombies") }
    }

    // MARK: - Memory Guardrail (anti swap-death)

    /// Master switch for the guardrail. When on, DevPulse reacts to the kernel's
    /// real memory-pressure signal and warns about the largest offender.
    @Published var memoryGuardrailEnabled: Bool {
        didSet { defaults.set(memoryGuardrailEnabled, forKey: "memoryGuardrailEnabled") }
    }

    /// Per-process RAM ceiling in GB. Any process group above this is flagged
    /// (and becomes the auto-kill target). 0 = no ceiling.
    @Published var procCeilingGB: Double {
        didSet { defaults.set(procCeilingGB, forKey: "procCeilingGB") }
    }

    /// When on, at CRITICAL kernel pressure the guardrail pauses agent jobs
    /// and ASKS before it restarts a daemon or kills an app (see
    /// PressurePlanner). It never kills without a yes. Key name kept for
    /// existing installs.
    @Published var guardrailAutoKill: Bool {
        didSet { defaults.set(guardrailAutoKill, forKey: "guardrailAutoKill") }
    }

    /// When the guardrail acts at critical pressure and the heaviest offender
    /// is an agent job (a process started by claude/codex…), SIGSTOP it
    /// instead of killing it. On by default: a paused job keeps its work and
    /// can be resumed; the guardrail escalates to kill only if pressure stays
    /// critical after the cooldown.
    @Published var guardrailPauseAgentJobs: Bool {
        didSet { defaults.set(guardrailPauseAgentJobs, forKey: "guardrailPauseAgentJobs") }
    }

    /// Resume what the guardrail paused when memory pressure is normal again.
    @Published var guardrailAutoResume: Bool {
        didSet { defaults.set(guardrailAutoResume, forKey: "guardrailAutoResume") }
    }

    /// Pause (SIGSTOP) the largest offender instead of killing it, for every
    /// process group, not only agent jobs. Off by default.
    @Published var guardrailPauseInsteadOfKill: Bool {
        didSet { defaults.set(guardrailPauseInsteadOfKill, forKey: "guardrailPauseInsteadOfKill") }
    }

    /// User-defined process/app names the guardrail must never kill, on top of
    /// the built-in protected set (system processes, editors, terminals).
    @Published var guardrailProtectedApps: [String] {
        didSet { defaults.set(guardrailProtectedApps, forKey: "guardrailProtectedApps") }
    }

    // MARK: - Learning

    @Published var learnSnapshotIntervalMin: Int {
        didSet { defaults.set(learnSnapshotIntervalMin, forKey: "learnSnapshotIntervalMin") }
    }

    @Published var learnExcludedApps: [String] {
        didSet { defaults.set(learnExcludedApps, forKey: "learnExcludedApps") }
    }

    // MARK: - Init

    init() {
        LegacyDefaults.migrateIfNeeded()
        let d = UserDefaults.standard

        // Register defaults
        d.register(defaults: [
            "launchAtLogin": false,
            "refreshIntervalSec": 5,
            "showPercentInMenuBar": true,
            "showSwapInMenuBar": true,
            "notifyZombies": true,
            "notifyMemoryPressure": true,
            "memoryPressureThresholdPct": 90,
            "notifySwapGrowth": true,
            "optimizerIntervalMin": 5,
            "zombieMinAgeMin": 30,
            "chromeWarnGB": 10.0,
            "autoKillZombies": true,
            "memoryGuardrailEnabled": true,
            "procCeilingGB": 0.0,
            "guardrailAutoKill": false,
            "guardrailPauseAgentJobs": true,
            "guardrailAutoResume": true,
            "guardrailPauseInsteadOfKill": false,
            "guardrailProtectedApps": [String](),
            "learnSnapshotIntervalMin": 5,
            "learnExcludedApps": [String](),
        ])

        self.launchAtLogin = d.bool(forKey: "launchAtLogin")
        self.refreshIntervalSec = d.integer(forKey: "refreshIntervalSec")
        self.showPercentInMenuBar = d.bool(forKey: "showPercentInMenuBar")
        self.showSwapInMenuBar = d.bool(forKey: "showSwapInMenuBar")
        self.notifyZombies = d.bool(forKey: "notifyZombies")
        self.notifyMemoryPressure = d.bool(forKey: "notifyMemoryPressure")
        self.memoryPressureThresholdPct = d.integer(forKey: "memoryPressureThresholdPct")
        self.notifySwapGrowth = d.bool(forKey: "notifySwapGrowth")
        self.optimizerIntervalMin = d.integer(forKey: "optimizerIntervalMin")
        self.zombieMinAgeMin = d.integer(forKey: "zombieMinAgeMin")
        self.chromeWarnGB = d.double(forKey: "chromeWarnGB")
        self.autoKillZombies = d.bool(forKey: "autoKillZombies")
        self.memoryGuardrailEnabled = d.bool(forKey: "memoryGuardrailEnabled")
        self.procCeilingGB = d.double(forKey: "procCeilingGB")
        self.guardrailAutoKill = d.bool(forKey: "guardrailAutoKill")
        self.guardrailAutoResume = d.bool(forKey: "guardrailAutoResume")
        self.guardrailPauseAgentJobs = d.bool(forKey: "guardrailPauseAgentJobs")
        self.guardrailPauseInsteadOfKill = d.bool(forKey: "guardrailPauseInsteadOfKill")
        self.guardrailProtectedApps = d.stringArray(forKey: "guardrailProtectedApps") ?? []
        self.learnSnapshotIntervalMin = d.integer(forKey: "learnSnapshotIntervalMin")
        self.learnExcludedApps = d.stringArray(forKey: "learnExcludedApps") ?? []
    }

    private func updateLoginItem() {
        if #available(macOS 13.0, *) {
            let service = SMAppService.mainApp
            do {
                if launchAtLogin {
                    try service.register()
                } else {
                    try service.unregister()
                }
            } catch {
                // Silently fail — user may not have granted permission
            }
        }
    }
}
