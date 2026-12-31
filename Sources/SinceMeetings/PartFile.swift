import CryptoKit
import Darwin
import Foundation
import os
import WhisprCore

package enum PartFile {
    static let maxSamples = 3 * PCMClock.rate
    /// Scoped WAV read trackers keyed by token so parallel tests can count disk reads strictly under their own root.
    private static let readTrackers = OSAllocatedUnfairLock(initialState: [UUID: (prefix: String, count: Int)]())

    package static func beginWAVReadTracking(under root: URL) -> UUID {
        let token = UUID()
        let prefix = root.standardizedFileURL.path
        readTrackers.withLock { $0[token] = (prefix, 0) }
        return token
    }

    package static func endWAVReadTracking(_ token: UUID) -> Int {
        readTrackers.withLock { $0.removeValue(forKey: token)?.count ?? 0 }
    }

    private static func recordWAVRead(_ url: URL) {
        readTrackers.withLock { trackers in
            guard !trackers.isEmpty else { return }
            let path = url.standardizedFileURL.path
            for (token, entry) in trackers where path.hasPrefix(entry.prefix) {
                trackers[token] = (entry.prefix, entry.count + 1)
            }
        }
    }

    static func name(_ channel: Channel, _ number: Int, _ startUS: Int64) -> String {
        "\(channel.rawValue)-\(number)-\(startUS).wav"
    }

    static func syncDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw errno == ENOSPC ? MeetingAudioError.diskFull : .unavailable }
        defer { Darwin.close(fd) }
        guard fsync(fd) == 0 else { throw errno == ENOSPC ? MeetingAudioError.diskFull : .unavailable }
    }

    static func header(samples: Int) -> Data {
        var data = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ integer: T) {
            withUnsafeBytes(of: integer.littleEndian) { data.append(contentsOf: $0) }
        }
        append(UInt32(36 + samples * 2))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(PCMClock.rate))
        append(UInt32(PCMClock.rate * 2))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(UInt32(samples * 2))
        return data
    }

    static func seal(samples: [Int16], channel: Channel, number: Int, start: Int64,
                     directory: URL, repairing expectedDigest: String? = nil, probe: WriteProbe) throws -> AudioPart {
        guard (1...maxSamples).contains(samples.count) else { throw MeetingAudioError.invalidBuffer }
        let startUS = PCMClock.time(start)
        let destination = directory.appending(path: name(channel, number, startUS))
        let temporary = directory.appending(path: UUID().uuidString + ".tmp")
        let fd = open(temporary.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw errno == ENOSPC ? MeetingAudioError.diskFull : .unavailable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let prefix = header(samples: samples.count)
        try file.write(contentsOf: Data(count: prefix.count))
        let pcm = samples.withUnsafeBytes { Data($0) } // Apple Silicon PCM is little-endian.
        try file.write(contentsOf: pcm)
        try file.seek(toOffset: 0)
        try file.write(contentsOf: prefix)
        try probe(channel, .beforeSeal)
        guard fcntl(fd, F_FULLFSYNC) == 0 else { throw errno == ENOSPC ? MeetingAudioError.diskFull : .unavailable }
        try file.close()
        let sha256 = digest(prefix + pcm)
        // Recording always requires a new name. Only a verified repair can replace a damaged copy.
        if let expectedDigest, sha256 != expectedDigest { throw MeetingAudioError.invalidWAV }
        let flags = expectedDigest == nil ? UInt32(RENAME_EXCL) : 0
        guard renamex_np(temporary.path, destination.path, flags) == 0 else {
            throw errno == ENOSPC ? MeetingAudioError.diskFull : .unavailable
        }
        try syncDirectory(directory)
        try probe(channel, .afterRename)
        return AudioPart(number: number, startUS: startUS, sampleCount: samples.count,
                         file: destination, sha256: sha256)
    }

    package static func inspect(_ url: URL, channel: Channel) throws -> AudioPart {
        try inspectWithSamples(url, channel: channel).part
    }

    package static func inspectWithSamples(_ url: URL, channel: Channel) throws -> (part: AudioPart, samples: [Int16]) {
        recordWAVRead(url)
        let fields = url.deletingPathExtension().lastPathComponent.split(separator: "-")
        guard fields.count == 3, let number = Int(fields[1]), number >= 0,
              let us = Int64(fields[2]), (0...PCMClock.maximumUS).contains(us),
              name(channel, number, us) == url.lastPathComponent else { throw MeetingAudioError.invalidWAV }
        // Check and read the same file without a second path lookup for each sealed WAV.
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { throw CocoaError(.fileReadNoSuchFile) }
            if errno == ELOOP { throw MeetingAudioError.invalidWAV }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw MeetingAudioError.unavailable }
        let size = Int(info.st_size)
        guard info.st_mode & S_IFMT == S_IFREG,
              size > 44, size <= 44 + 2 * maxSamples, size.isMultiple(of: 2) else {
            throw MeetingAudioError.invalidWAV
        }
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: size) ?? Data()
        let count = (size - 44) / 2
        guard data.count == size, data.prefix(44) == header(samples: count),
              PCMClock.time(try PCMClock.frame(us)) == us else { throw MeetingAudioError.invalidWAV }
        let samples = [Int16](unsafeUninitializedCapacity: count) { buffer, initialized in
            data.copyBytes(to: UnsafeMutableRawBufferPointer(buffer), from: 44..<size)
            initialized = count
        }
        let part = AudioPart(number: number, startUS: us, sampleCount: count, file: url, sha256: digest(data))
        return (part, samples)
    }

    package static func digestFile(_ url: URL) throws -> String {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { throw CocoaError(.fileReadNoSuchFile) }
            if errno == ELOOP { throw MeetingAudioError.invalidPackedAudio }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw MeetingAudioError.unavailable }
        guard info.st_mode & S_IFMT == S_IFREG else { throw MeetingAudioError.invalidPackedAudio }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let hex = Array("0123456789abcdef".utf8)
        let bytes = hasher.finalize().flatMap { [hex[Int($0 >> 4)], hex[Int($0 & 15)]] }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Reuse the recorder's PCM format and integrity checks for a clipped part.
    package static func copySlice(_ part: AudioPart, channel: Channel, frames: Range<Int>, number: Int, start: Int64,
                                  directory: URL) throws -> AudioPart {
        let pcm = try samples(part, offset: frames.lowerBound, count: frames.count)
        return try seal(samples: pcm, channel: channel, number: number, start: start,
                        directory: directory, probe: { _, _ in })
    }

    private static func digest(_ data: Data) -> String {
        let hex = Array("0123456789abcdef".utf8)
        let bytes = SHA256.hash(data: data).flatMap { [hex[Int($0 >> 4)], hex[Int($0 & 15)]] }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Computes the exact SHA-256 digest a sealed WAV file for `samples` would have, without writing a WAV.
    package static func canonicalDigest(samples: [Int16]) -> String {
        let prefix = header(samples: samples.count)
        let pcm = samples.withUnsafeBytes { Data($0) }
        return digest(prefix + pcm)
    }

    package static func samples(_ part: AudioPart, offset: Int, count: Int) throws -> [Int16] {
        recordWAVRead(part.file)
        let handle = try FileHandle(forReadingFrom: part.file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(44 + 2 * offset))
        guard let data = try handle.read(upToCount: 2 * count), data.count == 2 * count else {
            throw MeetingAudioError.invalidWAV
        }
        return [Int16](unsafeUninitializedCapacity: count) { buffer, initialized in
            data.copyBytes(to: UnsafeMutableRawBufferPointer(buffer))
            initialized = count
        }
    }
}

extension PartFile {
    /// Both directories belong to the same catalog. Sealed WAVs are immutable.
    /// Place before commit so either name remains usable after a crash. An APFS clone
    /// shares the sealed blocks like a hard link at about a third of its cost.
    static func link(_ part: AudioPart, channel: Channel, to target: URL) throws {
        let source = try inspect(part.file, channel: channel)
        guard source.sha256 == part.sha256, source.sampleCount == part.sampleCount else {
            throw MeetingAudioError.invalidWAV
        }
        var placed = clonefile(part.file.path, target.path, UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY)) == 0
        // A volume without clones (not APFS) keeps the hard link.
        if !placed, errno == ENOTSUP || errno == EXDEV { placed = Darwin.link(part.file.path, target.path) == 0 }
        if !placed {
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard try inspect(target, channel: channel).sha256 == part.sha256 else { throw MeetingAudioError.invalidWAV }
        }
    }
}
