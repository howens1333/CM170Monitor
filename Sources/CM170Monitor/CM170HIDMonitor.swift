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
            ("kCFRunLoopDefaultMode" as CFString)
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
                    ("kCFRunLoopDefaultMode" as CFString)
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
            beginIdentificationHandshake(with: device)
        }
    }

    private func beginIdentificationHandshake(with device: IOHIDDevice) {
        // The official SE323 software uses this seven-byte 'P' request
        // during connection setup. The CM-170 HID descriptor defines
        // eight-byte feature reports, so the final byte is zero padding.
        let request: [UInt8] = [0x02, 0x50, 0x00, 0x00, 0x00, 0x00, 0x03, 0x00]

        if inputReportBuffer == nil {
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 32)
            buffer.initialize(repeating: 0, count: 32)
            inputReportBuffer = buffer
        }
        guard let buffer = inputReportBuffer else { return }

        // The manager is scheduled on the main run loop, but input callbacks
        // are delivered through the device's own run-loop scheduling.
        IOHIDDeviceScheduleWithRunLoop(
            device,
            CFRunLoopGetMain(),
            ("kCFRunLoopDefaultMode" as CFString)
        )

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

        let result = request.withUnsafeBufferPointer { bytes in
            IOHIDDeviceSetReport(
                device,
                kIOHIDReportTypeOutput,
                0,
                bytes.baseAddress!,
                CFIndex(bytes.count)
            )
        }

        if result == kIOReturnSuccess {
            status = "USB connected · identification requested"
        } else {
            status = "USB connected · request failed (\(result))"
        }
    }

    private func handleInputReport(_ bytes: [UInt8]) {
        guard bytes.count == 32 else {
            lastResponse = "Received HID report (\(bytes.count) bytes)"
            return
        }

        let hex = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        lastResponse = hex

        if bytes.first == 0x04 && bytes.last == 0x05 {
            status = "USB connected · meter responded"
        } else {
            status = "USB connected · received unrecognized response"
        }
    }

    deinit {
        pollTimer?.invalidate()
        if let activeDevice {
            IOHIDDeviceUnscheduleFromRunLoop(
                activeDevice,
                CFRunLoopGetMain(),
                ("kCFRunLoopDefaultMode" as CFString)
            )
        }
        if let manager {
            IOHIDManagerUnscheduleFromRunLoop(
                manager,
                CFRunLoopGetMain(),
                ("kCFRunLoopDefaultMode" as CFString)
            )
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        inputReportBuffer?.deallocate()
    }
}
