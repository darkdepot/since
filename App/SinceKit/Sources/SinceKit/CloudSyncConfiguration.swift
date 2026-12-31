import Foundation
import Security

/// Validated build-time iCloud CloudKit container configuration read from Info.plist
/// and verified against the signed process entitlements.
/// Cloud sync stays disabled in Debug builds, dev bundle builds, unit-test hosts,
/// open-source builds where `ICLOUD_CONTAINER` is empty, and binaries signed without
/// matching CloudKit entitlements (U1, R10).
public struct CloudSyncConfiguration: Equatable, Sendable {
    public static let containerIdentifierKey = "ICloudContainerIdentifier"
    private static let devBundleIdentifier = AppIdentity.devBundleIdentifier
    private static let containerEntitlementKey = "com.apple.developer.icloud-container-identifiers" as CFString
    private static let servicesEntitlementKey = "com.apple.developer.icloud-services" as CFString

    public let containerIdentifier: String

    public init(containerIdentifier: String) {
        self.containerIdentifier = containerIdentifier
    }

    public static func resolve(
        infoDictionary: [String: Any]?,
        bundleIdentifier: String? = nil,
        isDebug: Bool,
        isUnitTesting: Bool = false,
        hasCloudKitEntitlement: ((String) -> Bool)? = nil
    ) -> CloudSyncConfiguration? {
        guard !isDebug, !isUnitTesting, let infoDictionary else { return nil }
        let resolvedBundleID = (bundleIdentifier ?? (infoDictionary["CFBundleIdentifier"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedBundleID == devBundleIdentifier {
            return nil
        }
        guard let raw = (infoDictionary[containerIdentifierKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !raw.contains("$("),
              !raw.contains(where: \.isWhitespace),
              raw.hasPrefix("iCloud.") else {
            return nil
        }
        let suffix = raw.dropFirst("iCloud.".count)
        guard !suffix.isEmpty,
              !suffix.hasPrefix("."),
              !suffix.hasSuffix("."),
              !suffix.contains(".."),
              suffix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else {
            return nil
        }
        let entitlementCheck = hasCloudKitEntitlement ?? Self.currentProcessHasCloudKitEntitlement(for:)
        guard entitlementCheck(raw) else {
            return nil
        }
        return CloudSyncConfiguration(containerIdentifier: raw)
    }

    private static func currentProcessHasCloudKitEntitlement(for containerIdentifier: String) -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let containers = SecTaskCopyValueForEntitlement(task, containerEntitlementKey, nil) as? [String] ?? []
        let services = SecTaskCopyValueForEntitlement(task, servicesEntitlementKey, nil) as? [String] ?? []
        return containers.contains(containerIdentifier) && services.contains("CloudKit")
    }
}
