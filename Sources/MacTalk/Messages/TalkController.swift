import AppKit
import Foundation
import MacTalkCore
import MediaPlayer
import Observation

/// Hold-to-talk, from the on-screen mic button, the global key ({modifier}0) or a headset button.
///
/// - Not in a call: records while held and sends a voice message to the chosen friend or channel
///   on release. Friends who are online hear it straight away (auto-play); others find it waiting.
/// - In a call: holding the key unmutes you for as long as you hold it (classic push-to-talk).
@MainActor @Observable
final class TalkController {
    private(set) var machine = PushToTalk()
    private(set) var target: ThreadID?
    private(set) var isSending = false
    var onChange: (() -> Void)?

    private let messages: MessagesService
    private let calls: CallManager
    private let recorder = VoiceRecorder()
    private var limitTimer: Task<Void, Never>?
    private var heldInCall = false
    private var startRecording: Task<Void, Never>?

    init(messages: MessagesService, calls: CallManager) {
        self.messages = messages
        self.calls = calls
    }

    var isRecording: Bool { machine.isRecording }
    var targetTitle: String? { target.flatMap { messages.thread($0)?.title } }

    private var inCall: Bool {
        guard let phase = calls.session?.phase else { return false }
        return [.connecting, .connected, .reconnecting].contains(phase)
    }

    // MARK: Press / release

    func press(to thread: ThreadID? = nil) {
        if inCall {
            guard !heldInCall else { return }
            heldInCall = true
            calls.holdToTalk(true)
            return
        }
        if let s = calls.session, !s.phase.isTerminal {
            calls.show(toast: "You can't record while a call is ringing.")
            return
        }
        guard let thread = thread ?? messages.talkTarget, messages.thread(thread) != nil else {
            NSSound.beep()
            calls.show(toast: "Choose who to talk to first: open Messages and pick a friend or channel.")
            MenuBarPopover.open()
            return
        }
        guard machine.press() == .start else { return }
        target = thread
        changed()
        startRecording = Task { [weak self] in
            guard await MicrophonePermission.ensure() else {
                self?.machine.cancel()
                self?.calls.show(toast: MacTalkError.microphoneDenied.errorDescription)
                self?.changed()
                return
            }
            guard let self, self.machine.isRecording else { return } // released while macOS asked
            do {
                try self.recorder.start()
                NSSound(named: "Tink")?.play()
            } catch {
                self.machine.cancel()
                self.calls.show(toast: "Couldn't start recording. Check your microphone in Settings › Audio.")
                self.changed()
                return
            }
            self.watchLimit()
        }
    }

    func release() {
        if heldInCall {
            heldInCall = false
            calls.holdToTalk(false)
            return
        }
        finish(machine.release())
    }

    /// Headset play/pause can't be held: first press starts, second sends. Also answers a ringing call.
    func toggle() {
        if let s = calls.session, s.direction == .incoming, s.phase == .ringing {
            Task { await calls.accept() }
            return
        }
        if inCall { calls.toggleMute(); return }
        if machine.isRecording { finish(machine.toggle()) } else { press() }
    }

    func cancel() {
        machine.cancel()
        recorder.cancel()
        limitTimer?.cancel()
        changed()
    }

    private func watchLimit() {
        limitTimer?.cancel()
        limitTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.machine.isRecording else { return }
                let outcome = self.machine.tick()
                if outcome != .ignored { self.finish(outcome); return }
            }
        }
    }

    private func finish(_ outcome: PushToTalk.Outcome) {
        limitTimer?.cancel()
        defer { changed() }
        switch outcome {
        case .send(let duration):
            guard let thread = target else { recorder.cancel(); return }
            Task { [weak self] in
                await self?.startRecording?.value
                guard let self, let file = self.recorder.stop() else {
                    self?.calls.show(toast: "Nothing was recorded. Check your microphone in Settings › Audio.")
                    return
                }
                NSSound(named: "Pop")?.play()
                self.isSending = true
                self.changed()
                defer { self.isSending = false; self.changed() }
                do {
                    try await self.messages.sendVoice(file: file, duration: duration, to: thread)
                } catch {
                    self.calls.show(toast: Backend.map(error).errorDescription)
                    MenuBarPopover.open()
                }
            }
        case .tooShort:
            Task { [weak self] in
                await self?.startRecording?.value
                self?.recorder.cancel()
                self?.calls.show(toast: "Keep holding while you talk, then let go to send.")
            }
        case .start, .ignored:
            break
        }
    }

    private func changed() { onChange?() }
}

/// Headset, Bluetooth-remote and keyboard media keys as a talk button. Opt-in, because while it's on
/// MacTalk takes those keys from music apps. Which keys talk is chosen in Settings (play/pause by default;
/// many Bluetooth PTT buttons and selfie remotes send next/previous track instead).
@MainActor
final class MediaKeyTalk {
    var onToggle: (() -> Void)?
    private var targets: [(MPRemoteCommand, Any)] = []

    var isEnabled: Bool { !targets.isEmpty }

    func setEnabled(_ enabled: Bool, keys: Set<MediaTalkKey> = [.playPause]) {
        disable()
        if enabled, !keys.isEmpty { enable(keys) }
    }

    private func enable(_ keys: Set<MediaTalkKey>) {
        let center = MPRemoteCommandCenter.shared()
        let handler: @Sendable (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus = { [weak self] _ in
            Task { @MainActor in self?.onToggle?() }
            return .success
        }
        var commands: [MPRemoteCommand] = []
        if keys.contains(.playPause) { commands += [center.togglePlayPauseCommand, center.playCommand, center.pauseCommand] }
        if keys.contains(.nextTrack) { commands.append(center.nextTrackCommand) }
        if keys.contains(.previousTrack) { commands.append(center.previousTrackCommand) }
        for command in commands {
            command.isEnabled = true
            targets.append((command, command.addTarget(handler: handler)))
        }
        let info = MPNowPlayingInfoCenter.default()
        info.nowPlayingInfo = [MPMediaItemPropertyTitle: "MacTalk", MPMediaItemPropertyArtist: "Press to talk"]
        info.playbackState = .paused
    }

    private func disable() {
        guard !targets.isEmpty else { return }
        for (command, target) in targets { command.removeTarget(target) }
        targets.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }
}
