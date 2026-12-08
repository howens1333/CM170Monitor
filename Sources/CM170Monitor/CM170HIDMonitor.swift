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
    @Published private(set) var productName = "Unknown Holtek HID device"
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
    let communicationPauseReason = "Active USB communication is enabled; the first transaction is a single, manually initiated K identification."
    private var inputCallbackCount = 0
    // Device-level input registration (the configuration that delivered real
    // reports in earlier builds). The buffer must outlive the registration.
    private var inputReportBuffer: UnsafeMutablePointer<UInt8>?
    private var inputDevice: IOHIDDevice?
    private static let logTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()
    private var recentHIDReports: [String] = []

    private weak var store: SPLDataStore?
    private var manager: IOHIDManager?
    private var discoveryTimer: Timer?
    private var pollTimer: Timer?
    private var nextChunkTimer: Timer?
    private var transactionTimeout: Timer?
    private var activeDevice: IOHIDDevice?
    private var session = CM170ProtocolSession()
    private var responseBuffer: [UInt8] = []
    private var commandTag: UInt8 = 0
    private var responseDeadline: Date?
    private var transactionKind: TransactionKind?
    private var transactionGeneration = 0
    private var drainWaitTimer: Timer?
    private var drainPollingStarted = false
    private var drainPollOutstanding = false
    private var drainQuietPolls = 0
    private var drainPollCount = 0
    private var drainPollGeneration = 0
    private var drainCompletion: (() -> Void)?
    // IOKit report writes can block while the device accepts a report.
    // Keep that wait off the menu-bar app's main thread.
    private let transportQueue = DispatchQueue(
        label: "com.howens1333.cm170monitor.hid-transport",
        qos: .utility
    )

    private enum TransactionKind {
        case draining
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
                endInputMonitoring()
                session.deviceDisconnected()
                lastResponse = "No protocol response yet"
            }
            isConnected = false
            isIdentified = false
            productName = "Not detected"
            deviceAccessRequirement = "Not detected"
            deviceMatchStatus = "No matching callback yet"
            deviceDescriptorSummary = "Not detected"
            status = "Target meter bridge not detected"
            return
        }

        let name = IOHIDDeviceGetProperty(
            device,
            kIOHIDProductKey as CFString
        ) as? String

        productName = name.flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown Holtek HID device"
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
                endInputMonitoring()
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
            beginInputMonitoring(with: device)
            session.deviceConnected()
            lastTransportError = nil
            status = "Holtek USB bridge connected · ready to check protocol"
        }
    }

    private func deviceWasRemoved(_ device: IOHIDDevice, result: IOReturn) {
        guard let activeDevice,
              CFEqual(activeDevice as CFTypeRef, device as CFTypeRef) else { return }
        stopLiveMonitoring()
        self.activeDevice = nil
        endInputMonitoring()
        session.deviceDisconnected()
        isConnected = false
        isIdentified = false
        deviceMatchStatus = "Removed (IOKit \(result))"
        deviceAccessRequirement = "Not detected"
        deviceDescriptorSummary = "Not detected"
        lastResponse = "No protocol response yet"
        status = "CM-170 not detected"
    }

    private func beginInputMonitoring(with device: IOHIDDevice) {
        endInputMonitoring()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 32)
        buffer.initialize(repeating: 0, count: 32)
        inputReportBuffer = buffer
        inputDevice = device

        IOHIDDeviceRegisterInputReportCallback(
            device,
            buffer,
            32,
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
        IOHIDDeviceScheduleWithRunLoop(
            device,
            CFRunLoopGetMain(),
            CFRunLoopMode.commonModes.rawValue
        )
    }

    /// Stop callbacks before releasing the memory registered with IOKit.
    private func endInputMonitoring() {
        if let device = inputDevice, let buffer = inputReportBuffer {
            IOHIDDeviceRegisterInputReportCallback(device, buffer, 32, nil, nil)
            IOHIDDeviceUnscheduleFromRunLoop(
                device,
                CFRunLoopGetMain(),
                CFRunLoopMode.commonModes.rawValue
            )
        }
        if let buffer = inputReportBuffer {
            buffer.deinitialize(count: 32)
            buffer.deallocate()
        }
        inputReportBuffer = nil
        inputDevice = nil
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
    func identifyMeter(withRecovery: Bool = false) {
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
            status = "Meter protocol check is not ready"
            return
        }

        if withRecovery {
            do {
                try startRecoveryIdentification(on: device)
            } catch {
                failTransaction(error.localizedDescription)
            }
            return
        }

        do {
            // Default first contact is deliberately minimal: exactly the SE323
            // K identification transaction, with no recovery write and no drain loop.
            // The original SE323 application sends K with a zero tag.
            let transaction = try session.identificationTransaction()
            try session.identificationRequestWasSent()
            beginTransaction(.identification) // arms a finite submission timeout
            lastTransportError = nil
            status = "Checking meter protocol…"
            send(transaction, to: device)
        } catch {
            failTransaction(error.localizedDescription)
        }
    }

    /// Deliberate, user-chosen recovery: sends `q` (leave logger download mode),
    /// drains stale bridge data, then sends the K identification transaction.
    private func startRecoveryIdentification(on device: IOHIDDevice) throws {
        let recoveryTag = nextCommandTag()
        // K/status is the fixed zero-tag hello request in the original app.
        let transaction = try session.identificationTransaction(tag: 0)
        beginTransaction(.draining)
        status = "Recovering USB bridge · clearing pending data…"
        lastTransportError = nil
        sendRecoveryAndDrain(
            CM170Protocol.endDownloadCommand(tag: recoveryTag),
            on: device,
            generation: transactionGeneration
        ) { [weak self] in
            guard let self else { return }
            do {
                try self.session.identificationRequestWasSent()
                self.transactionKind = .identification
                self.transactionTimeout?.invalidate()
                let generation = self.transactionGeneration
                self.transactionTimeout = self.scheduleTimer(withTimeInterval: 6.0, repeats: false) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.transactionGeneration == generation, self.transactionKind != nil else { return }
                        self.failTransaction("Timed out while submitting K/hello HID reports. Last stage: \(self.lastTransportStage).")
                    }
                }
                self.status = "USB buffer cleared · checking meter protocol…"
                self.send(transaction, to: device)
            } catch {
                self.failTransaction(error.localizedDescription)
            }
        }
    }

    func startLiveMonitoring() {
        guard !communicationPaused else {
            status = communicationPauseReason
            return
        }
        guard isConnected, isIdentified, session.state == .identified else {
            status = "Complete the meter protocol check before live monitoring"
            return
        }
        guard !isMonitoring else { return }

        isMonitoring = true
        status = "Polling live meter measurements"
        pollTimer?.invalidate()
        pollTimer = scheduleTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.beginLivePoll() }
        }
        beginLivePoll()
    }

    func stopLiveMonitoring() {
        pollTimer?.invalidate()
        pollTimer = nil
        nextChunkTimer?.invalidate()
        nextChunkTimer = nil
        transactionTimeout?.invalidate()
        transactionTimeout = nil
        drainWaitTimer?.invalidate()
        drainWaitTimer = nil
        drainCompletion = nil
        drainPollingStarted = false
        drainPollOutstanding = false
        drainPollGeneration &+= 1
        responseDeadline = nil
        transactionGeneration &+= 1
        transactionKind = nil
        responseBuffer.removeAll()
        session.cancelLivePoll()
        isMonitoring = false
        if isConnected {
            status = isIdentified
                ? "Meter protocol accepted · monitoring stopped"
                : "Holtek USB bridge connected · ready to check protocol"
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
            "Input registration: device-level callback, 32-byte buffer (\(inputReportBuffer == nil ? "not registered" : "registered"))",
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

        let sequence = nextCommandTag()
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

    private func nextCommandTag() -> UInt8 {
        commandTag = CM170Protocol.nextTag(after: commandTag)
        return commandTag
    }

    private func sendRecoveryAndDrain(
        _ command: [UInt8],
        on device: IOHIDDevice,
        generation: Int,
        completion: @escaping () -> Void
    ) {
        do {
            let steps = [
                ReportStep(
                    type: kIOHIDReportTypeFeature,
                    bytes: try CM170HIDFraming.writeCommandFeaturePayload(commandLength: command.count),
                    stage: "Preparing logger recovery command"
                ),
                ReportStep(
                    type: kIOHIDReportTypeOutput,
                    bytes: try CM170HIDFraming.outputCommandPayload(command),
                    stage: "Closing interrupted logger download mode"
                )
            ]
            sendReportStep(steps, at: 0, to: device, generation: generation) { [weak self] in
                guard let self, self.transactionGeneration == generation else { return }
                self.drainCompletion = completion
                self.drainWaitTimer?.invalidate()
                self.drainWaitTimer = self.scheduleTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.transactionGeneration == generation else { return }
                        self.beginBridgeDrain(on: device, generation: generation)
                    }
                }
            }
        } catch {
            failTransaction(error.localizedDescription)
        }
    }

    private func beginBridgeDrain(on device: IOHIDDevice, generation: Int) {
        guard transactionGeneration == generation, case .draining? = transactionKind else { return }
        drainPollingStarted = true
        drainPollOutstanding = false
        drainQuietPolls = 0
        drainPollCount = 0
        requestBridgeDrainPoll(on: device, generation: generation)
    }

    private func requestBridgeDrainPoll(on device: IOHIDDevice, generation: Int) {
        guard transactionGeneration == generation, case .draining? = transactionKind else { return }
        guard drainPollCount < 32 else {
            failTransaction("The USB bridge did not become quiet after 32 drain polls. Recent reports: \(hidDiagnostics)")
            return
        }
        drainPollCount += 1
        drainPollGeneration &+= 1
        let pollGeneration = drainPollGeneration
        drainPollOutstanding = true
        do {
            let readStep = ReportStep(
                type: kIOHIDReportTypeFeature,
                bytes: try CM170HIDFraming.readDataFeaturePayload(
                    logicalPayloadLength: CM170Protocol.inputChunkPayloadLength
                ),
                stage: "Draining stale USB bridge data (poll \(drainPollCount))"
            )
            sendReportStep([readStep], at: 0, to: device, generation: generation) { [weak self] in
                guard let self,
                      self.transactionGeneration == generation,
                      self.drainPollGeneration == pollGeneration,
                      self.drainPollOutstanding else { return }
                self.drainWaitTimer?.invalidate()
                self.drainWaitTimer = self.scheduleTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
                    Task { @MainActor in
                        guard let self,
                              self.transactionGeneration == generation,
                              self.drainPollGeneration == pollGeneration,
                              self.drainPollOutstanding else { return }
                        self.completeBridgeDrainPoll(hasPayload: false, on: device, generation: generation)
                    }
                }
            }
        } catch {
            failTransaction(error.localizedDescription)
        }
    }

    private func completeBridgeDrainPoll(hasPayload: Bool, on device: IOHIDDevice, generation: Int) {
        guard transactionGeneration == generation, case .draining? = transactionKind else { return }
        drainWaitTimer?.invalidate()
        drainWaitTimer = nil
        drainPollGeneration &+= 1
        drainPollOutstanding = false
        if hasPayload {
            drainQuietPolls = 0
        } else {
            drainQuietPolls += 1
        }
        if drainQuietPolls >= 3 {
            drainPollingStarted = false
            let completion = drainCompletion
            drainCompletion = nil
            transactionKind = .identification
            transactionTimeout?.invalidate()
            let activeGeneration = transactionGeneration
            transactionTimeout = scheduleTimer(withTimeInterval: 6.0, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.transactionGeneration == activeGeneration, self.transactionKind != nil else { return }
                    self.failTransaction("Timed out while submitting K/hello HID reports. Last stage: \(self.lastTransportStage).")
                }
            }
            completion?()
            return
        }
        drainWaitTimer = scheduleTimer(withTimeInterval: 0.02, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.transactionGeneration == generation else { return }
                self.requestBridgeDrainPoll(on: device, generation: generation)
            }
        }
    }

    private func send(
        _ transaction: CM170HIDTransaction,
        to device: IOHIDDevice
    ) {
        let commandLabel: String
        if case .live = transactionKind {
            commandLabel = "A/measurement"
        } else {
            commandLabel = "K/hello"
        }
        let steps: [ReportStep] = [
            ReportStep(
                type: kIOHIDReportTypeFeature,
                bytes: transaction.writeCommandFeaturePayload,
                stage: "Preparing \(commandLabel) command"
            ),
            ReportStep(
                type: kIOHIDReportTypeOutput,
                bytes: transaction.outputCommandPayload,
                stage: "Sending \(commandLabel) command"
            ),
            ReportStep(
                type: kIOHIDReportTypeFeature,
                bytes: transaction.readDataFeaturePayload,
                stage: "Requesting first STX…ETX frame chunk"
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
        generation: Int,
        onComplete: (() -> Void)? = nil
    ) {
        guard transactionGeneration == generation, transactionKind != nil else { return }
        guard index < steps.count else {
            if let onComplete {
                onComplete()
            } else {
                lastTransportStage = "HID request sent · waiting for complete STX…ETX frame"
                armResponseTimeout(8.0)
            }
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
                self.sendReportStep(
                    steps,
                    at: index + 1,
                    to: device,
                    generation: generation,
                    onComplete: onComplete
                )
            }
        }
        let retainedRequest = Unmanaged.passRetained(request)

        transportQueue.async { [weak self] in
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
        responseDeadline = nil
        transactionTimeout?.invalidate()
        let submissionTimeout: TimeInterval
        if case .draining = kind {
            submissionTimeout = 12.0
        } else {
            submissionTimeout = 6.0
        }
        transactionTimeout = scheduleTimer(withTimeInterval: submissionTimeout, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.transactionGeneration == generation, self.transactionKind != nil else { return }
                self.failTransaction("Timed out while submitting HID reports. Last stage: \(self.lastTransportStage).")
            }
        }
    }

    /// One absolute response deadline covers the frame's first chunk and ETX continuation.
    private func armResponseTimeout(_ timeout: TimeInterval) {
        if responseDeadline == nil { responseDeadline = Date().addingTimeInterval(timeout) }
        let generation = transactionGeneration
        let remaining = max(0.05, responseDeadline!.timeIntervalSinceNow)
        transactionTimeout?.invalidate()
        transactionTimeout = scheduleTimer(withTimeInterval: remaining, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.transactionGeneration == generation else { return }
                let phase: String
                switch self.transactionKind {
                case .draining:
                    phase = "USB bridge drain"
                case .identification:
                    phase = "K/hello"
                case .live(let sequence):
                    phase = String(format: "A/measurement tag 0x%02X", sequence)
                case nil:
                    return
                }
                self.failTransaction("Timed out waiting for the complete 32-byte frame during \(phase). \(self.inputCallbackCount) HID input callback(s). Recent reports: \(self.hidDiagnostics)")
            }
        }
    }

    private func scheduleNextInputChunk(to device: IOHIDDevice, generation: Int) {
        guard transactionGeneration == generation, transactionKind != nil else { return }
        nextChunkTimer?.invalidate()
        nextChunkTimer = scheduleTimer(withTimeInterval: 0.1, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self,
                      self.transactionGeneration == generation,
                      self.transactionKind != nil else { return }
                self.nextChunkTimer = nil
                self.requestNextInputChunk(to: device, generation: generation)
            }
        }
    }

    private func requestNextInputChunk(to device: IOHIDDevice, generation: Int) {
        guard transactionGeneration == generation, transactionKind != nil else { return }
        nextChunkTimer?.invalidate()
        nextChunkTimer = nil
        do {
            let readStep = ReportStep(
                type: kIOHIDReportTypeFeature,
                bytes: try CM170HIDFraming.readDataFeaturePayload(
                    logicalPayloadLength: CM170Protocol.inputChunkPayloadLength
                ),
                stage: "Requesting remaining STX…ETX frame bytes"
            )
            sendReportStep([readStep], at: 0, to: device, generation: generation)
        } catch {
            failTransaction(error.localizedDescription)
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
        case .draining: phase = "DRAIN"
        case .identification: phase = "HELLO"
        case .live(let sequence): phase = String(format: "LIVE 0x%02X", sequence)
        case nil: phase = "IDLE"
        }
        let reportLine = "\(Self.logTimeFormatter.string(from: Date())) Input #\(inputCallbackCount) [\(phase)] · IOKit \(result) · type \(reportType.rawValue) · ID \(reportID) · \(bytes.count) bytes · \(hex.isEmpty ? "no payload" : hex)"
        recentHIDReports.append(reportLine)
        if recentHIDReports.count > 60 { recentHIDReports.removeFirst(recentHIDReports.count - 60) }
        hidDiagnostics = recentHIDReports.joined(separator: "\n")

        guard result == kIOReturnSuccess else {
            lastTransportError = "HID input callback failed (IOKit error \(result))."
            return
        }
        guard reportType == kIOHIDReportTypeInput, reportID == CM170HIDFraming.reportID else {
            lastTransportError = "Ignored unexpected HID report type \(reportType.rawValue), ID \(reportID). Expected input report ID 0."
            return
        }
        if case .draining? = transactionKind {
            guard drainPollingStarted, let device = activeDevice else { return }
            let hasPayload = !bytes.isEmpty && Int(bytes[0]) > 0
            if drainPollOutstanding {
                completeBridgeDrainPoll(hasPayload: hasPayload, on: device, generation: transactionGeneration)
            } else if hasPayload {
                drainQuietPolls = 0
                drainWaitTimer?.invalidate()
                let generation = transactionGeneration
                drainWaitTimer = scheduleTimer(withTimeInterval: 0.02, repeats: false) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.transactionGeneration == generation else { return }
                        self.requestBridgeDrainPoll(on: device, generation: generation)
                    }
                }
            }
            return
        }
        guard transactionKind != nil else {
            lastResponse = "Unsolicited HID report: \(hex)"
            return
        }
        if bytes.isEmpty {
            if let activeDevice {
                scheduleNextInputChunk(to: activeDevice, generation: transactionGeneration)
            }
            return
        }

        do {
            let complete = try CM170HIDFraming.appendResponseInputReport(
                bytes,
                to: &responseBuffer,
                expectedLength: CM170Protocol.frameLength
            )
            guard complete else {
                if let activeDevice {
                    scheduleNextInputChunk(to: activeDevice, generation: transactionGeneration)
                }
                return
            }

            nextChunkTimer?.invalidate()
            nextChunkTimer = nil
            transactionTimeout?.invalidate()
            transactionTimeout = nil
            responseDeadline = nil
            let kind = transactionKind
            transactionKind = nil
            let frame = responseBuffer
            responseBuffer.removeAll(keepingCapacity: true)
            lastResponse = frame.map { String(format: "%02X", $0) }.joined(separator: " ")

            switch kind {
            case .draining:
                failTransaction("Unexpected framed data while clearing the USB bridge buffer.")
            case .identification:
                try session.acceptIdentificationResponse(frame)
                isIdentified = true
                isMonitoring = false
                status = "Meter protocol handshake accepted · ready for live readings"
            case .live:
                let measurement = try session.acceptLivePayload(frame)
                store?.receiveMeterReading(
                    measurement.decibels,
                    weighting: measurement.weighting,
                    response: measurement.response,
                    source: "CM-170 USB"
                )
                lastResponse = String(
                    format: "%.1f dB%@ · %@ · %d–%d dB",
                    measurement.decibels,
                    measurement.weighting,
                    measurement.response,
                    measurement.range.low,
                    measurement.range.high
                )
                status = "CM-170 live measurement received"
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
        nextChunkTimer?.invalidate()
        nextChunkTimer = nil
        drainWaitTimer?.invalidate()
        drainWaitTimer = nil
        drainCompletion = nil
        drainPollingStarted = false
        drainPollOutstanding = false
        responseDeadline = nil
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
        // Unregister the unretained-self callbacks before releasing their
        // registered report buffer or closing the manager.
        if let device = inputDevice, let buffer = inputReportBuffer {
            IOHIDDeviceRegisterInputReportCallback(device, buffer, 32, nil, nil)
            IOHIDDeviceUnscheduleFromRunLoop(
                device,
                CFRunLoopGetMain(),
                CFRunLoopMode.defaultMode.rawValue
            )
        }
        if let buffer = inputReportBuffer {
            buffer.deinitialize(count: 32)
            buffer.deallocate()
        }
        inputReportBuffer = nil
        inputDevice = nil
        discoveryTimer?.invalidate()
        pollTimer?.invalidate()
        nextChunkTimer?.invalidate()
        transactionTimeout?.invalidate()
        drainWaitTimer?.invalidate()
        if let manager {
            IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
            IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
            IOHIDManagerUnscheduleFromRunLoop(
                manager,
                CFRunLoopGetMain(),
                CFRunLoopMode.commonModes.rawValue
            )
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
    }
}

