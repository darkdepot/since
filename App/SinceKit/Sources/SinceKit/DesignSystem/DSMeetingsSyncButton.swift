import SwiftUI

struct DSMeetingsSyncButton: View {
    @Bindable var model: AppModel
    @State private var hover = false
    @FocusState private var focus: Bool

    private var displayedError: String? {
        if let error = model.plaudSyncState.failure?.message, !error.isEmpty {
            return DSSyncSources.plaudFailureReason(error)
        }
        if model.plaudSyncState != .notConnected, let error = model.databaseSyncError, !error.isEmpty { return error }
        return nil
    }
    var hasError: Bool { displayedError != nil }
    var accessibilityLabel: String { model.busy ? "Syncing" : "Sync now" }
    var accessibilityValue: String { displayedError.map { "Sync failed: \($0)" } ?? "" }
    var tooltip: String {
        if let error = displayedError { return "Sync now\n\(error)" }
        return model.lastSync.map { "Sync now\nLast synced \(DisplayFormat.relative($0))" } ?? "Sync now"
    }

    var body: some View {
        let _ = RenderProbe.hit("MeetMeetingsSyncButton")
        Button(action: model.syncNow) {
            Group {
                if model.busy { DSSpinner(icon: .refreshCw, color: hover ? .textPrimary : .textSecondary) }
                else { DSIconView(icon: .refreshCw, size: DSSize.iconMd) }
            }
            .frame(width: DSSize.controlXs, height: DSSize.controlXs)
            .overlay(alignment: .topTrailing) {
                if hasError {
                    Circle().fill(DSConnectionStatus.failed.color.color)
                        .frame(width: DSSize.statusDot, height: DSSize.statusDot)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle((hover ? DSColor.textPrimary : .textSecondary).color)
        .background(hover ? DSColor.bgHover.color : .clear, in: Capsule())
        .dsHover($hover).focused($focus).focusEffectDisabled().dsFocus(focus)
        .disabled(model.busy)
        .help(tooltip)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue)
        .dsShellMeasurement("meetings-sync")
    }
}
