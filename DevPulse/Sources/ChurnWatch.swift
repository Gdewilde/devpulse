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

struct ChurnHour: Codable, Equatable {
    let start: Date
    var counts: [String: Int]
    var fseventsdMB: Int?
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
            self.openStream()
        }
        saveTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            self?.queue.async { self?.save() }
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
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(hours) { try? data.write(to: Self.fileURL, options: .atomic) }
    }

    static func load() -> [ChurnHour] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([ChurnHour].self, from: data)) ?? []
    }

    /// Hours in memory (the app) or on disk (the CLI).
    func snapshot() -> [ChurnHour] {
        stream == nil ? Self.load() : queue.sync { hours }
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
