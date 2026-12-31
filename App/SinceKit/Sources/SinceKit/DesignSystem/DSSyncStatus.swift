import SwiftUI

// Socket, calendar and Plaud failures have one quiet place. Settings › General
// lists each background source with its status, the last error and Try again; the
// sidebar shows one muted row only while something is broken. Both survive a relaunch
// (the calendar and Plaud failures are stored; the channel is checked at every start).

/// The background sources the app keeps running while Meet runs, window or not.
@MainActor struct MeetSyncSources {
    let model: MeetModel
    let calendars: CalendarModel
    var agent: AgentConnection? = nil
    /// The first broken source, for the sidebar row; nil while everything works.
    var issue: MeetSyncIssue? {
        if agent?.failure != nil { return .agent }
        if calendars.reconcileFailure != nil { return .calendar }
        if model.plaudEnabled, model.plaudFailure != nil { return .plaud }
        return nil
    }
    static func failureText(_ failure: SyncFailure, now: Date = Date()) -> String {
        "Failed \(MeetDisplay.relative(failure.date, now: now)): \(failure.message)"
    }
    static func plaudFailureText(_ failure: SyncFailure, now: Date = Date()) -> String {
        "Last sync failed \(MeetDisplay.relative(failure.date, now: now)). \(plaudFailureReason(failure.message))"
    }
    static func plaudFailureReason(_ message: String) -> String {
        if message.contains("@plaud-ai/mcp")
            || message.contains("Node.js was not found")
            || message == PlaudError.legacyToolSyncFailureMessage
            || message == PlaudError.legacySinceToolSyncFailureMessage
            || message == PlaudError.legacyToolSetupMessage {
            return PlaudError.toolSyncFailureMessage
        }
        if message == PlaudError.legacyRateLimitedMessage {
            return PlaudError.rateLimited.localizedDescription
        }
        return message
    }
}

/// Settings › General «Sync»: one row per source.
struct MeetSyncStatusCard: View {
    let sources: MeetSyncSources
    var body: some View {
        MeetSettingsCard {
            Text("Sync").meetText(.captionStrong).foregroundStyle(MeetColor.textSecondary.color)
                .padding(.horizontal, MeetSpace.s250).padding(.top, MeetSettingsMetrics.accountTop).padding(.bottom, MeetSpace.s100)
            MeetCardDivider()
            calendarRow
            if sources.model.plaudEnabled {
                MeetCardDivider()
                plaudRow
            }
            if let agent = sources.agent {
                MeetCardDivider()
                MeetSyncAgentRow(agent: agent)
            }
        }
        .meetShellMeasurement("sync-status")
    }
    @ViewBuilder private var calendarRow: some View {
        let calendars = sources.calendars
        if let failure = calendars.reconcileFailure {
            MeetSyncSourceRow(title: "Calendar", status: .failed,
                              error: MeetSyncSources.failureText(failure)) { Task { await calendars.retryReconcile?() } }
        } else if calendars.access != .fullAccess {
            MeetSyncSourceRow(title: "Calendar", status: .disconnected, detail: "Allow Calendar access in Settings › Calendars.")
        } else {
            MeetSyncSourceRow(title: "Calendar", status: .connected,
                              detail: calendars.preferences.lastReconcile.map { "Meetings updated \(MeetDisplay.relative($0))" } ?? "Meetings follow your calendars.")
        }
    }
    @ViewBuilder private var plaudRow: some View {
        let model = sources.model
        switch model.plaudSyncState {
        case .failed(let failure):
            MeetSyncSourceRow(title: "Plaud", status: model.busy ? .syncing : .failed,
                              error: MeetSyncSources.plaudFailureText(failure)) { model.syncNow() }
        case .notConnected:
            MeetSyncSourceRow(title: "Plaud", status: .disconnected, detail: "Sign in to Plaud in Settings › Integrations.")
        case .ready:
            if model.authentication != .signedIn {
                MeetSyncSourceRow(title: "Plaud", status: .disconnected, detail: "Sign in to Plaud in Settings › Integrations.")
            } else {
                MeetSyncSourceRow(title: "Plaud", status: model.busy && model.progress == nil ? .syncing : .connected,
                                  detail: model.lastSync.map { "Recordings synced \(MeetDisplay.relative($0))" } ?? "Recordings sync on their own.")
            }
        }
    }
}

private struct MeetSyncAgentRow: View {
    let agent: AgentConnection
    var body: some View {
        switch agent.state {
        case .ready:
            MeetSyncSourceRow(title: "Agent connection", status: .connected, detail: "Agents read and write through the Since MCP.")
        case .starting:
            MeetSyncSourceRow(title: "Agent connection", status: .syncing, detail: "Starting…")
        case .failed(let reason):
            MeetSyncSourceRow(title: "Agent connection", status: .failed,
                              error: "Agents can't reach Since: \(reason)") { agent.retry() }
        }
    }
}

/// One source: a status dot with its name, a quiet detail, or the shared inline error
/// with Try again (`MeetInlineError`).
private struct MeetSyncSourceRow: View {
    let title: String
    let status: MeetConnectionStatus
    var detail: String? = nil
    var error: String? = nil
    var retry: (() -> Void)? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s025) {
            MeetStatusIndicator(status: status, title: title)
            if let error { MeetInlineError(message: error, retry: retry) }
            else if let detail { MeetRowDescription(text: detail) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, MeetSpace.s250).padding(.vertical, MeetSpace.s200)
        .accessibilityElement(children: .contain)
        .meetShellMeasurement("sync-\(title)")
    }
}

/// The sidebar row above Settings while a background source is broken: muted label,
/// the alert glyph in the error color, opens Settings › General.
struct MeetSyncIssueItem: View {
    let issue: MeetSyncIssue
    var action: () -> Void
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.meetPreviewState) private var preview
    var body: some View {
        Button(action: action) {
            HStack(spacing: MeetSpace.s125) {
                MeetIconView(icon: .statusAlert).foregroundStyle(MeetColor.statusError.color)
                Text(issue.title).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }.padding(.horizontal, MeetSpace.s125).frame(height: MeetSize.controlSm)
                .background(hover || preview == .hover ? MeetColor.sidebarHover : .clear, in: RoundedRectangle(cornerRadius: MeetRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: MeetRadius.item))
        }.buttonStyle(.plain).meetHover($hover).focused($focus).focusEffectDisabled()
            .meetFocus(focus || preview == .focus, radius: MeetRadius.item)
            .accessibilityLabel(issue.title)
            .accessibilityHint("Opens Settings › General")
            .meetArrive()
            .meetShellMeasurement("sync-issue")
    }
}
