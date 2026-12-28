import AVFoundation
import Foundation
import Testing
@testable import WhisprAnalysis
import WhisprCore
import WhisprMeetings

struct GigaAMAudioTests {
    private func syntheticWav(_ file: URL, rate: Double, format: AVAudioCommonFormat, frames: Int) throws {
        let pcm = try #require(AVAudioFormat(commonFormat: format, sampleRate: rate, channels: 1, interleaved: false))
        let output = try AVAudioFile(forWriting: file, settings: pcm.settings, commonFormat: format, interleaved: false)
        guard frames > 0 else { return }
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: UInt32(frames)))
        buffer.frameLength = UInt32(frames)
        for i in 0..<frames {
            if format == .pcmFormatInt16 { buffer.int16ChannelData![0][i] = Int16(i % 1000) }
            else { buffer.floatChannelData![0][i] = Float(i % 1000) / 32768 }
        }
        try output.write(from: buffer)
    }

    @Test func emptyAndDerivedAndCleanAnd24kInputs() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (index, source) in [(16000, AVAudioCommonFormat.pcmFormatInt16), (16000, .pcmFormatFloat32),
                                (24000, .pcmFormatInt16)].enumerated() {
            let file = folder.appending(path: "\(index).wav")
            try syntheticWav(file, rate: Double(source.0), format: source.1, frames: source.0)
            let samples = try GigaAMAudio.samples(from: file)
            #expect(samples.count == 16000 && samples.contains { $0 > 0.01 })
        }
        let empty = folder.appending(path: "empty.wav")
        try syntheticWav(empty, rate: 16000, format: .pcmFormatInt16, frames: 0)
        #expect(try GigaAMAudio.samples(from: empty).isEmpty)
    }

    @Test func windowReadsMatchConvertedPCMOnOverlapsAndAfterSeeks() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (rate, format) in [(16_000, AVAudioCommonFormat.pcmFormatInt16), (16_000, .pcmFormatFloat32),
                               (24_000, .pcmFormatInt16)] {
            let url = dir.appending(path: "fiction.wav")
            try syntheticWav(url, rate: Double(rate), format: format, frames: rate * 2)
            let original = try GigaAMAudio.samples(from: url)
            let input = try GigaAMAudio.Input(file: url)
            #expect(input.count == original.count)
            for window in [16_000..<25_000, 0..<18_000, 24_000..<original.count] {
                #expect(try Array(input.read(window)) == Array(original[window]))
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WHISPR_LOCAL_CALLS_ROOT"].map {
        FileManager.default.fileExists(atPath: URL(filePath: $0).appending(path: "Models/GigaAMCoreML/tokens.json").path)
    } == true))
    func clientAcceptsAllThreePCMFormatsWithOnlyCoreMLPresent() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appending(path: "Models"), withIntermediateDirectories: true)
        let kit = URL(filePath: try #require(ProcessInfo.processInfo.environment["WHISPR_LOCAL_CALLS_ROOT"]))
        let path = "Models/GigaAMCoreML"
        try fm.createSymbolicLink(at: root.appending(path: path), withDestinationURL: kit.appending(path: path))
        let client = RecognitionClient(kit: ModelKit(root: root))
        for (index, input) in [(16000, AVAudioCommonFormat.pcmFormatInt16), (16000, .pcmFormatFloat32),
                               (24000, .pcmFormatInt16)].enumerated() {
            let url = root.appending(path: "input-\(index).wav")
            try syntheticWav(url, rate: Double(input.0), format: input.1, frames: input.0)
            let result = try await client.recognize(wav: url, track: index == 2 ? .remote : .mic)
            #expect(result.durationUS == 1_000_000)
            #expect(result.words.allSatisfy { $0.span.startUS >= 0 && $0.span.endUS <= 1_000_000 })
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WHISPR_LOCAL_CALLS_ROOT"].map {
        FileManager.default.fileExists(atPath: URL(filePath: $0).appending(path: "Models/GigaAMCoreML/tokens.json").path)
    } == true))
    func syntheticWordAcrossEncoderSeamIsRecognizedOnce() async throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["WHISPR_LOCAL_CALLS_ROOT"]))
        let (cuts, words) = try await TestCatalog.runBlocking {
            let recognizer = try GigaAMRecognizer(models: root.appending(path: "Models/GigaAMCoreML"))
            // eSpeak NG 1.52, Russian voice, default rate: «библиотека». No recorded audio.
            let fixture = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "Fixtures/synthetic-library.wav")
            let word = try GigaAMAudio.samples(from: fixture)
            var samples = Array(repeating: Float.zero, count: 18 * 16_000)
            let seam = 9 * 16_000
            // The VAD stays in speech. Its minimum used to force an independent
            // decode at this exact sample, halfway through the synthetic word.
            var probabilities = Array(repeating: Float(0.9), count: samples.count / 640)
            probabilities[seam / 640] = 0.36
            let utterances = GigaAMSegmentation.utterances(probabilities: probabilities, samples: samples.count)
            let start = seam - 3200
            samples.replaceSubrange(start..<start + word.count, with: word)
            let result = try recognizer.recognize(.init(samples), utterances: utterances)
            return (result.cuts, result.words)
        }
        let seam = 9 * 16_000
        #expect(cuts == [0..<seam, seam..<18 * 16_000])
        #expect(words.map(\.text) == ["библиотека"])
        let span = try #require(words.first?.span)
        #expect(span.startUS < 9_000_000 && 9_000_000 < span.endUS)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WHISPR_LOCAL_CALLS_ROOT"].map {
        FileManager.default.fileExists(atPath: URL(filePath: $0).appending(path: "Models/GigaAMCoreML/tokens.json").path)
    } == true))
    func voicedSeamKeepsAQuieterWordBetweenPhrases() async throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["WHISPR_LOCAL_CALLS_ROOT"]))
        let texts = try await TestCatalog.runBlocking {
            let recognizer = try GigaAMRecognizer(models: root.appending(path: "Models/GigaAMCoreML"))
            let fixtures = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "Fixtures")
            let phrase = try GigaAMAudio.samples(from: fixtures.appending(path: "synthetic-lighthouse.wav"))
            let word = try GigaAMAudio.samples(from: fixtures.appending(path: "synthetic-library.wav"))
            let side = Array(repeating: phrase, count: 3).flatMap { $0 }
            var samples = side + word.map { $0 * 0.45 } + Array(repeating: 0, count: 2400) + side
            for i in samples.indices {
                samples[i] += 0.025 * sin(Float(i) * .pi * 2 * 131 / 16_000)
            }
            return try recognizer.recognize(.init(samples), utterances: [0..<samples.count]).words.map(\.text)
        }
        let phraseWords = "на острове построили маяк и покрасили дверь в белый цвет".components(separatedBy: " ")
        let sideWords = Array(repeating: phraseWords, count: 3).flatMap { $0 }
        #expect(texts == sideWords + ["библиотека"] + sideWords)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WHISPR_LOCAL_CALLS_ROOT"].map {
        FileManager.default.fileExists(atPath: URL(filePath: $0).appending(path: "Models/GigaAMCoreML/tokens.json").path)
    } == true))
    func disjointPausePreservesTheEndAndStartOfEachPhrase() async throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["WHISPR_LOCAL_CALLS_ROOT"]))
        let repeats = 13
        let texts = try await TestCatalog.runBlocking {
            let recognizer = try GigaAMRecognizer(models: root.appending(path: "Models/GigaAMCoreML"))
            // One fictional Milena phrase from the S6 generator, with its 100 ms pause.
            let fixture = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "Fixtures/synthetic-lighthouse.wav")
            let phrase = try GigaAMAudio.samples(from: fixture)
            var samples = Array(repeating: Float.zero, count: 45 * 16_000)
            for i in 0..<repeats {
                let offset = i * phrase.count
                samples.replaceSubrange(offset..<offset + phrase.count, with: phrase)
            }
            return try recognizer.wholeTrack(.init(samples)).words.map(\.text)
        }
        let expected = "на острове построили маяк и покрасили дверь в белый цвет".components(separatedBy: " ")
        #expect(texts == Array(repeating: expected, count: repeats).flatMap { $0 })
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WHISPR_GATE_SYNTHETIC_MODELS"] != nil))
    func compiledCPUHeadRecognizesFictionAndBoundsWords() throws {
        let env = ProcessInfo.processInfo.environment
        let models = URL(filePath: try #require(env["WHISPR_GATE_SYNTHETIC_MODELS"]))
        let wav = URL(filePath: try #require(env["WHISPR_GATE_SYNTHETIC_WAV"]))
        let recognizer = try GigaAMRecognizer(models: models)
        let empty = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: empty) }
        try syntheticWav(empty, rate: 16000, format: .pcmFormatInt16, frames: 0)
        #expect(try recognizer.recognize(empty).isEmpty)
        #expect(try recognizer.utterances(in: .init([])).isEmpty)
        #expect(try recognizer.words(in: [], chunks: []).isEmpty)
        let longSilence = Array(repeating: Float(0), count: 480_000)
        #expect(try recognizer.utterances(in: .init(longSilence)).isEmpty)
        #expect(try recognizer.words(in: longSilence, chunks: [0..<480_000]).isEmpty)
        let words = try recognizer.recognize(wav)
        let duration = Int64(try GigaAMAudio.samples(from: wav).count) * 1_000_000 / 16_000
        #expect(!words.isEmpty)
        #expect(words.allSatisfy { $0.span.startUS >= 0 && $0.span.endUS <= duration })
        print("Synthetic CPU words: \(words.count)")
    }
}
