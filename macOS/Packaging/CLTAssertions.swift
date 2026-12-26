// Test-only XCTest subset for Command Line Tools installations. Compiled by
// test.sh in an isolated temporary directory, never linked into either app.
@_exported import Foundation

open class XCTestCase {
    public init() {}
}

private let failureLock = NSLock()
private var failures = 0
private struct UnwrapFailure: Error {}

public func XCTFail(_ message: String = "", file: StaticString = #fileID, line: UInt = #line) {
    failureLock.withLock {
        failures += 1
        print("  \(file):\(line)  \(message.isEmpty ? "assertion failed" : message)")
    }
}

public func XCTAssertTrue(_ value: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "",
                          file: StaticString = #fileID, line: UInt = #line) {
    do {
        if try !value() { XCTFail(message(), file: file, line: line) }
    } catch { XCTFail("unexpected error: \(error)", file: file, line: line) }
}

public func XCTAssertFalse(_ value: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "",
                           file: StaticString = #fileID, line: UInt = #line) {
    XCTAssertTrue(try !value(), message(), file: file, line: line)
}

public func XCTAssertEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
                                          _ message: @autoclosure () -> String = "",
                                          file: StaticString = #fileID, line: UInt = #line) {
    XCTAssertTrue(try a() == b(), message(), file: file, line: line)
}

public func XCTAssertNotEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
                                             _ message: @autoclosure () -> String = "",
                                             file: StaticString = #fileID, line: UInt = #line) {
    XCTAssertTrue(try a() != b(), message(), file: file, line: line)
}

public func XCTAssertNil<T>(_ value: @autoclosure () throws -> T?, _ message: @autoclosure () -> String = "",
                            file: StaticString = #fileID, line: UInt = #line) {
    XCTAssertTrue(try value() == nil, message(), file: file, line: line)
}

public func XCTAssertNotNil<T>(_ value: @autoclosure () throws -> T?, _ message: @autoclosure () -> String = "",
                               file: StaticString = #fileID, line: UInt = #line) {
    XCTAssertTrue(try value() != nil, message(), file: file, line: line)
}

public func XCTAssertThrowsError<T>(_ value: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "",
                                    file: StaticString = #fileID, line: UInt = #line,
                                    _ inspect: (Error) -> Void = { _ in }) {
    do { _ = try value(); XCTFail(message(), file: file, line: line) }
    catch { inspect(error) }
}

public func XCTAssertNoThrow<T>(_ value: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "",
                                file: StaticString = #fileID, line: UInt = #line) {
    do { _ = try value() }
    catch { XCTFail("unexpected error: \(error) \(message())", file: file, line: line) }
}

public func XCTUnwrap<T>(_ value: @autoclosure () throws -> T?, _ message: @autoclosure () -> String = "",
                         file: StaticString = #fileID, line: UInt = #line) throws -> T {
    guard let result = try value() else {
        XCTFail(message(), file: file, line: line)
        throw UnwrapFailure()
    }
    return result
}

public func runCLTTests(_ tests: [(String, () async throws -> Void)]) async {
    var failed = 0
    for (name, test) in tests {
        let before = failureLock.withLock { failures }
        do { try await test() } catch { XCTFail("\(name) threw \(error)") }
        let ok = failureLock.withLock { failures } == before
        if !ok { failed += 1 }
        print("\(ok ? "PASS" : "FAIL") \(name)")
    }
    print("Executed \(tests.count) tests, \(failed) failed.")
    if failed != 0 || tests.isEmpty { exit(1) }
}
