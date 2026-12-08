import Foundation

struct CM170HIDTransaction: Equatable {
    let writeCommandFeaturePayload: [UInt8]
    let outputCommandPayload: [UInt8]
    let readDataFeaturePayload: [UInt8]
    let expectedResponseLength: Int
}

struct CM170ProtocolSession {
    enum State: Equatable {
        case disconnected
        case readyForIdentification
        case awaitingIdentification
        case identified
        case awaitingLiveResponse(sequence: UInt8)
    }
    private(set) var state: State = .disconnected

    mutating func deviceConnected() { state = .readyForIdentification }
    mutating func deviceDisconnected() { state = .disconnected }

    func identificationTransaction(tag: UInt8) throws -> CM170HIDTransaction {
        guard state == .readyForIdentification else {
            throw CM170SessionError.invalidState(expected: "ready for identification", actual: state)
        }
        return try Self.makeTransaction(
            command: CM170Protocol.identificationCommand(tag: tag),
            responseLength: CM170Protocol.identificationResponseLength
        )
    }

    mutating func identificationRequestWasSent() throws {
        guard state == .readyForIdentification else {
            throw CM170SessionError.invalidState(expected: "ready for identification", actual: state)
        }
        state = .awaitingIdentification
    }

    mutating func acceptIdentificationResponse(_ bytes: [UInt8]) throws {
        guard state == .awaitingIdentification else {
            throw CM170SessionError.invalidState(expected: "awaiting identification response", actual: state)
        }
        try CM170Protocol.validateIdentificationResponse(bytes)
        state = .identified
    }

    func livePollTransaction(sequence: UInt8) throws -> CM170HIDTransaction {
        guard state == .identified else {
            throw CM170SessionError.invalidState(expected: "identified device", actual: state)
        }
        return try Self.makeTransaction(
            command: CM170Protocol.livePollCommand(sequence: sequence),
            responseLength: CM170Protocol.logicalResponseLength
        )
    }

    mutating func livePollRequestWasSent(sequence: UInt8) throws {
        guard state == .identified else {
            throw CM170SessionError.invalidState(expected: "identified device", actual: state)
        }
        state = .awaitingLiveResponse(sequence: sequence)
    }

    mutating func acceptLivePayload(_ bytes: [UInt8]) throws -> CM170Measurement {
        guard case .awaitingLiveResponse(let sequence) = state else {
            throw CM170SessionError.invalidState(expected: "awaiting live response", actual: state)
        }
        let value = try CM170Protocol.decodeMeasurement(bytes, expectedTag: sequence)
        state = .identified
        return value
    }

    mutating func cancelLivePoll() {
        if case .awaitingLiveResponse = state { state = .identified }
    }

    private static func makeTransaction(command: [UInt8], responseLength: Int) throws -> CM170HIDTransaction {
        CM170HIDTransaction(
            writeCommandFeaturePayload: try CM170HIDFraming.writeCommandFeaturePayload(commandLength: command.count),
            outputCommandPayload: try CM170HIDFraming.outputCommandPayload(command),
            readDataFeaturePayload: try CM170HIDFraming.readDataFeaturePayload(
                logicalPayloadLength: CM170Protocol.inputChunkPayloadLength
            ),
            expectedResponseLength: responseLength
        )
    }
}

enum CM170SessionError: Error, Equatable, LocalizedError {
    case invalidState(expected: String, actual: CM170ProtocolSession.State)
    var errorDescription: String? {
        switch self {
        case .invalidState(let expected, let actual):
            return "CM-170 session is in state \(actual); expected \(expected)."
        }
    }
}
