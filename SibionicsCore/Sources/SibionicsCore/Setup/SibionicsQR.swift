import Foundation

/// GS1 QR parsing and identity derivation, ported from `SibionicsRegistry.kt`
/// (`supportedQrMatch`, `buildIdentity`, `deriveNativeQrName`,
/// `deriveGs1V120CalibrationSerial`, `derivedShortCode`) and
/// `SibionicsConstants.kt` (`SENSOR_QR_PATTERN`, `SIBIONICS_GTIN_PREFIX`).
public enum SibionicsQR {
    private static let gtinPrefix = "0697283164"
    private static let sensorQRPattern = try? NSRegularExpression(
        pattern: "^\u{1D}?01([0-9]{14})11[0-9]{6}17[0-9]{6}10([A-Z0-9]{8,20})\u{1D}?21([A-Z0-9]{10,20})\u{1D}?$"
    )

    private enum StrictResult {
        case parsed(gtin: String, batch: String, serial: String, probeCode: String?)
        case notGS1
        case rejected
    }

    public static func parse(_ raw: String) -> (gtin: String, batch: String, serial: String, probeCode: String?)? {
        switch parseStrict(raw) {
        case let .parsed(gtin, batch, serial, probeCode):
            return (gtin: gtin, batch: batch, serial: serial, probeCode: probeCode)
        case .notGS1:
            return parseLegacy(raw)
        case .rejected:
            return nil
        }
    }

    public static func identity(raw: String, variant: SibionicsVariant, bleName: String) -> SibionicsIdentity? {
        let normalizedBle = normalizeBleName(bleName)
        let normalizedRaw = normalizeBleName(raw)
        let source = firstNonEmpty(normalizedRaw, normalizedBle)
        let structuredV120 = variant == .sibionics2

        let strict = parseStrict(raw)
        if case .rejected = strict {
            return nil
        }
        let parsed: (gtin: String, batch: String, serial: String, probeCode: String?)?
        switch strict {
        case let .parsed(gtin, batch, serial, probeCode):
            parsed = (gtin: gtin, batch: batch, serial: serial, probeCode: probeCode)
        case .notGS1:
            parsed = parseLegacy(raw)
        case .rejected:
            parsed = nil
        }

        if let parsed {
            let qrName = nativeQrName(from: raw, useStructuredV120Serial: structuredV120)
                ?? nativeQrName(from: source, useStructuredV120Serial: structuredV120)
            let display = qrName.map { String($0.suffix(11)) } ?? displayName(from: source, variant: variant)
            let shortSource = firstNonEmpty(
                bleAlias(from: firstNonEmpty(normalizedBle, source)) ?? "",
                source,
                raw
            )
            let shortCode = qrName.map { String($0.suffix(11).prefix(8)) }
                ?? derivedShortCode(from: shortSource, fallback: variant.fallbackShortCode)
            let probeCode = variant == .sibionics2 && !parsed.gtin.isEmpty && parsed.serial.count == 14
                ? parsed.serial
                : nil
            return SibionicsIdentity(
                serial: display,
                batch: parsed.batch,
                shortCode: shortCode,
                probeCode: probeCode,
                variant: variant
            )
        }

        guard !source.isEmpty else { return nil }
        let shortSource = firstNonEmpty(bleAlias(from: firstNonEmpty(normalizedBle, source)) ?? "", source)
        return SibionicsIdentity(
            serial: displayName(from: source, variant: variant),
            batch: "",
            shortCode: derivedShortCode(from: shortSource, fallback: variant.fallbackShortCode),
            probeCode: nil,
            variant: variant
        )
    }

    // MARK: - Strict GS1

    private static func parseStrict(_ raw: String) -> StrictResult {
        let cleaned = cleanQrPayload(raw)
        guard let regex = sensorQRPattern else { return .notGS1 }
        let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
        guard let match = regex.firstMatch(in: cleaned, options: [], range: range),
              match.range == range
        else {
            // A GS1 element string that starts with AI (01) is someone's label, not a
            // hand-typed serial: if it is not a complete SiBionics sensor code it is
            // rejected here instead of being mined for an AI (21) value.
            return hasGS1Header(cleaned) ? .rejected : .notGS1
        }

        func group(_ index: Int) -> String? {
            guard match.range(at: index).location != NSNotFound,
                  let groupRange = Range(match.range(at: index), in: cleaned)
            else { return nil }
            return String(cleaned[groupRange])
        }

        guard let gtin = group(1), let batch = group(2), let serial = group(3) else { return .rejected }
        guard gtin.hasPrefix(gtinPrefix), isValidGTIN(gtin) else { return .rejected }
        guard nativeQrName(from: raw) != nil else { return .rejected }
        return .parsed(
            gtin: gtin,
            batch: batch,
            serial: serial,
            probeCode: serial.count == 14 ? serial : nil
        )
    }

    private static func hasGS1Header(_ cleaned: String) -> Bool {
        var characters = Array(cleaned)
        if characters.first == "\u{1D}" {
            characters.removeFirst()
        }
        guard characters.count >= 16, characters[0] == "0", characters[1] == "1" else { return false }
        return characters[2..<16].allSatisfy { ("0"..."9").contains($0) }
    }

    private static func isValidGTIN(_ gtin: String) -> Bool {
        let digits = Array(gtin)
        guard digits.count == 14 else { return false }
        let body = digits.dropLast()
        var sum = 0
        for (index, character) in body.enumerated() {
            guard let digit = character.wholeNumberValue else { return false }
            sum += (body.count - index) % 2 == 1 ? digit * 3 : digit
        }
        guard let check = digits.last?.wholeNumberValue else { return false }
        return (10 - sum % 10) % 10 == check
    }

    private static func cleanQrPayload(_ raw: String) -> String {
        var value = javaTrim(raw).uppercased()
        if value.hasPrefix("]D2") {
            value.removeFirst(3)
        }
        value = value.replacingOccurrences(of: "^]", with: "\u{1D}")
        return String(value.filter { $0.isLetter || $0.isNumber || $0 == "\u{1D}" })
    }

    // MARK: - Legacy plain serial

    private static func parseLegacy(_ raw: String) -> (gtin: String, batch: String, serial: String, probeCode: String?)? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\u{1D}", with: "|")
            .replacingOccurrences(of: "(01)", with: "")
            .replacingOccurrences(of: "(10)", with: "|10")
            .replacingOccurrences(of: "(21)", with: "|21")
            .replacingOccurrences(of: "(", with: "|")
            .replacingOccurrences(of: ")", with: "")

        var batch: String?
        var serial: String?
        let segments = cleaned.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }

        for segment in segments {
            if let value = field(segment, applicationIdentifier: "10"), isValidBatch(value) {
                batch = value
            } else if let value = field(segment, applicationIdentifier: "21"), isValidSerial(value) {
                serial = value
            } else if isPlainSerial(segment) {
                serial = segment
            }
        }

        if serial == nil {
            // A lone segment is only a serial when it is not a field-prefixed batch or a GS1
            // header, otherwise `10LT46250671C` would be paired as if it were the serial.
            serial = segments.last.flatMap { isPlainSerial($0) ? $0 : nil }
        }

        guard let resolved = serial, isValidSerial(resolved) else { return nil }
        return (gtin: "", batch: batch ?? "", serial: resolved, probeCode: nil)
    }

    private static func field(_ segment: String, applicationIdentifier: String) -> String? {
        guard segment.hasPrefix(applicationIdentifier) else { return nil }
        let value = String(segment.dropFirst(applicationIdentifier.count))
        return value.isEmpty ? nil : value
    }

    private static func isValidBatch(_ batch: String) -> Bool {
        let cleaned = batch.filter { $0.isLetter || $0.isNumber }
        return (8...16).contains(cleaned.count)
    }

    private static func isValidSerial(_ serial: String) -> Bool {
        let cleaned = serial.filter { $0.isLetter || $0.isNumber }
        return (10...20).contains(cleaned.count)
    }

    private static func isPlainSerial(_ segment: String) -> Bool {
        isValidSerial(segment)
            && !segment.hasPrefix("10")
            && !segment.hasPrefix("01")
            && !segment.hasPrefix("21")
    }

    // MARK: - Native QR name

    private static func nativeQrName(
        from source: String?,
        useStructuredV120Serial: Bool = false
    ) -> String? {
        let cleaned = cleanQrPayload(source ?? "")
        guard cleaned.contains(gtinPrefix), cleaned.count >= 50 else { return nil }

        if useStructuredV120Serial, let serial = v120CalibrationSerial(in: cleaned) {
            // The native visible identity excludes the serial check character: its 16-byte
            // end window is the final AI digit followed by the first 15 serial characters.
            return "1" + String(serial.dropLast())
        }

        let characters = Array(cleaned)
        let name: String
        if characters.count < 65 {
            let endLength = characters.count - 49
            let startLength = 16 - endLength
            guard endLength > 0,
                  startLength >= 0,
                  characters.count >= 49 + endLength,
                  characters.count >= 22 + startLength
            else { return nil }
            name = String(characters[22..<(22 + startLength)]) + String(characters[49..<(49 + endLength)])
        } else {
            let start = characters.count - 17
            name = String(characters[start..<(start + 16)])
        }
        guard name.count == 16 else { return nil }
        return normalizeBleName(name)
    }

    private static func v120CalibrationSerial(in payload: String) -> String? {
        let characters = Array(payload)
        guard let magicPosition = index(of: Array(gtinPrefix), in: characters, from: 0) else { return nil }

        let valueStart: Int
        if let explicitAI21 = index(of: Array("\u{1D}21"), in: characters, from: magicPosition + 10) {
            valueStart = explicitAI21 + 3
        } else {
            // Some scanners omit FNC1/group separators. In that representation, locate AI (21)
            // only after the validated variable-length AI (10) batch field.
            guard let ai10 = batchAI10Index(in: characters) else { return nil }
            let batchStart = ai10 + 2
            guard let ai21 = index(of: Array("21"), in: characters, from: batchStart + 8),
                  (8...16).contains(ai21 - batchStart)
            else { return nil }
            valueStart = ai21 + 2
        }

        // Only the established P-format V120 serial has a validated sensitivity token.
        guard characters.count - valueStart >= 16 else { return nil }
        let serial = String(characters[valueStart..<(valueStart + 16)])
        guard serial.first == "P", serial.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        return serial
    }

    private static func batchAI10Index(in characters: [Character]) -> Int? {
        let magic = Array(gtinPrefix)
        let searchStart = index(of: magic, in: characters, from: 0).map { $0 + magic.count } ?? 0
        var position = index(of: Array("10"), in: characters, from: searchStart)

        while let current = position {
            let valueStart = current + 2
            if let nextAI21 = index(of: Array("21"), in: characters, from: valueStart + 8),
               nextAI21 > valueStart,
               (8...16).contains(nextAI21 - valueStart)
            {
                return current
            }
            let tailLength = characters.count - valueStart
            if (8...16).contains(tailLength) {
                return current
            }
            position = index(of: Array("10"), in: characters, from: current + 1)
        }
        return nil
    }

    // MARK: - Display, BLE name and short code

    private static func displayName(from source: String, variant: SibionicsVariant) -> String {
        let normalized = normalizeBleName(source)
        if normalized.isEmpty { return variant.displayName }
        if normalized.count <= 18 { return normalized }
        if normalized.contains(gtinPrefix), normalized.count >= 17 {
            let window = String(normalized.suffix(17).dropLast().suffix(11))
            return window.isEmpty ? String(normalized.suffix(11)) : window
        }
        return String(normalized.suffix(16))
    }

    private static func bleAlias(from source: String?) -> String? {
        let compact = normalizeBleName(source ?? "")
        if (8...16).contains(compact.count) { return compact }

        let characters = Array(compact)
        guard let ai10 = batchAI10Index(in: characters) else { return nil }
        let start = ai10 + 2
        let end: Int
        if let nextAI21 = index(of: Array("21"), in: characters, from: start + 8), nextAI21 > start {
            end = nextAI21
        } else if (8...16).contains(characters.count - start) {
            end = characters.count
        } else {
            return nil
        }
        guard end > start else { return nil }
        let candidate = String(characters[start..<end])
        return (8...16).contains(candidate.count) ? candidate : nil
    }

    private static func derivedShortCode(from source: String?, fallback: String) -> String {
        let normalized = normalizeBleName(source ?? "")
        if normalized.count >= 8 {
            let prefix = String(normalized.prefix(8))
            if decodeSensitivity(prefix) != nil { return prefix }
        }

        let shortName: String
        if normalized.count <= 11 && normalized.hasPrefix("LT") && normalized.count >= 8 {
            shortName = String((normalized.suffix(4) + normalized).prefix(11))
        } else if (1...10).contains(normalized.count) {
            shortName = String(repeating: "0", count: 11 - normalized.count) + normalized
        } else if normalized.count >= 11 {
            shortName = String(normalized.prefix(11))
        } else {
            shortName = fallback
        }
        let candidate = String(shortName.prefix(8))
        return candidate.count == 8 ? candidate : fallback
    }

    private static func decodeSensitivity(_ shortCode: String?) -> Float? {
        let token = String(normalizeBleName(shortCode ?? "").suffix(4))
        guard token.count == 4 else { return nil }
        if token.allSatisfy({ $0.isNumber }) {
            guard let value = Float(token) else { return nil }
            return supportedSensitivity(value / 1000)
        }
        if let digits = decodedDigits(token, base: "A") {
            let value = Float(digits) / 100
            if supportedSensitivity(value) != nil { return value }
        }
        if let digits = decodedDigits(token, base: "P") {
            let value = Float(digits) / 100
            if supportedSensitivity(value) != nil { return value }
        }
        return nil
    }

    private static func supportedSensitivity(_ value: Float) -> Float? {
        value.isFinite && (0.8...2.5).contains(value) ? value : nil
    }

    private static func decodedDigits(_ token: String, base: Character) -> Int? {
        let mapped = token.uppercased().map { character -> Character in
            switch character {
            case "K": return "I"
            case "I": return "!"
            default: return character
            }
        }
        guard mapped.count == 4 else { return nil }

        let codes = mapped.map { Int($0.unicodeScalars.first?.value ?? 0) }
        let baseValue = Int(base.unicodeScalars.first?.value ?? 65)
        let t0 = codes[0]
        let t1 = codes[1]
        let t2 = codes[2]
        let t3 = codes[3]

        let out3 = (baseValue - t3) + 57
        var w9 = (t3 - baseValue) + 48

        var w10: Int
        let out2: Int
        if t2 >= baseValue {
            let delta = t2 - baseValue
            w10 = delta + 48
            w9 = (9 - delta) + w9
            out2 = w9
        } else {
            let limit = t2 <= (w9 & 0xFF) ? 48 : 57
            w9 = (limit - t2) + w9
            w10 = t2
            out2 = w9
        }

        let out1: Int
        let w11: Int
        if t1 >= baseValue {
            let delta = t1 - baseValue
            w11 = delta + 48
            w10 = (9 - delta) + w10
            out1 = w10
        } else {
            w11 = t1
            w10 = ((t1 <= (w10 & 0xFF) ? 48 : 57) - t1) + w10
            out1 = w10
        }

        let out0: Int
        if t0 >= baseValue {
            out0 = (baseValue - t0) + 9 + w11
        } else {
            out0 = ((t0 <= (w11 & 0xFF) ? 48 : 57) - t0) + w11
        }

        let checksum = floorMod(out0 + out1 + out2 - 0x90, 10)
        guard out3 - 48 == checksum else { return nil }
        let digits = [out0, out1, out2]
        guard digits.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return (digits[0] - 48) * 100 + (digits[1] - 48) * 10 + (digits[2] - 48)
    }

    private static func floorMod(_ value: Int, _ other: Int) -> Int {
        let remainder = value % other
        return remainder < 0 ? remainder + other : remainder
    }

    // MARK: - Small helpers

    private static func normalizeBleName(_ raw: String) -> String {
        javaTrim(raw)
            .uppercased()
            .filter { $0.isLetter || $0.isNumber }
    }

    /// Java's `String.trim()` (used by the Kotlin source) also strips U+001C–U+001F,
    /// which includes the FNC1 separator at the edges of a framed QR payload.
    private static func javaTrim(_ raw: String) -> String {
        let separators = CharacterSet(charactersIn: "\u{1C}\u{1D}\u{1E}\u{1F}")
        return raw.trimmingCharacters(in: .whitespacesAndNewlines.union(separators))
    }

    private static func firstNonEmpty(_ values: String...) -> String {
        values.first { !$0.isEmpty } ?? ""
    }

    private static func index(of needle: [Character], in characters: [Character], from start: Int) -> Int? {
        guard !needle.isEmpty else { return nil }
        let first = Swift.max(0, start)
        guard first <= characters.count - needle.count else { return nil }
        var position = first
        while position <= characters.count - needle.count {
            if Array(characters[position..<(position + needle.count)]) == needle {
                return position
            }
            position += 1
        }
        return nil
    }
}
