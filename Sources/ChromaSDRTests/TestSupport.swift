import Foundation
import Darwin

public struct TestFailure: Error, CustomStringConvertible, Sendable {
    public let description: String

    public init(_ description: String) {
        self.description = description
    }
}

public struct TestCase: Sendable {
    public let name: String
    public let body: @Sendable () async throws -> Void

    public init(name: String, body: @escaping @Sendable () async throws -> Void) {
        self.name = name
        self.body = body
    }
}

@discardableResult
public func runTests(_ cases: [TestCase]) async -> Int {
    setbuf(stdout, nil)
    setbuf(stderr, nil)
    var failures = 0

    for testCase in cases {
        do {
            try await testCase.body()
            print("PASS \(testCase.name)")
        } catch {
            failures += 1
            print("FAIL \(testCase.name): \(error)")
        }
    }

    print("\(cases.count - failures)/\(cases.count) tests passed")
    return failures
}

public func expect(_ condition: @autoclosure () -> Bool, _ message: String = "Expectation failed") throws {
    if !condition() {
        throw TestFailure(message)
    }
}

public func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "Values differ") throws {
    if actual != expected {
        throw TestFailure("\(message): actual=\(actual), expected=\(expected)")
    }
}

public func expectNear(_ actual: Double, _ expected: Double, tolerance: Double, _ message: String = "Values differ") throws {
    if abs(actual - expected) > tolerance {
        throw TestFailure("\(message): actual=\(actual), expected=\(expected), tolerance=\(tolerance)")
    }
}
