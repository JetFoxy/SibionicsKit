import XCTest
@testable import SibionicsCore

/// Expectations are computed with the rules in `SibionicsRegistry.kt`:
/// `supportedQrMatch` (GTIN prefix + check digit), `deriveNativeQrName`,
/// `deriveGs1V120CalibrationSerial` and `SibionicsSensitivity.deriveShortCode`.
/// Every serial and code below is synthetic.
final class SibionicsIdentityTests: XCTestCase {
    private enum Fixture {
        static let gtin = "06972831641476"
        static let batch = "LT4TEST0001"
        static let pSerial = "P1234567890ABCD1"
        static let xptCode = "XPTTEST0000001"
        static let probeCode = "ACDEFGHJKLMNPQ"
        static let separators = "\u{1D}"
    }

    private func qr(gtin: String = Fixture.gtin, batch: String = Fixture.batch, serial: String) -> String {
        "\u{1D}01\(gtin)112601011727010110\(batch)\u{1D}21\(serial)"
    }

    func testParsesGS1WithFNC1Separators() {
        let raw = qr(serial: Fixture.pSerial) + Fixture.separators
        let parsed = SibionicsQR.parse(raw)

        XCTAssertEqual(parsed?.gtin, Fixture.gtin)
        XCTAssertEqual(parsed?.batch, Fixture.batch)
        XCTAssertEqual(parsed?.serial, Fixture.pSerial)
        XCTAssertNil(parsed?.probeCode)
    }

    func testRejectsNonSiBionicsGTIN() {
        // Right shape, another product line: 0697283165.
        XCTAssertNil(SibionicsQR.parse(qr(gtin: "06972831651475", serial: Fixture.pSerial)))
        // Right prefix, wrong GTIN check digit: 06972831641477 instead of ...76.
        XCTAssertNil(SibionicsQR.parse(qr(gtin: "06972831641477", serial: Fixture.pSerial)))
        // Control: the unchanged GTIN still parses, so the two rejects are not vacuous.
        XCTAssertEqual(SibionicsQR.parse(qr(serial: Fixture.pSerial))?.gtin, Fixture.gtin)
    }

    func testShortCodeIsLastFourOfSerial() {
        // The plan title predates the Kotlin port. Kotlin derives the eleven-character
        // identity window from the sixteen-character V120 calibration serial, then takes
        // the first eight characters as the short code; the four sensitivity characters
        // read by `SibionicsSensitivity.tryDecode` are that short code's last four.
        let identity = SibionicsQR.identity(
            raw: qr(serial: Fixture.pSerial),
            variant: .sibionics2,
            bleName: ""
        )

        XCTAssertEqual(identity?.serial, "4567890ABCD")
        XCTAssertEqual(identity?.shortCode, "4567890A")
        XCTAssertEqual(identity?.shortCode.suffix(4), "890A")
    }

    func testProbeCodeIsApplicationIdentifier21ForSibionics2() {
        let probeQR = qr(serial: Fixture.probeCode)
        XCTAssertEqual(SibionicsQR.parse(probeQR)?.probeCode, Fixture.probeCode)
        XCTAssertEqual(
            SibionicsQR.identity(raw: probeQR, variant: .sibionics2, bleName: "")?.probeCode,
            Fixture.probeCode
        )

        for variant in [SibionicsVariant.eu, .hematonix, .chinese, .gs3] {
            XCTAssertNil(
                SibionicsQR.identity(raw: probeQR, variant: variant, bleName: "")?.probeCode,
                "\(variant.rawValue) must not carry a Sibionics 2 probe code"
            )
        }

        // A sixteen-character P serial is a calibration serial, not a probe code.
        let pQR = qr(serial: Fixture.pSerial)
        XCTAssertNil(SibionicsQR.parse(pQR)?.probeCode)
        XCTAssertNil(SibionicsQR.identity(raw: pQR, variant: .sibionics2, bleName: "")?.probeCode)
    }

    func testBleNameFormsAndPXPT() {
        let pQR = qr(serial: Fixture.pSerial)
        let pForm = SibionicsQR.identity(
            raw: pQR,
            variant: .sibionics2,
            bleName: "P225000000"
        )
        XCTAssertEqual(pForm?.serial, "4567890ABCD")
        XCTAssertEqual(pForm?.shortCode, "4567890A")

        // A P-form BLE name is retained as an alias: it never re-derives the QR identity.
        XCTAssertEqual(pForm, SibionicsQR.identity(raw: pQR, variant: .sibionics2, bleName: ""))
        // FNC1-stripped and ]D2/lower-case labels are the same sensor.
        XCTAssertEqual(
            SibionicsQR.identity(
                raw: pQR.replacingOccurrences(of: Fixture.separators, with: ""),
                variant: .sibionics2,
                bleName: ""
            ),
            pForm
        )
        XCTAssertEqual(
            SibionicsQR.identity(
                raw: "]d2" + pQR.lowercased(),
                variant: .sibionics2,
                bleName: ""
            ),
            pForm
        )

        // The XPT form is an application identifier (21) probe identifier, not a P serial.
        let xptForm = SibionicsQR.identity(
            raw: qr(serial: Fixture.xptCode),
            variant: .sibionics2,
            bleName: ""
        )
        XCTAssertEqual(xptForm?.serial, "TEST0000001")
        XCTAssertEqual(xptForm?.shortCode, "TEST0000")
        XCTAssertEqual(xptForm?.probeCode, Fixture.xptCode)
    }

    func testLeadingFNC1IsTrimmedBeforeTheIdentityWindow() {
        // Java's String.trim() — used by the Kotlin source — strips the leading FNC1.
        // The window indices are absolute, so keeping that byte shifts every character.
        let euQR = qr(gtin: "06972831641957", batch: "AZASZ9XUK", serial: "OG8N9NY80Z")
        let identity = SibionicsQR.identity(raw: euQR, variant: .eu, bleName: "")
        XCTAssertEqual(identity?.serial, "7010N9NY80Z")
        XCTAssertEqual(identity?.shortCode, "7010N9NY")
    }

    func testRejectsForeignLabelWithShortBatch() {
        // A foreign GS1 label whose AI (10) lot is 7 characters cannot match the Sibionics
        // shape. It must be rejected as a label, not mined for AI (21) as a manual serial.
        let foreign = "\u{1D}0100012345600012\u{1D}10ABC1234\u{1D}21SERIAL123456"
        XCTAssertNil(SibionicsQR.parse(foreign))
        XCTAssertNil(SibionicsQR.identity(raw: foreign, variant: .eu, bleName: ""))

        // The same label with the separators stripped, and under a `]d2` symbology prefix
        // whose payload still opens with FNC1: both reach the header gate.
        for raw in [foreign.replacingOccurrences(of: Fixture.separators, with: ""), "]d2" + foreign.lowercased()] {
            XCTAssertNil(SibionicsQR.parse(raw))
            XCTAssertNil(SibionicsQR.identity(raw: raw, variant: .eu, bleName: ""))
        }
    }

    func testRejectsGTINOnlyLabel() {
        // No AI (21) at all: the cleaned payload still opens with AI (01), so it is a label,
        // and the GTIN must never be adopted as the serial by the legacy parser.
        let label = "(01)06972831641476(10)LT4TEST0001"
        XCTAssertNil(SibionicsQR.parse(label))
        XCTAssertNil(SibionicsQR.identity(raw: label, variant: .eu, bleName: ""))

        let framed = "\u{1D}01\(Fixture.gtin)10\(Fixture.batch)\u{1D}"
        XCTAssertNil(SibionicsQR.parse(framed))
        XCTAssertNil(SibionicsQR.identity(raw: framed, variant: .eu, bleName: ""))
    }

    func testLegacyPlainSerialSegmentIsAccepted() {
        let plain = "TEST0000000001"
        let parsed = SibionicsQR.parse(plain)
        XCTAssertEqual(parsed?.serial, plain)
        XCTAssertEqual(parsed?.gtin, "")
        XCTAssertEqual(parsed?.batch, "")
        XCTAssertNil(parsed?.probeCode)

        // A batch-looking lone segment is not a serial: `10LT4…` is AI (10), not a name.
        XCTAssertNil(SibionicsQR.parse("10LT4TEST0001"))

        let identity = SibionicsQR.identity(raw: plain, variant: .eu, bleName: "")
        XCTAssertEqual(identity?.serial, plain)
        XCTAssertEqual(identity?.shortCode, "TEST0000")
        XCTAssertNil(identity?.probeCode)

        // An LT batch name typed as a serial keeps the Kotlin short-code branch:
        // the name's last four characters lead the eight-character code.
        XCTAssertEqual(
            SibionicsQR.identity(raw: "LT4TEST0001", variant: .eu, bleName: "")?.shortCode,
            "0001LT4T"
        )
    }
}
