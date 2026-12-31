import Foundation

public struct PlaudRuntime: Sendable {
    public static let mcpVersion = "0.3.14"
    public let node: URL
    public let entrypoint: URL
    public init(node: URL, entrypoint: URL) {
        self.node = node
        self.entrypoint = entrypoint
    }
}

/// Resolves installed tools without a login shell, shell startup files, or npx.
public struct PlaudRuntimeResolver: Sendable {
    private let candidatesProvider: @Sendable () -> [URL]

    public init(nodeCandidates: [URL]) { self.candidatesProvider = { nodeCandidates } }

    private init(candidatesProvider: @escaping @Sendable () -> [URL]) {
        self.candidatesProvider = candidatesProvider
    }

    public static func system(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                              environment: [String: String] = ProcessInfo.processInfo.environment) -> Self {
        system(home: home, environment: environment,
               standardNodes: ["/opt/homebrew/bin/node", "/usr/local/bin/node"].map { URL(fileURLWithPath: $0) })
    }

    static func system(home: URL, environment: [String: String], standardNodes: [URL]) -> Self {
        Self(candidatesProvider: {
            var candidates = standardNodes
            candidates += (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }
                .map { URL(fileURLWithPath: String($0)).appendingPathComponent("node") }
            // nvm installs npm globals alongside each Node version. No shell execution.
            // Rescan on each resolve() so "Check again" finds Node/Plaud installed after launch.
            let nvm = home.appendingPathComponent(".nvm/versions/node")
            let versions = (try? FileManager.default.contentsOfDirectory(at: nvm, includingPropertiesForKeys: nil)) ?? []
            candidates += versions.sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending }
                .map { $0.appendingPathComponent("bin/node") }
            return candidates
        })
    }

    public func resolve() throws -> PlaudRuntime {
        let fm = FileManager.default
        let nodes = candidatesProvider().filter { fm.isExecutableFile(atPath: $0.path) }
        guard !nodes.isEmpty else { throw PlaudError.nodeMissing }
        var foundOtherVersion = false
        for node in nodes {
            // Preserve the bin alias prefix for Homebrew's global npm directory.
            let prefix = node.deletingLastPathComponent().deletingLastPathComponent()
            let package = prefix.appendingPathComponent("lib/node_modules/@plaud-ai/mcp")
            guard let data = try? Data(contentsOf: package.appendingPathComponent("package.json")),
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { continue }
            guard manifest.version == PlaudRuntime.mcpVersion else { foundOtherVersion = true; continue }
            let entry = package.appendingPathComponent("dist/index.js")
            if fm.isReadableFile(atPath: entry.path) { return PlaudRuntime(node: node, entrypoint: entry) }
        }
        if foundOtherVersion { throw PlaudError.versionMismatch(expected: PlaudRuntime.mcpVersion) }
        throw PlaudError.toolMissing
    }

    private struct Manifest: Decodable { let version: String }
}
