import Foundation
import AppKit
import Combine
import ServiceManagement

public enum MeetAppearance: String, CaseIterable, Identifiable, Sendable {
    case system = "System", light = "Light", dark = "Dark"
    public var id: Self { self }
}

public enum MeetTimeFormat: String, CaseIterable, Identifiable, Sendable {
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

struct MeetTimeZoneOption: Identifiable {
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
public func appearanceName(for value: MeetAppearance) -> NSAppearance.Name? {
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
    @Published public var summaryPrompt: String {
        didSet { defaults.set(summaryPrompt, forKey: "meetSummaryPrompt") }
    }
    @Published private(set) var timeZoneOptions = MeetTimeZoneOption.options(at: Date())
    @Published public var timeFormat: MeetTimeFormat {
        didSet { defaults.set(timeFormat.rawValue, forKey: "meetTimeFormat") }
    }
    /// Empty means follow this Mac. This preference never changes the data timezone.
    @Published public var timeZoneIdentifier: String {
        didSet { defaults.set(timeZoneIdentifier, forKey: "meetTimeZone") }
    }
    @Published public private(set) var loginStatus: LoginItemStatus
    @Published public private(set) var loginError: String?
    @Published public private(set) var changingLogin = false
    @Published public var appearance: MeetAppearance {
        didSet {
            defaults.set(appearance.rawValue, forKey: "meetAppearance")
            applyAppearance(appearanceName(for: appearance))
        }
    }
    private let defaults: UserDefaults
    private let login: any LoginItemController
    private let applyAppearance: (NSAppearance.Name?) -> Void
    public init(defaults: UserDefaults, login: any LoginItemController,
                applyAppearance: @escaping (NSAppearance.Name?) -> Void = { _ in }) {
        self.defaults = defaults; self.login = login; self.applyAppearance = applyAppearance
        let savedPrompt = defaults.string(forKey: "meetSummaryPrompt")
        summaryPrompt = (savedPrompt == nil || savedPrompt == SummaryPresentation.legacyDefaultPrompt)
            ? SummaryPresentation.defaultPrompt
            : savedPrompt!
        timeFormat = defaults.string(forKey: "meetTimeFormat").flatMap(MeetTimeFormat.init(rawValue:)) ?? .twentyFourHour
        let savedZone = defaults.string(forKey: "meetTimeZone") ?? ""
        timeZoneIdentifier = TimeZone(identifier: savedZone) == nil ? "" : savedZone
        appearance = defaults.string(forKey: "meetAppearance").flatMap(MeetAppearance.init(rawValue:)) ?? .system
        loginStatus = login.status
    }
    public static func live() -> GeneralSettingsModel {
        GeneralSettingsModel(defaults: .standard, login: AppLoginItemController()) { name in
            NSApp.appearance = name.flatMap(NSAppearance.init(named:))
        }
    }
    public func applySavedAppearance() { applyAppearance(appearanceName(for: appearance)) }
    public var canResetSummaryPrompt: Bool { summaryPrompt != SummaryPresentation.defaultPrompt }
    public func resetSummaryPrompt() { summaryPrompt = SummaryPresentation.defaultPrompt }
    public func refreshLogin() {
        loginStatus = login.status
        refreshTimeZoneOptions()
    }
    func refreshTimeZoneOptions(at date: Date = Date()) {
        timeZoneOptions = MeetTimeZoneOption.options(at: date)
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
