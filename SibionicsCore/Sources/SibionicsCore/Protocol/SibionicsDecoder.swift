import Foundation

/// Decodes a whole sensor notification into readings.
///
/// This is the real V120 entry point: the sensor's notification is an RC4
/// ciphertext whose plaintext is `[length, opcode, payload..., checksum]`, with
/// `length` the index of the checksum byte. The Chinese family instead sends
/// plaintext `AA 55 09` frames. In both cases the entry layout is parsed by
/// `SibionicsPackets`; this type only owns the transport-facing prefix, the
/// length agreement and history ordering.
public enum SibionicsDecoder {
    /// Decode every reading in one notification.
    ///
    /// V120 traffic is decrypted with the master-key RC4 stream
    /// (`SibionicsProtocol.decrypt`); the per-variant derived key travels
    /// inside the auth packet and is not part of the notification cipher.
    /// A `.chinese` variant is first parsed as a plaintext AA55 frame, and
    /// falls back to the V120 ciphertext path when the sensor is answering on
    /// the V120 protocol.
    ///
    /// The frame's declared length must equal `payload.count - 1`; a frame
    /// that disagrees is rejected whole, never truncated and never partially
    /// decoded. Any other rejection also yields an empty array.
    ///
    /// `history` describes what the caller requested, not a different format.
    /// A history page returns all of its samples ordered by ascending index and
    /// keeps the frame's own event times; nothing is promoted to a "current"
    /// reading, so a page behind the live frontier stays history. A live frame
    /// keeps wire order (already ascending for V120 pages).
    public static func readings(
        from payload: [UInt8],
        variant: SibionicsVariant,
        history: Bool
    ) -> [SibionicsReading] {
        let decoded: [SibionicsReading]
        if variant == .chinese, let chinese = chineseReadings(payload) {
            decoded = chinese
        } else {
            decoded = v120Readings(payload)
        }

        return history ? decoded.sorted { $0.index < $1.index } : decoded
    }

    private static func chineseReadings(_ payload: [UInt8]) -> [SibionicsReading]? {
        guard case .glucoseData(let readings) = SibionicsPackets.decode(payload) else {
            return nil
        }
        return readings
    }

    /// Decrypt, enforce the declared length, strip `[length, opcode]` and hand
    /// the V120 payload to `SibionicsPackets` through its AA55 entry point.
    private static func v120Readings(_ encrypted: [UInt8]) -> [SibionicsReading] {
        let plaintext = SibionicsKeys.decrypt(encrypted)
        guard plaintext.count > 9,
              Int(plaintext[0]) == plaintext.count - 1,
              SibionicsKeys.verifyChecksum(plaintext)
        else { return [] }

        let opcode = plaintext[1]
        let payload = Array(plaintext[2 ..< (plaintext.count - 1)])
        let envelope = SibionicsFraming.aa55(command: opcode, payload: payload)

        guard case .glucoseData(let readings) = SibionicsPackets.decode(envelope) else {
            return []
        }
        return readings
    }
}
