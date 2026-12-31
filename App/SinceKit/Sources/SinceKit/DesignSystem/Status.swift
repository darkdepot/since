import SwiftUI

struct MeetSpinner: View {
    var icon: MeetIcon = .statusLoader
    var size: CGFloat = MeetSize.iconMd
    var onPrimary = false
    var color: MeetColor = .textSecondary
    @State private var rotating = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        MeetIconView(icon: icon, size: size)
            .foregroundStyle((onPrimary ? MeetColor.buttonPrimaryFg : color).color)
            .rotationEffect(.degrees(rotating && !reduceMotion ? 360 : 0))
            // Scoped to the rotation: withAnimation in onAppear made the appearing
            // transaction repeat forever, so layout around a spinner kept animating.
            .animation(reduceMotion ? nil : .linear(duration: MeetMotion.spin).repeatForever(autoreverses: false), value: rotating)
            .onAppear { if !reduceMotion { rotating = true } }
    }
}
enum MeetConnectionStatus: String, CaseIterable {
    case connected = "Connected", syncing = "Syncing", failed = "Sync failed", disconnected = "Not connected"
    var color: MeetColor { switch self { case .connected: .statusSuccess; case .syncing: .textSecondary; case .failed: .statusError; case .disconnected: .textTertiary } }
}
struct MeetStatusIndicator: View {
    let status: MeetConnectionStatus
    var title: String? = nil
    var body: some View {
        HStack(spacing: MeetSpace.s100) {
            if status == .syncing { MeetSpinner(size: MeetSize.iconSm) }
            else { Circle().fill(status.color.color).frame(width: MeetSize.statusDot, height: MeetSize.statusDot) }
            Text(title ?? status.rawValue).meetText(.body).foregroundStyle(MeetColor.textPrimary.color)
        }
    }
}
struct MeetProgressBar: View {
    let completed: Int
    let total: Int
    var period: String = ""
    var body: some View {
        VStack(spacing: MeetSpace.s100) {
            HStack(spacing: MeetSpace.s100) {
                Text("Importing \(completed) of \(total) recordings").meetText(.footnoteStrong).lineLimit(1)
                Spacer(minLength: 0)
                Text(period).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color).fixedSize()
            }
            GeometryReader { proxy in
                Capsule().fill(MeetColor.bgHover.color).overlay(alignment: .leading) {
                    Capsule().fill(MeetColor.textPrimary.color)
                        .frame(width: proxy.size.width * min(1, max(0, Double(completed) / Double(max(1, total)))))
                }
            }.frame(height: MeetSize.progress)
        }.foregroundStyle(MeetColor.textPrimary.color)
            .accessibilityElement(children: .combine)
            .accessibilityValue("\(completed) of \(total)")
    }
}
enum MeetEmptyMetrics {
    static let stackedGlyph: CGFloat = 44
    static let stackedTextWidth: CGFloat = 360
}

/// Shared empty state: glyph, title, detail and an optional action.
/// `.inline` puts the glyph beside the title (whole-page states: feed, transcript, summary);
/// `.stacked` puts a larger glyph above (lists and panes: Inbox, a space, Promises, a person
/// or company with no meetings), the approved Inbox look.
struct MeetEmptyState: View {
    enum Layout { case inline, stacked }
    static func emptyMeetingsDetail(plaudEnabled: Bool) -> String {
        plaudEnabled
            ? "Start a recording or connect Plaud — meetings will appear here."
            : "Start a recording — meetings will appear here."
    }
    var title = "No meetings yet"
    var detail = Self.emptyMeetingsDetail(plaudEnabled: true)
    var icon: MeetIcon = .objectWaveform
    /// A Lucide glyph instead of `icon` (People `users`, Companies `building-2`).
    var lucide: String? = nil
    var spinning = false
    var button: String? = nil
    var buttonIcon: MeetIcon? = nil
    /// Set for a copy action: the button confirms the copy in place (MeetCopyButton).
    var copied: Bool? = nil
    var layout: Layout = .inline
    /// A drawn glyph instead of `icon`/`lucide` (the Promises status ring).
    var glyph: AnyView? = nil
    /// Extra content under the text (a space's hints and «Open Inbox»).
    var accessory: AnyView? = nil
    /// Stacked: the title in 14 medium text/secondary (Inbox zero).
    var quiet = false
    var action: () -> Void = {}
    static var processing: Self {
        .init(title: "Transcript is processing", detail: "Plaud is still transcribing this recording. It will appear here when ready.", icon: .statusLoader, spinning: true)
    }
    /// Plaud has no transcript for the recording and is not making one.
    static var noTranscript: Self {
        .init(title: "No transcript", detail: "Plaud has no transcript for this recording. If you transcribe it in Plaud, it will appear here after the next sync.", icon: .objectWaveform)
    }
    /// Imported recording without a transcript while Plaud is turned off.
    static var noTranscriptWithoutPlaud: Self {
        .init(title: "No transcript", detail: "", icon: .objectWaveform)
    }
    /// This Mac recorded the meeting and recognition finished, but nobody spoke.
    static var noSpeech: Self {
        .init(title: "No speech", detail: "Nobody spoke in this recording.", icon: .objectWaveform)
    }
    var body: some View {
        switch layout {
        case .inline: inline
        case .stacked: stacked
        }
    }
    private var stacked: some View {
        VStack(spacing: MeetSpace.s150) {
            Group {
                if let glyph { glyph }
                else if let lucide { MeetLucideIcon(name: lucide, size: MeetEmptyMetrics.stackedGlyph) }
                else { MeetIconView(icon: icon, size: MeetEmptyMetrics.stackedGlyph) }
            }.foregroundStyle(MeetColor.textTertiary.color)
            Text(title).meetText(quiet ? .footnoteStrong : .bodyStrong).foregroundStyle((quiet ? MeetColor.textSecondary : .textPrimary).color)
            if !detail.isEmpty {
                Text(detail).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color)
                    .multilineTextAlignment(.center).frame(maxWidth: MeetEmptyMetrics.stackedTextWidth)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let accessory { accessory }
            if let button {
                MeetButton(title: button, variant: .secondary, icon: buttonIcon, action: action).padding(.top, MeetSpace.s050)
            }
        }.frame(maxWidth: .infinity)
    }
    private var inline: some View {
        VStack(spacing: MeetSpace.s125) {
            HStack(spacing: MeetSpace.s100) {
                if spinning { MeetSpinner(color: .textPrimary) }
                else if let lucide { MeetLucideIcon(name: lucide).foregroundStyle(MeetColor.textPrimary.color) }
                else { MeetIconView(icon: icon).foregroundStyle(MeetColor.textPrimary.color) }
                Text(title).meetText(.bodyStrong).foregroundStyle(MeetColor.textPrimary.color)
            }
            if !detail.isEmpty {
                Text(detail).meetText(.body).foregroundStyle(MeetColor.textSecondary.color)
                    .multilineTextAlignment(.center).frame(maxWidth: MeetLayout.bodyWidth)
            }
            if let button, let copied {
                MeetCopyButton(title: button, copied: copied, action: action).padding(.top, MeetSpace.s075)
            } else if let button {
                MeetButton(title: button, variant: .secondary, icon: buttonIcon, action: action).padding(.top, MeetSpace.s075)
            }
        }.frame(maxWidth: .infinity)
    }
}
