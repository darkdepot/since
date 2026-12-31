import Foundation
import Observation
import WhisprCore
import WhisprMeetings

/// The entry that opened «Trim or split»: it sets the first boundary and the leading action.
enum TrimEntry: Equatable, Sendable {
    /// «New meeting starts here» on a line.
    case newMeeting(line: String)
    /// «Cut everything before» on a line.
    case cutBefore(line: String)
    /// «Cut everything after» on a line: the line stays whole.
    case cutAfter(line: String)
    /// The «<n> min of silence» divider.
    case silence(Span)
    /// «Trim or split…» in the «…» menu.
    case menu
}

enum TrimAction: Equatable, Sendable { case split, cutBefore, cutAfter }

/// Whether an entry shows, and whether it opens the window (O1: grey with the reason on hover).
enum TrimAvailability: Equatable, Sendable {
    /// Voice references and cards without a recording have no entry at all.
    case hidden
    case available
    /// Nil reason while the recording's facts are still being read.
    case unavailable(String?)

    var shown: Bool { self != .hidden }
    var enabled: Bool { self == .available }
    var reason: String? { if case .unavailable(let reason) = self { reason } else { nil } }
}

/// The engine's facts about the open recording, read once per recording, status and edit.
enum TrimSourceState: Equatable, Sendable {
    case loading
    /// The engine has no such recording.
    case missing
    /// Synced from another Mac: trim and split stay hidden until K2 (U13).
    case received
    case loaded(RecordingEditSource)
}

enum TrimRules {
    static let foreignReason = "Only recordings made on this Mac can be trimmed or split."
    static let recordingReason = "Stop recording before trimming or splitting it."
    static let audioMissingReason = "The audio of this recording isn’t on this Mac."
    static let libraryReason = "Recording library unavailable"
    /// Minimum silence duration (5 minutes) before showing a silence divider.
    static let silenceMinimumUS: Int64 = 300_000_000
    /// The window's wave (screen 02: 156 bars).
    static let waveBins = 156
    static let listenUS: Int64 = 5_000_000

    /// Requires an own recording on this Mac with its audio, recording and processing finished,
    /// not being recorded now; voice references and synced received recordings have no entry.
    /// `continuing`: why a «Continue» of this meeting blocks it (recorded now or still being joined).
    static func availability(recording: MeetNoteSummary?, recordingID: UUID?, source: TrimSourceState?,
                             continuing: String?, libraryReady: Bool, editing: Bool,
                             receivedMeetingEditsEnabled: Bool = ItemSync.enabled) -> TrimAvailability {
        guard let recording else { return .hidden }
        if recording.isReceivedSync && !receivedMeetingEditsEnabled { return .hidden }
        guard recordingID != nil else { return .unavailable(foreignReason) }
        if case .received = source, !receivedMeetingEditsEnabled { return .hidden }
        if case .loaded(let facts) = source, facts.voiceReference { return .hidden }
        if let continuing { return .unavailable(continuing) }
        if recording.transcriptStatus == .recording { return .unavailable(recordingReason) }
        guard libraryReady else { return .unavailable(libraryReason) }
        guard recording.transcriptStatus == .ready else { return .unavailable(MeetingRecording.processingReason) }
        switch source {
        case nil, .loading?: return .unavailable(nil)
        case .missing?: return .unavailable(audioMissingReason)
        case .received?: return .hidden
        case .loaded(let facts)?:
            guard facts.ready else { return .unavailable(MeetingRecording.processingReason) }
            guard facts.audioOnDisk else { return .unavailable(audioMissingReason) }
        }
        if editing { return .unavailable(MeetDatabase.editInProgress) }
        return .available
    }

    /// A line's start for «New meeting starts here» and «Cut everything before», its end for
    /// «Cut everything after», the middle of the silence, or the middle of the longest silence
    /// (else of the recording) for the «…» menu.
    static func initialBoundary(_ entry: TrimEntry, lines: [TrimEditorModel.Line], silences: [Span], durationUS: Int64) -> Int64 {
        let boundary: Int64
        switch entry {
        case .newMeeting(let id), .cutBefore(let id):
            boundary = lines.first { $0.id == id }?.startUS ?? durationUS / 2
        case .cutAfter(let id):
            boundary = lines.first { $0.id == id }?.endUS ?? durationUS / 2
        case .silence(let span):
            boundary = span.startUS + span.durationUS / 2
        case .menu:
            let longest = silences.max { $0.durationUS < $1.durationUS }
            boundary = longest.map { $0.startUS + $0.durationUS / 2 } ?? durationUS / 2
        }
        return clamp(boundary, durationUS: durationUS)
    }

    /// The boundary stays on the recording; a cut at either end has nothing to remove on that side.
    static func clamp(_ cut: Int64, durationUS: Int64) -> Int64 {
        min(max(cut, 0), max(0, durationUS))
    }

    static func leading(_ entry: TrimEntry) -> TrimAction {
        switch entry {
        case .cutBefore: .cutBefore
        case .cutAfter: .cutAfter
        case .newMeeting, .silence, .menu: .split
        }
    }
}

/// Time on the recording's own timeline, not the calendar: «0:00», «42:21», «1:24:46».
enum TrimTime {
    static func text(_ us: Int64) -> String {
        let total = max(0, us) / 1_000_000
        let hours = total / 3600, minutes = total / 60 % 60, seconds = total % 60
        return hours > 0 ? String(format: "%lld:%02lld:%02lld", hours, minutes, seconds)
            : String(format: "%lld:%02lld", minutes, seconds)
    }

    /// The transcript divider: «17 min of silence».
    static func silence(_ span: Span) -> String {
        "\(max(1, Int((Double(span.durationUS) / 60_000_000).rounded()))) min of silence"
    }
}

/// The open «Trim or split» window (screens 02–07). Nothing changes until an action is confirmed.
@MainActor @Observable final class TrimEditorModel {
    struct Line: Equatable, Sendable, Identifiable {
        struct Word: Equatable, Sendable {
            let startUS: Int64
            let text: String
        }
        let id: String
        let startUS: Int64
        let endUS: Int64
        let speaker: String
        let text: String
        var channel: Channel = .remote
        /// The engine's words of this line; a cut inside the line keeps the words that start before it.
        var words: [Word] = []
    }

    /// `finishesLater`: the edit is saved but finishes when Meet reopens; nothing more is confirmed.
    enum Phase: Equatable { case editing, working(TrimAction), failed(TrimAction), finishesLater }
    enum Side: String { case before, after }

    /// What the two cards and the labels above the wave say (screens 02–05).
    enum Layout: Equatable {
        case split, cutBefore, cutAfter
        /// One side has no speech (screen 05): `emptyAfter` tells which.
        case blocked(emptyAfter: Bool)
    }

    static let splitFailed = "Couldn’t split. Speaker names didn’t carry over."
    static let splitFailedDetail = "The meeting is unchanged, nothing was lost."
    static let trimFailed = "Couldn't trim. Nothing changed."
    static let footer = "Cut parts stay on this Mac for 30 days, then deleted."
    static let splitting = "Nothing changes until both parts are ready."
    static let noSpeech = "No speech here, so it can’t become a meeting. Cut it instead."
    static let wordsMissing = "Couldn’t read this line’s words. Move the boundary between lines."

    let recordingID: UUID
    let title: String
    let source: RecordingEditSource
    private(set) var lines: [Line]
    let entry: TrimEntry
    private(set) var cutUS: Int64
    private(set) var wave: RecordingWave?
    private(set) var silences: [Span] = []
    private(set) var phase: Phase = .editing
    /// The «…» entry waits for the longest silence before its boundary can be confirmed.
    private(set) var boundaryReady: Bool
    /// The cards quote exact words only once they have loaded (or failed to), so nothing is confirmed before.
    private(set) var wordsReady = false
    /// The words failed to load: a boundary inside a line cannot show what stays.
    private(set) var wordsFailed = false
    /// Shown in the footer once: the window reloaded because the recording changed meanwhile.
    var notice: String?
    /// The window is leaving: it shows what it showed when it left and takes nothing more.
    private(set) var left = false
    @ObservationIgnored private var frozen: (playing: String?, error: String?, blocked: String?) = (nil, nil, nil)
    @ObservationIgnored private var moved = false
    /// Why nothing can be confirmed now, read live (this meeting is being recorded again).
    @ObservationIgnored var blockedReason: () -> String? = { nil }
    @ObservationIgnored var loadWords: () async throws -> [RecordingEditWord] = { [] }
    @ObservationIgnored private let load: () async throws -> (wave: RecordingWave, silences: [Span])
    @ObservationIgnored private let loadSilences: () async throws -> [Span]
    @ObservationIgnored private let commit: (TrimAction, Int64) async throws -> Void
    @ObservationIgnored var close: () -> Void = {}
    let player: RecordingPlayback
    @ObservationIgnored private let listen: (Side, Span) -> Void

    init(recordingID: UUID, title: String, source: RecordingEditSource, lines: [Line], entry: TrimEntry,
         player: RecordingPlayback,
         loadSilences: @escaping () async throws -> [Span],
         load: @escaping () async throws -> (wave: RecordingWave, silences: [Span]),
         listen: @escaping (Side, Span) -> Void,
         commit: @escaping (TrimAction, Int64) async throws -> Void) {
        self.recordingID = recordingID; self.title = title; self.source = source; self.lines = lines; self.entry = entry
        self.player = player; self.loadSilences = loadSilences; self.load = load; self.listen = listen; self.commit = commit
        cutUS = TrimRules.initialBoundary(entry, lines: lines, silences: [], durationUS: source.durationUS)
        boundaryReady = entry != .menu
    }

    /// Long silences first (the «…» entry stands on the longest), then the wave of both tracks.
    func start() async {
        if let found = try? await loadSilences(), !left {
            silences = found
            if entry == .menu, !moved {
                cutUS = TrimRules.initialBoundary(entry, lines: lines, silences: found, durationUS: source.durationUS)
            }
        }
        guard !left else { return }
        boundaryReady = true
        let words = try? await loadWords()
        guard !left else { return }
        if let words { attach(words) } else { wordsFailed = true }
        wordsReady = true
        if let loaded = try? await load(), !left { wave = loaded.wave }
    }

    /// Each word goes to the line of its channel whose span holds its start.
    func attach(_ words: [RecordingEditWord]) {
        lines = lines.map { line in
            var line = line
            line.words = words.filter { $0.channel == line.channel && $0.startUS >= line.startUS && $0.startUS < line.endUS }
                .map { Line.Word(startUS: $0.startUS, text: $0.text) }
            return line
        }
        wordsReady = true
        wordsFailed = false
    }

    /// Whether `action` can be confirmed at the current boundary.
    func canConfirm(_ action: TrimAction) -> Bool {
        guard !working, phase != .finishesLater, boundaryReady, wordsReady, !wordsMissingHere, shownBlockedReason == nil
        else { return false }
        switch action {
        case .split: return canSplit
        case .cutBefore: return cutUS > 0
        case .cutAfter: return cutUS < source.durationUS
        }
    }

    var working: Bool { if case .working = phase { true } else { false } }
    var speech: (before: Bool, after: Bool) { source.splitHasSpeech(at: cutUS) }
    var canSplit: Bool { speech.before && speech.after }
    /// The words failed to load and the boundary falls inside a line: which of its words stay is unknown.
    /// While they still load nothing is confirmed either (`wordsReady`), without this message.
    var wordsMissingHere: Bool { wordsFailed && lines.contains { $0.startUS < cutUS && cutUS < $0.endUS } }

    var layout: Layout {
        let speech = speech
        if !speech.after { return .blocked(emptyAfter: true) }
        if !speech.before { return .blocked(emptyAfter: false) }
        switch TrimRules.leading(entry) {
        case .split: return .split
        case .cutBefore: return .cutBefore
        case .cutAfter: return .cutAfter
        }
    }

    /// The entry's action leads; a part without speech hands the lead to the cut that removes it.
    var primary: TrimAction {
        switch layout {
        case .blocked(let emptyAfter): emptyAfter ? .cutAfter : .cutBefore
        case .split: .split
        case .cutBefore: .cutBefore
        case .cutAfter: .cutAfter
        }
    }

    /// The last line with speech before the boundary and the first with speech after it; a line the
    /// boundary crosses shows on each side only its words that land there.
    var lastLineBefore: Line? { lines.last { $0.words.isEmpty ? $0.startUS < cutUS : $0.words.contains { $0.startUS < cutUS } } }
    var firstLineAfter: Line? { lines.first { $0.words.isEmpty ? $0.startUS >= cutUS : $0.words.contains { $0.startUS >= cutUS } } }

    var quoteBefore: String? { lastLineBefore.map { $0.tailQuote(before: cutUS) } }
    var quoteAfter: String? { firstLineAfter.map { $0.quote(after: cutUS) } }

    /// Speakers by first name, in order of their first line in each part.
    func speakers(after: Bool) -> [String] {
        var seen = Set<String>(), names: [String] = []
        for line in lines where after ? line.endUS > cutUS : line.startUS < cutUS {
            if seen.insert(line.speaker).inserted { names.append(line.speaker) }
        }
        return names
    }

    // MARK: Moving the boundary

    /// ← → by a second.
    func nudge(seconds: Int64) {
        guard !working, !left else { return }
        moved = true
        cutUS = TrimRules.clamp(cutUS + seconds * 1_000_000, durationUS: source.durationUS)
        resetFailure()
    }

    /// ⌥← ⌥→ to the previous or next line: starts, or ends when the entry keeps a line whole.
    func step(lines direction: Int) {
        guard !working, !left else { return }
        let marks: [Int64]
        if case .cutAfter = entry { marks = lines.map(\.endUS) } else { marks = lines.map(\.startUS) }
        let sorted = Set(marks).sorted()
        let target = direction > 0 ? sorted.first { $0 > cutUS } : sorted.last { $0 < cutUS }
        guard let target else { return }
        moved = true
        cutUS = TrimRules.clamp(target, durationUS: source.durationUS)
        resetFailure()
    }

    /// Dragging on the wave: whole seconds, like the arrows.
    func moveBoundary(to us: Int64) {
        guard !working, !left else { return }
        moved = true
        cutUS = TrimRules.clamp(us / 1_000_000 * 1_000_000, durationUS: source.durationUS)
        resetFailure()
    }

    private func resetFailure() { if case .failed = phase { phase = .editing } }

    // MARK: Listening

    var beforeRange: Span? { Span(max(0, cutUS - TrimRules.listenUS), cutUS) }
    var afterRange: Span? { Span(cutUS, min(source.durationUS, cutUS + TrimRules.listenUS)) }

    /// «5 s before» and «5 s after» play both tracks together.
    func play(_ side: Side) {
        guard !left, let range = side == .before ? beforeRange : afterRange else { return }
        listen(side, range)
    }

    // MARK: Confirming

    func confirm(_ action: TrimAction) async {
        guard !left, canConfirm(action) else { return }
        player.close()
        phase = .working(action)
        do {
            try await commit(action, cutUS)
            // The leaving window keeps «Splitting…» / «Trimming…» until it is gone.
            leave()
        } catch is MeetingRecording.EditFinishesLater {
            phase = .finishesLater
        } catch {
            phase = .failed(action)
        }
    }

    func cancel() {
        guard !working, !left else { return }
        leave()
    }

    /// What the sheet shows of playback and of a recording that started meanwhile; frozen once the window leaves.
    var playingSide: String? { left ? frozen.playing : player.playing }
    var playbackError: String? { left ? frozen.error : player.error }
    var shownBlockedReason: String? { left ? frozen.blocked : blockedReason() }

    private func leave() {
        frozen = (player.playing, player.error, blockedReason())
        left = true
        player.close()
        close()
    }
}

extension TrimEditorModel.Line {
    /// The transcript's line, with a person's first name as on screens 02–05.
    init(_ line: RecordingTranscript.Line) {
        let name: String
        if case .person = line.speaker { name = line.name.split(separator: " ").first.map(String.init) ?? line.name }
        else { name = line.name }
        self.init(id: line.id, startUS: line.turn.span.startUS, endUS: line.turn.span.endUS, speaker: name, text: line.turn.text,
                  channel: line.turn.channel)
    }

    /// The words of this line that stay before `cut` (all of it when the cut is past the line).
    func tailQuote(before cut: Int64) -> String {
        guard !words.isEmpty, words.contains(where: { $0.startUS >= cut }) else { return tailQuote }
        return speaker + ": «" + Self.tail(words.filter { $0.startUS < cut }.map(\.text).joined(separator: " ")) + "»"
    }

    /// The words of this line that land after `cut`.
    func quote(after cut: Int64) -> String {
        guard !words.isEmpty, words.contains(where: { $0.startUS < cut }) else { return quote }
        return speaker + ": «" + Self.head(words.filter { $0.startUS >= cut }.map(\.text).joined(separator: " ")) + "»"
    }

    static let quoteLimit = 48

    /// The first line after the boundary from its start.
    var quote: String { speaker + ": «" + Self.head(text) + "»" }

    /// The last line before the boundary by its end, nearest to the cut.
    var tailQuote: String { speaker + ": «" + Self.tail(text) + "»" }

    private static let clauseEnds: Set<Character> = [",", ".", "!", "?", ";", ":", "…"]

    /// Whole clauses that fit; a word cut with «…» when the first clause is too long.
    static func head(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > quoteLimit else { return text }
        let prefix = String(text.prefix(quoteLimit))
        if let end = prefix.lastIndex(where: { clauseEnds.contains($0) }), prefix.distance(from: prefix.startIndex, to: end) >= quoteLimit / 3 {
            return String(prefix[..<end]).trimmingCharacters(in: .whitespaces)
        }
        return (prefix.lastIndex(of: " ").map { String(prefix[..<$0]) } ?? prefix)
            .trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) + "…"
    }

    /// Whole trailing sentences that fit; «…» and the last words when the last sentence is too long.
    static func tail(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > quoteLimit else { return text }
        let suffix = String(text.suffix(quoteLimit))
        let sentenceEnds: Set<Character> = [".", "!", "?", "…"]
        let body = suffix.dropLast()
        if let end = body.firstIndex(where: { sentenceEnds.contains($0) }) {
            let rest = suffix[suffix.index(after: end)...].trimmingCharacters(in: .whitespaces)
            if rest.count >= quoteLimit / 3 { return rest }
        }
        let words = suffix.firstIndex(of: " ").map { String(suffix[suffix.index(after: $0)...]) } ?? suffix
        return "…" + words.trimmingCharacters(in: .whitespaces)
    }
}
