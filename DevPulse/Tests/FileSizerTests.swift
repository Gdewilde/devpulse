import XCTest
@testable import DevPulse

/// Clone-aware sizes, measured on the real (APFS) disk.
final class FileSizerTests: XCTestCase {
    private var dir: String!

    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + "filesizer-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func write(_ name: String, mb: Int) throws -> String {
        let path = dir + "/" + name
        var bytes = [UInt8](repeating: 0, count: mb * 1_048_576)
        for i in stride(from: 0, to: bytes.count, by: 4096) { bytes[i] = UInt8.random(in: 1...255) }
        try Data(bytes).write(to: URL(fileURLWithPath: path))
        return path
    }

    private func isAPFS() -> Bool {
        var fs = statfs()
        guard statfs(dir, &fs) == 0 else { return false }
        return withUnsafeBytes(of: fs.f_fstypename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) } == "apfs"
    }

    func testPlainFilesFreeWhatTheyUse() throws {
        _ = try write("a.bin", mb: 3)
        try FileManager.default.createDirectory(atPath: dir + "/sub", withIntermediateDirectories: true)
        _ = try write("sub/b.bin", mb: 2)
        let s = FileSizer.measure(dir)
        XCTAssertEqual(s.files, 2)
        XCTAssertEqual(s.usesMB, 5)
        XCTAssertEqual(s.freesMB, 5)
        XCTAssertEqual(s.unreadable, 0)
    }

    /// A clone of a file outside the folder: the folder uses 4 MB, frees 0.
    func testCloneFreesNothing() throws {
        try XCTSkipUnless(isAPFS(), "needs APFS")
        let original = try write("original.bin", mb: 4)
        try FileManager.default.createDirectory(atPath: dir + "/copies", withIntermediateDirectories: true)
        XCTAssertEqual(clonefile(original, dir + "/copies/clone.bin", 0), 0)
        let s = FileSizer.measure(dir + "/copies")
        XCTAssertEqual(s.usesMB, 4)
        XCTAssertEqual(s.freesMB, 0)
        XCTAssertEqual(s.sharedMB, 4)
        // The file itself, by path.
        XCTAssertEqual(FileSizer.measure(dir + "/copies/clone.bin").freesMB, 0)
        XCTAssertEqual(FileSizer.measure(original).usesMB, 4)
    }

    func testHardLinkFreesNothing() throws {
        let original = try write("original.bin", mb: 2)
        try FileManager.default.createDirectory(atPath: dir + "/links", withIntermediateDirectories: true)
        XCTAssertEqual(link(original, dir + "/links/link.bin"), 0)
        let s = FileSizer.measure(dir + "/links")
        XCTAssertEqual(s.usesMB, 2)
        XCTAssertEqual(s.freesMB, 0)
    }

    func testSymlinkNotFollowed() throws {
        _ = try write("big.bin", mb: 3)
        try FileManager.default.createDirectory(atPath: dir + "/l", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: dir + "/l/to-big", withDestinationPath: dir + "/big.bin")
        try FileManager.default.createSymbolicLink(atPath: dir + "/l/to-dir", withDestinationPath: dir)
        let s = FileSizer.measure(dir + "/l")
        XCTAssertEqual(s.usesMB, 0)
        XCTAssertEqual(s.files, 2)
    }

    func testManyEntriesNeedMoreThanOneBuffer() throws {
        // Long names fill the 128 KB buffer several times.
        let long = String(repeating: "x", count: 200)
        for i in 0..<1500 {
            FileManager.default.createFile(atPath: "\(dir!)/\(long)-\(i)", contents: Data([1]))
        }
        XCTAssertEqual(FileSizer.measure(dir).files, 1500)
    }

    func testMissingPathIsEmpty() {
        XCTAssertEqual(FileSizer.measure(dir + "/nope"), SpaceUse())
    }
}
