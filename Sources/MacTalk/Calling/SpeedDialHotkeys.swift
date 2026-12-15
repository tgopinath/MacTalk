import Carbon.HIToolbox
import Foundation

/// System-wide speed-dial shortcuts: ⌃1 … ⌃9 call friends 1 … 9 in the speed-dial order,
/// and ⌃0 held down to talk (pressed and released events).
/// Uses Carbon `RegisterEventHotKey`, which works without Accessibility permission and
/// only fires for these exact key combinations.
@MainActor
final class SpeedDialHotkeys {
    var onSlot: ((Int) -> Void)?
    /// Hold-to-talk key: true when pressed, false when released.
    var onTalk: ((Bool) -> Void)?
    private(set) var failedSlots: [Int] = []
    private(set) var talkKeyFailed = false
    private var speedDialRefs: [EventHotKeyRef] = []
    private var talkRef: EventHotKeyRef?
    private static let talkID: UInt32 = 10

    private var handler: EventHandlerRef?
    private static let signature: OSType = 0x4D54_4B31 // "MTK1"
    private static let keyCodes = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                                   kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]

    private static func carbonModifiers(_ modifier: SpeedDialModifier) -> Int {
        switch modifier {
        case .control: controlKey
        case .controlOption: controlKey | optionKey
        case .controlCommand: controlKey | cmdKey
        }
    }

    func register(modifier: SpeedDialModifier) {
        unregisterSpeedDial()
        installHandlerIfNeeded()
        let mods = Self.carbonModifiers(modifier)
        failedSlots = []
        for (index, code) in Self.keyCodes.enumerated() {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: Self.signature, id: UInt32(index + 1))
            let status = RegisterEventHotKey(UInt32(code), UInt32(mods), id, GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref { speedDialRefs.append(ref) } else { failedSlots.append(index + 1) }
        }
    }

    /// {modifier}0, held down to talk.
    func registerTalkKey(modifier: SpeedDialModifier) {
        unregisterTalkKey()
        installHandlerIfNeeded()
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: Self.signature, id: Self.talkID)
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_0), UInt32(Self.carbonModifiers(modifier)), id, GetApplicationEventTarget(), 0, &ref)
        talkKeyFailed = status != noErr
        talkRef = status == noErr ? ref : nil
    }

    func unregister() {
        unregisterSpeedDial()
        unregisterTalkKey()
    }

    func unregisterSpeedDial() {
        speedDialRefs.forEach { UnregisterEventHotKey($0) }
        speedDialRefs.removeAll()
    }

    func unregisterTalkKey() {
        if let talkRef { UnregisterEventHotKey(talkRef) }
        talkRef = nil
        talkKeyFailed = false
    }

    private func installHandlerIfNeeded() {
        guard handler == nil else { return }
        var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let context = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr, id.signature == SpeedDialHotkeys.signature else { return OSStatus(eventNotHandledErr) }
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            let key = Int(id.id)
            let hotkeys = Unmanaged<SpeedDialHotkeys>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                if key == Int(SpeedDialHotkeys.talkID) {
                    hotkeys.onTalk?(pressed)
                } else if pressed {
                    hotkeys.onSlot?(key)
                }
            }
            return noErr
        }, specs.count, &specs, context, &handler)
    }
}
