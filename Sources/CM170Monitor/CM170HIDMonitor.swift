import Combine
import Foundation
import IOKit.hid

@MainActor
final class CM170HIDMonitor: ObservableObject {
    @Published private(set) var status = "Searching for CM-170"
    @Published private(set) var isConnected = false
    @Published private(set) var productName = "CM-170"

    private var manager: IOHIDManager?
    private var pollTimer: Timer?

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
            isConnected = false
            productName = "CM-170"
            status = "CM-170 not detected"
            return
        }

        let name = IOHIDDeviceGetProperty(
            device,
            kIOHIDProductKey as CFString
        ) as? String

        productName = name?.isEmpty == false ? name! : "CM-170"
        isConnected = true
        status = "USB connected · awaiting protocol"
    }

    deinit {
        pollTimer?.invalidate()
        if let manager {
            IOHIDManagerUnscheduleFromRunLoop(
                manager,
                CFRunLoopGetMain(),
                ("kCFRunLoopDefaultMode" as CFString)
            )
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
    }
}
