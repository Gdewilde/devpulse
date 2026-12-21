import Foundation
import CoreServices

// MARK: - Churn watch (what makes fseventsd grow)
//
// fseventsd keeps a record of every file change on the Mac, for each
// program that watches files. It grew to 52 GB on 20 Dec 2026, but it stays
// under 10 MB for hours at a time: it grows in bursts. Spotlight is off on
// this Mac, so Spotlight is not the cause. The cause is a burst of file
// changes (an install, a build, a dev server, a test run in a worktree), or
// a program that watches files and stops reading its events (a hung Docker
// Desktop).
//
// ChurnWatch listens to the same file events (one directory event per
// folder per 5 s, so it costs little) and counts them per folder group, per
// hour. The guardrail adds the fseventsd size each 5 minutes. Then the
// hour in which fseventsd grew shows which folders changed most in it.
//
// Stored in ~/Library/Application Support/DevPulse/churn.json (48 hours).
// Read with: devpulse churn
//
// Change counts say where files change, not where the disk space goes. So
// each 30 minutes ChurnWatch also measures (du) the folders with the most
// changes in the last hour, and keeps their sizes for 48 hours. On 21 Dec
// 2026 three test-build caches in ~/Apps/wt-* held 43 GB, and the disk
// lost 46 GB in 50 minutes. Stored in folder-sizes.json.

struct ChurnHour: Codable, Equatable {
    let start: Date
    var counts: [String: Int]
    var fseventsdMB: Int?
}

struct FolderSize: Codable, Equatable {
    let time: Date
    let mb: Int
}

struct FolderGrowth: Equatable {
    let group: String
    let mb: Int
    let growthMB: Int
    let hours: Double
}

enum ChurnRules {
    /// Folders that hold generated files: a group ends at the first one.
    static let generated: Set<String> = [
        "node_modules", ".next", ".git", "DerivedData", ".turbo", "dist", "build", "target", ".venv",
        "__pycache__", "Caches", ".cache", ".pnpm-store", "coverage", ".nuxt", ".svelte-kit", ".expo",
        "Pods", ".gradle", "out", "tmp", ".parcel-cache", ".vercel", ".wrangler",
    ]
    /// A group also ends at the folder after one of these, so that each
    /// worktree is its own group.
    static let containers: Set<String> = ["worktrees", "workspaces"]

    /// The group for a changed folder, as a path that starts with "~".
    /// Nil for folders outside the home folder and for DevPulse's own files.
    static func group(for path: String, home: String) -> String? {
        guard path == home || path.hasPrefix(home + "/") else { return nil }
        let rel = path.dropFirst(home.count).split(separator: "/").map(String.init)
        guard !rel.isEmpty else { return "~" }
        if rel.starts(with: ["Library", "Application Support", "DevPulse"]) { return nil }

        // Default depth: ~/Apps/<repo>, ~/Library/<a>/<b>, ~/<a>/<b>.
        let base = rel[0] == "Library" ? 3 : 2
        var depth = base
        if let g = rel.firstIndex(where: { generated.contains($0) }) {
            depth = max(g + 1, base)
        } else if let c = rel.firstIndex(where: { containers.contains($0) }) {
            depth = max(c + 2, base)
        }
        return "~/" + rel.prefix(depth).joined(separator: "/")
    }

    /// Sum of counts per group over `hours`, most first.
    static func top(_ hours: [ChurnHour], limit: Int) -> [(group: String, count: Int)] {
        var sum: [String: Int] = [:]
        for h in hours { for (g, c) in h.counts { sum[g, default: 0] += c } }
        return sum.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(limit).map { ($0.key, $0.value) }
    }

    /// Hours in which fseventsd grew by at least `minGrowthMB` since the
    /// hour before, with the growth.
    static func growthHours(_ hours: [ChurnHour], minGrowthMB: Int = 256) -> [(hour: ChurnHour, growthMB: Int)] {
        let sorted = hours.sorted { $0.start < $1.start }
        var out: [(ChurnHour, Int)] = []
        var last: Int?
        for h in sorted {
            guard let mb = h.fseventsdMB else { continue }
            if let l = last, mb - l >= minGrowthMB { out.append((h, mb - l)) }
            last = mb
        }
        return out
    }

    /// What a group is, in a few words, from its last folder name.
    static func describe(_ group: String) -> String? {
        let last = (group as NSString).lastPathComponent
        switch last {
        case "node_modules", ".pnpm-store": return "package installs"
        case ".next", ".nuxt", ".svelte-kit", ".turbo", ".parcel-cache", ".vercel", ".wrangler":
            return "a dev server or build"
        case "dist", "build", "out", "target", "DerivedData", ".gradle": return "build output"
        case ".git": return "git commands"
        case "Caches": return "an app cache"
        case ".cache": return group.hasPrefix("~/Apps/") ? "a build or tool cache" : "an app cache"
        case "coverage": return "test coverage"
        default:
            if group.contains("/worktrees/") || group.contains("/workspaces/") { return "an agent worktree" }
            if group.hasPrefix("~/Library/Application Support/Google") { return "Chrome" }
            return nil
        }
    }

    /// The growth of each measured folder over the last `hours`: from the
    /// oldest sample in the window to the newest. Needs samples at least 20
    /// minutes apart. Only growth of `minGrowthMB` or more; most first.
    static func growth(_ sizes: [String: [FolderSize]], hours: Double, now: Date,
                       minGrowthMB: Int = 1024) -> [FolderGrowth] {
        let since = now.addingTimeInterval(-hours * 3600)
        return sizes.compactMap { group, list -> FolderGrowth? in
            let window = list.filter { $0.time >= since && $0.time <= now }.sorted { $0.time < $1.time }
            guard let first = window.first, let last = window.last,
                  last.time.timeIntervalSince(first.time) >= 1200 else { return nil }
            let g = last.mb - first.mb
            guard g >= minGrowthMB else { return nil }
            return FolderGrowth(group: group, mb: last.mb, growthMB: g, hours: last.time.timeIntervalSince(first.time) / 3600)
        }
        .sorted { ($0.growthMB, $1.group) > ($1.growthMB, $0.group) }
    }

    /// The folders to measure now: the busiest of the last hour, and the
    /// measured ones that were busy in some hour of the last 6 (to follow
    /// them; a quiet folder stops being measured). At most `limit`.
    static func foldersToMeasure(recentHours: [ChurnHour], sizes: [String: [FolderSize]], now: Date,
                                 minChanges: Int = 2000, limit: Int = 5) -> [String] {
        let lastHourStart = hourStart(now.addingTimeInterval(-3600))
        let busy = top(recentHours.filter { $0.start >= lastHourStart }, limit: 3)
            .filter { $0.count >= minChanges }.map(\.group)
        let sixHoursStart = hourStart(now.addingTimeInterval(-6 * 3600))
        let busyLately = Set(recentHours.filter { $0.start >= sixHoursStart }
            .flatMap { h in h.counts.filter { $0.value >= minChanges }.map(\.key) })
        let followed = sizes.keys.filter { busyLately.contains($0) }
            .sorted { (sizes[$0]?.last?.mb ?? 0) > (sizes[$1]?.last?.mb ?? 0) }
        var out: [String] = []
        for g in busy + followed where !out.contains(g) && g != "~" { out.append(g) }
        return Array(out.prefix(limit))
    }

    static func hourStart(_ d: Date) -> Date {
        Date(timeIntervalSince1970: (d.timeIntervalSince1970 / 3600).rounded(.down) * 3600)
    }
}

final class ChurnWatch {
    static let shared = ChurnWatch()

    private let queue = DispatchQueue(label: "devpulse.churn", qos: .utility)
    private var stream: FSEventStreamRef?
    private var hours: [ChurnHour] = []
    private var saveTimer: Timer?
    private var sizes: [String: [FolderSize]] = [:]
    private var lastMeasure = Date.distantPast
    private var measuring = false
    /// du runs here, so that file events keep flowing on `queue`.
    private let measureQueue = DispatchQueue(label: "devpulse.churn.measure", qos: .utility)
    private let home = NSHomeDirectory()
    private let keepHours = 48
    /// Most groups kept per hour, so a burst of new folders cannot grow the file.
    private let maxGroupsPerHour = 400

    static var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("DevPulse/churn.json")
    }

    func start() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.hours = Self.load()
            self.sizes = Self.loadSizes()
            self.lastMeasure = self.sizes.values.compactMap(\.last?.time).max() ?? .distantPast
            self.openStream()
        }
        saveTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            self?.queue.async { self?.save(); self?.measureIfDue() }
        }
    }

    func stop() {
        saveTimer?.invalidate()
        queue.sync {
            if let s = stream {
                FSEventStreamStop(s)
                FSEventStreamInvalidate(s)
                FSEventStreamRelease(s)
                stream = nil
            }
            save()
        }
    }

    private func openStream() {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let me = Unmanaged<ChurnWatch>.fromOpaque(info).takeUnretainedValue()
            let cPaths = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            var list: [String] = []
            list.reserveCapacity(count)
            for i in 0..<count { list.append(String(cString: cPaths[i])) }
            me.count(list)
        }
        // Directory events (no per-file events), coalesced over 5 s.
        guard let s = FSEventStreamCreate(kCFAllocatorDefault, callback, &context, [home] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 5.0,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagNone)) else { return }
        FSEventStreamSetDispatchQueue(s, queue)
        FSEventStreamStart(s)
        stream = s
    }

    /// Runs on `queue`.
    private func count(_ paths: [String]) {
        let start = ChurnRules.hourStart(Date())
        if hours.last?.start != start {
            hours.append(ChurnHour(start: start, counts: [:], fseventsdMB: nil))
        }
        var h = hours[hours.count - 1]
        for p in paths {
            let path = p.hasSuffix("/") ? String(p.dropLast()) : p
            guard let g = ChurnRules.group(for: path, home: home) else { continue }
            if h.counts[g] == nil && h.counts.count >= maxGroupsPerHour { continue }
            h.counts[g, default: 0] += 1
        }
        hours[hours.count - 1] = h
    }

    /// The guardrail calls this every 5 minutes with the fseventsd size.
    func noteFseventsd(mb: Int) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let start = ChurnRules.hourStart(Date())
            if self.hours.last?.start != start {
                self.hours.append(ChurnHour(start: start, counts: [:], fseventsdMB: nil))
            }
            let i = self.hours.count - 1
            self.hours[i].fseventsdMB = max(self.hours[i].fseventsdMB ?? 0, mb)
        }
    }

    /// Runs on `queue`.
    private func save() {
        let cutoff = Date().addingTimeInterval(-Double(keepHours) * 3600)
        hours.removeAll { $0.start < cutoff }
        for (g, list) in sizes {
            let kept = list.filter { $0.time >= cutoff }
            sizes[g] = kept.isEmpty ? nil : kept
        }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(hours) { try? data.write(to: Self.fileURL, options: .atomic) }
        if let data = try? enc.encode(sizes) { try? data.write(to: Self.sizesURL, options: .atomic) }
    }

    /// Runs on `queue`. Each 30 minutes: du on the busy folders, on
    /// `measureQueue`, 2 minutes at most per folder.
    private func measureIfDue() {
        let now = Date()
        guard !measuring, now.timeIntervalSince(lastMeasure) >= 1800 else { return }
        let groups = ChurnRules.foldersToMeasure(recentHours: hours, sizes: sizes, now: now)
        lastMeasure = now
        guard !groups.isEmpty else { return }
        measuring = true
        let home = self.home
        measureQueue.async { [weak self] in
            var results: [(String, FolderSize)] = []
            for g in groups {
                let path = home + g.dropFirst()
                guard let mb = Self.sizeMB(path, timeout: 120) else { continue }
                results.append((g, FolderSize(time: Date(), mb: mb)))
            }
            self?.queue.async {
                guard let self = self else { return }
                for (g, s) in results { self.sizes[g, default: []].append(s) }
                self.measuring = false
                self.save()
            }
        }
    }

    /// du -sk with a time limit. 0 when the folder is gone; nil when du
    /// did not finish.
    static func sizeMB(_ path: String, timeout: Double) -> Int? {
        guard FileManager.default.fileExists(atPath: path) else { return 0 }
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/du")
        p.arguments = ["-sk", path]
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        killAfter(p, seconds: timeout)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationReason == .exit,
              let kb = Int(String(decoding: data, as: UTF8.self).split(separator: "\t").first ?? "") else { return nil }
        return kb / 1024
    }

    static var sizesURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("folder-sizes.json")
    }

    static func loadSizes() -> [String: [FolderSize]] {
        guard let data = try? Data(contentsOf: sizesURL) else { return [:] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([String: [FolderSize]].self, from: data)) ?? [:]
    }

    /// Sizes in memory (the app) or on disk (the CLI).
    func sizesSnapshot() -> [String: [FolderSize]] {
        queue.sync { stream == nil ? Self.loadSizes() : sizes }
    }

    /// "Folders that grew in the last 2 hours: ~/Apps/x/.cache, 18.4 GB now
    /// (+6.2 GB in 1.0 h, a build or tool cache); ..." Nil when none grew 1 GB.
    func growthLine(hours: Double = 2) -> String? {
        let list = ChurnRules.growth(sizesSnapshot(), hours: hours, now: Date()).prefix(3)
        guard !list.isEmpty else { return nil }
        let text = list.map { g in
            String(format: "%@, %@ now (+%@ in %.1f h%@)", g.group, formatMB(g.mb), formatMB(g.growthMB), g.hours,
                   ChurnRules.describe(g.group).map { ", \($0)" } ?? "")
        }.joined(separator: "; ")
        return "Folders that grew in the last \(Int(hours)) hours: \(text)."
    }

    static func load() -> [ChurnHour] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([ChurnHour].self, from: data)) ?? []
    }

    /// Hours in memory (the app) or on disk (the CLI).
    func snapshot() -> [ChurnHour] {
        queue.sync { stream == nil ? Self.load() : hours }
    }

    /// "Most file changes in the last 2 hours: ~/Apps/x/.cache (129388, a
    /// build or tool cache); ..." Nil when nothing changed much.
    func topChangesLine(hours: Int = 2) -> String? {
        let since = ChurnRules.hourStart(Date().addingTimeInterval(-Double(hours) * 3600))
        let top = ChurnRules.top(snapshot().filter { $0.start >= since }, limit: 3).filter { $0.count >= 100 }
        guard !top.isEmpty else { return nil }
        let list = top.map { t in
            "\(t.group) (\(t.count)\(ChurnRules.describe(t.group).map { ", \($0)" } ?? ""))"
        }.joined(separator: "; ")
        return "Most file changes in the last \(hours) hours: \(list)."
    }

    /// One line for a prompt about `daemon`: the folders that changed most
    /// in the last 2 hours, and a hung Docker Desktop. Nil for other daemons.
    func causeLine(for daemon: String) -> String? {
        guard daemon == "fseventsd" else { return nil }
        var parts: [String] = []
        if let top = topChangesLine() { parts.append(top) }
        if DockerStatsGate.isPaused {
            parts.append("Docker Desktop does not answer. A hung app that watches files can make fseventsd keep its events in memory: quit Docker Desktop and start it again.")
        }
        parts.append("See more with: devpulse churn")
        return parts.count > 1 ? parts.joined(separator: " ") : nil
    }
}
