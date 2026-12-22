import Foundation

// MARK: - replayd: screen capture that never stops
//
// replayd is the macOS service behind screen capture (ScreenCaptureKit,
// ReplayKit). On 21 Dec 2026 it used 40 to 160% CPU for hours, and
// WindowServer 50 to 110% with it. No app showed the recording indicator.
// A sample of Chrome's main process showed a ReplayKit loop in its main
// thread: start, error, clean up, again. Quitting Chrome stopped it; it came
// back about 90 minutes after Chrome restored its tabs. So the cause was a
// tab or an extension, not a leftover state.
//
// DevPulse samples replayd with the leak sampling (every 5 minutes). Three
// samples in a row at 30% or more is a loop: one notice, at most every 6
// hours, with the app that is most likely the client.

enum ReplayKitRules {
    static let busyCPU = 30.0
    static let samplesInARow = 3
    static let noticeCooldown: TimeInterval = 6 * 3600

    /// Apps that can capture the screen, by process name. The busiest one
    /// is named as the likely client.
    static let captureApps: [String: String] = [
        "Google Chrome": "Chrome (a tab or an extension that captures the screen)",
        "Arc": "Arc (a tab or an extension)", "Microsoft Edge": "Edge (a tab or an extension)",
        "Brave Browser": "Brave (a tab or an extension)", "firefox": "Firefox (a tab)",
        "Loom": "Loom", "zoom.us": "Zoom", "Slack": "Slack (a huddle or screen share)",
        "Microsoft Teams": "Teams", "Discord": "Discord", "OBS": "OBS", "CleanShot X": "CleanShot X",
        "Fathom": "Fathom", "FathomMeetingMonitor": "Fathom",
    ]

    /// True when the last `samplesInARow` samples are all busy.
    static func isLoop(_ cpu: [Double]) -> Bool {
        cpu.count >= samplesInARow && cpu.suffix(samplesInARow).allSatisfy { $0 >= busyCPU }
    }

    /// The most likely client: the capture app with the most CPU, at 5% or more.
    static func suspect(rows: [PSRow]) -> (name: String, cpu: Double)? {
        var byApp: [String: Double] = [:]
        for r in rows {
            let n = r.name
            guard let label = captureApps[n] ?? captureApps.first(where: { n.hasPrefix($0.key) })?.value else { continue }
            // The main process only for browsers: helpers render pages.
            if n.contains("Helper") { continue }
            byApp[label, default: 0] += r.cpuPercent
        }
        return byApp.filter { $0.value >= 5 }.max { $0.value < $1.value }.map { ($0.key, $0.value) }
    }

    static func fix(for suspect: String?) -> String {
        if let s = suspect, s.hasPrefix("Chrome") {
            return "Quit and reopen Chrome (chrome-rescue keeps the tabs). If it comes back, turn off screen-capture extensions such as Loom one at a time."
        }
        if let s = suspect { return "Stop screen sharing or recording in \(s), or quit it." }
        return "Quit the apps that share or record the screen, one at a time, and watch replayd in Activity Monitor."
    }
}

final class ReplayKitWatch {
    static let shared = ReplayKitWatch()
    private var samples: [Double] = []
    private var lastNotice: Date = .distantPast
    private let lock = NSLock()

    /// Call every 5 minutes with a fresh ps table.
    func sample(rows: [PSRow], now: Date = Date()) {
        let cpu = rows.filter { $0.name == "replayd" }.reduce(0) { $0 + $1.cpuPercent }
        lock.lock()
        samples.append(cpu)
        if samples.count > 12 { samples.removeFirst(samples.count - 12) }
        let loop = ReplayKitRules.isLoop(samples)
        let due = now.timeIntervalSince(lastNotice) >= ReplayKitRules.noticeCooldown
        if loop && due { lastNotice = now }
        lock.unlock()
        guard loop else { return }
        OffenderLog.shared.record(name: "replayd", kind: "cpu", mb: Int(cpu), at: now)
        guard due else { return }
        let s = ReplayKitRules.suspect(rows: rows)
        let who = s.map { " Most likely client: \($0.name), at \(Int($0.cpu))% CPU." } ?? ""
        appendGuardrailLog("replayd at \(Int(cpu))% CPU for 15 minutes.\(who)")
        notifyUser(title: "Screen capture keeps running (replayd \(Int(cpu))% CPU)",
                   body: "It has been busy for 15 minutes and makes WindowServer busy too.\(who) \(ReplayKitRules.fix(for: s?.name))")
    }
}
