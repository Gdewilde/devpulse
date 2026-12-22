import Foundation

// MARK: - replayd: screen capture that never stops
//
// replayd is the macOS service behind screen capture (ScreenCaptureKit,
// ReplayKit). On 21 Dec 2026 it used 40 to 160% CPU for hours, and
// WindowServer 50 to 110% with it. No app showed the recording indicator.
// A sample of Chrome's main process showed a ReplayKit loop in its main
// thread: start, error, clean up, again. Quitting Chrome stopped it; it came
// back about 90 minutes after Chrome restored its tabs.
//
// On 22 Dec 2026 the loop ran while there were two main Chrome processes: the
// normal Chrome and a headless one that a Playwright script started from the
// installed Chrome. In the replayd log, the client PID changed on every new
// connection (54,804 of 54,804). Both have the same bundle ID, so the likely
// cause is that replayd drops one client when the other connects, and the
// dropped one connects again. The 21 Dec case probably had the same cause;
// nobody checked for a second Chrome then.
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
        "Google Chrome": "Chrome",
        "Arc": "Arc", "Microsoft Edge": "Edge",
        "Brave Browser": "Brave", "firefox": "Firefox",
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

    /// Browsers that test tools can start as a second copy with the same bundle ID.
    static let clashBrowsers: Set<String> = ["Google Chrome", "Microsoft Edge", "Brave Browser"]

    /// A second copy of a browser that runs next to the first one.
    struct BrowserClash: Equatable {
        let browser: String
        let pid: Int32
        let headless: Bool
        /// The program that started it, for example "node scripts/bench.mjs (PID 12, from claude)".
        let launcher: String?
    }

    /// Finds two or more main processes of the same browser app. The copy to
    /// report is an automated one if there is one, else the newest.
    static func clash(rows: [PSRow]) -> BrowserClash? {
        let mains = rows.filter { clashBrowsers.contains($0.name) && !$0.args.contains(" --type=") }
        let groups = Dictionary(grouping: mains) { r in
            r.args.range(of: ".app/Contents/MacOS/").map { String(r.args[..<$0.lowerBound]) } ?? r.name
        }
        let extras = groups.values.filter { $0.count >= 2 }.compactMap { g in
            g.min { a, b in
                let x = isAutomated(a), y = isAutomated(b)
                return x != y ? x : (a.elapsedSec, b.pid) < (b.elapsedSec, a.pid)
            }
        }
        guard let extra = extras.min(by: { $0.pid < $1.pid }) else { return nil }
        return BrowserClash(browser: extra.name, pid: extra.pid, headless: extra.args.contains(" --headless"),
                            launcher: launcher(of: extra, rows: rows))
    }

    private static func isAutomated(_ r: PSRow) -> Bool {
        [" --headless", " --remote-debugging-", " --user-data-dir="].contains { r.args.contains($0) }
    }

    /// The parent process, and the agent CLI above it if there is one. Only the
    /// program and its script are named: other arguments can hold secrets.
    static func launcher(of row: PSRow, rows: [PSRow]) -> String? {
        let byPid = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        guard row.ppid > 1, let parent = byPid[row.ppid] else { return nil }
        var label = parent.name
        let tokens = parent.args.split(separator: " ")
        let runners: Set<String> = ["node", "bun", "deno", "python", "python3", "Python", "ruby", "sh", "bash", "zsh"]
        if runners.contains(parent.name), tokens.count >= 2, !tokens[1].hasPrefix("-") { label += " \(tokens[1])" }
        var agent: String?
        var seen: Set<Int32> = [row.pid]
        var current: PSRow? = parent
        while let c = current, seen.insert(c.pid).inserted {
            if let k = AgentCLI.kind(name: c.name, args: c.args) { agent = k; break }
            current = byPid[c.ppid]
        }
        return "\(label) (PID \(parent.pid)\(agent.map { ", from \($0)" } ?? ""))"
    }

    /// The likely cause and the fix, for the notice and for `devpulse doctor`.
    static func diagnose(rows: [PSRow]) -> (cause: String, fix: String) {
        if let c = clash(rows: rows) {
            let by = c.launcher.map { ", started by \($0)" } ?? ""
            return (" Likely cause: a second \(c.headless ? "headless " : "")\(c.browser) (PID \(c.pid))\(by). Two copies of the same browser compete for screen capture.",
                    "Let that program finish, or stop it. For browser tests, use Playwright's own Chromium, not the installed \(c.browser).")
        }
        let s = suspect(rows: rows)
        return (s.map { " Most likely client: \($0.name), at \(Int($0.cpu))% CPU." } ?? "", fix(for: s?.name))
    }

    static func fix(for suspect: String?) -> String {
        if let s = suspect, s == "Chrome" {
            return "Look for a second Chrome that a browser test started; it can end before DevPulse sees it. If there is none, quit and reopen Chrome (chrome-rescue keeps the tabs)."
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
        let d = ReplayKitRules.diagnose(rows: rows)
        appendGuardrailLog("replayd at \(Int(cpu))% CPU for 15 minutes.\(d.cause)")
        notifyUser(title: "Screen capture keeps running (replayd \(Int(cpu))% CPU)",
                   body: "It has been busy for 15 minutes and makes WindowServer busy too.\(d.cause) \(d.fix)")
    }
}
