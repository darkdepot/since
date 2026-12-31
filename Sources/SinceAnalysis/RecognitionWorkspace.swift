import Darwin
import Foundation

/// One attempt owns the temporary audio used during processing.
final class RecognitionWorkspace: Sendable {
    static let prefix = "WhisprRecognition-"
    let directory: URL
    private let lease: FileHandle

    init(in root: URL = FileManager.default.temporaryDirectory) throws {
        let id = UUID().uuidString
        let staging = root.appending(path: id)
        directory = root.appending(path: Self.prefix + id)
        let fm = FileManager.default
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // Publish the name only after acquiring its lock. Concurrent startup cleanup skips live attempts.
        do {
            let fd = open(staging.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK)
            guard fd >= 0 else { throw RecognitionFailure.workerFailed }
            lease = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try fm.moveItem(at: staging, to: directory)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    static func removeAbandoned(in root: URL = FileManager.default.temporaryDirectory) throws {
        let fm = FileManager.default
        for name in try fm.contentsOfDirectory(atPath: root.path) where name.hasPrefix(prefix) {
            guard UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else { continue }
            let path = root.appending(path: name)
            let fd = open(path.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK)
            if fd < 0 {
                if [EWOULDBLOCK, ENOENT, ENOTDIR, ELOOP].contains(errno) { continue }
                throw RecognitionFailure.workerFailed
            }
            defer { close(fd) }
            do { try fm.removeItem(at: path) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
        }
    }
}
