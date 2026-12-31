import Foundation

#if !arch(arm64)
#error("Since requires Apple Silicon.")
#endif

/// The production identifier is the only identity allowed to open Since's data.
public enum AppIdentity {
    public static let releaseBundleIdentifier = "io.darkdepot.since"
    public static let devBundleIdentifier = "io.darkdepot.since.dev"
    public static let releaseDataDirectoryName = "Since"
    public static let devDataDirectoryName = "Since Dev"
    public static let recordingsDirectoryName = "Recordings"
    public static let databaseFileName = "since.sqlite"
    public static let reorderRowTypeIdentifier = "io.darkdepot.since.reorder-row"
    public static let unitTestingEnvironmentKey = "SINCE_UNIT_TESTING"

    public static func dataDirectory(forBundleIdentifier identifier: String?) -> URL {
        let name = identifier == releaseBundleIdentifier ? releaseDataDirectoryName : devDataDirectoryName
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support")
            .appendingPathComponent(name, isDirectory: true)
    }

    public static let dataDirectory = dataDirectory(forBundleIdentifier: Bundle.main.bundleIdentifier)

    /// Single gate for voice model download, voice memory, and voice naming.
    /// Enabled for Since and Since Dev; disabled for any other or missing identifier.
    public static func voiceNamingEnabled(forBundleIdentifier identifier: String?) -> Bool {
        identifier == releaseBundleIdentifier || identifier == devBundleIdentifier
    }
    public static var voiceNamingEnabled: Bool {
        voiceNamingEnabled(forBundleIdentifier: Bundle.main.bundleIdentifier)
    }

    /// The app that owns a data directory, as the owner sees it: «Since Dev» for the Dev
    /// folder, else "Since". Messages such as "Open Since Dev." name it.
    public static func displayName(forDataDirectory directory: URL) -> String {
        directory.standardizedFileURL.lastPathComponent == devDataDirectoryName ? "Since Dev" : "Since"
    }
    public static var displayName: String { displayName(forDataDirectory: dataDirectory) }

    /// A bare helper has no bundle identifier of its own. Its enclosing app owns its data.
    public static func dataDirectory(forExecutable executable: URL) -> URL {
        dataDirectory(forBundleIdentifier: bundleIdentifier(forExecutable: executable))
    }
    /// The enclosing app's identifier: the helper reads that app's data and settings.
    public static func bundleIdentifier(forExecutable executable: URL) -> String? {
        var directory = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        while directory.path != "/" {
            if directory.pathExtension == "app" {
                let plist = directory.appendingPathComponent("Contents/Info.plist")
                let data = try? Data(contentsOf: plist)
                let info = data.flatMap {
                    try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
                }
                return info?["CFBundleIdentifier"] as? String
            }
            directory.deleteLastPathComponent()
        }
        return nil
    }
}
