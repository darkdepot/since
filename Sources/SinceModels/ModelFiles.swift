import CryptoKit
import Darwin
import Foundation
import WhisprCore

struct ModelFiles {
    let root: URL
    private let lock: Int32

    init(root: URL) throws {
        guard root.isFileURL else { throw ModelPreparationError.unsafePath(root.path) }
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let directory = root.appending(path: "Models")
        try Self.ensureDirectory(directory)
        lock = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard lock >= 0 else { throw Self.posixError() }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            let error = errno
            close(lock)
            if error == EWOULDBLOCK { throw ModelPreparationError.busy }
            throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }
    }

    func unlock() {
        flock(lock, LOCK_UN)
        close(lock)
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func ensureDirectory(_ url: URL) throws {
        guard mkdir(url.path, 0o700) == 0 || errno == EEXIST else { throw posixError() }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw ModelPreparationError.unsafePath(url.path)
        }
    }

    func destination(for file: ModelFile) throws -> URL {
        let parts = file.path.components(separatedBy: "/")
        guard parts.count >= 2, parts.first == "Models", parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ModelPreparationError.unsafePath(file.path)
        }
        var directory = root.appending(path: "Models")
        for component in parts.dropFirst().dropLast() {
            directory.append(path: component)
            try Self.ensureDirectory(directory)
        }
        return directory.appending(path: parts.last!)
    }

    static func openPartial(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw posixError() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            close(fd)
            throw ModelPreparationError.unsafePath(url.path)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func reader(_ url: URL) throws -> FileHandle? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw ModelPreparationError.unsafePath(url.path)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func verified(_ url: URL, file: ModelFile) throws -> Bool {
        guard let input = try reader(url) else { return false }
        defer { try? input.close() }
        guard try input.seekToEnd() == file.size else { return false }
        try input.seek(toOffset: 0)
        var hash = SHA256()
        while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == file.sha256
    }

    static func copy(_ file: ModelFile, from folder: URL, to output: FileHandle,
                     report: (Int64) -> Void) throws {
        guard folder.isFileURL else { throw ModelPreparationError.unsafePath(folder.path) }
        guard let input = try reader(folder.appending(path: file.path)) else {
            throw ModelPreparationError.missing(file.path)
        }
        defer { try? input.close() }
        guard try input.seekToEnd() == file.size else { throw ModelPreparationError.integrity(file.path) }
        try input.seek(toOffset: 0)
        var count: Int64 = 0
        while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            count += Int64(chunk.count)
            guard count <= file.size else { throw ModelPreparationError.integrity(file.path) }
            try output.write(contentsOf: chunk)
            report(count)
        }
    }

    static func install(_ part: URL, at destination: URL) throws {
        guard rename(part.path, destination.path) == 0 else { throw posixError() }
    }
}
