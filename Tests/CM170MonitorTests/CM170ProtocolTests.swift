import XCTest
@testable import CM170Monitor

final class CM170ProtocolTests: XCTestCase {
    func testIdentificationCommandPayload() {
        XCTAssertEqual(CM170Protocol.identificationCommand, [0x02, 0x4B, 0x00, 0x00, 0x00, 0x00, 0x03])
    }

    func testLivePollCommandIncludesSequence() {
        XCTAssertEqual(CM170Protocol.livePollCommand(sequence: 0x7A), [0x02, 0x41, 0x00, 0x00, 0x00, 0x7A, 0x03])
    }

    func testObservedIdentificationPayloadIsAcceptedAsProtocolHandshake() throws {
        let response: [UInt8] = [
            0x02, 0x88, 0x00, 0x88, 0x47, 0x82, 0x87, 0x88,
            0x86, 0x04, 0x07, 0xA4, 0x38, 0x81, 0xE7, 0x57,
            0x85, 0x02, 0x26, 0x11, 0x62, 0x17, 0x88, 0x38,
            0x08, 0x14, 0x28, 0x64, 0x81, 0x15, 0x00
        ]
        XCTAssertNoThrow(try CM170Protocol.validateIdentificationResponse(response))
    }

    func testIdentificationRejectsUnexpectedLeadingByte() {
        var response = [UInt8](repeating: 0x00, count: 31)
        response[0] = 0x1F
        XCTAssertThrowsError(try CM170Protocol.validateIdentificationResponse(response))
    }

    func testObservedCM170IdentificationPacket() throws {
        let report: [UInt8] = [
            0x1F, 0x02, 0xF4, 0x5A, 0xA6, 0x08, 0x88, 0xFF,
            0xFF, 0xFF, 0x00, 0x16, 0x00, 0xA2, 0x05, 0x00,
            0x0F, 0xFF, 0xFF, 0xFF, 0x00, 0xDC, 0xFF, 0xFF,
            0x33, 0x32, 0x33, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF
        ]
        var payload: [UInt8] = []
        XCTAssertTrue(try CM170HIDFraming.appendInputReport(
            report,
            to: &payload,
            expectedLength: CM170Protocol.identificationResponseLength
        ))
        XCTAssertNoThrow(try CM170Protocol.validateIdentificationResponse(payload))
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
            [0x43, 0x01, 0x00, 0x00, 0x00, 0x00, 0x07, 0x00]
        )
    }

    func testReadDataFeaturePayloadIncludesHTUSBCountPrefixInRequestedLength() throws {
        // HTUSB_ReadData(32, buffer) receives one prefix byte plus 31 payload bytes.
        XCTAssertEqual(
            try CM170HIDFraming.readDataFeaturePayload(logicalPayloadLength: 31),
            [0x43, 0x04, 0x20, 0x00, 0x00, 0x00, 0x00, 0x00]
        )
    }

    func testOutputPayloadIncludesCountPrefix() throws {
        XCTAssertEqual(
            try CM170HIDFraming.outputCommandPayload(CM170Protocol.identificationCommand),
            [0x07, 0x02, 0x4B, 0x00, 0x00, 0x00, 0x00, 0x03]
        )
    }

    func testLiveAcknowledgementIsNotPrependedToDataPayload() throws {
        var assembled: [UInt8] = []
        let acknowledgement: [UInt8] = [0x01, 0x03, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        let data: [UInt8] = [
            0x1F, 0x02, 0xF4, 0x5A, 0xA5, 0x08, 0x88, 0xFF,
            0xFF, 0xFF, 0x00, 0x16, 0x00, 0xA2, 0x05, 0x00,
            0x0F, 0xFF, 0xFF, 0xFF, 0x00, 0xDC, 0xFF, 0xFF,
            0x33, 0x32, 0x33, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF
        ]

        XCTAssertFalse(try CM170HIDFraming.appendLiveInputReport(
            acknowledgement, to: &assembled, expectedLength: 31
        ))
        XCTAssertTrue(try CM170HIDFraming.appendLiveInputReport(
            data, to: &assembled, expectedLength: 31
        ))
        XCTAssertEqual(assembled, Array(data.dropFirst()))
    }

    func testInputReportsReassembleLogicalResponse() throws {
        var assembled: [UInt8] = []
        let first: [UInt8] = [0x03, 0x10, 0x11, 0x12, 0x00, 0x00, 0x00, 0x00]
        let second: [UInt8] = [0x02, 0x13, 0x14, 0x00, 0x00, 0x00, 0x00, 0x00]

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

    func testSessionRequiresIdentificationBeforePolling() throws {
        var session = CM170ProtocolSession()
        session.deviceConnected()

        XCTAssertEqual(session.state, .readyForIdentification)
        XCTAssertThrowsError(try session.livePollTransaction(sequence: 1))

        let transaction = try session.identificationTransaction()
        XCTAssertEqual(transaction.expectedResponseLength, 31)
        XCTAssertEqual(transaction.readDataFeaturePayload, [0x43, 0x04, 0x20, 0x00, 0x00, 0x00, 0x00, 0x00])
        XCTAssertEqual(transaction.outputCommandPayload, [0x07, 0x02, 0x4B, 0x00, 0x00, 0x00, 0x00, 0x03])

        try session.identificationRequestWasSent()
        XCTAssertEqual(session.state, .awaitingIdentification)
        XCTAssertThrowsError(try session.livePollTransaction(sequence: 1))
    }

    func testSessionOnlyEnablesPollingAfterValidIdentification() throws {
        var session = CM170ProtocolSession()
        session.deviceConnected()
        _ = try session.identificationTransaction()
        try session.identificationRequestWasSent()

        let identification: [UInt8] = [
            0x02, 0x88, 0x00, 0x88, 0x47, 0x82, 0x87, 0x88,
            0x86, 0x04, 0x07, 0xA4, 0x38, 0x81, 0xE7, 0x57,
            0x85, 0x02, 0x26, 0x11, 0x62, 0x17, 0x88, 0x38,
            0x08, 0x14, 0x28, 0x64, 0x81, 0x15, 0x00
        ]
        try session.acceptIdentificationResponse(identification)

        XCTAssertEqual(session.state, .identified)
        let poll = try session.livePollTransaction(sequence: 0x31)
        XCTAssertEqual(poll.outputCommandPayload, [0x07, 0x02, 0x41, 0x00, 0x00, 0x00, 0x31, 0x03])
        XCTAssertEqual(poll.expectedResponseLength, 31)
        XCTAssertEqual(poll.readDataFeaturePayload, [0x43, 0x04, 0x20, 0x00, 0x00, 0x00, 0x00, 0x00])
    }

    func testSessionRejectsInvalidIdentificationAndDoesNotEnablePolling() throws {
        var session = CM170ProtocolSession()
        session.deviceConnected()
        try session.identificationRequestWasSent()

        XCTAssertThrowsError(try session.acceptIdentificationResponse([UInt8](repeating: 0, count: 32)))
        XCTAssertEqual(session.state, .awaitingIdentification)
        XCTAssertThrowsError(try session.livePollTransaction(sequence: 1))
    }

    func testSessionAcceptsObservedLivePayloadStructure() throws {
        var session = CM170ProtocolSession()
        session.deviceConnected()
        try session.identificationRequestWasSent()

        let identification: [UInt8] = [
            0x02, 0x88, 0x00, 0x88, 0x47, 0x82, 0x87, 0x88,
            0x86, 0x04, 0x07, 0xA4, 0x38, 0x81, 0xE7, 0x57,
            0x85, 0x02, 0x26, 0x11, 0x62, 0x17, 0x88, 0x38,
            0x08, 0x14, 0x28, 0x64, 0x81, 0x15, 0x00
        ]
        try session.acceptIdentificationResponse(identification)

        try session.livePollRequestWasSent(sequence: 0x00)
        let livePayload: [UInt8] = [
            0x02, 0xF4, 0x5A, 0xA5, 0x08, 0x88, 0xFF, 0xFF,
            0xFF, 0x00, 0x16, 0x00, 0xA2, 0x05, 0x00, 0x0F,
            0xFF, 0xFF, 0xFF, 0x00, 0xDC, 0xFF, 0xFF, 0x33,
            0x32, 0x33, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF
        ]
        XCTAssertEqual(try session.acceptLivePayload(livePayload), livePayload)
        XCTAssertEqual(session.state, .identified)
    }

    func testCancellingLivePollReturnsToIdentifiedState() throws {
        var session = CM170ProtocolSession()
        session.deviceConnected()
        try session.identificationRequestWasSent()
        let identification: [UInt8] = [
            0x02, 0x88, 0x00, 0x88, 0x47, 0x82, 0x87, 0x88,
            0x86, 0x04, 0x07, 0xA4, 0x38, 0x81, 0xE7, 0x57,
            0x85, 0x02, 0x26, 0x11, 0x62, 0x17, 0x88, 0x38,
            0x08, 0x14, 0x28, 0x64, 0x81, 0x15, 0x00
        ]
        try session.acceptIdentificationResponse(identification)
        try session.livePollRequestWasSent(sequence: 0x12)
        XCTAssertEqual(session.state, .awaitingLiveResponse(sequence: 0x12))

        session.cancelLivePoll()

        XCTAssertEqual(session.state, .identified)
        XCTAssertNoThrow(try session.livePollTransaction(sequence: 0x13))
    }

    func testDisconnectResetsSessionState() throws {
        var session = CM170ProtocolSession()
        session.deviceConnected()
        try session.identificationRequestWasSent()
        session.deviceDisconnected()

        XCTAssertEqual(session.state, .disconnected)
        XCTAssertThrowsError(try session.identificationTransaction())
    }

    private func makeLiveResponse(sequence: UInt8) -> [UInt8] {
        var response = [UInt8](repeating: 0, count: 32)
        response[0] = 0x02
        response[31] = 0x03
        response[30] = sequence
        return response
    }
}
