import AppKit
import MacTalkCore
import SwiftUI
import UniformTypeIdentifiers

/// Messages window: channels and friends on the left, the conversation on the right.
struct MessagesView: View {
    @Environment(AppModel.self) private var model
    @State private var creatingChannel = false
    @State private var browsing = false

    var body: some View {
        let messages = model.messages
        let threads = messages?.threads(friends: model.orderedFriends) ?? []
        NavigationSplitView {
            List(selection: Binding(get: { messages?.selected }, set: { messages?.selected = $0 })) {
                Section {
                    ForEach(threads.filter(\.isChannel)) { ThreadRow(thread: $0).tag($0.id) }
                    Button { creatingChannel = true } label: { Label("New Channel…", systemImage: "plus") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                    Button { browsing = true } label: { Label("Find Public Channels…", systemImage: "magnifyingglass") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                } header: { Text("Channels") }
                Section("Friends") {
                    ForEach(threads.filter { !$0.isChannel }) { ThreadRow(thread: $0).tag($0.id) }
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
        } detail: {
            if let id = messages?.selected, let thread = messages?.thread(id) {
                ConversationView(thread: thread).id(id)
            } else {
                ContentUnavailableView("Pick a conversation", systemImage: "bubble.left.and.bubble.right",
                                       description: Text("Send a message, a voice note, a photo or your location. Friends who are offline get it next time they open MacTalk."))
            }
        }
        .frame(minWidth: 620, minHeight: 440)
        .sheet(isPresented: $creatingChannel) { NewChannelSheet() }
        .sheet(isPresented: $browsing) { ChannelDirectorySheet() }
        .onDisappear { messages?.player.stop() }
    }
}

private struct ThreadRow: View {
    @Environment(AppModel.self) private var model
    let thread: MessagesService.Thread

    var body: some View {
        HStack(spacing: 8) {
            if thread.isChannel {
                Image(systemName: "number").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: 24, height: 24).background(Circle().fill(Color.primary.opacity(0.07)))
            } else {
                let presence = thread.peerID.flatMap { model.friends?.friend(id: $0)?.effectivePresence() }
                AvatarView(name: thread.title, avatarURL: thread.avatarURL, size: 24, presence: presence)
            }
            Text(thread.title).lineLimit(1)
            Spacer(minLength: 0)
            if model.messages?.hasUnread(thread.id) == true {
                Circle().fill(Color.accentColor).frame(width: 8, height: 8).accessibilityLabel("Unread")
            }
        }
    }
}

// MARK: - Conversation

struct ConversationView: View {
    @Environment(AppModel.self) private var model
    let thread: MessagesService.Thread
    @State private var draft = ""
    @State private var error: String?
    @State private var busy = false
    @State private var addingPeople = false
    @State private var confirmLeave = false

    var body: some View {
        let messages = model.messages
        let list = messages?.messages[thread.id] ?? []
        VStack(spacing: 0) {
            header
            Divider()
            if let error { Banner(kind: .error, text: error).padding(.horizontal, 12).padding(.top, 8) }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if list.isEmpty {
                            Text(messages?.loading.contains(thread.id) == true ? "Loading…" : emptyText)
                                .font(.callout).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity).padding(.top, 40)
                        }
                        ForEach(list) { message in
                            MessageBubble(message: message, threadID: thread.id, isChannel: thread.isChannel).id(message.id)
                        }
                    }
                    .padding(12)
                }
                .onChange(of: list.last?.id) { _, last in
                    if let last { withAnimation { proxy.scrollTo(last, anchor: .bottom) } }
                }
                .onAppear { if let last = list.last?.id { proxy.scrollTo(last, anchor: .bottom) } }
            }
            Divider()
            composer
        }
        .task {
            await messages?.load(thread.id)
            await messages?.markRead(thread.id)
            model.notifications.clearMessages(threadID: thread.id)
            if thread.isChannel { await messages?.refreshChannels([thread.id]) }
        }
        .onChange(of: messages?.hasUnread(thread.id)) { _, unread in
            if unread == true, NSApp.isActive { Task { await messages?.markRead(thread.id) } }
        }
        .sheet(isPresented: $addingPeople) {
            if let channel = messages?.channel(thread.id) { AddPeopleSheet(channel: channel) }
        }
        .confirmationDialog(leaveTitle, isPresented: $confirmLeave) {
            Button(isOwner ? "Delete Channel" : "Leave Channel", role: .destructive) { leaveOrDelete() }
        } message: {
            Text(isOwner ? "Everyone loses this channel and its history." : "You'll stop getting its messages. The owner can add you again.")
        }
    }

    private var emptyText: String {
        thread.isChannel ? "No messages yet. Hold the mic button to talk to everyone here."
                         : "No messages yet. Say hello, or hold the mic button to send a voice message."
    }

    private var isOwner: Bool { model.messages?.channel(thread.id)?.owner == model.auth?.userID }
    private var leaveTitle: String { isOwner ? "Delete \(thread.title)?" : "Leave \(thread.title)?" }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(thread.title).font(.headline).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if model.messages?.talkTarget == thread.id, model.settings.talkKeyEnabled {
                Text("Hold \(model.talkKeyLabel) to talk").font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
            }
            if let peerID = thread.peerID, let friend = model.friends?.friend(id: peerID) {
                let presence = friend.effectivePresence()
                Button { Task { await model.calls?.call(friend) } } label: { Image(systemName: "phone.fill") }
                    .disabled(!presence.isCallable)
                    .help(presence.isCallable ? "Call \(friend.name)" : "\(friend.name) is \(presence.label.lowercased())")
            }
            if thread.isChannel {
                Menu {
                    if isOwner { Button("Add People…") { addingPeople = true } }
                    Button(isOwner ? "Delete Channel…" : "Leave Channel…", role: .destructive) { confirmLeave = true }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var subtitle: String {
        if let channel = model.messages?.channel(thread.id) {
            let names = channel.members.filter { $0.key != model.auth?.userID }.map(\.value).sorted()
            let prefix = channel.open ? "Public · " : ""
            if channel.open, let topic = channel.topic { return "\(prefix)\(channel.members.count) people · \(topic)" }
            return "\(prefix)\(channel.members.count) people · you, \(names.joined(separator: ", "))"
        }
        if let peerID = thread.peerID, let friend = model.friends?.friend(id: peerID) {
            let presence = friend.effectivePresence()
            return presence.isCallable ? "Online" : "\(presence.label) · messages wait for them"
        }
        return ""
    }

    private var composer: some View {
        HStack(spacing: 8) {
            Button { pickPhoto() } label: { Image(systemName: "photo") }
                .buttonStyle(.borderless).help("Send a photo")
            Button { pickVideo() } label: { Image(systemName: "video") }
                .buttonStyle(.borderless).help("Send a short video (up to 15 seconds)")
            Button { shareLocation() } label: { Image(systemName: "location") }
                .buttonStyle(.borderless).help("Share your location as an Apple Maps link")
            TextField("Message", text: $draft, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...4)
                .onSubmit(sendText)
            if draft.nonEmpty != nil {
                Button("Send", action: sendText).keyboardShortcut(.return, modifiers: .command).disabled(busy)
            } else {
                HoldToTalkButton(thread: thread.id, size: 30)
            }
        }
        .padding(10)
        .disabled(busy)
    }

    private func sendText() {
        let text = draft
        guard text.nonEmpty != nil else { return }
        draft = ""
        run { try await model.messages?.sendText(text, to: thread.id) }
    }

    private func pickPhoto() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a photo to send to \(thread.title)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run { try await model.messages?.sendPhoto(file: url, to: thread.id) }
    }

    private func pickVideo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a video to send to \(thread.title). Clips longer than 15 seconds are cut."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run { try await model.messages?.sendVideo(file: url, to: thread.id) }
    }

    private func shareLocation() {
        run {
            let location = try await LocationFetcher().current()
            try await model.messages?.sendLocation(latitude: location.coordinate.latitude,
                                                   longitude: location.coordinate.longitude, to: thread.id)
        }
    }

    private func leaveOrDelete() {
        guard let channel = model.messages?.channel(thread.id), let me = model.auth?.userID else { return }
        run {
            if channel.owner == me { try await model.messages?.deleteChannel(channel) }
            else { try await model.messages?.remove(me, from: channel) }
        }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { try await work() } catch {
                self.error = (error as? MacTalkError)?.errorDescription ?? Backend.map(error).errorDescription
            }
        }
    }
}

// MARK: - Bubbles

private struct MessageBubble: View {
    @Environment(AppModel.self) private var model
    let message: ChatMessage
    let threadID: ThreadID
    let isChannel: Bool

    private var mine: Bool { message.from == model.auth?.userID }

    var body: some View {
        HStack {
            if mine { Spacer(minLength: 60) }
            VStack(alignment: mine ? .trailing : .leading, spacing: 3) {
                if isChannel, !mine {
                    Text(message.fromName ?? "Someone").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
                content
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(mine ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.07)))
                Text(message.at.formatted(date: .omitted, time: .shortened) + (Calendar.current.isDateInToday(message.at) ? "" : " · " + message.at.formatted(.dateTime.day().month())))
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            if !mine { Spacer(minLength: 60) }
        }
        .contextMenu {
            if message.kind == .text, let text = message.text {
                Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
            }
            if message.kind == .voice {
                Button("Turn into Text") { Task { await model.messages?.transcribe(message, in: threadID) } }
            }
            if mine {
                Button("Delete for Everyone", role: .destructive) { Task { try? await model.messages?.delete(message, in: threadID) } }
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch message.kind {
        case .text:
            Text(message.text ?? "").textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        case .voice:
            VoiceContent(message: message, threadID: threadID)
        case .photo:
            PhotoContent(message: message, threadID: threadID)
        case .video:
            VideoContent(message: message, threadID: threadID)
        case .sos:
            VStack(alignment: .leading, spacing: 4) {
                Label(mine ? "You sent an SOS" : "SOS from \(message.fromName ?? "a friend")", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline).foregroundStyle(.red)
                if let text = message.text { Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
                if let url = message.mapsURL {
                    Link(destination: url) { Label("Open location in Maps", systemImage: "mappin.and.ellipse") }
                }
            }
        case .location:
            if let url = message.mapsURL {
                Link(destination: url) {
                    Label("\(mine ? "Your location" : message.fromName.map { "\($0)'s location" } ?? "Shared location") · Open in Maps",
                          systemImage: "mappin.and.ellipse")
                }
            }
        }
    }
}

private struct VoiceContent: View {
    @Environment(AppModel.self) private var model
    let message: ChatMessage
    let threadID: ThreadID

    var body: some View {
        let messages = model.messages
        let playing = messages?.player.playing == message.id
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button { Task { await messages?.play(message, in: threadID) } } label: {
                    Image(systemName: playing ? "stop.circle.fill" : "play.circle.fill").font(.system(size: 22))
                }
                .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                .accessibilityLabel(playing ? "Stop" : "Play voice message")
                Image(systemName: "waveform").foregroundStyle(.secondary)
                    .symbolEffect(.variableColor.iterative, isActive: playing)
                Text(CallDurationFormatter.string(message.duration ?? 0)).monospacedDigit().foregroundStyle(.secondary)
            }
            if let text = messages?.transcripts[message.id] {
                Text(text).font(.callout).italic().textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 320, alignment: .leading)
            } else if messages?.transcribing.contains(message.id) == true {
                Text("Turning into text…").font(.caption).foregroundStyle(.secondary)
            } else {
                Button("Turn into text") { Task { await messages?.transcribe(message, in: threadID) } }
                    .buttonStyle(.link).font(.caption)
                    .disabled(Transcriber.availability == .denied || Transcriber.availability == .unsupported)
                    .help(Transcriber.availability == .unsupported ? "Voice-to-text isn't available for your language on this Mac."
                          : Transcriber.availability == .denied ? "Allow Speech Recognition for MacTalk in System Settings › Privacy & Security."
                          : "Transcribed on this Mac. The audio isn't sent anywhere for this.")
            }
        }
    }
}

private struct PhotoContent: View {
    @Environment(AppModel.self) private var model
    let message: ChatMessage
    let threadID: ThreadID
    @State private var url: URL?
    @State private var failed = false

    var body: some View {
        Group {
            if let url, let image = NSImage(contentsOf: url) {
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(maxWidth: 240, maxHeight: 240)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .onTapGesture { NSWorkspace.shared.open(url) }
                    .help("Open in Preview")
            } else if failed {
                Label("Photo unavailable", systemImage: "photo").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small).frame(width: 120, height: 80)
            }
        }
        .task {
            url = await model.messages?.mediaURL(for: message, in: threadID)
            failed = url == nil
        }
    }
}

// MARK: - Hold to talk

/// Press and hold to record; let go to send.
struct HoldToTalkButton: View {
    @Environment(AppModel.self) private var model
    let thread: ThreadID
    var size: CGFloat = 30
    @State private var pressed = false

    var body: some View {
        let recording = pressed && model.talk?.isRecording == true
        Image(systemName: recording ? "mic.fill" : "mic")
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(recording ? .white : Color.accentColor)
            .frame(width: size, height: size)
            .background(Circle().fill(recording ? Color.red : Color.accentColor.opacity(0.14)))
            .scaleEffect(recording ? 1.12 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: recording)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !pressed else { return }
                    pressed = true
                    model.messages?.talkTarget = thread
                    model.talk?.press(to: thread)
                }
                .onEnded { _ in
                    pressed = false
                    model.talk?.release()
                })
            .help("Hold to talk, let go to send")
            .accessibilityLabel("Hold to talk")
            .accessibilityAddTraits(.isButton)
    }
}

/// Bottom-centre strip shown while hold-to-talk records or sends.
struct TalkHUDView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let talk = model.talk
        HStack(spacing: 10) {
            Circle().fill(talk?.isSending == true ? Color.blue : Color.red).frame(width: 10, height: 10)
                .symbolEffect(.pulse, isActive: talk?.isRecording == true)
            VStack(alignment: .leading, spacing: 1) {
                Text(talk?.isSending == true ? "Sending…" : "Talking to \(talk?.targetTitle ?? "…")")
                    .font(.callout.weight(.semibold)).lineLimit(1)
                Text(talk?.isSending == true ? "" : "Let go to send")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let started = talk?.machine.startedAt {
                TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
                    Text(CallDurationFormatter.string(ctx.date.timeIntervalSince(started))).monospacedDigit()
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(width: 280, height: 56)
        .background(VisualEffectBackground(material: .hudWindow))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
    }
}

// MARK: - Channels

private struct NewChannelSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var topic = ""
    @State private var isPublic = false
    @State private var picked: Set<UserID> = []
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Channel").font(.headline)
            Text(isPublic
                 ? "A public channel is listed in Find Public Channels. Anyone signed in to MacTalk can join and talk. You can remove people, and they can't join again."
                 : "A channel is a group walkie-talkie. Hold the mic button to talk to everyone in it. Only you can add people, and only your friends.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Channel name", text: $name).textFieldStyle(.roundedBorder)
            Picker("Who can join", selection: $isPublic) {
                Text("Friends I add").tag(false)
                Text("Anyone (public)").tag(true)
            }
            .pickerStyle(.segmented)
            if isPublic {
                TextField("What it's about (optional)", text: $topic).textFieldStyle(.roundedBorder)
            }
            FriendPicker(friends: model.orderedFriends, picked: $picked)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") { create() }.keyboardShortcut(.defaultAction)
                    .disabled(busy || Channel.validName(name) == nil || (!isPublic && picked.isEmpty))
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func create() {
        busy = true
        let members = model.orderedFriends.filter { picked.contains($0.id) }
        Task {
            defer { busy = false }
            do {
                if let id = try await model.messages?.createChannel(name: name, with: members, isPublic: isPublic, topic: topic) {
                    model.messages?.selected = id
                }
                dismiss()
            } catch {
                self.error = (error as? MacTalkError)?.errorDescription ?? Backend.map(error).errorDescription
            }
        }
    }
}

/// Public channels anyone can join.
private struct ChannelDirectorySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var joining: ThreadID?
    @State private var error: String?
    @State private var loaded = false

    var body: some View {
        let messages = model.messages
        let list = (messages?.directory ?? []).filter { $0.matches(search) }
        VStack(alignment: .leading, spacing: 12) {
            Text("Public Channels").font(.headline)
            TextField("Search by name or topic", text: $search).textFieldStyle(.roundedBorder)
            if let e = error ?? messages?.directoryError { Text(e).font(.caption).foregroundStyle(.red) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if !loaded { ProgressView().frame(maxWidth: .infinity).padding() }
                    else if list.isEmpty {
                        Text(search.isEmpty ? "No public channels yet. Make one with New Channel › Anyone (public)." : "No channels match.")
                            .font(.callout).foregroundStyle(.secondary).padding(.vertical, 20)
                    }
                    ForEach(list) { listing in
                        HStack(spacing: 10) {
                            Image(systemName: "number").foregroundStyle(.secondary)
                                .frame(width: 26, height: 26).background(Circle().fill(Color.primary.opacity(0.07)))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(listing.name).font(.body.weight(.medium)).lineLimit(1)
                                Text([listing.topic, "\(listing.count ?? 1) people", listing.ownerName.map { "by \($0)" }]
                                        .compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer()
                            if messages?.isMember(of: listing.id) == true {
                                Button("Open") { messages?.selected = listing.id; dismiss() }
                            } else {
                                Button(joining == listing.id ? "Joining…" : "Join") { join(listing) }
                                    .disabled(joining != nil || (listing.count ?? 0) >= Channel.maxPublicMembers)
                            }
                        }
                    }
                }
            }
            .frame(height: 300)
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20)
        .frame(width: 440)
        .task { await messages?.loadDirectory(); loaded = true }
    }

    private func join(_ listing: ChannelListing) {
        joining = listing.id
        error = nil
        Task {
            defer { joining = nil }
            do { try await model.messages?.join(listing); dismiss() } catch {
                self.error = (error as? MacTalkError)?.errorDescription ?? Backend.map(error).errorDescription
            }
        }
    }
}

private struct AddPeopleSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let channel: Channel
    @State private var picked: Set<UserID> = []
    @State private var error: String?

    var body: some View {
        let candidates = model.orderedFriends.filter { channel.members[$0.id] == nil }
        VStack(alignment: .leading, spacing: 12) {
            Text("Add People to \(channel.name)").font(.headline)
            if candidates.isEmpty {
                Text("All your friends are already here.").foregroundStyle(.secondary)
            } else {
                FriendPicker(friends: candidates, picked: $picked)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    Task {
                        do {
                            try await model.messages?.add(candidates.filter { picked.contains($0.id) }, to: channel)
                            dismiss()
                        } catch { self.error = Backend.map(error).errorDescription }
                    }
                }
                .keyboardShortcut(.defaultAction).disabled(picked.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

private struct FriendPicker: View {
    let friends: [Friend]
    @Binding var picked: Set<UserID>

    var body: some View {
        if friends.isEmpty {
            Text("Add friends first. Channels are for people you've already connected with.").font(.callout).foregroundStyle(.secondary)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(friends) { friend in
                        Toggle(isOn: Binding(get: { picked.contains(friend.id) },
                                             set: { if $0 { picked.insert(friend.id) } else { picked.remove(friend.id) } })) {
                            HStack(spacing: 8) {
                                AvatarView(name: friend.name, avatarURL: friend.avatarURL, size: 22)
                                Text(friend.name)
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: min(CGFloat(friends.count) * 30 + 4, 220))
        }
    }
}
