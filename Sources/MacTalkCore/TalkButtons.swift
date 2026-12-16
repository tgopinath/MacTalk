import Foundation

/// A hardware talk button: a Bluetooth or USB push-to-talk button, a foot pedal, a presenter
/// clicker or any key on an HID device. Learned once in Settings by pressing it.
///
/// Stored as the HID usage the device sends (usage page + usage) and, when known, the device's
/// vendor and product ids so the same key on your normal keyboard doesn't also talk.
public struct HIDTalkBinding: Codable, Sendable, Equatable {
    public var usagePage: Int
    public var usage: Int
    public var vendorID: Int?
    public var productID: Int?
    /// The device's product name, for Settings ("Pryme PTT-Z").
    public var deviceName: String?

    public init(usagePage: Int, usage: Int, vendorID: Int? = nil, productID: Int? = nil, deviceName: String? = nil) {
        self.usagePage = usagePage; self.usage = usage; self.vendorID = vendorID; self.productID = productID
        self.deviceName = deviceName
    }

    public func matches(_ event: HIDButtonEvent) -> Bool {
        guard event.usagePage == usagePage, event.usage == usage else { return false }
        if let vendorID, let v = event.vendorID, v != vendorID { return false }
        if let productID, let p = event.productID, p != productID { return false }
        return true
    }

    /// "Play/Pause on Pryme PTT-Z", "Key F13 on USB Foot Switch".
    public var label: String {
        let key = HIDUsageNames.name(page: usagePage, usage: usage)
        guard let deviceName = deviceName?.nonEmpty else { return key }
        return "\(key) on \(deviceName)"
    }

    public static let pageKeyboard = 0x07
    public static let pageConsumer = 0x0C
    public static let pageButton = 0x09
    public static let pageTelephony = 0x0B

    /// Usages worth learning: keyboard keys, consumer (media) keys, telephony hook/flash and plain buttons.
    /// Keyboard usages 0xE0–0xE7 are modifiers, and 0x00–0x03 are error/rollover codes.
    public static func isLearnable(page: Int, usage: Int) -> Bool {
        switch page {
        case pageKeyboard: return (0x04...0xDF).contains(usage)
        case pageConsumer: return usage > 0 && usage != 0x01
        case pageTelephony: return usage > 0
        case pageButton: return usage > 0
        default: return false
        }
    }
}

/// One key change from an HID device.
public struct HIDButtonEvent: Sendable, Equatable {
    public var usagePage: Int
    public var usage: Int
    public var pressed: Bool
    public var vendorID: Int?
    public var productID: Int?

    public init(usagePage: Int, usage: Int, pressed: Bool, vendorID: Int? = nil, productID: Int? = nil) {
        self.usagePage = usagePage; self.usage = usage; self.pressed = pressed
        self.vendorID = vendorID; self.productID = productID
    }
}

/// Hold: press starts talking, release sends (real push-to-talk buttons).
/// Toggle: press once to start, again to send (buttons that only send a click, like most media keys).
public enum TalkButtonMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case hold, toggle
    public var id: String { rawValue }
    public var label: String { self == .hold ? "Hold to talk" : "Press to start, press again to send" }
}

public enum TalkButtonAction: Sendable, Equatable {
    case press, release, toggle, ignored
}

/// Turns raw HID events into talk actions, ignoring key repeat and stray releases.
public struct HIDTalkInterpreter: Sendable {
    public var binding: HIDTalkBinding?
    public var mode: TalkButtonMode
    private var down = false

    public init(binding: HIDTalkBinding?, mode: TalkButtonMode = .hold) {
        self.binding = binding
        self.mode = mode
    }

    public var isDown: Bool { down }

    public mutating func handle(_ event: HIDButtonEvent) -> TalkButtonAction {
        guard let binding, binding.matches(event) else { return .ignored }
        if event.pressed {
            guard !down else { return .ignored } // auto-repeat
            down = true
            return mode == .hold ? .press : .toggle
        }
        guard down else { return .ignored }
        down = false
        return mode == .hold ? .release : .ignored
    }

    public mutating func reset() { down = false }
}

/// Media keys that can act as a talk button (headset buttons, Bluetooth remotes, keyboard media keys).
/// They arrive as single clicks, so they always toggle.
public enum MediaTalkKey: String, Codable, Sendable, CaseIterable, Identifiable {
    case playPause, nextTrack, previousTrack
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .playPause: return "Play/Pause"
        case .nextTrack: return "Next track"
        case .previousTrack: return "Previous track"
        }
    }

    /// Stored as a comma-separated list in settings.
    public static func decode(_ raw: String?) -> Set<MediaTalkKey> {
        Set((raw ?? "").split(separator: ",").compactMap { MediaTalkKey(rawValue: String($0)) })
    }

    public static func encode(_ keys: Set<MediaTalkKey>) -> String {
        keys.map(\.rawValue).sorted().joined(separator: ",")
    }
}

/// Readable names for the HID usages people actually bind.
public enum HIDUsageNames {
    public static func name(page: Int, usage: Int) -> String {
        switch page {
        case HIDTalkBinding.pageConsumer:
            switch usage {
            case 0xCD: return "Play/Pause"
            case 0xB0: return "Play"
            case 0xB1: return "Pause"
            case 0xB5: return "Next Track"
            case 0xB6: return "Previous Track"
            case 0xB7: return "Stop"
            case 0xE2: return "Mute"
            case 0xE9: return "Volume Up"
            case 0xEA: return "Volume Down"
            case 0x30: return "Power"
            case 0x40: return "Menu"
            case 0x221: return "Search"
            case 0x223: return "Home"
            case 0x224: return "Back"
            default: return String(format: "Media key 0x%02X", usage)
            }
        case HIDTalkBinding.pageKeyboard:
            switch usage {
            case 0x04...0x1D: return "Key " + String(UnicodeScalar(UInt8(0x41 + usage - 0x04)))
            case 0x1E...0x26: return "Key \(usage - 0x1D)"
            case 0x27: return "Key 0"
            case 0x28: return "Return"
            case 0x29: return "Escape"
            case 0x2C: return "Space"
            case 0x3A...0x45: return "F\(usage - 0x39)"
            case 0x68...0x73: return "F\(usage - 0x68 + 13)"
            case 0x4F: return "Right Arrow"
            case 0x50: return "Left Arrow"
            case 0x51: return "Down Arrow"
            case 0x52: return "Up Arrow"
            case 0x4B: return "Page Up"
            case 0x4E: return "Page Down"
            default: return String(format: "Key 0x%02X", usage)
            }
        case HIDTalkBinding.pageTelephony:
            switch usage {
            case 0x20: return "Hook Switch"
            case 0x21: return "Flash"
            case 0x2F: return "Phone Mute"
            default: return String(format: "Phone button 0x%02X", usage)
            }
        case HIDTalkBinding.pageButton:
            return "Button \(usage)"
        default:
            return String(format: "Usage 0x%X:0x%X", page, usage)
        }
    }
}
