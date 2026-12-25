import XCTest
@testable import DevPulse

/// Which old dev servers DevPulse lists, and what one Stop ends.
final class DevServersTests: XCTestCase {

    private let day = 86_400

    private func row(_ pid: Int32, _ ppid: Int32, _ args: String, age: Int = 5 * 86_400, uid: UInt32 = 501) -> PSRow {
        PSRow(pid: pid, ppid: ppid, uid: uid, cpuPercent: 0, rssKB: 6_000, elapsedSec: age, stat: "S", args: args)
    }

    private func listen(_ pid: Int32, _ port: Int) -> TCPSocketRow { .init(pid: pid, localPort: port, listening: true) }

    private func find(_ rows: [PSRow], _ sockets: [TCPSocketRow], services: Set<Int32> = [999]) -> [OldDevServer] {
        DevServerRules.find(rows: rows, sockets: sockets, services: services, selfPid: 4242, uid: 501,
                            folderOf: { _ in "/Users/x/Apps/vault" })
    }

    func testKinds() {
        XCTAssertEqual(DevServerRules.kind(args: "next-server (v15.5.28)"), "Next.js")
        XCTAssertEqual(DevServerRules.kind(args: "node /a/node_modules/.bin/next dev -p 3000"), "Next.js")
        XCTAssertEqual(DevServerRules.kind(args: "node node_modules/next/dist/bin/next start"), "Next.js")
        XCTAssertEqual(DevServerRules.kind(args: "node /a/node_modules/.bin/vite --host 127.0.0.1"), "Vite")
        XCTAssertEqual(DevServerRules.kind(args: "node /a/node_modules/.bin/astro dev"), "Astro")
        XCTAssertEqual(DevServerRules.kind(args: "/x/Python.app/Contents/MacOS/Python -m http.server 5793"), "http.server")
        XCTAssertNil(DevServerRules.kind(args: "node /a/scripts/serve.mjs"))
        XCTAssertNil(DevServerRules.kind(args: "/opt/homebrew/bin/postgres -D /data"))
        XCTAssertNil(DevServerRules.kind(args: "node /a/node_modules/.bin/vitest run"))
        XCTAssertNil(DevServerRules.kind(args: "node /a/node_modules/.bin/next build"))
    }

    /// The real tree from 23 Dec 2026: safe-chain > npm > next dev > next-server.
    func testOneServerForTheWholeTree() {
        let rows = [row(10, 1, "node /n/bin/safe-chain npx next dev -p 3000"), row(11, 10, "npm exec next dev -p 3000"),
                    row(12, 11, "node /a/node_modules/.bin/next dev -p 3000"), row(13, 12, "next-server (v15.5.29)")]
        let out = find(rows, [listen(10, 55_837), listen(13, 3000)])
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out.first?.rootPid, 10)
        XCTAssertEqual(out.first?.ports, [3000])
        XCTAssertEqual(Set(out.first?.pids ?? []), [10, 11, 12, 13])
        XCTAssertEqual(out.first?.project, "vault")
    }

    /// npm starts the server through `sh -c`. The user's own shell stays.
    func testClimbStopsAtTheUsersShell() {
        let rows = [row(5, 1, "-/bin/zsh"), row(10, 5, "npm run dev"), row(11, 10, "sh -c next dev"),
                    row(12, 11, "node /a/node_modules/.bin/next dev")]
        XCTAssertEqual(find(rows, [listen(12, 3000)]).first?.pids.sorted(), [10, 11, 12])
        let agentShell = [row(20, 1, "claude"), row(21, 20, "/bin/zsh -c next dev & npm test"),
                          row(22, 21, "node /a/node_modules/.bin/next dev")]
        XCTAssertEqual(find(agentShell, [listen(22, 3001)]).first?.pids, [22])
    }

    func testYoungAndForeignServersAreNotListed() {
        XCTAssertTrue(find([row(10, 1, "next-server (v15)", age: day - 1)], [listen(10, 3000)]).isEmpty)
        XCTAssertTrue(find([row(10, 1, "next-server (v15)", uid: 0)], [listen(10, 3000)]).isEmpty)
        XCTAssertTrue(find([row(10, 1, "next-server (v15)")], []).isEmpty)
        XCTAssertEqual(find([row(10, 1, "next-server (v15)", age: day)], [listen(10, 3000)]).count, 1)
    }

    /// launchd starts a LaunchAgent again, so a stop has no use.
    func testManagedServersAreNotListed() {
        let agent = [row(10, 1, "node /a/start.mjs"), row(11, 10, "next-server (v15)")]
        XCTAssertTrue(find(agent, [listen(11, 3000)], services: [10]).isEmpty)
        XCTAssertTrue(find([row(11, 1, "next-server (v15)")], [listen(11, 3000)], services: [11]).isEmpty)
        let app = [row(10, 1, "/Applications/Foo.app/Contents/MacOS/Foo"), row(11, 10, "next-server (v15)")]
        XCTAssertTrue(find(app, [listen(11, 3000)], services: [10]).isEmpty)
        let terminal = [row(10, 1, "/Applications/Ghostty.app/Contents/MacOS/ghostty"), row(11, 10, "-/bin/zsh"),
                        row(12, 11, "next-server (v15)")]
        XCTAssertEqual(find(terminal, [listen(12, 3000)], services: [10]).first?.pids, [12])
    }

    func testTreeWithAnAgentIsNotListed() {
        let rows = [row(10, 1, "next-server (v15)"), row(11, 10, "claude")]
        XCTAssertTrue(find(rows, [listen(10, 3000)]).isEmpty)
    }

    func testInUseNeedsAConnectionToTheServerPort() {
        let rows = [row(10, 1, "next-server (v15)")]
        let out = TCPSocketRow(pid: 10, localPort: 60_001, listening: false)
        let tab = TCPSocketRow(pid: 10, localPort: 3000, listening: false)
        XCTAssertEqual(find(rows, [listen(10, 3000), out]).first?.inUse, false)
        XCTAssertEqual(find(rows, [listen(10, 3000), tab]).first?.inUse, true)
    }

    func testParseSockets() {
        let text = "p323\nf11\nn[2a02:1::9]:50639->[2607::10]:443\nTST=ESTABLISHED\nTQR=0\nf33\nn127.0.0.1:65373\nTST=LISTEN\np400\nf1\nn*:3117\nTST=LISTEN\n"
        XCTAssertEqual(DevServerRules.parseSockets(text), [
            TCPSocketRow(pid: 323, localPort: 50_639, listening: false),
            TCPSocketRow(pid: 323, localPort: 65_373, listening: true),
            TCPSocketRow(pid: 400, localPort: 3117, listening: true),
        ])
    }

    func testProjectName() {
        XCTAssertEqual(DevServerRules.projectName("/Users/x/Apps/vault"), "vault")
        XCTAssertEqual(DevServerRules.projectName("/tmp/poc-bank/site"), "poc-bank/site")
        XCTAssertEqual(DevServerRules.projectName(""), "unknown folder")
    }

    /// A paused process cannot act on SIGTERM until it runs again.
    func testStopEndsAPausedProcessAndSkipsARecycledPid() throws {
        func sleeper() throws -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sleep")
            p.arguments = ["60"]
            try p.run()
            return p
        }
        let paused = try sleeper(), other = try sleeper()
        defer { other.terminate() }
        kill(paused.processIdentifier, SIGSTOP)
        func server(_ pid: Int32, start: UInt64) -> OldDevServer {
            OldDevServer(rootPid: pid, ports: [1], kind: "x", folder: "", ageSec: 0, inUse: false, pids: [pid],
                         startTimes: [pid: start])
        }
        let start = processStartAndStopped(paused.processIdentifier)?.start ?? 0
        stopDevServers([server(paused.processIdentifier, start: start), server(other.processIdentifier, start: 1)], grace: 3)
        paused.waitUntilExit()
        XCTAssertEqual(paused.terminationStatus, SIGTERM)
        XCTAssertTrue(other.isRunning)
    }

    // These call only the argument check. Do not call `CLI.run` here: if the
    // check breaks, `--stop` would stop real servers on the test machine.
    func testServersRefusesAMisplacedPort() {
        for bad in [["3000", "--stop"], ["--stop", "--json", "3000"], ["--stop", "--days", "2", "3000"],
                    ["--stop", "3000", "3001"], ["--stop=3000"], ["--stop", "--port", "3000"], ["--stop", "--help"],
                    ["--stop", "--days", "2", "--stop", "3000"]] {
            XCTAssertNotNil(CLI.unknownServersArgument(bad), bad.joined(separator: " "))
        }
        for good in [[], ["--json"], ["--stop"], ["--stop", "3000"], ["--stop", "3000", "--json"],
                     ["--days", "2"], ["--days", "2", "--stop"], ["--stop", "--days", "2"]] as [[String]] {
            XCTAssertNil(CLI.unknownServersArgument(good), good.joined(separator: " "))
        }
    }
}
