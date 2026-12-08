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
