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
    output, _stats = translator.translate(PREAMBLE + tail, "test.kt", "0" * 40, translator.TRANSLATOR_VERSION)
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

    def test_core_without_preamble_keeps_the_pinned_runtime_digest(self):
        import tempfile

        with tempfile.TemporaryDirectory() as scratch:
            source = Path(scratch) / "Core.kt"
            output = Path(scratch) / "Core.swift"
            source.write_text("private fun one(): Int = 1\n", encoding="utf-8")
            argv = [str(source), "--output", str(output), "--commit", "0" * 40]
            self.assertEqual(translator.main(argv), 0)
            runtime = (Path(scratch) / "VendorRuntime.swift").read_text(encoding="utf-8")
            self.assertIn(translator.RUNTIME_PREAMBLE_SHA256, runtime)
            self.assertEqual(translator.main(argv + ["--check"]), 0)

    def test_runtime_count_is_int32(self):
        runtime = translator.runtime_source("v0.1", "abc123")
        self.assertIn("var count: Int32 { Int32(bytes.count) }", runtime)
        self.assertIn("func compareUnsigned(_ a: Int32, _ b: Int32) -> Int32", runtime)



class ImportAndNestedClassTests(unittest.TestCase):
    def test_import_lines_are_dropped(self):
        output = translate(
            "import java.io.DataInputStream\n"
            "import tk.glucodata.drivers.sibionics.SibionicsChemicalSignal\n"
            "private fun imported(value: Int): Int = value\n"
        )
        self.assertNotIn("import java.io", output)
        self.assertNotIn("import tk.glucodata", output)
        self.assertIn("func imported(_ value: Int32) -> Int32", output)

    def test_nested_class_is_emitted_inside_its_owner(self):
        output = translate(
            "private class Outer(val value: Int) {\n"
            "    private class Inner(private val step: Int) {\n"
            "        var count = 0\n"
            "        fun bump(): Int { count += step; return count }\n"
            "    }\n"
            "    fun empty(): Int = value\n"
            "}\n"
        )
        self.assertIn("private final class Outer {", output)
        self.assertIn("private final class Inner {", output)
        self.assertIn("private let step: Int32", output)
        self.assertIn("count &+= step", output)
        self.assertIn("init(_ value: Int32)", output)


class SnapshotShapeTests(unittest.TestCase):
    def test_use_blocks_become_flat_statements(self):
        output = translate(
            "private fun snapshot(): ByteArray = ByteArrayOutputStream().use { bytes ->\n"
            "    DataOutputStream(bytes).use { output ->\n"
            "        output.writeInt(7)\n"
            "    }\n"
            "    bytes.toByteArray()\n"
            "}\n"
        )
        self.assertIn("let bytes = ByteArrayOutputStream()", output)
        self.assertIn("let output = DataOutputStream(bytes)", output)
        self.assertIn("output.writeInt(7)", output)
        self.assertIn("return bytes.toByteArray()", output)
        self.assertNotIn(".use", output)

    def test_run_catching_becomes_flat_and_keeps_returns(self):
        output = translate(
            "private fun restore(snapshot: ByteArray?): Boolean = runCatching {\n"
            "    if (snapshot == null || snapshot.isEmpty()) return false\n"
            "    DataInputStream(ByteArrayInputStream(snapshot)).use { input ->\n"
            "        if (input.readInt() != 5) return false\n"
            "        true\n"
            "    }\n"
            "}.getOrDefault(false)\n"
        )
        self.assertIn("func restore(_ snapshot: ByteBuffer?) -> Bool", output)
        self.assertIn("if (snapshot == nil || snapshot!.isEmpty)", output)
        self.assertIn("return false", output)
        self.assertIn("return true", output)
        self.assertNotIn("runCatching", output)

    def test_data_output_stream_writes_are_big_endian_in_runtime(self):
        runtime = translator.runtime_source("v0.2", "abc123")
        self.assertIn("func writeInt(_ value: Int32)", runtime)
        self.assertIn("UInt8(truncatingIfNeeded: bits >> 24)", runtime)
        self.assertIn("func writeBoolean(_ value: Bool)", runtime)


class LoweringTests(unittest.TestCase):
    def test_subjectless_when_with_return_becomes_if_chain(self):
        output = translate(
            "private fun pick(x: Int): Int = when {\n"
            "    x < 0 -> 1\n"
            "    else -> return 0\n"
            "}\n"
        )
        self.assertIn("if (x < 0) {", output)
        self.assertIn("return 1", output)
        self.assertIn("} else {", output)
        self.assertIn("return 0", output)

    def test_if_expression_assigns_through_a_let(self):
        output = translate(
            "private fun pick(x: Int): Int {\n"
            "    val y = if (x > 0) 1 else 2\n"
            "    return y\n"
            "}\n"
        )
        self.assertIn("let y: Int32", output)
        self.assertIn("if (x > 0) {", output)
        self.assertIn("y = 1", output)
        self.assertIn("y = 2", output)

    def test_elvis_with_return_becomes_a_nil_check(self):
        output = translate(
            "private fun late(x: Int): Int? = if (x > 0) x else null\n"
            "private fun use(x: Int): Int {\n"
            "    val y = late(x) ?: return 3\n"
            "    return y\n"
            "}\n"
        )
        self.assertIn("let __elvis", output)
        self.assertIn("== nil", output)
        self.assertIn("return 3", output)

    def test_compound_assignment_and_increment_wrap(self):
        output = translate(
            "private fun bump(x: Int): Int { var y = x; y += 1; y++; return y }\n"
        )
        self.assertEqual(output.count("y &+= 1"), 2)

    def test_system_arraycopy_returns_the_shifted_array(self):
        output = translate(
            "private fun shift(a: FloatArray): FloatArray {\n"
            "    System.arraycopy(a, 1, a, 0, a.lastIndex)\n"
            "    return a\n"
            "}\n"
        )
        self.assertIn("a = arraycopy(a, 1, 0, (Int32(a.count) &- 1))", output)

    def test_mixed_numeric_arithmetic_is_promoted(self):
        output = translate(
            "private fun mix(x: Int, y: Float): Float = x + y\n"
            "private fun mixWide(x: Int, y: Double): Double = x + y\n"
        )
        self.assertIn("Float(x) + y", output)
        self.assertIn("Double(x) + y", output)

    def test_until_and_step_become_a_stride(self):
        output = translate(
            "private fun total(): Int {\n"
            "    var sum = 0\n"
            "    for (i in 0 until 4 step 2) sum += i\n"
            "    return sum\n"
            "}\n"
        )
        self.assertIn("stride(from: Int32(0), to: Int32(4), by: Int(2))", output)

    def test_infix_and_or_xor_are_parenthesised(self):
        output = translate(
            "private fun bits(x: Int): Int = x and 0x30\n"
            "private fun flags(x: Int): Int = (x or 0x10) xor 1\n"
        )
        self.assertIn("(x & 0x30)", output)
        self.assertIn("((x | 0x10)) ^ 1", output)

    def test_long_hex_format_gets_a_64_bit_length_modifier(self):
        output = translate(
            "private fun fingerprint(hash: Long): String = \"%016x\".format(hash)\n"
            "private fun intFingerprint(hash: Int): String = \"%08x\".format(hash)\n"
        )
        self.assertIn('String(format: "%016llx", hash)', output)
        self.assertIn('String(format: "%08x", hash)', output)

    def test_not_in_is_a_negated_contains(self):
        output = translate(
            "private fun outside(x: Int): Boolean = x !in 1..5\n"
        )
        self.assertIn("!((1 ... 5)).contains(x)", output)


class ClassShapeTests(unittest.TestCase):
    def test_private_set_and_nullable_member(self):
        output = translate(
            "private class Holder {\n"
            "    var value: Int? = null\n"
            "        private set\n"
            "    fun read(): Int? = value\n"
            "}\n"
        )
        self.assertIn("private(set) var value: Int32? = nil", output)
        self.assertIn("func read() -> Int32?", output)

    def test_default_constructor_argument(self):
        output = translate("private class Holder(val seed: Int = 3)\n")
        self.assertIn("init(_ seed: Int32 = 3)", output)

    def test_local_function_is_emitted_and_callable(self):
        output = translate(
            "private fun outer(x: Int): Int {\n"
            "    fun plusOne(v: Int): Int = v + 1\n"
            "    return plusOne(x)\n"
            "}\n"
        )
        self.assertIn("func plusOne(_ v: Int32) -> Int32", output)
        self.assertIn("return plusOne(x)", output)

    def test_callable_reference_in_for_each(self):
        output = translate(
            "private class Sink { fun put(value: Float) {} }\n"
            "private fun emit(sink: Sink, values: FloatArray) { values.forEach(sink::put) }\n"
        )
        self.assertIn("values.forEach { it in sink.put(it) }", output)

    def test_float_array_sum_and_indices(self):
        output = translate(
            "private fun total(values: FloatArray): Float {\n"
            "    var sum = 0f\n"
            "    for (i in values.indices) sum += values[i]\n"
            "    return values.sum() + sum\n"
            "}\n"
        )
        self.assertIn("(0 ..< Int32(values.count))", output)
        self.assertIn("values.reduce(0, +)", output)

if __name__ == "__main__":
    unittest.main(verbosity=2)
