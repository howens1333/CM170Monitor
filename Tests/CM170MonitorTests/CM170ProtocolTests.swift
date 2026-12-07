import XCTest
@testable import CM170Monitor

final class CM170ProtocolTests: XCTestCase {
    func testIdentificationCommandPayload() {
        XCTAssertEqual(CM170Protocol.identificationCommand, [0x02, 0x4B, 0x00, 0x00, 0x00, 0x00, 0x03])
    }

    func testLivePollCommandIncludesSequence() {
        XCTAssertEqual(CM170Protocol.livePollCommand(sequence: 0x7A), [0x02, 0x41, 0x00, 0x00, 0x00, 0x7A, 0x03])
    }

    func testIdentificationSignature() throws {
        var response = [UInt8](repeating: 0, count: 32)
        response[0] = 0x04
        response[23...25] = ArraySlice("323".utf8)
        response[31] = 0x05
        XCTAssertNoThrow(try CM170Protocol.validateIdentificationResponse(response))
    }

    func testDecodesDefaultBigEndianValueAndRange() throws {
        var response = makeLiveResponse(sequence: 0x2A)
        response[3] = 0x22
        response[5] = 0x02
        response[6] = 0x8A

        let reading = try CM170Protocol.decodeLiveResponse(response, expectedSequence: 0x2A)

        XCTAssertEqual(reading.rawValue, 650)
        XCTAssertEqual(reading.decibels, 65.0, accuracy: 0.001)
        XCTAssertEqual(reading.range, .medium)
        XCTAssertEqual(reading.sequence, 0x2A)
        XCTAssertEqual(reading.rawResponse, response)
    }

    func testDecodesAlternateFieldEleven() throws {
        var response = makeLiveResponse(sequence: 1)
        response[1] = 0x04
        response[4] = 0x11
        response[11] = 0x03
        response[12] = 0x20

        let reading = try CM170Protocol.decodeLiveResponse(response, expectedSequence: 1)
        XCTAssertEqual(reading.rawValue, 800)
        XCTAssertEqual(reading.decibels, 80.0, accuracy: 0.001)
    }

    func testDecodesAlternateFieldTwentyTwo() throws {
        var response = makeLiveResponse(sequence: 2)
        response[1] = 0x04
        response[4] = 0x22
        response[13] = 0x02
        response[14] = 0xBC

        let reading = try CM170Protocol.decodeLiveResponse(response, expectedSequence: 2)
        XCTAssertEqual(reading.rawValue, 700)
        XCTAssertEqual(reading.decibels, 70.0, accuracy: 0.001)
    }

    func testRejectsSequenceMismatch() {
        let response = makeLiveResponse(sequence: 3)
        XCTAssertThrowsError(try CM170Protocol.decodeLiveResponse(response, expectedSequence: 4)) { error in
            XCTAssertEqual(error as? CM170ProtocolError, .sequenceMismatch(expected: 4, received: 3))
        }
    }

    func testUnknownRangeIsPreserved() throws {
        var response = makeLiveResponse(sequence: 5)
        response[3] = 0x99
        let reading = try CM170Protocol.decodeLiveResponse(response, expectedSequence: 5)
        XCTAssertEqual(reading.range, .unknown(0x99))
    }


    func testWriteCommandFeaturePayloadMatchesHTUSBHeader() throws {
        XCTAssertEqual(
            try CM170HIDFraming.writeCommandFeaturePayload(commandLength: 7),
            [0x43, 0x01, 0x00, 0x00, 0x00, 0x00, 0x07]
        )
    }

    func testReadDataFeaturePayloadMatchesHTUSBHeader() throws {
        XCTAssertEqual(
            try CM170HIDFraming.readDataFeaturePayload(responseLength: 32),
            [0x43, 0x04, 0x20, 0x00, 0x00, 0x00, 0x00]
        )
    }

    func testOutputPayloadIncludesCountPrefix() throws {
        XCTAssertEqual(
            try CM170HIDFraming.outputCommandPayload(CM170Protocol.identificationCommand),
            [0x07, 0x02, 0x4B, 0x00, 0x00, 0x00, 0x00, 0x03]
        )
    }

    func testInputReportsReassembleLogicalResponse() throws {
        var assembled: [UInt8] = []
        let first = [0x03, 0x10, 0x11, 0x12, 0x00, 0x00, 0x00, 0x00]
        let second = [0x02, 0x13, 0x14, 0x00, 0x00, 0x00, 0x00, 0x00]

        XCTAssertFalse(try CM170HIDFraming.appendInputReport(first, to: &assembled, expectedLength: 5))
        XCTAssertTrue(try CM170HIDFraming.appendInputReport(second, to: &assembled, expectedLength: 5))
        XCTAssertEqual(assembled, [0x10, 0x11, 0x12, 0x13, 0x14])
    }

    func testInputReportRejectsInvalidCount() {
        var assembled: [UInt8] = []
        XCTAssertThrowsError(
            try CM170HIDFraming.appendInputReport([0x04, 0x01, 0x02], to: &assembled, expectedLength: 4)
        ) { error in
            XCTAssertEqual(error as? CM170HIDFramingError, .invalidPacketCount(declared: 4, available: 2))
        }
    }

    func testInputReportRejectsResponseOverflow() {
        var assembled: [UInt8] = [0x01, 0x02, 0x03]
        XCTAssertThrowsError(
            try CM170HIDFraming.appendInputReport([0x02, 0x04, 0x05], to: &assembled, expectedLength: 4)
        ) { error in
            XCTAssertEqual(error as? CM170HIDFramingError, .responseOverflow(expected: 4, received: 5))
        }
    }

    private func makeLiveResponse(sequence: UInt8) -> [UInt8] {
        var response = [UInt8](repeating: 0, count: 32)
        response[0] = 0x02
        response[31] = 0x03
        response[30] = sequence
        return response
    }
}
