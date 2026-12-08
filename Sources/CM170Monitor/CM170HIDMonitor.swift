import Combine
import Foundation
import IOKit.hid
import IOKit.hidsystem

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
    @Published private(set) var managerOpenStatus = "Not attempted"
    @Published private(set) var deviceAccessRequirement = "Not determined"
    @Published private(set) var deviceMatchStatus = "No matching callback yet"
    @Published private(set) var deviceDescriptorSummary = "Not detected"
    @Published private(set) var reportDescriptorDetails = "Not retrieved"
    @Published private(set) var lastTransportStage = "No HID transaction sent"
    let communicationPaused = false
    let communicationPauseReason = "Active USB communication is enabled for a manually initiated, single identification transaction."
    private var inputCallbackCount = 0
    private var recentHIDReports: [String] = []

    private weak var store: SPLDataStore?
    private var manager: IOHIDManager?
    private var discoveryTimer: Timer?
    private var pollTimer: Timer?
    private var transactionTimeout: Timer?
    private var activeDevice: IOHIDDevice?
    private var session = CM170ProtocolSession()
    private var responseBuffer: [UInt8] = []
    private var transactionKind: TransactionKind?
    private var transactionGeneration = 0
    // IOKit report writes can block while the device accepts a report.
    // Keep that wait off the menu-bar app's main thread.
    private let transportQueue = DispatchQueue(
        label: "com.howens1333.cm170monitor.hid-transport",
        qos: .utility
    )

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

        // Register at the manager level so IOKit owns appropriately-sized
        // per-device input buffers and applies the callback to hot-plugged devices.
        IOHIDManagerRegisterInputReportCallback(
            newManager,
            { context, result, _, reportType, reportID, report, reportLength in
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
                    monitor.handleInputReport(
                        bytes,
                        result: result,
                        reportType: reportType,
                        reportID: reportID
                    )
                }
            },
            Unmanaged.passUnretained(self).toOpaque()
        )

        // These callbacks report device matching and hot-plug lifecycle.
        // This callback reports IOKit's device-matching result; it is not a separate
        // IOHIDDeviceOpen call and must not be presented as proof that the device
        // was explicitly opened by this application.
        IOHIDManagerRegisterDeviceMatchingCallback(
            newManager,
            { context, result, _, device in
                guard let context else { return }
                let monitor = Unmanaged<CM170HIDMonitor>
                    .fromOpaque(context)
                    .takeUnretainedValue()
                Task { @MainActor in
                    monitor.deviceWasMatched(device, result: result)
                }
            },
            Unmanaged.passUnretained(self).toOpaque()
        )
        IOHIDManagerRegisterDeviceRemovalCallback(
            newManager,
            { context, result, _, device in
                guard let context else { return }
                let monitor = Unmanaged<CM170HIDMonitor>
                    .fromOpaque(context)
                    .takeUnretainedValue()
                Task { @MainActor in
                    monitor.deviceWasRemoved(device, result: result)
                }
            },
            Unmanaged.passUnretained(self).toOpaque()
        )

        // Menus and popovers run the main loop in tracking modes as well as
        // default mode. Common modes keep HID input flowing while the menu is open.
        IOHIDManagerScheduleWithRunLoop(
            newManager,
            CFRunLoopGetMain(),
            CFRunLoopMode.commonModes.rawValue
        )


        let result = IOHIDManagerOpen(
            newManager,
            IOOptionBits(kIOHIDOptionsTypeNone)
        )
        managerOpenStatus = result == kIOReturnSuccess
            ? "Succeeded (IOKit 0)"
            : "Failed (IOKit \(result))"
        guard result == kIOReturnSuccess else {
            status = "USB manager access unavailable (\(result))"
            return
        }

        manager = newManager
        refreshConnection()
        discoveryTimer = scheduleTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshConnection() }
        }
    }

    private func refreshConnection() {
        guard let manager else { return }
        let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> ?? []
        guard let device = devices.first else {
            if activeDevice != nil {
                stopLiveMonitoring()
                activeDevice = nil
                session.deviceDisconnected()
                lastResponse = "No protocol response yet"
            }
            isConnected = false
            isIdentified = false
            productName = "CM-170"
            deviceAccessRequirement = "Not detected"
            deviceMatchStatus = "No matching callback yet"
            deviceDescriptorSummary = "Not detected"
            status = "CM-170 not detected"
            return
        }

        let name = IOHIDDeviceGetProperty(
            device,
            kIOHIDProductKey as CFString
        ) as? String

        productName = name.flatMap { $0.isEmpty ? nil : $0 } ?? "CM-170"
        isConnected = true
        deviceDescriptorSummary = describeDevice(device)
        if activeDevice == nil {
            status = "USB device enumerated · waiting for matching callback"
        }
    }

    private func deviceWasMatched(_ device: IOHIDDevice, result: IOReturn) {
        let name = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String
        productName = name.flatMap { $0.isEmpty ? nil : $0 } ?? "CM-170"
        isConnected = true
        deviceDescriptorSummary = describeDevice(device)
        deviceMatchStatus = result == kIOReturnSuccess
            ? "Matching callback returned IOKit success (0)"
            : "Matching callback returned IOKit error \(result)"

        guard result == kIOReturnSuccess else {
            if let currentDevice = self.activeDevice,
               CFEqual(currentDevice as CFTypeRef, device as CFTypeRef) {
                self.activeDevice = nil
            }
            isIdentified = false
            isMonitoring = false
            lastTransportError = "Device matching callback returned IOKit error \(result)."
            status = "CM-170 matching callback reported an error"
            return
        }

        let isDifferentDevice: Bool
        if let activeDevice {
            isDifferentDevice = !CFEqual(activeDevice as CFTypeRef, device as CFTypeRef)
        } else {
            isDifferentDevice = true
        }
        if isDifferentDevice {
            if activeDevice != nil {
                stopLiveMonitoring()
                session.deviceDisconnected()
            }
            activeDevice = device
            session.deviceConnected()
            lastTransportError = nil
            status = "USB connected · ready to identify"
        }
    }

    private func deviceWasRemoved(_ device: IOHIDDevice, result: IOReturn) {
        guard let activeDevice,
              CFEqual(activeDevice as CFTypeRef, device as CFTypeRef) else { return }
        stopLiveMonitoring()
        self.activeDevice = nil
        session.deviceDisconnected()
        isConnected = false
        isIdentified = false
        deviceMatchStatus = "Removed (IOKit \(result))"
        deviceAccessRequirement = "Not detected"
        deviceDescriptorSummary = "Not detected"
        lastResponse = "No protocol response yet"
        status = "CM-170 not detected"
    }

    private func describeDevice(_ device: IOHIDDevice) -> String {
        func number(_ key: String) -> String {
            guard let value = IOHIDDeviceGetProperty(device, key as CFString) as? NSNumber else {
                return "not reported"
            }
            return String(format: "0x%X", value.uint32Value)
        }

        func stringProperty(_ key: String) -> String {
            guard let value = IOHIDDeviceGetProperty(device, key as CFString) as? String,
                  !value.isEmpty else { return "not reported" }
            return value
        }

        let usagePage = number("PrimaryUsagePage")
        let usage = number("PrimaryUsage")
        let vendorID = number("VendorID")
        let productID = number("ProductID")
        let interfaceNumber = number("InterfaceNumber")
        let locationID = number("LocationID")
        let transport = stringProperty("Transport")
        let manufacturer = stringProperty("Manufacturer")
        let product = stringProperty("Product")
        let serial = stringProperty("SerialNumber")
        let maxInput = number("MaxInputReportSize")
        let maxOutput = number("MaxOutputReportSize")
        let maxFeature = number("MaxFeatureReportSize")
        let summary = "USB/HID \(transport) · VID/PID \(vendorID)/\(productID) · interface \(interfaceNumber) · location \(locationID) · usage \(usagePage)/\(usage) · reports in/out/feature \(maxInput)/\(maxOutput)/\(maxFeature) · manufacturer \(manufacturer) · product \(product) · serial \(serial)"
        if let requiresTCC = IOHIDDeviceGetProperty(
            device,
            "RequiresTCCAuthorization" as CFString
        ) as? NSNumber {
            deviceAccessRequirement = requiresTCC.boolValue ? "Yes" : "No"
        } else {
            deviceAccessRequirement = "Not reported"
        }
        if let descriptor = IOHIDDeviceGetProperty(
            device,
            kIOHIDReportDescriptorKey as CFString
        ) as? Data {
            let hex = descriptor.map { String(format: "%02X", $0) }.joined(separator: " ")
            reportDescriptorDetails = "Report descriptor (\(descriptor.count) bytes): \(hex)"
        } else {
            reportDescriptorDetails = "Report descriptor unavailable from IOKit"
        }

        return summary
    }

    /// Sends the known SE323 K identification request. This is deliberately
    /// user-triggered; merely plugging in the meter never transmits a command.
    func identifyMeter() {
        guard !communicationPaused else {
            status = communicationPauseReason
            lastTransportError = "No USB reports were sent. Active communication is locked pending protocol and hardware review."
            return
        }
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
            // Arm the response state before writing; an unusually fast device
            // response must never arrive while the transaction is still "idle".
            try session.identificationRequestWasSent()
            beginTransaction(.identification)
            status = "Sending identification request…"
            lastTransportError = nil
            send(transaction, to: device)
        } catch {
            failTransaction(error.localizedDescription)
        }
    }

    func startLiveMonitoring() {
        guard !communicationPaused else {
            status = communicationPauseReason
            return
        }
        guard isConnected, isIdentified, session.state == .identified else {
            status = "Identify the meter before starting live monitoring"
            return
        }
        guard !isMonitoring else { return }

        isMonitoring = true
        status = "CM-170 live monitoring started · SPL decoding pending"
        pollTimer?.invalidate()
        pollTimer = scheduleTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.beginLivePoll() }
        }
        beginLivePoll()
    }

    func stopLiveMonitoring() {
        pollTimer?.invalidate()
        pollTimer = nil
        transactionTimeout?.invalidate()
        transactionTimeout = nil
        transactionGeneration &+= 1
        transactionKind = nil
        responseBuffer.removeAll()
        session.cancelLivePoll()
        isMonitoring = false
        if isConnected {
            status = isIdentified
                ? "CM-170 identified · monitoring stopped"
                : "USB connected · ready to identify"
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
            "Last transport stage: \(lastTransportStage)",
            "Active USB communication: \(communicationPaused ? "DISABLED" : "ENABLED")",
            "Communication pause reason: \(communicationPauseReason)",
            "Device RequiresTCCAuthorization property: \(deviceAccessRequirement)",
            "IOHIDManagerOpen result: \(managerOpenStatus)",
            "Device matching callback: \(deviceMatchStatus)",
            "HID descriptor: \(deviceDescriptorSummary)",
            "Raw HID report descriptor: \(reportDescriptorDetails)",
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

        // The published HTUSB example for VID/PID 04D9:E000 polls with byte 5 = 0.
        // Keep that reserved byte fixed until a real capture proves it is a counter.
        let sequence: UInt8 = 0
        do {
            let transaction = try session.livePollTransaction(sequence: sequence)
            try session.livePollRequestWasSent(sequence: sequence)
            beginTransaction(.live(sequence: sequence))
            send(transaction, to: device)
        } catch {
            failTransaction(error.localizedDescription)
        }
    }

    private struct ReportStep {
        let type: IOHIDReportType
        let bytes: [UInt8]
        let stage: String
    }

    /// Owns a stable report buffer until IOKit calls the completion callback.
    // SAFETY: The report buffer and length are immutable after init. Ownership
    // is transferred to IOKit through the retained callback context, and the
    // buffer is released exactly once by the completion or immediate-error path.
    private final class ReportWriteRequest: @unchecked Sendable {
        let buffer: UnsafeMutablePointer<UInt8>
        let length: CFIndex
        let completion: (IOReturn) -> Void

        init(bytes: [UInt8], completion: @escaping (IOReturn) -> Void) {
            precondition(!bytes.isEmpty)
            length = CFIndex(bytes.count)
            self.completion = completion
            buffer = .allocate(capacity: bytes.count)
            bytes.withUnsafeBufferPointer { source in
                buffer.initialize(from: source.baseAddress!, count: source.count)
            }
        }

        deinit {
            buffer.deinitialize(count: Int(length))
            buffer.deallocate()
        }
    }

    private func send(_ transaction: CM170HIDTransaction, to device: IOHIDDevice) {
        // The manager callback is armed before this ordered three-report sequence.
        // Report ID 0 is supplied as a separate IOKit argument.
        let steps = [
            ReportStep(
                type: kIOHIDReportTypeFeature,
                bytes: transaction.writeCommandFeaturePayload,
                stage: "Writing command feature report"
            ),
            ReportStep(
                type: kIOHIDReportTypeOutput,
                bytes: transaction.outputCommandPayload,
                stage: "Writing command output report"
            ),
            ReportStep(
                type: kIOHIDReportTypeFeature,
                bytes: transaction.readDataFeaturePayload,
                stage: "Requesting input data feature report"
            )
        ]
        sendReportStep(steps, at: 0, to: device, generation: transactionGeneration)
    }

    /// Sends one report at a time. The next stage starts only after IOKit
    /// completes the previous stage, and every request has a finite timeout.
    private func sendReportStep(
        _ steps: [ReportStep],
        at index: Int,
        to device: IOHIDDevice,
        generation: Int
    ) {
        guard transactionGeneration == generation, transactionKind != nil else { return }
        guard index < steps.count else {
            lastTransportStage = "All three HID reports completed successfully · waiting for device response"
            // The response timer must not include the three sequential IOKit
            // report submissions. Each submission already has its own 1-second
            // IOKit timeout; starting the response timer before those writes
            // can expire before the read request has even been issued.
            armResponseTimeout(3.0)
            return
        }

        let step = steps[index]
        lastTransportStage = step.stage
        let request = ReportWriteRequest(bytes: step.bytes) { [weak self] result in
            Task { @MainActor in
                guard let self, self.transactionGeneration == generation else { return }
                guard result == kIOReturnSuccess else {
                    self.failTransaction(
                        "HID report stage ‘\(step.stage)’ failed (IOKit error \(result))."
                    )
                    return
                }
                self.sendReportStep(steps, at: index + 1, to: device, generation: generation)
            }
        }
        let retainedRequest = Unmanaged.passRetained(request)

        transportQueue.async { [weak self] in
            // Apple documents that the callback variant may still block while
            // the report is being issued. This queue isolates that wait from
            // SwiftUI and the main run loop.
            let result = IOHIDDeviceSetReportWithCallback(
                device,
                step.type,
                CFIndex(CM170HIDFraming.reportID),
                request.buffer,
                request.length,
                1.0,
                { context, result, _, _, _, _, _ in
                    guard let context else { return }
                    let completedRequest = Unmanaged<ReportWriteRequest>
                        .fromOpaque(context)
                        .takeRetainedValue()
                    completedRequest.completion(result)
                },
                retainedRequest.toOpaque()
            )

            // On an immediate submission error, no completion callback is
            // pending, so release the retained callback context here.
            guard result == kIOReturnSuccess else {
                _ = retainedRequest.takeRetainedValue()
                Task { @MainActor in
                    guard let self, self.transactionGeneration == generation else { return }
                    self.failTransaction(
                        "Could not submit HID report stage ‘\(step.stage)’ (IOKit error \(result))."
                    )
                }
                return
            }
        }
    }

    private func scheduleTimer(
        withTimeInterval interval: TimeInterval,
        repeats: Bool,
        block: @escaping @Sendable (Timer) -> Void
    ) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats, block: block)
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func beginTransaction(_ kind: TransactionKind) {
        transactionGeneration &+= 1
        let generation = transactionGeneration
        transactionKind = kind
        responseBuffer.removeAll(keepingCapacity: true)
        transactionTimeout?.invalidate()
        // Separate watchdog for the ordered report-write phase. Each IOKit
        // write has a 1-second timeout, but a missing completion callback must
        // not leave the transaction permanently stuck before the read request.
        transactionTimeout = scheduleTimer(withTimeInterval: 6.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self,
                      self.transactionGeneration == generation,
                      self.transactionKind != nil else { return }
                self.failTransaction(
                    "Timed out while submitting the three HID reports. Last stage: \\(self.lastTransportStage)."
                )
            }
        }
    }

    /// Starts only after all three command/read reports have been accepted by
    /// IOKit. The per-report submission timeout is handled independently by
    /// IOHIDDeviceSetReportWithCallback.
    private func armResponseTimeout(_ timeout: TimeInterval) {
        let generation = transactionGeneration
        transactionTimeout?.invalidate()
        transactionTimeout = scheduleTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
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
                    return
                }
                self.failTransaction("Timed out waiting for a complete \\(expectedLength)-byte response during \\(phase). \\(self.inputCallbackCount) HID input callback(s). Recent reports: \\(self.hidDiagnostics)")
            }
        }
    }

    private func handleInputReport(
        _ bytes: [UInt8],
        result: IOReturn,
        reportType: IOHIDReportType,
        reportID: UInt32
    ) {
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
        let reportLine = "Input #\(inputCallbackCount) [\(phase)] · IOKit \(result) · type \(reportType.rawValue) · ID \(reportID) · \(bytes.count) bytes · \(hex.isEmpty ? "no payload" : hex)"
        recentHIDReports.append(reportLine)
        if recentHIDReports.count > 6 {
            recentHIDReports.removeFirst(recentHIDReports.count - 6)
        }
        hidDiagnostics = recentHIDReports.joined(separator: "\n")
        guard result == kIOReturnSuccess else {
            lastTransportError = "HID input callback failed (IOKit error \(result))."
            return
        }
        // The inspected descriptor has no Report ID and all data arrives as
        // input reports. Never let an unexpected report type/ID contaminate
        // an in-flight logical response.
        guard reportType == kIOHIDReportTypeInput, reportID == CM170HIDFraming.reportID else {
            lastTransportError = "Ignored unexpected HID report type \(reportType.rawValue), ID \(reportID). Expected input report ID 0."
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
            let complete = try CM170HIDFraming.appendResponseInputReport(
                bytes,
                to: &responseBuffer,
                expectedLength: expectedLength
            )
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
                isMonitoring = false
                status = "CM-170 identified · ready to start monitoring"
                // Identification is a one-shot handshake. Live polling is a
                // separate, explicit action so a successful handshake never
                // silently starts a repeating sequence of HID writes.
            case .live(let sequence):
                let payload = try session.acceptLivePayload(response)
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
        if let manager {
            IOHIDManagerUnscheduleFromRunLoop(
                manager,
                CFRunLoopGetMain(),
                CFRunLoopMode.commonModes.rawValue
            )
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
    }
}

