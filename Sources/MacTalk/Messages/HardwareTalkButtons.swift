import AppKit
import Foundation
import IOKit.hid
import MacTalkCore

/// Bluetooth and USB push-to-talk buttons (and foot pedals, presenter clickers, spare keys).
///
/// Listens to keyboard, keypad, consumer-control and telephony HID devices with IOHIDManager, so it
/// sees real press *and* release events: a proper PTT button records while held and sends on release.
/// macOS asks once for Input Monitoring permission. Only the one learned button does anything; every
/// other key is ignored and never stored.
@MainActor
final class HardwareTalkButtons {
    enum Access { case granted, denied, unknown }

    var onAction: ((TalkButtonAction) -> Void)?
    /// Called with the next learnable key press while learning.
    var onLearned: ((HIDTalkBinding) -> Void)?

    private var manager: IOHIDManager?
    private var interpreter = HIDTalkInterpreter(binding: nil)
    private(set) var isLearning = false

    static var access: Access {
        switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
        case kIOHIDAccessTypeGranted: return .granted
        case kIOHIDAccessTypeDenied: return .denied
        default: return .unknown
        }
    }

    /// Shows the macOS Input Monitoring prompt the first time. Returns whether access is granted.
    @discardableResult
    static func requestAccess() -> Bool { IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) }

    func configure(binding: HIDTalkBinding?, mode: TalkButtonMode) {
        interpreter = HIDTalkInterpreter(binding: binding, mode: mode)
        if binding == nil && !isLearning { stop() } else { start() }
    }

    func startLearning() {
        isLearning = true
        start()
    }

    func stopLearning() {
        isLearning = false
        if interpreter.binding == nil { stop() }
    }

    private func start() {
        guard manager == nil else { return }
        guard Self.access == .granted || Self.requestAccess() else { return }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [[String: Int]] = [
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard],
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Keypad],
            [kIOHIDDeviceUsagePageKey: kHIDPage_Consumer, kIOHIDDeviceUsageKey: kHIDUsage_Csmr_ConsumerControl],
            [kIOHIDDeviceUsagePageKey: kHIDPage_Telephony],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(m, matching as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(m, { context, _, _, value in
            guard let context else { return }
            let element = IOHIDValueGetElement(value)
            let page = Int(IOHIDElementGetUsagePage(element))
            let usage = Int(IOHIDElementGetUsage(element))
            guard HIDTalkBinding.isLearnable(page: page, usage: usage) else { return }
            let device = IOHIDElementGetDevice(element)
            let vendor = IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int
            let product = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int
            let name = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String
            let event = HIDButtonEvent(usagePage: page, usage: usage, pressed: IOHIDValueGetIntegerValue(value) != 0,
                                       vendorID: vendor, productID: product)
            // Scheduled on the main run loop below, so this runs on the main thread.
            MainActor.assumeIsolated {
                Unmanaged<HardwareTalkButtons>.fromOpaque(context).takeUnretainedValue().handle(event, deviceName: name)
            }
        }, context)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        guard IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else { return }
        manager = m
    }

    func stop() {
        guard let manager else { return }
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = nil
        interpreter.reset()
    }

    private func handle(_ event: HIDButtonEvent, deviceName: String?) {
        if isLearning {
            guard event.pressed else { return }
            isLearning = false
            onLearned?(HIDTalkBinding(usagePage: event.usagePage, usage: event.usage, vendorID: event.vendorID,
                                      productID: event.productID, deviceName: deviceName))
            return
        }
        let action = interpreter.handle(event)
        if action != .ignored { onAction?(action) }
    }
}
