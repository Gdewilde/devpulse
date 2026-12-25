import Foundation
import AppKit

// `devpulse chrome setup|status`, `devpulse tabs`, `devpulse onetab-import`.

extension CLI {
    static func runChrome(flags: [String], json: Bool) -> Int32 {
        switch flags.first {
        case "setup":
            do {
                let browsers = try ChromeSetup.install()
                let dir = ChromeExtension.extensionDir.path
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(dir, forType: .string)
                print("Host registered for: \(browsers.isEmpty ? "no Chromium browser found" : browsers.joined(separator: ", "))")
                print("Extension folder: \(dir) (copied to the clipboard)")
                print("")
                print("In Chrome:")
                print("  1. Open chrome://extensions and turn on Developer mode (top right).")
                print("  2. Click \"Load unpacked\". Press Cmd-Shift-G, paste the folder path, and click Select.")
                print("  3. Run `devpulse chrome status`. It should say that one profile is connected.")
                print("")
                print("The extension (DevPulse Tabs) has no site access and cannot read pages.")
                print("Chrome shows its permissions as: read your browsing history (tab titles and URLs),")
                print("read and change your bookmarks (for the bookmark import), see your tab groups and")
                print("site icons, talk to DevPulse.")
                print("Already loaded? Click the reload arrow of DevPulse Tabs in chrome://extensions.")
                if !flags.contains("--no-open") { openExtensionsPage() }
                return 0
            } catch {
                print("Setup failed: \(error.localizedDescription)")
                return 1
            }
        case "status", nil:
            let hosts = ChromeBridge.hosts()
            var profiles: [[String: Any]] = []
            for (i, h) in hosts.enumerated() {
                let tabs = (ChromeBridge.request(["cmd": "list"], host: h, timeout: 3)?["tabs"] as? [[String: Any]])?
                    .compactMap { ChromeTab(json: $0, host: h) } ?? []
                profiles.append(["profile": i + 1, "tabs": tabs.count,
                                 "suspended": tabs.filter(\.discarded).count, "socket": h])
            }
            if json { printJSON(["hostRegistered": ChromeSetup.isInstalled, "profiles": profiles]); return 0 }
            if !ChromeSetup.isInstalled {
                print("Not set up. Run: devpulse chrome setup")
                return 1
            }
            if profiles.isEmpty {
                print("The host is registered, but no Chrome profile is connected.")
                print("Load the extension (devpulse chrome setup), and make sure Chrome runs.")
                return 1
            }
            for p in profiles {
                print("Profile \(p["profile"]!): \(p["tabs"]!) tabs, \(p["suspended"]!) suspended")
            }
            return 0
        default:
            print("Usage: devpulse chrome setup | status [--json]")
            return 2
        }
    }

    static func runTabs(flags: [String], json: Bool) -> Int32 {
        if flags.contains("--saved") || flags.contains("--export") { return runSavedTabs(flags: flags, json: json) }
        let hours = flagValue(flags, "--hours").flatMap(Double.init) ?? Double(TabSuspend.defaultIdleSec) / 3600
        let idleSec = Int(hours * 3600)
        guard let tabs = ChromeBridge.listTabs() else {
            print(ChromeSetup.isInstalled
                  ? "No Chrome profile is connected. Load the extension: devpulse chrome setup"
                  : "Not set up. Run: devpulse chrome setup")
            return 1
        }
        let idle = TabSuspend.candidates(tabs, idleSec: idleSec)
        let stats = getChromeStats()
        let live = TabSuspend.loadedCount(tabs)
        let estimate = TabSuspend.estimateMB(count: idle.count, liveTabs: live, rendererMB: stats?.rendererMemoryMB ?? 0)

        if !flags.contains("--suspend") {
            if json {
                printJSON(["tabs": tabs.count, "suspended": tabs.filter(\.discarded).count,
                           "idle": idle.map { ["id": $0.id, "title": $0.title, "url": $0.url,
                                               "idleMinutes": Int(Date().timeIntervalSince($0.lastAccessed ?? Date()) / 60)] },
                           "estimateMB": estimate])
                return 0
            }
            print("\(tabs.count) tabs, \(tabs.filter(\.discarded).count) already suspended.")
            print("\(idle.count) not used for \(TabSuspend.idleText(idleSec)) or more (about \(formatMB(estimate))):")
            for t in idle.prefix(25) {
                let mins = Int(Date().timeIntervalSince(t.lastAccessed ?? Date()) / 60)
                let age = mins >= 1440 ? "\(mins / 1440) d" : mins >= 60 ? "\(mins / 60) h" : "\(mins) min"
                print(String(format: "  %6@  %@", age, String((t.title.isEmpty ? t.url : t.title).prefix(90))))
            }
            if idle.count > 25 { print("  … and \(idle.count - 25) more") }
            if !idle.isEmpty { print("\nSuspend them: devpulse tabs --suspend\(flags.contains("--hours") ? " --hours \(hours)" : "")") }
            return 0
        }

        guard !idle.isEmpty else { print("No idle tabs to suspend."); return 0 }
        let before = stats?.totalMemoryMB ?? 0
        let r = ChromeBridge.discard(idle)
        let after = TabSuspend.settledChromeMB() ?? before
        print("Suspended \(r.done) tabs\(r.failed > 0 ? " (Chrome refused \(r.failed))" : ""). Their history stays; a click reloads a tab.")
        if before > 0 { print("Chrome uses \(formatMB(max(0, before - after))) less (\(formatMB(before)) → \(formatMB(after))).") }
        return r.done > 0 ? 0 : 1
    }

    /// The profile to use: the only one, or --profile N. Nil after an error.
    private static func pickHost(_ flags: [String]) -> String? {
        let hosts = ChromeBridge.hosts()
        guard !hosts.isEmpty else { print("No Chrome profile is connected. Run: devpulse chrome setup"); return nil }
        guard hosts.count > 1 else { return hosts[0] }
        guard let n = flagValue(flags, "--profile").flatMap(Int.init), (1...hosts.count).contains(n) else {
            print("\(hosts.count) Chrome profiles are connected. Pick one with --profile N (see devpulse chrome status).")
            return nil
        }
        return hosts[n - 1]
    }

    /// The error in a reply, in words. An older extension does not know the
    /// newer commands until Chrome loads it again.
    private static func chromeError(_ reply: [String: Any]?) -> String? {
        guard let reply else { return "Chrome did not answer." }
        guard let err = reply["error"] as? String else { return nil }
        guard err.contains("unknown command") else { return "Chrome refused: \(err)" }
        return "Chrome still runs an older DevPulse Tabs. Run `devpulse chrome setup`, then click the reload arrow of DevPulse Tabs in chrome://extensions."
    }

    /// `devpulse tabs --saved`: open the saved list. `--export FILE`: write it to a backup file.
    static func runSavedTabs(flags: [String], json: Bool) -> Int32 {
        guard let host = pickHost(flags) else { return 1 }
        guard flags.contains("--export") else {
            if json {
                let r = ChromeBridge.request(["cmd": "savedStats"], host: host)
                if let err = chromeError(r) { fputs(err + "\n", stderr); return 1 }
                printJSON(["groups": r?["groups"] ?? 0, "tabs": r?["tabs"] ?? 0])
                return 0
            }
            if let err = chromeError(ChromeBridge.request(["cmd": "openList"], host: host)) { print(err); return 1 }
            return 0
        }
        guard let file = flagValue(flags, "--export"), !file.hasPrefix("--") else {
            print("Give a file: devpulse tabs --export saved-tabs.json"); return 2
        }
        let r = ChromeBridge.request(["cmd": "exportGroups"], host: host, timeout: 60)
        if let err = chromeError(r) { print(err); return 1 }
        guard let r, let data = SavedTabsBackup.file(from: r) else { print("The saved list is empty."); return 1 }
        let path = (file as NSString).expandingTildeInPath
        do { try data.write(to: URL(fileURLWithPath: path), options: .atomic) } catch {
            print("Cannot write \(path): \(error.localizedDescription)"); return 1
        }
        print("Wrote \((r["groups"] as? [Any])?.count ?? 0) groups to \(path).")
        return 0
    }

    static func runOneTabImport(flags: [String]) -> Int32 {
        var skipNext = false
        var file: String?
        for f in flags {
            if skipNext { skipNext = false; continue }
            if f == "--profile" || f == "--folder" { skipNext = true; continue }
            if !f.hasPrefix("--"), file == nil { file = f }
        }
        let data: Data
        if let file {
            guard let d = FileManager.default.contents(atPath: (file as NSString).expandingTildeInPath) else {
                print("Cannot read \(file)."); return 1
            }
            data = d
        } else if isatty(fileno(stdin)) == 0 {
            data = FileHandle.standardInput.readDataToEndOfFile()
        } else {
            data = Data((NSPasteboard.general.string(forType: .string) ?? "").utf8)
        }
        let backup = OneTabImport.parseBackup(data)
        var groups = backup ?? OneTabImport.parse(String(decoding: data, as: UTF8.self))
        let count = groups.reduce(0) { $0 + $1.items.count }
        guard count > 0 else {
            print("No OneTab links found. In OneTab, click \"Export / Import URLs\", copy the text,")
            print("then run `devpulse onetab-import` (it reads the clipboard), or give a file.")
            return 1
        }
        guard let host = pickHost(flags) else { return 1 }

        let toBookmarks = flags.contains("--bookmarks")
        var command: [String: Any] = ["cmd": "importGroups"]
        if toBookmarks {
            let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
            let root = flagValue(flags, "--folder") ?? "OneTab import \(df.string(from: Date()))"
            command = ["cmd": "importBookmarks", "root": root]
            for i in groups.indices where groups[i].name.isEmpty { groups[i].name = "Group \(i + 1)" }
            print("Found \(count) links in \(groups.count) groups. Adding them to Other bookmarks / \(root)…")
        } else {
            groups = OneTabImport.forSavedList(groups, fromText: backup == nil)
            print("Found \(count) links in \(groups.count) groups. Adding them to the saved tabs…")
        }
        var added = 0, skipped = 0
        for batch in OneTabImport.batches(groups) {
            command["groups"] = OneTabImport.json(batch)
            let r = ChromeBridge.request(command, host: host, timeout: 120)
            if let err = chromeError(r) {
                print(err)
                if added > 0 { print("\(added) links were added so far; run the same command again to go on.") }
                return 1
            }
            added += (r?[toBookmarks ? "created" : "tabs"] as? NSNumber)?.intValue ?? 0
            skipped += (r?["skipped"] as? NSNumber)?.intValue ?? 0
        }
        print("Added \(added) links\(skipped > 0 ? ", skipped \(skipped) that were already there or not valid" : "").")
        print(toBookmarks ? "Check them in Chrome (Cmd-Option-B)." : "Check them with: devpulse tabs --saved")
        return 0
    }

    static func openExtensionsPage() {
        let script = "tell application \"Google Chrome\"\nactivate\nopen location \"chrome://extensions\"\nend tell"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        try? p.run()
    }
}
