import Combine
import Foundation
import IOKit.hid

@MainActor
final class CM170HIDMonitor: ObservableObject {
    @Published private(set) var status = "Searching for CM-170"
    @Published private(set) var isConnected = false
    @Published private(set) var isIdentified = false
    @Published private(set) var isMonitoring = false
    @Published private(set) var productName = "CM-170"
    @Published private(set) var lastResponse = "No protocol response yet"
    @Published private(set) var lastTransportError: String?
    @Published private(set) var hidDiagnostics = "No HID input callbacks observed"
    private var inputCallbackCount = 0
    private var recentHIDReports: [String] = []

    private weak var store: SPLDataStore?
    private var manager: IOHIDManager?
    private var discoveryTimer: Timer?
    private var pollTimer: Timer?
    private var transactionTimeout: Timer?
    private var activeDevice: IOHIDDevice?
    private var inputReportBuffer: UnsafeMutablePointer<UInt8>?
    private var session = CM170ProtocolSession()
    private var responseBuffer: [UInt8] = []
    private var nextSequence: UInt8 = 0
    private var transactionKind: TransactionKind?
    private var transactionGeneration = 0

    private enum TransactionKind {
        case identification
        case live(sequence: UInt8)
    }

    init(store: SPLDataStore? = nil) {
        self.store = store
        startMonitoring()
    }

    func attach(store: SPLDataStore) {
        self.store = store
    }

    private func startMonitoring() {
        let newManager = IOHIDManagerCreate(
            kCFAllocatorDefault,
            IOOptionBits(kIOHIDOptionsTypeNone)
        )

        let matching: [String: Any] = [
            kIOHIDVendorIDKey as String: 0x04D9,
            kIOHIDProductIDKey as String: 0xE000
        ]
        IOHIDManagerSetDeviceMatching(newManager, matching as CFDictionary)
        IOHIDManagerScheduleWithRunLoop(
            newManager,
            CFRunLoopGetMain(),
            CFRunLoopMode.defaultMode.rawValue
        )

        let result = IOHIDManagerOpen(
            newManager,
            IOOptionBits(kIOHIDOptionsTypeNone)
        )
        guard result == kIOReturnSuccess else {
            status = "USB access unavailable (\(result))"
            return
        }

        manager = newManager
        refreshConnection()
        discoveryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshConnection() }
        }
    }

    private func refreshConnection() {
        guard let manager else { return }
        let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> ?? []
        guard let device = devices.first else {
            if activeDevice != nil {
                stopLiveMonitoring()
                if let activeDevice {
                    endInputMonitoring(with: activeDevice)
                }
                activeDevice = nil
                session.deviceDisconnected()
                lastResponse = "No protocol response yet"
            }
            isConnected = false
            isIdentified = false
            productName = "CM-170"
            status = "CM-170 not detected"
            return
        }

        let name = IOHIDDeviceGetProperty(
            device,
            kIOHIDProductKey as CFString
        ) as? String

        productName = name.flatMap { $0.isEmpty ? nil : $0 } ?? "CM-170"
        isConnected = true

        if activeDevice == nil {
            activeDevice = device
            session.deviceConnected()
            lastTransportError = nil
            beginInputMonitoring(with: device)
            status = "USB connected · ready to identify"
        }
    }

    private func beginInputMonitoring(with device: IOHIDDevice) {
        guard inputReportBuffer == nil else { return }
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 32)
        buffer.initialize(repeating: 0, count: 32)
        inputReportBuffer = buffer

        IOHIDDeviceRegisterInputReportCallback(
            device,
            buffer,
            32,
            { context, result, _, _, _, report, reportLength in
                guard let context else { return }
                let monitor = Unmanaged<CM170HIDMonitor>
                    .fromOpaque(context)
                    .takeUnretainedValue()
                let bytes: [UInt8]
                if reportLength > 0 {
                    bytes = Array(UnsafeBufferPointer(start: report, count: Int(reportLength)))
                } else {
                    bytes = []
                }
                Task { @MainActor in
                    monitor.handleInputReport(bytes, result: result)
                }
            },
            Unmanaged.passUnretained(self).toOpaque()
        )

        IOHIDDeviceScheduleWithRunLoop(
            device,
            CFRunLoopGetMain(),
            CFRunLoopMode.defaultMode.rawValue
        )

    }

    /// Stop callbacks before releasing the memory registered with IOKit.
    /// The buffer must be recreated if the meter is unplugged and reconnected.
    private func endInputMonitoring(with device: IOHIDDevice) {
        IOHIDDeviceUnscheduleFromRunLoop(
            device,
            CFRunLoopGetMain(),
            CFRunLoopMode.defaultMode.rawValue
        )
        if let buffer = inputReportBuffer {
            buffer.deinitialize(count: 32)
            buffer.deallocate()
            inputReportBuffer = nil
        }
    }

    /// Sends the known SE323 K identification request. This is deliberately
    /// user-triggered; merely plugging in the meter never transmits a command.
    func identifyAndStartMonitoring() {
        guard let device = activeDevice else {
            status = "Connect the CM-170 first"
            return
        }
        guard session.state == .readyForIdentification else {
            status = "Meter is not ready for identification"
            return
        }

        do {
            let transaction = try session.identificationTransaction()
            try send(transaction, to: device)
            try session.identificationRequestWasSent()
            beginTransaction(.identification, timeout: 2.0)
            status = "Sending identification request…"
            lastTransportError = nil
        } catch {
            failTransaction(error.localizedDescription)
        }
    }

    func stopLiveMonitoring() {
        pollTimer?.invalidate()
        pollTimer = nil
        transactionTimeout?.invalidate()
        transactionTimeout = nil
        transactionGeneration &+= 1
        transactionKind = nil
        responseBuffer.removeAll()
        isMonitoring = false
        if isConnected {
            session = CM170ProtocolSession()
            session.deviceConnected()
            isIdentified = false
            status = "USB connected · ready to identify"
        }
    }

    /// A complete, clipboard-friendly snapshot for troubleshooting.
    var copyableDiagnostics: String {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        return [
            "CM170 Monitor Diagnostics",
            "Captured: \(timestamp)",
            "Device: \(productName)",
            "Connected: \(isConnected ? "Yes" : "No")",
            "Identified: \(isIdentified ? "Yes" : "No")",
            "Monitoring: \(isMonitoring ? "Yes" : "No")",
            "Status: \(status)",
            "Last response: \(lastResponse)",
            "USB error: \(lastTransportError ?? "None")",
            "",
            "Recent HID reports:",
            hidDiagnostics
        ].joined(separator: "\n")
    }

    private var isTransactionIdle: Bool {
        if case nil = transactionKind { return true }
        return false
    }

    private func beginLivePoll() {
        guard isMonitoring,
              let device = activeDevice,
              session.state == .identified,
              isTransactionIdle else { return }

        let sequence = nextSequence
        do {
            let transaction = try session.livePollTransaction(sequence: sequence)
            try send(transaction, to: device)
            try session.livePollRequestWasSent(sequence: sequence)
            beginTransaction(.live(sequence: sequence), timeout: 2.0)
        } catch {
            failTransaction(error.localizedDescription)
        }
    }

    private func send(_ transaction: CM170HIDTransaction, to device: IOHIDDevice) throws {
        // macOS IOKit receives the report ID as a separate argument. The CM-170
        // descriptor declares no report IDs, so report ID 0 is passed separately
        // and is not duplicated in either report buffer.
        try setReport(
            device,
            type: kIOHIDReportTypeFeature,
            bytes: transaction.writeCommandFeaturePayload
        )
        try setReport(
            device,
            type: kIOHIDReportTypeOutput,
            bytes: transaction.outputCommandPayload
        )
        try setReport(
            device,
            type: kIOHIDReportTypeFeature,
            bytes: transaction.readDataFeaturePayload
        )
    }

    private func setReport(
        _ device: IOHIDDevice,
        type: IOHIDReportType,
        bytes: [UInt8]
    ) throws {
        let result = bytes.withUnsafeBufferPointer { buffer -> IOReturn in
            guard let baseAddress = buffer.baseAddress else {
                return kIOReturnBadArgument
            }
            return IOHIDDeviceSetReport(
                device,
                type,
                CFIndex(CM170HIDFraming.reportID),
                baseAddress,
                CFIndex(buffer.count)
            )
        }
        guard result == kIOReturnSuccess else {
            throw CM170TransportError.reportWriteFailed(type: type, code: result)
        }
    }

    private func beginTransaction(_ kind: TransactionKind, timeout: TimeInterval) {
        transactionGeneration &+= 1
        let generation = transactionGeneration
        transactionKind = kind
        responseBuffer.removeAll(keepingCapacity: true)
        transactionTimeout?.invalidate()
        transactionTimeout = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.transactionGeneration == generation else { return }
                let expectedLength: Int
                let phase: String
                switch self.transactionKind {
                case .identification:
                    expectedLength = CM170Protocol.identificationResponseLength
                    phase = "identification"
                case .live(let sequence):
                    expectedLength = CM170Protocol.logicalResponseLength
                    phase = String(format: "live poll sequence 0x%02X", sequence)
                case nil:
                    expectedLength = 0
                    phase = "unknown transaction"
                }
                self.failTransaction("Timed out waiting for a complete \(expectedLength)-byte response during \(phase). \(self.inputCallbackCount) HID input callback(s). Recent reports: \(self.hidDiagnostics)")
            }
        }
    }

    private func handleInputReport(_ bytes: [UInt8], result: IOReturn) {
        inputCallbackCount += 1
        let hex = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        let phase: String
        switch transactionKind {
        case .identification:
            phase = "IDENTIFY"
        case .live(let sequence):
            phase = String(format: "LIVE 0x%02X", sequence)
        case nil:
            phase = "IDLE"
        }
        let reportLine = "Input #\(inputCallbackCount) [\(phase)] · IOKit \(result) · \(bytes.count) bytes · \(hex.isEmpty ? "no payload" : hex)"
        recentHIDReports.append(reportLine)
        if recentHIDReports.count > 6 {
            recentHIDReports.removeFirst(recentHIDReports.count - 6)
        }
        hidDiagnostics = recentHIDReports.joined(separator: "\n")
        guard result == kIOReturnSuccess else {
            lastTransportError = "HID input callback failed (IOKit error \(result))."
            return
        }
        guard transactionKind != nil else {
            let hex = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
            lastResponse = "Unsolicited HID report: \(hex)"
            return
        }

        do {
            let expectedLength: Int
            switch transactionKind {
            case .identification:
                expectedLength = CM170Protocol.identificationResponseLength
            case .live:
                expectedLength = CM170Protocol.logicalResponseLength
            case nil:
                return
            }
            let complete: Bool
            if case .live = transactionKind {
                complete = try CM170HIDFraming.appendLiveInputReport(
                    bytes,
                    to: &responseBuffer,
                    expectedLength: expectedLength
                )
            } else {
                complete = try CM170HIDFraming.appendInputReport(
                    bytes,
                    to: &responseBuffer,
                    expectedLength: expectedLength
                )
            }
            guard complete else { return }

            transactionTimeout?.invalidate()
            transactionTimeout = nil
            let kind = transactionKind
            transactionKind = nil
            let response = responseBuffer
            responseBuffer.removeAll(keepingCapacity: true)
            lastResponse = response.map { String(format: "%02X", $0) }.joined(separator: " ")

            switch kind {
            case .identification:
                try session.acceptIdentificationResponse(response)
                isIdentified = true
                isMonitoring = true
                status = "CM-170 protocol handshake accepted · live monitoring"
                pollTimer?.invalidate()
                // Keep USB traffic conservative while the device protocol is still
                // being characterized. A live poll sends three HID reports.
                pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.beginLivePoll() }
                }
                beginLivePoll()
            case .live(let sequence):
                let payload = try session.acceptLivePayload(response)
                nextSequence = sequence &+ 1
                lastResponse = "Live payload: " + payload.map { String(format: "%02X", $0) }.joined(separator: " ")
                status = "CM-170 live data received · SPL decoding pending"
            case nil:
                break
            }
        } catch {
            failTransaction(error.localizedDescription)
        }
    }

    private func failTransaction(_ message: String) {
        transactionTimeout?.invalidate()
        transactionTimeout = nil
        pollTimer?.invalidate()
        pollTimer = nil
        transactionGeneration &+= 1
        transactionKind = nil
        responseBuffer.removeAll()
        isMonitoring = false
        isIdentified = false
        lastTransportError = message
        // Keep the failure reason in the primary menu status as well as the optional detail row.
        status = "USB communication failed: \(message)"
        if isConnected {
            session = CM170ProtocolSession()
            session.deviceConnected()
        }
    }

    deinit {
        discoveryTimer?.invalidate()
        pollTimer?.invalidate()
        transactionTimeout?.invalidate()
        if let activeDevice {
            IOHIDDeviceUnscheduleFromRunLoop(
                activeDevice,
                CFRunLoopGetMain(),
                CFRunLoopMode.defaultMode.rawValue
            )
        }
        if let manager {
            IOHIDManagerUnscheduleFromRunLoop(
                manager,
                CFRunLoopGetMain(),
                CFRunLoopMode.defaultMode.rawValue
            )
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        if let inputReportBuffer {
            inputReportBuffer.deinitialize(count: 32)
            inputReportBuffer.deallocate()
        }
    }
}

private enum CM170TransportError: Error, LocalizedError {
    case reportWriteFailed(type: IOHIDReportType, code: IOReturn)

    var errorDescription: String? {
        switch self {
        case .reportWriteFailed(let type, let code):
            return "Could not send HID report type \(type) (IOKit error \(code))."
        }
    }
}
