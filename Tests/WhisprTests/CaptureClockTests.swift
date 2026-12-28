import Testing
import WhisprCore

@Test func tracksShareOriginAndPreserveMissingTime() throws {
    let clock = try CaptureClock(startUS: 50_000)
    #expect(clock.position(of: 49_999) == nil)
    #expect(clock.position(of: 50_000) == 0)
    #expect(clock.position(of: 450_000) == 400_000)
    // A missing second of audio is not a deliberate pause.
    #expect(clock.position(of: 1_450_000) == 1_400_000)
}

@Test func lateCallbacksAndPauseBoundaries() throws {
    var clock = try CaptureClock(startUS: 100)
    try clock.pause(at: 120)
    #expect(clock.position(of: 119) == 19)
    #expect(clock.position(of: 120) == nil)
    try clock.resume(at: 160)
    try clock.pause(at: 170)
    try clock.resume(at: 180)
    #expect(clock.position(of: 119) == 19)
    #expect(clock.position(of: 159) == nil)
    #expect(clock.position(of: 160) == 20)
    #expect(clock.position(of: 170) == nil)
    #expect(clock.position(of: 180) == 30)
    let total = try clock.stop(at: 200)
    #expect(total == 50)
    #expect(clock.position(of: 200) == nil)
    #expect(clock.position(of: 199) == 49)
}

@Test func stopWhilePausedNeverExtendsRecording() throws {
    var clock = try CaptureClock(startUS: 0)
    try clock.pause(at: 22)
    let first = try clock.stop(at: 100)
    let again = try clock.stop(at: 1_000)
    #expect(first == 22 && again == first)
    #expect(clock.position(of: 22) == nil)
    #expect(clock.phase == .stopped)
    #expect(throws: CaptureClock.ClockError.invalidTransition) { try clock.resume(at: 1001) }
}

@Test func invalidClockEventsAreRejectedBeforeMutation() throws {
    #expect(throws: CaptureClock.ClockError.invalidTimestamp) { try CaptureClock(startUS: -1) }
    var clock = try CaptureClock(startUS: 90)
    #expect(throws: CaptureClock.ClockError.invalidTransition) { try clock.resume(at: 100) }
    try clock.pause(at: 100)
    #expect(throws: CaptureClock.ClockError.invalidTimestamp) { try clock.resume(at: 99) }
    #expect(clock.phase == .paused)
    try clock.resume(at: 101)
    #expect(clock.position(of: 101) == 10)
}
