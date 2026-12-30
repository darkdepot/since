import Accelerate
import Foundation

/// Frequency-domain weighted least-squares linear echo subtraction with overlap-save convolution.
enum LinearEchoSubtractor {
    static let sampleRate = 16_000
    static let fftLog2: vDSP_Length = 14
    static let fftSize = 1 << fftLog2 // 16,384
    static let halfSize = fftSize / 2 // 8,192
    static let hopSize = fftSize / 4 // 4,096
    static let preSamples = 512
    static let postSamples = 7_168
    static let filterLength = preSamples + postSamples + 1 // 7,681 (lags -512...7168)
    static let overlapSamples = filterLength - 1 // 7,680
    static let blockOutputSamples = fftSize - overlapSamples // 8,704
    static let windowSamples = 20 * sampleRate // 320,000
    static let stepSamples = 10 * sampleRate // 160,000
    static let micEnergyFloor: Double = 1e-6
    static let refEnergyThreshold: Double = 1e-6
    static let regularizationFraction: Double = 1e-5

    private static let hannWindow: [Float] = {
        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_DENORM))
        return window
    }()

    /// Packed real-FFT spectrum of a causalized room impulse response, pre-scaled for overlap-save IFFT.
    private struct FilterSpectrum {
        let real: [Float]
        let imag: [Float]
    }

    static func subtract(mic: [Float], reference: [Float]) throws -> [Float] {
        let count = mic.count
        guard count == reference.count, count >= fftSize else { return mic }
        try Task.checkCancellation()
        guard let setup = vDSP_create_fftsetup(fftLog2, FFTRadix(kFFTRadix2)) else { return mic }
        defer { vDSP_destroy_fftsetup(setup) }

        // Build anchor positions spaced every 10 s and deduplicate clamped 20 s estimation windows.
        let anchors: [Int]
        if count <= windowSamples {
            anchors = [0]
        } else {
            anchors = Array(stride(from: 0, to: count, by: stepSamples))
        }

        var windowStarts: [Int] = []
        var anchorFilterIndex: [Int] = []
        anchorFilterIndex.reserveCapacity(anchors.count)
        for anchor in anchors {
            let start = count <= windowSamples
                ? 0
                : min(max(0, anchor - windowSamples / 2), count - windowSamples)
            if let existing = windowStarts.firstIndex(of: start) {
                anchorFilterIndex.append(existing)
            } else {
                anchorFilterIndex.append(windowStarts.count)
                windowStarts.append(start)
            }
        }

        // Reusable scratch buffers for estimation and convolution.
        let scratch = Scratch()
        var filters: [FilterSpectrum?] = []
        filters.reserveCapacity(windowStarts.count)
        var anyFilter = false
        for start in windowStarts {
            try Task.checkCancellation()
            let end = min(count, start + windowSamples)
            let filter = try estimateFilter(
                mic: mic,
                reference: reference,
                range: start..<end,
                setup: setup,
                scratch: scratch
            )
            if filter != nil { anyFilter = true }
            filters.append(filter)
        }
        guard anyFilter else { return mic }

        // Overlap-save convolution with triangular blending between adjacent 10 s anchors.
        var output = mic
        var blockEchoA = [Float](repeating: 0, count: blockOutputSamples)
        var blockEchoB = [Float](repeating: 0, count: blockOutputSamples)
        var blockEchoC = [Float](repeating: 0, count: blockOutputSamples)

        for blockStart in stride(from: 0, to: count, by: blockOutputSamples) {
            try Task.checkCancellation()
            let blockEnd = min(blockStart + blockOutputSamples, count)
            let blockCount = blockEnd - blockStart

            // Determine distinct filter indices needed for [blockStart, blockEnd).
            var needed: [Int] = []
            func addNeeded(_ filterIdx: Int) {
                if filters[filterIdx] != nil && !needed.contains(filterIdx) {
                    needed.append(filterIdx)
                }
            }

            let firstAnchor = blockStart / stepSamples
            let lastAnchor = (blockEnd - 1) / stepSamples
            let maxAnchor = anchors.count - 1
            for a in min(firstAnchor, maxAnchor)...min(lastAnchor, maxAnchor) {
                addNeeded(anchorFilterIndex[a])
                if a + 1 <= maxAnchor {
                    addNeeded(anchorFilterIndex[a + 1])
                }
            }
            if needed.isEmpty { continue }

            // Load reference block [blockStart - postSamples ..< blockStart - postSamples + fftSize]
            // (since preSamples - overlapSamples == 512 - 7680 == -7168 == -postSamples).
            let refOffset = blockStart - postSamples
            scratch.refTime.withUnsafeMutableBufferPointer { dst in
                dst.initialize(repeating: 0)
                let srcLo = max(0, refOffset)
                let srcHi = min(count, refOffset + fftSize)
                if srcHi > srcLo {
                    let dstLo = srcLo - refOffset
                    reference.withUnsafeBufferPointer { src in
                        dst.baseAddress!.advanced(by: dstLo).update(from: src.baseAddress!.advanced(by: srcLo), count: srcHi - srcLo)
                    }
                }
            }
            forwardRealFFT(input: scratch.refTime, real: &scratch.xRe, imag: &scratch.xIm, setup: setup)

            // Convolve this reference block with each needed filter (at most 3, usually 1 or 2).
            func convolve(filterIdx: Int, into target: inout [Float]) {
                guard let filter = filters[filterIdx] else { return }
                multiplyPackedSpectrum(
                    xRe: scratch.xRe, xIm: scratch.xIm,
                    gRe: filter.real, gIm: filter.imag,
                    outRe: &scratch.zRe, outIm: &scratch.zIm
                )
                inverseRealFFT(real: &scratch.zRe, imag: &scratch.zIm, output: &scratch.timeOut, setup: setup)
                target.withUnsafeMutableBufferPointer { dst in
                    scratch.timeOut.withUnsafeBufferPointer { src in
                        dst.baseAddress!.update(from: src.baseAddress!.advanced(by: overlapSamples), count: blockCount)
                    }
                }
            }

            // Map needed filter indices to our 3 pre-allocated output buffers.
            assert(needed.count <= 3)
            if needed.count >= 1 { convolve(filterIdx: needed[0], into: &blockEchoA) }
            if needed.count >= 2 { convolve(filterIdx: needed[1], into: &blockEchoB) }
            if needed.count >= 3 { convolve(filterIdx: needed[2], into: &blockEchoC) }

            func echoSample(filterIdx: Int, offset: Int) -> Float {
                guard filters[filterIdx] != nil else { return 0 }
                if needed[0] == filterIdx { return blockEchoA[offset] }
                if needed.count >= 2 && needed[1] == filterIdx { return blockEchoB[offset] }
                return blockEchoC[offset]
            }

            if count <= windowSamples {
                // Single filter across the entire chunk.
                for j in 0..<blockCount {
                    output[blockStart + j] -= blockEchoA[j]
                }
            } else {
                let invStep = 1.0 / Float(stepSamples)
                for j in 0..<blockCount {
                    let t = blockStart + j
                    let anchorIdx = t / stepSamples
                    if anchorIdx >= maxAnchor {
                        let fi = anchorFilterIndex[maxAnchor]
                        output[t] -= echoSample(filterIdx: fi, offset: j)
                    } else {
                        let leftIdx = anchorFilterIndex[anchorIdx]
                        let rightIdx = anchorFilterIndex[anchorIdx + 1]
                        if leftIdx == rightIdx {
                            output[t] -= echoSample(filterIdx: leftIdx, offset: j)
                        } else {
                            let alpha = Float(t - anchorIdx * stepSamples) * invStep
                            let leftVal = echoSample(filterIdx: leftIdx, offset: j)
                            let rightVal = echoSample(filterIdx: rightIdx, offset: j)
                            output[t] -= (1.0 - alpha) * leftVal + alpha * rightVal
                        }
                    }
                }
            }
        }

        return output
    }

    private final class Scratch {
        var refTime = [Float](repeating: 0, count: fftSize)
        var micTime = [Float](repeating: 0, count: fftSize)
        var timeOut = [Float](repeating: 0, count: fftSize)
        var xRe = [Float](repeating: 0, count: halfSize)
        var xIm = [Float](repeating: 0, count: halfSize)
        var yRe = [Float](repeating: 0, count: halfSize)
        var yIm = [Float](repeating: 0, count: halfSize)
        var zRe = [Float](repeating: 0, count: halfSize)
        var zIm = [Float](repeating: 0, count: halfSize)
        var numRe = [Double](repeating: 0, count: halfSize)
        var numIm = [Double](repeating: 0, count: halfSize)
        var den = [Double](repeating: 0, count: halfSize)
    }

    private static func estimateFilter(
        mic: [Float],
        reference: [Float],
        range: Range<Int>,
        setup: FFTSetup,
        scratch: Scratch
    ) throws -> FilterSpectrum? {
        guard range.count >= fftSize else { return nil }

        for i in 0..<halfSize {
            scratch.numRe[i] = 0
            scratch.numIm[i] = 0
            scratch.den[i] = 0
        }
        var numDC: Double = 0
        var denDC: Double = 0
        var numNyq: Double = 0
        var denNyq: Double = 0
        var usedFrames = 0

        let lastStart = range.upperBound - fftSize
        for frameStart in stride(from: range.lowerBound, through: lastStart, by: hopSize) {
            try Task.checkCancellation()

            // Apply Hann window to reference and compute its energy.
            reference.withUnsafeBufferPointer { refPtr in
                hannWindow.withUnsafeBufferPointer { winPtr in
                    vDSP_vmul(
                        refPtr.baseAddress!.advanced(by: frameStart), 1,
                        winPtr.baseAddress!, 1,
                        &scratch.refTime, 1,
                        vDSP_Length(fftSize)
                    )
                }
            }
            var refEnergyFloat: Float = 0
            vDSP_svesq(scratch.refTime, 1, &refEnergyFloat, vDSP_Length(fftSize))
            if Double(refEnergyFloat) <= refEnergyThreshold { continue }

            // Apply Hann window to microphone and compute its energy for inverse-energy weighting.
            mic.withUnsafeBufferPointer { micPtr in
                hannWindow.withUnsafeBufferPointer { winPtr in
                    vDSP_vmul(
                        micPtr.baseAddress!.advanced(by: frameStart), 1,
                        winPtr.baseAddress!, 1,
                        &scratch.micTime, 1,
                        vDSP_Length(fftSize)
                    )
                }
            }
            var micEnergyFloat: Float = 0
            vDSP_svesq(scratch.micTime, 1, &micEnergyFloat, vDSP_Length(fftSize))
            let weight = 1.0 / (Double(micEnergyFloat) + micEnergyFloor)

            forwardRealFFT(input: scratch.refTime, real: &scratch.xRe, imag: &scratch.xIm, setup: setup)
            forwardRealFFT(input: scratch.micTime, real: &scratch.yRe, imag: &scratch.yIm, setup: setup)

            // Bin 0 (DC) and Bin N/2 (Nyquist) are packed into index 0 (realp[0] = DC, imagp[0] = Nyquist).
            let xDC = Double(scratch.xRe[0])
            let yDC = Double(scratch.yRe[0])
            numDC += weight * xDC * yDC
            denDC += weight * xDC * xDC

            let xNyq = Double(scratch.xIm[0])
            let yNyq = Double(scratch.yIm[0])
            numNyq += weight * xNyq * yNyq
            denNyq += weight * xNyq * xNyq

            // Bins 1 ..< halfSize: conj(X) * Y and |X|^2.
            for k in 1..<halfSize {
                let xr = Double(scratch.xRe[k])
                let xi = Double(scratch.xIm[k])
                let yr = Double(scratch.yRe[k])
                let yi = Double(scratch.yIm[k])
                scratch.numRe[k] += weight * (xr * yr + xi * yi)
                scratch.numIm[k] += weight * (xr * yi - xi * yr)
                scratch.den[k] += weight * (xr * xr + xi * xi)
            }
            usedFrames += 1
        }

        guard usedFrames > 0 else { return nil }

        var maxDen = max(denDC, denNyq)
        for k in 1..<halfSize {
            if scratch.den[k] > maxDen { maxDen = scratch.den[k] }
        }
        guard maxDen > 0 else { return nil }

        let reg = maxDen * regularizationFraction
        scratch.zRe[0] = Float(numDC / (denDC + reg))
        scratch.zIm[0] = Float(numNyq / (denNyq + reg))
        for k in 1..<halfSize {
            let d = scratch.den[k] + reg
            scratch.zRe[k] = Float(scratch.numRe[k] / d)
            scratch.zIm[k] = Float(scratch.numIm[k] / d)
        }

        // Convert H(f) to circular impulse response h[n] = IDFT(H).
        // Because the forward-FFT factor of 2 canceled in num/den, vDSP_fft_zrip(INVERSE) scales by fftSize.
        inverseRealFFT(real: &scratch.zRe, imag: &scratch.zIm, output: &scratch.timeOut, setup: setup)

        // Truncate impulse response to lags [-preSamples, postSamples] and pack into causal filter g[0..<filterLength].
        // Also fold the 1 / (4 * fftSize) overlap-save inverse FFT scaling into g once.
        let combinedScale = Float(1.0 / (Double(fftSize) * 4.0 * Double(fftSize)))
        scratch.refTime.withUnsafeMutableBufferPointer { dst in
            dst.initialize(repeating: 0)
            // Lags -preSamples ... -1 come from tail of circular buffer [fftSize - preSamples ..< fftSize].
            for i in 0..<preSamples {
                dst[i] = scratch.timeOut[fftSize - preSamples + i] * combinedScale
            }
            // Lags 0 ... postSamples come from head of circular buffer [0 ... postSamples].
            for i in 0...postSamples {
                dst[preSamples + i] = scratch.timeOut[i] * combinedScale
            }
        }

        var gRe = [Float](repeating: 0, count: halfSize)
        var gIm = [Float](repeating: 0, count: halfSize)
        forwardRealFFT(input: scratch.refTime, real: &gRe, imag: &gIm, setup: setup)
        return FilterSpectrum(real: gRe, imag: gIm)
    }

    private static func forwardRealFFT(input: [Float], real: inout [Float], imag: inout [Float], setup: FFTSetup) {
        input.withUnsafeBufferPointer { src in
            src.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { complexSrc in
                real.withUnsafeMutableBufferPointer { reBuf in
                    imag.withUnsafeMutableBufferPointer { imBuf in
                        var split = DSPSplitComplex(realp: reBuf.baseAddress!, imagp: imBuf.baseAddress!)
                        vDSP_ctoz(complexSrc, 2, &split, 1, vDSP_Length(halfSize))
                        vDSP_fft_zrip(setup, &split, 1, fftLog2, FFTDirection(FFT_FORWARD))
                    }
                }
            }
        }
    }

    private static func inverseRealFFT(real: inout [Float], imag: inout [Float], output: inout [Float], setup: FFTSetup) {
        real.withUnsafeMutableBufferPointer { reBuf in
            imag.withUnsafeMutableBufferPointer { imBuf in
                var split = DSPSplitComplex(realp: reBuf.baseAddress!, imagp: imBuf.baseAddress!)
                vDSP_fft_zrip(setup, &split, 1, fftLog2, FFTDirection(FFT_INVERSE))
                output.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { complexDst in
                        vDSP_ztoc(&split, 1, complexDst, 2, vDSP_Length(halfSize))
                    }
                }
            }
        }
    }

    private static func multiplyPackedSpectrum(
        xRe: [Float], xIm: [Float],
        gRe: [Float], gIm: [Float],
        outRe: inout [Float], outIm: inout [Float]
    ) {
        // Bin 0 (DC) and Bin N/2 (Nyquist) are packed in index 0 as two independent reals.
        outRe[0] = xRe[0] * gRe[0]
        outIm[0] = xIm[0] * gIm[0]
        for k in 1..<halfSize {
            let xr = xRe[k]
            let xi = xIm[k]
            let gr = gRe[k]
            let gi = gIm[k]
            outRe[k] = xr * gr - xi * gi
            outIm[k] = xr * gi + xi * gr
        }
    }
}
