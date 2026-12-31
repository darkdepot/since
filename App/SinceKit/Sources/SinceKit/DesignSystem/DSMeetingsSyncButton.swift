import SwiftUI

struct MeetMeetingsSyncButton: View {
    @Bindable var model: MeetModel
    @State private var hover = false
    @FocusState private var focus: Bool

    private var displayedError: String? {
        if let error = model.plaudSyncState.failure?.message, !error.isEmpty {
            return MeetSyncSources.plaudFailureReason(error)
        }
        if model.plaudSyncState != .notConnected, let error = model.databaseSyncError, !error.isEmpty { return error }
        return nil
    }
    var hasError: Bool { displayedError != nil }
    var accessibilityLabel: String { model.busy ? "Syncing" : "Sync now" }
    var accessibilityValue: String { displayedError.map { "Sync failed: \($0)" } ?? "" }
    var tooltip: String {
        if let error = displayedError { return "Sync now\n\(error)" }
        return model.lastSync.map { "Sync now\nLast synced \(MeetDisplay.relative($0))" } ?? "Sync now"
    }

    var body: some View {
        let _ = MeetRenderProbe.hit("MeetMeetingsSyncButton")
        Button(action: model.syncNow) {
            Group {
                if model.busy { MeetSpinner(icon: .refreshCw, color: hover ? .textPrimary : .textSecondary) }
                else { MeetIconView(icon: .refreshCw, size: MeetSize.iconMd) }
            }
            .frame(width: MeetSize.controlXs, height: MeetSize.controlXs)
            .overlay(alignment: .topTrailing) {
                if hasError {
                    Circle().fill(MeetConnectionStatus.failed.color.color)
                        .frame(width: MeetSize.statusDot, height: MeetSize.statusDot)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle((hover ? MeetColor.textPrimary : .textSecondary).color)
        .background(hover ? MeetColor.bgHover.color : .clear, in: Capsule())
        .meetHover($hover).focused($focus).focusEffectDisabled().meetFocus(focus)
        .disabled(model.busy)
        .help(tooltip)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue)
        .meetShellMeasurement("meetings-sync")
    }
}
