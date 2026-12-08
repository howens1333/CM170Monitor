import Foundation

/// CM-170 serial protocol carried inside the Holtek HID bridge.
enum CM170Protocol {
    static let frameLength = 32
    static let identificationResponseLength = frameLength
    static let logicalResponseLength = frameLength
    static let inputChunkPayloadLength = 31

    static func identificationCommand() -> [UInt8] {
        [0x02, 0x4B, 0x00, 0x00, 0x00, 0x00, 0x03] // K: fixed zero-tag status/hello
    }
    static func livePollCommand(sequence: UInt8) -> [UInt8] {
        [0x02, 0x41, 0x00, 0x00, 0x00, sequence, 0x03] // A: current measurement
    }

    static func nextTag(after current: UInt8) -> UInt8 {
        // The tag occupies byte 5; ETX is a separate byte at offset 6.
        // 0x03 is therefore a valid tag and must not be skipped.
        current &+ 1
    }

    /// K/status payload is otherwise opaque; verify the SE323 envelope and signature fragment.
    static func validateIdentificationResponse(_ bytes: [UInt8]) throws {
        guard bytes.count == frameLength else {
            throw CM170ProtocolError.invalidLength(expected: frameLength, actual: bytes.count)
        }
        // K/status is a distinct SE323 response, not an A measurement frame.
        guard bytes.first == 0x04, bytes.last == 0x05 else {
            throw CM170ProtocolError.invalidIdentificationMarkers
        }
        guard bytes[23] == 0x33, bytes[24] == 0x32, bytes[25] == 0x33 else {
            throw CM170ProtocolError.invalidIdentificationSignature
        }
    }

    static func validateLivePayload(_ bytes: [UInt8], expectedTag: UInt8) throws {
        guard bytes.count == frameLength else {
            throw CM170ProtocolError.invalidLength(expected: frameLength, actual: bytes.count)
        }
        guard bytes.first == 0x02, bytes.last == 0x03 else {
            throw CM170ProtocolError.invalidLiveMarkers
        }
        guard bytes[30] == expectedTag else {
            throw CM170ProtocolError.invalidTag(expected: expectedTag, actual: bytes[30])
        }
        guard bytes[2] == 0x00, CM170Measurement.ranges[bytes[3]] != nil else {
            throw CM170ProtocolError.invalidMeasurementFrame
        }
    }

    static func decodeMeasurement(_ bytes: [UInt8], expectedTag: UInt8) throws -> CM170Measurement {
        try validateLivePayload(bytes, expectedTag: expectedTag)
        let flags = bytes[1]
        let valueOffset: Int
        if (flags & 0x04) != 0 && bytes[4] == 0x11 {
            valueOffset = 11
        } else if (flags & 0x04) != 0 && bytes[4] == 0x22 {
            valueOffset = 13
        } else {
            valueOffset = 5
        }
        let rawLevel = (UInt16(bytes[valueOffset]) << 8) | UInt16(bytes[valueOffset + 1])
        let decibels = Double(rawLevel) / 10.0
        guard decibels <= 160 else {
            throw CM170ProtocolError.implausibleReading(decibels)
        }
        guard let range = CM170Measurement.ranges[bytes[3]] else {
            throw CM170ProtocolError.invalidMeasurementFrame
        }
        return CM170Measurement(
            decibels: decibels,
            weighting: (flags & 0x08) != 0 ? "A" : "C",
            response: (flags & 0x10) != 0 ? "FAST" : "SLOW",
            range: range,
            under: (flags & 0x40) != 0,
            over: (flags & 0x80) != 0,
            recording: (flags & 0x01) != 0,
            minMaxMode: (flags & 0x04) != 0
        )
    }
}

struct CM170Measurement: Equatable {
    struct Range: Equatable {
        let low: Int
        let high: Int
    }
    let decibels: Double
    let weighting: String
    let response: String
    let range: Range
    let under: Bool
    let over: Bool
    let recording: Bool
    let minMaxMode: Bool

    static let ranges: [UInt8: Range] = [
        0x11: Range(low: 30, high: 90),
        0x22: Range(low: 50, high: 110),
        0x44: Range(low: 70, high: 130),
        0x88: Range(low: 30, high: 130)
    ]
}

enum CM170ProtocolError: Error, Equatable, LocalizedError {
    case invalidLength(expected: Int, actual: Int)
    case invalidIdentificationMarkers
    case invalidIdentificationSignature
    case invalidLiveMarkers
    case invalidTag(expected: UInt8, actual: UInt8)
    case invalidMeasurementFrame
    case implausibleReading(Double)

    var errorDescription: String? {
        switch self {
        case .invalidLength(let expected, let actual):
            return "Expected a \(expected)-byte protocol response; received \(actual) bytes."
        case .invalidIdentificationMarkers:
            return "The K/status reply did not contain the expected 0x04/0x05 envelope."
        case .invalidIdentificationSignature:
            return "The K/status reply did not contain the expected SE323 identification signature fragment (323)."
        case .invalidLiveMarkers:
            return "The A/measurement reply did not contain the expected STX/ETX markers."
        case .invalidTag(let expected, let actual):
            return String(format: "Reply tag mismatch: expected 0x%02X, received 0x%02X.", expected, actual)
        case .invalidMeasurementFrame:
            return "The measurement frame contained an unknown range or invalid fixed marker."
        case .implausibleReading(let value):
            return String(format: "Decoded level %.1f dB is outside a plausible meter range.", value)
        }
    }
}
