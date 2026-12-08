import XCTest
@testable import CM170Monitor

final class CM170ProtocolTests: XCTestCase {
    /// Synthetic structure fixture, not a captured hardware response.
    /// The original SE323 K/status reply uses 04...05 and carries "323"
    /// at offsets 23–25; other response bytes are intentionally opaque.
    private func helloFrame() -> [UInt8] {
        var bytes = [UInt8](repeating: 0xFF, count: 32)
        bytes[0] = 0x04
        bytes[23] = 0x33
        bytes[24] = 0x32
        bytes[25] = 0x33
        bytes[31] = 0x05
        return bytes
    }
    private func measurementFrame(tag: UInt8, flags: UInt8 = 0x08, value: UInt16 = 602) -> [UInt8] {
        [0x02, flags, 0x00, 0x88, 0x44,
         UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF), 0x00,
         0x02, 0x01, 0x02, 0x02, 0x58, 0x02, 0x20,
         0x10, 0x20, 0x12, 0x07, 0x12, 0x06, 0x26,
         0x80, 0x00, 0x02, 0x04, 0x80, 0x08, 0x00, 0x90,
         tag, 0x03]
    }
    func testIdentificationUsesKNotP() {
        XCTAssertEqual(CM170Protocol.identificationCommand(), [0x02, 0x4B, 0, 0, 0, 0, 0x03])
    }
    func testMeasurementPollIsAWithEchoTag() {
        XCTAssertEqual(CM170Protocol.livePollCommand(sequence: 0x7A), [0x02, 0x41, 0, 0, 0, 0x7A, 0x03])
    }
    func testTagCounterUsesFullByteRange() {
        XCTAssertEqual(CM170Protocol.nextTag(after: 0x02), 0x03)
        XCTAssertEqual(CM170Protocol.nextTag(after: 0xFF), 0x00)
    }
    func testHelloFrameEnvelopeAndIdentificationSignature() throws {
        XCTAssertNoThrow(try CM170Protocol.validateIdentificationResponse(helloFrame()))
    }
    func testHelloRejectsMeasurementEnvelope() {
        var bytes = helloFrame()
        bytes[0] = 0x02
        bytes[31] = 0x03
        XCTAssertThrowsError(try CM170Protocol.validateIdentificationResponse(bytes))
    }
    func testHelloRejectsWrongIdentificationSignature() {
        var bytes = helloFrame()
        bytes[25] = 0x34
        XCTAssertThrowsError(try CM170Protocol.validateIdentificationResponse(bytes))
    }
    func testMeasurementDecoder() throws {
        let result = try CM170Protocol.decodeMeasurement(measurementFrame(tag: 2), expectedTag: 2)
        XCTAssertEqual(result.decibels, 60.2, accuracy: 0.0001)
        XCTAssertEqual(result.weighting, "A")
        XCTAssertEqual(result.response, "SLOW")
        XCTAssertEqual(result.range, CM170Measurement.Range(low: 30, high: 130))
    }

    func testMeasurementUsesAlternateField11WhenMinMaxSelectorMatches() throws {
        var frame = measurementFrame(tag: 4, flags: 0x04, value: 602)
        frame[4] = 0x11
        frame[11] = 0x02
        frame[12] = 0xEE
        let result = try CM170Protocol.decodeMeasurement(frame, expectedTag: 4)
        XCTAssertEqual(result.decibels, 75.0, accuracy: 0.0001)
    }

    func testMeasurementUsesAlternateField22WhenMinMaxSelectorMatches() throws {
        var frame = measurementFrame(tag: 4, flags: 0x04, value: 602)
        frame[4] = 0x22
        frame[13] = 0x03
        frame[14] = 0x20
        let result = try CM170Protocol.decodeMeasurement(frame, expectedTag: 4)
        XCTAssertEqual(result.decibels, 80.0, accuracy: 0.0001)
    }

    func testMeasurementFallsBackToPrimaryFieldWithoutMinMaxFlag() throws {
        var frame = measurementFrame(tag: 4, flags: 0x00, value: 602)
        frame[4] = 0x11
        frame[11] = 0x02
        frame[12] = 0xEE
        let result = try CM170Protocol.decodeMeasurement(frame, expectedTag: 4)
        XCTAssertEqual(result.decibels, 60.2, accuracy: 0.0001)
    }
    func testMeasurementFlags() throws {
        let result = try CM170Protocol.decodeMeasurement(measurementFrame(tag: 5, flags: 0x10, value: 752), expectedTag: 5)
        XCTAssertEqual(result.decibels, 75.2, accuracy: 0.0001)
        XCTAssertEqual(result.weighting, "C")
        XCTAssertEqual(result.response, "FAST")
    }
    func testMeasurementRejectsWrongTagAndBadValue() {
        XCTAssertThrowsError(try CM170Protocol.decodeMeasurement(measurementFrame(tag: 2), expectedTag: 3))
        XCTAssertThrowsError(try CM170Protocol.decodeMeasurement(measurementFrame(tag: 2, value: 0xFFFF), expectedTag: 2))
    }
    func testLiveFrameRejectsWrongMarkersAndRange() {
        var badMarkers = measurementFrame(tag: 3)
        badMarkers[31] = 0x05
        XCTAssertThrowsError(try CM170Protocol.validateLivePayload(badMarkers, expectedTag: 3))

        var badRange = measurementFrame(tag: 3)
        badRange[3] = 0x55
        XCTAssertThrowsError(try CM170Protocol.validateLivePayload(badRange, expectedTag: 3))
    }
    func testTagValueThreeIsValidInMeasurementFrame() throws {
        let frame = measurementFrame(tag: 0x03)
        XCTAssertNoThrow(try CM170Protocol.validateLivePayload(frame, expectedTag: 0x03))
    }
    func testAllDocumentedMeasurementFlagsDecode() throws {
        let result = try CM170Protocol.decodeMeasurement(
            measurementFrame(tag: 9, flags: 0xDD),
            expectedTag: 9
        )
        XCTAssertEqual(result.weighting, "A")
        XCTAssertEqual(result.response, "FAST")
        XCTAssertTrue(result.recording)
        XCTAssertTrue(result.minMaxMode)
        XCTAssertTrue(result.under)
        XCTAssertTrue(result.over)
    }
    func testWriteFeatureMatchesHTUSBLayout() throws {
        // Regression comparison: restore the previous feature-header layout
        // until the newer offset interpretation is verified on physical hardware.
        XCTAssertEqual(
            try CM170HIDFraming.writeCommandFeaturePayload(commandLength: 7),
            [0x43, 0x01, 0x00, 0x00, 0, 0, 0x07, 0]
        )
    }
    func testReadFeatureRequests32ByteBuffer() throws {
        XCTAssertEqual(try CM170HIDFraming.readDataFeaturePayload(logicalPayloadLength: 31), [0x43, 0x04, 0x20, 0, 0, 0, 0, 0])
    }
    func testOutputCarriesKCommandFrame() throws {
        XCTAssertEqual(
            try CM170HIDFraming.outputCommandPayload(CM170Protocol.identificationCommand()),
            [0x07, 0x02, 0x4B, 0, 0, 0, 0, 0x03]
        )
    }
    func testOutputCarriesACommandFrame() throws {
        XCTAssertEqual(
            try CM170HIDFraming.outputCommandPayload(CM170Protocol.livePollCommand(sequence: 0x7A)),
            [0x07, 0x02, 0x41, 0, 0, 0, 0x7A, 0x03]
        )
    }
    func testReassemblesSeparateETX() throws {
        let frame = measurementFrame(tag: 0x2A)
        let first = [UInt8(0x1F)] + Array(frame.prefix(31))
        let etx: [UInt8] = [0x01, 0x03, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        var assembled: [UInt8] = []
        XCTAssertFalse(try CM170HIDFraming.appendResponseInputReport(first, to: &assembled, expectedLength: 32))
        XCTAssertEqual(assembled, Array(frame.prefix(31)))
        XCTAssertTrue(try CM170HIDFraming.appendResponseInputReport(etx, to: &assembled, expectedLength: 32))
        XCTAssertEqual(assembled, frame)
    }
    func testReassemblesRawStandaloneETX() throws {
        let frame = measurementFrame(tag: 0x2A)
        let first = [UInt8(0x1F)] + Array(frame.prefix(31))
        var assembled: [UInt8] = []
        XCTAssertFalse(try CM170HIDFraming.appendResponseInputReport(first, to: &assembled, expectedLength: 32))
        XCTAssertTrue(try CM170HIDFraming.appendResponseInputReport([0x03], to: &assembled, expectedLength: 32))
        XCTAssertEqual(assembled, frame)
    }
    func testZeroLengthReadDoesNotChangeBuffer() throws {
        var assembled: [UInt8] = []
        XCTAssertFalse(try CM170HIDFraming.appendResponseInputReport([0, 0xFF, 0xFF], to: &assembled, expectedLength: 32))
        XCTAssertTrue(assembled.isEmpty)
    }
    func testInputPacketRejectsImpossibleDeclaredCount() {
        var assembled: [UInt8] = []
        XCTAssertThrowsError(
            try CM170HIDFraming.appendResponseInputReport([0x20, 0x01], to: &assembled, expectedLength: 32)
        )
    }
    func testInputPacketRejectsResponseOverflow() {
        var assembled = [UInt8](repeating: 0x02, count: 30)
        XCTAssertThrowsError(
            try CM170HIDFraming.appendResponseInputReport([0x03, 0x11, 0x22, 0x33], to: &assembled, expectedLength: 32)
        )
    }
    func testFeatureBuildersRejectOutOfRangeLengths() {
        XCTAssertThrowsError(try CM170HIDFraming.writeCommandFeaturePayload(commandLength: 0))
        XCTAssertThrowsError(try CM170HIDFraming.writeCommandFeaturePayload(commandLength: 256))
        XCTAssertThrowsError(try CM170HIDFraming.readDataFeaturePayload(logicalPayloadLength: 0))
        XCTAssertThrowsError(try CM170HIDFraming.readDataFeaturePayload(logicalPayloadLength: 255))
    }
    func testSessionRequiresHelloBeforeLivePoll() throws {
        var state = CM170ProtocolSession()
        state.deviceConnected()
        XCTAssertThrowsError(try state.livePollTransaction(sequence: 1))
        _ = try state.identificationTransaction()
        try state.identificationRequestWasSent()
        try state.acceptIdentificationResponse(helloFrame())
        XCTAssertEqual(state.state, .identified)
    }
    func testSessionReturnsDecodedMeasurement() throws {
        var state = CM170ProtocolSession()
        state.deviceConnected()
        _ = try state.identificationTransaction()
        try state.identificationRequestWasSent()
        try state.acceptIdentificationResponse(helloFrame())
        try state.livePollRequestWasSent(sequence: 7)
        XCTAssertEqual(try state.acceptLivePayload(measurementFrame(tag: 7)).decibels, 60.2, accuracy: 0.0001)
    }
}
