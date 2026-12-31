import SwiftUI

struct DSSpinner: View {
    var icon: DSIcon = .statusLoader
    var size: CGFloat = DSSize.iconMd
    var onPrimary = false
    var color: DSColor = .textSecondary
    @State private var rotating = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        DSIconView(icon: icon, size: size)
            .foregroundStyle((onPrimary ? DSColor.buttonPrimaryFg : color).color)
            .rotationEffect(.degrees(rotating && !reduceMotion ? 360 : 0))
            // Scoped to the rotation: withAnimation in onAppear made the appearing
            // transaction repeat forever, so layout around a spinner kept animating.
            .animation(reduceMotion ? nil : .linear(duration: DSMotion.spin).repeatForever(autoreverses: false), value: rotating)
            .onAppear { if !reduceMotion { rotating = true } }
    }
}
enum DSConnectionStatus: String, CaseIterable {
    case connected = "Connected", syncing = "Syncing", failed = "Sync failed", disconnected = "Not connected"
    var color: DSColor { switch self { case .connected: .statusSuccess; case .syncing: .textSecondary; case .failed: .statusError; case .disconnected: .textTertiary } }
}
struct DSStatusIndicator: View {
    let status: DSConnectionStatus
    var title: String? = nil
    var body: some View {
        HStack(spacing: DSSpace.s100) {
            if status == .syncing { DSSpinner(size: DSSize.iconSm) }
            else { Circle().fill(status.color.color).frame(width: DSSize.statusDot, height: DSSize.statusDot) }
            Text(title ?? status.rawValue).dsText(.body).foregroundStyle(DSColor.textPrimary.color)
        }
    }
}
struct DSProgressBar: View {
    let completed: Int
    let total: Int
    var period: String = ""
    var body: some View {
        VStack(spacing: DSSpace.s100) {
            HStack(spacing: DSSpace.s100) {
                Text("Importing \(completed) of \(total) recordings").dsText(.footnoteStrong).lineLimit(1)
                Spacer(minLength: 0)
                Text(period).dsText(.footnote).foregroundStyle(DSColor.textSecondary.color).fixedSize()
            }
            GeometryReader { proxy in
                Capsule().fill(DSColor.bgHover.color).overlay(alignment: .leading) {
                    Capsule().fill(DSColor.textPrimary.color)
                        .frame(width: proxy.size.width * min(1, max(0, Double(completed) / Double(max(1, total)))))
                }
            }.frame(height: DSSize.progress)
        }.foregroundStyle(DSColor.textPrimary.color)
            .accessibilityElement(children: .combine)
            .accessibilityValue("\(completed) of \(total)")
    }
}
enum DSEmptyMetrics {
    static let stackedGlyph: CGFloat = 44
    static let stackedTextWidth: CGFloat = 360
}

/// Shared empty state: glyph, title, detail and an optional action.
/// `.inline` puts the glyph beside the title (whole-page states: feed, transcript, summary);
/// `.stacked` puts a larger glyph above (lists and panes: Inbox, a space, Promises, a person
/// or company with no meetings), the approved Inbox look.
struct DSEmptyState: View {
    enum Layout { case inline, stacked }
    static func emptyMeetingsDetail(plaudEnabled: Bool) -> String {
        plaudEnabled
            ? "Start a recording or connect Plaud — meetings will appear here."
            : "Start a recording — meetings will appear here."
    }
    var title = "No meetings yet"
    var detail = Self.emptyMeetingsDetail(plaudEnabled: true)
    var icon: DSIcon = .objectWaveform
    /// A Lucide glyph instead of `icon` (People `users`, Companies `building-2`).
    var lucide: String? = nil
    var spinning = false
    var button: String? = nil
    var buttonIcon: DSIcon? = nil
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
        VStack(spacing: DSSpace.s150) {
            Group {
                if let glyph { glyph }
                else if let lucide { DSLucideIcon(name: lucide, size: DSEmptyMetrics.stackedGlyph) }
                else { DSIconView(icon: icon, size: DSEmptyMetrics.stackedGlyph) }
            }.foregroundStyle(DSColor.textTertiary.color)
            Text(title).dsText(quiet ? .footnoteStrong : .bodyStrong).foregroundStyle((quiet ? DSColor.textSecondary : .textPrimary).color)
            if !detail.isEmpty {
                Text(detail).dsText(.footnote).foregroundStyle(DSColor.textSecondary.color)
                    .multilineTextAlignment(.center).frame(maxWidth: DSEmptyMetrics.stackedTextWidth)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let accessory { accessory }
            if let button {
                DSButton(title: button, variant: .secondary, icon: buttonIcon, action: action).padding(.top, DSSpace.s050)
            }
        }.frame(maxWidth: .infinity)
    }
    private var inline: some View {
        VStack(spacing: DSSpace.s125) {
            HStack(spacing: DSSpace.s100) {
                if spinning { DSSpinner(color: .textPrimary) }
                else if let lucide { DSLucideIcon(name: lucide).foregroundStyle(DSColor.textPrimary.color) }
                else { DSIconView(icon: icon).foregroundStyle(DSColor.textPrimary.color) }
                Text(title).dsText(.bodyStrong).foregroundStyle(DSColor.textPrimary.color)
            }
            if !detail.isEmpty {
                Text(detail).dsText(.body).foregroundStyle(DSColor.textSecondary.color)
                    .multilineTextAlignment(.center).frame(maxWidth: DSLayout.bodyWidth)
            }
            if let button, let copied {
                DSCopyButton(title: button, copied: copied, action: action).padding(.top, DSSpace.s075)
            } else if let button {
                DSButton(title: button, variant: .secondary, icon: buttonIcon, action: action).padding(.top, DSSpace.s075)
            }
        }.frame(maxWidth: .infinity)
    }
}
