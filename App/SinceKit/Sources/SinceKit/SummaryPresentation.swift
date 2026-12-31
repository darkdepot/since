import Foundation
import SwiftUI

public enum NoteTab: String, CaseIterable {
    case summary = "Summary", notes = "Notes", promises = "Promises", transcript = "Transcript"
    public static let notesEnabled = true

    static func initial(for note: NoteFeedItem, summary: NoteSummary?, now: Date, notesEnabled: Bool = Self.notesEnabled) -> Self {
        if note.endDate > now { return notesEnabled ? .notes : .transcript }
        return summary?.hasContent == true ? .summary : .transcript
    }
}

enum SummaryPresentation {
    static let emptyTitle = "No summary yet"
    static let emptyDetail = "Ask your agent to summarize this meeting through MCP. The summary will appear here."
    /// Prompt for a fresh summary after a split or trimmed speech.
    static let rewriteTitle = "Summary needs rewriting"
    static let rewriteAsk = "Ask your agent to summarize this note again through MCP. The summary will appear here."
    static func rewriteDetail(_ reason: RecordingEditState.Rewrite) -> String {
        switch reason {
        case .split: "This meeting was split, so the old summary no longer fits. " + rewriteAsk
        case .trimmed: "Part of this recording was trimmed, so the old summary may no longer fit. " + rewriteAsk
        }
    }
    static let defaultPrompt = "Read the meeting «{title}» ({date}, id: {id}) through the Since MCP: open it with get_meeting and read the transcript with get_transcript. Then write a summary of the meeting in GitHub-flavored markdown, in the language of the meeting, and save it with save_summary for this meeting (title: «{title}», date: {date}, id: {id}). Saving replaces any earlier summary of this meeting. If the Since MCP is not available, tell me instead of guessing."
    static let legacyDefaultPrompt = "Read the meeting «{title}» ({date}, id: {id}) through the Meet MCP: open it with get_meeting and read the transcript with get_transcript. Then write a summary of the meeting in GitHub-flavored markdown, in the language of the meeting, and save it with save_summary for this meeting (title: «{title}», date: {date}, id: {id}). Saving replaces any earlier summary of this meeting. If the Meet MCP is not available, tell me instead of guessing."
    private static let placeholders = try! NSRegularExpression(pattern: "\\{title\\}|\\{date\\}|\\{id\\}")

    static func prompt(title: String, date: String, id: UUID, template: String = defaultPrompt) -> String {
        let source = template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultPrompt : template
        let matches = placeholders.matches(in: source, range: NSRange(source.startIndex..., in: source))
        guard !matches.isEmpty else { return source + "\nMeeting: «\(title)» (\(date), id: \(id.uuidString))" }
        let values = ["{title}": title, "{date}": date, "{id}": id.uuidString]
        let result = NSMutableString(string: source)
        // Replace original ranges backwards so labels inside a meeting title stay literal.
        for match in matches.reversed() {
            let label = (source as NSString).substring(with: match.range)
            result.replaceCharacters(in: match.range, with: values[label]!)
        }
        return result as String
    }
    static func dateFormat(writtenAt: Date, now: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        return calendar.component(.year, from: writtenAt) == calendar.component(.year, from: now) ? "MMM d, HH:mm" : "MMM d, yyyy, HH:mm"
    }
}

/// A cancellable confirmation shared by Copy and Copy prompt. Clipboard and time
/// are injected so tests never touch the system pasteboard or wait 2 seconds.
@MainActor final class SummaryCopyFeedback: ObservableObject {
    static let duration: Duration = .milliseconds(2000)
    @Published private(set) var copied = false
    private var reset: Task<Void, Never>?
    private let sleep: (Duration) async throws -> Void
    init(sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) { self.sleep = sleep }
    func perform(_ text: String, write: (String) -> Void = TranscriptCopy.writeToPasteboard) {
        reset?.cancel()
        write(text)
        copied = true
        reset = Task { [weak self, sleep] in
            do { try await sleep(Self.duration) } catch { return }
            guard !Task.isCancelled else { return }
            self?.copied = false
        }
    }
    func cancel() { reset?.cancel(); reset = nil; copied = false }
    deinit { reset?.cancel() }
}
