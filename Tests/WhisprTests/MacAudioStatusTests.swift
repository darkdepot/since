import Testing
import WhisprCore

@Test func denialWinsOverSamplesAndOnlyCodeOneMeansDenied() {
    for code: Int? in [nil, 0, 1, 2, 73] {
        let result = MacAudioStatus.evaluate(accessCode: code, nowUS: 10, originUS: 0,
                                             lastPacketEndUS: 10, receivedSamples: true, nonzero: true, playingSinceUS: nil)
        #expect(result == (code == 1 ? .denied : .sound))
    }
}

@Test func absoluteTimeoutsDoNotTurnAbsentBuffersIntoSilence() {
    func status(_ now: Int64, _ last: Int64?, samples: Bool = false) -> MacAudioStatus {
        .evaluate(accessCode: 0, nowUS: now, originUS: 100, lastPacketEndUS: last,
                  receivedSamples: samples, nonzero: false, playingSinceUS: 100)
    }
    #expect(status(3_000_099, nil) == .waiting)
    #expect(status(3_000_100, nil) == .noData(sinceUS: 100))
    #expect(status(4_999_999, 3_000_000) == .waiting)
    #expect(status(5_000_000, 3_000_000) == .noData(sinceUS: 3_000_000))
    #expect(status(100, 100, samples: true) == .silence)
    #expect(status(120_000_100, 120_000_100, samples: true) == .silence)
}

@Test func idleOutputAndPlaybackStartingAfterSilence() {
    for last: Int64? in [nil, 10_000_000] {
        func status(_ now: Int64, since: Int64?) -> MacAudioStatus {
            .evaluate(accessCode: 0, nowUS: now, originUS: 0, lastPacketEndUS: last,
                      receivedSamples: false, nonzero: false, playingSinceUS: since)
        }
        #expect(status(120_000_000, since: nil) == .silence)
        let deadline: Int64 = last == nil ? 123_000_000 : 122_000_000
        #expect(status(deadline - 1, since: 120_000_000) == .waiting)
        #expect(status(deadline, since: 120_000_000) == .noData(sinceUS: 120_000_000))
    }
}
