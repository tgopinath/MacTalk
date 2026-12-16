import MacTalkCore
import SwiftUI
import UserNotifications

struct SettingsView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case general = "General", notifications = "Notifications", audio = "Audio"
        case shortcuts = "Speed Dial", talk = "Hold to Talk", sos = "SOS", privacy = "Privacy", appearance = "Appearance"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .general: "gearshape"
            case .notifications: "bell.badge"
            case .audio: "waveform"
            case .shortcuts: "keyboard"
            case .talk: "mic"
            case .sos: "exclamationmark.triangle"
            case .privacy: "hand.raised"
            case .appearance: "paintbrush"
            }
        }
    }

    @State var initialTab: Tab

    var body: some View {
        NavigationSplitView {
            List(Tab.allCases, selection: Binding(get: { initialTab }, set: { if let t = $0 { initialTab = t } })) { tab in
                Label(tab.rawValue, systemImage: tab.icon).tag(tab)
            }
            .navigationSplitViewColumnWidth(160)
        } detail: {
            Group {
                switch initialTab {
                case .general: GeneralSettings()
                case .notifications: NotificationSettings()
                case .audio: AudioSettings()
                case .shortcuts: SpeedDialSettings()
                case .talk: TalkSettings()
                case .sos: SOSSettings()
                case .privacy: PrivacySettings()
                case .appearance: AppearanceSettings()
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 560, height: 480)
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Toggle("Launch at login", isOn: Binding(get: { settings.launchAtLogin }, set: { settings.setLaunchAtLogin($0) }))
                if let error = settings.launchAtLoginError { Text(error).font(.caption).foregroundStyle(.orange) }
                Toggle("Go online automatically when MacTalk starts", isOn: $settings.autoGoOnline)
                Toggle("Open MacTalk at startup", isOn: $settings.openAtStartup)
                Toggle("Show menu bar icon", isOn: $settings.showMenuBarIcon)
                if !settings.showMenuBarIcon {
                    Text("The icon is hidden. Open MacTalk from Applications to bring this window back.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                LabeledContent("Version", value: model.updater.currentVersion)
                Toggle("Install updates automatically", isOn: Binding(get: { model.updater.automaticallyInstalls },
                                                                       set: { model.updater.automaticallyInstalls = $0 }))
                    .disabled(!model.updater.isAvailable)
                HStack {
                    if let pending = model.updater.pendingVersion {
                        Text("Version \(pending) is ready. It installs as soon as you're not in a call.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Check for Updates…") { model.updater.checkForUpdates() }
                        .disabled(!model.updater.canCheck)
                }
            } header: { Text("Updates") } footer: {
                Text("MacTalk checks every hour and updates itself in the background. It never restarts during a call.")
            }
            Section {
                LabeledContent("Closing windows", value: "MacTalk keeps running in the menu bar")
                LabeledContent("Quit", value: "Ends calls, goes offline, stops receiving calls")
            } header: { Text("Background") } footer: {
                Text("MacTalk receives calls only while it's running. When it's quit or the Mac is asleep, friends see you as offline.")
            }
        }
    }
}

private struct NotificationSettings: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var settings = model.settings
        Form {
            if model.notifications.isDenied {
                Section {
                    Banner(kind: .warning, text: "Notifications are off for MacTalk in System Settings. Calls still ring with the MacTalk alert.",
                           actionTitle: "Open Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            } else if model.notifications.authorization == .notDetermined {
                Section { Button("Allow Notifications…") { Task { await model.notifications.requestAuthorization() } } }
            }
            Section("Incoming calls") {
                Toggle("Incoming call notifications", isOn: $settings.notificationsEnabled)
                Picker("Alert style", selection: $settings.alertStyle) {
                    ForEach(IncomingAlertStyle.allCases) { Text($0.label).tag($0) }
                }
                .disabled(!settings.notificationsEnabled)
                Picker("Preview", selection: $settings.preview) {
                    ForEach(NotificationPreview.allCases) { Text($0.label).tag($0) }
                }
            }
            Section("Messages") {
                Toggle("Message notifications", isOn: $settings.messageNotifications)
                Text("Not shown while you're on Do Not Disturb, or while the conversation is open.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Ringtone") {
                Toggle("Play ringtone", isOn: $settings.ringtoneEnabled)
                HStack {
                    Picker("Sound", selection: $settings.ringtoneName) {
                        ForEach(Ringtone.available, id: \.self) { Text($0).tag($0) }
                    }
                    Button { Ringtone().preview(name: settings.ringtoneName, volume: settings.ringtoneVolume) } label: {
                        Image(systemName: "play.circle")
                    }
                    .buttonStyle(.borderless).help("Preview")
                }
                .disabled(!settings.ringtoneEnabled)
                LabeledContent("Volume") {
                    Slider(value: $settings.ringtoneVolume, in: 0...1)
                }
                .disabled(!settings.ringtoneEnabled)
            }
        }
        .task { await model.notifications.refreshAuthorization() }
    }
}

private struct AudioSettings: View {
    @Environment(AppModel.self) private var model
    @State private var meter = InputLevelMeter()
    @State private var inputs: [AudioDevice] = []
    @State private var outputs: [AudioDevice] = []
    @State private var micState = MicrophonePermission.state

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Picker("Microphone", selection: $settings.inputDeviceUID) {
                    Text("System default").tag(String?.none)
                    ForEach(inputs) { Text($0.name).tag(Optional($0.uid)) }
                }
                Picker("Speaker", selection: $settings.outputDeviceUID) {
                    Text("System default").tag(String?.none)
                    ForEach(outputs) { Text($0.name).tag(Optional($0.uid)) }
                }
            } footer: {
                Text("During a call MacTalk switches to these devices and restores your previous ones afterwards.")
            }
            Section("Levels") {
                LabeledContent("Microphone input") {
                    HStack {
                        LevelMeter(level: meter.level).frame(height: 8)
                        Button(meter.isRunning ? "Stop" : "Test") {
                            if meter.isRunning { meter.stop() } else {
                                Task { if await MicrophonePermission.ensure() { meter.start() }; micState = MicrophonePermission.state }
                            }
                        }
                        .disabled(micState == .denied)
                    }
                }
                LabeledContent("Call volume") { Slider(value: $settings.outputVolume, in: 0...1) }
            }
            if micState == .denied {
                Section {
                    Banner(kind: .error, text: MacTalkError.microphoneDenied.errorDescription ?? "",
                           actionTitle: "Open Settings") { MicrophonePermission.openSystemSettings() }
                }
            }
        }
        .onAppear {
            inputs = AudioDevices.list(.input)
            outputs = AudioDevices.list(.output)
            micState = MicrophonePermission.state
        }
        .onDisappear { meter.stop() }
    }
}

private struct LevelMeter: View {
    let level: Float
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(level > 0.85 ? Color.red : Color.green)
                    .frame(width: geo.size.width * CGFloat(level))
                    .animation(.linear(duration: 0.08), value: level)
            }
        }
    }
}

private struct SpeedDialSettings: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Toggle("Speed-dial shortcuts", isOn: $settings.speedDialEnabled)
                    .onChange(of: settings.speedDialEnabled) { _, _ in model.applyHotkeys() }
                Picker("Shortcut", selection: $settings.speedDialModifier) {
                    ForEach(SpeedDialModifier.allCases) { Text("\($0.symbol)1 … \($0.symbol)9").tag($0) }
                }
                .onChange(of: settings.speedDialModifier) { _, _ in model.applyHotkeys() }
                .help("Also sets the hold-to-talk key (\(settings.speedDialModifier.symbol)0)")
                .disabled(!settings.speedDialEnabled)
                if !model.hotkeyConflicts.isEmpty {
                    Text("Another app already uses \(model.hotkeyConflicts.map { "\(settings.speedDialModifier.symbol)\($0)" }.joined(separator: ", ")). Pick a different shortcut.")
                        .font(.caption).foregroundStyle(.orange)
                }
            } footer: {
                Text("Works anywhere, even when the popover is closed. Press the same shortcut again to hang up, or to answer when that friend is calling you. If ⌃1–⌃9 switch Desktops on your Mac, turn that off in System Settings › Keyboard › Keyboard Shortcuts › Mission Control, or choose another shortcut here.")
            }
            Section("Order") {
                let friends = Array(model.orderedFriends.prefix(9))
                if friends.isEmpty {
                    Text("Add friends to fill your speed dial.").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(friends.enumerated()), id: \.element.id) { index, friend in
                        HStack {
                            Text("\(settings.speedDialModifier.symbol)\(index + 1)").monospacedDigit()
                                .foregroundStyle(.secondary).frame(width: 36, alignment: .leading)
                            AvatarView(name: friend.name, avatarURL: friend.avatarURL, size: 22)
                            Text(friend.name)
                        }
                    }
                }
                Button("Reorder in Manage Friends…") { model.windows.showManageFriends(model: model) }
            }
        }
    }
}

/// Learn a Bluetooth/USB push-to-talk button (or pedal, clicker, spare key) by pressing it.
private struct TalkButtonSection: View {
    @Environment(AppModel.self) private var model
    @State private var learning = false
    @State private var access = HardwareTalkButtons.access

    var body: some View {
        @Bindable var settings = model.settings
        Section {
            LabeledContent("Talk button") {
                HStack {
                    Text(learning ? "Press your button now…" : settings.talkButton?.label ?? "None")
                        .foregroundStyle(learning ? Color.accentColor : .secondary)
                    if learning {
                        Button("Cancel") { learning = false; model.hardwareButtons.stopLearning() }
                    } else {
                        Button(settings.talkButton == nil ? "Learn Button…" : "Change…") { learn() }
                        if settings.talkButton != nil {
                            Button("Remove") { settings.talkButton = nil; model.applyTalkButton() }
                        }
                    }
                }
            }
            if settings.talkButton != nil {
                Picker("When pressed", selection: $settings.talkButtonMode) {
                    ForEach(TalkButtonMode.allCases) { Text($0.label).tag($0) }
                }
                .onChange(of: settings.talkButtonMode) { _, _ in model.applyTalkButton() }
            }
            if access == .denied {
                Banner(kind: .warning, text: "MacTalk needs Input Monitoring to hear your talk button.", actionTitle: "Open Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        } header: {
            Text("Bluetooth or USB talk button")
        } footer: {
            Text("Pair your push-to-talk button, foot pedal or clicker with this Mac, click Learn Button and press it. Hold to talk sends when you let go; buttons that only click can use press-to-start instead. Only that one button on that one device is used; MacTalk ignores every other key. The button's normal action (for example volume) still happens too.")
        }
        .onAppear { access = HardwareTalkButtons.access }
    }

    private func learn() {
        HardwareTalkButtons.requestAccess()
        access = HardwareTalkButtons.access
        guard access != .denied else { return }
        learning = true
        model.hardwareButtons.onLearned = { binding in
            learning = false
            model.settings.talkButton = binding
            model.hardwareButtons.stopLearning()
            model.applyTalkButton()
        }
        model.hardwareButtons.startLearning()
    }
}

/// Who gets your SOS, and what it says.
private struct SOSSettings: View {
    @Environment(AppModel.self) private var model
    @State private var chosen: Set<UserID> = []

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                if model.orderedFriends.isEmpty {
                    Text("Add friends first. An SOS goes to friends you choose here.").foregroundStyle(.secondary)
                }
                ForEach(model.orderedFriends) { friend in
                    Toggle(isOn: Binding(get: { chosen.contains(friend.id) }, set: { on in
                        if on { chosen.insert(friend.id) } else { chosen.remove(friend.id) }
                        model.sosContacts = model.orderedFriends.map(\.id).filter { chosen.contains($0) }
                    })) {
                        HStack(spacing: 8) {
                            AvatarView(name: friend.name, avatarURL: friend.avatarURL, size: 22)
                            Text(friend.name)
                        }
                    }
                    .disabled(!chosen.contains(friend.id) && chosen.count >= SOS.maxContacts)
                }
            } header: {
                Text("Send my SOS to")
            } footer: {
                Text("Up to \(SOS.maxContacts) friends. They get a message with your exact location that shows even when they're on Do Not Disturb in MacTalk.")
            }
            Section("Message") {
                TextField("Note", text: $settings.sosNote, prompt: Text(SOS.defaultNote), axis: .vertical).lineLimit(2...4)
            }
            Section {
                Text("Send an SOS from the MacTalk menu: click your status, then Send SOS…. MacTalk isn't an emergency service and doesn't contact the police, ambulance or fire services. In an emergency, call your local emergency number.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .onAppear { chosen = Set(model.sosContacts) }
    }
}

private struct TalkSettings: View {
    @Environment(AppModel.self) private var model
    @State private var speech = Transcriber.availability

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Toggle("Hold \(model.talkKeyLabel) to talk", isOn: $settings.talkKeyEnabled)
                    .onChange(of: settings.talkKeyEnabled) { _, _ in model.applyHotkeys() }
                if model.talkKeyConflict {
                    Text("Another app already uses \(model.talkKeyLabel). Pick a different modifier in Speed Dial.")
                        .font(.caption).foregroundStyle(.orange)
                }
                LabeledContent("Talks to", value: model.messages?.talkTarget.flatMap { model.messages?.thread($0)?.title }
                               ?? "Nobody yet. Open a conversation in Messages.")
            } footer: {
                Text("Hold the key anywhere, talk, then let go to send a voice message to the friend or channel you opened last. In a call, holding it unmutes you until you let go.")
            }
            Section {
                Toggle("Headset and media keys talk", isOn: $settings.headsetTalk)
                    .onChange(of: settings.headsetTalk) { _, _ in model.applyHeadsetTalk() }
                if settings.headsetTalk {
                    ForEach(MediaTalkKey.allCases) { key in
                        Toggle(key.label, isOn: Binding(get: { settings.mediaTalkKeys.contains(key) }, set: { on in
                            if on { settings.mediaTalkKeys.insert(key) } else { settings.mediaTalkKeys.remove(key) }
                            model.applyHeadsetTalk()
                        }))
                        .padding(.leading, 16)
                    }
                }
            } footer: {
                Text("Works with headset buttons, Bluetooth remotes and your keyboard's media keys. Press once to start talking and again to send. It also answers a ringing call and mutes or unmutes during a call. While this is on, music apps don't get these keys.")
            }
            TalkButtonSection()
            Section("Incoming voice messages") {
                Toggle("Play as they arrive", isOn: $settings.autoPlayVoice)
                Text("Only while you're Online and not in a call.").font(.caption).foregroundStyle(.secondary)
                Toggle("Turn into text on this Mac", isOn: $settings.autoTranscribe)
                    .onChange(of: settings.autoTranscribe) { _, on in
                        if on { Task { _ = await Transcriber.requestAccess(); speech = Transcriber.availability } }
                    }
                switch speech {
                case .denied:
                    Banner(kind: .warning, text: "Speech Recognition is off for MacTalk.", actionTitle: "Open Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                case .unsupported:
                    Text("Voice-to-text isn't available for your language on this Mac.").font(.caption).foregroundStyle(.orange)
                default:
                    Text("Uses Apple's on-device speech recognition. The audio isn't sent anywhere for this.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { speech = Transcriber.availability }
    }
}

private struct PrivacySettings: View {
    @Environment(AppModel.self) private var model
    @State private var editingName = ""
    @State private var avatar: AvatarChoice = .existing(nil)
    @State private var saving = false
    @State private var message: String?

    var body: some View {
        Form {
            if let profile = model.auth?.profile {
                Section("Profile") {
                    HStack(spacing: 14) {
                        AvatarPreview(choice: avatar, name: profile.name, size: 52)
                        TextField("Display name", text: $editingName)
                    }
                    AvatarPicker(choice: $avatar, googlePhoto: model.auth?.googlePhotoURL)
                    HStack {
                        if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        Button("Save Profile") {
                            saving = true
                            Task {
                                defer { saving = false }
                                do { try await model.auth?.updateProfile(displayName: editingName, avatar: avatar); message = "Saved" }
                                catch { message = (error as? MacTalkError)?.errorDescription ?? error.localizedDescription }
                            }
                        }
                        .disabled(saving || editingName.nonEmpty == nil)
                    }
                }
                .onAppear {
                    editingName = profile.displayName ?? ""
                    avatar = .existing(profile.avatarURL)
                }
                Section("Account security") {
                    LabeledContent("Email", value: profile.email)
                    LabeledContent("Sign-in", value: "Google · session stored in Keychain")
                    Button("Sign Out") { Task { await model.signOut() } }
                }
            }
            Section("Blocked people") {
                let blocked = model.friends?.blocked ?? []
                if blocked.isEmpty { Text("Nobody is blocked.").foregroundStyle(.secondary) }
                ForEach(blocked) { user in
                    HStack {
                        AvatarView(name: user.name, avatarURL: user.avatarURL, size: 22)
                        Text(user.name)
                        Spacer()
                        Button("Unblock") { Task { try? await model.friends?.unblock(user.id) } }
                    }
                }
            }
            Section("Microphone") {
                LabeledContent("Access", value: micLabel)
                Button("Manage in System Settings…") { MicrophonePermission.openSystemSettings() }
                Text("MacTalk only uses the microphone after you start or accept a call, or while you hold to talk. It's never on while a call is ringing.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Messages") {
                LabeledContent("Who can read them", value: "Only the people in the conversation")
                LabeledContent("Kept for", value: "30 days, then removed by the sender's app")
                LabeledContent("Voice-to-text", value: "On this Mac only")
            }
        }
    }

    private var micLabel: String {
        switch MicrophonePermission.state {
        case .granted: "Allowed"
        case .denied: "Not allowed"
        case .notDetermined: "Not asked yet"
        }
    }
}

private struct AppearanceSettings: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Picker("Appearance", selection: $settings.appearance) {
                Text("Follow system").tag(AppearanceMode.system)
                Text("Light").tag(AppearanceMode.light)
                Text("Dark").tag(AppearanceMode.dark)
            }
            .pickerStyle(.inline)
        }
    }
}
