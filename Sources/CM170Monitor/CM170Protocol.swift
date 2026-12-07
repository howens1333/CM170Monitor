import Foundation

/// Application-level CM-170 protocol definitions.
///
/// These are logical command payloads and response parsers, not HID report
/// buffers. IOKit report-ID and physical packet framing belong in the transport
/// layer and must not be inferred from these byte arrays.
enum CM170Protocol {
    static let identificationResponseLength = 31
    // The live capture shows a separate one-byte 0x03 acknowledgement and
    // then a 31-byte data payload beginning with 0x02.
    static let logicalResponseLength = 31
    private static let experimentalDecodedResponseLength = 32

    static let identificationCommand: [UInt8] = [
        0x02, 0x4B, 0x00, 0x00, 0x00, 0x00, 0x03
    ]

    static func livePollCommand(sequence: UInt8) -> [UInt8] {
        [0x02, 0x41, 0x00, 0x00, 0x00, sequence, 0x03]
    }

    static func validateIdentificationResponse(_ bytes: [UInt8]) throws {
        guard bytes.count == identificationResponseLength else {
            throw CM170ProtocolError.invalidLength(expected: identificationResponseLength, actual: bytes.count)
        }
        // The CM-170's observed reply to the SE323 identification request is
        // a 31-byte payload beginning with 0x02. The earlier "323" ASCII check
        // was inferred from a single different capture and is not a documented
        // identifier; do not reject a valid-length command response on that basis.
        guard bytes[0] == 0x02 else {
            throw CM170ProtocolError.invalidIdentificationMarkers
        }
    }

    /// Validate only the live packet structure established by the hardware
    /// capture. SPL field offsets and scaling are intentionally not inferred.
    static func validateLivePayload(_ bytes: [UInt8]) throws {
        guard bytes.count == logicalResponseLength else {
            throw CM170ProtocolError.invalidLength(expected: logicalResponseLength, actual: bytes.count)
        }
        guard bytes.first == 0x02 else {
            throw CM170ProtocolError.invalidLiveMarkers
        }
    }

    /// Experimental decoder retained for protocol research only. It is not
    /// used by the live monitor until its offsets are verified against the LCD.
    static func decodeLiveResponse(
        _ bytes: [UInt8],
        expectedSequence: UInt8,
        timestamp: Date = Date()
    ) throws -> CM170LiveReading {
        guard bytes.count == experimentalDecodedResponseLength else {
            throw CM170ProtocolError.invalidLength(expected: experimentalDecodedResponseLength, actual: bytes.count)
        }
        guard bytes[0] == 0x02, bytes[31] == 0x03 else {
            throw CM170ProtocolError.invalidLiveMarkers
        }
        guard bytes[30] == expectedSequence else {
            throw CM170ProtocolError.sequenceMismatch(
                expected: expectedSequence,
                received: bytes[30]
            )
        }

        let status = bytes[1]
        let fieldSelector = bytes[4]
        let valueOffset: Int
        if status & 0x04 != 0 && fieldSelector == 0x11 {
            valueOffset = 11
        } else if status & 0x04 != 0 && fieldSelector == 0x22 {
            valueOffset = 13
        } else {
            valueOffset = 5
        }

        let rawValue = UInt16(bytes[valueOffset]) << 8 | UInt16(bytes[valueOffset + 1])
        let decibels = Double(rawValue) * 0.1

        return CM170LiveReading(
            timestamp: timestamp,
            decibels: decibels,
            rawValue: rawValue,
            range: CM170MeasurementRange(rawValue: bytes[3]),
            statusByte: status,
            fieldSelector: fieldSelector,
            sequence: bytes[30],
            rawResponse: bytes
        )
    }
}

struct CM170LiveReading {
    let timestamp: Date
    let decibels: Double
    let rawValue: UInt16
    let range: CM170MeasurementRange
    let statusByte: UInt8
    let fieldSelector: UInt8
    let sequence: UInt8
    let rawResponse: [UInt8]
}

enum CM170MeasurementRange: Equatable {
    case low
    case medium
    case high
    case automatic
    case unknown(UInt8)

    init(rawValue: UInt8) {
        switch rawValue {
        case 0x11: self = .low
        case 0x22: self = .medium
        case 0x44: self = .high
        case 0x88: self = .automatic
        default: self = .unknown(rawValue)
        }
    }

    var displayName: String {
        switch self {
        case .low: return "Low (30–90 dB)"
        case .medium: return "Medium (50–110 dB)"
        case .high: return "High (70–130 dB)"
        case .automatic: return "Auto (30–130 dB)"
        case .unknown(let value): return String(format: "Unknown (0x%02X)", value)
        }
    }
}

enum CM170ProtocolError: Error, Equatable, LocalizedError {
    case invalidLength(expected: Int, actual: Int)
    case invalidIdentificationMarkers
    case invalidLiveMarkers
    case sequenceMismatch(expected: UInt8, received: UInt8)

    var errorDescription: String? {
        switch self {
        case .invalidLength(let expected, let actual):
            return "Expected a \(expected)-byte logical response; received \(actual) bytes."
        case .invalidIdentificationMarkers:
            return "The identification response markers were invalid."
        case .invalidLiveMarkers:
            return "The live-reading response markers were invalid."
        case .sequenceMismatch(let expected, let received):
            return String(format: "Live response sequence mismatch (expected 0x%02X, received 0x%02X).", expected, received)
        }
    }
}
