import SwiftUI

public struct MeetRecordingMenu: View {
    let model: MeetModel
    @Environment(\.openWindow) private var openWindow

    public init(model: MeetModel) { self.model = model }

    public static var icon: some View {
        Image("lucide-audio-lines", bundle: .module).renderingMode(.template).resizable()
            .frame(width: MeetSize.iconMd, height: MeetSize.iconMd)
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
            openMeet
        } else {
            Button("New recording") { model.record() }
                .disabled(model.recordings?.canRequestRecording != true)
            openMeet
            Divider()
            Button("Quit Since") { NSApp.terminate(nil) }
                .disabled(model.recordings?.busy == true)
        }
    }

    private var openMeet: some View {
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
            HStack(spacing: MeetSpace.s100) {
                Circle().frame(width: MeetSpace.s100, height: MeetSpace.s100)
                Text(title).lineLimit(1)
            }
        }
        .buttonStyle(MeetButtonStyle(variant: .record, size: .sm, focused: focused, horizontalPadding: MeetSpace.s150))
        .focused($focused).focusEffectDisabled()
        .fixedSize()
        .meetShellMeasurement("meeting-record")
    }
}

struct RecordingControls: View {
    let controller: MeetingRecording
    let showInWindow: Bool

    var body: some View {
        VStack(spacing: MeetSpace.s100) {
            // A modal dialog would pull focus from the call. Keep its actions for activation.
            if !showInWindow, controller.activeID == nil, let problem = controller.problem {
                Text(problem).meetText(.footnote)
                    .foregroundStyle(MeetColor.textPrimary.color)
                    .padding(MeetSpace.s100)
                    .background(MeetColor.glassSheet.color, in: Capsule())
                    .environment(\.colorScheme, .dark)
                    .padding(.bottom, MeetSpace.s400)
            }
            if controller.activeID != nil && showInWindow {
                if let warning = controller.progress.warning {
                    Text(warning).meetText(.footnote).padding(MeetSpace.s100).background(.regularMaterial, in: Capsule())
                }
                RecordingPill(progress: controller.progress,
                              pause: { Task { await controller.togglePause() } },
                              stop: { Task { await controller.stop() } })
                    .disabled(controller.busy)
                    .padding(.bottom, MeetSpace.s400)
            } else if controller.activeID == nil && controller.busy && !controller.isStopping {
                ProgressView("Starting recording…").controlSize(.small).padding(MeetSpace.s200)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: MeetRadius.card))
                    .padding(.bottom, MeetSpace.s400)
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
        MeetDialog(title: "Recording", message: message, label: "Recording", width: Self.width,
                   identifier: "recording-error", showsScrim: showsScrim, showsShadow: showsShadow,
                   primaryAction: retry ?? dismiss, dismiss: dismiss) {
            HStack(spacing: MeetSpace.s100) {
                MeetButton(title: "Open recording settings", variant: .secondary, action: openSettings)
                    .accessibilityIdentifier("recording-error-settings")
                Spacer(minLength: 0)
                MeetButton(title: "OK", variant: retry == nil ? .primary : .secondary, action: dismiss)
                    .meetModalShortcut(.cancelAction)
                    .accessibilityIdentifier("recording-error-ok")
                if let retry {
                    MeetButton(title: "Retry", variant: .primary, action: retry)
                        .accessibilityIdentifier("recording-error-retry")
                }
            }
        }
    }
}

struct RecordingDeletionDialog: View {
    let request: MeetModel.RecordingDeletion
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        switch request {
        case .recording(_, let linked):
            MeetConfirmDialog(title: "Delete recording?", message: linked
                ? "Audio and transcript will be deleted from this Mac. Your notes will stay with the meeting."
                : "This meeting, its audio, transcript and notes will be deleted from this Mac.",
                confirmTitle: "Delete recording", label: "Delete recording", identifier: "recording-delete",
                cancel: cancel, confirm: confirm)
        case .reset:
            MeetConfirmDialog(title: "Reset meeting data?",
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
            HStack(spacing: MeetSpace.s025) {
                ForEach([MeetSpace.s100, MeetSize.iconSm, MeetSpace.s125], id: \.self) { height in
                    Capsule().fill(MeetColor.accentDefault.color)
                        .frame(width: MeetSpace.s050, height: MeetSpace.s050 + height * (progress.paused ? 0 : min(1, progress.level)))
                }
            }.frame(width: MeetSize.badge).accessibilityHidden(true)
            Text(time).meetText(.footnoteStrong).monospacedDigit().fixedSize()
                .padding(.horizontal, MeetSpace.s100)
                .accessibilityLabel(progress.paused ? "Paused \(time)" : "Recording \(time)")
            Button(action: pause) {
                MeetLucideIcon(name: progress.paused ? "play" : "pause", size: MeetSize.iconSm)
                    .frame(width: MeetSize.tile, height: MeetSize.controlSm)
                    .contentShape(Rectangle())
            }.accessibilityLabel(progress.paused ? "Resume" : "Pause")
            Button(action: stop) {
                RoundedRectangle(cornerRadius: MeetRadius.code).fill(MeetColor.statusError.color)
                    .frame(width: MeetSpace.s125, height: MeetSpace.s125)
                    .frame(width: MeetSize.tile, height: MeetSize.controlSm).contentShape(Rectangle())
            }.accessibilityLabel("Stop")
        }
        .buttonStyle(.plain).foregroundStyle(MeetColor.textPrimary.color)
        .padding(.leading, MeetSpace.s150).padding(.trailing, MeetSpace.s075)
        .frame(height: MeetSize.controlLg)
        .background(MeetColor.glassSheet.color, in: Capsule())
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.18), radius: MeetSpace.s150, y: MeetSpace.s075)
        .meetShellMeasurement("recording-pill")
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
        VStack(spacing: MeetSpace.s100) {
            MeetIconView(icon: status == .recording ? .objectMic : status == .failed ? .statusAlert : .objectWaveform,
                         size: MeetSize.iconLg)
                .foregroundStyle(status == .recording && !paused ? MeetColor.statusError.color : MeetColor.textSecondary.color)
                .padding(.bottom, MeetSpace.s200)
            Text(title)
                .meetText(.bodyStrong).foregroundStyle(MeetColor.textPrimary.color)
            if status == .failed {
                Text(reason).meetText(.footnote).foregroundStyle(MeetColor.textSecondary.color)
                MeetButton(title: "Retry", size: .sm, action: retry).padding(.top, MeetSpace.s100)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, MeetLayout.transcriptEmptyTop)
        .meetShellMeasurement("transcript-state")
    }
}

struct RecordingCapsule: View {
    private typealias Metrics = MeetRecordingMetrics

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
                    Capsule().fill(MeetColor.accentDefault.color)
                        .frame(width: MeetSpace.s050, height: MeetSpace.s050 + level * (raised ? MeetSpace.s150 : MeetSpace.s075))
                        .offset(y: raised ? -1 : 0)
                }
            }
            .frame(height: MeetSize.controlSm)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(progress.paused ? "Paused" : "Recording")
            control(progress.paused ? "Resume" : "Pause", action: pause) {
                if progress.paused {
                    MeetLucideIcon(name: "play", size: MeetSize.iconSm)
                } else {
                    HStack(spacing: Metrics.barGap) {
                        Capsule().frame(width: Metrics.pauseBarWidth, height: MeetSpace.s125)
                        Capsule().frame(width: Metrics.pauseBarWidth, height: MeetSpace.s125)
                    }
                }
            }
            control("Stop", action: stop) {
                RoundedRectangle(cornerRadius: MeetRadius.code).fill(MeetColor.statusError.color)
                    .frame(width: MeetSpace.s125, height: MeetSpace.s125)
            }
            control("Open recording notes", action: notes) {
                RoundedRectangle(cornerRadius: MeetRadius.code)
                    .stroke(lineWidth: MeetBorder.focus)
                    .frame(width: Metrics.pageWidth, height: Metrics.pageHeight)
                    .overlay(alignment: .topLeading) {
                        VStack(alignment: .leading, spacing: MeetSpace.s025) {
                            Capsule().frame(width: Metrics.firstLine, height: MeetBorder.focus)
                            Capsule().frame(width: Metrics.lastLine, height: MeetBorder.focus)
                        }.padding(.leading, Metrics.lineInset).padding(.top, MeetSpace.s050)
                    }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(MeetColor.textPrimary.color)
        .padding(.vertical, Metrics.endInset)
        .background(MeetColor.glassSheet.color, in: Capsule())
        .overlay(Capsule().strokeBorder(MeetColor.glassBorder.color, lineWidth: MeetBorder.thin))
        .environment(\.colorScheme, .dark)
    }

    private func control(_ label: String, action: @escaping () -> Void, @ViewBuilder icon: () -> some View) -> some View {
        Button(action: action) {
            icon().frame(width: Metrics.capsuleWidth, height: MeetSize.controlSm).contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }
}
