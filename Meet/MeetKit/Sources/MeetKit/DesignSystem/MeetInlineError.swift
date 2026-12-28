import SwiftUI

// An owner write that failed shows its reason right next to the action that
// caused it, in plain English, and nowhere else. Every screen draws it with this one
// view, so error arrival animations stay in one place.

/// The reason the last action here was not saved; nothing when `message` is nil.
struct MeetInlineError: View {
    let message: String?
    /// Sheets and popovers use the smaller caption.
    var style: MeetType = .footnote
    var retry: (() -> Void)? = nil
    var body: some View {
        if let message {
            HStack(alignment: retry == nil ? .firstTextBaseline : .center, spacing: MeetSpace.s150) {
                Text(message).meetText(style).foregroundStyle(MeetColor.textError.color)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                if let retry {
                    MeetButton(title: "Try again", variant: .secondary, size: .sm, action: retry)
                        .fixedSize()
                        .meetShellMeasurement("inline-error-retry")
                }
            }
            // The message reads as text and «Try again» stays its own button (VoiceOver, AXPress).
            .accessibilityElement(children: retry == nil ? .combine : .contain)
            // Arrives with a short fade; a new message replays it.
            .meetArrive().id(message)
            .meetShellMeasurement("inline-error")
        }
    }
}

/// Under a field with a character limit: nothing until 90% of it, then «182/200»,
/// «200 characters max» once the field is full (inline fields cut further typing), and a
/// red «214/200» over it (sheet fields; their Create waits until the text fits).
struct MeetLimitCaption: View {
    let count: Int
    let limit: Int
    static func text(count: Int, limit: Int) -> String? {
        guard limit > 0, count * 10 >= limit * 9 else { return nil }
        return count == limit ? "\(limit) characters max" : "\(count)/\(limit)"
    }
    var body: some View {
        if let text = Self.text(count: count, limit: limit) {
            Text(text).meetText(.caption).monospacedDigit()
                .foregroundStyle((count > limit ? MeetColor.textError : .textSecondary).color)
                .meetShellMeasurement("limit-caption")
        }
    }
}

extension String {
    /// The text cut to a field's character limit (typing and pasting stop there).
    func meetCapped(_ limit: Int) -> String { count > limit ? String(prefix(limit)) : self }
}
