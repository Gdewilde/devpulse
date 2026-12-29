import Foundation
import Combine

/// Shared observable state for the SwiftUI popover view.
class AppState: ObservableObject {
    @Published var stats = MemoryStats.current()
    @Published var processes: [ProcessInfo_Memory] = []
    @Published var zombies: [ZombieGroup] = []
    @Published var dockerStats: DockerStats? = nil
    @Published var electronStats: ElectronStats? = nil
    @Published var chromeStats: ChromeStats? = nil
    @Published var inactiveServers: [InactiveServerGroup] = []
    @Published var verdict: RAMVerdict? = nil
    /// CPU load since the refresh before, 0 to 100.
    @Published var cpuLoadPercent: Int? = nil
    @Published var modelResults: [ModelCheckResult] = []
    @Published var swapTrend: SwapTrend = .stable

    enum SwapTrend: String {
        case rising = "↑"
        case falling = "↓"
        case stable = ""
    }

    @Published var autoOptimizerEnabled: Bool = true
    @Published var optimizerStats: OptimizerImpact = OptimizerImpact()

    // Memory guardrail (anti swap-death)
    @Published var lastGuardrailEvent: String? = nil
    @Published var guardrailKills: Int = 0

    // Disk watch: free space on the data volume (swap lives there too).
    @Published var diskFreeMB: Int? = nil
    @Published var diskLevel: DiskLevel = .ok
    @Published var worktreeSummary: WorktreeSummary? = nil
    @Published var topChurn: ChurnTop? = nil
    /// The folder that grew most in the last 2 hours (1 GB or more).
    /// The programs that wrote most to the disk in the last hour.
    @Published var diskWriters: [DiskWriter] = []
    @Published var topGrowth: FolderGrowth? = nil
    /// Hours until the disk is full at the current rate; nil when it does not fill fast.
    @Published var diskHoursUntilFull: Double? = nil
    @Published var timelineChart: TimelineChartData? = nil

    // Agent jobs + pause state (v1.8)
    @Published var agentJobs: AgentJobsReport = .empty
    /// Each agent CLI session with its memory, CPU and idle time.
    @Published var agentSessions: [PressurePlanner.AgentSessionUsage] = []
    /// Chrome tabs from the DevPulse Tabs extension. nil: not connected.
    @Published var chromeTabs: [ChromeTab]? = nil
    /// Pids DevPulse paused that are still stopped (from paused.json, verified live).
    @Published var pausedPids: Set<Int32> = []
    /// Last pause/resume outcome, shown under the Agent jobs section.
    @Published var pauseMessage: String? = nil

struct OptimizerImpact {
    var zombiesKilled: Int = 0
    var memoryFreedMB: Int = 0
    var chromeWarnings: Int = 0
    var idleServerWarnings: Int = 0
    var lastAction: String? = nil
    var lastActionTime: Date? = nil

    var totalActions: Int { zombiesKilled + chromeWarnings + idleServerWarnings }

    var memoryFreedFormatted: String {
        memoryFreedMB >= 1024
            ? String(format: "%.1f GB", Double(memoryFreedMB) / 1024)
            : "\(memoryFreedMB) MB"
    }
}

    @Published var gpuMemory: GPUMemoryInfo? = nil
    @Published var ollamaStatus: OllamaStatus? = nil
    @Published var ollamaPull: OllamaPullState? = nil
    @Published var localAIRuntimes: LocalAIRuntimes = LocalAIRuntimes(
        ollamaInstalled: false, lmStudioInstalled: false,
        llamaCppInstalled: false, mlxInstalled: false,
        openclawInstalled: false
    )
    @Published var aiMemoryBudget: AIMemoryBudget? = nil
    @Published var claudeRouting: ClaudeRouting? = nil
    @Published var portScan: PortScanResult? = nil
    @Published var oldDevServers: [OldDevServer] = []
    @Published var isStoppingDevServers = false
    @Published var devArtifactScan: DevArtifactScan? = nil
    @Published var appRecommendations: [AppRecommendation] = []
    @Published var ssdHealth: SSDHealth? = nil
    @Published var battery: BatteryStats? = nil
    @Published var cleanupScan: CleanupScanResult? = nil
    @Published var lastCleanupResult: QuickCleanResult? = nil
    @Published var isCleaningUp: Bool = false

    // Session Profiles
    let sessionProfileManager = SessionProfileManager()
    @Published var detectedProfile: DetectedProfile? = nil
    @Published var isSwitchingProfile: Bool = false
    @Published var profileSwitchResult: String? = nil
    @Published var pendingSwitchProfile: SessionProfile? = nil
    @Published var appsToClose: [String] = []
    @Published var appsToLaunch: [String] = []
    @Published var learnedPatterns: [LearnedPattern] = []

    // Update check
    @Published var latestVersion: String? = nil
    @Published var latestReleaseURL: String? = nil

    var updateAvailable: Bool {
        guard let latest = latestVersion else { return false }
        let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        return latest.compare(current, options: .numeric) == .orderedDescending
    }

    private var previousSwapGB: Double? = nil

    func updateSwapTrend() {
        let current = stats.swapUsedGB
        if let prev = previousSwapGB {
            let delta = current - prev
            if delta > 0.5 { swapTrend = .rising }
            else if delta < -0.5 { swapTrend = .falling }
            else { swapTrend = .stable }
        }
        previousSwapGB = current
    }
}

struct WorktreeSummary: Equatable {
    let removable: Int
    let mb: Int
    let total: Int
    let scannedAt: Date
}

struct ChurnTop: Equatable {
    let group: String
    let count: Int
    let kind: String?
}
