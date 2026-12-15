import XCTest
@testable import MacTalkCore

final class MessagesTests: XCTestCase {
    func testDirectThreadIDIsTheSameFromBothSides() {
        XCTAssertEqual(ChatThread.direct("uidB", "uidA"), "uidA_uidB")
        XCTAssertEqual(ChatThread.direct("uidA", "uidB"), ChatThread.direct("uidB", "uidA"))
        XCTAssertEqual(ChatThread.peer(in: "uidA_uidB", me: "uidA"), "uidB")
        XCTAssertEqual(ChatThread.peer(in: "uidA_uidB", me: "uidB"), "uidA")
        XCTAssertNil(ChatThread.peer(in: "uidA_uidB", me: "uidC"), "not your thread")
        XCTAssertFalse(ChatThread.isChannel("uidA_uidB"))
    }

    func testChannelIDs() {
        let id = ChatThread.newChannelID()
        XCTAssertTrue(ChatThread.isChannel(id))
        XCTAssertFalse(id.contains("_"), "channel ids must never look like direct threads")
        XCTAssertNil(ChatThread.peer(in: id, me: "uidA"))
    }

    func testMessageIDsSortByTime() {
        let early = Date(timeIntervalSince1970: 1_700_000_000)
        let late = early.addingTimeInterval(1)
        let a = MessageIDs.new(now: early), b = MessageIDs.new(now: late)
        XCTAssertLessThan(a, b)
        XCTAssertLessThan(a, MessageIDs.cutoff(late))
        XCTAssertGreaterThan(b, MessageIDs.cutoff(late))
        XCTAssertEqual(MessageIDs.date(of: a)!.timeIntervalSince1970, early.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertNil(MessageIDs.date(of: "nonsense"))
    }

    func testDecodesMessagesAndSkipsUnknownKinds() throws {
        let voice = try JSONDecoder.firebase.decode(ChatMessage.self, from: Data("""
        {"from":"uidA","fromName":"Alex","kind":"voice","duration":12.4,"at":1795000000000}
        """.utf8))
        XCTAssertEqual(voice.kind, .voice)
        XCTAssertEqual(voice.preview, "Voice message (00:12)")
        XCTAssertTrue(voice.hasMedia)
        XCTAssertThrowsError(try JSONDecoder.firebase.decode(ChatMessage.self, from: Data("""
        {"from":"uidA","kind":"hologram","at":1795000000000}
        """.utf8)), "a newer app's message kind is skipped, not shown wrongly")
        let channel = try JSONDecoder.firebase.decode(Channel.self, from: Data("""
        {"name":"Team","owner":"uidA","members":{"uidA":"Alex","uidB":"Mia"},"createdAt":1795000000000}
        """.utf8))
        XCTAssertEqual(channel.members["uidB"], "Mia")
    }

    func testLocationLink() {
        let m = ChatMessage(id: "m1", from: "uidA", fromName: "Alex", kind: .location, lat: 51.5007, lon: -0.1246)
        let url = m.mapsURL!.absoluteString
        XCTAssertTrue(url.hasPrefix("https://maps.apple.com/?ll=51.500700,-0.124600"), url)
        XCTAssertNil(MapsLink.url(latitude: 120, longitude: 0), "rejects impossible coordinates")
        XCTAssertEqual(m.preview, "Shared a location")
    }

    func testChannelNames() {
        XCTAssertEqual(Channel.validName("  Team  "), "Team")
        XCTAssertNil(Channel.validName("   "))
        XCTAssertNil(Channel.validName(String(repeating: "a", count: 41)))
    }

    func testMediaLimitsFitTheDatabaseRule() {
        // Base64 of the largest blob must stay within the rule's 700 000 characters.
        let encoded = Data(count: MediaLimits.maxBlobBytes).base64EncodedString()
        XCTAssertLessThanOrEqual(encoded.count, MediaLimits.maxBlobCharacters)
        // 60 s of voice at 32 kbps fits comfortably.
        XCTAssertLessThan(Int(MediaLimits.maxVoiceSeconds) * 32_000 / 8, MediaLimits.maxBlobBytes)
        XCTAssertTrue(MediaLimits.fit(width: 4032, height: 3024) == (1280, 960))
        XCTAssertTrue(MediaLimits.fit(width: 300, height: 200) == (300, 200), "never upscales")
    }

    func testHoldToTalk() {
        var ptt = PushToTalk()
        let t0 = Date()
        XCTAssertEqual(ptt.press(at: t0), .start)
        XCTAssertEqual(ptt.press(at: t0.addingTimeInterval(0.1)), .ignored, "key repeat")
        XCTAssertEqual(ptt.release(at: t0.addingTimeInterval(3)), .send(duration: 3))
        XCTAssertFalse(ptt.isRecording)
        XCTAssertEqual(ptt.release(at: t0), .ignored)

        XCTAssertEqual(ptt.press(at: t0), .start)
        XCTAssertEqual(ptt.release(at: t0.addingTimeInterval(0.2)), .tooShort)

        XCTAssertEqual(ptt.toggle(at: t0), .start)
        XCTAssertEqual(ptt.tick(at: t0.addingTimeInterval(10)), .ignored)
        XCTAssertEqual(ptt.tick(at: t0.addingTimeInterval(61)), .send(duration: 60), "stops at the time limit")
        XCTAssertEqual(ptt.toggle(at: t0), .start)
        XCTAssertEqual(ptt.toggle(at: t0.addingTimeInterval(2)), .send(duration: 2))
    }
}
