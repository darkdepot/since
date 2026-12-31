import Foundation
import Testing
@testable import WhisprAnalysis
import WhisprCore
import WhisprMeetings

@Test func speechPaddingClipsBothOverlappingSpeakersAndKeepsShortSpeech() {
    let voice = [Activity(group: 2, span: Span(0, 2_000_000)!),
                 Activity(group: 4, span: Span(340_000, 710_000)!),
                 Activity(group: 3, span: Span(800_000, 900_000)!)]
    let speech = [Span(300_000, 350_000)!, Span(450_000, 500_000)!, Span(1_400_000, 1_450_000)!]
    let result = SpeechActivityFilter.clip(voice, to: speech)
    #expect(result.map(\.group) == [2, 2, 4])
    #expect(result.map(\.span) == [Span(200_000, 600_000)!, Span(1_300_000, 1_550_000)!, Span(340_000, 600_000)!])
    #expect(SpeechActivityFilter.clip(voice, to: []).isEmpty)
}

@Test func eachTenMillisecondFrameKeepsOnlyTheMostConfidentVoice() {
    // Three fictional voices, frame-major. Each block lasts 0.3 s, longer than the 0.2 s minimum.
    let blocks: [[Float]] = [[0.9, 0.6, 0.1],  // both sound, the first is surer
                             [0.6, 0.9, 0.1],  // both sound, the second is surer
                             [0.1, 0.1, 0.7],  // one voice
                             [0.4, 0.4, 0.5],  // nobody above the 0.5 threshold
                             [0.7, 0.7, 0.1]]  // a tie keeps the lower index
    let probabilities = blocks.flatMap { Array(repeating: $0, count: 30).flatMap { $0 } }
    let segments = LocalDiarizer.segments(probabilities: probabilities, voices: 3)
    let frames = segments.map { [$0.speakerIndex, Int(($0.startSeconds * 100).rounded()), Int(($0.endSeconds * 100).rounded())] }
    #expect(frames == [[0, 0, 30], [1, 30, 60], [2, 60, 90], [0, 120, 150]])

    // The word inside the second block goes to the surer voice, not to the voice that spoke first.
    let activity = segments.map {
        Activity(group: $0.speakerIndex + 1, span: Span(Int64(($0.startSeconds * 1e6).rounded()), Int64(($0.endSeconds * 1e6).rounded()))!)
    }
    #expect(Attribution.remoteSpeaker(for: Span(350_000, 550_000)!, candidates: activity) == .remote(2))
}
