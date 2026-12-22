// A small stand-in for XCTest, for Macs with only the Command Line Tools.
// The Command Line Tools have no XCTest, so `swift test` fails there.
// scripts/test.sh builds the tests against this module instead.
// It has only the parts of XCTest that the DevPulse tests use.

@_exported import Foundation

public struct XCTestFailure {
    public let test: String
    public let message: String
    public let file: String
    public let line: UInt
}

public enum XCTestRun {
    public static var current = ""
    public static var failures: [XCTestFailure] = []
    public static var skipped: [String] = []

    static func fail(_ message: String, _ file: StaticString, _ line: UInt) {
        failures.append(XCTestFailure(test: current, message: message,
                                      file: "\(file)", line: line))
    }
}

public struct XCTUnwrapError: Error, CustomStringConvertible {
    public let description: String
}

open class XCTestCase {
    public required init() {}
    open func setUp() {}
    open func tearDown() {}
    open func setUpWithError() throws {}
    open func tearDownWithError() throws {}
}

/// Thrown by XCTSkip, XCTSkipIf and XCTSkipUnless: the test is skipped, not failed.
public struct XCTSkip: Error, CustomStringConvertible {
    public let description: String
    public init(_ message: String = "") { description = message }
}

public func XCTSkipIf(_ expression: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "",
                      file: StaticString = #filePath, line: UInt = #line) throws {
    if try expression() { throw XCTSkip(message()) }
}

public func XCTSkipUnless(_ expression: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "",
                          file: StaticString = #filePath, line: UInt = #line) throws {
    if try !expression() { throw XCTSkip(message()) }
}

private func describe(_ message: @autoclosure () -> String) -> String {
    let m = message()
    return m.isEmpty ? "" : " — \(m)"
}

public func XCTFail(_ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTestRun.fail("failed\(describe(message))", file, line)
}

public func XCTAssertTrue(_ expression: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "",
                          file: StaticString = #filePath, line: UInt = #line) {
    do {
        if try !expression() { XCTestRun.fail("XCTAssertTrue failed\(describe(message()))", file, line) }
    } catch { XCTestRun.fail("XCTAssertTrue threw \(error)", file, line) }
}

public func XCTAssertFalse(_ expression: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "",
                           file: StaticString = #filePath, line: UInt = #line) {
    do {
        if try expression() { XCTestRun.fail("XCTAssertFalse failed\(describe(message()))", file, line) }
    } catch { XCTestRun.fail("XCTAssertFalse threw \(error)", file, line) }
}

public func XCTAssert(_ expression: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "",
                      file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(try expression(), message(), file: file, line: line)
}

public func XCTAssertEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
                                         _ message: @autoclosure () -> String = "",
                                         file: StaticString = #filePath, line: UInt = #line) {
    do {
        let x = try a(), y = try b()
        if x != y { XCTestRun.fail("XCTAssertEqual failed: (\(x)) is not equal to (\(y))\(describe(message()))", file, line) }
    } catch { XCTestRun.fail("XCTAssertEqual threw \(error)", file, line) }
}

public func XCTAssertEqual<T: FloatingPoint>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
                                             accuracy: T, _ message: @autoclosure () -> String = "",
                                             file: StaticString = #filePath, line: UInt = #line) {
    do {
        let x = try a(), y = try b()
        if abs(x - y) > accuracy { XCTestRun.fail("XCTAssertEqual failed: (\(x)) is not equal to (\(y)) +/- \(accuracy)\(describe(message()))", file, line) }
    } catch { XCTestRun.fail("XCTAssertEqual threw \(error)", file, line) }
}

public func XCTAssertNotEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
                                            _ message: @autoclosure () -> String = "",
                                            file: StaticString = #filePath, line: UInt = #line) {
    do {
        let x = try a(), y = try b()
        if x == y { XCTestRun.fail("XCTAssertNotEqual failed: (\(x)) is equal to (\(y))\(describe(message()))", file, line) }
    } catch { XCTestRun.fail("XCTAssertNotEqual threw \(error)", file, line) }
}

public func XCTAssertNil(_ expression: @autoclosure () throws -> Any?, _ message: @autoclosure () -> String = "",
                         file: StaticString = #filePath, line: UInt = #line) {
    do {
        if let v = try expression() { XCTestRun.fail("XCTAssertNil failed: \"\(v)\"\(describe(message()))", file, line) }
    } catch { XCTestRun.fail("XCTAssertNil threw \(error)", file, line) }
}

public func XCTAssertNotNil(_ expression: @autoclosure () throws -> Any?, _ message: @autoclosure () -> String = "",
                            file: StaticString = #filePath, line: UInt = #line) {
    do {
        if try expression() == nil { XCTestRun.fail("XCTAssertNotNil failed\(describe(message()))", file, line) }
    } catch { XCTestRun.fail("XCTAssertNotNil threw \(error)", file, line) }
}

private func compare<T: Comparable>(_ name: String, _ a: () throws -> T, _ b: () throws -> T,
                                    _ ok: (T, T) -> Bool, _ op: String, _ message: String,
                                    _ file: StaticString, _ line: UInt) {
    do {
        let x = try a(), y = try b()
        if !ok(x, y) { XCTestRun.fail("\(name) failed: (\(x)) is not \(op) (\(y))\(message.isEmpty ? "" : " — \(message)")", file, line) }
    } catch { XCTestRun.fail("\(name) threw \(error)", file, line) }
}

public func XCTAssertGreaterThan<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
                                                _ message: @autoclosure () -> String = "",
                                                file: StaticString = #filePath, line: UInt = #line) {
    compare("XCTAssertGreaterThan", a, b, >, "greater than", message(), file, line)
}

public func XCTAssertGreaterThanOrEqual<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
                                                       _ message: @autoclosure () -> String = "",
                                                       file: StaticString = #filePath, line: UInt = #line) {
    compare("XCTAssertGreaterThanOrEqual", a, b, >=, "greater than or equal to", message(), file, line)
}

public func XCTAssertLessThan<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
                                             _ message: @autoclosure () -> String = "",
                                             file: StaticString = #filePath, line: UInt = #line) {
    compare("XCTAssertLessThan", a, b, <, "less than", message(), file, line)
}

public func XCTAssertLessThanOrEqual<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
                                                    _ message: @autoclosure () -> String = "",
                                                    file: StaticString = #filePath, line: UInt = #line) {
    compare("XCTAssertLessThanOrEqual", a, b, <=, "less than or equal to", message(), file, line)
}

public func XCTUnwrap<T>(_ expression: @autoclosure () throws -> T?, _ message: @autoclosure () -> String = "",
                         file: StaticString = #filePath, line: UInt = #line) throws -> T {
    if let v = try expression() { return v }
    let text = "XCTUnwrap failed: expected non-nil value\(describe(message()))"
    XCTestRun.fail(text, file, line)
    throw XCTUnwrapError(description: text)
}

/// Run one test on a new instance, as XCTest does.
public func XCTRunTest<T: XCTestCase>(_ type: T.Type, _ name: String, _ body: (T) throws -> Void) {
    XCTestRun.current = "\(T.self).\(name)"
    let t = T()
    t.setUp()
    do {
        try t.setUpWithError()
        try body(t)
    } catch is XCTUnwrapError {
    } catch let skip as XCTSkip {
        XCTestRun.skipped.append("\(T.self).\(name): \(skip.description)")
    } catch { XCTestRun.fail("threw \(error)", #filePath, #line) }
    do { try t.tearDownWithError() } catch { XCTestRun.fail("tearDown threw \(error)", #filePath, #line) }
    t.tearDown()
}
