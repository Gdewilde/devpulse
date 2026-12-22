import Foundation

// MARK: - Owner prune commands
//
// A tool knows its own cache best. `pnpm store prune` removes only the
// packages no project links to. Deleting the store folder frees little (its
// files share their blocks with node_modules through clones or hard links),
// and the next install downloads everything again. So DevPulse runs each
// tool's own prune command, never `rm` on the folder. Each command:
//   - runs only when that tool is not working (an install that runs during a
//     prune can fail or leave a broken cache),
//   - keeps what is in use or recent (Docker: build cache of the last 7 days;
//     Homebrew: downloads of the last 7 days),
//   - is measured before and after: the folder (clone-aware, see FileSizer)
//     and the free space of the disk.

struct PruneTask: Equatable {
    let id: String
    let title: String
    /// Binary name, found on PATH and in the usual install folders.
    let tool: String
    let args: [String]
    /// The cache folder: a fixed path, or the tool prints it.
    let folder: Folder
    /// `pgrep -f` patterns: when one matches, the tool is working; skip.
    let busyPatterns: [String]
    /// What stays, in words.
    let keeps: String
    var timeout: Double = 600

    enum Folder: Equatable {
        case none
        case path(String)
        /// Run the tool with these arguments; the first line is the path.
        case ask([String])
    }

    var commandLine: String { ([tool] + args).joined(separator: " ") }
}

enum PruneCatalog {
    static func tasks(home: String = NSHomeDirectory()) -> [PruneTask] {
        [
            PruneTask(id: "docker", title: "Docker build cache", tool: "docker",
                      args: ["builder", "prune", "-f", "--filter", "until=168h"], folder: .none,
                      busyPatterns: ["docker(-buildx)? (buildx )?(build|compose .*build)"],
                      keeps: "build cache used in the last 7 days. Docker Desktop gives the space back to macOS a few minutes later",
                      timeout: 900),
            PruneTask(id: "pnpm", title: "pnpm store", tool: "pnpm", args: ["store", "prune"],
                      folder: .ask(["store", "path"]),
                      busyPatterns: ["pnpm(\\.cjs)? (i|install|add|update|up|rebuild|dlx)( |$)"],
                      keeps: "every package a project on this Mac links to"),
            PruneTask(id: "uv", title: "uv cache", tool: "uv", args: ["cache", "prune"],
                      folder: .ask(["cache", "dir"]),
                      busyPatterns: ["(^|/)uv (pip|sync|add|run|tool|venv|lock)( |$)", "(^|/)uvx "],
                      keeps: "the packages in use; removes old and unused entries"),
            PruneTask(id: "brew", title: "Homebrew downloads", tool: "brew", args: ["cleanup", "--prune=7", "-s"],
                      folder: .ask(["--cache"]),
                      busyPatterns: ["Homebrew/Library/Homebrew/brew\\.rb", "(^|/)brew (install|upgrade|reinstall|update)"],
                      keeps: "the installed versions and downloads of the last 7 days"),
            PruneTask(id: "npm", title: "npm cache", tool: "npm", args: ["cache", "clean", "--force"],
                      folder: .path(home + "/.npm/_cacache"),
                      busyPatterns: ["npm(-cli\\.js)? (i|install|ci|add|update|rebuild)( |$)"],
                      keeps: "nothing: npm downloads the packages again when it needs them"),
            PruneTask(id: "yarn", title: "Yarn cache", tool: "yarn", args: ["cache", "clean"],
                      folder: .ask(["cache", "dir"]),
                      busyPatterns: ["yarn(\\.js|\\.cjs)? (install|add|upgrade)( |$)"],
                      keeps: "nothing: Yarn downloads the packages again"),
            PruneTask(id: "bun", title: "Bun cache", tool: "bun", args: ["pm", "cache", "rm"],
                      folder: .path(home + "/.bun/install/cache"),
                      busyPatterns: ["(^|/)bun (i|install|add|update)( |$)"],
                      keeps: "nothing: Bun downloads the packages again"),
            PruneTask(id: "go", title: "Go build cache", tool: "go", args: ["clean", "-cache"],
                      folder: .ask(["env", "GOCACHE"]),
                      busyPatterns: ["(^|/)go (build|test|run|install|vet)( |$)", "gopls"],
                      keeps: "the module downloads; the next build is slower once"),
            PruneTask(id: "pip", title: "pip cache", tool: "pip3", args: ["cache", "purge"],
                      folder: .ask(["cache", "dir"]),
                      busyPatterns: ["pip3? install"],
                      keeps: "nothing: pip downloads the wheels again"),
            PruneTask(id: "simulators", title: "Unavailable iOS simulators", tool: "xcrun",
                      args: ["simctl", "delete", "unavailable"],
                      folder: .path(home + "/Library/Developer/CoreSimulator/Devices"),
                      busyPatterns: ["Simulator\\.app/Contents/MacOS/Simulator", "xcodebuild"],
                      keeps: "every simulator for an installed runtime"),
        ]
    }
}

/// What a task would do now: found, busy, sizes.
struct PrunePlan {
    let task: PruneTask
    /// Nil when the tool is not installed.
    let toolPath: String?
    let folderPath: String?
    let size: SpaceUse?
    /// PIDs that hold the tool busy.
    let busyPIDs: [Int32]
    /// Docker only: the build cache Docker reports, all ages.
    var dockerCacheMB: Int? = nil

    enum State: Equatable { case ready, notInstalled, busy, empty }

    var state: State {
        if toolPath == nil { return .notInstalled }
        if !busyPIDs.isEmpty { return .busy }
        if task.id == "docker" { return (dockerCacheMB ?? 0) > 0 ? .ready : .empty }
        if folderPath == nil { return .ready }
        guard let s = size else { return .empty }
        return s.usesBytes > 0 ? .ready : .empty
    }
}

struct PruneResult {
    let task: PruneTask
    let ran: Bool
    let exitCode: Int32
    /// Folder size before and after; nil without a folder.
    let before: SpaceUse?
    let after: SpaceUse?
    /// Free space of the disk before and after, in MB.
    let diskBeforeMB: Int
    let diskAfterMB: Int
    let note: String

    /// What the folder lost. The disk change also counts other writes at the
    /// same time, so the folder is the better number when there is one.
    var folderFreedMB: Int? {
        guard let b = before, let a = after else { return nil }
        return max(0, b.usesMB - a.usesMB)
    }
    var diskFreedMB: Int { diskAfterMB - diskBeforeMB }
}

enum PruneRules {
    /// The prunes in the disk watch's safe clean. Docker and the package
    /// caches (npm, pnpm, Yarn, Bun, Homebrew, pip) have their own quick win.
    static let autoIDs: Set<String> = ["uv", "go", "simulators"]

    /// The folders to search for a tool, after PATH.
    static func searchDirs(home: String, path: String?) -> [String] {
        var dirs = (path ?? "").split(separator: ":").map(String.init)
        dirs += ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", home + "/.local/bin", home + "/.cargo/bin",
                 home + "/Library/pnpm", home + "/.bun/bin", home + "/go/bin", "/usr/local/go/bin"]
        // nvm: the newest Node first, so npm and pnpm match the default shell.
        let nvm = home + "/.nvm/versions/node"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvm) {
            dirs += versions.sorted { versionKey($0).lexicographicallyPrecedes(versionKey($1)) }.reversed()
                .map { "\(nvm)/\($0)/bin" }
        }
        var seen = Set<String>()
        return dirs.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    static func versionKey(_ v: String) -> [Int] {
        v.trimmingCharacters(in: CharacterSet(charactersIn: "v")).split(separator: ".").map { Int($0) ?? 0 }
    }

    /// The first executable `name` in `dirs`.
    static func find(_ name: String, in dirs: [String]) -> String? {
        for d in dirs {
            let p = d + "/" + name
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    /// A folder a tool printed: an absolute path that exists, inside home or
    /// /opt/homebrew or /usr/local. Anything else is not measured.
    static func acceptFolder(_ printed: String, home: String) -> String? {
        let p = printed.split(separator: "\n").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard p.hasPrefix("/"), !p.contains("/../") else { return nil }
        let allowed = [home + "/", "/opt/homebrew/", "/usr/local/", "/private/var/folders/"]
        guard allowed.contains(where: { p.hasPrefix($0) }) else { return nil }
        return p
    }

    /// The pgrep lines that are real users of the tool, not DevPulse itself
    /// or the shell that runs this check.
    static func busyPIDs(pgrepOutput: String, ownPID: Int32, parentPID: Int32) -> [Int32] {
        pgrepOutput.split(separator: "\n").compactMap { line -> Int32? in
            let parts = line.split(separator: " ", maxSplits: 1)
            guard let pid = Int32(parts.first ?? "") else { return nil }
            if pid == ownPID || pid == parentPID { return nil }
            let cmd = parts.count > 1 ? String(parts[1]) : ""
            if cmd.contains("pgrep") || cmd.contains("devpulse prune") || cmd.contains("DevPulse prune") { return nil }
            return pid
        }
    }

    /// Only the ids the user named, in catalog order. Unknown ids come back
    /// in `unknown`.
    static func select(_ tasks: [PruneTask], only: [String]?) -> (tasks: [PruneTask], unknown: [String]) {
        guard let only, !only.isEmpty else { return (tasks, []) }
        let ids = Set(tasks.map(\.id))
        return (tasks.filter { only.contains($0.id) }, only.filter { !ids.contains($0) })
    }
}

enum OwnerPrune {
    static func environmentPath(home: String) -> String {
        PruneRules.searchDirs(home: home, path: ProcessInfo.processInfo.environment["PATH"]).joined(separator: ":")
    }

    /// Run a tool with a time limit. Returns the exit code and stdout.
    @discardableResult
    static func run(_ path: String, _ args: [String], timeout: Double, home: String) -> (code: Int32, out: String) {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = environmentPath(home: home)
        env["CI"] = "1" // no prompts, no progress bars
        p.environment = env
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return (-1, "") }
        killAfter(p, seconds: timeout)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func busy(_ task: PruneTask) -> [Int32] {
        var out: [Int32] = []
        for pattern in task.busyPatterns {
            let r = runTool("/usr/bin/pgrep", ["-lf", pattern])
            out += PruneRules.busyPIDs(pgrepOutput: r, ownPID: getpid(), parentPID: getppid())
        }
        return Array(Set(out)).sorted()
    }

    static func plan(_ task: PruneTask, home: String = NSHomeDirectory(), measure: Bool = true) -> PrunePlan {
        let dirs = PruneRules.searchDirs(home: home, path: ProcessInfo.processInfo.environment["PATH"])
        guard let tool = PruneRules.find(task.tool, in: dirs) else {
            return PrunePlan(task: task, toolPath: nil, folderPath: nil, size: nil, busyPIDs: [])
        }
        // simctl needs Xcode, not only the command line tools.
        if task.id == "simulators", run(tool, ["--find", "simctl"], timeout: 10, home: home).code != 0 {
            return PrunePlan(task: task, toolPath: nil, folderPath: nil, size: nil, busyPIDs: [])
        }
        var folder: String?
        switch task.folder {
        case .none: folder = nil
        case .path(let p): folder = FileManager.default.fileExists(atPath: p) ? p : nil
        case .ask(let args):
            let r = run(tool, args, timeout: 20, home: home)
            if r.code == 0, let p = PruneRules.acceptFolder(r.out, home: home),
               FileManager.default.fileExists(atPath: p) { folder = p }
        }
        var plan = PrunePlan(task: task, toolPath: tool, folderPath: folder,
                             size: measure ? folder.map(FileSizer.measure) : nil, busyPIDs: busy(task))
        if task.id == "docker" {
            let d = scanDockerCache() // gives up after 10 s when Docker hangs
            plan.dockerCacheMB = d.available ? d.buildCacheMB : 0
        }
        return plan
    }

    /// Run one planned task. Checks again that the tool is not busy.
    static func execute(_ plan: PrunePlan, home: String = NSHomeDirectory()) -> PruneResult {
        let task = plan.task
        let diskBefore = currentDiskStatus()?.freeMB ?? 0
        func skipped(_ note: String) -> PruneResult {
            PruneResult(task: task, ran: false, exitCode: 0, before: plan.size, after: plan.size,
                        diskBeforeMB: diskBefore, diskAfterMB: diskBefore, note: note)
        }
        guard let tool = plan.toolPath else { return skipped("not installed") }
        let busyNow = busy(task)
        if !busyNow.isEmpty {
            return skipped("\(task.tool) is working (PID \(busyNow.map(String.init).joined(separator: ", "))). Try again when it ends")
        }
        let before = plan.folderPath.map(FileSizer.measure)
        let r = run(tool, task.args, timeout: task.timeout, home: home)
        let after = plan.folderPath.map(FileSizer.measure)
        let diskAfter = currentDiskStatus()?.freeMB ?? diskBefore
        let note = r.code == 0 ? "kept \(task.keeps)" : "\(task.commandLine) stopped with exit code \(r.code)"
        let result = PruneResult(task: task, ran: true, exitCode: r.code, before: before, after: after,
                                 diskBeforeMB: diskBefore, diskAfterMB: diskAfter, note: note)
        let freed = result.folderFreedMB.map(formatMB) ?? "disk \(formatMB(max(0, result.diskFreedMB)))"
        appendGuardrailLog("Prune \(task.id): \(task.commandLine) — exit \(r.code), freed \(freed)")
        return result
    }
}
