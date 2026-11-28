import Foundation

/// One value per minute from the vendor stock conversion pipeline.
///
/// The wrapper follows the Kotlin driver's five-sample correction cadence and
/// carries the correction delta onto the minutes in between. It deliberately
/// diverges in two places: it returns `nil` before the first usable correction
/// (Kotlin emits the rounded raw sample), and it returns `nil` and clears the
/// carried delta when a refresh candidate is non-finite (Kotlin clears the
/// delta and emits the rounded raw sample). Both exist because a raw 29 mmol/L
/// sample is about 522 mg/dL, which must never reach Trio's loop; the manager
/// treats `nil` as "no sample" (R36). An invalid raw value or a non-finite
/// temperature also produces `nil`.
///
/// The output is mg/dL, converted with the Kotlin constant `18.0`. Nothing here
/// clamps, rounds or floors: plausibility limits and display rounding belong to
/// the manager.
public final class SibionicsStockPipeline {
    /// The sensor type as chosen at setup. Used only to pick the core family.
    public let family: SibionicsVariant

    private static let mgdlPerMmol: Float = 18.0
    private static let snapshotMagic: Int32 = 0x5342_5031  // "SBP1"
    private static let snapshotVersion: Int32 = 1
    private static let minCandidateMmol: Float = 1
    private static let maxCandidateMmol: Float = 50
    private static let maxDeltaMmol: Float = 40
    private static let maxSensorIDBytes = 1_024
    private static let maxCoreSnapshotBytes: Int32 = 64 * 1_024

    private let sensorID: String
    private let sensitivity: Float
    private var core: any SibionicsStockCore
    private var deltaMmol: Float = .nan

    public init(sensorID: String, variant: SibionicsVariant, sensitivity: Float) {
        self.sensorID = sensorID
        self.family = variant
        self.sensitivity = sensitivity
        self.core = Self.makeCore(variant: variant, sensitivity: sensitivity)
    }

    /// Deterministic seam for tests that need to script core candidates.
    init(
        sensorID: String,
        variant: SibionicsVariant,
        sensitivity: Float,
        core: any SibionicsStockCore
    ) {
        self.sensorID = sensorID
        self.family = variant
        self.sensitivity = sensitivity
        self.core = core
    }

    /// Feeds one one-minute sample and returns mg/dL, or `nil` for no value.
    public func process(_ reading: SibionicsReading) -> Float? {
        guard reading.rawMmol.isFinite, reading.rawMmol > 0 else { return nil }
        guard reading.temperatureC.isFinite else { return nil }

        let candidate = core.process(
            reading.rawMmol,
            reading.temperatureC,
            Int32(clamping: reading.index)
        )

        if let candidate, !candidate.isFinite {
            deltaMmol = .nan
            return nil
        }

        let displayMmol: Float
        if let candidate, Self.isUsableCandidate(candidate) {
            deltaMmol = candidate - reading.rawMmol
            displayMmol = candidate
        } else if Self.isUsableDelta(deltaMmol) {
            displayMmol = reading.rawMmol + deltaMmol
        } else {
            return nil
        }

        guard displayMmol.isFinite, displayMmol > 0 else { return nil }
        return displayMmol * Self.mgdlPerMmol
    }

    /// Captures the wrapper's delta and the active core's own state.
    public func snapshot() -> Data {
        let bytes = ByteArrayOutputStream()
        let output = DataOutputStream(bytes)
        output.writeInt(Self.snapshotMagic)
        output.writeInt(Self.snapshotVersion)
        output.writeInt(Self.familyCode(for: family))
        output.writeFloat(deltaMmol)

        let identifier = Array(sensorID.utf8)
        output.writeInt(Int32(identifier.count))
        output.write(ByteBuffer(identifier))

        let coreState = core.snapshot()
        output.writeInt(coreState.count)
        output.write(coreState)
        return Data(bytes.toByteArray().bytes)
    }

    /// Restores a snapshot without touching current state when it is foreign,
    /// truncated, or belongs to another sensor or algorithm family.
    public func restore(_ data: Data) -> Bool {
        let buffer = ByteBuffer(Array(data))
        let input = DataInputStream(ByteArrayInputStream(buffer))

        guard input.readInt() == Self.snapshotMagic else { return false }
        guard input.readInt() == Self.snapshotVersion else { return false }
        guard input.readInt() == Self.familyCode(for: family) else { return false }

        let savedDelta = input.readFloat()
        guard savedDelta.isNaN || Self.isUsableDelta(savedDelta) else { return false }

        let identifierLength = input.readInt()
        guard identifierLength >= 0, identifierLength <= Int32(Self.maxSensorIDBytes) else {
            return false
        }
        let identifier = ByteBuffer(count: identifierLength)
        input.readFully(identifier)
        guard String(bytes: identifier.bytes, encoding: .utf8) == sensorID else { return false }

        let coreLength = input.readInt()
        guard coreLength > 0, coreLength <= Self.maxCoreSnapshotBytes else { return false }
        let coreState = ByteBuffer(count: coreLength)
        input.readFully(coreState)
        guard input.available() == 0 else { return false }

        let restoredCore = Self.makeCore(variant: family, sensitivity: sensitivity)
        guard restoredCore.restore(coreState) else { return false }

        core = restoredCore
        deltaMmol = savedDelta
        return true
    }

    /// The Kotlin driver only accepts a refresh candidate inside this range;
    /// outside it the carried correction is used instead.
    private static func isUsableCandidate(_ candidate: Float) -> Bool {
        candidate.isFinite
            && candidate > minCandidateMmol
            && candidate <= maxCandidateMmol
    }

    private static func isUsableDelta(_ delta: Float) -> Bool {
        delta.isFinite && abs(delta) < maxDeltaMmol
    }

    private static func familyCode(for variant: SibionicsVariant) -> Int32 {
        variant.usesV116A ? 116 : 115
    }

    private static func makeCore(
        variant: SibionicsVariant,
        sensitivity: Float
    ) -> any SibionicsStockCore {
        if variant.usesV116A {
            return SibionicsExactV116ACore(sensitivity)
        }
        return SibionicsExactV115GCore(sensitivity)
    }
}

/// The two generated cores expose the same stock surface; this seam lets the
/// wrapper swap a restored core without duplicating the cadence logic.
protocol SibionicsStockCore: AnyObject {
    func process(_ rawMmol: Float, _ temperatureC: Float, _ index: Int32) -> Float?
    func snapshot() -> ByteBuffer
    func restore(_ snapshot: ByteBuffer?) -> Bool
}

extension SibionicsExactV115GCore: SibionicsStockCore {}

extension SibionicsExactV116ACore: SibionicsStockCore {}
