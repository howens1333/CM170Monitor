import Combine
import Foundation
import IOKit.hid

@MainActor
final class CM170HIDMonitor: ObservableObject {
    @Published private(set) var status = "Searching for CM-170"
    @Published private(set) var isConnected = false
    @Published private(set) var productName = "CM-170"
    @Published private(set) var lastResponse = "No protocol response yet"

    private var manager: IOHIDManager?
    private var pollTimer: Timer?
    private var activeDevice: IOHIDDevice?
    private var inputReportBuffer: UnsafeMutablePointer<UInt8>?

    init() {
        startMonitoring()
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
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshConnection()
            }
        }
    }

    private func refreshConnection() {
        guard let manager else { return }
        let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> ?? []
        guard let device = devices.first else {
            if let activeDevice {
                IOHIDDeviceUnscheduleFromRunLoop(
                    activeDevice,
                    CFRunLoopGetMain(),
                    CFRunLoopMode.defaultMode.rawValue
                )
                self.activeDevice = nil
                lastResponse = "No protocol response yet"
            }
            isConnected = false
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
            beginPassiveMonitoring(with: device)
        }
    }

    private func beginPassiveMonitoring(with device: IOHIDDevice) {
        // Listen for reports without sending commands. The previous output-report
        // experiment destabilized the host USB connection, so keep this passive
        // until the device's command framing is verified.
        if inputReportBuffer == nil {
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 32)
            buffer.initialize(repeating: 0, count: 32)
            inputReportBuffer = buffer
        }
        guard let buffer = inputReportBuffer else { return }

        IOHIDDeviceRegisterInputReportCallback(
            device,
            buffer,
            32,
            { context, result, _, _, _, report, reportLength in
                guard let context, result == kIOReturnSuccess, reportLength > 0 else { return }
                let monitor = Unmanaged<CM170HIDMonitor>
                    .fromOpaque(context)
                    .takeUnretainedValue()
                let bytes = Array(UnsafeBufferPointer(
                    start: report,
                    count: Int(reportLength)
                ))
                Task { @MainActor in
                    monitor.handleInputReport(bytes)
                }
            },
            Unmanaged.passUnretained(self).toOpaque()
        )

        IOHIDDeviceScheduleWithRunLoop(
            device,
            CFRunLoopGetMain(),
            CFRunLoopMode.defaultMode.rawValue
        )
        status = "USB connected · protocol handshake not yet run"

    }

    private func handleInputReport(_ bytes: [UInt8]) {
        guard bytes.count == 32 else {
            lastResponse = "Received HID report (\(bytes.count) bytes)"
            return
        }

        let hex = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        lastResponse = hex

        // A passive report is not proof of a successful K identification
        // handshake. Keep physical USB presence separate from protocol
        // identification until an explicit request/response succeeds.
        status = "USB connected · passive report received (unidentified)"
    }

    deinit {
        pollTimer?.invalidate()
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
        inputReportBuffer?.deallocate()
    }
}
