import Foundation

// MARK: - Auto resume
//
// The guardrail pauses jobs at critical pressure. Without a resume, a job can
// stay paused long after the run that started it has ended. So the guardrail
// also resumes what it paused:
//
//   - only after memory pressure was normal for 2 minutes
//   - one job at a time, the smallest first, with a minute between two jobs
//   - only when the job's memory fits in the free RAM
//   - with a longer wait each time the same job had to be paused again
//
// Jobs that the user paused are never touched.

/// One guardrail pause that is still in effect: a job and its children.
struct GuardrailPause: Equatable {
    /// Id of the pause, shared by all its entries in paused.json.
    let id: String
    /// Identity of the job across pauses: root pid and start time.
    let jobKey: String
    let label: String
    let mb: Int
    let pausedAt: Date

    static func groups(_ entries: [PausedEntry]) -> [GuardrailPause] {
        var order: [String] = []
        var first: [String: PausedEntry] = [:]
        for e in entries {
            guard let id = e.guardrailPause, first[id] == nil else { continue }
            first[id] = e
            order.append(id)
        }
        return order.compactMap { id in
            first[id].map {
                GuardrailPause(id: id, jobKey: "\($0.pid)-\($0.startTime)", label: $0.label, mb: $0.memoryMB ?? 0, pausedAt: $0.pausedAt)
            }
        }
    }
}

struct AutoResume {
    static let normalFor: TimeInterval = 120
    static let betweenJobs: TimeInterval = 60
    static let longestWait: TimeInterval = 1800
    static let noticeAfter: TimeInterval = 1800

    private(set) var normalSince: Date?
    private var lastResume: Date = .distantPast
    /// How many times each job was resumed.
    private var resumes: [String: Int] = [:]
    private var noticed: Set<String> = []

    /// Call at each pressure check.
    mutating func note(isNormal: Bool, now: Date) {
        if !isNormal { normalSince = nil } else if normalSince == nil { normalSince = now }
    }

    /// 2 minutes, then 4, 8, 16, and 30 at most.
    func wait(for jobKey: String) -> TimeInterval {
        min(Self.longestWait, Self.normalFor * pow(2, Double(resumes[jobKey] ?? 0)))
    }

    /// The job to resume now, if any.
    func next(_ paused: [GuardrailPause], freeMB: Int, reserveMB: Int, now: Date) -> GuardrailPause? {
        guard let normalSince, now.timeIntervalSince(lastResume) >= Self.betweenJobs else { return nil }
        return paused
            .filter { now.timeIntervalSince(max(normalSince, $0.pausedAt)) >= wait(for: $0.jobKey) }
            .filter { freeMB - $0.mb >= reserveMB }
            .min { ($0.mb, $0.pausedAt) < ($1.mb, $1.pausedAt) }
    }

    mutating func didResume(_ p: GuardrailPause, now: Date) {
        lastResume = now
        resumes[p.jobKey, default: 0] += 1
    }

    /// Jobs that are paused for 30 minutes or more. Each is returned once.
    mutating func dueNotices(_ paused: [GuardrailPause], now: Date) -> [GuardrailPause] {
        noticed.formIntersection(paused.map(\.id))
        let due = paused.filter { now.timeIntervalSince($0.pausedAt) >= Self.noticeAfter && !noticed.contains($0.id) }
        noticed.formUnion(due.map(\.id))
        return due
    }
}
