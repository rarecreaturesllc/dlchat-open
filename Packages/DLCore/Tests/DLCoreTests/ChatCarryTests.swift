import XCTest
@testable import DLCore

/// Send > Encrypt Words / Encrypt Sound posted in Chat, then opened in Receive.
final class ChatCarryTests: XCTestCase {
    private let keys = Keys(phrase: try! Phrase.generate(words: 10))
    private let other = Keys(phrase: try! Phrase.generate(words: 10))
    private let sentAt = Frame.epoch.addingTimeInterval(300 * 777)
    private let long = "doctor needed at the smith house now bring bandages and clean water"

    private func chat(_ text: String) throws -> ReadMessage {
        let wire = NearbyWire.wire(frame: try Composer.composeNearby(text: text, keys: keys, sentAt: sentAt), ttl: 0)
        return try XCTUnwrap(Receiver.readNearby(wire: wire, trying: [keys]))
    }

    func testWordsRoundTripThroughChatAndOpenInReceive() throws {
        let words = try Composer.compose(text: long, keys: keys, sentAt: sentAt)
        let text = try XCTUnwrap(ChatCarry.text(words: words))
        XCTAssertEqual(text, "dlwords " + words.joined(separator: " "))
        let received = try chat(text)
        XCTAssertEqual(received.text, text)
        let carried = try XCTUnwrap(ChatCarry.parse(received.text))
        XCTAssertEqual(carried.kind, .words)
        XCTAssertEqual(carried.words, words)
        let opened = try XCTUnwrap(Receiver.read(words: carried.words, trying: [keys]))
        XCTAssertEqual(opened.text, TextCodec.normalize(long))
    }

    func testShortRepliesTravelAsWordsAndOpenInReceive() throws {
        for reply in ["yes", "go now"] {
            let words = try Composer.compose(text: reply, keys: keys, sentAt: sentAt)
            let text = try XCTUnwrap(ChatCarry.text(words: words))
            let compact = try XCTUnwrap(ChatCarry.parse(text))
            XCTAssertEqual(compact.words, words)
            let end = try TextCodec.encode(compact.kind.rawValue).count
            XCTAssertEqual(try ChatCarry.read(marker: compact.kind.rawValue, body: ChatCarry.body(compact), from: end), text)
            let received = try chat(text)
            let carried = try XCTUnwrap(ChatCarry.parse(received.text))
            XCTAssertEqual(Receiver.read(words: carried.words, trying: [keys])?.text, reply)
        }
    }

    func testEachCarrierRequiresItsOwnMinimumLength() throws {
        let short = try Composer.composeToneFrame(text: "a", keys: keys, sentAt: sentAt)
        let sound = try XCTUnwrap(ChatCarry.text(.sound, frame: short))
        XCTAssertEqual(ChatCarry.parse(sound)?.words.count, 17)
        XCTAssertEqual(try chat(sound).text, sound)
        var words = try WordCodec.encode(short)
        XCTAssertEqual(Receiver.read(words: words, trying: [keys], tagBits: QRTransport.tagBits)?.text, "a")
        words[0] = "?"
        XCTAssertEqual(Receiver.repair(words: words, trying: [keys], tagBits: QRTransport.tagBits)?.text, "a")
        for (kind, length) in [(ChatCarry.Kind.words, 10), (.sound, 11), (.sound, 12), (.sound, 16)] {
            let partial = try WordCodec.decode(Array(WordList.words.prefix(length)))
            let carried = ChatCarry.Carried(kind: kind, frame: partial)
            XCTAssertNil(ChatCarry.parse(carried.text))
            let body = try ChatCarry.body(carried)
            let end = try TextCodec.encode(kind.rawValue).count
            XCTAssertNil(ChatCarry.read(marker: kind.rawValue, body: body, from: end))
        }
    }

    func testShortWordPostsKeepTheTextAndTrailersForOlderReaders() throws {
        let reply = ReplyTo(fingerprint: 42)
        let sign = try XCTUnwrap(CallSign("A2"))
        for answer in ["yes", "go now"] {
            let words = try Composer.compose(text: answer, keys: keys, sentAt: sentAt)
            let text = try XCTUnwrap(ChatCarry.text(words: words))
            let bytes = try Composer.composeNearby(text: text, keys: keys, sentAt: sentAt, replyTo: reply, callSign: sign)
            let frame = try XCTUnwrap(Modem.frame(from: bytes))
            let opened = try XCTUnwrap(Frame.open(frame, tagBits: QRTransport.tagBits, trying: [keys]))
            // Older builds don't recognize a compact carrier shorter than 13 words.
            XCTAssertEqual(try TextCodec.decode(opened.body), text)
            let received = try XCTUnwrap(Receiver.readTone(payload: bytes, trying: [keys]))
            XCTAssertEqual(received.replyTo, reply)
            XCTAssertEqual(received.callSign, sign)
        }
    }

    func testThirteenWordPostsStillUseCompactStorage() throws {
        let words = try Composer.compose(text: "then turn left", keys: keys, sentAt: sentAt)
        XCTAssertEqual(words.count, 13)
        let text = try XCTUnwrap(ChatCarry.text(words: words))
        let bytes = try Composer.composeNearby(text: text, keys: keys, sentAt: sentAt)
        let frame = try XCTUnwrap(Modem.frame(from: bytes))
        let opened = try XCTUnwrap(Frame.open(frame, tagBits: QRTransport.tagBits, trying: [keys]))
        XCTAssertEqual(try TextCodec.decode(opened.body), ChatCarry.Kind.words.rawValue)
        XCTAssertEqual(Receiver.readTone(payload: bytes, trying: [keys])?.text, text)
    }

    func testSoundRoundTripThroughChatAndOpensAsHeardTones() throws {
        let frame = try Composer.composeToneFrame(text: long, keys: keys, sentAt: sentAt, flags: 2)
        let text = try XCTUnwrap(ChatCarry.text(.sound, frame: frame))
        let carried = try XCTUnwrap(ChatCarry.parse(try chat(text).text))
        XCTAssertEqual(carried.kind, .sound)
        XCTAssertEqual(carried.frame, frame)
        // What the speaker plays decodes to the same bytes the chat carried.
        let heard = try XCTUnwrap(Modem.frame(from: carried.payload))
        let opened = try XCTUnwrap(Receiver.readTone(payload: Data(heard.bits.bytes), trying: [keys]))
        XCTAssertEqual(opened.text, TextCodec.normalize(long))
        XCTAssertTrue(opened.readOnce)
        XCTAssertNil(Receiver.readTone(payload: carried.payload, trying: [other]))
        let samples = Modem.encode(carried.frame)
        XCTAssertEqual(Modem.duration(bytes: carried.payload.count), Double(samples.count) / Modem.sampleRate, accuracy: 1e-9)
    }

    /// Raw bits, not spelled letters: a long message's words still fit one radio packet.
    func testCarriedWordsFitTheRadio() throws {
        let words = try Composer.compose(text: long, keys: keys, sentAt: sentAt)
        let wire = NearbyWire.wire(frame: try Composer.composeNearby(text: ChatCarry.text(words: words)!, keys: keys), ttl: 4)
        XCTAssertLessThanOrEqual(wire.count, Meshtastic.maxPayload)
        let spelled = try Composer.composeNearby(text: "carried " + words.joined(separator: " "), keys: keys)
        XCTAssertLessThan(wire.count, spelled.count)
    }

    func testOrdinaryTextIsNotCarried() throws {
        for text in ["dlwords", "dlwords hello there", "sound check at noon", "dlsound"] {
            XCTAssertNil(ChatCarry.parse(text), text)
            XCTAssertEqual(try chat(text).text, TextCodec.normalize(text), text)
        }
        XCTAssertNil(ChatCarry.text(words: ["notalistword"]))
    }
}
