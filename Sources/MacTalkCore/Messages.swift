import Foundation

/// A conversation: a direct thread between two friends, or a group channel.
public typealias ThreadID = String
/// Chronological message key (see `MessageIDs`).
public typealias MessageID = String

/// Thread ids. Must match the checks in database.rules.json.
/// - Direct: the two uids joined with `_`, smaller first (Firebase uids never contain `_`).
/// - Channel: `grp-` + a chronological random id.
public enum ChatThread {
    public static let channelPrefix = "grp-"

    public static func direct(_ a: UserID, _ b: UserID) -> ThreadID {
        a < b ? "\(a)_\(b)" : "\(b)_\(a)"
    }

    public static func isChannel(_ id: ThreadID) -> Bool { id.hasPrefix(channelPrefix) }

    /// The other person in a direct thread, or nil for channels and threads you're not in.
    public static func peer(in id: ThreadID, me: UserID) -> UserID? {
        guard !isChannel(id) else { return nil }
        let parts = id.split(separator: "_").map(String.init)
        guard parts.count == 2, parts.contains(me), parts[0] != parts[1] else { return nil }
        return parts[0] == me ? parts[1] : parts[0]
    }

    public static func newChannelID(now: Date = Date()) -> ThreadID {
        channelPrefix + MessageIDs.timeKey(now) + MessageIDs.random(8)
    }
}

/// Message keys sort by time: `m` + 9 base-36 digits of epoch milliseconds + random suffix.
public enum MessageIDs {
    public static func new(now: Date = Date()) -> MessageID { "m" + timeKey(now) + random(8) }

    /// Every message id created before `date` sorts before this key.
    public static func cutoff(_ date: Date) -> String { "m" + timeKey(date) }

    /// When the message was created, read back from its key.
    public static func date(of id: MessageID) -> Date? {
        guard id.hasPrefix("m"), id.count >= 10, let ms = Int(id.dropFirst().prefix(9), radix: 36) else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    static func timeKey(_ date: Date) -> String {
        let s = String(max(0, Int(date.timeIntervalSince1970 * 1000)), radix: 36)
        return String(repeating: "0", count: max(0, 9 - s.count)) + s
    }

    static func random(_ n: Int) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<n).map { _ in alphabet.randomElement()! })
    }
}

public enum MessageKind: String, Codable, Sendable, CaseIterable {
    case text, voice, photo, location
    /// A short video clip (up to `MediaLimits.maxVideoSeconds`), stored like photos in `blobs/`.
    case video
    /// An emergency alert: your location plus a short note, sent to the contacts you chose.
    case sos
}

/// `mactalk/msgs/{threadId}/{messageId}`. Audio and photo bytes live in `blobs/` with the same key,
/// so a thread's history loads without downloading any media.
public struct ChatMessage: Codable, Sendable, Equatable, Identifiable {
    public var id: MessageID = ""
    public var from: UserID
    public var fromName: String?
    public var kind: MessageKind
    public var text: String?
    /// Voice messages: length in seconds.
    public var duration: Double?
    public var lat: Double?
    public var lon: Double?
    public var at: Date

    enum CodingKeys: String, CodingKey { case from, fromName, kind, text, duration, lat, lon, at }

    public init(id: MessageID, from: UserID, fromName: String? = nil, kind: MessageKind, text: String? = nil,
                duration: Double? = nil, lat: Double? = nil, lon: Double? = nil, at: Date = Date()) {
        self.id = id; self.from = from; self.fromName = fromName; self.kind = kind; self.text = text
        self.duration = duration; self.lat = lat; self.lon = lon; self.at = at
    }

    /// One line for notifications and the thread list.
    public var preview: String {
        switch kind {
        case .text: return String((text ?? "").prefix(80))
        case .voice: return "Voice message (\(CallDurationFormatter.string(duration ?? 0)))"
        case .photo: return "Photo"
        case .location: return "Shared a location"
        case .video: return "Video (\(CallDurationFormatter.string(duration ?? 0)))"
        case .sos: return "SOS: " + String((text?.nonEmpty ?? "I need help").prefix(70))
        }
    }

    public var mapsURL: URL? {
        guard kind == .location || kind == .sos, let lat, let lon else { return nil }
        return MapsLink.url(latitude: lat, longitude: lon, label: fromName.map { "\($0)'s location" })
    }

    public var hasMedia: Bool { kind == .voice || kind == .photo || kind == .video }

    /// File extension for the cached media, from the blob's MIME type.
    public static func fileExtension(forMime mime: String) -> String {
        switch mime {
        case "audio/mp4": return "m4a"
        case "audio/webm": return "weba"
        case "image/jpeg": return "jpg"
        case "video/mp4": return "mp4"
        case "video/webm": return "webm"
        default: return mime.hasPrefix("audio") ? "m4a" : mime.hasPrefix("video") ? "mp4" : "jpg"
        }
    }
}

/// `mactalk/u/{uid}/unread/{threadId}`: the newest message you haven't opened yet.
/// Written by the sender next to the message, so it arrives on your own live stream.
public struct UnreadEntry: Codable, Sendable, Equatable {
    public var from: UserID
    public var msg: MessageID
    public var kind: MessageKind
    public var preview: String?
    public var at: Date?

    public init(from: UserID, msg: MessageID, kind: MessageKind, preview: String? = nil, at: Date? = nil) {
        self.from = from; self.msg = msg; self.kind = kind; self.preview = preview; self.at = at
    }
}

/// `mactalk/channels/{channelId}`. Members map uid → display name so members who aren't
/// friends with each other still see names.
public struct Channel: Codable, Sendable, Equatable, Identifiable {
    public var id: ThreadID = ""
    public var name: String
    public var owner: UserID
    public var members: [UserID: String]
    public var createdAt: Date?
    /// Public channels are listed in `directory/` and anyone signed in can join them.
    public var isPublic: Bool?
    /// One line about the channel, shown in the directory (public channels).
    public var topic: String?

    enum CodingKeys: String, CodingKey { case name, owner, members, createdAt, isPublic = "public", topic }

    public init(id: ThreadID, name: String, owner: UserID, members: [UserID: String], createdAt: Date? = nil,
                isPublic: Bool? = nil, topic: String? = nil) {
        self.id = id; self.name = name; self.owner = owner; self.members = members; self.createdAt = createdAt
        self.isPublic = isPublic; self.topic = topic
    }

    public var open: Bool { isPublic == true }

    /// Private channels: the owner adds friends. Public channels: anyone can join, up to `maxPublicMembers`.
    public static let maxMembers = 25
    public static let maxPublicMembers = 100
    public static func limit(isPublic: Bool) -> Int { isPublic ? maxPublicMembers : maxMembers }
    public static func validTopic(_ topic: String) -> String? {
        guard let t = topic.nonEmpty else { return nil }
        return String(t.prefix(120))
    }
    public static func validName(_ name: String) -> String? {
        guard let n = name.nonEmpty, n.count <= 40 else { return nil }
        return n
    }
}

/// `mactalk/directory/{channelId}`: the public listing of a public channel, readable by anyone signed in.
/// Only the channel's owner writes it; `count` is a hint the owner's and joiners' apps keep up to date.
public struct ChannelListing: Codable, Sendable, Equatable, Identifiable {
    public var id: ThreadID = ""
    public var name: String
    public var owner: UserID
    public var ownerName: String?
    public var topic: String?
    public var count: Int?
    public var createdAt: Date?

    enum CodingKeys: String, CodingKey { case name, owner, ownerName, topic, count, createdAt }

    public init(id: ThreadID, name: String, owner: UserID, ownerName: String? = nil, topic: String? = nil,
                count: Int? = nil, createdAt: Date? = nil) {
        self.id = id; self.name = name; self.owner = owner; self.ownerName = ownerName; self.topic = topic
        self.count = count; self.createdAt = createdAt
    }

    /// Case- and accent-insensitive search over name and topic; an empty query matches everything.
    public func matches(_ query: String) -> Bool {
        guard let q = query.nonEmpty else { return true }
        let hay = [name, topic ?? "", ownerName ?? ""].joined(separator: " ")
        return hay.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// Directory order: busiest first, then by name.
    public static func sorted(_ list: [ChannelListing]) -> [ChannelListing] {
        list.sorted {
            let (a, b) = ($0.count ?? 0, $1.count ?? 0)
            return a != b ? a > b : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
}

/// SOS: one alert, with your location, to each contact you picked in Settings.
public enum SOS {
    public static let defaultNote = "I need help. This is my location."
    public static let maxContacts = 10

    /// The note sent with the alert, trimmed to the message text limit.
    public static func note(_ custom: String?) -> String {
        String((custom?.nonEmpty ?? defaultNote).prefix(500))
    }

    /// Which of the chosen contacts can actually receive it: still friends, and not blocked.
    public static func recipients(chosen: [UserID], friends: Set<UserID>, blocked: Set<UserID>) -> [UserID] {
        var seen = Set<UserID>()
        return chosen.filter { friends.contains($0) && !blocked.contains($0) && seen.insert($0).inserted }
            .prefix(maxContacts).map { $0 }
    }
}

/// Apple Maps links work on every device, so a shared location needs no map SDK.
public enum MapsLink {
    public static func url(latitude: Double, longitude: Double, label: String? = nil) -> URL? {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        var c = URLComponents(string: "https://maps.apple.com/")!
        let ll = String(format: "%.6f,%.6f", latitude, longitude)
        c.queryItems = [URLQueryItem(name: "ll", value: ll), URLQueryItem(name: "q", value: label?.nonEmpty ?? ll)]
        return c.url
    }
}

/// Limits shared with database.rules.json (`blobs/…/data` is at most 700 000 characters of base64).
public enum MediaLimits {
    public static let maxBlobCharacters = 700_000
    /// Raw bytes that still fit once base64-encoded (4 characters per 3 bytes).
    public static var maxBlobBytes: Int { maxBlobCharacters / 4 * 3 }
    public static let maxVoiceSeconds: TimeInterval = 60
    /// Video clips are kept short so they fit in one database blob (about 512 KB).
    public static let maxVideoSeconds: TimeInterval = 15
    public static let videoMimes: Set<String> = ["video/mp4", "video/webm"]
    public static let maxTextLength = 2000
    public static let maxPhotoSide = 1280.0
    /// Messages older than this are removed by their sender's app.
    public static let keepFor: TimeInterval = 30 * 24 * 3600

    /// Pixel size that fits inside `maxSide` while keeping the aspect ratio. Never upscales.
    public static func fit(width: Double, height: Double, maxSide: Double = maxPhotoSide) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (0, 0) }
        let scale = min(1, maxSide / max(width, height))
        return (max(1, Int((width * scale).rounded())), max(1, Int((height * scale).rounded())))
    }
}

/// Hold-to-talk: press starts recording, release sends. A tap that's too short is discarded,
/// and a recording that reaches the time limit is sent automatically.
/// A headset play/pause button can't be held, so it toggles instead.
public struct PushToTalk: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case start
        case send(duration: TimeInterval)
        case tooShort
        case ignored
    }

    public static let minimumDuration: TimeInterval = 0.5

    public private(set) var startedAt: Date?
    public var isRecording: Bool { startedAt != nil }

    public init() {}

    public mutating func press(at now: Date = Date()) -> Outcome {
        guard startedAt == nil else { return .ignored } // key repeat
        startedAt = now
        return .start
    }

    public mutating func release(at now: Date = Date()) -> Outcome {
        guard let startedAt else { return .ignored }
        self.startedAt = nil
        let duration = min(now.timeIntervalSince(startedAt), MediaLimits.maxVoiceSeconds)
        return duration < Self.minimumDuration ? .tooShort : .send(duration: duration)
    }

    public mutating func toggle(at now: Date = Date()) -> Outcome {
        isRecording ? release(at: now) : press(at: now)
    }

    /// Called by a timer; sends once the limit is reached.
    public mutating func tick(at now: Date = Date()) -> Outcome {
        guard let startedAt, now.timeIntervalSince(startedAt) >= MediaLimits.maxVoiceSeconds else { return .ignored }
        return release(at: now)
    }

    public mutating func cancel() { startedAt = nil }
}
