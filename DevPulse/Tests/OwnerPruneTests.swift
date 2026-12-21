import XCTest
@testable import DevPulse

final class OwnerPruneTests: XCTestCase {
    private let home = "/Users/test"

    private func task(_ id: String) -> PruneTask {
        PruneCatalog.tasks(home: home).first { $0.id == id }!
    }

    func testCatalogNeverDeletesFoldersItself() {
        for t in PruneCatalog.tasks(home: home) {
            XCTAssertFalse(["rm", "/bin/rm", "find"].contains(t.tool), t.id)
            XCTAssertFalse(t.args.contains("-rf"), t.id)
            XCTAssertFalse(t.busyPatterns.isEmpty, "\(t.id) needs a busy check")
        }
        XCTAssertEqual(Set(PruneCatalog.tasks(home: home).map(\.id)).count, PruneCatalog.tasks(home: home).count)
    }

    func testDockerKeepsTheLastSevenDays() {
        let d = task("docker")
        XCTAssertEqual(d.args, ["builder", "prune", "-f", "--filter", "until=168h"])
        XCTAssertFalse(d.args.contains("--all"))
        XCTAssertFalse(d.args.contains("system"))
    }

    func testPnpmPrunesNotDeletes() {
        XCTAssertEqual(task("pnpm").args, ["store", "prune"])
        XCTAssertEqual(task("brew").args, ["cleanup", "--prune=7", "-s"])
    }

    func testBusyPatternsMatchInstallsNotServers() throws {
        func matches(_ id: String, _ cmd: String) -> Bool {
            task(id).busyPatterns.contains { cmd.range(of: $0, options: .regularExpression) != nil }
        }
        XCTAssertTrue(matches("pnpm", "/Users/x/Library/pnpm/pnpm install"))
        XCTAssertTrue(matches("pnpm", "node /Users/x/.nvm/versions/node/v24/lib/node_modules/pnpm/bin/pnpm.cjs i"))
        XCTAssertFalse(matches("pnpm", "pnpm dev"))
        XCTAssertTrue(matches("npm", "node /usr/local/lib/node_modules/npm/bin/npm-cli.js ci"))
        XCTAssertFalse(matches("npm", "node /x/npm-cli.js exec @modelcontextprotocol/server"))
        XCTAssertFalse(matches("npm", "npm run dev"))
        XCTAssertTrue(matches("uv", "/opt/homebrew/bin/uv sync"))
        XCTAssertFalse(matches("uv", "/Users/x/.venv/bin/python -m uvicorn app:app"))
        XCTAssertTrue(matches("docker", "docker buildx build ."))
        XCTAssertTrue(matches("go", "go test ./..."))
    }

    func testBusyPIDsDropSelfAndChecks() {
        let out = """
        100 pnpm install
        200 /usr/bin/pgrep -lf pnpm
        300 /usr/local/bin/devpulse prune --clean
        42 zsh
        """
        XCTAssertEqual(PruneRules.busyPIDs(pgrepOutput: out, ownPID: 300, parentPID: 42), [100])
        XCTAssertEqual(PruneRules.busyPIDs(pgrepOutput: "", ownPID: 1, parentPID: 2), [])
    }

    func testFolderFromToolMustBeAbsoluteAndInPlace() {
        XCTAssertEqual(PruneRules.acceptFolder("/Users/test/Library/pnpm/store/v10\n", home: home),
                       "/Users/test/Library/pnpm/store/v10")
        XCTAssertEqual(PruneRules.acceptFolder("/opt/homebrew/cache", home: home), "/opt/homebrew/cache")
        XCTAssertNil(PruneRules.acceptFolder("store/v10", home: home))
        XCTAssertNil(PruneRules.acceptFolder("/", home: home))
        XCTAssertNil(PruneRules.acceptFolder("/System/Library", home: home))
        XCTAssertNil(PruneRules.acceptFolder("/Users/test/../other", home: home))
        XCTAssertNil(PruneRules.acceptFolder("Error: no store", home: home))
    }

    func testSelectOnly() {
        let all = PruneCatalog.tasks(home: home)
        XCTAssertEqual(PruneRules.select(all, only: nil).tasks.count, all.count)
        let r = PruneRules.select(all, only: ["uv", "pnpm", "bogus"])
        XCTAssertEqual(r.tasks.map(\.id), ["pnpm", "uv"]) // catalog order
        XCTAssertEqual(r.unknown, ["bogus"])
    }

    func testNewestNodeFirst() {
        let keys = ["v9.11.2", "v24.22.3", "v20.1.0"].sorted {
            PruneRules.versionKey($0).lexicographicallyPrecedes(PruneRules.versionKey($1))
        }
        XCTAssertEqual(keys.last, "v24.22.3")
    }

    func testPlanStates() {
        let t = task("pnpm")
        let some = SpaceUse(usesBytes: 5 << 20, freesBytes: 5 << 20, files: 3)
        XCTAssertEqual(PrunePlan(task: t, toolPath: nil, folderPath: nil, size: nil, busyPIDs: []).state, .notInstalled)
        XCTAssertEqual(PrunePlan(task: t, toolPath: "/x/pnpm", folderPath: "/s", size: some, busyPIDs: [9]).state, .busy)
        XCTAssertEqual(PrunePlan(task: t, toolPath: "/x/pnpm", folderPath: "/s", size: SpaceUse(), busyPIDs: []).state, .empty)
        XCTAssertEqual(PrunePlan(task: t, toolPath: "/x/pnpm", folderPath: "/s", size: some, busyPIDs: []).state, .ready)
        var d = PrunePlan(task: task("docker"), toolPath: "/x/docker", folderPath: nil, size: nil, busyPIDs: [])
        d.dockerCacheMB = 0
        XCTAssertEqual(d.state, .empty)
        d.dockerCacheMB = 900
        XCTAssertEqual(d.state, .ready)
    }

    func testFolderNumberPreferredOverDisk() {
        let r = PruneResult(task: task("uv"), ran: true, exitCode: 0,
                            before: SpaceUse(usesBytes: 3000 << 20), after: SpaceUse(usesBytes: 1000 << 20),
                            diskBeforeMB: 10_000, diskAfterMB: 9_500, note: "")
        XCTAssertEqual(r.folderFreedMB, 2000)
        XCTAssertEqual(r.diskFreedMB, -500) // another program wrote at the same time
    }
}
