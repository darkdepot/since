import Darwin
import Foundation
import SinceMeetings

/// Hold from before a recording or probe starts until both tracks have closed.
public actor RecordingLock {
    public enum Failure: Error { case busy, unavailable }
    package static let busyMessage = "Уже идёт запись или сборка"

    private var descriptor: Int32
    private init(descriptor: Int32) { self.descriptor = descriptor }

    public static let fileName = EngineDirectory.recordingLockFileName

    public static func defaultDirectory(in applicationSupport: URL = URL.applicationSupportDirectory) -> URL {
        EngineDirectory.sharedRoot(in: applicationSupport)
    }

    public static func acquire() async throws -> RecordingLock {
        try acquire(in: defaultDirectory())
    }

    static func acquire(in directory: URL) throws -> RecordingLock {
        let file = directory.appending(path: fileName)
        // flock uses the open file description. Like the build script, reuse the
        // existing lock read-only; creation is needed only on the first launch.
        var fd = open(file.path, O_RDONLY | O_CLOEXEC)
        if fd < 0, errno == ENOENT {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            fd = open(file.path, O_RDONLY | O_CREAT | O_CLOEXEC, S_IRUSR | S_IWUSR)
        }
        guard fd >= 0 else { throw Failure.unavailable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(fd)
            throw busy ? Failure.busy : Failure.unavailable
        }
        return RecordingLock(descriptor: fd)
    }

    public func release() {
        if descriptor >= 0 {
            flock(descriptor, LOCK_UN)
            close(descriptor)
            descriptor = -1
        }
    }

    deinit {
        if descriptor >= 0 {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
    }
}
