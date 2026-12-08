import Foundation

/// HTUSB bridge framing. Report ID 0 is passed separately to IOKit.
enum CM170HIDFraming {
    static let reportID: UInt32 = 0
    static let inputPacketLengthPrefixSize = 1
    static let inputChunkPayloadLength = 31

    enum Operation: UInt8 {
        case writeCommand = 0x01
        case readCommand = 0x02
        case writeData = 0x03
        case readData = 0x04
        case writeEvent = 0x05
        case readEvent = 0x06
    }

    /// HTUSB_WriteCmd feature header, verified against the original HTUSB.dll
    /// export at VA 0x62001D70 (RVA 0x1D70): 43 01 <len lo> <len hi> 00 00 00 00.
    /// The DLL initializes the eight-byte feature payload, writes the low length
    /// byte at header offset 2 and the high byte at offset 3, then passes all
    /// eight bytes to its feature-report helper. IOKit receives report ID 0
    /// separately, so the report ID is not included in this payload.
    static func writeCommandFeaturePayload(commandLength: Int) throws -> [UInt8] {
        guard (1...0xFF).contains(commandLength) else {
            throw CM170HIDFramingError.invalidCommandLength(commandLength)
        }
        return [
            0x43, Operation.writeCommand.rawValue,
            UInt8(commandLength & 0xFF),
            UInt8((commandLength >> 8) & 0xFF),
            0, 0, 0, 0
        ]
    }

    /// HTUSB_ReadData asks for a count byte plus up to 31 serial bytes.
    static func readDataFeaturePayload(logicalPayloadLength: Int) throws -> [UInt8] {
        guard (1...0xFE).contains(logicalPayloadLength) else {
            throw CM170HIDFramingError.invalidResponseLength(logicalPayloadLength)
        }
        return [
            0x43, Operation.readData.rawValue,
            UInt8(logicalPayloadLength + inputPacketLengthPrefixSize), 0, 0, 0, 0, 0
        ]
    }

    /// Output report payload is a byte count followed by the full STX…ETX command.
    static func outputCommandPayload(_ command: [UInt8]) throws -> [UInt8] {
        guard command.count <= 0xFF else {
            throw CM170HIDFramingError.invalidCommandLength(command.count)
        }
        return [UInt8(command.count)] + command
    }

    /// Append a bridge packet. A separate one-byte 0x03 report is the frame's ETX.
    static func appendResponseInputReport(
        _ report: [UInt8],
        to accumulated: inout [UInt8],
        expectedLength: Int
    ) throws -> Bool {
        guard !report.isEmpty else { return false }

        // Some Holtek bridge firmware emits the final ETX as a one-byte
        // input report (03) instead of a normal length-prefixed packet
        // (01 03 ...). Only accept that raw terminator when exactly one
        // byte remains in the expected frame; otherwise 03 is ambiguous.
        if report == [0x03], accumulated.count == expectedLength - 1 {
            accumulated.append(0x03)
            return true
        }

        let count = Int(report[0])
        guard count <= report.count - 1 else {
            throw CM170HIDFramingError.invalidPacketCount(declared: count, available: report.count - 1)
        }
        guard count > 0 else { return false }
        return try appendInputReport(report, to: &accumulated, expectedLength: expectedLength)
    }

    static func appendLiveInputReport(
        _ report: [UInt8],
        to accumulated: inout [UInt8],
        expectedLength: Int
    ) throws -> Bool {
        try appendResponseInputReport(report, to: &accumulated, expectedLength: expectedLength)
    }

    static func appendInputReport(
        _ report: [UInt8],
        to accumulated: inout [UInt8],
        expectedLength: Int
    ) throws -> Bool {
        guard expectedLength > 0 else {
            throw CM170HIDFramingError.invalidResponseLength(expectedLength)
        }
        guard !report.isEmpty else { return false }
        let count = Int(report[0])
        guard count <= report.count - 1 else {
            throw CM170HIDFramingError.invalidPacketCount(declared: count, available: report.count - 1)
        }
        guard accumulated.count + count <= expectedLength else {
            throw CM170HIDFramingError.responseOverflow(expected: expectedLength, received: accumulated.count + count)
        }
        accumulated.append(contentsOf: report[1..<(1 + count)])
        return accumulated.count == expectedLength
    }
}

enum CM170HIDFramingError: Error, Equatable, LocalizedError {
    case invalidCommandLength(Int)
    case invalidResponseLength(Int)
    case invalidPacketCount(declared: Int, available: Int)
    case responseOverflow(expected: Int, received: Int)

    var errorDescription: String? {
        switch self {
        case .invalidCommandLength(let n): return "Invalid CM-170 command length: \(n)."
        case .invalidResponseLength(let n): return "Invalid CM-170 response length: \(n)."
        case .invalidPacketCount(let declared, let available):
            return "Input report declares \(declared) bytes but contains only \(available)."
        case .responseOverflow(let expected, let received):
            return "CM-170 response exceeded \(expected) bytes (received at least \(received))."
        }
    }
}
