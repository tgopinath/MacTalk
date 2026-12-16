import AppKit
import Foundation
import MacTalkCore
import Observation

/// Messages (text, voice, photo, location) and group channels on the Realtime Database.
///
/// Layout (all under `mactalk/`, every write checked by database.rules.json):
/// - `msgs/{threadId}/{msgId}`      : message details, readable by the thread's people only
/// - `blobs/{threadId}/{msgId}`     : `{mime, data}` base64 audio or JPEG, fetched only when played or shown
/// - `u/{uid}/unread/{threadId}`    : newest unopened message, written by the sender so it arrives
///                                    on the recipient's own `u/{uid}` stream (works when they were offline)
/// - `channels/{channelId}`         : `{name, owner, members: {uid: name}}`
/// - `u/{uid}/channels/{channelId}` : `{name}`, the member's own list of channels
/// - `directory/{channelId}`        : `{name, owner, ownerName, topic, count}` for public channels,
///                                    readable by anyone signed in; anyone can join a public channel
///
/// A direct thread is between mutual friends who haven't blocked each other. Channels are
/// created by one person, who adds friends; members can talk to everyone in the channel.
@MainActor @Observable
final class MessagesService {
    struct Thread: Identifiable, Hashable {
        let id: ThreadID
        let title: String
        let avatarURL: String?
        let peerID: UserID?
        var isChannel: Bool { peerID == nil }
    }

    private(set) var channels: [Channel] = []
    /// Public channels anyone can join (loaded when the directory is opened).
    private(set) var directory: [ChannelListing] = []
    private(set) var directoryError: String?
    private(set) var unread: [ThreadID: UnreadEntry] = [:]
    private(set) var messages: [ThreadID: [ChatMessage]] = [:]
    private(set) var loading: Set<ThreadID> = []
    private(set) var transcripts: [MessageID: String] = [:]
    private(set) var transcribing: Set<MessageID> = []
    /// Shown in the Messages window.
    var selected: ThreadID? { didSet { if let selected { talkTarget = selected } } }
    /// Whether the Messages window is on screen (set by the app).
    var isWindowVisible: () -> Bool = { false }
    var isWindowOpen: Bool { isWindowVisible() }
    /// Where hold-to-talk sends: the conversation you opened last.
    var talkTarget: ThreadID? {
        didSet { if let me = backend.currentUserID { defaults.set(talkTarget, forKey: "talkTarget.\(me)") } }
    }
    /// A new message arrived on a thread (after launch). The app decides whether to play or notify.
    var onIncoming: ((ThreadID, ChatMessage) -> Void)?
    var myName: (() -> String)?

    let player = VoicePlayer()

    private let backend: Backend
    private let friends: FriendsService
    private let defaults: UserDefaults
    private var channelNames: [ThreadID: String] = [:]
    private var seenUnread: [ThreadID: MessageID]?
    private var cleanedThreads: Set<ThreadID> = []
    private let mediaDir: URL

    init(backend: Backend, friends: FriendsService, defaults: UserDefaults = .standard) {
        self.backend = backend
        self.friends = friends
        self.defaults = defaults
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        mediaDir = caches.appendingPathComponent("app.mactalk/media", isDirectory: true)
        transcripts = defaults.dictionary(forKey: "voiceTranscripts") as? [String: String] ?? [:]
    }

    #if DEBUG
    var debugUserID: UserID?
    private var me: UserID? { backend.currentUserID ?? debugUserID }
    #else
    private var me: UserID? { backend.currentUserID }
    #endif
    private var db: RealtimeDatabase { backend.db }

    // MARK: Threads

    /// Channels first, then friends in the order given (speed-dial order).
    func threads(friends ordered: [Friend]) -> [Thread] {
        guard let me else { return [] }
        let groups = channels.map { Thread(id: $0.id, title: $0.name, avatarURL: nil, peerID: nil) }
        let direct = ordered.map { Thread(id: ChatThread.direct(me, $0.id), title: $0.name, avatarURL: $0.avatarURL, peerID: $0.id) }
        return groups + direct
    }

    func thread(_ id: ThreadID) -> Thread? {
        guard let me else { return nil }
        if let channel = channel(id) { return Thread(id: id, title: channel.name, avatarURL: nil, peerID: nil) }
        if let name = channelNames[id] { return Thread(id: id, title: name, avatarURL: nil, peerID: nil) }
        guard let peer = ChatThread.peer(in: id, me: me), let friend = friends.friend(id: peer) else { return nil }
        return Thread(id: id, title: friend.name, avatarURL: friend.avatarURL, peerID: peer)
    }

    func directThread(with friend: Friend) -> ThreadID? { me.map { ChatThread.direct($0, friend.id) } }
    func channel(_ id: ThreadID) -> Channel? { channels.first { $0.id == id } }
    func hasUnread(_ id: ThreadID) -> Bool { unread[id] != nil }
    var unreadCount: Int { unread.count }

    // MARK: Live data (from the `u/{uid}` stream and the heartbeat fallback)

    func apply(userNode: [String: Any]?) {
        var names: [ThreadID: String] = [:]
        for (id, value) in (userNode?["channels"] as? [String: Any]) ?? [:] {
            names[id] = ((value as? [String: Any])?["name"] as? String) ?? "Channel"
        }
        let newChannels = Set(names.keys).subtracting(channels.map(\.id))
        channelNames = names
        channels.removeAll { names[$0.id] == nil }
        if !newChannels.isEmpty { Task { await refreshChannels(Array(newChannels)) } }

        var entries: [ThreadID: UnreadEntry] = [:]
        for (id, value) in (userNode?["unread"] as? [String: Any]) ?? [:] {
            if let entry: UnreadEntry = JSONTree.decode(value), friends.blocked.allSatisfy({ $0.id != entry.from }) {
                entries[id] = entry
            }
        }
        let previous = seenUnread
        seenUnread = entries.mapValues(\.msg)
        unread = entries
        // The first snapshot after launch isn't "new"; later changes are.
        guard let previous else { return }
        for (thread, entry) in entries where previous[thread] != entry.msg {
            Task { await receive(thread: thread, newest: entry.msg) }
        }
    }

    private func receive(thread: ThreadID, newest: MessageID) async {
        await load(thread)
        if isWindowOpen, selected == thread, NSApp.isActive { await markRead(thread) }
        guard let me, let message = messages[thread]?.last(where: { $0.id == newest }) ?? messages[thread]?.last,
              message.from != me else { return }
        onIncoming?(thread, message)
    }

    func refreshChannels(_ ids: [ThreadID]? = nil) async {
        let targets = ids ?? Array(channelNames.keys)
        for id in targets {
            guard var channel = try? await db.get("channels/\(id)", as: Channel.self) else { continue }
            channel.id = id
            channels.removeAll { $0.id == id }
            channels.append(channel)
        }
        channels.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: History

    /// Loads the newest 50 messages of a thread (details only, no media).
    func load(_ thread: ThreadID) async {
        loading.insert(thread)
        defer { loading.remove(thread) }
        guard let node = try? await db.getJSON("msgs/\(thread)", query: RealtimeDatabase.orderByKey(limitToLast: 50)) as? [String: Any]
        else { if messages[thread] == nil { messages[thread] = [] }; return }
        let blockedIDs = Set(friends.blocked.map(\.id))
        messages[thread] = node.compactMap { key, value -> ChatMessage? in
            guard var m: ChatMessage = JSONTree.decode(value), !blockedIDs.contains(m.from) else { return nil }
            m.id = key
            return m
        }
        .sorted { $0.id < $1.id }
        await removeExpired(in: thread)
    }

    func markRead(_ thread: ThreadID) async {
        guard let me, unread[thread] != nil else { return }
        unread[thread] = nil
        try? await db.delete("u/\(me)/unread/\(thread)")
    }

    /// Your own messages older than 30 days are deleted from the database (once per thread per launch).
    private func removeExpired(in thread: ThreadID) async {
        guard let me, !cleanedThreads.contains(thread) else { return }
        cleanedThreads.insert(thread)
        let cutoff = MessageIDs.cutoff(Date().addingTimeInterval(-MediaLimits.keepFor))
        guard let old = try? await db.getJSON("msgs/\(thread)", query: RealtimeDatabase.orderByKey(endAt: cutoff, limitToFirst: 50)) as? [String: Any]
        else { return }
        var values: [String: Any] = [:]
        for (key, value) in old where (value as? [String: Any])?["from"] as? String == me {
            values["msgs/\(thread)/\(key)"] = NSNull()
            values["blobs/\(thread)/\(key)"] = NSNull()
        }
        if !values.isEmpty { try? await db.update(values) }
    }

    // MARK: Sending

    func sendText(_ text: String, to thread: ThreadID) async throws {
        guard let text = text.nonEmpty else { return }
        try await send(kind: .text, to: thread, fields: ["text": String(text.prefix(MediaLimits.maxTextLength))], blob: nil)
    }

    func sendVoice(file: URL, duration: TimeInterval, to thread: ThreadID) async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let data = try Data(contentsOf: file)
        guard data.count <= MediaLimits.maxBlobBytes else { throw MacTalkError.server("That voice message is too long to send.") }
        try await send(kind: .voice, to: thread, fields: ["duration": (duration * 10).rounded() / 10], blob: ("audio/mp4", data))
    }

    func sendPhoto(file: URL, to thread: ThreadID) async throws {
        let data = try PhotoEncoder.jpeg(from: file)
        try await send(kind: .photo, to: thread, fields: [:], blob: ("image/jpeg", data))
    }

    func sendLocation(latitude: Double, longitude: Double, to thread: ThreadID) async throws {
        try await send(kind: .location, to: thread, fields: ["lat": latitude, "lon": longitude], blob: nil)
    }

    /// A short video: shrunk to 640x480, at most 15 s, so it fits one database blob.
    func sendVideo(file: URL, to thread: ThreadID) async throws {
        let clip = try await VideoEncoder.mp4(from: file)
        defer { try? FileManager.default.removeItem(at: clip.url) }
        let data = try Data(contentsOf: clip.url)
        guard data.count <= MediaLimits.maxBlobBytes else { throw MacTalkError.server("That video is too large to send. Try a shorter clip.") }
        try await send(kind: .video, to: thread, fields: ["duration": (clip.duration * 10).rounded() / 10], blob: ("video/mp4", data))
    }

    /// SOS: the same alert (note + location) in each recipient's direct thread. Returns how many were sent.
    func sendSOS(note: String, latitude: Double, longitude: Double, to recipients: [UserID]) async throws -> Int {
        guard let me else { throw MacTalkError.notAuthenticated }
        var sent = 0
        var lastError: Error?
        for uid in recipients {
            do {
                try await send(kind: .sos, to: ChatThread.direct(me, uid),
                               fields: ["text": note, "lat": latitude, "lon": longitude], blob: nil)
                sent += 1
            } catch { lastError = error }
        }
        if sent == 0, let lastError { throw lastError }
        return sent
    }

    private func send(kind: MessageKind, to thread: ThreadID, fields: [String: Any], blob: (mime: String, data: Data)?) async throws {
        guard let me else { throw MacTalkError.notAuthenticated }
        let recipients = try recipients(of: thread, me: me)
        let id = MessageIDs.new()
        let name = String((myName?() ?? "").prefix(40))
        let ts = RealtimeDatabase.serverTimestamp
        var message: [String: Any] = ["from": me, "kind": kind.rawValue, "at": ts]
        if !name.isEmpty { message["fromName"] = name }
        message.merge(fields) { $1 }
        var local = ChatMessage(id: id, from: me, fromName: name, kind: kind, text: fields["text"] as? String,
                                duration: fields["duration"] as? Double, lat: fields["lat"] as? Double, lon: fields["lon"] as? Double)
        local.at = Date()
        if kind == .sos { local.text = fields["text"] as? String }
        var values: [String: Any] = ["msgs/\(thread)/\(id)": message]
        if let blob {
            values["blobs/\(thread)/\(id)"] = ["mime": blob.mime, "data": blob.data.base64EncodedString()]
        }
        for uid in recipients {
            values["u/\(uid)/unread/\(thread)"] = ["from": me, "msg": id, "kind": kind.rawValue,
                                                   "preview": String(local.preview.prefix(80)), "at": ts]
        }
        do { try await db.update(values) } catch {
            let mapped = Backend.map(error)
            if mapped == .permissionDenied {
                throw MacTalkError.server(ChatThread.isChannel(thread)
                    ? "Couldn't send. You may no longer be in this channel."
                    : "Couldn't send. You can only message friends who haven't blocked you.")
            }
            throw mapped
        }
        if let blob { cache(blob.data, thread: thread, id: id, mime: blob.mime) }
        messages[thread, default: []].append(local)
    }

    private func recipients(of thread: ThreadID, me: UserID) throws -> [UserID] {
        if ChatThread.isChannel(thread) {
            guard let channel = channel(thread) else { throw MacTalkError.server("This channel is still loading. Try again in a moment.") }
            return channel.members.keys.filter { $0 != me }
        }
        guard let peer = ChatThread.peer(in: thread, me: me) else { throw MacTalkError.notFriends }
        return [peer]
    }

    func delete(_ message: ChatMessage, in thread: ThreadID) async throws {
        guard message.from == me else { return }
        do {
            try await db.update(["msgs/\(thread)/\(message.id)": NSNull(), "blobs/\(thread)/\(message.id)": NSNull()])
        } catch { throw Backend.map(error) }
        messages[thread]?.removeAll { $0.id == message.id }
    }

    // MARK: Media

    /// Local copy of a voice message or photo, downloaded the first time it's needed.
    func mediaURL(for message: ChatMessage, in thread: ThreadID) async -> URL? {
        guard message.hasMedia else { return nil }
        let candidates: [String] = switch message.kind {
        case .voice: ["m4a", "weba"]
        case .video: ["mp4", "webm"]
        default: ["jpg"]
        }
        for ext in candidates {
            let url = mediaDir.appendingPathComponent(thread).appendingPathComponent("\(message.id).\(ext)")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        guard let node = try? await db.getJSON("blobs/\(thread)/\(message.id)") as? [String: Any],
              let base64 = node["data"] as? String, let data = Data(base64Encoded: base64) else { return nil }
        return cache(data, thread: thread, id: message.id, mime: node["mime"] as? String ?? "")
    }

    @discardableResult
    private func cache(_ data: Data, thread: ThreadID, id: MessageID, mime: String) -> URL? {
        let ext = ChatMessage.fileExtension(forMime: mime)
        let dir = mediaDir.appendingPathComponent(thread, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(id).\(ext)")
        return (try? data.write(to: url)) != nil ? url : nil
    }

    func play(_ message: ChatMessage, in thread: ThreadID) async {
        if player.playing == message.id { player.stop(); return }
        guard let url = await mediaURL(for: message, in: thread) else { return }
        player.play(message.id, url: url)
    }

    func autoPlay(_ message: ChatMessage, in thread: ThreadID) async {
        guard let url = await mediaURL(for: message, in: thread) else { return }
        player.enqueue(message.id, url: url)
    }

    // MARK: Voice-to-text (on this Mac)

    func transcribe(_ message: ChatMessage, in thread: ThreadID) async {
        guard message.kind == .voice, transcripts[message.id] == nil, !transcribing.contains(message.id) else { return }
        transcribing.insert(message.id)
        defer { transcribing.remove(message.id) }
        guard await Transcriber.requestAccess(), let url = await mediaURL(for: message, in: thread) else { return }
        let text = (try? await Transcriber.transcribe(url))?.nonEmpty ?? "(No words recognised)"
        transcripts[message.id] = text
        if transcripts.count > 500 { // keep the newest
            for key in transcripts.keys.sorted().prefix(transcripts.count - 500) { transcripts[key] = nil }
        }
        defaults.set(transcripts, forKey: "voiceTranscripts")
    }

    // MARK: Channels

    /// Private channels need at least one friend. Public channels can start with just you:
    /// they're listed in the directory and anyone signed in to MacTalk can join.
    func createChannel(name: String, with members: [Friend], isPublic: Bool = false, topic: String = "") async throws -> ThreadID {
        guard let me else { throw MacTalkError.notAuthenticated }
        guard let name = Channel.validName(name) else { throw MacTalkError.server("Give the channel a name (up to 40 characters).") }
        guard isPublic || !members.isEmpty else { throw MacTalkError.server("Add at least one friend.") }
        let limit = Channel.limit(isPublic: isPublic)
        guard members.count < limit else { throw MacTalkError.server("A channel can have up to \(limit) people.") }
        let id = ChatThread.newChannelID()
        let myName = String((myName?() ?? "Me").prefix(40))
        var map: [String: String] = [me: myName]
        for f in members { map[f.id] = String(f.name.prefix(40)) }
        var node: [String: Any] = ["name": name, "owner": me, "createdAt": RealtimeDatabase.serverTimestamp, "members": map]
        let topic = Channel.validTopic(topic)
        if isPublic { node["public"] = true }
        if let topic { node["topic"] = topic }
        var values: [String: Any] = ["channels/\(id)": node]
        for uid in map.keys { values["u/\(uid)/channels/\(id)"] = ["name": name] }
        if isPublic {
            var listing: [String: Any] = ["name": name, "owner": me, "ownerName": myName, "count": map.count,
                                          "createdAt": RealtimeDatabase.serverTimestamp]
            if let topic { listing["topic"] = topic }
            values["directory/\(id)"] = listing
        }
        do { try await db.update(values) } catch { throw Backend.map(error) }
        channels.append(Channel(id: id, name: name, owner: me, members: map, createdAt: Date(), isPublic: isPublic ? true : nil, topic: topic))
        channelNames[id] = name
        return id
    }

    // MARK: Public channels

    /// Loads the newest 200 public channels.
    func loadDirectory() async {
        directoryError = nil
        do {
            let node = try await db.getJSON("directory", query: RealtimeDatabase.orderByKey(limitToLast: 200)) as? [String: Any] ?? [:]
            directory = ChannelListing.sorted(node.compactMap { key, value in
                guard var listing: ChannelListing = JSONTree.decode(value) else { return nil }
                listing.id = key
                return listing
            })
        } catch {
            directoryError = "Couldn't load public channels. " + (Backend.map(error).errorDescription ?? "")
        }
    }

    func isMember(of id: ThreadID) -> Bool { channelNames[id] != nil || channel(id) != nil }

    /// Adds you to a public channel. The rules only allow this while the channel is public and you aren't banned.
    func join(_ listing: ChannelListing) async throws {
        guard let me else { throw MacTalkError.notAuthenticated }
        let name = String((myName?() ?? "Me").prefix(40))
        var values: [String: Any] = [
            "channels/\(listing.id)/members/\(me)": name,
            "u/\(me)/channels/\(listing.id)": ["name": listing.name],
        ]
        if (listing.count ?? 0) >= Channel.maxPublicMembers { throw MacTalkError.server("This channel is full.") }
        values["directory/\(listing.id)/count"] = (listing.count ?? 0) + 1
        do { try await db.update(values) } catch {
            if Backend.map(error) == .permissionDenied {
                throw MacTalkError.server("You can't join this channel. It may have been made private, or the owner removed you.")
            }
            throw Backend.map(error)
        }
        channelNames[listing.id] = listing.name
        await refreshChannels([listing.id])
        selected = listing.id
    }

    func add(_ newMembers: [Friend], to channel: Channel) async throws {
        let limit = Channel.limit(isPublic: channel.open)
        guard channel.members.count + newMembers.count <= limit else {
            throw MacTalkError.server("A channel can have up to \(limit) people.")
        }
        var values: [String: Any] = [:]
        for f in newMembers {
            values["channels/\(channel.id)/members/\(f.id)"] = String(f.name.prefix(40))
            values["u/\(f.id)/channels/\(channel.id)"] = ["name": channel.name]
        }
        do { try await db.update(values) } catch { throw Backend.map(error) }
        await refreshChannels([channel.id])
    }

    /// The owner can remove people; anyone can remove themselves (leave).
    /// In a public channel, someone the owner removes is also banned so they can't join again.
    func remove(_ member: UserID, from channel: Channel) async throws {
        var values: [String: Any] = ["channels/\(channel.id)/members/\(member)": NSNull(), "u/\(member)/channels/\(channel.id)": NSNull()]
        if channel.open {
            values["directory/\(channel.id)/count"] = max(1, channel.members.count - 1)
            if member != me { values["channels/\(channel.id)/banned/\(member)"] = true }
        }
        do { try await db.update(values) } catch { throw Backend.map(error) }
        if member == me { forget(channel.id) } else { await refreshChannels([channel.id]) }
    }

    /// Owner only: deletes the channel and its history for everyone.
    func deleteChannel(_ channel: Channel) async throws {
        var values: [String: Any] = ["channels/\(channel.id)": NSNull(), "msgs/\(channel.id)": NSNull(), "blobs/\(channel.id)": NSNull()]
        if channel.open { values["directory/\(channel.id)"] = NSNull() }
        for uid in channel.members.keys { values["u/\(uid)/channels/\(channel.id)"] = NSNull() }
        do { try await db.update(values) } catch { throw Backend.map(error) }
        forget(channel.id)
    }

    private func forget(_ id: ThreadID) {
        channels.removeAll { $0.id == id }
        channelNames[id] = nil
        messages[id] = nil
        if selected == id { selected = nil }
        if talkTarget == id { talkTarget = nil }
    }

    // MARK: Session

    func start(userID: UserID) {
        talkTarget = defaults.string(forKey: "talkTarget.\(userID)")
        seenUnread = nil
    }

    func reset() {
        player.stop()
        channels = []; unread = [:]; messages = [:]; channelNames = [:]; directory = []
        seenUnread = nil; selected = nil; cleanedThreads = []
    }

    #if DEBUG
    func debugSet(channels: [Channel], messages: [ThreadID: [ChatMessage]], unread: [ThreadID: UnreadEntry]) {
        self.channels = channels; self.messages = messages; self.unread = unread
    }

    func debugSet(transcript: String, for id: MessageID) { transcripts[id] = transcript }
    #endif
}
