import Accelerate
import Foundation
import WhisprCore

enum EchoAlignment {
    // Two seconds at 8 kHz, zero-padded for linear rather than circular correlation.
    private static let logSize: vDSP_Length = 15
    private static let size = 1 << logSize
    private static let window = 32_000 // frames of the 16 kHz derivatives

    static func measure(_ audio: EchoAudio) throws -> [EchoPart] {
        let starts = audio.outputStartsUS
        guard audio.rebuildJournalComplete, let setup = vDSP_create_fftsetup(logSize, FFTRadix(kFFTRadix2)) else {
            return starts.map { EchoPart(startUS: $0) }
        }
        defer { vDSP_destroy_fftsetup(setup) }
        return try zip(starts, starts.dropFirst() + [audio.micEndUS]).map { startUS, endUS in
            let end = min(EchoAudio.frame(endUS), audio.mic.end, audio.remote.end)
            var lags: [Int64] = []
            for start in stride(from: EchoAudio.frame(startUS), to: end, by: window) {
                try Task.checkCancellation()
                guard end - start >= window else { break }
                let range = start..<start + window
                guard !audio.mic.gaps.contains(where: { $0.overlaps(range) }),
                      !audio.remote.gaps.contains(where: { $0.overlaps(range) }) else { continue }
                do {
                    let mac = try audio.remote.read(range)
                    guard vDSP.maximumMagnitude(mac) > 0 else { continue }
                    if let lag = correlate(try audio.mic.read(range), mac, setup) { lags.append(lag) }
                } catch {
                    try Task.checkCancellation()
                    return EchoPart(startUS: startUS)
                }
            }
            guard lags.count >= 10 else { return EchoPart(startUS: startUS) }
            let median = EchoScoring.median(lags.sorted())
            let agreeing = lags.filter { abs($0 - median) <= 10_000 }.count
            return EchoPart(startUS: startUS, lagUS: agreeing * 2 >= lags.count ? median : nil)
        }
    }

    private static func transform(_ real: inout [Float], _ imag: inout [Float], _ setup: FFTSetup, inverse: Bool) {
        real.withUnsafeMutableBufferPointer { re in
            imag.withUnsafeMutableBufferPointer { im in
                var vector = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                vDSP_fft_zip(setup, &vector, 1, logSize, FFTDirection(inverse ? FFT_INVERSE : FFT_FORWARD))
            }
        }
    }

    private static func spectrum(_ input: [Float], _ setup: FFTSetup) -> (real: [Float], imag: [Float]) {
        var real = [Float](repeating: 0, count: size)
        var imag = real
        let mean = vDSP.mean(input)
        for i in 0..<input.count / 2 {
            real[i] = (input[2 * i] + input[2 * i + 1]) * 0.5 - mean
        }
        transform(&real, &imag, setup, inverse: false)
        return (real, imag)
    }

    private static func correlate(_ mic: [Float], _ mac: [Float], _ setup: FFTSetup) -> Int64? {
        let near = spectrum(mic, setup), far = spectrum(mac, setup)
        // near * conjugate(far): positive lag means the echo arrived later.
        var real = vDSP.add(vDSP.multiply(near.real, far.real), vDSP.multiply(near.imag, far.imag))
        var imag = vDSP.subtract(vDSP.multiply(near.imag, far.real), vDSP.multiply(near.real, far.imag))
        let magnitude = vDSP.hypot(real, imag)
        let floor = max(Float.leastNormalMagnitude, vDSP.maximum(magnitude) * 1e-10)
        let scale = vDSP.threshold(magnitude, to: floor, with: .clampToThreshold)
        real = vDSP.divide(real, scale)
        imag = vDSP.divide(imag, scale)
        transform(&real, &imag, setup, inverse: true)
        let lags = -4000...8000
        func peak(_ lag: Int) -> Float { abs(real[lag >= 0 ? lag : size + lag]) }
        guard let best = lags.max(by: { peak($0) < peak($1) }), peak(best) > 0 else { return nil }
        let rival = lags.lazy.filter { abs($0 - best) > 16 }.map(peak).max() ?? 0
        return peak(best) >= 1.5 * rival ? Int64(best) * 125 : nil
    }
}
