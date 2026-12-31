import SwiftUI

// Socket, calendar and Plaud failures have one quiet place. Settings › General
// lists each background source with its status, the last error and Try again; the
// sidebar shows one muted row only while something is broken. Both survive a relaunch
// (the calendar and Plaud failures are stored; the channel is checked at every start).

/// The background sources the app keeps running while Meet runs, window or not.
@MainActor struct DSSyncSources {
    let model: AppModel
    let calendars: CalendarModel
    var agent: AgentConnection? = nil
    /// The first broken source, for the sidebar row; nil while everything works.
    var issue: SyncIssue? {
        if agent?.failure != nil { return .agent }
        if calendars.reconcileFailure != nil { return .calendar }
        if model.plaudEnabled, model.plaudFailure != nil { return .plaud }
        return nil
    }
    static func failureText(_ failure: SyncFailure, now: Date = Date()) -> String {
        "Failed \(DisplayFormat.relative(failure.date, now: now)): \(failure.message)"
    }
    static func plaudFailureText(_ failure: SyncFailure, now: Date = Date()) -> String {
        "Last sync failed \(DisplayFormat.relative(failure.date, now: now)). \(plaudFailureReason(failure.message))"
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
struct DSSyncStatusCard: View {
    let sources: DSSyncSources
    var body: some View {
        DSSettingsCard {
            Text("Sync").dsText(.captionStrong).foregroundStyle(DSColor.textSecondary.color)
                .padding(.horizontal, DSSpace.s250).padding(.top, DSSettingsMetrics.accountTop).padding(.bottom, DSSpace.s100)
            DSCardDivider()
            calendarRow
            if sources.model.plaudEnabled {
                DSCardDivider()
                plaudRow
            }
            if let agent = sources.agent {
                DSCardDivider()
                DSSyncAgentRow(agent: agent)
            }
        }
        .dsShellMeasurement("sync-status")
    }
    @ViewBuilder private var calendarRow: some View {
        let calendars = sources.calendars
        if let failure = calendars.reconcileFailure {
            DSSyncSourceRow(title: "Calendar", status: .failed,
                              error: DSSyncSources.failureText(failure)) { Task { await calendars.retryReconcile?() } }
        } else if calendars.access != .fullAccess {
            DSSyncSourceRow(title: "Calendar", status: .disconnected, detail: "Allow Calendar access in Settings › Calendars.")
        } else {
            DSSyncSourceRow(title: "Calendar", status: .connected,
                              detail: calendars.preferences.lastReconcile.map { "Meetings updated \(DisplayFormat.relative($0))" } ?? "Meetings follow your calendars.")
        }
    }
    @ViewBuilder private var plaudRow: some View {
        let model = sources.model
        switch model.plaudSyncState {
        case .failed(let failure):
            DSSyncSourceRow(title: "Plaud", status: model.busy ? .syncing : .failed,
                              error: DSSyncSources.plaudFailureText(failure)) { model.syncNow() }
        case .notConnected:
            DSSyncSourceRow(title: "Plaud", status: .disconnected, detail: "Sign in to Plaud in Settings › Integrations.")
        case .ready:
            if model.authentication != .signedIn {
                DSSyncSourceRow(title: "Plaud", status: .disconnected, detail: "Sign in to Plaud in Settings › Integrations.")
            } else {
                DSSyncSourceRow(title: "Plaud", status: model.busy && model.progress == nil ? .syncing : .connected,
                                  detail: model.lastSync.map { "Recordings synced \(DisplayFormat.relative($0))" } ?? "Recordings sync on their own.")
            }
        }
    }
}

private struct DSSyncAgentRow: View {
    let agent: AgentConnection
    var body: some View {
        switch agent.state {
        case .ready:
            DSSyncSourceRow(title: "Agent connection", status: .connected, detail: "Agents read and write through the Since MCP.")
        case .starting:
            DSSyncSourceRow(title: "Agent connection", status: .syncing, detail: "Starting…")
        case .failed(let reason):
            DSSyncSourceRow(title: "Agent connection", status: .failed,
                              error: "Agents can't reach Since: \(reason)") { agent.retry() }
        }
    }
}

/// One source: a status dot with its name, a quiet detail, or the shared inline error
/// with Try again (`MeetInlineError`).
private struct DSSyncSourceRow: View {
    let title: String
    let status: DSConnectionStatus
    var detail: String? = nil
    var error: String? = nil
    var retry: (() -> Void)? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: DSSpace.s025) {
            DSStatusIndicator(status: status, title: title)
            if let error { DSInlineError(message: error, retry: retry) }
            else if let detail { DSRowDescription(text: detail) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DSSpace.s250).padding(.vertical, DSSpace.s200)
        .accessibilityElement(children: .contain)
        .dsShellMeasurement("sync-\(title)")
    }
}

/// The sidebar row above Settings while a background source is broken: muted label,
/// the alert glyph in the error color, opens Settings › General.
struct DSSyncIssueItem: View {
    let issue: SyncIssue
    var action: () -> Void
    @State private var hover = false
    @FocusState private var focus: Bool
    @Environment(\.dsPreviewState) private var preview
    var body: some View {
        Button(action: action) {
            HStack(spacing: DSSpace.s125) {
                DSIconView(icon: .statusAlert).foregroundStyle(DSColor.statusError.color)
                Text(issue.title).dsText(.footnote).foregroundStyle(DSColor.textSecondary.color)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }.padding(.horizontal, DSSpace.s125).frame(height: DSSize.controlSm)
                .background(hover || preview == .hover ? DSColor.sidebarHover : .clear, in: RoundedRectangle(cornerRadius: DSRadius.item))
                .contentShape(RoundedRectangle(cornerRadius: DSRadius.item))
        }.buttonStyle(.plain).dsHover($hover).focused($focus).focusEffectDisabled()
            .dsFocus(focus || preview == .focus, radius: DSRadius.item)
            .accessibilityLabel(issue.title)
            .accessibilityHint("Opens Settings › General")
            .dsArrive()
            .dsShellMeasurement("sync-issue")
    }
}
