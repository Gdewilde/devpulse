import XCTest
@testable import DevPulse

/// A command that `CLI.run` knows but `CLI.subcommands` does not starts the
/// menu bar app when stdout is not a terminal, for example when an agent runs it.
final class CLISubcommandTests: XCTestCase {

    func testEveryCommandInRunIsASubcommand() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CLI.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "switch cmd {"))
        let end = try XCTUnwrap(source.range(of: "default:", range: start.upperBound..<source.endIndex))

        var commands: [String] = []
        for line in source[start.upperBound..<end.lowerBound].split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("case "), let colon = text.firstIndex(of: ":") else { continue }
            let parts = text[..<colon].components(separatedBy: "\"")
            commands += parts.enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
        }

        XCTAssertTrue(commands.contains("render-popover"))
        XCTAssertEqual(commands.filter { !CLI.subcommands.contains($0) }, [])
    }
}
