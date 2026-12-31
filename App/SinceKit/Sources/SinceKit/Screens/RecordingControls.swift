import SwiftUI

public struct RecordingMenu: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    public init(model: AppModel) { self.model = model }

    public static var icon: some View {
        Image("lucide-audio-lines", bundle: .module).renderingMode(.template).resizable()
            .frame(width: DSSize.iconMd, height: DSSize.iconMd)
            .accessibilityLabel("Since")
    }

    public var body: some View {
        if let problem = model.recordings?.problem { Text(problem) }
        if let controller = model.recordings, controller.activeID != nil {
            Text((controller.progress.paused ? "Paused " : "Recording ") + controller.progress.time)
            if let warning = controller.progress.warning { Text(warning) }
            Button(controller.progress.paused ? "Resume" : "Pause") {
                Task { await controller.togglePause() }
            }.disabled(controller.busy)
            Button("Stop") { Task { await controller.stop() } }
                .disabled(controller.busy)
            Divider()
            openApp
        } else {
            Button("New recording") { model.record() }
                .disabled(model.recordings?.canRequestRecording != true)
            openApp
            Divider()
            Button("Quit Since") { NSApp.terminate(nil) }
                .disabled(model.recordings?.busy == true)
        }
    }

    private var openApp: some View {
        Button("Open Since") {
            openWindow(id: "main")
            NSApp.activate()
        }
    }
}

struct RecordButton: View {
    var title = "Record"
    let action: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: DSSpace.s100) {
                Circle().frame(width: DSSpace.s100, height: DSSpace.s100)
                Text(title).lineLimit(1)
            }
        }
        .buttonStyle(DSButtonStyle(variant: .record, size: .sm, focused: focused, horizontalPadding: DSSpace.s150))
        .focused($focused).focusEffectDisabled()
        .fixedSize()
        .dsShellMeasurement("meeting-record")
    }
}

struct RecordingControls: View {
    let controller: MeetingRecording
    let showInWindow: Bool

    var body: some View {
        VStack(spacing: DSSpace.s100) {
            // A modal dialog would pull focus from the call. Keep its actions for activation.
            if !showInWindow, controller.activeID == nil, let problem = controller.problem {
                Text(problem).dsText(.footnote)
                    .foregroundStyle(DSColor.textPrimary.color)
                    .padding(DSSpace.s100)
                    .background(DSColor.glassSheet.color, in: Capsule())
                    .environment(\.colorScheme, .dark)
                    .padding(.bottom, DSSpace.s400)
            }
            if controller.activeID != nil && showInWindow {
                if let warning = controller.progress.warning {
                    Text(warning).dsText(.footnote).padding(DSSpace.s100).background(.regularMaterial, in: Capsule())
                }
                RecordingPill(progress: controller.progress,
                              pause: { Task { await controller.togglePause() } },
                              stop: { Task { await controller.stop() } })
                    .disabled(controller.busy)
                    .padding(.bottom, DSSpace.s400)
            } else if controller.activeID == nil && controller.busy && !controller.isStopping {
                ProgressView("Starting recording…").controlSize(.small).padding(DSSpace.s200)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DSRadius.card))
                    .padding(.bottom, DSSpace.s400)
            }
        }
    }
}

extension MeetingRecording {
    /// A failed forget or update can be tried again from the error window.
    var canRetryFailed: Bool { forgetFailed || !failedUpdates.isEmpty }
}

struct RecordingErrorDialog: View {
    static let width: CGFloat = 400

    let message: String
    var showsScrim = true
    var showsShadow = true
    let retry: (() -> Void)?
    let openSettings: () -> Void
    let dismiss: () -> Void

    init(message: String, showsScrim: Bool = true, showsShadow: Bool = true,
         retry: (() -> Void)? = nil, openSettings: @escaping () -> Void, dismiss: @escaping () -> Void) {
        self.message = message
        self.showsScrim = showsScrim
        self.showsShadow = showsShadow
        self.retry = retry
        self.openSettings = openSettings
        self.dismiss = dismiss
    }

    /// `canRetry` read with the message keeps Retry on a leaving window; nil reads it now.
    init(controller: MeetingRecording, message: String, canRetry: Bool? = nil, openSettings: @escaping () -> Void) {
        self.init(
            message: message,
            retry: (canRetry ?? controller.canRetryFailed) ? {
                controller.problem = nil
                controller.retryFailedUpdates()
            } : nil,
            openSettings: {
                controller.problem = nil
                openSettings()
            },
            dismiss: { controller.problem = nil }
        )
    }

    var body: some View {
        DSDialog(title: "Recording", message: message, label: "Recording", width: Self.width,
                   identifier: "recording-error", showsScrim: showsScrim, showsShadow: showsShadow,
                   primaryAction: retry ?? dismiss, dismiss: dismiss) {
            HStack(spacing: DSSpace.s100) {
                DSButton(title: "Open recording settings", variant: .secondary, action: openSettings)
                    .accessibilityIdentifier("recording-error-settings")
                Spacer(minLength: 0)
                DSButton(title: "OK", variant: retry == nil ? .primary : .secondary, action: dismiss)
                    .dsModalShortcut(.cancelAction)
                    .accessibilityIdentifier("recording-error-ok")
                if let retry {
                    DSButton(title: "Retry", variant: .primary, action: retry)
                        .accessibilityIdentifier("recording-error-retry")
                }
            }
        }
    }
}

struct RecordingDeletionDialog: View {
    let request: AppModel.RecordingDeletion
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        switch request {
        case .recording(_, let linked):
            DSConfirmDialog(title: "Delete recording?", message: linked
                ? "Audio and transcript will be deleted from this Mac. Your notes will stay with the meeting."
                : "This meeting, its audio, transcript and notes will be deleted from this Mac.",
                confirmTitle: "Delete recording", label: "Delete recording", identifier: "recording-delete",
                cancel: cancel, confirm: confirm)
        case .reset:
            DSConfirmDialog(title: "Reset meeting data?",
                message: "All local recordings, transcripts, notes and meeting documents will be deleted. If you’re recording, the reset will wait for Stop and delete that recording too.",
                confirmTitle: "Reset meeting data", label: "Reset meeting data", identifier: "meeting-reset",
                cancel: cancel, confirm: confirm)
        }
    }
}

extension RecordingMeter {
    var time: String {
        PromisesModel.timecode(Int(elapsedUS / 1_000_000))
    }
}

struct RecordingPill: View {
    let progress: RecordingMeter
    let pause: () -> Void
    let stop: () -> Void

    var time: String { progress.time }

    var body: some View {
        HStack(spacing: .zero) {
            HStack(spacing: DSSpace.s025) {
                ForEach([DSSpace.s100, DSSize.iconSm, DSSpace.s125], id: \.self) { height in
                    Capsule().fill(DSColor.accentDefault.color)
                        .frame(width: DSSpace.s050, height: DSSpace.s050 + height * (progress.paused ? 0 : min(1, progress.level)))
                }
            }.frame(width: DSSize.badge).accessibilityHidden(true)
            Text(time).dsText(.footnoteStrong).monospacedDigit().fixedSize()
                .padding(.horizontal, DSSpace.s100)
                .accessibilityLabel(progress.paused ? "Paused \(time)" : "Recording \(time)")
            Button(action: pause) {
                DSLucideIcon(name: progress.paused ? "play" : "pause", size: DSSize.iconSm)
                    .frame(width: DSSize.tile, height: DSSize.controlSm)
                    .contentShape(Rectangle())
            }.accessibilityLabel(progress.paused ? "Resume" : "Pause")
            Button(action: stop) {
                RoundedRectangle(cornerRadius: DSRadius.code).fill(DSColor.statusError.color)
                    .frame(width: DSSpace.s125, height: DSSpace.s125)
                    .frame(width: DSSize.tile, height: DSSize.controlSm).contentShape(Rectangle())
            }.accessibilityLabel("Stop")
        }
        .buttonStyle(.plain).foregroundStyle(DSColor.textPrimary.color)
        .padding(.leading, DSSpace.s150).padding(.trailing, DSSpace.s075)
        .frame(height: DSSize.controlLg)
        .background(DSColor.glassSheet.color, in: Capsule())
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.18), radius: DSSpace.s150, y: DSSpace.s075)
        .dsShellMeasurement("recording-pill")
    }
}

struct RecordingTranscriptState: View {
    let status: TranscriptStatus
    let reason: String
    var failedUpdate = false
    var paused = false
    let retry: () -> Void

    private var title: String {
        if failedUpdate { return "Couldn’t update recording" }
        if status == .failed { return "Couldn’t recognize speech" }
        if status == .recording { return paused ? "Paused" : "Recording" }
        return "Recognizing speech"
    }

    var body: some View {
        VStack(spacing: DSSpace.s100) {
            DSIconView(icon: status == .recording ? .objectMic : status == .failed ? .statusAlert : .objectWaveform,
                         size: DSSize.iconLg)
                .foregroundStyle(status == .recording && !paused ? DSColor.statusError.color : DSColor.textSecondary.color)
                .padding(.bottom, DSSpace.s200)
            Text(title)
                .dsText(.bodyStrong).foregroundStyle(DSColor.textPrimary.color)
            if status == .failed {
                Text(reason).dsText(.footnote).foregroundStyle(DSColor.textSecondary.color)
                DSButton(title: "Retry", size: .sm, action: retry).padding(.top, DSSpace.s100)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, DSLayout.transcriptEmptyTop)
        .dsShellMeasurement("transcript-state")
    }
}

struct RecordingCapsule: View {
    private typealias Metrics = DSRecordingMetrics

    let progress: RecordingMeter
    let pause: () -> Void
    let stop: () -> Void
    let notes: () -> Void

    var body: some View {
        VStack(spacing: .zero) {
            HStack(spacing: Metrics.barGap) {
                ForEach(0..<3) { index in
                    let raised = index == 1 && !progress.paused
                    let level = progress.paused ? 0 : min(1, progress.level)
                    Capsule().fill(DSColor.accentDefault.color)
                        .frame(width: DSSpace.s050, height: DSSpace.s050 + level * (raised ? DSSpace.s150 : DSSpace.s075))
                        .offset(y: raised ? -1 : 0)
                }
            }
            .frame(height: DSSize.controlSm)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(progress.paused ? "Paused" : "Recording")
            control(progress.paused ? "Resume" : "Pause", action: pause) {
                if progress.paused {
                    DSLucideIcon(name: "play", size: DSSize.iconSm)
                } else {
                    HStack(spacing: Metrics.barGap) {
                        Capsule().frame(width: Metrics.pauseBarWidth, height: DSSpace.s125)
                        Capsule().frame(width: Metrics.pauseBarWidth, height: DSSpace.s125)
                    }
                }
            }
            control("Stop", action: stop) {
                RoundedRectangle(cornerRadius: DSRadius.code).fill(DSColor.statusError.color)
                    .frame(width: DSSpace.s125, height: DSSpace.s125)
            }
            control("Open recording notes", action: notes) {
                RoundedRectangle(cornerRadius: DSRadius.code)
                    .stroke(lineWidth: DSBorder.focus)
                    .frame(width: Metrics.pageWidth, height: Metrics.pageHeight)
                    .overlay(alignment: .topLeading) {
                        VStack(alignment: .leading, spacing: DSSpace.s025) {
                            Capsule().frame(width: Metrics.firstLine, height: DSBorder.focus)
                            Capsule().frame(width: Metrics.lastLine, height: DSBorder.focus)
                        }.padding(.leading, Metrics.lineInset).padding(.top, DSSpace.s050)
                    }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(DSColor.textPrimary.color)
        .padding(.vertical, Metrics.endInset)
        .background(DSColor.glassSheet.color, in: Capsule())
        .overlay(Capsule().strokeBorder(DSColor.glassBorder.color, lineWidth: DSBorder.thin))
        .environment(\.colorScheme, .dark)
    }

    private func control(_ label: String, action: @escaping () -> Void, @ViewBuilder icon: () -> some View) -> some View {
        Button(action: action) {
            icon().frame(width: Metrics.capsuleWidth, height: DSSize.controlSm).contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }
}
