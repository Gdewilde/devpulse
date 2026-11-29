import XCTest
@testable import DevPulse

/// The pause allowlist: what DevPulse must never SIGSTOP.
final class PauseSafetyTests: XCTestCase {

    private let user: UInt32 = 501
    private let selfPid: Int32 = 9999

    private func refusal(
        pid: Int32 = 4242, uid: UInt32 = 501, name: String, args: String? = nil,
        parent: String = "zsh", protected: [String] = []
    ) -> String? {
        PauseSafety.refusal(
            for: PauseCandidate(pid: pid, uid: uid, name: name, args: args ?? name, parentName: parent),
            selfPid: selfPid, userUID: user, userProtected: protected
        )
    }

    func testAgentJobsMayBePaused() {
        XCTAssertNil(refusal(name: "Python", args: "/opt/homebrew/Frameworks/Python.framework/Versions/3.12/Resources/Python.app/Contents/MacOS/Python splat-sfm.py"))
        XCTAssertNil(refusal(name: "brush_app", args: "/Users/gj/.cargo/bin/brush_app train"))
        XCTAssertNil(refusal(name: "ffmpeg", args: "/opt/homebrew/bin/ffmpeg -i a b"))
        // The agent's own non-interactive tool shell is fair game.
        XCTAssertNil(refusal(name: "zsh", args: "/bin/zsh -c python x.py", parent: "claude"))
    }

    func testNeverPausesLaunchdOrKernel() {
        XCTAssertNotNil(refusal(pid: 1, name: "launchd"))
        XCTAssertNotNil(refusal(pid: 0, name: "kernel_task"))
    }

    func testNeverPausesDevPulse() {
        XCTAssertNotNil(refusal(pid: selfPid, name: "whatever"))
        XCTAssertNotNil(refusal(name: "DevPulse", args: "/Applications/DevPulse.app/Contents/MacOS/DevPulse"))
    }

    func testNeverPausesSystemProcesses() {
        XCTAssertNotNil(refusal(uid: 0, name: "somedaemon", args: "/usr/local/bin/somedaemon"))
        XCTAssertNotNil(refusal(name: "WindowServer", args: "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer"))
        XCTAssertNotNil(refusal(name: "cfprefsd", args: "/usr/sbin/cfprefsd agent"))
        XCTAssertNotNil(refusal(name: "trustd", args: "/usr/libexec/trustd --agent"))
        XCTAssertNotNil(refusal(name: "Finder"))
    }

    func testNeverPausesAgentCLIItself() {
        XCTAssertEqual(refusal(name: "claude"), "agent CLI itself; pause its jobs instead")
        XCTAssertNotNil(refusal(name: "node", args: "node /opt/homebrew/bin/codex"))
        XCTAssertNotNil(refusal(name: "gemini"))
    }

    func testNeverPausesTerminalsAndEditors() {
        XCTAssertNotNil(refusal(name: "ghostty", args: "/Applications/Ghostty.app/Contents/MacOS/ghostty"))
        XCTAssertNotNil(refusal(name: "iTerm2", args: "/Applications/iTerm.app/Contents/MacOS/iTerm2"))
        XCTAssertNotNil(refusal(name: "Cursor Helper (Renderer)",
                                args: "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper (Renderer).app/Contents/MacOS/Cursor Helper (Renderer) --type=renderer"))
        XCTAssertNotNil(refusal(name: "Code Helper", args: "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper.app/Contents/MacOS/Code Helper"))
        XCTAssertNotNil(refusal(name: "nvim"))
        XCTAssertNotNil(refusal(name: "tmux", args: "tmux new -s work"))
    }

    func testNeverPausesInteractiveShells() {
        XCTAssertNotNil(refusal(name: "-zsh", parent: "login"))
        XCTAssertNotNil(refusal(name: "zsh", args: "/bin/zsh", parent: "ghostty"))
        XCTAssertNotNil(refusal(name: "bash", args: "bash", parent: "tmux"))
    }

    func testUserNeverTouchList() {
        XCTAssertNotNil(refusal(name: "ollama", args: "/opt/homebrew/bin/ollama serve", protected: ["ollama"]))
        XCTAssertNil(refusal(name: "ollama", args: "/opt/homebrew/bin/ollama serve"))
    }

    func testPlanPausesChildrenButNeverTheAgent() {
        let rows = parsePSTable("""
            1000   520  501  20.0   500000 02:00:00 S+ claude
            1010  1000  501   0.0     1500 12:00    Ss /bin/zsh -c python splat-sfm.py
            1020  1010  501 712.0  8800000 11:30    R  /opt/homebrew/bin/python3 splat-sfm.py
            1021  1020  501   5.0    20000 11:00    S  /opt/homebrew/bin/ffmpeg -i in out
            1030  1010  501  10.0   100000 01:00    S  claude -p nested
            1031  1030  501  90.0   100000 00:30    R  node build.mjs
            """)
        let plan = PauseSafety.plan(roots: [1000], rows: rows, selfPid: selfPid, userUID: user)
        XCTAssertEqual(Set(plan.allowed), [1010, 1020, 1021, 1031])
        XCTAssertEqual(Set(plan.refused.map(\.pid)), [1000, 1030])

        // Pausing a job takes its subtree, and duplicates collapse.
        let job = PauseSafety.plan(roots: [1020, 1021], rows: rows, selfPid: selfPid, userUID: user)
        XCTAssertEqual(job.allowed, [1020, 1021])
        XCTAssertTrue(job.refused.isEmpty)
    }
}
