import AppKit

// MARK: - User Prompt
//
// One place for every "may DevPulse kill this?" question. DevPulse never
// sends SIGTERM or SIGKILL to a process without a yes from this prompt, except
// through the CLI, where the explicit `--kill` flag is the yes.

final class UserPrompt {
    static let shared = UserPrompt()

    /// True while a background prompt (guardrail, optimizer) is on screen.
    /// Background callers skip their turn instead of stacking alerts.
    private(set) var isShowing = false

    /// Ask from a background thread. Shows one alert on the main thread and
    /// calls `completion` on the main thread with the index of the clicked
    /// button. Calls it with nil when the alert timed out, or when another
    /// background prompt was already on screen. Nil always means "do nothing".
    func ask(
        title: String,
        message: String,
        buttons: [String],
        timeout: TimeInterval = 120,
        completion: @escaping (Int?) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.isShowing else { completion(nil); return }
            self.isShowing = true
            let index = Self.run(title: title, message: message, buttons: buttons, timeout: timeout)
            self.isShowing = false
            completion(index)
        }
    }

    /// Ask from the main thread, for a kill the user started with a click.
    /// Returns true only when the user clicked the action button.
    static func confirm(title: String, message: String, action: String) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        return run(title: title, message: message, buttons: [action, "Cancel"], timeout: nil) == 0
    }

    private static func run(title: String, message: String, buttons: [String], timeout: TimeInterval?) -> Int? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        for b in buttons { alert.addButton(withTitle: b) }

        // DevPulse is a menu bar app: bring it forward so the alert is seen,
        // and keep the alert above other windows until it is answered.
        NSApp.activate(ignoringOtherApps: true)
        alert.window.level = .floating

        var timer: Timer?
        if let timeout = timeout {
            let t = Timer(timeInterval: timeout, repeats: false) { _ in NSApp.abortModal() }
            RunLoop.main.add(t, forMode: .modalPanel)
            timer = t
        }
        let response = alert.runModal()
        timer?.invalidate()

        if response == .abort { return nil }
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return buttons.indices.contains(index) ? index : nil
    }
}

// MARK: - Kill helpers

/// True when DevPulse may signal at least one of the pids. Root-owned system
/// daemons (fseventsd, mds_stores) return false: a kill would fail with EPERM.
func canSignal(_ pids: [Int32]) -> Bool {
    pids.contains { kill($0, 0) == 0 }
}

/// SIGTERM, wait, then SIGKILL what is still alive. Blocks: call off main.
func terminateThenKill(_ pids: [Int32], grace: TimeInterval = 2) {
    for pid in pids { kill(pid, SIGTERM) }
    Thread.sleep(forTimeInterval: grace)
    for pid in pids where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
}

/// Quit a GUI app the normal way, so it saves its state (Chrome restores its
/// tabs). Falls back to SIGKILL when it is still running after `grace`.
/// Blocks: call off main.
func quitAppThenKill(bundleName: String, pids: [Int32], grace: TimeInterval = 10) {
    let osa = Process()
    osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa.arguments = ["-e", "tell application \"\(bundleName)\" to quit"]
    try? osa.run()
    osa.waitUntilExit()

    let deadline = Date().addingTimeInterval(grace)
    while Date() < deadline {
        if !canSignal(pids) { return }
        Thread.sleep(forTimeInterval: 0.5)
    }
    for pid in pids where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
}

/// Restart a root-owned daemon that launchd keeps alive. With the restart
/// helper installed this needs no password; without it macOS asks for one.
/// Only names from `PressurePlanner.daemonRemedies` are accepted, so no other
/// text reaches the shell. Blocks: call off main.
@discardableResult
func restartSystemDaemon(_ name: String) -> Bool {
    guard PressurePlanner.daemonRemedies[name] != nil else { return false }
    if DaemonRestartHelper.isInstalled, DaemonRestartHelper.restartWithoutPassword(name) { return true }
    return runAsAdmin("/usr/bin/killall \(name)")
}

/// Run a shell command as root through the macOS password dialog.
@discardableResult
func runAsAdmin(_ command: String) -> Bool {
    let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    let osa = Process()
    osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa.arguments = ["-e", "do shell script \"\(escaped)\" with administrator privileges"]
    osa.standardError = FileHandle.nullDevice
    do { try osa.run() } catch { return false }
    osa.waitUntilExit()
    return osa.terminationStatus == 0
}

// MARK: - Restart helper (approve once)
//
// A real privileged helper (SMAppService daemon) needs an app signed with a
// Developer ID Team ID; local DevPulse builds are ad-hoc signed. This helper
// is a sudoers rule instead, installed once with the admin password. It
// allows exactly `killall <daemon>` for the daemons in
// `PressurePlanner.daemonRemedies`, for this user only, and nothing else.
// Remove it from Settings, or with: sudo rm /etc/sudoers.d/devpulse-restart

enum DaemonRestartHelper {
    static let sudoersPath = "/etc/sudoers.d/devpulse-restart"

    static var commands: [String] {
        PressurePlanner.daemonRemedies.keys.sorted().map { "/usr/bin/killall \($0)" }
    }

    /// The rule text. Nil when the user name has characters sudoers could
    /// read as syntax.
    static func sudoersContent(user: String) -> String? {
        guard user.range(of: #"^[a-z_][a-z0-9_.-]*$"#, options: .regularExpression) != nil else { return nil }
        return """
        # Installed by DevPulse: lets \(user) restart bloated macOS daemons without a password.
        # Remove with: sudo rm \(sudoersPath)
        \(user) ALL=(root) NOPASSWD: \(commands.joined(separator: ", "))

        """
    }

    static var isInstalled: Bool { FileManager.default.fileExists(atPath: sudoersPath) }

    /// Writes the rule after `visudo` checks it. Shows the macOS password
    /// dialog. Blocks: call off main.
    static func install() -> Bool {
        guard let content = sudoersContent(user: NSUserName()) else { return false }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("devpulse-restart.sudoers")
        guard (try? content.write(to: tmp, atomically: true, encoding: .utf8)) != nil else { return false }
        defer { try? FileManager.default.removeItem(at: tmp) }
        let path = tmp.path.replacingOccurrences(of: "'", with: "")
        return runAsAdmin("/usr/sbin/visudo -cf '\(path)' && /usr/bin/install -m 0440 -o root -g wheel '\(path)' \(sudoersPath)")
            && isInstalled
    }

    /// Shows the macOS password dialog. Blocks: call off main.
    static func uninstall() -> Bool {
        runAsAdmin("/bin/rm -f \(sudoersPath)") && !isInstalled
    }

    static func restartWithoutPassword(_ name: String) -> Bool {
        guard PressurePlanner.daemonRemedies[name] != nil else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", "/usr/bin/killall", name]
        p.standardError = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        killAfter(p, seconds: 15)
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}
