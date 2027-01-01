import AppKit
import SwiftUI

/// Settings › Storage: what is stored, how big it is and where, with Show in Finder;
/// a database that failed to open says so with Try again instead of «0 recordings».
struct StorageScreen: View {
    @Bindable var model: AppModel
    @State private var size = "Measuring…"
    private var recordingsDirectory: URL? { (model.recordings?.settings ?? model.recordingSettings)?.directory }
    private struct SizeKey: Equatable {
        let count: Int
        let location: URL?
        let recordings: URL?
        let resetting: Bool
    }
    var body: some View {
        let location = model.databaseLocation
        VStack(alignment: .leading, spacing: DSSpace.s300) {
            DSSettingsPageHeader(title: "Storage")
            if let error = model.databaseError {
                DSErrorBanner(title: "Cannot open the database", detail: error, retry: model.retryDatabaseObservation)
            }
            DSSettingsCard {
                DSSettingsRow(title: "Recordings", detail: model.databaseError == nil ? CountFormat.phrase(model.noteCount, "recording") : "Unavailable") { EmptyView() }
                if let location {
                    DSCardDivider()
                    DSSettingsRow(title: "Size", detail: size) { EmptyView() }
                    DSCardDivider()
                    DSSettingsRow(title: "Location", detail: StorageUsage.displayPath(location)) {
                        DSButton(title: "Show in Finder", variant: .secondary) { StorageUsage.reveal(location) }
                            .dsShellMeasurement("storage-reveal")
                    }
                }
                if let controller = model.recordings {
                    DSCardDivider()
                    DSSettingsRow(title: "Meeting data") {
                        if controller.resetting {
                            Text(controller.activeID == nil ? "Resetting…" : "Waiting for Stop…").dsText(.footnote)
                        } else {
                            DSButton(title: "Reset…", variant: .secondary) { model.pendingRecordingDeletion = .reset }
                                .disabled(model.busy || controller.store == nil)
                        }
                    }
                }
            }
        }
        .padding(.top, DSSettingsMetrics.top - DSLayout.pageTop)
        .task(id: SizeKey(count: model.noteCount, location: location, recordings: recordingsDirectory,
                          resetting: model.recordings?.resetting ?? false)) {
            guard let location else { size = "Measuring…"; return }
            let recordings = recordingsDirectory
            let work = Task.detached(priority: .utility) {
                try await StorageUsage.totalBytes(database: location, recordings: recordings)
            }
            do {
                let bytes = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                if !Task.isCancelled { size = StorageUsage.text(bytes) }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { size = "Unavailable" }
            }
        }
    }
}

/// The database on disk: the SQLite file with its WAL and shared-memory sidecars,
/// plus the local recordings folder when available.
enum StorageUsage {
    static func bytes(at url: URL) -> Int64 {
        ["", "-wal", "-shm"].reduce(Int64(0)) { total, suffix in
            let path = url.path + suffix
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
            return total + size
        }
    }
    static func totalBytes(database: URL, recordings: URL?) async throws -> Int64 {
        let databaseBytes = bytes(at: database)
        guard let recordings else { return databaseBytes }
        return databaseBytes + (try await RecordingSettings.recordingBytes(in: recordings))
    }
    static func text(_ bytes: Int64) -> String {
        bytes == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
    /// «~/Library/Application Support/Since/since.sqlite».
    static func displayPath(_ url: URL) -> String { (url.path as NSString).abbreviatingWithTildeInPath }
    /// Selects the file in Finder, or opens its folder while the file does not exist yet.
    @MainActor static func reveal(_ url: URL) {
        if FileManager.default.fileExists(atPath: url.path) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        else { NSWorkspace.shared.open(url.deletingLastPathComponent()) }
    }
}
