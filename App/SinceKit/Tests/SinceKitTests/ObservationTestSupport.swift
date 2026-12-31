import XCTest
import Observation

/// Every change of an `@Observable` read, recorded synchronously. Observation calls
/// back just before a new value is stored, so each callback sees the value being
/// replaced; the new values are those plus the current one. Equal assignments are
/// not changes (the macro skips them), unlike `@Published`.
@MainActor final class ObservedValues<Value> {
    private let read: @MainActor () -> Value
    private let willChange: (@MainActor (Value) -> Void)?
    private var replaced: [Value] = []
    private var cancelled = false
    /// `willChange` gets the old value at the moment of each change.
    init(_ read: @escaping @MainActor () -> Value, willChange: (@MainActor (Value) -> Void)? = nil) {
        self.read = read; self.willChange = willChange
        arm()
    }
    /// How many times the read changed since `init`.
    var changeCount: Int { replaced.count }
    /// The new values in order, as a Combine sink after `dropFirst()` received them.
    var values: [Value] { replaced.isEmpty ? [] : Array(replaced.dropFirst()) + [read()] }
    func cancel() { cancelled = true }
    private func arm() {
        withObservationTracking { _ = read() } onChange: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.cancelled else { return }
                let old = self.read()
                self.replaced.append(old)
                self.willChange?(old)
                self.arm()
            }
        }
    }
}

extension XCTestCase {
    /// Fulfilled once `condition` holds: checked now and after each change of what it reads.
    @MainActor func expectation(description: String, until condition: @escaping @MainActor () -> Bool) -> XCTestExpectation {
        observedExpectation(description, until: condition)
    }
}

/// Fulfilled once `condition` holds: checked now and after each change of what it reads.
@MainActor func observedExpectation(_ description: String, until condition: @escaping @MainActor () -> Bool) -> XCTestExpectation {
    let expectation = XCTestExpectation(description: description)
    ObservedCondition(condition) { expectation.fulfill() }.check()
    return expectation
}

/// Re-checks a condition on the main queue after each change it observed (the value
/// is stored after the change callback returns).
@MainActor private final class ObservedCondition {
    private let condition: @MainActor () -> Bool
    private let met: @MainActor () -> Void
    init(_ condition: @escaping @MainActor () -> Bool, met: @escaping @MainActor () -> Void) { self.condition = condition; self.met = met }
    private var done = false
    func check() {
        guard !done else { return }
        var holds = false
        withObservationTracking { holds = condition() } onChange: {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.check() } }
        }
        if holds { done = true; met() }
    }
}
