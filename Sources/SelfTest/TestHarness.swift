import Foundation

/// Minimal test registry. Each test is a named closure that calls `check`.
final class TestRunner {
    private(set) var passed = 0
    private(set) var failed = 0
    private var current = ""
    private var failures: [String] = []

    func check(_ cond: Bool, _ message: @autoclosure () -> String = "", line: Int = #line) {
        if cond { passed += 1 } else {
            failed += 1
            failures.append("FAIL [\(current)] line \(line) \(message())")
        }
    }

    func test(_ name: String, _ body: () -> Void) {
        current = name
        if CommandLine.arguments.contains("--trace") { FileHandle.standardError.write(Data((name + "\n").utf8)) }
        body()
    }

    func report() -> Bool {
        for f in failures { print(f) }
        print("tests: \(passed) checks passed, \(failed) failed")
        return failed == 0
    }
}

typealias SelfTestSuite = (TestRunner) -> Void
var registeredSuites: [(String, SelfTestSuite)] = []
