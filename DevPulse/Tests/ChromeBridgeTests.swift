import XCTest
@testable import DevPulse

/// Tab suspend through the DevPulse Tabs extension, and the OneTab import.
final class ChromeBridgeTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func tab(_ id: Int, idleMin: Double?, url: String = "https://example.com/\(UUID().uuidString)",
                     active: Bool = false, pinned: Bool = false, audible: Bool = false,
                     discarded: Bool = false, keep: Bool = false, unloaded: Bool = false) -> ChromeTab {
        ChromeTab(id: id, url: url, active: active, pinned: pinned, audible: audible, discarded: discarded,
                  autoDiscardable: !keep, unloaded: unloaded, lastAccessed: idleMin.map { now.addingTimeInterval(-$0 * 60) })
    }

    // MARK: Framing

    func testFramingIsLittleEndianLengthThenJSON() throws {
        let data = try NativeMessage.encode(["cmd": "list"])
        XCTAssertEqual(NativeMessage.length(of: data.prefix(4)), data.count - 4)
        XCTAssertEqual(String(data: data.dropFirst(4), encoding: .utf8), #"{"cmd":"list"}"#)
        XCTAssertEqual(NativeMessage.length(of: Data([0x10, 0x27, 0, 0])), 10_000)
        XCTAssertNil(NativeMessage.length(of: Data([1, 2])))
    }

    func testHostLaunchIsRecognized() {
        XCTAssertTrue(ChromeExtension.isHostLaunch(args: ["/Applications/DevPulse.app/Contents/MacOS/DevPulse",
                                                           "chrome-extension://oijafbdfojlokamjgbnndddbodkikief/"]))
        XCTAssertFalse(ChromeExtension.isHostLaunch(args: ["DevPulse"]))
        XCTAssertFalse(ChromeExtension.isHostLaunch(args: ["devpulse", "tabs"]))
    }

    func testHostManifestAllowsOnlyOurExtension() {
        let m = ChromeSetup.hostManifest(binary: "/Applications/DevPulse.app/Contents/MacOS/DevPulse")
        XCTAssertEqual(m["name"] as? String, "com.devpulse.chrome")
        XCTAssertEqual(m["type"] as? String, "stdio")
        XCTAssertEqual(m["allowed_origins"] as? [String], ["chrome-extension://oijafbdfojlokamjgbnndddbodkikief/"])
    }

    func testTabFromExtensionJSON() {
        let t = ChromeTab(json: ["id": 7, "windowId": 2, "title": "Docs", "url": "https://a.b", "active": false,
                                 "pinned": true, "audible": false, "discarded": false, "autoDiscardable": true,
                                 "lastAccessed": 1_800_000_000_000.0], host: "/s/1.sock")
        XCTAssertEqual(t?.id, 7)
        XCTAssertEqual(t?.pinned, true)
        XCTAssertEqual(t?.lastAccessed, now)
        XCTAssertEqual(t?.host, "/s/1.sock")
        XCTAssertNil(ChromeTab(json: ["url": "https://a.b"], host: ""))
    }

    // MARK: Which tabs

    func testOnlyIdleWebTabsThatChromeMayDiscard() {
        let tabs = [
            tab(1, idleMin: 300),                                  // idle 5 h: yes
            tab(2, idleMin: 30),                                   // used 30 min ago
            tab(3, idleMin: 600, active: true),                    // the tab you see
            tab(4, idleMin: 600, pinned: true),
            tab(5, idleMin: 600, audible: true),
            tab(6, idleMin: 600, discarded: true),                 // already suspended
            tab(7, idleMin: 600, keep: true),                      // "always keep active"
            tab(8, idleMin: 600, url: "chrome://settings"),
            tab(9, idleMin: nil),                                  // last use unknown
            tab(10, idleMin: 1_440),                               // idle 1 day: first
        ]
        XCTAssertEqual(TabSuspend.candidates(tabs, now: now).map(\.id), [10, 1])
        XCTAssertEqual(TabSuspend.candidates(tabs, now: now, idleSec: 20 * 60).map(\.id), [10, 1, 2])
    }

    func testEstimateUsesTheAverageLiveTabAndACap() {
        XCTAssertEqual(TabSuspend.estimateMB(count: 10, liveTabs: 100, rendererMB: 15_000), 1_500)
        XCTAssertEqual(TabSuspend.estimateMB(count: 100, liveTabs: 100, rendererMB: 10_000), 9_000)
        XCTAssertEqual(TabSuspend.estimateMB(count: 5, liveTabs: 0, rendererMB: 10_000), 0)
    }

    func testSuspendTabsIsOfferedWhenItFreesTheMost() {
        let r = AgentRoom.bestRelief(jobs: [], sessions: [], idleModels: [(name: "llama", mb: 4_000)],
                                     idleTabs: (count: 40, mb: 6_000), totalRAMMB: 64 * 1024)
        XCTAssertEqual(r, .suspendTabs(count: 40, mb: 6_000))
        XCTAssertEqual(r?.title, "Suspend 40 idle tabs to free about 5.9 GB")
    }

    // MARK: OneTab

    func testOneTabExportParsesGroupsAndTitles() {
        let text = """
        https://github.com/a/b | a/b: the repo
        https://news.ycombinator.com | Hacker News

        https://example.com/x | A | title | with bars
        not a url
        https://example.com/no-title

        """
        let g = OneTabImport.parse(text)
        XCTAssertEqual(g.count, 2)
        XCTAssertEqual(g[0].name, "Group 1")
        XCTAssertEqual(g[0].items, [.init(url: "https://github.com/a/b", title: "a/b: the repo"),
                                    .init(url: "https://news.ycombinator.com", title: "Hacker News")])
        XCTAssertEqual(g[1].items, [.init(url: "https://example.com/x", title: "A | title | with bars"),
                                    .init(url: "https://example.com/no-title", title: "")])
    }

    func testOneTabBackupKeepsNamesDatesAndColors() throws {
        let json = """
        {"v":1,"items":[
          {"id":"root","type":"group","groupType":"folder","childIds":["g1","g2"],"createDate":1},
          {"id":"g1","type":"group","groupType":"window","childIds":["a","b"],"createDate":100},
          {"id":"g2","type":"group","groupType":"tabGroup","label":"Work","color":"cyan","childIds":["c"],"createDate":200},
          {"id":"g3","type":"group","groupType":"quickList","childIds":[],"createDate":1},
          {"id":"a","type":"tab","url":"https://a.test","title":"A"},
          {"id":"b","type":"tab","url":"https://b.test","title":"B"},
          {"id":"c","type":"tab","url":"https://c.test","title":"C"}]}
        """
        let g = try XCTUnwrap(OneTabImport.parseBackup(Data(json.utf8)))
        XCTAssertEqual(g.map(\.name), ["Work", ""])  // newest first
        XCTAssertEqual(g[0].color, "cyan")
        XCTAssertNil(g[1].color)
        XCTAssertEqual(g[1].createdAt, 100)
        XCTAssertEqual(g[1].items.map(\.url), ["https://a.test", "https://b.test"])
        XCTAssertNil(OneTabImport.parseBackup(Data("https://a.test | A".utf8)))
    }

    func testSavedTabsBackupFileReadsBack() throws {
        let reply: [String: Any] = ["profileId": "ab12", "groups": [
            ["id": "g", "name": "Trip", "createdAt": 5, "color": "red", "tabs": [["id": "t", "url": "https://a.test", "title": "A"]]]]]
        let g = try XCTUnwrap(OneTabImport.parseBackup(try XCTUnwrap(SavedTabsBackup.file(from: reply))))
        XCTAssertEqual(g, [.init(name: "Trip", items: [.init(url: "https://a.test", title: "A")], id: "g", createdAt: 5, color: "red")])

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dp-saved-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        for day in 0..<9 { SavedTabsBackup.write(reply, to: dir, now: now.addingTimeInterval(Double(day) * 86_400)) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, SavedTabsBackup.keep)
        // An empty list, or a profile name that is a path, writes nothing.
        SavedTabsBackup.write(["profileId": "ab12", "groups": [[String: Any]]()], to: dir, now: now.addingTimeInterval(99 * 86_400))
        SavedTabsBackup.write(["profileId": "../x", "groups": reply["groups"]!], to: dir, now: now)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, SavedTabsBackup.keep)
        XCTAssertEqual(SavedTabsBackup.expired(["zz-2026-01-01.json"], profile: "ab12"), [])
    }

    func testSplitGroupKeepsItsIdAndTextGroupsHaveNoName() {
        let items = (0..<100).map { OneTabImport.Item(url: "https://example.com/\($0)", title: "t") }
        let g = OneTabImport.forSavedList([.init(name: "Group 1", items: items)], fromText: true, now: now)
        XCTAssertEqual(g[0].name, "")
        let batches = OneTabImport.batches(g, maxBytes: 2_000)
        XCTAssertGreaterThan(batches.count, 1)
        XCTAssertEqual(Set(batches.flatMap { $0 }.map(\.id)).count, 1)
        XCTAssertEqual(batches.flatMap { $0 }.flatMap(\.items), items)
    }

    func testOneTabWindowsLineEndings() {
        XCTAssertEqual(OneTabImport.parse("https://a.b | A\r\n\r\nhttps://c.d | C\r\n").count, 2)
    }

    /// Chrome refuses a message above 1 MB, so a big export goes in parts.
    func testBatchesStayUnderTheLimitAndKeepGroupNames() {
        let items = (0..<1_000).map { OneTabImport.Item(url: "https://example.com/\($0)", title: String(repeating: "t", count: 100)) }
        let groups = [OneTabImport.Group(name: "Group 1", items: items), .init(name: "Group 2", items: Array(items.prefix(3)))]
        let batches = OneTabImport.batches(groups, maxBytes: 50_000)
        XCTAssertGreaterThan(batches.count, 1)
        XCTAssertEqual(batches.flatMap { $0 }.reduce(0) { $0 + $1.items.count }, 1_003)
        XCTAssertEqual(Set(batches.flatMap { $0 }.map(\.name)), ["Group 1", "Group 2"])
        for b in batches {
            let bytes = (try? JSONSerialization.data(withJSONObject: OneTabImport.json(b)))?.count ?? 0
            XCTAssertLessThan(bytes, 60_000)
        }
    }

    /// 22 Dec 2026: after a Chrome restart, 149 restored tabs were never
    /// opened. They had no process, so suspending them freed 0 MB while
    /// DevPulse said "about 2.0 GB". Unloaded tabs are not idle tabs.
    func testUnloadedTabsAreNotSuspendedOrCounted() {
        let tabs = [tab(1, idleMin: 300), tab(2, idleMin: 300, unloaded: true), tab(3, idleMin: 300, discarded: true)]
        XCTAssertEqual(TabSuspend.candidates(tabs, now: now).map(\.id), [1])
        XCTAssertEqual(TabSuspend.loadedCount(tabs), 1)
        let t = ChromeTab(json: ["id": 4, "url": "https://a.b", "status": "unloaded", "lastAccessed": 1.0], host: "")
        XCTAssertEqual(t?.unloaded, true)
        XCTAssertEqual(ChromeTab(json: ["id": 5, "url": "https://a.b", "status": "complete"], host: "")?.unloaded, false)
    }
}
