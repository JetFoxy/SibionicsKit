// GENERATED — do not edit.
// Source: shared Kotlin preamble declared by the generated cores, sha256 05077db062898bbdad4fe43af1ff54886bad8e95b4c6a6940341e44b4c019408
// Translator: Scripts/port-vendor-cores.py v0.1

// Shared runtime for the generated vendor cores. Mirrors the Kotlin preamble
// (Ptr, b, C_DONE, f32, uLt/uLe/uGt/uGe, sBorrow4, the little-endian readers and
// writers) and adds the value-type conversions the numeric contract requires.

import Foundation

/// Kotlin `ByteArray` with reference semantics: the recovered cores alias the same
/// bytes through more than one `Ptr`, so Swift arrays (value semantics) would drop
/// writes that cross a `Ptr` boundary.
final class ByteBuffer {
    var bytes: [UInt8]

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    init(count: Int32) {
        self.bytes = [UInt8](repeating: 0, count: Int(count))
    }

    var count: Int32 { Int32(bytes.count) }

    var isEmpty: Bool { bytes.isEmpty }

    func fill(_ value: UInt8) {
        for index in bytes.indices {
            bytes[index] = value
        }
    }

    /// Kotlin `ByteArray.copyInto(destination, destinationOffset, startIndex, endIndex)`.
    func copyInto(_ destination: ByteBuffer, _ destinationOffset: Int32 = 0, _ startIndex: Int32 = 0, _ endIndex: Int32? = nil) {
        let start = Int(startIndex)
        let end = endIndex.map { Int($0) } ?? bytes.count
        let slice = bytes[start..<end]
        let base = Int(destinationOffset)
        destination.bytes.replaceSubrange(base..<(base + slice.count), with: slice)
    }
}

struct Ptr {
    let buffer: ByteBuffer
    let off: Int32

    init(_ buffer: ByteBuffer, _ off: Int32 = 0) {
        self.buffer = buffer
        self.off = off
    }

    private init(buffer: ByteBuffer, off: Int32) {
        self.buffer = buffer
        self.off = off
    }

    func plus(_ delta: Int32) -> Ptr {
        Ptr(buffer: buffer, off: off &+ delta)
    }
}

let C_DONE: Int32 = -1

func b(_ value: Bool) -> Int32 { value ? 1 : 0 }

func f32(_ value: Double) -> Double { Double(Float(value)) }

func uLt(_ a: Int32, _ b: Int32) -> Bool { UInt32(bitPattern: a) < UInt32(bitPattern: b) }

func uLe(_ a: Int32, _ b: Int32) -> Bool { UInt32(bitPattern: a) <= UInt32(bitPattern: b) }

func uGt(_ a: Int32, _ b: Int32) -> Bool { UInt32(bitPattern: a) > UInt32(bitPattern: b) }

func uGe(_ a: Int32, _ b: Int32) -> Bool { UInt32(bitPattern: a) >= UInt32(bitPattern: b) }

/// Kotlin `Integer.compareUnsigned(a, b)`: -1, 0 or 1 from the UInt32 bit patterns.
func compareUnsigned(_ a: Int32, _ b: Int32) -> Int32 {
    let left = UInt32(bitPattern: a)
    let right = UInt32(bitPattern: b)
    if left < right { return -1 }
    if left > right { return 1 }
    return 0
}

func sBorrow4(_ a: Int32, _ b: Int32) -> Bool {
    let r = a &- b
    return ((a ^ b) & (a ^ r)) < 0
}

func u64ToDouble(_ value: Int64) -> Double { Double(UInt64(bitPattern: value)) }

func readI32(_ p: Ptr) -> Int32 {
    let base = Int(p.off)
    let bytes = p.buffer.bytes
    let value = UInt32(bytes[base])
        | (UInt32(bytes[base + 1]) << 8)
        | (UInt32(bytes[base + 2]) << 16)
        | (UInt32(bytes[base + 3]) << 24)
    return Int32(bitPattern: value)
}

func writeI32(_ p: Ptr, _ value: Int32) {
    let base = Int(p.off)
    let bits = UInt32(bitPattern: value)
    p.buffer.bytes[base] = UInt8(truncatingIfNeeded: bits)
    p.buffer.bytes[base + 1] = UInt8(truncatingIfNeeded: bits >> 8)
    p.buffer.bytes[base + 2] = UInt8(truncatingIfNeeded: bits >> 16)
    p.buffer.bytes[base + 3] = UInt8(truncatingIfNeeded: bits >> 24)
}

func readI64(_ p: Ptr) -> Int64 {
    let base = Int(p.off)
    let bytes = p.buffer.bytes
    var value: UInt64 = 0
    for index in 0..<8 {
        value |= UInt64(bytes[base + index]) << (8 * UInt64(index))
    }
    return Int64(bitPattern: value)
}

func writeI64(_ p: Ptr, _ value: Int64) {
    let base = Int(p.off)
    let bits = UInt64(bitPattern: value)
    for index in 0..<8 {
        p.buffer.bytes[base + index] = UInt8(truncatingIfNeeded: bits >> (8 * UInt64(index)))
    }
}

func readF32(_ p: Ptr) -> Double { Double(Float(bitPattern: UInt32(bitPattern: readI32(p)))) }

func writeF32(_ p: Ptr, _ value: Double) { writeI32(p, Int32(bitPattern: Float(value).bitPattern)) }

func readF64(_ p: Ptr) -> Double { Double(bitPattern: UInt64(bitPattern: readI64(p))) }

func writeF64(_ p: Ptr, _ value: Double) { writeI64(p, Int64(bitPattern: value.bitPattern)) }

/// Kotlin `Double.toInt()`: truncates toward zero and clamps; NaN becomes 0.
func clampToInt32(_ value: Double) -> Int32 {
    if value.isNaN { return 0 }
    if value <= Double(Int32.min) { return Int32.min }
    if value >= Double(Int32.max) { return Int32.max }
    return Int32(value)
}

func clampToInt32(_ value: Float) -> Int32 {
    if value.isNaN { return 0 }
    if value <= Float(Int32.min) { return Int32.min }
    if value >= Float(Int32.max) { return Int32.max }
    return Int32(value)
}

/// Kotlin `Double.toLong()`: truncates toward zero and clamps; NaN becomes 0.
func clampToInt64(_ value: Double) -> Int64 {
    if value.isNaN { return 0 }
    if value <= Double(Int64.min) { return Int64.min }
    if value >= Double(Int64.max) { return Int64.max }
    return Int64(value)
}

func clampToInt64(_ value: Float) -> Int64 {
    if value.isNaN { return 0 }
    if value <= Float(Int64.min) { return Int64.min }
    if value >= Float(Int64.max) { return Int64.max }
    return Int64(value)
}
