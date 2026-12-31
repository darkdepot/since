import SwiftUI

struct RecordingScreen: View {
    let model: RecordingSettings
    @Environment(\.scenePhase) private var phase

    private static let privacy = "x-apple.systempreferences:com.apple.preference.security?Privacy_"
    static let macSettings = URL(string: privacy + "ScreenCapture")!
    static let microphoneSettings = URL(string: privacy + "Microphone")!

    var body: some View {
        RecordingPane(model: model)
            .padding(.top, MeetSettingsMetrics.top - MeetLayout.pageTop)
            .task { await model.models.check() }
            .task(id: phase) { await model.measure() }
            .task(id: phase) {
                // Watch hot plugs and re-read permissions on return from System Settings.
                repeat {
                    let devices = await RecordingDevices.read()
                    guard !Task.isCancelled else { return }
                    model.refreshDevices(devices)
                    guard phase == .active else { return }
                    try? await Task.sleep(for: .seconds(2))
                } while !Task.isCancelled
            }
    }
}

struct RecordingPane: View {
    let model: RecordingSettings
    @State private var hoveringProgress = false

    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpace.s300) {
            MeetSettingsPageHeader(title: "Recording")
            section("Meetings and calls") {
                microphone
                MeetCardDivider()
                output
                MeetCardDivider()
                macAudio
            }
            notifications
            section("On this Mac") {
                speech
                MeetCardDivider()
                row("Recordings", icon: "folder", detail: StorageUsage.displayPath(model.directory)) {
                    Text(model.size).meetText(.caption).fixedSize()
                }
            }
        }
        .foregroundStyle(MeetColor.textPrimary.color)
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: MeetSpace.s125) {
            MeetSettingsGroupHeader(title: title)
            MeetSettingsCard { content() }
        }
    }

    private func row(_ title: String, icon: String, detail: String? = nil,
                     @ViewBuilder accessory: () -> some View) -> some View {
        HStack(spacing: MeetSpace.s150) {
            MeetLucideIcon(name: icon, size: MeetSize.iconSm)
                .frame(width: MeetSize.controlSm, height: MeetSize.controlSm)
                .background(MeetColor.bgHover.color, in: RoundedRectangle(cornerRadius: MeetRadius.sm))
            VStack(alignment: .leading, spacing: MeetSpace.s025) {
                Text(title).meetText(.footnoteStrong)
                if let detail {
                    Text(detail).meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            accessory()
        }.padding(.horizontal, MeetSpace.s200).padding(.vertical, MeetSpace.s150)
    }

    private func deviceSelect(label: String, devices: [RecordingDevices.Device],
                              selection: Binding<String?>, hasDefault: Bool = false) -> some View {
        let options = (hasDefault ? [MeetTimeZoneOption(id: "", title: "System default")] : [])
            + devices.map { MeetTimeZoneOption(id: $0.uid, title: $0.name) }
        return MeetSelectValue(
            selection: Binding(get: { selection.wrappedValue ?? "" }, set: { selection.wrappedValue = $0.isEmpty ? nil : $0 }),
            options: options, label: label,
            menuWidth: MeetSelectMetrics.timeZoneWidth, maxWidth: MeetSelectMetrics.timeZoneWidth
        )
    }

    private var microphone: some View {
        let prefs = model.preferences
        let denied = model.devices?.microphoneAccess == .denied
        let selected = model.devices.flatMap { prefs.microphone(in: $0) }
        let missing = model.devices != nil && selected == nil
        let detail = denied ? "Microphone access denied" :
            missing ? "Microphone unavailable" : "Records your side of the call"
        return row("Microphone", icon: "mic", detail: detail) {
            if denied {
                allow(RecordingScreen.microphoneSettings)
            } else if let devices = model.devices {
                deviceSelect(label: "Microphone", devices: devices.microphones,
                             selection: Binding(get: { selected?.uid }, set: { prefs.microphoneUID = $0 }))
            } else { MeetSpinner() }
        }
    }

    private var output: some View {
        @Bindable var prefs = model.preferences
        let missing = model.devices.map { devices in
            prefs.outputUID != nil && !devices.outputs.contains { $0.uid == prefs.outputUID }
        } ?? false
        return row("Output", icon: "volume-2", detail: missing ? "Output unavailable" : "Plays phrases from recordings") {
            if let devices = model.devices {
                deviceSelect(label: "Output", devices: devices.outputs, selection: $prefs.outputUID, hasDefault: true)
            } else { MeetSpinner() }
        }
    }

    private var macAudio: some View {
        let detail = model.devices?.macAccess == 1 ? "Mac audio access denied" : "Records the other side of the call"
        return row("Mac audio", icon: "monitor", detail: detail) {
            if let devices = model.devices {
                if devices.macAccess == 0 { badge("Allowed") }
                else { allow(RecordingScreen.macSettings) }
            } else { MeetSpinner() }
        }
    }

    private var notifications: some View {
        @Bindable var prefs = model.preferences
        return section("Notifications") {
            row("Meeting reminders", icon: "bell", detail: "1 minute before a meeting starts") {
                MeetToggle(label: "Meeting reminders", isOn: $prefs.meetingReminders)
            }
            MeetCardDivider()
            row("Call detection", icon: "phone", detail: "Offers to record when a call starts") {
                MeetToggle(label: "Call detection", isOn: $prefs.callDetection)
            }
            MeetCardDivider()
            row("Stop automatically", icon: "timer", detail: "When a call ends or after 10 minutes of silence") {
                MeetToggle(label: "Stop automatically", isOn: $prefs.stopAutomatically)
            }
        }
    }

    private func allow(_ url: URL) -> some View {
        MeetButton(title: "Allow in System Settings", variant: .secondary, size: .sm) {
            NSWorkspace.shared.open(url)
        }
    }

    private var speech: some View {
        let models = model.models
        let detail: String? = switch models.state {
        case .failed(let reason): reason
        case .missing: "Models unavailable"
        case .checking, .ready, .preparing: nil
        }
        return row("Speech models", icon: "audio-lines", detail: detail) {
            switch models.state {
            case .checking: MeetSpinner().accessibilityLabel("Checking models")
            case .ready: badge("Ready")
            case .missing(let issues):
                MeetButton(title: "Prepare", variant: .secondary, size: .sm) { models.prepare() }
                    .help(issues.joined(separator: "\n"))
            case .failed:
                MeetButton(title: "Try again", variant: .secondary, size: .sm) { models.prepare() }
            case .preparing(let file, let percent):
                Button(action: models.cancel) {
                    HStack(spacing: MeetSpace.s125) {
                        Capsule().fill(MeetColor.bgHover.color)
                            .frame(width: MeetSettingsMetrics.modelProgressWidth, height: MeetSize.progress)
                            .overlay(alignment: .leading) {
                                Capsule().fill(MeetColor.textPrimary.color)
                                    .frame(width: MeetSettingsMetrics.modelProgressWidth * CGFloat(percent) / 100)
                            }
                        Text(hoveringProgress ? "Cancel" : "\(percent)%")
                            .meetText(.caption).foregroundStyle(MeetColor.textSecondary.color)
                            .frame(width: MeetSpace.s600, alignment: .trailing)
                    }.frame(height: MeetSize.controlSm).contentShape(Rectangle())
                }.buttonStyle(.plain).meetHover($hoveringProgress)
                    .help("Cancel preparation · \(file)")
                    .accessibilityLabel("Cancel preparation").accessibilityValue("\(file) \(percent)%")
            }
        }
    }

    private func badge(_ title: String) -> some View {
        HStack(spacing: MeetSpace.s075) {
            Circle().fill(MeetColor.statusSuccess.color).frame(width: MeetSize.statusDot, height: MeetSize.statusDot)
            Text(title).meetText(.captionStrong)
        }.padding(.horizontal, MeetSpace.s125).frame(height: MeetSize.tile)
            .background(MeetColor.tagGreenBg.color, in: Capsule())
    }
}
