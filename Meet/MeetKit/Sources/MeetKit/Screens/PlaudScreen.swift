import SwiftUI

struct PlaudScreen: View {
    @Bindable var model: MeetModel
    @State private var period: MeetDateRange
    init(model: MeetModel) {
        self.model = model
        let calendar = MeetRangeCalendar.make(timeZone: model.timeZone)
        _period = State(initialValue: model.importDateRange.map { MeetDateRange(from: $0.from, through: $0.through, calendar: calendar) }
            ?? MeetDateRange.initial(now: Date(), calendar: calendar))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s300) {
            MeetSettingsPageHeader(title: "Integrations")
            MeetSettingsCard {
                MeetSettingsRow(title: "Plaud") {
                    MeetToggle(label: "Plaud", isOn: $model.plaudEnabled)
                        .meetShellMeasurement("plaud-toggle")
                }
                if model.plaudEnabled {
                    MeetCardDivider()
                    MeetSettingsRow(title: statusTitle, detail: statusDetail, secondaryDetail: statusRequirement, status: connectionStatus) {
                        if model.plaudToolIssue != nil {
                            MeetButton(title: "Check again", variant: .secondary) { model.checkConnection() }.disabled(model.busy)
                                .meetShellMeasurement("plaud-check-again")
                        } else if model.plaudSyncState == .notConnected || !model.isPlaudConnected {
                            MeetButton(title: "Connect Plaud", variant: .secondary) { model.signIn() }.disabled(model.busy)
                                .meetShellMeasurement("plaud-connect")
                        } else if model.authentication == .expired {
                            MeetButton(title: "Sign in", variant: .secondary) { model.signIn() }.disabled(model.busy)
                        } else {
                            MeetButton(title: model.syncError == nil ? "Sync now" : "Try again", variant: .secondary) { model.syncNow() }.disabled(model.busy)
                                .meetShellMeasurement("plaud-sync")
                        }
                    }
                    ForEach(model.unreadableRecordings.prefix(3)) { record in
                        MeetCardContent {
                            MeetRowDescription(text: failureDescription(record))
                        }
                    }
                    if model.unreadableRecordings.count > 3 {
                        MeetCardContent { MeetRowDescription(text: "and \(model.unreadableRecordings.count - 3) more") }
                    }
                    MeetCardDivider()
                    MeetSettingsRow(title: "Sync new recordings automatically") {
                        MeetToggle(label: "Sync new recordings automatically", isOn: $model.automaticSync)
                    }
                }
            }
            if model.plaudEnabled {
                MeetSettingsCard {
                    MeetCardContent {
                        MeetCardHeading(title: "Import older recordings", detail: model.progress == nil
                            ? "Older recordings are not imported automatically. Pick a period; they will appear in Meetings on their dates."
                            : "Imported meetings appear in the feed on their dates as soon as each one is ready. You can leave this page.")
                        if let progress = model.progress {
                            HStack(spacing: MeetSpace.s200) {
                                MeetProgressBar(completed: progress.completed, total: progress.total,
                                    period: model.importDateRange.map { MeetDisplay.period($0, timeZone: model.timeZone) } ?? "")
                                MeetButton(title: "Cancel", variant: .secondary) { model.cancelImport() }
                            }
                        } else {
                            HStack(spacing: MeetSpace.s100) {
                                MeetDateRangeField(value: $period, calendar: MeetRangeCalendar.make(timeZone: model.timeZone))
                                Spacer(minLength: MeetSpace.s100)
                                MeetButton(title: "Import", variant: .primary) { model.importPeriod(from: period.from, through: period.through) }
                                    .disabled(importDisabled)
                            }
                        }
                        if let message = model.importMessage {
                            MeetRowDescription(text: message)
                        } else if !canImportFromPlaud {
                            MeetRowDescription(text: "Connect Plaud to import older recordings.")
                        }
                    }
                }
            }
            MeetSettingsCard {
                MeetSettingsRow(title: "Granola") {
                    Text("Soon").meetText(.footnote).foregroundStyle(MeetColor.textTertiary.color)
                }
            }
        }
        .padding(.top, MeetSettingsMetrics.top - MeetLayout.pageTop)
    }
    private var canImportFromPlaud: Bool {
        model.plaudEnabled && model.isPlaudConnected && model.plaudToolIssue == nil && model.authentication != .expired && model.authentication != .notSignedIn
    }
    var importDisabled: Bool { model.busy || !canImportFromPlaud }
    /// Plaud can hold two recordings with one title and start (an original and its
    /// trimmed copy). The length tells them apart, so no two lines read the same.
    func failureDescription(_ record: PlaudRecording) -> String {
        "Couldn't load \"\(record.name)\" (\(model.formatted(record.start, "MMM d, yyyy, HH:mm")), \(record.durationDescription)). " + Self.reason(model.unreadableReasons[record.id])
    }
    static func reason(_ error: PlaudError?) -> String {
        switch error {
        case nil, .unreadableTranscript: "Plaud sent a transcript Since can't read."
        case .timeout: "Plaud took too long to send the transcript. Since will try again."
        case .incompleteTranscript: "Plaud could not finish sending the transcript. Since will try again."
        case .recordingNotFound: "The recording is no longer in Plaud."
        default: "Plaud returned an error for this recording. Since will try again."
        }
    }
    var connectionStatus: MeetConnectionStatus {
        if model.busy && model.progress == nil { return .syncing }
        if model.plaudSyncState == .notConnected { return .disconnected }
        if model.authentication == .expired || model.syncError != nil { return .failed }
        return model.authentication == .signedIn ? .connected : .disconnected
    }
    var statusTitle: String {
        if model.plaudSyncState == .notConnected { return connectionStatus.rawValue }
        return model.authentication == .expired ? "Sign in to Plaud again" : connectionStatus.rawValue
    }
    var statusRequirement: String? { model.plaudToolIssue?.setupRequirement }
    var statusDetail: String {
        if model.plaudToolIssue != nil {
            if model.plaudSyncState == .notConnected { return PlaudError.toolSetupMessage }
            var detail = PlaudError.toolSetupMessage
            if let last = model.lastSync { detail += " Last successful sync \(MeetDisplay.relative(last))." }
            return detail
        }
        if model.plaudSyncState == .notConnected {
            return "Connect Plaud to sync your recordings."
        }
        if let error = model.syncError {
            var detail = error == PlaudError.timeout.localizedDescription ? "Plaud did not respond." : MeetSyncSources.plaudFailureReason(error)
            if model.automaticSync {
                let delay = max(1, Int(exactly: ceil((model.nextAttempt?.timeIntervalSinceNow ?? MeetModel.syncInterval) / 60)) ?? 15)
                detail += " Since will retry in \(delay) min."
            } else { detail += " Automatic sync is off." }
            if let last = model.lastSync { detail += " Last successful sync \(MeetDisplay.relative(last))." }
            return detail
        }
        return model.lastSync.map { "Last synced \(MeetDisplay.relative($0))" } ?? "Connect Plaud to sync your recordings."
    }
}
