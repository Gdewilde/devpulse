import Foundation

struct ProcessInfo_Memory: Identifiable {
    let id: Int32
    let name: String
    let memoryMB: Int
    let childCount: Int
    let pids: [Int32]
    /// If this is a GUI app, the bundle name for graceful quit (e.g., "Google Chrome")
    let appBundleName: String?
    /// Breakdown of process types within this group (e.g., ["node": 8, "tsserver": 2])
    let breakdown: [(name: String, count: Int, mb: Int)]

    var memoryFormatted: String {
        if memoryMB >= 1024 {
            return String(format: "%.1f GB", Double(memoryMB) / 1024)
        }
        return "\(memoryMB) MB"
    }

    var isHigh: Bool { memoryMB >= 1500 }
    var isElevated: Bool { memoryMB >= 500 }

    var displayName: String {
        if childCount > 1 {
            return "\(name) (\(childCount))"
        }
        return name
    }

    /// Short summary like "8 node, 2 tsserver, 1 Cursor"
    /// For Claude CLI: "12 sessions"
    var breakdownSummary: String? {
        if name == "Claude CLI" {
            let sessionCount = breakdown.reduce(0) { $0 + $1.count }
            return "\(sessionCount) sessions"
        }
        guard breakdown.count > 1 else { return nil }
        let top = breakdown.prefix(3)
        let parts = top.map { "\($0.count) \($0.name)" }
        let suffix = breakdown.count > 3 ? " +" : ""
        return parts.joined(separator: ", ") + suffix
    }

    /// Whether this can be gracefully quit via AppleScript
    var canGracefulQuit: Bool { appBundleName != nil }
}

/// Known app families: maps helper/child process name prefixes to a parent app name.
private let appFamilies: [(prefix: String, parent: String)] = [
    ("Cursor Helper", "Cursor"),
    ("Cursor", "Cursor"),
    ("Google Chrome Helper", "Chrome"),
    ("Google Chrome", "Chrome"),
    ("Notion Helper", "Notion"),
    ("Notion", "Notion"),
    ("Slack Helper", "Slack"),
    ("Slack", "Slack"),
    ("Spotify Helper", "Spotify"),
    ("Spotify", "Spotify"),
    ("Claude Helper", "Claude App"),
    ("Claude", "Claude App"),
    ("Postman Helper", "Postman"),
    ("Postman", "Postman"),
    ("1Password Helper", "1Password"),
    ("1Password", "1Password"),
    ("Discord Helper", "Discord"),
    ("Discord", "Discord"),
    ("Figma Helper", "Figma"),
    ("Figma", "Figma"),
]

/// Extract app bundle name from args (e.g., "/Applications/Google Chrome.app/..." → "Google Chrome").
func extractAppBundleName(from args: String) -> String? {
    // Match /Applications/*.app or ~/Apps/*.app
    guard let range = args.range(of: #"/(Applications|Apps)/[^/]+\.app"#, options: .regularExpression) else {
        return nil
    }
    let match = String(args[range])  // e.g., "/Applications/Google Chrome.app"
    guard let lastSlash = match.lastIndex(of: "/") else { return nil }
    var name = String(match[match.index(after: lastSlash)...])
    if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
    return name.isEmpty ? nil : name
}

/// Extract a descriptive label for a Claude CLI session from its args.
/// e.g., "claude --worktree stripe-billing" → "stripe-billing"
///        "claude --permission-mode auto" → "session (auto)"
///        "claude" → nil (will fall back to plain "claude")
func claudeSessionLabel(name: String, args: String) -> String? {
    guard name == "claude" else { return nil }

    // Check for --worktree flag
    if let range = args.range(of: #"--worktree\s+(\S+)"#, options: .regularExpression) {
        let match = String(args[range])
        let worktree = match.components(separatedBy: .whitespaces).last ?? ""
        if !worktree.isEmpty { return worktree }
    }

    // Try to extract the working directory from /proc or lsof — too expensive.
    // Instead, parse any flags to differentiate sessions.
    let flags = args.components(separatedBy: " ").dropFirst() // drop "claude" itself
    if flags.isEmpty { return "session" }

    // Extract meaningful flags
    var label = "session"
    for (i, flag) in flags.enumerated() {
        if flag == "--permission-mode", i + 1 < flags.count {
            // Not very useful for display, skip
            continue
        }
        if flag == "-p" || flag == "--print" {
            label = "one-shot"
            break
        }
        if flag == "--resume" || flag == "-r" {
            label = "resumed"
            break
        }
        if !flag.hasPrefix("-") && !flag.hasPrefix("/") {
            // Positional arg — might be a prompt or file, use first word
            let short = String(flag.prefix(20))
            label = short
            break
        }
    }

    return label
}

/// Extract project name from args path (e.g., "/Users/x/Apps/shop/..." → "shop").
private func extractProjectName(from args: String) -> String? {
    guard let range = args.range(of: #"/Users/[^/]+/[Aa]pps/([^/]+)"#, options: .regularExpression) else {
        return nil
    }
    let match = String(args[range])
    return match.components(separatedBy: "/").last
}

/// Resolve a process to its app family using name, args, and parent chain.
private func resolveAppFamily(
    name: String,
    args: String,
    ppid: Int32,
    pidNames: [Int32: String],
    pidParents: [Int32: Int32],
    pidArgs: [Int32: String]
) -> String {
    // First: try to identify by .app bundle name in args
    if let bundleName = extractAppBundleName(from: args) {
        for family in appFamilies {
            if bundleName.hasPrefix(family.prefix) {
                return family.parent
            }
        }
        // Known app not in families list — use bundle name directly
        return bundleName
    }

    // Check process name against known app families
    for family in appFamilies {
        if name.hasPrefix(family.prefix) {
            return family.parent
        }
    }

    // Runtime processes: attribute by project directory in args
    let runtimeNames: Set<String> = ["node", "tsserver", "next-router-worker", "doppler", "npm"]
    let baseName = name.components(separatedBy: "[").first?
        .trimmingCharacters(in: .whitespaces) ?? name
    if runtimeNames.contains(baseName) || name.hasPrefix("node") {
        // Check own args for project path
        if let project = extractProjectName(from: args) {
            return project
        }

        // Walk parent chain — check parent args for project path
        var current = ppid
        for _ in 0..<4 {
            guard current > 1 else { break }
            if let parentArgs = pidArgs[current],
               let project = extractProjectName(from: parentArgs) {
                return project
            }
            if let parentName = pidNames[current] {
                for family in appFamilies {
                    if parentName.hasPrefix(family.prefix) {
                        return family.parent
                    }
                }
            }
            current = pidParents[current] ?? 0
        }

        return "node (other)"
    }

    // CLI tools named "claude" (lowercase, not from .app bundle)
    if name == "claude" {
        // Try to identify the session by --worktree or --permission-mode flags
        return "Claude CLI"
    }

    // MCP servers — group together
    if name.hasPrefix("mcp") {
        return "MCP servers"
    }

    return name
}

func getTopProcesses(limit: Int = 8) -> [ProcessInfo_Memory] {
    // Single ps call: rss, pid, ppid, then args (which contains the full command with spaces)
    let pipe = Pipe()
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/ps")
    proc.arguments = ["-Ao", "rss=,pid=,ppid=,args="]
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice

    do {
        try proc.run()
        killAfter(proc, seconds: 15)
    } catch {
        return []
    }

    // Read BEFORE waiting — otherwise the pipe buffer fills and deadlocks
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    guard let output = String(data: data, encoding: .utf8) else { return [] }

    struct RawProc {
        let rss: Int
        let pid: Int32
        let ppid: Int32
        let name: String
        let args: String
    }

    var rawProcs: [RawProc] = []
    var pidNames: [Int32: String] = [:]
    var pidParents: [Int32: Int32] = [:]
    var pidArgs: [Int32: String] = [:]

    let systemFootprints = SystemFootprints.shared.current()

    for line in output.components(separatedBy: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { continue }

        // Split into rss, pid, ppid, and the rest (args with spaces)
        let parts = trimmed.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard parts.count == 4,
              let rss = Int(parts[0]),
              let pid = Int32(parts[1]),
              let ppid = Int32(parts[2]) else { continue }

        let args = String(parts[3])
        // Extract basename from the executable path (first token of args, split by /)
        let execPath = args.components(separatedBy: " ").first ?? args
        let name = execPath.components(separatedBy: "/").last ?? execPath

        pidNames[pid] = name
        pidParents[pid] = ppid
        pidArgs[pid] = args

        // Measure before the filter: a process in swap has almost no RSS.
        let kb = processFootprintKB(pid)
            ?? SystemFootprints.mb(pid: pid, name: name, in: systemFootprints).map { $0 * 1024 }
            ?? rss
        if kb / 1024 > 10 && name != "ps" {
            rawProcs.append(RawProc(rss: kb, pid: pid, ppid: ppid, name: name, args: args))
        }
    }

    // Aggregate by app family
    struct SubProcess {
        var count: Int = 0
        var totalMB: Int = 0
    }

    struct AppAggregate {
        var totalMB: Int = 0
        var count: Int = 0
        var maxPid: Int32 = 0
        var pids: [Int32] = []
        var appBundleName: String? = nil
        var subProcesses: [String: SubProcess] = [:]
    }

    var aggregates: [String: AppAggregate] = [:]

    for proc in rawProcs {
        let isDockerVM = VirtualMachines.isVM(args: proc.args) && VirtualMachines.isDocker(
            args: proc.args, ownerArgs: VirtualMachines.responsiblePid(proc.pid).flatMap { pidArgs[$0] })
        let family = isDockerVM ? "Docker" : resolveAppFamily(
            name: proc.name,
            args: proc.args,
            ppid: proc.ppid,
            pidNames: pidNames,
            pidParents: pidParents,
            pidArgs: pidArgs
        )
        var agg = aggregates[family] ?? AppAggregate()
        let mb = proc.rss / 1024
        agg.totalMB += mb
        agg.count += 1
        agg.pids.append(proc.pid)
        if mb > (aggregates[family]?.totalMB ?? 0) / max(aggregates[family]?.count ?? 1, 1) {
            agg.maxPid = proc.pid
        }
        if agg.appBundleName == nil, let bundleName = extractAppBundleName(from: proc.args) {
            agg.appBundleName = bundleName
        }
        // Track subprocess types — for Claude CLI, use session context as the key
        let subKey = isDockerVM ? "virtual machine"
            : claudeSessionLabel(name: proc.name, args: proc.args) ?? proc.name
        var sub = agg.subProcesses[subKey] ?? SubProcess()
        sub.count += 1
        sub.totalMB += mb
        agg.subProcesses[subKey] = sub
        aggregates[family] = agg
    }

    // Sort by total memory descending, take top N
    let sorted = aggregates.sorted { $0.value.totalMB > $1.value.totalMB }

    return sorted.prefix(limit).map { name, agg in
        // Build breakdown sorted by memory
        let breakdown = agg.subProcesses
            .sorted { $0.value.totalMB > $1.value.totalMB }
            .map { (name: $0.key, count: $0.value.count, mb: $0.value.totalMB) }

        return ProcessInfo_Memory(
            id: agg.maxPid,
            name: name,
            memoryMB: agg.totalMB,
            childCount: agg.count,
            pids: agg.pids,
            appBundleName: agg.appBundleName,
            breakdown: breakdown
        )
    }
}

// MARK: - Inactive Dev Server Detection

struct InactiveServerGroup {
    let project: String
    let processes: [(name: String, pid: Int32, memoryMB: Int)]
    let totalMB: Int
    var pids: [Int32] { processes.map(\.pid) }
}

/// Detect dev servers running for projects not currently open in any IDE.
/// Compares running project-attributed processes against open IDE workspaces.
func getInactiveDevServers() -> [InactiveServerGroup] {
    // Step 1: Find which projects have IDE windows open
    let openProjects = getOpenIDEProjects()

    // Step 2: Find all project-attributed runtime processes
    let pipe = Pipe()
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/ps")
    proc.arguments = ["-Ao", "pid=,ppid=,rss=,args="]
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice

    do { try proc.run() } catch { return [] }
    killAfter(proc, seconds: 15)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    guard let output = String(data: data, encoding: .utf8) else { return [] }

    let devServerNames: Set<String> = [
        "node", "next-router-worker", "vite", "webpack",
        "esbuild", "tsx", "nodemon", "npm", "yarn", "pnpm",
        "cargo", "go", "python3", "python", "ruby", "php",
        "doppler"
    ]

    struct ServerProc {
        let pid: Int32
        let name: String
        let memoryMB: Int
        let project: String
    }

    var servers: [ServerProc] = []

    for line in output.components(separatedBy: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { continue }
        let parts = trimmed.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard parts.count == 4,
              let pid = Int32(parts[0]),
              let psRSS = Int(parts[2]) else { continue }

        let args = String(parts[3])
        let execPath = args.components(separatedBy: " ").first ?? args
        let name = execPath.components(separatedBy: "/").last ?? execPath
        let baseName = name.components(separatedBy: "[").first?.trimmingCharacters(in: .whitespaces) ?? name

        guard devServerNames.contains(baseName) else { continue }

        // Must be attributed to a project
        guard let projRange = args.range(of: #"/Users/[^/]+/[Aa]pps/([^/]+)"#, options: .regularExpression) else { continue }
        let project = String(args[projRange]).components(separatedBy: "/").last ?? "unknown"

        let mb = processMemoryKB(pid, rssKB: psRSS) / 1024
        guard mb >= 10 else { continue }

        servers.append(ServerProc(pid: pid, name: baseName, memoryMB: mb, project: project))
    }

    // Step 3: Filter to projects NOT in openProjects
    let inactive = servers.filter { !openProjects.contains($0.project) }

    // Group by project
    var groups: [String: [(name: String, pid: Int32, memoryMB: Int)]] = [:]
    for s in inactive {
        groups[s.project, default: []].append((name: s.name, pid: s.pid, memoryMB: s.memoryMB))
    }

    return groups.map { project, procs in
        InactiveServerGroup(
            project: project,
            processes: procs,
            totalMB: procs.reduce(0) { $0 + $1.memoryMB }
        )
    }.sorted { $0.totalMB > $1.totalMB }
}

/// Detect which projects have open IDE windows (Cursor, VS Code, Xcode).
private func getOpenIDEProjects() -> Set<String> {
    var projects = Set<String>()

    // Check Cursor/VS Code windows via their CLI args (they include workspace path)
    let pipe = Pipe()
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/ps")
    proc.arguments = ["-Ao", "args="]
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice

    do { try proc.run() } catch { return projects }
    killAfter(proc, seconds: 15)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    guard let output = String(data: data, encoding: .utf8) else { return projects }

    let idePatterns = ["Cursor", "Code", "Xcode"]

    for line in output.components(separatedBy: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let isIDE = idePatterns.contains { trimmed.contains($0) }
        guard isIDE else { continue }

        if let range = trimmed.range(of: #"/Users/[^/]+/[Aa]pps/([^/]+)"#, options: .regularExpression) {
            let project = String(trimmed[range]).components(separatedBy: "/").last ?? ""
            if !project.isEmpty { projects.insert(project) }
        }
    }

    return projects
}

// MARK: - DerivedData & Build Cache Detection

struct BuildCacheStats {
    let derivedDataMB: Int
    let nodeModulesCacheMB: Int
    let totalMB: Int
    let staleProjects: [(name: String, sizeMB: Int, daysSinceAccess: Int)]
}

/// Check DerivedData and build cache sizes on disk.
/// These aren't in RAM directly but contribute to memory pressure through file caching.
func getBuildCacheStats() -> BuildCacheStats {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path

    // DerivedData
    let derivedDataPath = "\(home)/Library/Developer/Xcode/DerivedData"
    var derivedDataMB = 0
    var staleProjects: [(name: String, sizeMB: Int, daysSinceAccess: Int)] = []

    if let contents = try? fm.contentsOfDirectory(atPath: derivedDataPath) {
        for dir in contents {
            guard dir != "ModuleCache.noindex" else { continue }
            let fullPath = "\(derivedDataPath)/\(dir)"
            let sizeMB = directorySize(fullPath) / (1024 * 1024)
            derivedDataMB += sizeMB

            // Check last access time
            if let attrs = try? fm.attributesOfItem(atPath: fullPath),
               let modDate = attrs[.modificationDate] as? Date {
                let days = Int(Date().timeIntervalSince(modDate) / 86400)
                if days >= 30 && sizeMB >= 50 {
                    // Extract project name from DerivedData folder name (format: ProjectName-hash)
                    let name = dir.components(separatedBy: "-").dropLast().joined(separator: "-")
                    staleProjects.append((name: name.isEmpty ? dir : name, sizeMB: sizeMB, daysSinceAccess: days))
                }
            }
        }
    }

    // node_modules cache (~/.npm, ~/.yarn/cache, ~/.pnpm-store)
    var nodeModulesCacheMB = 0
    let cachePaths = [
        "\(home)/.npm/_cacache",
        "\(home)/.yarn/cache",
        "\(home)/.pnpm-store"
    ]
    for path in cachePaths {
        if fm.fileExists(atPath: path) {
            nodeModulesCacheMB += directorySize(path) / (1024 * 1024)
        }
    }

    staleProjects.sort { $0.sizeMB > $1.sizeMB }

    return BuildCacheStats(
        derivedDataMB: derivedDataMB,
        nodeModulesCacheMB: nodeModulesCacheMB,
        totalMB: derivedDataMB + nodeModulesCacheMB,
        staleProjects: Array(staleProjects.prefix(5))
    )
}

/// Fast directory size using du command.
private func directorySize(_ path: String) -> Int {
    let pipe = Pipe()
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/du")
    proc.arguments = ["-sk", path]
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    do { try proc.run() } catch { return 0 }
    killAfter(proc, seconds: 600)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    guard let output = String(data: data, encoding: .utf8) else { return 0 }
    let kb = Int(output.split(separator: "\t").first ?? "0") ?? 0
    return kb  // returns KB
}

// MARK: - Chrome Intelligence

struct ChromeStats {
    let tabCount: Int
    let windowCount: Int
    let rendererCount: Int
    let rendererMemoryMB: Int
    let gpuMemoryMB: Int
    let extensionCount: Int
    let extensionMemoryMB: Int
    let utilityMemoryMB: Int
    let mainMemoryMB: Int
    let totalMemoryMB: Int

    var avgTabMB: Int {
        guard rendererCount > 0 else { return 0 }
        return rendererMemoryMB / rendererCount
    }

    var summary: String {
        var parts: [String] = []
        if tabCount > 0 { parts.append("\(tabCount) tabs in \(windowCount) windows") }
        if extensionCount > 0 { parts.append("\(extensionCount) extensions") }
        return parts.joined(separator: ", ")
    }
}

/// Get detailed Chrome process breakdown by parsing helper types from args.
func getChromeStats() -> ChromeStats? {
    // Step 1: Get Chrome tab/window count via AppleScript
    var tabCount = 0
    var windowCount = 0

    let tabScript = Process()
    let tabPipe = Pipe()
    tabScript.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    tabScript.arguments = ["-e", """
        tell application "System Events" to set isRunning to exists (processes where name is "Google Chrome")
        if not isRunning then return "0,0"
        tell application "Google Chrome"
            set w to count of windows
            set t to 0
            repeat with win in windows
                set t to t + (count of tabs of win)
            end repeat
            return (t as text) & "," & (w as text)
        end tell
        """]
    tabScript.standardOutput = tabPipe
    tabScript.standardError = FileHandle.nullDevice

    do {
        try tabScript.run()
        killAfter(tabScript, seconds: 15)
        let data = tabPipe.fileHandleForReading.readDataToEndOfFile()
        tabScript.waitUntilExit()
        if let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            let parts = output.split(separator: ",")
            if parts.count == 2 {
                tabCount = Int(parts[0]) ?? 0
                windowCount = Int(parts[1]) ?? 0
            }
        }
    } catch {}

    // Step 2: Categorize Chrome helper processes by --type= arg
    let psPipe = Pipe()
    let psProc = Process()
    psProc.executableURL = URL(fileURLWithPath: "/bin/ps")
    psProc.arguments = ["-Ao", "pid=,rss=,args="]
    psProc.standardOutput = psPipe
    psProc.standardError = FileHandle.nullDevice

    do { try psProc.run() } catch { return nil }
    killAfter(psProc, seconds: 15)
    let psData = psPipe.fileHandleForReading.readDataToEndOfFile()
    psProc.waitUntilExit()
    guard let psOutput = String(data: psData, encoding: .utf8) else { return nil }

    var rendererCount = 0, rendererKB = 0
    var gpuKB = 0
    var extensionCount = 0, extensionKB = 0
    var utilityKB = 0
    var mainKB = 0
    var totalKB = 0
    var foundChrome = false

    for line in psOutput.components(separatedBy: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { continue }
        let parts = trimmed.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count == 3, let pid = Int32(parts[0]), let psRSS = Int(parts[1]) else { continue }
        let args = String(parts[2])

        guard args.contains("Google Chrome") || args.contains("chrome") else { continue }
        // Skip non-Chrome things like chromedriver
        guard args.contains("Google Chrome") || args.contains("/Chrome") else { continue }

        foundChrome = true
        let rss = processMemoryKB(pid, rssKB: psRSS)
        totalKB += rss

        if args.contains("--type=renderer") {
            if args.contains("--extension-process") {
                extensionCount += 1
                extensionKB += rss
            } else {
                rendererCount += 1
                rendererKB += rss
            }
        } else if args.contains("--type=gpu-process") {
            gpuKB += rss
        } else if args.contains("--type=utility") {
            utilityKB += rss
        } else if !args.contains("--type=") {
            mainKB += rss
        }
    }

    guard foundChrome else { return nil }

    return ChromeStats(
        tabCount: tabCount,
        windowCount: windowCount,
        rendererCount: rendererCount,
        rendererMemoryMB: rendererKB / 1024,
        gpuMemoryMB: gpuKB / 1024,
        extensionCount: extensionCount,
        extensionMemoryMB: extensionKB / 1024,
        utilityMemoryMB: utilityKB / 1024,
        mainMemoryMB: mainKB / 1024,
        totalMemoryMB: totalKB / 1024
    )
}

// MARK: - Docker Detection

struct DockerStats {
    let vmMemoryMB: Int          // Docker Desktop and its VM, compressed memory included
    let containerMemoryMB: Int   // Actual memory used by containers
    let containerCount: Int      // Number of running containers
    let isRunning: Bool          // Whether Docker Desktop is running
    let isIdle: Bool             // Running but no containers
    /// False when `docker stats` gave no numbers. Then the container
    /// numbers are unknown: not idle, and no waste.
    var statsKnown: Bool = true
    /// True when `docker stats` did not answer in 5 s, or calls are paused
    /// after such a hang. (A missing docker CLI is not this.)
    var notAnswering: Bool = false

    var wasteMB: Int { statsKnown ? max(vmMemoryMB - containerMemoryMB, 0) : 0 }

    var wasteFormatted: String {
        let mb = wasteMB
        return mb >= 1024 ? String(format: "%.1f GB", Double(mb) / 1024) : "\(mb) MB"
    }

    var vmFormatted: String {
        vmMemoryMB >= 1024 ? String(format: "%.1f GB", Double(vmMemoryMB) / 1024) : "\(vmMemoryMB) MB"
    }

    /// "Docker 7.9 GB, 2 containers use 211 MB"
    var summary: String {
        guard statsKnown else { return "Docker \(vmFormatted)" }
        if isIdle { return "Docker \(vmFormatted), no containers" }
        return "Docker \(vmFormatted), \(containerCount) container\(containerCount == 1 ? " uses" : "s use") \(containerFormatted)"
    }

    /// Large enough for a row at the top of the popover.
    var isLarge: Bool { vmMemoryMB >= 2048 }

    var containerFormatted: String {
        containerMemoryMB >= 1024 ? String(format: "%.1f GB", Double(containerMemoryMB) / 1024) : "\(containerMemoryMB) MB"
    }
}

/// Detect Docker Desktop VM memory and actual container usage.
func getDockerStats() -> DockerStats? {
    // Step 1: Find Docker VM processes (com.docker.hyperkit, vms/0/*, Docker Desktop, etc.)
    let psPipe = Pipe()
    let psProc = Process()
    psProc.executableURL = URL(fileURLWithPath: "/bin/ps")
    psProc.arguments = ["-Ao", "pid=,rss=,args="]
    psProc.standardOutput = psPipe
    psProc.standardError = FileHandle.nullDevice

    do { try psProc.run() } catch { return nil }
    killAfter(psProc, seconds: 15)
    let psData = psPipe.fileHandleForReading.readDataToEndOfFile()
    psProc.waitUntilExit()
    guard let psOutput = String(data: psData, encoding: .utf8) else { return nil }

    var rows: [(pid: Int32, rssKB: Int, args: String)] = []
    for line in psOutput.split(separator: "\n") {
        let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count == 3, let pid = Int32(parts[0]), let rss = Int(parts[1]) else { continue }
        rows.append((pid, processMemoryKB(pid, rssKB: rss), String(parts[2])))
    }
    guard let vmMB = VirtualMachines.dockerMemoryMB(
        rows: rows, owner: VirtualMachines.responsiblePid, footprintMB: processFootprintMB) else { return nil }

    // Step 2: Query docker stats for actual container memory usage
    var containerMemoryMB = 0
    var containerCount = 0
    var statsKnown = false

    // When Docker Desktop hangs, `docker stats` never ends, and each
    // refresh adds one more. So: a 5 s limit,
    // and after a hang no new call for 5 minutes.
    let dockerPipe = Pipe()
    let dockerProc = Process()
    // A GUI app gets PATH=/usr/bin:/bin:/usr/sbin:/sbin, without docker.
    var notAnswering = DockerStatsGate.isPaused
    dockerProc.executableURL = URL(fileURLWithPath: dockerCLIPath() ?? "/usr/bin/false")
    dockerProc.arguments = ["stats", "--no-stream", "--format", "{{.MemUsage}}"]
    dockerProc.standardOutput = dockerPipe
    dockerProc.standardError = FileHandle.nullDevice

    do {
        guard DockerStatsGate.mayCall() else { throw CocoaError(.featureUnsupported) }
        try dockerProc.run()
        killAfter(dockerProc, seconds: 5) { DockerStatsGate.hung() }
        let dockerData = dockerPipe.fileHandleForReading.readDataToEndOfFile()
        dockerProc.waitUntilExit()
        // A timeout calls hung(), which sets the pause, whatever the exit.
        if dockerProc.terminationReason == .uncaughtSignal || DockerStatsGate.isPaused { notAnswering = true }

        if dockerProc.terminationStatus == 0,
           let dockerOutput = String(data: dockerData, encoding: .utf8) {
            statsKnown = true
            for line in dockerOutput.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                // Format: "123.4MiB / 7.775GiB" — we want the first part
                let parts = trimmed.components(separatedBy: " / ")
                guard let usagePart = parts.first else { continue }
                containerMemoryMB += parseMemoryString(usagePart)
                containerCount += 1
            }
        }
    } catch {
        // docker CLI not available or not running — we still know the VM is up
    }

    return DockerStats(
        vmMemoryMB: vmMB,
        containerMemoryMB: containerMemoryMB,
        containerCount: containerCount,
        isRunning: true,
        isIdle: statsKnown && containerCount == 0,
        statsKnown: statsKnown,
        notAnswering: notAnswering && !statsKnown
    )
}

/// Parse Docker memory strings like "123.4MiB", "1.5GiB", "456KiB"
private func parseMemoryString(_ s: String) -> Int {
    let trimmed = s.trimmingCharacters(in: .whitespaces)
    if trimmed.hasSuffix("GiB") {
        let num = Double(trimmed.dropLast(3)) ?? 0
        return Int(num * 1024)
    } else if trimmed.hasSuffix("MiB") {
        let num = Double(trimmed.dropLast(3)) ?? 0
        return Int(num)
    } else if trimmed.hasSuffix("KiB") {
        let num = Double(trimmed.dropLast(3)) ?? 0
        return Int(num / 1024)
    } else if trimmed.hasSuffix("B") {
        return 0
    }
    return 0
}

/// Restart Docker Desktop VM to reclaim hoarded memory.
/// Containers will restart automatically after the VM reboots.
func restartDockerVM(completion: @escaping (Bool, String) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
        let r = restartDockerDesktop()
        DispatchQueue.main.async { completion(r.ok, r.message) }
    }
}

/// The user's Docker Desktop processes (the app, its backend, the VM).
/// com.docker.vmnetd runs as root and stays.
func dockerDesktopPIDs() -> [pid_t] {
    // pgrep -f matches the whole command line (a `tail -f` on a file in the
    // bundle too): keep only processes whose executable is in the bundle.
    runTool("/usr/bin/pgrep", ["-u", "\(getuid())", "-f", "/Applications/Docker.app/"])
        .split(separator: "\n").compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
        .filter { pid in
            var buf = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return false }
            return String(cString: buf).hasPrefix("/Applications/Docker.app/Contents/")
        }
}

private let dockerRestartLock = NSLock()
private var dockerRestartRunning = false

/// Quit Docker Desktop and start it again. A hung Docker Desktop does not
/// answer the quit request: after 60 s its processes get SIGTERM, then
/// SIGKILL. Running containers stop. Blocks for up to 4 minutes.
func restartDockerDesktop() -> (ok: Bool, message: String) {
    // One restart at a time: a second click would quit the Docker that the
    // first one starts.
    dockerRestartLock.lock()
    if dockerRestartRunning { dockerRestartLock.unlock(); return (false, "A Docker Desktop restart already runs.") }
    dockerRestartRunning = true
    dockerRestartLock.unlock()
    defer { dockerRestartLock.lock(); dockerRestartRunning = false; dockerRestartLock.unlock() }

    let quit = Process()
    quit.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    quit.arguments = ["-e", "tell application \"Docker\" to quit"]
    quit.standardOutput = FileHandle.nullDevice
    quit.standardError = FileHandle.nullDevice
    if (try? quit.run()) != nil {
        killAfter(quit, seconds: 20)
        quit.waitUntilExit()
    }

    func waitGone(_ seconds: Int) -> Bool {
        for _ in 0..<seconds {
            if dockerDesktopPIDs().isEmpty { return true }
            Thread.sleep(forTimeInterval: 1)
        }
        return dockerDesktopPIDs().isEmpty
    }

    var forced = false
    if !waitGone(60) {
        forced = true
        for pid in dockerDesktopPIDs() { kill(pid, SIGTERM) }
        if !waitGone(10) {
            for pid in dockerDesktopPIDs() { kill(pid, SIGKILL) }
            _ = waitGone(5)
        }
    }
    let how = forced ? "Docker Desktop did not quit, so DevPulse stopped it" : "Docker Desktop quit"
    guard dockerDesktopPIDs().isEmpty else {
        appendGuardrailLog("Docker restart failed: processes still run after SIGKILL")
        return (false, "Docker Desktop still runs. Quit it in Activity Monitor.")
    }

    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    open.arguments = ["-a", "Docker"]
    guard (try? open.run()) != nil else { return (false, "\(how), but it did not start again.") }
    killAfter(open, seconds: 30)
    open.waitUntilExit()
    guard open.terminationStatus == 0 else {
        appendGuardrailLog("Docker restart — \(how), but open -a Docker failed")
        return (false, "\(how), but it did not start again. Start it from Applications.")
    }

    // Wait for the engine to answer (2 minutes at most).
    var answers = false
    if let docker = dockerCLIPath() {
        for _ in 0..<12 {
            Thread.sleep(forTimeInterval: 10)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: docker)
            p.arguments = ["version", "--format", "{{.Server.Version}}"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { break }
            killAfter(p, seconds: 5)
            p.waitUntilExit()
            if p.terminationStatus == 0 { answers = true; break }
        }
    }
    DockerStatsGate.reset()
    let msg = "\(how) and started again." + (answers ? " The engine answers." : " The engine does not answer yet.")
    appendGuardrailLog("Docker restart — \(msg)")
    return (true, msg)
}

/// Check if OrbStack is installed as a lighter Docker alternative.
func isOrbStackInstalled() -> Bool {
    FileManager.default.fileExists(atPath: "/Applications/OrbStack.app")
}

/// Check if Docker waste is chronic (consistently high over multiple checks).
/// Returns true if Docker VM waste > 2 GB on average.
func isDockerWasteChronic(stats: DockerStats?) -> Bool {
    guard let stats = stats, stats.isRunning else { return false }
    return stats.wasteMB > 2048
}

// MARK: - Electron Duplicate Detection

struct ElectronStats {
    let appCount: Int              // Number of Electron apps running
    let totalMemoryMB: Int         // Total memory across all Electron apps
    let perRuntimeOverheadMB: Int  // Estimated per-runtime overhead
    let duplicateWasteMB: Int      // Waste from duplicate runtimes (N-1 copies)
    let apps: [(name: String, memoryMB: Int)]
}

/// Detect running Electron apps and estimate duplicate runtime overhead.
/// Each Electron app bundles its own Chromium runtime (~150-300 MB overhead).
/// If you run 5 Electron apps, you're paying that overhead 5 times.
func getElectronStats(processes: [ProcessInfo_Memory]) -> ElectronStats? {
    let electronApps: Set<String> = [
        "Chrome", "Cursor", "Slack", "Discord", "Notion",
        "Figma", "Postman", "1Password", "Claude App",
        "Spotify", "VS Code", "Obsidian", "Linear",
        "Microsoft Teams", "Zoom"
    ]

    // Non-Electron apps in the set above (they use Chromium but aren't "duplicate waste")
    let browserApps: Set<String> = ["Chrome"]

    var electronProcs: [(name: String, memoryMB: Int)] = []

    for proc in processes {
        if electronApps.contains(proc.name) && !browserApps.contains(proc.name) {
            electronProcs.append((name: proc.name, memoryMB: proc.memoryMB))
        }
    }

    guard electronProcs.count >= 2 else { return nil }

    // Estimated Chromium runtime overhead per Electron app: ~200 MB
    let runtimeOverhead = 200
    // First Electron app doesn't count as waste — it's the "base cost"
    let duplicateWaste = (electronProcs.count - 1) * runtimeOverhead

    let totalMB = electronProcs.reduce(0) { $0 + $1.memoryMB }

    return ElectronStats(
        appCount: electronProcs.count,
        totalMemoryMB: totalMB,
        perRuntimeOverheadMB: runtimeOverhead,
        duplicateWasteMB: duplicateWaste,
        apps: electronProcs.sorted { $0.memoryMB > $1.memoryMB }
    )
}

// MARK: - Zombie Detection

enum ZombieKind: String {
    case orphan = "orphan"         // ppid == 1, no terminal — fully abandoned
    case staleLSP = "stale LSP"    // LSP server for project not open in any IDE
    case staleWatcher = "watcher"  // File watcher for project not open in any IDE
}

struct ZombieGroup {
    let project: String
    let pids: [Int32]
    let totalMB: Int
    let count: Int
    let sampleArgs: String
    let kind: ZombieKind
}

/// True when a Claude Code agent started the process: an ancestor is a live
/// `claude`, or its environment carries Claude Code's markers. The environment
/// survives reparenting, so this also catches orphans whose session has ended.
func isAgentOwned(pid: Int32, parentOf: [Int32: (ppid: Int32, name: String)]) -> Bool {
    var cur = parentOf[pid]?.ppid ?? 1
    var hops = 0
    while cur > 1, hops < 32, let entry = parentOf[cur] {
        if entry.name == "claude" { return true }
        cur = entry.ppid
        hops += 1
    }
    return processEnvironment(pid: pid).contains {
        $0.hasPrefix("CLAUDECODE=") || $0.hasPrefix("CLAUDE_CODE_ENTRYPOINT=")
    }
}

/// The environment of a process owned by the same user, read via KERN_PROCARGS2.
/// Layout: argc (Int32), exec path, padding NULs, argv[argc], then env strings.
func processEnvironment(pid: Int32) -> [String] {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
    var buf = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
    let argc = buf.withUnsafeBytes { Int($0.load(as: Int32.self)) }
    let strings = buf[4..<size].split(separator: 0, omittingEmptySubsequences: true)
        .map { String(decoding: $0, as: UTF8.self) }
    // strings[0] is the exec path, strings[1...argc] are argv.
    guard strings.count > argc + 1 else { return [] }
    return Array(strings[(argc + 1)...])
}

/// Detect zombie processes:
/// 1. Orphaned: ppid == 1 with no terminal (classic zombies)
/// 2. Stale LSPs: language servers running for projects with no open IDE
/// 3. Stale watchers: file watchers (fswatch, chokidar, nodemon, esbuild) for closed projects
/// Pids of the running jobs in the user's launchd domain (`launchctl list`):
/// LaunchAgents and apps that launchd started and keeps alive.
func launchdServicePids() -> Set<Int32> {
    let pipe = Pipe()
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    proc.arguments = ["list"]
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    do { try proc.run() } catch { return [] }
    killAfter(proc, seconds: 15)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    return parseLaunchctlListPids(String(decoding: data, as: UTF8.self))
}

/// Parse `launchctl list` ("PID\tStatus\tLabel"); "-" means not running.
func parseLaunchctlListPids(_ output: String) -> Set<Int32> {
    var out: Set<Int32> = []
    for line in output.split(separator: "\n") {
        guard let first = line.split(separator: "\t").first, let pid = Int32(first), pid > 1 else { continue }
        out.insert(pid)
    }
    return out
}

/// True when `pid` or one of its ancestors is in `set`.
func hasAncestor(pid: Int32, in set: Set<Int32>, parentOf: [Int32: (ppid: Int32, name: String)]) -> Bool {
    var cur = pid
    for _ in 0..<32 {
        if set.contains(cur) { return true }
        guard let p = parentOf[cur]?.ppid, p > 1 else { return false }
        cur = p
    }
    return false
}

func getZombieProcesses() -> [ZombieGroup] {
    let pipe = Pipe()
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/ps")
    proc.arguments = ["-Ao", "pid=,ppid=,tty=,rss=,args="]
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice

    do { try proc.run() } catch { return [] }
    killAfter(proc, seconds: 15)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    guard let output = String(data: data, encoding: .utf8) else { return [] }

    // Process categories
    let orphanNames: Set<String> = [
        "node", "npm", "yarn", "pnpm", "tsx", "ts-node",
        "tsserver", "eslint_d", "prettier",
        "esbuild", "webpack", "vite", "next-router-worker",
        "fswatch", "chokidar", "nodemon",
        "gopls", "rust-analyzer", "sourcekit-lsp", "clangd", "pylsp",
        "doppler"
    ]

    let lspNames: Set<String> = [
        "gopls", "rust-analyzer", "sourcekit-lsp", "clangd", "pylsp",
        "tsserver", "typescript-language-server", "vscode-json-languageserver",
        "eslint_d", "prettier_d", "biome",
        "lua-language-server", "ruby-lsp", "solargraph",
        "tailwindcss-language-server", "astro-ls", "svelte-language-server"
    ]

    let watcherNames: Set<String> = [
        "fswatch", "chokidar", "nodemon", "watchman",
        "esbuild", "vite", "webpack", "next-router-worker",
        "turbopack", "parcel"
    ]

    // Get projects with open IDE windows (for stale detection)
    let openProjects = getOpenIDEProjects()

    struct DetectedProc {
        let pid: Int32
        let rss: Int
        let args: String
        let project: String
        let kind: ZombieKind
    }

    var detected: [DetectedProc] = []
    let services = launchdServicePids()

    // Parent map, so a candidate whose ancestor is a live `claude` is skipped.
    var parentOf: [Int32: (ppid: Int32, name: String)] = [:]
    for line in output.components(separatedBy: "\n") {
        let p = line.trimmingCharacters(in: .whitespaces)
            .split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
        guard p.count == 5, let pid = Int32(p[0]), let ppid = Int32(p[1]) else { continue }
        let exec = String(p[4]).components(separatedBy: " ").first ?? ""
        parentOf[pid] = (ppid, exec.components(separatedBy: "/").last ?? exec)
    }

    for line in output.components(separatedBy: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { continue }

        let parts = trimmed.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
        guard parts.count == 5,
              let pid = Int32(parts[0]),
              let ppid = Int32(parts[1]),
              let psRSS = Int(parts[3]) else { continue }

        let tty = String(parts[2])
        let args = String(parts[4])

        let execPath = args.components(separatedBy: " ").first ?? args
        let name = execPath.components(separatedBy: "/").last ?? execPath
        let baseName = name.components(separatedBy: "[").first?
            .trimmingCharacters(in: .whitespaces) ?? name

        let rss = processMemoryKB(pid, rssKB: psRSS)
        let mb = rss / 1024
        guard mb >= 5 else { continue }

        // Never touch work that a Claude Code agent started (dev servers,
        // watchers, background jobs), even after it is reparented to launchd.
        let isCandidate = (ppid == 1 && tty == "??" && (orphanNames.contains(baseName) || baseName == "node"))
            || lspNames.contains(baseName) || watcherNames.contains(baseName)
        if isCandidate && isAgentOwned(pid: pid, parentOf: parentOf) { continue }
        // Never touch a launchd service (a LaunchAgent with KeepAlive) or its
        // children. Its parent is launchd, so it looks like an orphan; killing
        // it only makes launchd start it again, without end.
        if isCandidate && hasAncestor(pid: pid, in: services, parentOf: parentOf) { continue }

        // Extract project from args
        var project: String? = nil
        if let range = args.range(of: #"/Users/[^/]+/[Aa]pps/([^/]+)"#, options: .regularExpression) {
            project = String(args[range]).components(separatedBy: "/").last
        }

        // 1. Classic orphans: ppid == 1, no terminal, known dev process
        if ppid == 1 && tty == "??" && (orphanNames.contains(baseName) || baseName == "node") {
            detected.append(DetectedProc(
                pid: pid, rss: rss, args: args,
                project: project ?? "unknown",
                kind: .orphan
            ))
            continue
        }

        // 2. Stale LSP servers: running for a project not open in any IDE
        if lspNames.contains(baseName), let proj = project, !openProjects.contains(proj) {
            detected.append(DetectedProc(
                pid: pid, rss: rss, args: args,
                project: proj,
                kind: .staleLSP
            ))
            continue
        }

        // 3. Stale file watchers: running for a project not open in any IDE
        if watcherNames.contains(baseName), let proj = project, !openProjects.contains(proj) {
            detected.append(DetectedProc(
                pid: pid, rss: rss, args: args,
                project: proj,
                kind: .staleWatcher
            ))
            continue
        }
    }

    // Group by project + kind
    struct GroupKey: Hashable {
        let project: String
        let kind: ZombieKind
    }
    var groups: [GroupKey: (pids: [Int32], totalMB: Int, count: Int, sampleArgs: String)] = [:]

    for d in detected {
        let key = GroupKey(project: d.project, kind: d.kind)
        var g = groups[key] ?? (pids: [], totalMB: 0, count: 0, sampleArgs: d.args)
        g.pids.append(d.pid)
        g.totalMB += d.rss / 1024
        g.count += 1
        groups[key] = g
    }

    return groups.map { key, g in
        ZombieGroup(
            project: key.project,
            pids: g.pids,
            totalMB: g.totalMB,
            count: g.count,
            sampleArgs: g.sampleArgs,
            kind: key.kind
        )
    }.sorted { $0.totalMB > $1.totalMB }
}

/// Stops `docker stats` calls for a while after one hangs.
/// The docker CLI: PATH first, then the places Docker Desktop installs it.
func dockerCLIPath() -> String? {
    let fm = FileManager.default
    var dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
    dirs += ["/usr/local/bin", "/opt/homebrew/bin", NSHomeDirectory() + "/.docker/bin",
             "/Applications/Docker.app/Contents/Resources/bin"]
    return dirs.map { $0 + "/docker" }.first { fm.isExecutableFile(atPath: $0) }
}

enum DockerStatsGate {
    private static let lock = NSLock()
    private static var pauseUntil = Date.distantPast

    static func mayCall() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return Date() >= pauseUntil
    }

    /// True while calls are paused after a hang: Docker Desktop does not answer.
    static var isPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return Date() < pauseUntil
    }

    static func hung() {
        lock.lock(); defer { lock.unlock() }
        pauseUntil = Date().addingTimeInterval(300)
    }

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        pauseUntil = .distantPast
    }
}

/// SIGTERM `proc` after `seconds`, and SIGKILL it 2 s later if it still
/// runs. Calls `onTimeout` when it had to stop it.
func killAfter(_ proc: Process, seconds: Double, onTimeout: (() -> Void)? = nil) {
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) {
        guard proc.isRunning else { return }
        onTimeout?()
        let pid = proc.processIdentifier
        proc.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            if proc.isRunning { kill(pid, SIGKILL) }
        }
    }
}
