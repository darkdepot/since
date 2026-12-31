import Foundation
import AppKit
import Combine
import ServiceManagement

public enum AppAppearance: String, CaseIterable, Identifiable, Sendable {
    case system = "System", light = "Light", dark = "Dark"
    public var id: Self { self }
}

public enum TimeFormat: String, CaseIterable, Identifiable, Sendable {
    case twentyFourHour = "24-hour", twelveHour = "12-hour"
    public var id: Self { self }
    func pattern(_ template: String) -> String {
        self == .twelveHour ? template.replacingOccurrences(of: "HH:mm", with: "h:mm a") : template
    }
    func formatter(_ template: String, timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern(template)
        return formatter
    }
}

struct TimeZoneOption: Identifiable {
    let id: String
    let title: String
    static func options(at date: Date) -> [Self] {
        [.init(id: "", title: "Same as this Mac")] + TimeZone.knownTimeZoneIdentifiers.compactMap { id in
            guard let zone = TimeZone(identifier: id) else { return nil }
            let seconds = zone.secondsFromGMT(for: date)
            let minutes = abs(seconds) / 60
            let offset = String(format: "%@%02d:%02d", seconds < 0 ? "−" : "+", minutes / 60, minutes % 60)
            let city = String(id.split(separator: "/").last ?? Substring(id)).replacingOccurrences(of: "_", with: " ")
            return Self(id: id, title: "\(city) (UTC\(offset))")
        }.sorted { ($0.title, $0.id) < ($1.title, $1.id) }
    }
}
/// Pure mapping, independently testable without mutating the live application.
public func appearanceName(for value: AppAppearance) -> NSAppearance.Name? {
    switch value { case .system: nil; case .light: .aqua; case .dark: .darkAqua }
}
public enum LoginItemStatus: Equatable, Sendable { case enabled, requiresApproval, disabled }
@MainActor public protocol LoginItemController {
    var status: LoginItemStatus { get }
    func setEnabled(_ enabled: Bool) async throws
}
@MainActor final class AppLoginItemController: LoginItemController {
    var status: LoginItemStatus {
        switch SMAppService.mainApp.status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notRegistered, .notFound: .disabled
        @unknown default: .disabled
        }
    }
    func setEnabled(_ enabled: Bool) async throws {
        if enabled { try SMAppService.mainApp.register() }
        else { try await SMAppService.mainApp.unregister() }
    }
}
@MainActor public final class GeneralSettingsModel: ObservableObject {
    public static let iCloudSyncEnabledKey = "meetICloudSyncEnabled"
    public static let iCloudSyncDisabledReasonKey = "meetICloudSyncDisabledReason"
    public static let summaryPromptKey = "meetSummaryPrompt"
    public static let timeFormatKey = "meetTimeFormat"
    public static let timeZoneKey = "meetTimeZone"
    public static let appearanceKey = "meetAppearance"

    @Published public var summaryPrompt: String {
        didSet { defaults.set(summaryPrompt, forKey: Self.summaryPromptKey) }
    }
    @Published private(set) var timeZoneOptions = TimeZoneOption.options(at: Date())
    @Published public var timeFormat: TimeFormat {
        didSet { defaults.set(timeFormat.rawValue, forKey: Self.timeFormatKey) }
    }
    /// Empty means follow this Mac. This preference never changes the data timezone.
    @Published public var timeZoneIdentifier: String {
        didSet { defaults.set(timeZoneIdentifier, forKey: Self.timeZoneKey) }
    }
    @Published public private(set) var loginStatus: LoginItemStatus
    @Published public private(set) var loginError: String?
    @Published public private(set) var changingLogin = false
    @Published public var appearance: AppAppearance {
        didSet {
            defaults.set(appearance.rawValue, forKey: Self.appearanceKey)
            applyAppearance(appearanceName(for: appearance))
        }
    }
    /// False in open-source and Debug builds without a configured iCloud container (U1, R10).
    public let iCloudSyncAvailable: Bool
    /// Off by default on every Mac (R1). Forced off whenever `iCloudSyncAvailable` is false.
    @Published public var iCloudSyncEnabled: Bool {
        didSet {
            if !iCloudSyncAvailable {
                if iCloudSyncEnabled { iCloudSyncEnabled = false }
                return
            }
            defaults.set(iCloudSyncEnabled, forKey: Self.iCloudSyncEnabledKey)
            if iCloudSyncEnabled || oldValue {
                iCloudSyncDisabledReason = nil
            }
        }
    }
    /// Single-line reason why iCloud sync is waiting (e.g. network, storage full, sign-in, or "Update Since").
    @Published public internal(set) var iCloudSyncWaitReason: String? = nil
    /// Single-line reason shown when iCloud sync was turned off automatically (e.g. remote data deleted, U14).
    /// Persisted across launches while sync remains disabled for that reason, cleared once re-enabled.
    @Published public internal(set) var iCloudSyncDisabledReason: String? = nil {
        didSet {
            if let reason = iCloudSyncDisabledReason, !reason.isEmpty {
                defaults.set(reason, forKey: Self.iCloudSyncDisabledReasonKey)
            } else {
                defaults.removeObject(forKey: Self.iCloudSyncDisabledReasonKey)
            }
        }
    }
    private let defaults: UserDefaults
    let login: any LoginItemController
    private let applyAppearance: (NSAppearance.Name?) -> Void
    public init(defaults: UserDefaults, login: any LoginItemController,
                iCloudSyncAvailable: Bool = false,
                applyAppearance: @escaping (NSAppearance.Name?) -> Void = { _ in }) {
        self.defaults = defaults; self.login = login; self.iCloudSyncAvailable = iCloudSyncAvailable
        self.applyAppearance = applyAppearance
        let savedPrompt = defaults.string(forKey: Self.summaryPromptKey)
        summaryPrompt = (savedPrompt == nil || savedPrompt == SummaryPresentation.legacyDefaultPrompt)
            ? SummaryPresentation.defaultPrompt
            : savedPrompt!
        timeFormat = defaults.string(forKey: Self.timeFormatKey).flatMap(TimeFormat.init(rawValue:)) ?? .twentyFourHour
        let savedZone = defaults.string(forKey: Self.timeZoneKey) ?? ""
        timeZoneIdentifier = TimeZone(identifier: savedZone) == nil ? "" : savedZone
        appearance = defaults.string(forKey: Self.appearanceKey).flatMap(AppAppearance.init(rawValue:)) ?? .system
        let savedEnabled = iCloudSyncAvailable && defaults.bool(forKey: Self.iCloudSyncEnabledKey)
        iCloudSyncEnabled = savedEnabled
        if iCloudSyncAvailable && !savedEnabled,
           let savedReason = defaults.string(forKey: Self.iCloudSyncDisabledReasonKey),
           !savedReason.isEmpty {
            iCloudSyncDisabledReason = savedReason
        } else {
            iCloudSyncDisabledReason = nil
            if savedEnabled {
                defaults.removeObject(forKey: Self.iCloudSyncDisabledReasonKey)
            }
        }
        loginStatus = login.status
    }
    public static func live(iCloudSyncAvailable: Bool = false) -> GeneralSettingsModel {
        GeneralSettingsModel(defaults: .standard, login: AppLoginItemController(),
                             iCloudSyncAvailable: iCloudSyncAvailable) { name in
            NSApp.appearance = name.flatMap(NSAppearance.init(named:))
        }
    }
    /// Turns off iCloud sync (e.g. when the owner deleted app data in iCloud Settings, U14)
    /// while preserving all local meetings and showing a single-line reason until re-enabled.
    public func disableICloudSync(reason: String?) {
        iCloudSyncWaitReason = nil
        if iCloudSyncEnabled {
            iCloudSyncEnabled = false
        }
        iCloudSyncDisabledReason = reason
    }
    public var iCloudSyncDetail: String {
        if iCloudSyncEnabled, let reason = iCloudSyncWaitReason, !reason.isEmpty {
            return reason
        }
        if !iCloudSyncEnabled, let reason = iCloudSyncDisabledReason, !reason.isEmpty {
            return reason
        }
        return "New meetings sync across your Macs."
    }
    public func applySavedAppearance() { applyAppearance(appearanceName(for: appearance)) }
    public var canResetSummaryPrompt: Bool { summaryPrompt != SummaryPresentation.defaultPrompt }
    public func resetSummaryPrompt() { summaryPrompt = SummaryPresentation.defaultPrompt }
    public func refreshLogin() {
        loginStatus = login.status
        refreshTimeZoneOptions()
    }
    func refreshTimeZoneOptions(at date: Date = Date()) {
        timeZoneOptions = TimeZoneOption.options(at: date)
    }
    public var loginIsOn: Bool { loginStatus != .disabled }
    public var timeZoneDetail: String {
        timeZoneIdentifier.isEmpty ? "Times and days follow the Mac’s time zone" : "Times and days follow the selected time zone"
    }
    public var loginDetail: String? {
        loginError ?? (loginStatus == .requiresApproval ? "Waiting for approval in System Settings." : nil)
    }
    public func setLoginEnabled(_ enabled: Bool) async {
        guard !changingLogin else { return }
        changingLogin = true; loginError = nil
        do { try await login.setEnabled(enabled) } catch { loginError = error.localizedDescription }
        refreshLogin(); changingLogin = false
    }
}
