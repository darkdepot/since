import Foundation

/// The data root can be isolated for probes without moving the Mac-wide recording lock.
public struct EngineDirectory: Sendable {
    public static let rootName = "Recordings"
    public static let sharedRootName = "Since Shared"
    public static let databaseFileName = "recordings.sqlite"
    public static let lockFileName = "meetings.lock"
    public static let recordingLockFileName = "recording.lock"
    public static let probesName = "Probes"

    public static var standardRoot: URL {
        URL.applicationSupportDirectory
            .appending(path: "Since", directoryHint: .isDirectory)
            .appending(path: rootName, directoryHint: .isDirectory)
    }

    public static var sharedRoot: URL {
        sharedRoot(in: URL.applicationSupportDirectory)
    }

    public static func sharedRoot(in applicationSupport: URL) -> URL {
        applicationSupport.appending(path: sharedRootName, directoryHint: .isDirectory)
    }

    public let root: URL
    package let resourcesRoot: URL
    public var probes: URL { resourcesRoot.appending(path: Self.probesName, directoryHint: .isDirectory) }

    /// Keep the shared probes beside the stand. Explicit test workspaces stay self-contained.
    public static func stand(in base: URL = standardRoot) throws -> Self {
        let root = base.appending(path: "Stand", directoryHint: .isDirectory)
        for item in [root, root.appending(path: databaseFileName), root.appending(path: "Meetings")] {
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: item.path)) == nil else {
                throw CocoaError(.fileReadInvalidFileName)
            }
        }
        return try Self(root: root, resourcesRoot: base)
    }

    public init(root: URL) throws {
        try self.init(root: root, resourcesRoot: root)
    }

    private init(root: URL, resourcesRoot: URL) throws {
        guard root.isFileURL, root.relativePath.hasPrefix("/") else { throw CocoaError(.fileReadInvalidFileName) }
        self.root = root
        self.resourcesRoot = resourcesRoot
    }

    public init(root: String?) throws {
        if let root {
            guard root.hasPrefix("/") else { throw CocoaError(.fileReadInvalidFileName) }
            try self.init(root: URL(filePath: root, directoryHint: .isDirectory))
        } else {
            try self.init(root: Self.standardRoot)
        }
    }
}
