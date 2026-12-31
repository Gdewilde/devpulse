import XCTest
@testable import DevPulse

/// These call only the argument check. Do not call `CLI.run` here: if the check
/// breaks, the command would delete real files on the test machine.
final class CLIArgumentsTests: XCTestCase {

    private func split(_ line: String) -> (String, [String]) {
        let w = line.split(separator: " ").map(String.init)
        return (w[0], Array(w.dropFirst()))
    }

    func testRefusesArgumentsThatWereIgnored() {
        for line in ["clean --dryrun", "clean --dry_run", "clean -n", "clean docker", "clean --kill --kill",
                     "zombies --kill --min-mb", "zombies --kill --min-mb 100MB", "zombies --kill node",
                     "disk --clean --dry-run", "disk --clean ~/work",
                     "prune --clean docker", "prune --clean --only", "prune --only --clean",
                     "quarantine --purge --days", "quarantine --purge --days week", "quarantine --purge --days -1",
                     "quarantine --purge ~/old", "quarantine ~/old --dry-run",
                     "undo --list", "undo a b", "agent-files --clean --days month", "agent-files --clean codex",
                     "worktrees --clean ~/work", "worktrees --clean --root", "worktrees --root --clean",
                     "dupes --clone --min-mb big", "dupes --clone --dry-run"] {
            let (cmd, flags) = split(line)
            XCTAssertNotNil(CLI.argumentProblem(cmd, flags), line)
            XCTAssertEqual(CLI.stopForArguments(cmd, flags), 2, line)
        }
        XCTAssertNotNil(CLI.argumentProblem("prune", ["--clean", "--only", ""]))
    }

    func testRefusesWrongArgumentsForPauseTabsAndBabysit() {
        for (line, exit) in [("babysit --dry-run", 2), ("babysit --duration 11h", 2), ("babysit 60", 2),
                             ("tabs --suspend --hours", 2), ("tabs --suspend --hours 5h", 2), ("tabs --suspend 5", 2),
                             ("tabs --suspend --hours nan", 2), ("tabs --suspend --hours inf", 2), ("tabs --suspend --hours -1", 2),
                             ("tabs --suspend --dry-run", 2), ("tabs --export --saved", 2),
                             ("rules --remove", 2), ("rules --remove a b", 2), ("rules --delete fseventsd", 2),
                             ("pause node python", 64), ("pause node --dry-run", 64), ("resume all node", 64)] as [(String, Int32)] {
            let (cmd, flags) = split(line)
            XCTAssertEqual(CLI.stopForArguments(cmd, flags), exit, line)
        }
    }

    /// 0 means "fits" and 2 means "fits after an unload" to the agent that calls it.
    func testAWrongModelSizeIsNotAVerdict() {
        for line in ["ai --before-load 42GB", "ai --before-load", "ai --before-load --auto-clean",
                     "ai --before-load 42000 --auto-clean --dry-run"] {
            let (cmd, flags) = split(line)
            XCTAssertEqual(CLI.stopForArguments(cmd, flags), 64, line)
        }
    }

    func testAcceptsTheDocumentedForms() {
        for line in ["clean", "clean --dry-run", "clean --dry-run --json", "clean --kill",
                     "zombies", "zombies --kill", "zombies --json --min-mb 100",
                     "disk", "disk --clean --test-builds", "disk --clean --node-modules --json",
                     "prune --clean", "prune --only pnpm,uv --clean",
                     "quarantine", "quarantine --list", "quarantine ~/a ~/b --json", "quarantine --purge --days 0",
                     "undo", "undo 20261226-070000", "agent-files --clean --old-sessions --days 30", "agent-files --orca",
                     "worktrees --all", "worktrees --clean --thin-snapshots", "worktrees --thin-snapshots",
                     "worktrees --root ~/work --clean", "dupes", "dupes ~/a ~/b --min-mb 50 --clone",
                     "ai", "ai --json", "ai --before-load 42000 --auto-clean --json",
                     "babysit", "babysit --duration 660 --target-free-mb 8192 --json", "babysit --interval 10 --kill",
                     "pause 11193", "pause python --json", "pause", "resume all", "resume 11193",
                     "rules", "rules --remove fseventsd", "tabs", "tabs --suspend --hours 1.5", "tabs --json --hours 4",
                     "tabs --saved --profile 2", "tabs --export ~/saved-tabs.json"] {
            let (cmd, flags) = split(line)
            XCTAssertNil(CLI.argumentProblem(cmd, flags), line)
            XCTAssertNil(CLI.stopForArguments(cmd, flags), line)
        }
    }

    func testHelpDoesNotRunTheCommand() {
        for cmd in CLI.argumentRules.keys {
            XCTAssertEqual(CLI.stopForArguments(cmd, ["--help"]), 0, cmd)
            XCTAssertEqual(CLI.stopForArguments(cmd, ["--clean", "-h"]), 0, cmd)
        }
    }

    func testOtherCommandsAreNotChecked() {
        XCTAssertNil(CLI.stopForArguments("status", ["--anything"]))
        XCTAssertNil(CLI.stopForArguments("route", ["--help"]))
    }
}
