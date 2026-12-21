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
                print("read and change your bookmarks (for the OneTab import), talk to DevPulse.")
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
        let live = tabs.filter { !$0.discarded }.count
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
        Thread.sleep(forTimeInterval: 3)
        let after = getChromeStats()?.totalMemoryMB ?? before
        print("Suspended \(r.done) tabs\(r.failed > 0 ? " (Chrome refused \(r.failed))" : ""). Their history stays; a click reloads a tab.")
        if before > 0 { print("Chrome uses \(formatMB(max(0, before - after))) less (\(formatMB(before)) → \(formatMB(after))).") }
        return r.done > 0 ? 0 : 1
    }

    static func runOneTabImport(flags: [String]) -> Int32 {
        let file = flags.first { !$0.hasPrefix("--") && Int($0) == nil }
        let text: String
        if let file {
            guard let t = try? String(contentsOfFile: (file as NSString).expandingTildeInPath, encoding: .utf8) else {
                print("Cannot read \(file)."); return 1
            }
            text = t
        } else if isatty(fileno(stdin)) == 0 {
            text = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
        } else {
            text = NSPasteboard.general.string(forType: .string) ?? ""
        }
        let groups = OneTabImport.parse(text)
        let count = groups.reduce(0) { $0 + $1.items.count }
        guard count > 0 else {
            print("No OneTab links found. In OneTab, click \"Export / Import URLs\", copy the text,")
            print("then run `devpulse onetab-import` (it reads the clipboard), or give a file.")
            return 1
        }
        let hosts = ChromeBridge.hosts()
        guard !hosts.isEmpty else { print("No Chrome profile is connected. Run: devpulse chrome setup"); return 1 }
        var host = hosts[0]
        if hosts.count > 1 {
            guard let n = flagValue(flags, "--profile").flatMap(Int.init), (1...hosts.count).contains(n) else {
                print("\(hosts.count) Chrome profiles are connected. Pick one with --profile N (see devpulse chrome status).")
                return 2
            }
            host = hosts[n - 1]
        }
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
        let root = flagValue(flags, "--folder") ?? "OneTab import \(df.string(from: Date()))"
        print("Found \(count) links in \(groups.count) groups. Adding them to Other bookmarks / \(root)…")
        var created = 0, skipped = 0
        for batch in OneTabImport.batches(groups) {
            guard let r = ChromeBridge.request(["cmd": "importBookmarks", "root": root, "groups": OneTabImport.json(batch)],
                                               host: host, timeout: 120) else {
                print("Chrome did not answer. \(created) bookmarks were added so far; run the same command again to go on.")
                return 1
            }
            if let err = r["error"] as? String { print("Chrome refused: \(err)"); return 1 }
            created += (r["created"] as? NSNumber)?.intValue ?? 0
            skipped += (r["skipped"] as? NSNumber)?.intValue ?? 0
        }
        print("Added \(created) bookmarks\(skipped > 0 ? ", skipped \(skipped) that were already there or not valid" : "").")
        print("Check them in Chrome (Cmd-Option-B). Then you can remove OneTab, which can read and change all your data on all websites.")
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
