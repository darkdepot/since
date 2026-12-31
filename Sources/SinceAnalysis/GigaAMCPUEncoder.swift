import Accelerate
import CoreML
import Darwin
import WhisprCore

/// One CPU execution context for the installed Core ML encoder and all its input lengths.
final class GigaAMCPUEncoder {
    private let graph: bnns_graph_t
    private let context: bnns_graph_context_t
    private let wave: Int
    private let frames: Int
    private let encoded: Int

    init(model: URL) throws {
        // A read-only mapping avoids retaining a second heap copy of the weights.
        // tmpfile is unlinked and contains only the model, never audio or activations.
        guard let file = tmpfile() else { throw GigaAMError.invalidInput }
        defer { fclose(file) }
        let options = BNNSGraphCompileOptionsMakeDefault()
        guard options.data != nil else { throw GigaAMError.invalidInput }
        defer { BNNSGraphCompileOptionsDestroy(options) }
        BNNSGraphCompileOptionsSetOutputFD(options, fileno(file))
        graph = BNNSGraphCompileFromFile(model.path, nil, options)
        guard graph.data != nil else { throw GigaAMError.invalidInput }
        wave = BNNSGraphGetArgumentPosition(graph, nil, "wave")
        frames = BNNSGraphGetArgumentPosition(graph, nil, "frames")
        encoded = BNNSGraphGetArgumentPosition(graph, nil, "encoded")
        context = BNNSGraphContextMake(graph)
        guard context.data != nil, BNNSGraphGetArgumentCount(graph, nil) == 3,
              Set([wave, frames, encoded]) == Set(0..<3) else { throw GigaAMError.invalidInput }
    }

    deinit {
        if context.data != nil { BNNSGraphContextDestroy(context) }
        munmap(graph.data, graph.size)
    }

    private func outputShape(samples: Int) throws -> [NSNumber] {
        var input: [UInt64] = [1, 1, UInt64(samples)]
        var output = [UInt64](repeating: 0, count: 3)
        let status = input.withUnsafeMutableBufferPointer { source in
            output.withUnsafeMutableBufferPointer { target in
                var shapes = [bnns_graph_shape_t](repeating: bnns_graph_shape_t(), count: 3)
                shapes[wave] = bnns_graph_shape_t(rank: source.count, shape: source.baseAddress)
                shapes[encoded] = bnns_graph_shape_t(rank: target.count, shape: target.baseAddress)
                return BNNSGraphContextSetDynamicShapes(context, nil, shapes.count, &shapes)
            }
        }
        guard status == 0, output[0] == 1, output[1] == GigaAMSegmentation.frameCount(samples),
              output[2] > 0 else { throw GigaAMError.invalidOutput }
        return output.map { NSNumber(value: $0) }
    }

    func encode(_ samples: ArraySlice<Float>) throws -> MLMultiArray {
        guard samples.count >= 320 else { throw GigaAMError.invalidInput }
        let result = try MLMultiArray(shape: outputShape(samples: samples.count), dataType: .float32)
        var features = Int32((samples.count - 320) / 160 + 1)
        let status = samples.withUnsafeBytes { pcm in
            withUnsafeMutableBytes(of: &features) { length in
                result.withUnsafeMutableBytes { output, _ in
                    var args = [bnns_graph_argument_t](repeating: bnns_graph_argument_t(), count: 3)
                    // BNNS uses one pointer type for inputs and outputs. Only encoded is writable.
                    args[wave].data_ptr = UnsafeMutableRawPointer(mutating: pcm.baseAddress)
                    args[wave].data_ptr_size = pcm.count
                    args[frames].data_ptr = length.baseAddress
                    args[frames].data_ptr_size = length.count
                    args[encoded].data_ptr = output.baseAddress
                    args[encoded].data_ptr_size = output.count
                    return BNNSGraphContextExecute(context, nil, args.count, &args, 0, nil)
                }
            }
        }
        guard status == 0 else { throw GigaAMError.invalidOutput }
        return result
    }
}
