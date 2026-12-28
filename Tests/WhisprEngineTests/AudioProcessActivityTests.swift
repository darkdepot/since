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
