import AppKit
import MacTalkCore
import Observation
import SwiftUI

/// Composition root: creates every service once and wires their events together.
@MainActor @Observable
final class AppModel {
    let configuration: AppConfiguration
    let settings = SettingsStore()
    let network = NetworkMonitor()
    let notifications = NotificationService()
    let windows = WindowManager()
    let updater = AppUpdater()

    let backend: Backend?
    let auth: AuthService?
    let friends: FriendsService?
    let calls: CallManager?
    let messages: MessagesService?
    let talk: TalkController?
    private let hub: RealtimeHub?
    private let presence: PresenceService?
    private let hotkeys = SpeedDialHotkeys()
    private let mediaKeys = MediaKeyTalk()
    let hardwareButtons = HardwareTalkButtons()

    private(set) var speedDial = SpeedDial()
    private(set) var ringFrame = 0
    private(set) var hotkeyConflicts: [Int] = []
    private var ringAnimation: Task<Void, Never>?
    private var started = false
    private var knownIncomingRequestIDs: Set<String>?

    init(bundle: Bundle = .main, configuration override: AppConfiguration? = nil) {
        configuration = override ?? AppConfiguration(infoDictionary: bundle.infoDictionary ?? [:])
        backend = Backend(configuration: configuration)
        if let backend {
            let hub = RealtimeHub(backend: backend)
            let friends = FriendsService(backend: backend)
            self.hub = hub
            self.friends = friends
            auth = AuthService(backend: backend)
            presence = PresenceService(backend: backend, hub: hub)
            let calls = CallManager(backend: backend, settings: settings, notifications: notifications, friends: friends)
            let messages = MessagesService(backend: backend, friends: friends)
            self.calls = calls
            self.messages = messages
            talk = TalkController(messages: messages, calls: calls)
        } else {
            hub = nil; friends = nil; auth = nil; presence = nil; calls = nil; messages = nil; talk = nil
        }
        wire()
    }

    // MARK: Wiring

    private func wire() {
        notifications.configure()
        settings.applyAppearance()

        notifications.onAction = { [weak self] action in self?.handle(action) }
        network.onChange = { [weak self] online in
            guard let self else { return }
            self.calls?.networkChanged(isOnline: online)
            if online { self.presence?.recover() }
        }

        guard let auth, let hub, let presence, let calls, let friends, let messages, let talk else { return }

        auth.onStateChange = { [weak self] state in self?.authChanged(state) }

        hub.onUserNode = { [weak friends, weak messages] node in
            friends?.apply(userNode: node)
            messages?.apply(userNode: node)
        }
        hub.onInbox = { [weak self] node in
            self?.friends?.apply(inboxNode: node)
            self?.announceNewRequests()
        }
        hub.onRings = { [weak calls] rings in calls?.handleRings(rings) }
        presence.onRings = { [weak calls] rings in calls?.handleRings(rings) }
        presence.onUserNode = { [weak friends, weak messages] node in
            friends?.apply(userNode: node)
            messages?.apply(userNode: node)
        }
        presence.onBeat = { [weak friends] in await friends?.refreshPresence() }
        presence.activeCallID = { [weak calls] in calls?.activeCallID }
        calls.myIdentity = { [weak auth] in (auth?.profile?.name ?? "", auth?.profile?.avatarURL) }

        calls.onChange = { [weak self] in self?.callChanged() }
        updater.isBusy = { [weak calls] in calls?.activeCallID != nil }

        hotkeys.onSlot = { [weak self] slot in self?.speedDial(slot: slot) }

        messages.myName = { [weak auth] in auth?.profile?.name ?? "" }
        messages.isWindowVisible = { [weak windows] in windows?.isVisible(.messages) ?? false }
        messages.onIncoming = { [weak self] thread, message in self?.incoming(message, in: thread) }
        talk.onChange = { [weak self] in self?.talkChanged() }
        hotkeys.onTalk = { [weak talk] pressed in pressed ? talk?.press() : talk?.release() }
        mediaKeys.onToggle = { [weak talk] in talk?.toggle() }
        hardwareButtons.onAction = { [weak talk] action in
            switch action {
            case .press: talk?.press()
            case .release: talk?.release()
            case .toggle: talk?.toggle()
            case .ignored: break
            }
        }
    }

    /// Called once the menu bar item exists.
    func launch() {
        guard !started else { return }
        started = true
        if backend == nil { return }
        if settings.openAtStartup { MenuBarPopover.open() }
    }

    private func authChanged(_ state: AuthService.State) {
        switch state {
        case .signedIn(let profile):
            windows.close(.onboarding)
            Task { await startSession(for: profile) }
        case .signedOut, .needsProfile:
            if case .signedOut = state { Task { await stopSession() } }
            windows.showOnboarding(model: self)
        case .loading:
            break
        }
    }

    private var sessionUser: UserID?

    private func startSession(for profile: UserProfile) async {
        guard sessionUser != profile.id, let hub, let presence, let friends else { return }
        sessionUser = profile.id
        speedDial = settings.speedDial(for: profile.id)
        friends.setLoading()
        if !settings.autoGoOnline, profile.manualStatus == .online {
            try? await presence.setStatus(.dnd)
            auth?.setLocalStatus(.dnd)
        }
        messages?.start(userID: profile.id)
        hub.start(userID: profile.id)
        presence.start()
        applyHotkeys()
        applyHeadsetTalk()
        applyTalkButton()
        if notifications.authorization == .notDetermined { await notifications.requestAuthorization() }
    }

    private func stopSession() async {
        guard sessionUser != nil else { return }
        sessionUser = nil
        presence?.stop()
        hub?.stop()
        friends?.reset()
        talk?.cancel()
        messages?.reset()
        hotkeys.unregister()
        mediaKeys.setEnabled(false)
        hardwareButtons.stop()
        windows.close(.messages)
    }

    // MARK: Calls

    private func callChanged() {
        guard let calls else { return }
        let session = calls.session
        let ringing = session?.direction == .incoming && (session?.phase == .ringing || (session?.micDenied ?? false) && session?.phase == .ringing)
        let useWindow = settings.alertStyle != .systemNotification || !settings.notificationsEnabled
            || notifications.authorization != .authorized

        if ringing, useWindow {
            windows.showIncomingCall(model: self)
        } else {
            windows.close(.incomingCall)
        }

        if let session, !(session.direction == .incoming && session.phase == .ringing) {
            windows.showActiveCall(model: self)
        } else if session == nil {
            windows.close(.activeCall)
        }

        if ringing { startRingAnimation() } else { ringAnimation?.cancel(); ringAnimation = nil }
    }

    private func startRingAnimation() {
        guard ringAnimation == nil else { return }
        ringAnimation = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(450))
                self?.ringFrame += 1
            }
        }
    }

    var menuBarState: MenuBarState {
        if let s = calls?.session, !s.phase.isTerminal {
            if s.direction == .incoming, s.phase == .ringing { return .ringing(frame: ringFrame) }
            return .inCall
        }
        guard case .signedIn(let profile) = auth?.state, network.isOnline else { return .offline }
        return profile.manualStatus == .online ? .online : .busy
    }

    // MARK: Friends & speed dial

    var orderedFriends: [Friend] { speedDial.ordered(friends?.friends ?? []) }

    func slot(for friend: Friend) -> Int? {
        settings.speedDialEnabled ? speedDial.slot(for: friend.id, in: friends?.friends ?? []) : nil
    }

    func moveFriends(from source: IndexSet, to destination: Int) {
        guard let uid = auth?.userID else { return }
        speedDial.move(in: friends?.friends ?? [], from: source, to: destination)
        settings.save(speedDial, for: uid)
    }

    func applyHotkeys() {
        if settings.speedDialEnabled, sessionUser != nil {
            hotkeys.register(modifier: settings.speedDialModifier)
            hotkeyConflicts = hotkeys.failedSlots
        } else {
            hotkeys.unregisterSpeedDial()
            hotkeyConflicts = []
        }
        if settings.talkKeyEnabled, sessionUser != nil {
            hotkeys.registerTalkKey(modifier: settings.speedDialModifier)
        } else {
            hotkeys.unregisterTalkKey()
        }
        talkKeyConflict = hotkeys.talkKeyFailed
    }

    private(set) var talkKeyConflict = false
    var talkKeyLabel: String { "\(settings.speedDialModifier.symbol)0" }

    func applyHeadsetTalk() {
        mediaKeys.setEnabled(settings.headsetTalk && sessionUser != nil, keys: settings.mediaTalkKeys)
    }

    /// Starts or stops listening for the learned Bluetooth/USB talk button.
    func applyTalkButton() {
        hardwareButtons.configure(binding: sessionUser == nil ? nil : settings.talkButton, mode: settings.talkButtonMode)
    }

    // MARK: SOS

    var sosContacts: [UserID] {
        get { sessionUser.map { settings.sosContacts(for: $0) } ?? [] }
        set { if let sessionUser { settings.setSOSContacts(newValue, for: sessionUser) } }
    }

    /// Asks first, then sends. An SOS should never go out by accident.
    func confirmSOS() {
        guard !sosContacts.isEmpty else {
            windows.showSettings(model: self, tab: .sos)
            return
        }
        let names = sosContacts.compactMap { friends?.friend(id: $0)?.name }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Send SOS?"
        alert.informativeText = "Your exact location and \"\(SOS.note(settings.sosNote))\" go to \(names.joined(separator: ", ")). MacTalk doesn't contact emergency services."
        alert.addButton(withTitle: "Send SOS")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do {
                let sent = try await sendSOS()
                calls?.show(toast: "SOS sent to \(sent) \(sent == 1 ? "person" : "people").")
            } catch {
                calls?.show(toast: (error as? MacTalkError)?.errorDescription ?? Backend.map(error).errorDescription)
            }
            MenuBarPopover.open()
        }
    }

    /// Sends an SOS with your current location to every chosen contact. Returns how many got it.
    func sendSOS() async throws -> Int {
        guard let messages, let friends else { throw MacTalkError.notAuthenticated }
        let recipients = SOS.recipients(chosen: sosContacts, friends: Set(friends.friends.map(\.id)),
                                        blocked: Set(friends.blocked.map(\.id)))
        guard !recipients.isEmpty else {
            throw MacTalkError.server("Choose who gets your SOS first, in Settings › SOS.")
        }
        let location = try await LocationFetcher(accuracy: .best).current()
        return try await messages.sendSOS(note: SOS.note(settings.sosNote), latitude: location.coordinate.latitude,
                                          longitude: location.coordinate.longitude, to: recipients)
    }

    /// ⌃N: call friend N. Pressing it again while talking to / ringing that friend hangs up;
    /// pressing it while that friend is calling you answers.
    private func speedDial(slot: Int) {
        guard let calls, let friends, let friend = speedDial.friend(forSlot: slot, in: friends.friends) else {
            NSSound.beep()
            return
        }
        if let s = calls.session, !s.phase.isTerminal, s.peer.id == friend.id {
            Task { s.direction == .incoming && s.phase == .ringing ? await calls.accept() : await calls.endCall() }
            return
        }
        // Can't be called right now: aim the talk key at them so you can leave a voice message.
        let presence = friend.effectivePresence()
        if !presence.isCallable, calls.session == nil, let thread = messages?.directThread(with: friend) {
            messages?.talkTarget = thread
            calls.show(toast: settings.talkKeyEnabled
                       ? "\(friend.name) is \(presence.label.lowercased()). Hold \(talkKeyLabel) to leave a voice message."
                       : "\(friend.name) is \(presence.label.lowercased()). Open Messages to leave a voice message.")
            MenuBarPopover.open()
            return
        }
        Task { await calls.call(friend) }
        if calls.toast != nil { MenuBarPopover.open() }
    }

    func setStatus(_ status: ManualStatus) {
        auth?.setLocalStatus(status)
        Task {
            do { try await presence?.setStatus(status) } catch { calls?.show(toast: Backend.map(error).errorDescription) }
        }
    }

    // MARK: Messages & hold-to-talk

    func openMessages(_ thread: ThreadID? = nil) {
        if let thread { messages?.selected = thread }
        windows.showMessages(model: self)
    }

    func openMessages(with friend: Friend) {
        openMessages(messages?.directThread(with: friend))
    }

    private func incoming(_ message: ChatMessage, in thread: ThreadID) {
        guard let messages else { return }
        if message.kind == .sos {
            // Always shown, even on Do Not Disturb or with message notifications off.
            let sender = message.fromName?.nonEmpty ?? friends?.friend(id: message.from)?.name ?? "A friend"
            notifications.showSOS(threadID: thread, messageID: message.id, from: sender, body: message.text ?? SOS.defaultNote)
            NSSound(named: "Sosumi")?.play()
            openMessages(thread)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let status = auth?.profile?.manualStatus
        if message.kind == .voice, settings.autoPlayVoice, status == .online, calls?.activeCallID == nil,
           !(talk?.isRecording ?? false) {
            Task { await messages.autoPlay(message, in: thread) }
        }
        if message.kind == .voice, settings.autoTranscribe, Transcriber.availability == .ready {
            Task { await messages.transcribe(message, in: thread) }
        }
        let viewing = messages.isWindowOpen && messages.selected == thread && NSApp.isActive
        guard settings.messageNotifications, !viewing, status != .dnd else { return }
        let sender = message.fromName?.nonEmpty ?? friends?.friend(id: message.from)?.name ?? "A friend"
        let title = ChatThread.isChannel(thread) ? "\(sender) in \(messages.thread(thread)?.title ?? "a channel")" : sender
        notifications.showMessage(threadID: thread, messageID: message.id, title: title, body: message.preview, preview: settings.preview)
    }

    private func talkChanged() {
        guard let talk else { return }
        if talk.isRecording || talk.isSending { windows.showTalkHUD(model: self) } else { windows.close(.talkHUD) }
    }

    private func announceNewRequests() {
        guard let friends else { return }
        // The first snapshot after launch is not "new".
        if let known = knownIncomingRequestIDs {
            for request in friends.incomingRequests where !known.contains(request.id) {
                if settings.notificationsEnabled { notifications.showFriendRequest(request) }
            }
        }
        knownIncomingRequestIDs = Set(friends.incomingRequests.map(\.id))
    }

    // MARK: Notification actions

    private func handle(_ action: NotificationService.Action) {
        guard let calls, let friends else { return }
        switch action {
        case .accept(let id) where calls.session?.callID == id: Task { await calls.accept() }
        case .decline(let id) where calls.session?.callID == id: Task { await calls.decline() }
        case .callBack(let peerID):
            if let friend = friends.friend(id: peerID) { Task { await calls.call(friend) } }
        case .acceptFriend(let requestID):
            if let request = friends.requests.first(where: { $0.id == requestID }) {
                Task { try? await friends.respond(request, accept: true) }
            }
        case .openThread(let thread):
            openMessages(thread)
        default:
            MenuBarPopover.open()
        }
    }

    // MARK: Lifecycle

    func prepareForTermination() async {
        await calls?.endForTermination()
        await presence?.goOffline()
    }

    func signOut() async {
        await calls?.endForTermination()
        await auth?.signOut()
    }
}
