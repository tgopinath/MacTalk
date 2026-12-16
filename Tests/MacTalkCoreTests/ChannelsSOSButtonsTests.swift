import XCTest
@testable import MacTalkCore

final class ChannelsSOSButtonsTests: XCTestCase {
    // MARK: Public channels

    func testPublicFlagDecodesFromDatabaseKey() throws {
        let json = #"{"name":"Hikers","owner":"u1","members":{"u1":"Ann"},"public":true,"topic":"Weekend trails"}"#
        let channel = try JSONDecoder().decode(Channel.self, from: Data(json.utf8))
        XCTAssertTrue(channel.open)
        XCTAssertEqual(channel.topic, "Weekend trails")
        let privateChannel = try JSONDecoder().decode(Channel.self, from: Data(#"{"name":"A","owner":"u1","members":{"u1":"Ann"}}"#.utf8))
        XCTAssertFalse(privateChannel.open, "channels without the flag stay private")
    }

    func testMemberLimits() {
        XCTAssertEqual(Channel.limit(isPublic: false), 25)
        XCTAssertEqual(Channel.limit(isPublic: true), 100)
        XCTAssertNil(Channel.validTopic("   "))
        XCTAssertEqual(Channel.validTopic(String(repeating: "x", count: 300))?.count, 120)
    }

    func testDirectorySearchAndOrder() {
        let a = ChannelListing(id: "grp-a", name: "Cyclists", owner: "u1", topic: "Morning rides", count: 4)
        let b = ChannelListing(id: "grp-b", name: "Café crew", owner: "u2", count: 12)
        let c = ChannelListing(id: "grp-c", name: "Book club", owner: "u3", count: 4)
        XCTAssertTrue(a.matches("rides"))
        XCTAssertTrue(b.matches("cafe"), "accent-insensitive")
        XCTAssertFalse(c.matches("bike"))
        XCTAssertTrue(c.matches(""))
        XCTAssertEqual(ChannelListing.sorted([a, b, c]).map(\.id), ["grp-b", "grp-c", "grp-a"])
    }

    // MARK: Video and SOS messages

    func testVideoAndSOSMessages() {
        let video = ChatMessage(id: "m1", from: "u1", kind: .video, duration: 9)
        XCTAssertTrue(video.hasMedia)
        XCTAssertEqual(video.preview, "Video (00:09)")
        let sos = ChatMessage(id: "m2", from: "u1", fromName: "Ann", kind: .sos, text: "Car broke down", lat: 13.08, lon: 80.27)
        XCTAssertFalse(sos.hasMedia)
        XCTAssertEqual(sos.preview, "SOS: Car broke down")
        XCTAssertNotNil(sos.mapsURL, "SOS carries a map link")
        XCTAssertEqual(ChatMessage.fileExtension(forMime: "video/mp4"), "mp4")
        XCTAssertEqual(ChatMessage.fileExtension(forMime: "video/webm"), "webm")
        XCTAssertEqual(ChatMessage.fileExtension(forMime: "audio/mp4"), "m4a")
        XCTAssertTrue(MediaLimits.maxVideoSeconds <= 15)
    }

    func testSOSRecipientsSkipStrangersBlockedAndDuplicates() {
        let picked = SOS.recipients(chosen: ["a", "b", "a", "x", "c"], friends: ["a", "b", "c"], blocked: ["c"])
        XCTAssertEqual(picked, ["a", "b"])
        XCTAssertEqual(SOS.note(nil), SOS.defaultNote)
        XCTAssertEqual(SOS.note("  "), SOS.defaultNote)
        XCTAssertEqual(SOS.note(String(repeating: "x", count: 900)).count, 500)
    }

    // MARK: Hardware talk buttons

    func testHoldButtonPressesAndReleases() {
        let binding = HIDTalkBinding(usagePage: 0x0C, usage: 0xCD, vendorID: 1, productID: 2, deviceName: "PTT")
        var talk = HIDTalkInterpreter(binding: binding, mode: .hold)
        let down = HIDButtonEvent(usagePage: 0x0C, usage: 0xCD, pressed: true, vendorID: 1, productID: 2)
        let up = HIDButtonEvent(usagePage: 0x0C, usage: 0xCD, pressed: false, vendorID: 1, productID: 2)
        XCTAssertEqual(talk.handle(down), .press)
        XCTAssertEqual(talk.handle(down), .ignored, "key repeat")
        XCTAssertEqual(talk.handle(up), .release)
        XCTAssertEqual(talk.handle(up), .ignored, "stray release")
    }

    func testToggleModeAndOtherDevicesIgnored() {
        let binding = HIDTalkBinding(usagePage: 0x07, usage: 0x68, vendorID: 7, productID: 8)
        var talk = HIDTalkInterpreter(binding: binding, mode: .toggle)
        XCTAssertEqual(talk.handle(.init(usagePage: 0x07, usage: 0x68, pressed: true, vendorID: 9, productID: 8)), .ignored,
                       "same key on another keyboard")
        XCTAssertEqual(talk.handle(.init(usagePage: 0x07, usage: 0x68, pressed: true, vendorID: 7, productID: 8)), .toggle)
        XCTAssertEqual(talk.handle(.init(usagePage: 0x07, usage: 0x68, pressed: false, vendorID: 7, productID: 8)), .ignored)
        XCTAssertEqual(binding.label, "F13")
    }

    func testLearnableUsagesAndNames() {
        XCTAssertTrue(HIDTalkBinding.isLearnable(page: 0x0C, usage: 0xCD))
        XCTAssertFalse(HIDTalkBinding.isLearnable(page: 0x07, usage: 0xE1), "modifiers can't be talk buttons")
        XCTAssertFalse(HIDTalkBinding.isLearnable(page: 0x07, usage: 0x01), "rollover error code")
        XCTAssertFalse(HIDTalkBinding.isLearnable(page: 0x01, usage: 0x30), "mouse axes")
        XCTAssertEqual(HIDUsageNames.name(page: 0x07, usage: 0x04), "Key A")
        XCTAssertEqual(HIDUsageNames.name(page: 0x07, usage: 0x3A), "F1")
        XCTAssertEqual(HIDUsageNames.name(page: 0x0B, usage: 0x20), "Hook Switch")
        XCTAssertEqual(HIDTalkBinding(usagePage: 0x0C, usage: 0xE9, deviceName: "Clicker").label, "Volume Up on Clicker")
    }

    func testMediaKeysRoundTrip() {
        let keys: Set<MediaTalkKey> = [.nextTrack, .playPause]
        XCTAssertEqual(MediaTalkKey.decode(MediaTalkKey.encode(keys)), keys)
        XCTAssertEqual(MediaTalkKey.decode("bogus,playPause"), [.playPause])
        XCTAssertTrue(MediaTalkKey.decode(nil).isEmpty)
    }
}
