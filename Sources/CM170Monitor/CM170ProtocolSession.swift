import Foundation

/// A fully described CM-170 request, before it is handed to a physical HID transport.
///
/// The report arrays contain payload bytes only. This type deliberately does not
/// call IOKit or decide physical report-buffer lengths; those details remain
/// isolated until they can be verified against the meter on macOS.
struct CM170HIDTransaction: Equatable {
    let writeCommandFeaturePayload: [UInt8]
    let outputCommandPayload: [UInt8]
    let readDataFeaturePayload: [UInt8]
    let expectedResponseLength: Int
}

/// Enforces the CM-170 command order: identify first, then permit live polling.
///
/// This is a transport-independent state machine. Creating a transaction does
/// not send it. The eventual IOKit layer must explicitly report successful
/// transmission before the corresponding response can be accepted.
struct CM170ProtocolSession {
    enum State: Equatable {
        case disconnected
        case readyForIdentification
        case awaitingIdentification
        case identified
        case awaitingLiveResponse(sequence: UInt8)
    }

    private(set) var state: State = .disconnected

    mutating func deviceConnected() {
        state = .readyForIdentification
    }

    mutating func deviceDisconnected() {
        state = .disconnected
    }

    func identificationTransaction() throws -> CM170HIDTransaction {
        guard state == .readyForIdentification else {
            throw CM170SessionError.invalidState(expected: "ready for identification", actual: state)
        }
        return try Self.makeTransaction(
            command: CM170Protocol.identificationCommand,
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

    mutating func acceptLivePayload(_ bytes: [UInt8]) throws -> [UInt8] {
        guard case .awaitingLiveResponse = state else {
            throw CM170SessionError.invalidState(expected: "awaiting live response", actual: state)
        }
        try CM170Protocol.validateLivePayload(bytes)
        state = .identified
        return bytes
    }

    /// Cancels an in-flight poll without discarding a successful identification.
    mutating func cancelLivePoll() {
        if case .awaitingLiveResponse = state {
            state = .identified
        }
    }

    private static func makeTransaction(command: [UInt8], responseLength: Int) throws -> CM170HIDTransaction {
        CM170HIDTransaction(
            writeCommandFeaturePayload: try CM170HIDFraming.writeCommandFeaturePayload(
                commandLength: command.count
            ),
            outputCommandPayload: try CM170HIDFraming.outputCommandPayload(command),
            readDataFeaturePayload: try CM170HIDFraming.readDataFeaturePayload(
                logicalPayloadLength: responseLength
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
