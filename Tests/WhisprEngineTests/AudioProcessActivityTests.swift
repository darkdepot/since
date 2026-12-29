import CoreAudio
import Darwin
import Testing
@testable import WhisprCapture

@Test func parentLookupAlsoWorksForProcessesOutsideTheAudioList() {
    #expect(AudioProcessActivity.parentPID(of: getpid()) == getppid())
    #expect(AudioProcessActivity.parentPID(of: -1) == nil)
}

@Test func disappearingAudioObjectReplacesTheWholeSnapshotOnce() throws {
    var lists = 0
    let current = try AudioProcessActivity.read(processes: {
        lists += 1
        return lists == 1 ? [7, 8] : [7, 9]
    }) { object in
        if object == 8 { throw ProbeFailure("gone", kAudioHardwareBadObjectError) }
        return AudioProcessActivity(pid: pid_t(object), parentPID: 1, bundleID: "", isRunningInput: lists == 2)
    }
    #expect(lists == 2)
    #expect(current.map(\.pid) == [7, 9])
    #expect(current.map(\.isRunningInput) == [true, true])
}

@Test func repeatedObjectLossOrOtherReadErrorsNeverProduceAnEmptySnapshot() {
    for status in [kAudioHardwareBadObjectError, kAudioHardwareUnspecifiedError] {
        var lists = 0
        #expect(throws: ProbeFailure.self) {
            try AudioProcessActivity.read(processes: {
                lists += 1
                return [8]
            }) { _ in throw ProbeFailure("unreadable", status) }
        }
        #expect(lists == (status == kAudioHardwareBadObjectError ? 2 : 1))
    }
}

@Test func outputOnlyProcessIsCapturedInTheSameSnapshot() throws {
    let current = try AudioProcessActivity.read(processes: { [10, 11] }) { object in
        try AudioProcessActivity.readProcess(
            object,
            pid: { pid_t($0) },
            bundleID: { $0 == 10 ? "com.hnc.Discord.helper" : "com.example.idle" },
            parentPID: { $0 == 10 ? 42 : 1 },
            isRunningInput: { _ in false },
            isRunningOutput: { $0 == 10 }
        )
    }
    #expect(current == [
        AudioProcessActivity(pid: 10, parentPID: 42, bundleID: "com.hnc.Discord.helper",
                             isRunningInput: false, isRunningOutput: true),
        AudioProcessActivity(pid: 11, parentPID: 1, bundleID: "com.example.idle",
                             isRunningInput: false, isRunningOutput: false)
    ])
}

@Test func outputReadFailureFallsBackToFalseWithoutBreakingInput() throws {
    for status in [kAudioHardwareUnknownPropertyError, kAudioHardwareUnspecifiedError, kAudioHardwareBadObjectError] {
        let current = try AudioProcessActivity.read(processes: { [20] }) { object in
            try AudioProcessActivity.readProcess(
                object,
                pid: { pid_t($0) },
                bundleID: { _ in "com.hnc.Discord" },
                parentPID: { _ in 1 },
                isRunningInput: { _ in true },
                isRunningOutput: { _ in throw ProbeFailure("output", status) }
            )
        }
        #expect(current == [
            AudioProcessActivity(pid: 20, parentPID: 1, bundleID: "com.hnc.Discord",
                                 isRunningInput: true, isRunningOutput: false)
        ])
    }
}
