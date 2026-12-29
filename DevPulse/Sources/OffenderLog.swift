import Foundation

// MARK: - Repeat offenders
//
// One restart fixes today; the same cause comes back next week. This log
// keeps every time a process caused trouble (largest at memory pressure,
// over its limit, leaking, paused, restarted, disk low) for 30 days, merges
// events less than an hour apart into one episode, and names the processes
// with 3 or more episodes in 7 days, with the usual cause and fix.
// Stored in ~/Library/Application Support/DevPulse/offenders.json. On first
// use it is filled from guardrail-log.txt.

struct OffenderEvent: Codable, Equatable {
    let name: String
    let kind: String
    let mb: Int
    let at: Date
}

struct Offender: Equatable {
    let name: String
    let episodes: Int
    let kinds: [String]
    let peakMB: Int
    let lastSeen: Date
}

enum OffenderRules {
    static let episodeGap: TimeInterval = 3600
    static let repeatEpisodes = 3
    static let repeatDays = 7

    /// Offenders in the last `days`, most episodes first.
    static func summarize(_ events: [OffenderEvent], days: Int, now: Date) -> [Offender] {
        let since = now.addingTimeInterval(-Double(days) * 86400)
        let recent = events.filter { $0.at >= since }
        return Dictionary(grouping: recent, by: \.name).map { name, list in
            let sorted = list.sorted { $0.at < $1.at }
            var episodes = 0
            var last: Date?
            for e in sorted {
                if last == nil || e.at.timeIntervalSince(last!) > episodeGap { episodes += 1 }
                last = e.at
            }
            // For "Disk" the value is free space: the low point is the peak.
            let peak = name == "Disk" ? (sorted.map(\.mb).min() ?? 0) : (sorted.map(\.mb).max() ?? 0)
            return Offender(name: name, episodes: episodes, kinds: Array(Set(sorted.map(\.kind))).sorted(),
                            peakMB: peak, lastSeen: sorted.last!.at)
        }
        .sorted { ($0.episodes, $0.peakMB) > ($1.episodes, $1.peakMB) }
    }

    /// "Chrome (113)" → "Chrome"; "node build.mjs (codex · skua)" → "node build.mjs".
    static func normalize(_ name: String) -> String {
        var s = name.trimmingCharacters(in: .whitespaces)
        while s.hasSuffix(")"), let open = s.range(of: " (", options: .backwards) {
            s = String(s[..<open.lowerBound])
        }
        return s
    }

    /// The usual cause and fix, for names DevPulse knows.
    static let hints: [String: String] = [
        "replayd": "replayd is screen capture. Two copies of Chrome at the same time, such as your own and a headless one from a browser test, can keep it busy without the recording indicator. Use Playwright's own Chromium for tests, not the installed Chrome. devpulse doctor names the program that started the second copy.",
        "fseventsd": "fseventsd grows when tools write many files: git worktrees, node_modules and build output under ~/Apps. Remove old worktrees with devpulse worktrees --clean, and see which folders write the most with devpulse churn.",
        "mds_stores": "Spotlight indexes build folders. Run devpulse clean to add Spotlight exclusions.",
        "mds": "Spotlight indexes build folders. Run devpulse clean to add Spotlight exclusions.",
        "Chrome": "Chrome grows with open tabs. Turn on Memory Saver (Settings > Performance) and close tab groups you do not use.",
        "Google Chrome": "Chrome grows with open tabs. Turn on Memory Saver (Settings > Performance) and close tab groups you do not use.",
        "com.apple.Virtualization.VirtualMachine": "This is the Docker Desktop (or other) virtual machine. Lower its memory limit in Docker Desktop > Settings > Resources, and quit Docker Desktop when you do not use it.",
        "Docker": "Docker Desktop's virtual machine keeps memory that the containers no longer use. Lower its memory limit in Docker Desktop > Settings > Resources, and quit Docker Desktop when you do not use it.",
        "Claude CLI": "Each Claude Code session uses 0.5 to 2 GB and grows in long sessions. Close sessions you do not use, and start long ones again with /clear or a new session.",
        "next-server": "Next.js dev servers grow over hours. Stop the ones you do not use: devpulse servers lists the old ones.",
        "Disk": "Run devpulse disk to see the quick wins. Git worktrees are the usual cause: devpulse worktrees --clean --thin-snapshots.",
    ]

    // MARK: Backfill from guardrail-log.txt

    private static let patterns: [(kind: String, regex: NSRegularExpression)] = [
        ("largest", #"^\[([^\]]+)\] WARN \(\w+\): .*?Largest: (.+?) at ([\d.]+) (GB|MB)\."#),
        ("leak", #"^\[([^\]]+)\] LEAK: (\S+) uses ([\d.]+) (GB|MB)"#),
        ("overLimit", #"^\[([^\]]+)\] Asked: restart (\S+) \(([\d.]+) (GB|MB)\)"#),
        ("restarted", #"^\[([^\]]+)\] User chose restart — Restarted (\S+) \(was ([\d.]+) (GB|MB)\)"#),
        ("paused", #"^\[([^\]]+)\] CRITICAL pressure — paused (.+?) \(([\d.]+) (GB|MB), pids"#),
    ].map { ($0.0, try! NSRegularExpression(pattern: $0.1)) }

    static func parseLogLine(_ line: String) -> OffenderEvent? {
        let ns = line as NSString
        let iso = ISO8601DateFormatter()
        for (kind, re) in patterns {
            guard let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                  let date = iso.date(from: ns.substring(with: m.range(at: 1))),
                  let value = Double(ns.substring(with: m.range(at: 3))) else { continue }
            let mb = Int(ns.substring(with: m.range(at: 4)) == "GB" ? value * 1024 : value)
            return OffenderEvent(name: normalize(ns.substring(with: m.range(at: 2))), kind: kind, mb: mb, at: date)
        }
        return nil
    }
}

final class OffenderLog {
    static let shared = OffenderLog()

    private let queue = DispatchQueue(label: "devpulse.offenders")
    private var events: [OffenderEvent] = []
    private let path: URL
    private let retention: TimeInterval = 30 * 86400
    /// When each name was last in a repeat notice. Kept on disk, so that a
    /// restart of DevPulse does not send the notice again.
    private var lastRepeatNotice: [String: Date] = [:]
    private let noticePath: URL

    init(directory: URL? = nil) {
        let dir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("DevPulse")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appendingPathComponent("offenders.json")
        noticePath = dir.appendingPathComponent("offender-notices.json")
        if let data = try? Data(contentsOf: noticePath) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            lastRepeatNotice = (try? decoder.decode([String: Date].self, from: data)) ?? [:]
        }
        if let data = try? Data(contentsOf: path) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            events = (try? decoder.decode([OffenderEvent].self, from: data)) ?? []
        } else {
            events = Self.backfill(from: dir.appendingPathComponent("guardrail-log.txt"))
            save()
        }
    }

    private static func backfill(from log: URL) -> [OffenderEvent] {
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { OffenderRules.parseLogLine(String($0)) }
    }

    /// Record one event. Events of the same name and kind less than 10
    /// minutes apart are merged, so a warning every 2 minutes stays small.
    func record(name rawName: String, kind: String, mb: Int, at: Date = Date()) {
        let name = OffenderRules.normalize(rawName)
        queue.sync {
            if let i = events.lastIndex(where: { $0.name == name && $0.kind == kind }),
               at.timeIntervalSince(events[i].at) < 600 {
                return
            }
            events.append(OffenderEvent(name: name, kind: kind, mb: mb, at: at))
            events.removeAll { at.timeIntervalSince($0.at) > retention }
            save()
        }
    }

    func offenders(days: Int = OffenderRules.repeatDays, now: Date = Date()) -> [Offender] {
        queue.sync { OffenderRules.summarize(events, days: days, now: now) }
    }

    func repeatOffenders(now: Date = Date()) -> [Offender] {
        offenders(now: now).filter { $0.episodes >= OffenderRules.repeatEpisodes }
    }

    /// "fseventsd caused trouble 4 times in 7 days. <hint>", or nil when it
    /// is not a repeat offender.
    func repeatLine(for name: String, now: Date = Date()) -> String? {
        guard let o = repeatOffenders(now: now).first(where: { $0.name == name }) else { return nil }
        let what = name == "Disk" ? "The disk was low" : "\(name) caused memory trouble"
        var s = "\(what) \(o.episodes) times in \(OffenderRules.repeatDays) days."
        if let hint = OffenderRules.hints[name] { s += " " + hint }
        return s
    }

    /// Repeat offenders not yet announced today. Marks them announced.
    func newRepeatNotices(now: Date = Date()) -> [String] {
        let list = repeatOffenders(now: now)
        return queue.sync {
            list.compactMap { o in
                if let last = lastRepeatNotice[o.name], now.timeIntervalSince(last) < 86400 { return nil }
                lastRepeatNotice[o.name] = now
                return o.name
            }
        }
        .also { if !$0.isEmpty { saveNotices() } }
    }

    private func saveNotices() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = queue.sync { try? encoder.encode(lastRepeatNotice) }
        if let data { try? data.write(to: noticePath, options: .atomic) }
    }

    /// Runs on `queue`.
    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(events) { try? data.write(to: path, options: .atomic) }
    }
}

private extension Array {
    func also(_ body: (Self) -> Void) -> Self { body(self); return self }
}
