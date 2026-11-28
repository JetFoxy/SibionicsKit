#!/usr/bin/env python3
"""Translator coverage for the mappings the numeric contract promises.

Run from the repository root:

    python3 Scripts/test_port_vendor_cores.py

The preamble below is the V115G shared-helper block verbatim. It has to be here
because the translator refuses to borrow VendorRuntime.swift for a preamble it
has not verified, and the fixture must pass that check.
"""

import importlib.util
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("port-vendor-cores.py")
SPEC = importlib.util.spec_from_file_location("port_vendor_cores", SCRIPT)
translator = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(translator)

PREAMBLE = """\
private data class Ptr(val bytes: ByteArray, val off: Int = 0) {
    fun plus(delta: Int): Ptr = Ptr(bytes, off + delta)
}
private fun b(value: Boolean): Int = if (value) 1 else 0
private const val C_DONE = -1
private fun f32(value: Double): Double = value.toFloat().toDouble()
private fun uLt(a: Int, b: Int): Boolean = Integer.compareUnsigned(a, b) < 0
private fun uLe(a: Int, b: Int): Boolean = Integer.compareUnsigned(a, b) <= 0
private fun uGt(a: Int, b: Int): Boolean = Integer.compareUnsigned(a, b) > 0
private fun uGe(a: Int, b: Int): Boolean = Integer.compareUnsigned(a, b) >= 0
private fun u64ToDouble(value: Long): Double = java.lang.Long.toUnsignedString(value).toDouble()
private fun sBorrow4(a: Int, b: Int): Boolean { val r = a - b; return ((a xor b) and (a xor r)) < 0 }
private fun readI32(p: Ptr): Int =
    (p.bytes[p.off].toInt() and 0xff) or ((p.bytes[p.off + 1].toInt() and 0xff) shl 8) or
        ((p.bytes[p.off + 2].toInt() and 0xff) shl 16) or (p.bytes[p.off + 3].toInt() shl 24)
private fun writeI32(p: Ptr, value: Int) { for (i in 0..3) p.bytes[p.off + i] = (value ushr (8 * i)).toByte() }
private fun readI64(p: Ptr): Long = (0..7).fold(0L) { a, i -> a or ((p.bytes[p.off + i].toLong() and 0xffL) shl (8 * i)) }
private fun writeI64(p: Ptr, value: Long) { for (i in 0..7) p.bytes[p.off + i] = (value ushr (8 * i)).toByte() }
private fun readF32(p: Ptr): Double = Float.fromBits(readI32(p)).toDouble()
private fun writeF32(p: Ptr, value: Double) = writeI32(p, value.toFloat().toRawBits())
private fun readF64(p: Ptr): Double = Double.fromBits(readI64(p))
private fun writeF64(p: Ptr, value: Double) = writeI64(p, value.toRawBits())
"""


def translate(tail: str) -> str:
    output, _stats = translator.translate(PREAMBLE + tail, "test.kt", "0" * 40, "v0.1")
    return output


class PowMappingTests(unittest.TestCase):
    def test_kotlin_math_pow_becomes_foundation_pow(self):
        output = translate(
            "private fun powTop(value: Double, exponent: Double): Double = "
            "kotlin.math.pow(value, exponent)\n"
        )
        self.assertIn("Foundation.pow(value, exponent)", output)

    def test_member_pow_becomes_foundation_pow(self):
        output = translate(
            "private fun powMember(value: Double): Double = value.pow(3.0)\n"
        )
        self.assertIn("Foundation.pow(value, 3.0)", output)

    def test_float_pow_stays_float(self):
        output = translate(
            "private fun powFloat(value: Float): Float = value.pow(2.0f)\n"
        )
        self.assertIn("Float(Foundation.pow(Double(value), Double(2.0)))", output)


class UnsignedMappingTests(unittest.TestCase):
    def test_integer_compare_unsigned_becomes_uint32_compare(self):
        output = translate(
            "private fun unsignedLess(a: Int, b: Int): Boolean = "
            "Integer.compareUnsigned(a, b) < 0\n"
        )
        self.assertIn("compareUnsigned(a, b) < 0", output)

    def test_integer_compare_unsigned_can_be_returned(self):
        output = translate(
            "private fun unsignedCompare(a: Int, b: Int): Int = "
            "Integer.compareUnsigned(a, b)\n"
        )
        self.assertIn("return compareUnsigned(a, b)", output)


class PreambleTests(unittest.TestCase):
    def test_body_drift_aborts(self):
        changed = PREAMBLE.replace("value.toFloat().toDouble()", "value")
        with self.assertRaises(translator.TranslationError) as caught:
            translator.translate(changed, "test.kt", "0" * 40, "v0.1")
        self.assertIn("shared preamble mismatch", str(caught.exception))

    def test_signature_drift_aborts(self):
        changed = PREAMBLE.replace(
            "private fun f32(value: Double): Double =",
            "private fun f32(value: Int): Double =",
        )
        with self.assertRaises(translator.TranslationError) as caught:
            translator.translate(changed, "test.kt", "0" * 40, "v0.1")
        self.assertIn("shared preamble mismatch", str(caught.exception))

    def test_runtime_header_stamps_preamble_digest(self):
        runtime = translator.runtime_source("v0.1", "abc123")
        self.assertIn("sha256 abc123", runtime)
        self.assertIn("Translator: Scripts/port-vendor-cores.py v0.1", runtime)

    def test_runtime_count_is_int32(self):
        runtime = translator.runtime_source("v0.1", "abc123")
        self.assertIn("var count: Int32 { Int32(bytes.count) }", runtime)
        self.assertIn("func compareUnsigned(_ a: Int32, _ b: Int32) -> Int32", runtime)


if __name__ == "__main__":
    unittest.main(verbosity=2)
