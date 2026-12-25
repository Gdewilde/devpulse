import Foundation

// MARK: - Disk Watch
//
// Free disk space is memory too: macOS grows swap in files on the boot disk.
// On 20 Dec 2026 the disk had 8 GB free, swap could not grow, and macOS showed
// "Your system has run out of application memory". DiskWatch checks free
// space every 5 minutes, follows how fast it falls, and offers the quick wins.
// It deletes nothing without a yes: only items that come back by themselves
// (package caches, Docker build cache, stale DerivedData) are in the one-click
// clean. Other items are listed with the command to run.

enum DiskLevel: Int, Comparable {
    case ok = 0, low = 1, critical = 2

    static func < (a: DiskLevel, b: DiskLevel) -> Bool { a.rawValue < b.rawValue }

    var label: String {
        switch self {
        case .ok: return "OK"
        case .low: return "Low"
        case .critical: return "Critical"
        }
    }
}

enum DiskRules {
    /// Low: under 50 GB or 5% free. Critical: under 20 GB or 2% free.
    static func level(freeMB: Int, totalMB: Int) -> DiskLevel {
        let lowMB = max(50 * 1024, totalMB / 20)
        let criticalMB = max(20 * 1024, totalMB / 50)
        if freeMB < criticalMB { return .critical }
        if freeMB < lowMB { return .low }
        return .ok
    }

    /// Hours until the disk is full at the current rate. Nil when used space
    /// does not grow by at least 500 MB per hour.
    static func hoursUntilFull(freeMB: Int, usedGrowthMBPerHour: Double?) -> Double? {
        guard let g = usedGrowthMBPerHour, g >= 500 else { return nil }
        return Double(freeMB) / g
    }

    /// A notice (no prompt) when the disk is still OK but full within 12
    /// hours: at most one in 6 hours. On 21 Dec 2026 the disk fell 27 to
    /// 46 GB per hour for hours, 9 hours from full, and nothing said so.
    static func shouldNoticeEarly(level: DiskLevel, hoursUntilFull: Double?, lastNotice: Date?, now: Date) -> Bool {
        guard level == .ok, let h = hoursUntilFull, h < 12 else { return false }
        guard let last = lastNotice else { return true }
        return now.timeIntervalSince(last) >= 6 * 3600
    }

    /// The level to act on: a disk that fills within 6 hours is low already.
    static func effectiveLevel(freeMB: Int, totalMB: Int, usedGrowthMBPerHour: Double?) -> DiskLevel {
        let base = level(freeMB: freeMB, totalMB: totalMB)
        if base == .ok, let h = hoursUntilFull(freeMB: freeMB, usedGrowthMBPerHour: usedGrowthMBPerHour), h < 6 {
            return .low
        }
        return base
    }
}

struct DiskStatus {
    let freeMB: Int
    let totalMB: Int
    /// Space macOS can free on demand (local snapshots, caches). The levels
    /// use only `freeMB`: on 20 Dec 2026 swap could not grow into it in time.
    var purgeableMB: Int = 0
    var usedMB: Int { totalMB - freeMB }
}

/// Free and total space of the data volume (where swap and home live).
func currentDiskStatus() -> DiskStatus? {
    for path in ["/System/Volumes/Data", "/"] {
        if let a = try? FileManager.default.attributesOfFileSystem(forPath: path),
           let free = (a[.systemFreeSize] as? NSNumber)?.int64Value,
           let total = (a[.systemSize] as? NSNumber)?.int64Value, total > 0 {
            let important = (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage ?? free
            return DiskStatus(freeMB: Int(free / 1_048_576), totalMB: Int(total / 1_048_576),
                              purgeableMB: max(0, Int((important - free) / 1_048_576)))
        }
    }
    return nil
}

func formatMB(_ mb: Int) -> String {
    mb >= 1024 ? String(format: "%.1f GB", Double(mb) / 1024) : "\(mb) MB"
}

// MARK: - Quick wins

struct QuickWin {
    enum Kind: String {
        case packageCaches, dockerBuildCache, staleDerivedData
        case staleNodeModules, gitWorktrees, localSnapshots, downloads
        case personalFiles, leftoverFolders, staleTmp, toolDownloads, oldNodeVersions, trash
        case toolPrune, testBuilds
    }

    let kind: Kind
    let title: String
    /// Nil when the size is unknown (snapshots, worktrees).
    let sizeMB: Int?
    let detail: String
    /// True when the item comes back by itself (a download or a rebuild).
    /// Only safe items are in the one-click clean.
    let safe: Bool
    let paths: [String]
    /// For `.gitWorktrees`: the worktrees that can go.
    var worktrees: WorktreeReport? = nil
    /// The files and folders behind the win, largest first, for wins that
    /// are recommendations to check one by one.
    var items: [DiskFind] = []

    var line: String {
        let size = sizeMB.map { ": " + formatMB($0) } ?? ""
        var s = "• \(title)\(size). \(detail)"
        for i in items.prefix(3) { s += "\n    \(formatMB(i.sizeMB))  \(i.name) (\(i.note))" }
        if items.count > 3 { s += "\n    and \(items.count - 3) more: devpulse disk" }
        return s
    }
}

/// Package-manager caches. Each one downloads again when it is needed.
let packageCacheCategories: Set<String> = [
    "npm Cache", "Yarn Cache", "pnpm Cache", "Bun Cache", "Homebrew Cache", "pip Cache", "CocoaPods Cache",
]

/// Scan for quick wins, largest first. Slow (du over caches and
/// node_modules, docker, git): call off main.
func scanQuickWins() -> [QuickWin] {
    var wins: [QuickWin] = []
    let home = FileManager.default.homeDirectoryForCurrentUser.path

    let artifacts = scanDevArtifacts()
    let caches = artifacts.artifacts.filter { packageCacheCategories.contains($0.category) }
    let cacheMB = caches.reduce(0) { $0 + $1.sizeMB }
    if cacheMB >= 500 {
        let names = Array(Set(caches.map(\.category))).sorted().joined(separator: ", ")
        wins.append(QuickWin(kind: .packageCaches, title: "Package caches (\(names))", sizeMB: cacheMB,
                             detail: "Safe: they download again when needed.", safe: true, paths: caches.map(\.path)))
    }

    // Tool caches that the package-cache delete above does not cover. Each
    // tool runs its own prune (OwnerPrune), so it is in the safe clean too.
    let prunes = PruneCatalog.tasks(home: home).filter { PruneRules.autoIDs.contains($0.id) }
        .map { OwnerPrune.plan($0, home: home) }.filter { $0.state == .ready }
    let pruneMB = prunes.reduce(0) { $0 + ($1.size?.usesMB ?? 0) }
    if pruneMB >= 500 {
        wins.append(QuickWin(kind: .toolPrune, title: "Tool caches (\(prunes.map(\.task.title).joined(separator: ", ")))",
                             sizeMB: pruneMB, detail: "Safe: each tool removes only what it does not use (\(prunes.map(\.task.commandLine).joined(separator: "; "))).",
                             safe: true, paths: prunes.map(\.task.id)))
    }

    let docker = scanDockerCache()
    if docker.available && docker.buildCacheMB >= 500 {
        wins.append(QuickWin(kind: .dockerBuildCache, title: "Docker build cache", sizeMB: docker.buildCacheMB,
                             detail: "Safe: the next build makes it again.", safe: true, paths: []))
    }

    let dd = scanDerivedData()
    if dd.staleMB >= 500 {
        wins.append(QuickWin(kind: .staleDerivedData, title: "Xcode DerivedData not built in 30 days", sizeMB: dd.staleMB,
                             detail: "Safe: Xcode rebuilds it.", safe: true, paths: dd.staleProjects.map(\.path)))
    }

    let staleNM = artifacts.artifacts.filter { $0.category == "node_modules" && $0.isStale }
    let staleNMMB = staleNM.reduce(0) { $0 + $1.sizeMB }
    if staleNMMB >= 1024 {
        wins.append(QuickWin(kind: .staleNodeModules, title: "node_modules not touched in 30 days (\(staleNM.count) projects)",
                             sizeMB: staleNMMB, detail: "Needs an install before the project runs again. Delete with: devpulse disk --clean --node-modules",
                             safe: false, paths: staleNM.map(\.path)))
    }

    let wt = WorktreeScanner.cached(maxAge: 3600)
    if wt.removableMB >= 500 {
        let byRepo = Dictionary(grouping: wt.removable, by: { ($0.repo as NSString).lastPathComponent })
            .map { ($0.key, $0.value.count) }.sorted { $0.1 > $1.1 }
        let top = byRepo.prefix(3).map { "\($0.0) \($0.1)" }.joined(separator: ", ")
        wins.append(QuickWin(kind: .gitWorktrees, title: "\(wt.removable.count) git worktrees that can go (\(top))", sizeMB: wt.removableMB,
                             detail: "Merged or idle, with all work in commits. The branches stay. See them with: devpulse worktrees",
                             safe: false, paths: wt.removable.map(\.path), worktrees: wt))
    }

    let builds = TestBuilds.scan(home: home)
    let buildsMB = builds.reduce(0) { $0 + $1.sizeMB }
    if buildsMB >= 1024 {
        let hours = { (d: Date) in Int(Date().timeIntervalSince(d) / 3600) }
        wins.append(QuickWin(kind: .testBuilds, title: "Old test builds in \(builds.count) idle project folder\(builds.count == 1 ? "" : "s")",
                             sizeMB: buildsMB,
                             detail: "The tests make them again. Only the builds go: the worktrees and your changes stay. Delete with: devpulse disk --clean --test-builds",
                             safe: false, paths: builds.map(\.project),
                             items: builds.map { DiskFind(path: $0.path, sizeMB: $0.sizeMB,
                                                          note: "\(($0.project as NSString).lastPathComponent), idle \(hours($0.modified)) h", modified: $0.modified) }))
    }

    let snapshots = localSnapshotCount()
    if snapshots > 0 {
        wins.append(QuickWin(kind: .localSnapshots, title: "\(snapshots) Time Machine local snapshot\(snapshots == 1 ? "" : "s")", sizeMB: nil,
                             detail: "They keep deleted files on the disk, so a cleanup frees no space at first. macOS thins them by itself. To free the space now: tmutil thinlocalsnapshots / 999999999999 4. If thinning keeps most of them, delete them with: tmutil deletelocalsnapshots /",
                             safe: false, paths: []))
    }

    wins.append(contentsOf: scanFindWins(home: home))

    // The folder total only when the file scan found little there.
    let downloadsMB = directorySizeMB("\(home)/Downloads")
    let listedInDownloads = wins.first { $0.kind == .personalFiles }?.items
        .filter { $0.path.hasPrefix("\(home)/Downloads/") }.reduce(0) { $0 + $1.sizeMB } ?? 0
    if downloadsMB - listedInDownloads >= 20 * 1024 {
        wins.append(QuickWin(kind: .downloads, title: "Downloads folder", sizeMB: downloadsMB,
                             detail: "Check it by hand: sort by size in Finder.", safe: false, paths: []))
    }

    return wins.sorted { ($0.safe ? 1 : 0, $0.sizeMB ?? 0) > ($1.safe ? 1 : 0, $1.sizeMB ?? 0) }
}

/// The recommendations from DiskFinds as quick wins. None is safe: each one
/// needs a look or a command, and DevPulse deletes none of them.
func scanFindWins(home: String = NSHomeDirectory(), now: Date = Date()) -> [QuickWin] {
    var wins: [QuickWin] = []
    func add(_ kind: QuickWin.Kind, _ items: [DiskFind], minMB: Int, title: (Int) -> String, detail: String) {
        let mb = items.reduce(0) { $0 + $1.sizeMB }
        guard mb >= minMB else { return }
        wins.append(QuickWin(kind: kind, title: title(items.count), sizeMB: mb, detail: detail,
                             safe: false, paths: items.map(\.path), items: items))
    }
    add(.leftoverFolders, scanLeftoverFolders(root: "\(home)/Apps", now: now), minMB: 1024,
        title: { "\($0) folder\($0 == 1 ? "" : "s") in ~/Apps with no git and no project file" },
        detail: "Often what a removed worktree left behind (render caches, reports), not changed in 2 days. Check each one, then move it to the Trash.")
    add(.personalFiles, scanPersonalFiles(home: home, now: now), minMB: 1024,
        title: { "\($0) large old file\($0 == 1 ? "" : "s") on the Desktop and in Downloads" },
        detail: "Recordings, videos, installers, archives and downloads that did not finish. Check each one, then move it to the Trash.")
    add(.staleTmp, scanStaleTmp(now: now), minMB: 1024,
        title: { "\($0) folder\($0 == 1 ? "" : "s") in /private/tmp not changed in 2 days" },
        detail: "macOS empties /private/tmp when the Mac restarts. To free the space now, delete the ones no job uses.")
    add(.toolDownloads, scanToolDownloads(home: home), minMB: 1024,
        title: { _ in "Browsers downloaded by test tools" },
        detail: "They download again with the command next to each one.")
    add(.oldNodeVersions, scanOldNodeVersions(home: home), minMB: 500,
        title: { "\($0) old Node version\($0 == 1 ? "" : "s") in nvm" },
        detail: "DevPulse keeps the default and the newest of each major version. Remove the others with the command next to each one.")
    let trashMB = directorySizeMB("\(home)/.Trash")
    if trashMB >= 1024 {
        wins.append(QuickWin(kind: .trash, title: "Trash", sizeMB: trashMB,
                             detail: "Files in the Trash still take the space. Empty the Trash in Finder.", safe: false, paths: []))
    }
    return wins
}

/// Delete the safe quick wins. Blocks: call off main.
func cleanSafeQuickWins(_ wins: [QuickWin]) -> [CleanupResult] {
    var results: [CleanupResult] = []
    for w in wins where w.safe {
        switch w.kind {
        case .packageCaches:
            var freed = 0
            for p in w.paths {
                let mb = directorySizeMB(p)
                if (try? FileManager.default.removeItem(atPath: p)) != nil { freed += mb }
            }
            results.append(CleanupResult(action: "Package caches", freedMB: freed, detail: "Removed \(w.paths.count) caches", success: freed > 0))
        case .dockerBuildCache:
            results.append(purgeDockerBuildCache())
        case .staleDerivedData:
            results.append(cleanDerivedData())
        case .toolPrune:
            let tasks = PruneCatalog.tasks().filter { w.paths.contains($0.id) }
            for t in tasks {
                let r = OwnerPrune.execute(OwnerPrune.plan(t, measure: false))
                let freed = r.folderFreedMB ?? max(0, r.diskFreedMB)
                results.append(CleanupResult(action: t.title, freedMB: freed, detail: r.note, success: r.ran && r.exitCode == 0))
            }
        default:
            break
        }
    }
    return results
}

/// Worktrees per main repo directly under `root`, most first.
func countGitWorktrees(in root: String) -> [(repo: String, count: Int)] {
    var out: [(String, Int)] = []
    for path in WorktreeScanner.mainRepos(in: root) {
        let output = runTool("/usr/bin/git", ["-C", path, "worktree", "list", "--porcelain", "-z"])
        let count = output.split(separator: "\0").filter { $0.hasPrefix("worktree ") }.count - 1
        if count > 0 { out.append(((path as NSString).lastPathComponent, count)) }
    }
    return out.sorted { $0.1 > $1.1 }
}

func localSnapshotCount() -> Int {
    runTool("/usr/bin/tmutil", ["listlocalsnapshots", "/"])
        .split(separator: "\n").filter { $0.contains("com.apple.TimeMachine") }.count
}

func directorySizeMB(_ path: String) -> Int {
    guard FileManager.default.fileExists(atPath: path) else { return 0 }
    let out = runTool("/usr/bin/du", ["-sk", path])
    return (Int(out.split(separator: "\t").first ?? "0") ?? 0) / 1024
}

/// Run a tool and return its stdout. Blocks.
func runTool(_ path: String, _ args: [String]) -> String {
    let p = Process()
    let pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return "" }
    killAfter(p, seconds: 600)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

// MARK: - Watcher

final class DiskWatch {
    weak var appState: AppState?
    private let queue = DispatchQueue(label: "devpulse.disk", qos: .utility)
    private var timer: Timer?
    private var quarantineTimer: Timer?
    private var trend = MemoryTrend()
    private var snoozeUntil: Date = .distantPast
    private var lastLevel: DiskLevel = .ok
    /// The level at the last prompt.
    private var promptedLevel: DiskLevel = .ok
    private var okSince: Date?

    private let interval: TimeInterval = 300
    private let snoozeAfterNo: TimeInterval = 2 * 3600
    private let snoozeAfterNoCritical: TimeInterval = 1800
    private let snoozeAfterTimeout: TimeInterval = 900

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.queue.async { self?.check() }
        }
        queue.async { [weak self] in self?.check() }
        // The quarantine keeps items for 7 days. Check twice a day.
        quarantineTimer = Timer.scheduledTimer(withTimeInterval: 12 * 3600, repeats: true) { [weak self] _ in
            self?.queue.async { Quarantine.purge() }
        }
        queue.async { Quarantine.purge() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        quarantineTimer?.invalidate()
        quarantineTimer = nil
    }

    /// Fill the trend from the timeline, so that a restart of DevPulse does
    /// not lose the last hours: the trend needs 1 hour of samples.
    func seed(from points: [TimelinePoint]) {
        guard let total = currentDiskStatus()?.totalMB else { return }
        let samples = points.compactMap { p in p.diskFreeMB.map { (p.timestamp.timeIntervalSince1970, total - $0) } }
        queue.async { [weak self] in
            for (t, used) in samples { self?.trend.record(name: "disk", mb: used, at: t) }
        }
    }

    /// Runs on `queue`.
    private func check() {
        guard let s = currentDiskStatus() else { return }
        let now = Date()
        let t = now.timeIntervalSince1970
        trend.record(name: "disk", mb: s.usedMB, at: t)
        trend.prune(now: t)
        let growth = trend.growthMBPerHour("disk", window: 6 * 3600, now: t)
        let level = DiskRules.effectiveLevel(freeMB: s.freeMB, totalMB: s.totalMB, usedGrowthMBPerHour: growth)

        publishWatchItems(now: now)
        let hours = DiskRules.hoursUntilFull(freeMB: s.freeMB, usedGrowthMBPerHour: growth)
        DispatchQueue.main.async { [weak self] in
            self?.appState?.diskFreeMB = s.freeMB
            self?.appState?.diskLevel = level
            self?.appState?.diskHoursUntilFull = hours
        }

        defer { lastLevel = level }
        // 30 minutes at OK: the next drop is a new episode and may prompt
        // at once, also inside the snooze.
        if level == .ok {
            let key = "diskEarlyNoticeAt"
            let last = UserDefaults.standard.object(forKey: key) as? Date
            if DiskRules.shouldNoticeEarly(level: level, hoursUntilFull: hours, lastNotice: last, now: now), let h = hours {
                UserDefaults.standard.set(now, forKey: key)
                var body = String(format: "Free space falls about %@ per hour: %@ free, full in about %.0f hours.",
                                  formatMB(Int(growth ?? 0)), formatMB(s.freeMB), h)
                if let grew = ChurnWatch.shared.growthLine() { body += " " + grew }
                body += " See more with: devpulse doctor"
                appendGuardrailLog("DISK early notice: \(body)")
                notifyUser(title: "The disk fills fast", body: body)
            }
            if okSince == nil { okSince = now }
            if let t = okSince, now.timeIntervalSince(t) >= 1800 { promptedLevel = .ok }
            return
        }
        okSince = nil
        if lastLevel == .ok {
            appendGuardrailLog("DISK \(level.label): \(formatMB(s.freeMB)) free of \(formatMB(s.totalMB))")
        }
        OffenderLog.shared.record(name: "Disk", kind: "diskLow", mb: s.freeMB)

        // Ask at once when the level is worse than at the last prompt;
        // otherwise wait for the snooze. (Compared with the last check, a
        // level that flips between OK and Low would skip each "Not Now".)
        let worse = level > promptedLevel
        guard worse || now >= snoozeUntil, !UserPrompt.shared.isShowing else { return }
        snoozeUntil = now.addingTimeInterval(snoozeAfterTimeout)  // no stacked prompts while scanning
        promptedLevel = level

        let wins = scanQuickWins()
        if runStandingClean(status: s, wins: wins) { return }
        ask(status: s, level: level, growth: growth, wins: wins)
    }

    /// The first worktree scan runs 2 minutes after start, then every 6 hours.
    private lazy var lastWorktreeScan = Date().addingTimeInterval(-worktreeScanInterval + 120)
    private let worktreeScanInterval: TimeInterval = 6 * 3600

    /// Worktrees that can go, and the folder with the most file changes in
    /// the last hour, for the popover. Runs on `queue`.
    private func publishWatchItems(now: Date) {
        if let top = ChurnRules.top(ChurnWatch.shared.snapshot().filter { $0.start >= ChurnRules.hourStart(now.addingTimeInterval(-3600)) }, limit: 1).first {
            let item = ChurnTop(group: top.group, count: top.count, kind: ChurnRules.describe(top.group))
            DispatchQueue.main.async { [weak self] in self?.appState?.topChurn = item }
        }
        let grew = ChurnRules.growth(ChurnWatch.shared.sizesSnapshot(), hours: 2, now: now).first
        DispatchQueue.main.async { [weak self] in self?.appState?.topGrowth = grew }
        guard now.timeIntervalSince(lastWorktreeScan) >= worktreeScanInterval else { return }
        lastWorktreeScan = now
        let r = WorktreeScanner.cached(maxAge: 600)
        let summary = WorktreeSummary(removable: r.removable.count, mb: r.removableMB,
                                      total: r.items.filter { !$0.verdict.isMain }.count, scannedAt: Date())
        DispatchQueue.main.async { [weak self] in self?.appState?.worktreeSummary = summary }
    }

    /// Scan the worktrees again now, for the popover. Runs on `queue`.
    func rescanWorktrees() {
        queue.async { [weak self] in
            self?.lastWorktreeScan = .distantPast
            self?.publishWatchItems(now: Date())
        }
    }

    /// Clean the safe items without a prompt when the user made a rule.
    /// Returns true when it cleaned. Runs on `queue`.
    private func runStandingClean(status s: DiskStatus, wins: [QuickWin]) -> Bool {
        let safe = wins.filter(\.safe)
        guard !safe.isEmpty, StandingRules.shared.hasRule(RuleKey.diskCleanSafe),
              StandingRules.shared.claimRun(key: RuleKey.diskCleanSafe) != nil else { return false }
        let results = cleanSafeQuickWins(safe)
        let freed = results.reduce(0) { $0 + $1.freedMB }
        let msg = "Cleaned safe items by your rule: \(formatMB(freed)) freed (\(results.map(\.action).joined(separator: ", ")))"
        appendGuardrailLog("RULE: disk \(formatMB(s.freeMB)) free — \(msg)")
        notifyUser(title: "Disk cleanup done", body: "\(msg) Stop this rule with: devpulse rules --remove safe")
        DispatchQueue.main.async { [weak self] in self?.appState?.lastGuardrailEvent = msg }
        snoozeUntil = Date().addingTimeInterval(snoozeAfterNoCritical)
        return true
    }

    private func ask(status s: DiskStatus, level: DiskLevel, growth: Double?, wins: [QuickWin]) {
        var lines: [String] = []
        lines.append("macOS needs free disk space to grow swap. When the disk is full, apps freeze and macOS asks you to quit them.")
        if s.purgeableMB >= 1024 {
            lines.append("macOS can also free \(formatMB(s.purgeableMB)) of purgeable space (local snapshots and caches), but not always in time for swap.")
        }
        if let h = DiskRules.hoursUntilFull(freeMB: s.freeMB, usedGrowthMBPerHour: growth) {
            lines.append(String(format: "Free space falls about %@ per hour: the disk is full in about %.0f hours.", formatMB(Int(growth ?? 0)), max(1, h)))
            if let grew = ChurnWatch.shared.growthLine() {
                lines.append(grew + " These folders take the space.")
            } else if let top = ChurnWatch.shared.topChangesLine() {
                lines.append(top + " One of these folders is the likely cause.")
            }
        }
        if wins.isEmpty {
            lines.append("DevPulse found no quick wins. Look at large folders in Finder, or run: du -h -d1 ~ | sort -h")
        } else {
            lines.append("Quick wins:\n" + wins.map(\.line).joined(separator: "\n"))
        }
        let safe = wins.filter(\.safe)
        let safeMB = safe.reduce(0) { $0 + ($1.sizeMB ?? 0) }
        let repeatLine = OffenderLog.shared.repeatLine(for: "Disk")
        if let repeatLine { lines.append(repeatLine) }
        let offerAlways = safeMB > 0 && StandingRules.shared.shouldOfferAlways(key: RuleKey.diskCleanSafe)
        if offerAlways {
            lines.append("You chose to clean the safe items the last \(StandingRuleLogic.yesInARow) times. With \"Always\", DevPulse cleans them without asking when the disk is low, and sends you a notice. Safe items are caches that tools fill again.")
        }
        lines.append("If you do not answer in 2 minutes, DevPulse asks again in \(Int(snoozeAfterTimeout / 60)) minutes.")

        let worktreeWin = wins.first { $0.kind == .gitWorktrees && $0.worktrees != nil }
        let snapshots = wins.contains { $0.kind == .localSnapshots }
        if let w = worktreeWin {
            var t = "\"Also remove worktrees\" removes the \(w.worktrees!.removable.count) worktrees with git worktree remove. Each one has all work in commits, and DevPulse checks it again just before it goes."
            if snapshots { t += " It also thins the Time Machine local snapshots, so that the space comes back now. The backups on your backup disk stay." }
            lines.insert(t, at: lines.count - 1)
        }

        let buildsWin = wins.first { $0.kind == .testBuilds }
        if buildsWin != nil {
            var t = "\"Also delete test builds\" empties the .cache/test-builds folders of idle projects. The tests make the builds again. DevPulse checks each folder again just before it goes."
            if snapshots { t += " It also thins the Time Machine local snapshots, so that the space comes back now. The backups on your backup disk stay." }
            lines.insert(t, at: lines.count - 1)
        }

        enum Choice { case clean, always, cleanAndBuilds, cleanAndWorktrees, notNow }
        var choices: [(String, Choice)] = []
        if safeMB > 0 { choices.append(("Clean safe items (\(formatMB(safeMB)))", .clean)) }
        if offerAlways { choices.append(("Always clean safe items", .always)) }
        if let b = buildsWin {
            let total = safeMB + (b.sizeMB ?? 0)
            choices.append((safeMB > 0 ? "Also delete test builds (\(formatMB(total)))" : "Delete test builds (\(formatMB(total)))", .cleanAndBuilds))
        }
        if let w = worktreeWin {
            let total = safeMB + (w.sizeMB ?? 0)
            choices.append((safeMB > 0 ? "Also remove worktrees (\(formatMB(total)))" : "Remove worktrees (\(formatMB(total)))", .cleanAndWorktrees))
        }
        choices.append(("Not Now", .notNow))
        let buttons = choices.map(\.0)

        let title = "Disk almost full: \(formatMB(s.freeMB)) free"
        appendGuardrailLog("Asked: disk \(formatMB(s.freeMB)) free, safe quick wins \(formatMB(safeMB))\(worktreeWin.map { ", worktrees \(formatMB($0.sizeMB ?? 0))" } ?? "")")
        notifyUser(title: title, body: "DevPulse found quick wins. It needs your answer before it deletes anything.")

        UserPrompt.shared.ask(title: title, message: lines.joined(separator: "\n\n"), buttons: buttons) { [weak self] index in
            self?.queue.async {
                guard let self = self else { return }
                let now = Date()
                guard let index, index < choices.count else {
                    self.snoozeUntil = now.addingTimeInterval(self.snoozeAfterTimeout)
                    appendGuardrailLog("Disk: no answer — did nothing")
                    return
                }
                let choice = choices[index].1
                if safeMB > 0 { StandingRules.shared.recordAnswer(key: RuleKey.diskCleanSafe, yes: choice != .notNow) }
                if choice == .always {
                    StandingRules.shared.add(key: RuleKey.diskCleanSafe, label: "Clean safe items when the disk is low")
                    _ = StandingRules.shared.claimRun(key: RuleKey.diskCleanSafe, now: now)
                }
                if choice != .notNow {
                    var parts: [String] = []
                    var freed = 0
                    if safeMB > 0 {
                        let results = cleanSafeQuickWins(safe)
                        freed += results.reduce(0) { $0 + $1.freedMB }
                        parts.append(contentsOf: results.map(\.action))
                    }
                    if choice == .cleanAndBuilds, let b = buildsWin {
                        let r = TestBuilds.clean(projects: b.paths)
                        freed += r.freedMB
                        parts.append("test builds: \(r.detail)")
                        // The user clicked this choice: a password dialog is expected.
                        if snapshots && r.success && thinLocalSnapshots() { parts.append("local snapshots thinned") }
                    }
                    if choice == .cleanAndWorktrees, let report = worktreeWin?.worktrees {
                        let r = WorktreeCleaner.clean(report)
                        freed += r.freedMB
                        parts.append("\(r.removed.count) worktrees" + (r.failed.isEmpty ? "" : " (\(r.failed.count) kept: changed since the scan)"))
                        // The user clicked this choice: a password dialog is expected.
                        if snapshots && !r.removed.isEmpty && thinLocalSnapshots() { parts.append("local snapshots thinned") }
                    }
                    let msg = "Disk cleanup: \(formatMB(freed)) freed (\(parts.joined(separator: ", ")))"
                    appendGuardrailLog("User chose clean — \(msg)")
                    notifyUser(title: "Disk cleanup done", body: msg)
                    DispatchQueue.main.async { self.appState?.lastGuardrailEvent = msg }
                    self.snoozeUntil = now.addingTimeInterval(self.snoozeAfterNoCritical)
                } else {
                    self.snoozeUntil = now.addingTimeInterval(level == .critical ? self.snoozeAfterNoCritical : self.snoozeAfterNo)
                    appendGuardrailLog("Disk: user chose Not Now — did nothing")
                }
            }
        }
    }
}
