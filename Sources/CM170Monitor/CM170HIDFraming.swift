import Foundation

/// HTUSB's logical HID framing, kept separate from IOKit calls.
///
/// The arrays returned here exclude the HID report-ID byte. With the inspected
/// descriptor declaring no Report ID, the IOKit reportID argument is 0. Feature
/// and output reports are padded to their descriptor-declared eight-byte size.
enum CM170HIDFraming {
    static let reportID: UInt32 = 0
    static let featureReportLength = 8
    static let outputReportLength = 8
    static let inputPacketLengthPrefixSize = 1

    enum Operation: UInt8 {
        case writeCommand = 0x01
        case readCommand = 0x02
        case writeData = 0x03
        case readData = 0x04
        case writeEvent = 0x05
        case readEvent = 0x06
    }

    /// Feature-report payload used by HTUSB_WriteCmd.
    static func writeCommandFeaturePayload(commandLength: Int) throws -> [UInt8] {
        guard (0...Int(UInt16.max)).contains(commandLength) else {
            throw CM170HIDFramingError.invalidCommandLength(commandLength)
        }
        return [
            0x43, Operation.writeCommand.rawValue, 0x00,
            UInt8((commandLength >> 8) & 0xFF), 0x00, 0x00,
            UInt8(commandLength & 0xFF),
            0x00
        ]
    }

    /// Feature-report payload used by HTUSB_ReadData.
    ///
    /// HTUSB_ReadData(dwSize, pBuf) takes the total read-buffer size. The
    /// first byte of that buffer is the HTUSB packet's payload-count prefix,
    /// followed by the logical device payload. The observed CM-170 report is
    /// therefore 32 bytes total: one count byte plus 31 data bytes.
    static func readDataFeaturePayload(logicalPayloadLength: Int) throws -> [UInt8] {
        guard (1...0xFE).contains(logicalPayloadLength) else {
            throw CM170HIDFramingError.invalidResponseLength(logicalPayloadLength)
        }
        let requestedBufferLength = logicalPayloadLength + inputPacketLengthPrefixSize
        return [
            0x43, Operation.readData.rawValue, UInt8(requestedBufferLength),
            0x00, 0x00, 0x00, 0x00, 0x00
        ]
    }

    /// Output-report payload: one-byte payload count followed by command bytes.
    static func outputCommandPayload(_ command: [UInt8]) throws -> [UInt8] {
        guard command.count <= 0xFF else {
            throw CM170HIDFramingError.invalidCommandLength(command.count)
        }
        return [UInt8(command.count)] + command
    }

    /// Live polls on the CM-170 produce a one-byte 0x03 acknowledgement,
    /// followed by a separate 31-byte data report. The acknowledgement is a
    /// complete control response, not the first byte of the data payload.
    /// Reassembles any HTUSB response, ignoring the standalone one-byte
    /// 0x03 acknowledgement when it precedes the actual data payload. The
    /// acknowledgement is used by both the initial identification and live
    /// polling transactions.
    static func appendResponseInputReport(
        _ report: [UInt8],
        to accumulated: inout [UInt8],
        expectedLength: Int
    ) throws -> Bool {
        guard !report.isEmpty else {
            throw CM170HIDFramingError.emptyInputReport
        }
        let count = Int(report[0])
        guard count <= report.count - 1 else {
            throw CM170HIDFramingError.invalidPacketCount(
                declared: count,
                available: report.count - 1
            )
        }
        let payload = Array(report[1..<(1 + count)])
        if accumulated.isEmpty, payload == [0x03] {
            return false
        }
        return try appendInputReport(
            report,
            to: &accumulated,
            expectedLength: expectedLength
        )
    }

    /// Backwards-compatible semantic alias for live polling callers.
    static func appendLiveInputReport(
        _ report: [UInt8],
        to accumulated: inout [UInt8],
        expectedLength: Int
    ) throws -> Bool {
        try appendResponseInputReport(
            report,
            to: &accumulated,
            expectedLength: expectedLength
        )
    }

    /// Reassembles HTUSB input packets, whose first byte is the payload count.
    /// Returns nil until the complete logical response has arrived.
    static func appendInputReport(
        _ report: [UInt8],
        to accumulated: inout [UInt8],
        expectedLength: Int
    ) throws -> Bool {
        guard expectedLength > 0 else {
            throw CM170HIDFramingError.invalidResponseLength(expectedLength)
        }
        guard !report.isEmpty else {
            throw CM170HIDFramingError.emptyInputReport
        }
        let count = Int(report[0])
        guard count <= report.count - 1 else {
            throw CM170HIDFramingError.invalidPacketCount(
                declared: count,
                available: report.count - 1
            )
        }
        guard accumulated.count + count <= expectedLength else {
            throw CM170HIDFramingError.responseOverflow(
                expected: expectedLength,
                received: accumulated.count + count
            )
        }

        accumulated.append(contentsOf: report[1..<(1 + count)])
        return accumulated.count == expectedLength
    }
}

enum CM170HIDFramingError: Error, Equatable, LocalizedError {
    case invalidCommandLength(Int)
    case invalidResponseLength(Int)
    case emptyInputReport
    case invalidPacketCount(declared: Int, available: Int)
    case responseOverflow(expected: Int, received: Int)

    var errorDescription: String? {
        switch self {
        case .invalidCommandLength(let length):
            return "Invalid CM-170 command length: \(length)."
        case .invalidResponseLength(let length):
            return "Invalid CM-170 response length: \(length)."
        case .emptyInputReport:
            return "The CM-170 returned an empty input report."
        case .invalidPacketCount(let declared, let available):
            return "Input report declares \(declared) payload bytes but contains only \(available)."
        case .responseOverflow(let expected, let received):
            return "CM-170 response exceeded \(expected) bytes (received at least \(received))."
        }
    }
}
