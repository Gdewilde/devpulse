import XCTest
@testable import DevPulse

final class TestBuildsTests: XCTestCase {
    let key = "60a2c9302ffcda232dd3c8e5"
    let now = Date()

    func testEntryNames() {
        for n in [key, "\(key)-1798083269564-77443", "\(key).built", "\(key).lock", "\(key).tmp-23012",
                  "\(key).built.w-12", "\(key).lock.stale-9"] {
            XCTAssertTrue(TestBuildRules.isBuildEntry(n), n)
        }
        for n in ["notes.md", ".DS_Store", "\(key).txt", "\(key)-old", "abc.built", "x\(key)"] {
            XCTAssertFalse(TestBuildRules.isBuildEntry(n), n)
        }
    }

    func testReasonToKeep() {
        func why(_ entries: [String], hours: Double = 12, busy: [String]? = ["/a/other"]) -> String? {
            TestBuildRules.reasonToKeep(project: "/a/wt", entries: entries, latest: now.addingTimeInterval(-hours * 3600), busyPaths: busy, now: now)
        }
        XCTAssertNil(why([key]))
        XCTAssertNotNil(why([]))
        XCTAssertNotNil(why([key, "notes.md"]))
        XCTAssertNotNil(why([key], hours: 5))
        XCTAssertNotNil(why([key], busy: ["/a/wt"]))
        XCTAssertNotNil(why([key], busy: ["/a/wt/public/x.js"]))
        // wt-sig is not wt-sig-suite.
        XCTAssertNil(why([key], busy: ["/a/wt-2"]))
        // lsof gave nothing: DevPulse cannot know, so the folder stays.
        XCTAssertNotNil(why([key], busy: nil))
    }

    /// A home folder with one project that has a read-only build, as the helper makes it.
    private func makeProject(_ home: String, _ name: String, hoursOld: Double = 12) throws -> String {
        let fm = FileManager.default
        let project = "\(home)/Apps/\(name)"
        let builds = "\(project)/.cache/test-builds"
        let build = "\(builds)/\(key)-1-2"
        try fm.createDirectory(atPath: "\(build)/assets", withIntermediateDirectories: true)
        try "page".write(toFile: "\(build)/assets/a.html", atomically: true, encoding: .utf8)
        try "\(key)-1-2".write(toFile: "\(builds)/\(key).built", atomically: true, encoding: .utf8)
        try "work".write(toFile: "\(project)/work.txt", atomically: true, encoding: .utf8)
        let old = now.addingTimeInterval(-hoursOld * 3600)
        for p in ["\(build)/assets", build, "\(builds)/\(key).built", builds] {
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: p)
        }
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: "\(build)/assets/a.html")
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: "\(build)/assets")
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: build)
        return project
    }

    private func withHome(_ body: (String) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("dp-builds-\(UUID().uuidString)").path
        defer {
            _ = runTool("/bin/chmod", ["-R", "u+w", home])
            try? FileManager.default.removeItem(atPath: home)
        }
        try FileManager.default.createDirectory(atPath: "\(home)/Apps", withIntermediateDirectories: true)
        try body(home)
    }

    func testScanAndCleanOnDisk() throws {
        try withHome { home in
            let fm = FileManager.default
            let idle = try makeProject(home, "wt-idle")
            let recent = try makeProject(home, "wt-recent", hoursOld: 1)
            let busy = try makeProject(home, "wt-busy")
            let inUse: () -> [String]? = { ["\(busy)/public"] }

            XCTAssertEqual(TestBuilds.scan(home: home, now: now, busy: inUse).map(\.project), [idle])

            // Clean checks each folder again: only the idle one goes.
            let r = TestBuilds.clean(projects: [idle, recent, busy], now: now, busy: inUse)
            XCTAssertTrue(r.success)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: "\(idle)/.cache/test-builds"), [])
            XCTAssertTrue(fm.fileExists(atPath: "\(idle)/work.txt"))
            for p in [recent, busy] {
                XCTAssertTrue(fm.fileExists(atPath: "\(p)/.cache/test-builds/\(key)-1-2/assets/a.html"), p)
            }
        }
    }

    func testLinkIsNotFollowed() throws {
        try withHome { home in
            let real = try makeProject(home, "wt-real")
            let link = "\(home)/Apps/wt-link"
            try FileManager.default.createDirectory(atPath: "\(link)/.cache", withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: "\(link)/.cache/test-builds", withDestinationPath: "\(real)/.cache/test-builds")
            XCTAssertFalse(TestBuilds.clean(projects: [link], now: now, busy: { ["/x"] }).success)
            XCTAssertTrue(FileManager.default.fileExists(atPath: "\(real)/.cache/test-builds/\(key).built"))
        }
    }

    func testRepoMustIgnoreTheFolder() throws {
        try withHome { home in
            let project = try makeProject(home, "repo")
            _ = runTool("/usr/bin/git", ["init", "-q", project])
            XCTAssertNotNil(TestBuilds.reasonToKeep(project: project, busyPaths: ["/x"], now: now))
            try ".cache/\n".write(toFile: "\(project)/.gitignore", atomically: true, encoding: .utf8)
            XCTAssertNil(TestBuilds.reasonToKeep(project: project, busyPaths: ["/x"], now: now))
        }
    }
}
