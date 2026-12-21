import Foundation

// MARK: - Standing rules (learn from answers)
//
// DevPulse asks before it acts. When the user gives the same yes 3 times in
// a row (for example "Restart fseventsd"), the next prompt also offers
// "Always". After that, DevPulse does the action without a prompt and sends
// a notice. Only actions that lose no work can become rules: a daemon
// restart (launchd starts the daemon again) and the safe disk cleanup
// (caches that tools fill again). Quitting or killing an app is never a rule.
//
// Stored in ~/Library/Application Support/DevPulse/rules.json.
// List and remove rules with: devpulse rules [--remove KEY]

struct StandingRule: Codable, Equatable {
    let key: String
    let label: String
    let createdAt: Date
    var lastRun: Date?
    /// The last run that failed. For 30 minutes after it, the rule does
    /// not act: the normal prompt shows (with the password option).
    var failedAt: Date? = nil
    var runs: Int
}

struct RuleAnswer: Codable, Equatable {
    let key: String
    let yes: Bool
    let at: Date
}

enum RuleKey {
    static func restart(_ daemon: String) -> String { "restart:\(daemon)" }
    static let diskCleanSafe = "clean:safe"

    /// Only these kinds of action can become a standing rule.
    static func canBeRule(_ key: String) -> Bool {
        key.hasPrefix("restart:") || key == diskCleanSafe
    }
}

enum StandingRuleLogic {
    /// Yes answers in a row before DevPulse offers "Always".
    static let yesInARow = 3
    /// Answers older than this do not count.
    static let answerWindow: TimeInterval = 30 * 86400
    /// A rule runs at most once in this time, so a daemon that comes back
    /// at once is not restarted in a loop.
    static let cooldown: TimeInterval = 1800

    /// True when the last `yesInARow` answers for `key` in the window are all yes.
    static func shouldOfferAlways(key: String, answers: [RuleAnswer], now: Date) -> Bool {
        guard RuleKey.canBeRule(key) else { return false }
        let recent = answers
            .filter { $0.key == key && now.timeIntervalSince($0.at) <= answerWindow }
            .sorted { $0.at < $1.at }
        guard recent.count >= yesInARow else { return false }
        return recent.suffix(yesInARow).allSatisfy(\.yes)
    }

    static func canRun(_ rule: StandingRule, now: Date) -> Bool {
        guard let last = rule.lastRun else { return true }
        return now.timeIntervalSince(last) >= cooldown
    }

    /// Yes answers in the guardrail log, from before DevPulse kept answers.
    /// "[2026-12-20T19:12:13Z] User chose restart — Restarted fseventsd (was 52.0 GB)"
    static func parseLogAnswer(_ line: String) -> RuleAnswer? {
        let re = try! NSRegularExpression(pattern: #"^\[([^\]]+)\] User chose restart — Restarted (\S+) "#)
        let ns = line as NSString
        guard let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
              let at = ISO8601DateFormatter().date(from: ns.substring(with: m.range(at: 1)))
        else { return nil }
        return RuleAnswer(key: RuleKey.restart(ns.substring(with: m.range(at: 2))), yes: true, at: at)
    }
}

final class StandingRules {
    static let shared = StandingRules()

    private struct Store: Codable {
        var rules: [StandingRule] = []
        var answers: [RuleAnswer] = []
    }

    private let lock = NSLock()
    private let url: URL
    private var store = Store()
    /// The file date at the last read or write. The CLI changes the file
    /// from another process: read it again when the date changes.
    private var loadedDate: Date?

    init(directory: URL? = nil) {
        let dir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("DevPulse")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("rules.json")
        if FileManager.default.fileExists(atPath: url.path) {
            reload()
        } else if directory == nil {
            backfill(from: dir.appendingPathComponent("guardrail-log.txt"))
        }
    }

    private var fileDate: Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private func reload() {
        guard let data = try? Data(contentsOf: url) else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let s = try? dec.decode(Store.self, from: data) { store = s }
        loadedDate = fileDate
    }

    /// Call under the lock, before each read and change.
    private func reloadIfChanged() {
        if let d = fileDate, d != loadedDate { reload() }
    }

    private func backfill(from log: URL) {
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return }
        store.answers = text.split(separator: "\n").compactMap { StandingRuleLogic.parseLogAnswer(String($0)) }
        save()
    }

    private func save() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(store) { try? data.write(to: url, options: .atomic) }
        loadedDate = fileDate
    }

    /// The thread lock, and a file lock that the app and the CLI share:
    /// no write of one process can fall between the read and the save of
    /// the other.
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        let fd = open(url.path + ".lock", O_CREAT | O_RDWR, 0o644)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
        reloadIfChanged()
        return body()
    }

    // MARK: Answers

    /// Keep a yes or a "Not Now". A timeout is not an answer: do not record it.
    func recordAnswer(key: String, yes: Bool, at: Date = Date()) {
        locked {
            let cutoff = at.addingTimeInterval(-StandingRuleLogic.answerWindow)
            store.answers = store.answers.filter { $0.at >= cutoff }
            store.answers.append(RuleAnswer(key: key, yes: yes, at: at))
            save()
        }
    }

    func shouldOfferAlways(key: String, now: Date = Date()) -> Bool {
        locked { rule(key) == nil && StandingRuleLogic.shouldOfferAlways(key: key, answers: store.answers, now: now) }
    }

    // MARK: Rules

    private func rule(_ key: String) -> StandingRule? { store.rules.first { $0.key == key } }

    var rules: [StandingRule] { locked { store.rules } }

    func add(key: String, label: String, at: Date = Date()) {
        guard RuleKey.canBeRule(key) else { return }
        locked {
            guard rule(key) == nil else { return }
            store.rules.append(StandingRule(key: key, label: label, createdAt: at, lastRun: nil, runs: 0))
            save()
        }
        appendGuardrailLog("RULE added: \(label) (\(key))")
    }

    /// Remove by key ("restart:fseventsd") or by the part after the colon
    /// ("fseventsd"). Returns the removed rules.
    @discardableResult
    func remove(_ name: String) -> [StandingRule] {
        let removed: [StandingRule] = locked {
            let match = store.rules.filter { $0.key == name || $0.key.split(separator: ":").last.map(String.init) == name }
            store.rules.removeAll { r in match.contains { $0.key == r.key } }
            // Start the count again: the user said this is no longer wanted.
            store.answers.removeAll { a in match.contains { $0.key == a.key } }
            save()
            return match
        }
        for r in removed { appendGuardrailLog("RULE removed: \(r.label) (\(r.key))") }
        return removed
    }

    /// The rule for `key`, if it may run now. Marks it as run: call only
    /// when the action follows.
    func claimRun(key: String, now: Date = Date()) -> StandingRule? {
        locked {
            guard let i = store.rules.firstIndex(where: { $0.key == key }),
                  StandingRuleLogic.canRun(store.rules[i], now: now) else { return nil }
            store.rules[i].lastRun = now
            store.rules[i].runs += 1
            save()
            return store.rules[i]
        }
    }

    /// Record a failed run. For 30 minutes the rule then steps aside, so
    /// that the prompt shows; no retry loop.
    func markFailed(key: String, at now: Date = Date()) {
        locked {
            guard let i = store.rules.firstIndex(where: { $0.key == key }) else { return }
            store.rules[i].failedAt = now
            store.rules[i].lastRun = nil
            store.rules[i].runs = max(0, store.rules[i].runs - 1)
            save()
        }
    }

    /// True while the last failure is less than 30 minutes old.
    func failedRecently(_ key: String, now: Date = Date()) -> Bool {
        locked {
            guard let f = rule(key)?.failedAt else { return false }
            return now.timeIntervalSince(f) < StandingRuleLogic.cooldown
        }
    }

    func hasRule(_ key: String) -> Bool { locked { rule(key) != nil } }
}
