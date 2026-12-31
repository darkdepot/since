import SwiftUI

struct RecordingScreen: View {
    let model: RecordingSettings
    @Environment(\.scenePhase) private var phase

    private static let privacy = "x-apple.systempreferences:com.apple.preference.security?Privacy_"
    static let macSettings = URL(string: privacy + "ScreenCapture")!
    static let microphoneSettings = URL(string: privacy + "Microphone")!

    var body: some View {
        RecordingPane(model: model)
            .padding(.top, DSSettingsMetrics.top - DSLayout.pageTop)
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
        VStack(alignment: .leading, spacing: DSSpace.s300) {
            DSSettingsPageHeader(title: "Recording")
            section("Meetings and calls") {
                microphone
                DSCardDivider()
                output
                DSCardDivider()
                macAudio
            }
            notifications
            section("On this Mac") {
                speech
                DSCardDivider()
                row("Recordings", icon: "folder", detail: StorageUsage.displayPath(model.directory)) {
                    Text(model.size).dsText(.caption).fixedSize()
                }
            }
        }
        .foregroundStyle(DSColor.textPrimary.color)
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: DSSpace.s125) {
            DSSettingsGroupHeader(title: title)
            DSSettingsCard { content() }
        }
    }

    private func row(_ title: String, icon: String, detail: String? = nil,
                     @ViewBuilder accessory: () -> some View) -> some View {
        HStack(spacing: DSSpace.s150) {
            DSLucideIcon(name: icon, size: DSSize.iconSm)
                .frame(width: DSSize.controlSm, height: DSSize.controlSm)
                .background(DSColor.bgHover.color, in: RoundedRectangle(cornerRadius: DSRadius.sm))
            VStack(alignment: .leading, spacing: DSSpace.s025) {
                Text(title).dsText(.footnoteStrong)
                if let detail {
                    Text(detail).dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            accessory()
        }.padding(.horizontal, DSSpace.s200).padding(.vertical, DSSpace.s150)
    }

    private func deviceSelect(label: String, devices: [RecordingDevices.Device],
                              selection: Binding<String?>, hasDefault: Bool = false) -> some View {
        let options = (hasDefault ? [TimeZoneOption(id: "", title: "System default")] : [])
            + devices.map { TimeZoneOption(id: $0.uid, title: $0.name) }
        return DSSelectValue(
            selection: Binding(get: { selection.wrappedValue ?? "" }, set: { selection.wrappedValue = $0.isEmpty ? nil : $0 }),
            options: options, label: label,
            menuWidth: DSSelectMetrics.timeZoneWidth, maxWidth: DSSelectMetrics.timeZoneWidth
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
            } else { DSSpinner() }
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
            } else { DSSpinner() }
        }
    }

    private var macAudio: some View {
        let detail = model.devices?.macAccess == 1 ? "Mac audio access denied" : "Records the other side of the call"
        return row("Mac audio", icon: "monitor", detail: detail) {
            if let devices = model.devices {
                if devices.macAccess == 0 { badge("Allowed") }
                else { allow(RecordingScreen.macSettings) }
            } else { DSSpinner() }
        }
    }

    private var notifications: some View {
        @Bindable var prefs = model.preferences
        return section("Notifications") {
            row("Meeting reminders", icon: "bell", detail: "1 minute before a meeting starts") {
                DSToggle(label: "Meeting reminders", isOn: $prefs.meetingReminders)
            }
            DSCardDivider()
            row("Call detection", icon: "phone", detail: "Offers to record when a call starts") {
                DSToggle(label: "Call detection", isOn: $prefs.callDetection)
            }
            DSCardDivider()
            row("Stop automatically", icon: "timer", detail: "When a call ends or after 10 minutes of silence") {
                DSToggle(label: "Stop automatically", isOn: $prefs.stopAutomatically)
            }
        }
    }

    private func allow(_ url: URL) -> some View {
        DSButton(title: "Allow in System Settings", variant: .secondary, size: .sm) {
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
            case .checking: DSSpinner().accessibilityLabel("Checking models")
            case .ready: badge("Ready")
            case .missing(let issues):
                DSButton(title: "Prepare", variant: .secondary, size: .sm) { models.prepare() }
                    .help(issues.joined(separator: "\n"))
            case .failed:
                DSButton(title: "Try again", variant: .secondary, size: .sm) { models.prepare() }
            case .preparing(let file, let percent):
                Button(action: models.cancel) {
                    HStack(spacing: DSSpace.s125) {
                        Capsule().fill(DSColor.bgHover.color)
                            .frame(width: DSSettingsMetrics.modelProgressWidth, height: DSSize.progress)
                            .overlay(alignment: .leading) {
                                Capsule().fill(DSColor.textPrimary.color)
                                    .frame(width: DSSettingsMetrics.modelProgressWidth * CGFloat(percent) / 100)
                            }
                        Text(hoveringProgress ? "Cancel" : "\(percent)%")
                            .dsText(.caption).foregroundStyle(DSColor.textSecondary.color)
                            .frame(width: DSSpace.s600, alignment: .trailing)
                    }.frame(height: DSSize.controlSm).contentShape(Rectangle())
                }.buttonStyle(.plain).dsHover($hoveringProgress)
                    .help("Cancel preparation · \(file)")
                    .accessibilityLabel("Cancel preparation").accessibilityValue("\(file) \(percent)%")
            }
        }
    }

    private func badge(_ title: String) -> some View {
        HStack(spacing: DSSpace.s075) {
            Circle().fill(DSColor.statusSuccess.color).frame(width: DSSize.statusDot, height: DSSize.statusDot)
            Text(title).dsText(.captionStrong)
        }.padding(.horizontal, DSSpace.s125).frame(height: DSSize.tile)
            .background(DSColor.tagGreenBg.color, in: Capsule())
    }
}
