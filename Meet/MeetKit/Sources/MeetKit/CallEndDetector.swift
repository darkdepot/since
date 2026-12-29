import Foundation

/// One instance per capture. Only the release timestamp for diagnostics uses wall time.
struct CallEndDetector {
    typealias Instant = SuspendingClock.Instant

    /// Ten quiet minutes stop a forgotten recording: nine to ask, one to answer.
    static let quietSeconds = 540
    /// Short noises within the quiet stretch, 5% of it.
    static let audibleAllowance = 27
    static let answerSeconds = 60

    struct Question: Equatable {
        enum Reason: Equatable {
            case microphone(MicrophoneApplication, released: Date)
            case silence
        }

        let id = UUID()
        var reason: Reason
        fileprivate(set) var asked: Instant
        var deadline: Instant { asked + .seconds(CallEndDetector.answerSeconds) }

        func remaining(at now: Instant) -> Int {
            guard now < deadline else { return 0 }
            let time = (deadline - now).components
            return Int(time.seconds) + (time.attoseconds > 0 ? 1 : 0)
        }
    }

    private(set) var question: Question?
    private(set) var application: MicrophoneApplication?
    private var seen = false
    private var release: (time: Duration, date: Date)?
    private var activity = MicrophoneActivity()
    private var outputBundleIDs: Set<String> = []
    private var silence: SilenceWindow

    init(start: Instant, application: MicrophoneApplication? = nil) {
        self.application = application
        silence = SilenceWindow(start: start)
    }

    private func isActive(_ application: MicrophoneApplication) -> Bool {
        activity.contains(application)
            || (seen && MicrophoneActivity.callApps.contains(application.bundleID)
                && outputBundleIDs.contains(application.bundleID))
    }

    mutating func read(_ sample: MicrophoneSample, at now: Instant, date: Date = Date()) {
        activity.read(sample, at: now)
        guard case .applications(_, let output) = sample, activity.available else { return }
        outputBundleIDs = Set(output.map(\.bundleID))
        if application == nil { application = activity.qualified.first }
        guard let application else { return }
        if activity.contains(application) { seen = true }
        if isActive(application) {
            if release != nil, question != nil { dismiss(at: now) }
            release = nil
        } else if seen {
            if release == nil { release = (activity.observed, date) }
            if let release, activity.observed - release.time >= MicrophoneActivity.releaseDelay {
                let reason = Question.Reason.microphone(application, released: release.date)
                if question == nil {
                    question = Question(reason: reason, asked: now)
                } else {
                    question?.reason = reason
                }
            }
        }
    }

    mutating func keep(at now: Instant) {
        // Only a confirmed absence clears the call. The next read applies the
        // usual seven-second rule with each holder's uninterrupted history.
        if activity.available, let application, !isActive(application) {
            self.application = nil
            seen = false
        }
        restart(at: now)
    }

    /// Turning automatic stop back on gives the open question a full answer time.
    mutating func renewQuestion(at now: Instant) {
        question?.asked = now
    }

    mutating func restart(at now: Instant) {
        release = nil
        dismiss(at: now)
    }

    private mutating func dismiss(at now: Instant) {
        question = nil
        silence = SilenceWindow(start: now)
    }

    mutating func meter(_ reading: RecordingMeter, at now: Instant) {
        guard question == nil || question?.reason == .silence else { return }
        let resumed = silence.paused && !reading.paused
        silence.record(reading, at: now)
        // Resume always restarts the count, even before the window fills.
        if resumed {
            dismiss(at: now)
            silence.record(reading, at: now)
        } else if question != nil {
            if silence.audibleStreak >= 3 { dismiss(at: now) }
        } else if silence.quiet {
            question = Question(reason: .silence, asked: now)
            silence.audibleStreak = 0
        }
    }
}

/// The existing meter reports the louder linear peak of the two inputs.
/// Keep one flag per completed second, including time spent paused.
private struct SilenceWindow {
    private static let threshold = pow(10.0, -30.0 / 20)
    private var seconds = [Bool](repeating: false, count: CallEndDetector.quietSeconds)
    private var index = 0
    private var filled = false
    private var audibleCount = 0
    private var audible = false
    private var start: SuspendingClock.Instant
    private(set) var paused = false
    var audibleStreak = 0
    var quiet: Bool { filled && audibleCount <= CallEndDetector.audibleAllowance }

    init(start: SuspendingClock.Instant) { self.start = start }

    mutating func record(_ reading: RecordingMeter, at now: SuspendingClock.Instant) {
        let elapsed = Int((now - start).components.seconds)
        if elapsed > 0 {
            start += .seconds(elapsed)
            for _ in 0..<min(elapsed, seconds.count + 1) {
                if seconds[index] { audibleCount -= 1 }
                seconds[index] = audible
                if audible { audibleCount += 1 }
                audibleStreak = audible ? audibleStreak + 1 : 0
                index = (index + 1) % seconds.count
                if index == 0 { filled = true }
                audible = false
            }
        }
        paused = reading.paused
        if !paused && reading.level >= Self.threshold { audible = true }
    }
}
