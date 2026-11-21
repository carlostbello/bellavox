import CoreML
import Foundation
import LVCore

/// Stride-aware copies between `MLMultiArray` storage and owned Swift arrays. Every read checks
/// that the shape/stride extent fits the backing bytes, so malformed output is a typed error
/// instead of an unchecked buffer access.
enum MultiArrayIO {
    static func dims(_ array: MLMultiArray) -> [Int] { array.shape.map(\.intValue) }

    static func makeArray(_ shape: [Int], _ dataType: MLMultiArrayDataType, component: String, name: String) throws -> MLMultiArray {
        do {
            return try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: dataType)
        } catch {
            throw ModelError.loadFailed(component: component, reason: "cannot allocate tensor \(name)")
        }
    }

    private static func elementSize(_ dataType: MLMultiArrayDataType) -> Int? {
        switch dataType {
        case .float32, .int32: return 4
        #if arch(arm64)
        case .float16: return 2
        #endif
        case .double: return 8
        default: return nil
        }
    }

    /// Byte offsets are valid for `byteCount` bytes of storage.
    private static func checkExtent(shape: [Int], strides: [Int], elementSize: Int, byteCount: Int, name: String) throws {
        guard shape.count == strides.count, shape.allSatisfy({ $0 > 0 }), strides.allSatisfy({ $0 >= 0 }) else {
            throw InferenceError.invalidModelOutput("tensor \(name) has an invalid shape or strides")
        }
        var maxOffset = 0
        for d in shape.indices { maxOffset += (shape[d] - 1) * strides[d] }
        guard (maxOffset + 1) * elementSize <= byteCount else {
            throw InferenceError.invalidModelOutput("tensor \(name) extent exceeds its storage")
        }
    }

    /// Calls `body(logicalIndex, elementOffset)` for every element in row-major logical order.
    private static func forEachElement(shape: [Int], strides: [Int], _ body: (Int, Int) -> Void) {
        let rank = shape.count
        let count = shape.reduce(1, *)
        guard rank > 0, count > 0 else { return }
        var index = [Int](repeating: 0, count: rank)
        var offset = 0
        for logical in 0..<count {
            body(logical, offset)
            var d = rank - 1
            while d >= 0 {
                index[d] += 1
                offset += strides[d]
                if index[d] < shape[d] { break }
                offset -= strides[d] * shape[d]
                index[d] = 0
                d -= 1
            }
        }
    }

    /// Reads any float/int tensor as Float in row-major logical order.
    static func readFloats(_ array: MLMultiArray, name: String) throws -> [Float] {
        let dataType = array.dataType
        guard let size = elementSize(dataType) else {
            throw InferenceError.invalidModelOutput("tensor \(name) has an unsupported data type")
        }
        let shape = dims(array)
        let strides = array.strides.map(\.intValue)
        guard shape.count == strides.count, shape.allSatisfy({ $0 > 0 && $0 < 1 << 28 }) else {
            throw InferenceError.invalidModelOutput("tensor \(name) has an invalid shape")
        }
        let count = shape.reduce(1, *)
        var values = [Float](repeating: 0, count: count)
        try array.withUnsafeBytes { raw in
            try checkExtent(shape: shape, strides: strides, elementSize: size, byteCount: raw.count, name: name)
            guard let base = raw.baseAddress else { return }
            values.withUnsafeMutableBufferPointer { out in
                forEachElement(shape: shape, strides: strides) { logical, offset in
                    let byteOffset = offset * size
                    switch dataType {
                    case .float32: out[logical] = base.loadUnaligned(fromByteOffset: byteOffset, as: Float.self)
                    #if arch(arm64)
                    case .float16: out[logical] = Float(base.loadUnaligned(fromByteOffset: byteOffset, as: Float16.self))
                    #endif
                    case .double: out[logical] = Float(base.loadUnaligned(fromByteOffset: byteOffset, as: Double.self))
                    case .int32: out[logical] = Float(base.loadUnaligned(fromByteOffset: byteOffset, as: Int32.self))
                    default: break
                    }
                }
            }
        }
        return values
    }

    /// First element of a tensor as an integer (e.g. `token_id`, `encoder_length`).
    static func readScalarInt(_ array: MLMultiArray, name: String) throws -> Int {
        let dataType = array.dataType
        guard let size = elementSize(dataType), array.count >= 1 else {
            throw InferenceError.invalidModelOutput("tensor \(name) is empty or has an unsupported data type")
        }
        return try array.withUnsafeBytes { raw -> Int in
            guard raw.count >= size, let base = raw.baseAddress else {
                throw InferenceError.invalidModelOutput("tensor \(name) has no storage")
            }
            switch dataType {
            case .int32:
                return Int(base.loadUnaligned(as: Int32.self))
            case .float32:
                return try exactInt(Double(base.loadUnaligned(as: Float.self)), name: name)
            #if arch(arm64)
            case .float16:
                return try exactInt(Double(Float(base.loadUnaligned(as: Float16.self))), name: name)
            #endif
            case .double:
                return try exactInt(base.loadUnaligned(as: Double.self), name: name)
            default:
                throw InferenceError.invalidModelOutput("tensor \(name) has an unsupported data type")
            }
        }
    }

    /// First element of a tensor as Float (e.g. `token_prob`).
    static func readScalarFloat(_ array: MLMultiArray, name: String) throws -> Float {
        let dataType = array.dataType
        guard let size = elementSize(dataType), array.count >= 1 else {
            throw InferenceError.invalidModelOutput("tensor \(name) is empty or has an unsupported data type")
        }
        return try array.withUnsafeBytes { raw -> Float in
            guard raw.count >= size, let base = raw.baseAddress else {
                throw InferenceError.invalidModelOutput("tensor \(name) has no storage")
            }
            switch dataType {
            case .float32: return base.loadUnaligned(as: Float.self)
            #if arch(arm64)
            case .float16: return Float(base.loadUnaligned(as: Float16.self))
            #endif
            case .double: return Float(base.loadUnaligned(as: Double.self))
            case .int32: return Float(base.loadUnaligned(as: Int32.self))
            default: throw InferenceError.invalidModelOutput("tensor \(name) has an unsupported data type")
            }
        }
    }

    private static func exactInt(_ value: Double, name: String) throws -> Int {
        guard value.isFinite, value.rounded() == value, abs(value) < 1e9 else {
            throw InferenceError.invalidModelOutput("tensor \(name) is not an integer")
        }
        return Int(value)
    }

    /// Writes `count` logical row-major values produced by `value(i)` into a Float32 tensor,
    /// honouring its strides.
    static func writeFloats(_ array: MLMultiArray, name: String, _ value: (Int) -> Float) throws {
        guard array.dataType == .float32 else {
            throw InferenceError.invalidModelOutput("input tensor \(name) is not Float32")
        }
        let shape = dims(array)
        try array.withUnsafeMutableBytes { raw, strides in
            try checkExtent(shape: shape, strides: strides, elementSize: 4, byteCount: raw.count, name: name)
            guard let base = raw.baseAddress else { return }
            let pointer = base.assumingMemoryBound(to: Float.self)
            forEachElement(shape: shape, strides: strides) { logical, offset in
                pointer[offset] = value(logical)
            }
        }
    }

    /// Copies a contiguous Float buffer (row-major, same element count) into a Float32 tensor.
    static func writeFloats(_ array: MLMultiArray, name: String, from source: UnsafeBufferPointer<Float>) throws {
        guard source.count == array.count else {
            throw InferenceError.invalidModelOutput("input tensor \(name) element count mismatch")
        }
        try writeFloats(array, name: name) { source[$0] }
    }

    /// Sets every element of a Float32 tensor to `value`.
    static func fill(_ array: MLMultiArray, name: String, with value: Float) throws {
        try writeFloats(array, name: name) { _ in value }
    }

    /// Copies one tensor into another of the same shape (any readable type → Float32).
    static func copy(_ source: MLMultiArray, into destination: MLMultiArray, name: String) throws {
        guard dims(source) == dims(destination) else {
            throw InferenceError.invalidModelOutput("tensor \(name) has shape \(dims(source)), expected \(dims(destination))")
        }
        let values = try readFloats(source, name: name)
        try values.withUnsafeBufferPointer { try writeFloats(destination, name: name, from: $0) }
    }

    /// Stores `value` in the first element of an Int32 tensor (all of whose dims are 1).
    static func writeScalarInt32(_ array: MLMultiArray, name: String, _ value: Int32) throws {
        guard array.dataType == .int32, array.count == 1 else {
            throw InferenceError.invalidModelOutput("input tensor \(name) is not a single Int32")
        }
        array.withUnsafeMutableBytes { raw, _ in
            raw.storeBytes(of: value, toByteOffset: 0, as: Int32.self)
        }
    }
}
