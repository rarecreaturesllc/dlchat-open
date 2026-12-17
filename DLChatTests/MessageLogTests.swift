import DLCore
import XCTest
@testable import DLChat

@MainActor
final class MessageLogTests: XCTestCase {
    private var cleanup: [() -> Void] = []

    override func tearDown() {
        cleanup.forEach { $0() }
        cleanup = []
    }

    private func makeVault() -> Vault {
        let dir = FileManager.default.temporaryDirectory.appending(path: "dlchat-log-\(UUID().uuidString)", directoryHint: .isDirectory)
        let vault = Vault(service: "app.dlchat.tests.\(UUID().uuidString)", directory: dir)
        cleanup.append { try? vault.wipe() }
        return vault
    }

    private func makeBook() throws -> (GroupBook, ChatGroup) {
        let book = GroupBook(vault: makeVault())
        let group = try book.add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        return (book, group)
    }

    private func read(_ text: String, book: GroupBook, group: ChatGroup, room: String = "") throws -> ReadMessage {
        let keys = try XCTUnwrap(try book.keys(for: group, room: room))
        let words = try Composer.compose(text: text, keys: keys)
        return try XCTUnwrap(Receiver.read(words: words, trying: [keys]))
    }

    func testReservationBeforeDispatchDoesNotAllowDuplicateTextToOverwriteOwner() throws {
        let vault = makeVault()
        let book = GroupBook(vault: vault)
        let group = try book.add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        let groups = GroupModel(vault: vault)
        let keys = try XCTUnwrap(groups.keySets().first)
        let message = try read("same reply", book: book, group: group)
        let owner = try XCTUnwrap(groups.trackSend(message, from: keys))
        XCTAssertTrue(groups.holds(message, from: keys))
        XCTAssertNil(groups.trackSend(message, from: keys))
        XCTAssertTrue(groups.isCurrent(owner))
        groups.stopTracking(owner)
        XCTAssertFalse(groups.holds(message, from: keys))
    }

    func testInterruptedRetryDoesNotRepublishAfterRelaunch() throws {
        for retention in [Retention.off, .week] {
            let vault = makeVault()
            let book = GroupBook(vault: vault)
            let group = try book.add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
            try book.setRetention(retention)
            let message = try read("test", book: book, group: group)
            try book.recordSent(message, group: group, room: "", via: "queued", relays: 0)
            let row = try XCTUnwrap(book.queuedMessages(groupID: group.id).first)
            XCTAssertTrue(try book.claimRetry(row, sentID: "sealed"))
            XCTAssertFalse(try book.claimRetry(row, sentID: "another"))
            // Lose all in-memory state before recording acknowledgement.
            let relaunched = GroupModel(vault: vault)
            XCTAssertFalse(relaunched.loadFailed)
            XCTAssertTrue(relaunched.queuedMessages(groupID: group.id).isEmpty)
            XCTAssertNil(relaunched.queuedWire(for: row))
            XCTAssertEqual(relaunched.chatMessages(groupID: group.id).map(\.via), retention == .off ? [] : ["unconfirmed"])
            XCTAssertTrue(try GroupBook(vault: vault).isForgotten(id: "sealed"))
        }
    }

    func testClaimedRetryCanRequeueSettleOrDisappear() throws {
        for result in [0, 1, 2] {
            let (book, group) = try makeBook()
            let message = try read("test", book: book, group: group)
            try book.recordSent(message, group: group, room: "", via: "queued", relays: 0)
            let row = try XCTUnwrap(book.queuedMessages(groupID: group.id).first)
            let delivery = QueuedDelivery(queued: row, sent: message, via: "online-direct", relays: result)
            XCTAssertTrue(try book.claimRetry(row, sentID: delivery.sentID))
            if result == 2 { try book.deleteMessage(id: row.id) }
            XCTAssertNil(try book.finishQueued(delivery))
            let expected: [String?] = result == 2 ? [] : [result == 0 ? "queued" : "online-direct"]
            XCTAssertEqual(try book.messages().map(\.via), expected)
            XCTAssertTrue(try book.messages().allSatisfy { $0.retryID == nil })
        }
    }

    func testLateFailureCannotReleaseANewerRetry() throws {
        let (book, group) = try makeBook()
        let message = try read("test", book: book, group: group)
        try book.recordSent(message, group: group, room: "", via: "queued", relays: 0)
        let row = try XCTUnwrap(book.queuedMessages(groupID: group.id).first)
        let failed = QueuedDelivery(queued: row, sent: message, via: "online-direct", relays: 0)
        XCTAssertTrue(try book.claimRetry(row, sentID: failed.sentID))
        XCTAssertNil(try book.finishQueued(failed))
        XCTAssertTrue(try book.claimRetry(row, sentID: "newer"))

        XCTAssertNil(try book.finishQueued(failed))
        XCTAssertTrue(try book.queuedMessages(groupID: group.id).isEmpty)
        let held = try XCTUnwrap(book.messages().first)
        XCTAssertEqual(held.retryID, "newer")
        XCTAssertEqual(held.via, "unconfirmed")
    }

    // MARK: Duplicates

    func testHearingAMessageAgainIsLabelledWithTheFirstTime() throws {
        let (book, group) = try makeBook()
        let message = try read("need water at north gate", book: book, group: group)
        let first = Date(timeIntervalSince1970: 1_800_000_000)

        XCTAssertEqual(try book.record(message, group: group, room: "", now: first), .new)
        XCTAssertEqual(try book.record(message, group: group, room: "", now: first.addingTimeInterval(600)),
                       .repeated(firstHeard: first))

        let kept = try book.messages()
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(kept[0].timesHeard, 2)
        XCTAssertEqual(kept[0].recordedAt, first)
        XCTAssertEqual(kept[0].text, "need water at north gate")
    }

    /// Opened in Receive: only its fingerprint is kept (repeats), with no words, and marked so Chat leaves it
    /// out. If the same message later comes by chat itself it is a chat message after all, words included.
    func testOpenedInReceiveIsMarkedAndAChatCopyClearsIt() throws {
        let (book, group) = try makeBook()
        let message = try read("need water at north gate", book: book, group: group)
        XCTAssertEqual(try book.record(message, group: group, room: "", opened: true), .new)
        XCTAssertEqual(try book.messages().map(\.isOpenedInReceive), [true])
        XCTAssertEqual(try book.messages().map(\.text), [""], "no words kept from Receive")
        XCTAssertEqual(try book.record(message, group: group, room: "", opened: true), .repeated(firstHeard: try book.messages()[0].recordedAt))
        XCTAssertEqual(try book.messages().map(\.isOpenedInReceive), [true], "heard again in Receive: still kept out of Chat")
        _ = try book.record(message, group: group, room: "")
        XCTAssertEqual(try book.messages().map(\.isOpenedInReceive), [false])
        XCTAssertEqual(try book.messages().map(\.text), ["need water at north gate"])
    }

    func testChatPromotionPersistsAndDuplicateDeliveryDoesNotRewriteIt() throws {
        let vault = makeVault()
        let book = GroupBook(vault: vault)
        let group = try book.add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        let message = try read("go now", book: book, group: group)
        let first = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        try book.record(message, group: group, room: "", opened: true, now: first)
        let groups = GroupModel(vault: vault)
        let keySet = try XCTUnwrap(groups.keySets().first)
        XCTAssertTrue(groups.chatMessages(groupID: group.id).isEmpty)
        XCTAssertEqual(groups.recordChat(message, from: keySet), .repeated(firstHeard: first))
        let rows = try GroupBook(vault: vault).messages()
        XCTAssertEqual(rows.map(\.text), ["go now"])
        XCTAssertEqual(rows.first?.receiptRef, ReadReceipt.ref(of: message, room: ""))
        let stamp = try XCTUnwrap(vault.stamp())
        XCTAssertEqual(groups.recordChat(message, from: keySet), .repeated(firstHeard: first))
        XCTAssertEqual(vault.stamp(), stamp)
        XCTAssertEqual(try GroupBook(vault: vault).messages(), rows)
    }

    /// Stores written before this field existed read as ordinary chat messages.
    func testOlderStoredMessagesAreNotOpened() throws {
        let json = #"{"id":"x","groupID":"\#(UUID().uuidString)","room":"","text":"hi","sentAt":0,"recordedAt":0,"duress":false,"timesHeard":1}"#
        let stored = try JSONDecoder().decode(StoredMessage.self, from: Data(json.utf8))
        XCTAssertFalse(stored.isOpenedInReceive)
    }

    func testLegacyQueueRowDecodesWithoutRelayExclusions() throws {
        let json = #"{"id":"x","groupID":"\#(UUID().uuidString)","room":"","text":"hi","sentAt":0,"recordedAt":0,"duress":false,"timesHeard":1,"outgoing":true,"via":"queued"}"#
        let stored = try JSONDecoder().decode(StoredMessage.self, from: Data(json.utf8))
        XCTAssertTrue(stored.isQueued)
        XCTAssertNil(stored.skippedRelayIDs)
        XCTAssertTrue(stored.skippedRelays(in: ["wss://one.invalid"]).isEmpty)
    }

    func testDifferentMessagesAreNotDuplicates() throws {
        let (book, group) = try makeBook()
        let a = try read("need water at the north gate", book: book, group: group)
        let b = try read("need food at the south gate", book: book, group: group)
        XCTAssertEqual(try book.record(a, group: group, room: ""), .new)
        XCTAssertEqual(try book.record(b, group: group, room: ""), .new)
        XCTAssertEqual(try book.messages().count, 2)
    }

    func testStoredLogDoesNotHoldPlaintextOutsideTheSealedStore() throws {
        let vault = makeVault()
        let book = GroupBook(vault: vault)
        let group = try book.add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        let message = try read("zebra marker sentence", book: book, group: group)
        try book.record(message, group: group, room: "")
        let files = try FileManager.default.contentsOfDirectory(at: vault.storeURL.deletingLastPathComponent(), includingPropertiesForKeys: nil)
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let bytes = try Data(contentsOf: file)
            XCTAssertNil(bytes.range(of: Data("zebra marker".utf8)))
        }
    }

    func testDecodeScreenFlagsASecondHearing() async throws {
        let vault = makeVault()
        let groups = GroupModel(vault: vault)
        let prepared = PreparedGroup(phrase: try Phrase.generate(words: 10))
        try groups.save(name: "Maple", prepared: prepared)
        let decode = DecodeModel(groups: groups)
        decode.refreshKeys()
        let compose = ComposeModel(groups: groups)
        compose.syncGroup()
        compose.text = "move to the bridge"
        XCTAssertTrue(compose.prepareWords())

        for word in compose.words { decode.add(word) }
        guard case .message = decode.outcome else { return XCTFail("not read") }
        XCTAssertNil(decode.heardBefore, "first hearing is new")

        // Undo and retype the last word: the same hearing, not a repeat.
        decode.undo()
        decode.add(try XCTUnwrap(compose.words.last))
        guard case .message = decode.outcome else { return XCTFail("not read again") }
        XCTAssertNil(decode.heardBefore)

        // Start over and hear it again: a repeat.
        decode.clear()
        for word in compose.words { decode.add(word) }
        XCTAssertNotNil(decode.heardBefore)
    }

    // MARK: Rooms

    func testRoomIsolatesMessagesAndKeys() throws {
        let (book, group) = try makeBook()
        let withRoom = try book.addRoom("North", to: group)
        XCTAssertEqual(withRoom.rooms, ["north"])
        XCTAssertEqual(try book.addRoom("north ", to: withRoom).rooms, ["north"], "same room once")

        let main = try XCTUnwrap(try book.keys(for: group))
        let north = try XCTUnwrap(try book.keys(for: group, room: "north"))
        let south = try XCTUnwrap(try book.keys(for: group, room: "south"))
        let words = try Composer.compose(text: "meet at dawn", keys: north)
        XCTAssertEqual(Receiver.read(words: words, trying: [north])?.text, "meet at dawn")
        XCTAssertNil(Receiver.read(words: words, trying: [main]))
        XCTAssertNil(Receiver.read(words: words, trying: [south]))

        let inNorth = try XCTUnwrap(Receiver.read(words: words, trying: [north]))
        let mainMessage = try read("hello main", book: book, group: group)
        try book.record(inNorth, group: withRoom, room: "north")
        try book.record(mainMessage, group: withRoom, room: "")
        XCTAssertEqual(try book.messages(groupID: group.id, room: "north").map(\.text), ["meet at dawn"])
        XCTAssertEqual(try book.messages(groupID: group.id, room: "").map(\.text), ["hello main"])
        XCTAssertEqual(try book.messages().count, 2)
    }

    func testSameWordsInTwoRoomsAreNotDuplicates() throws {
        let (book, group) = try makeBook()
        let room = try book.addRoom("north", to: group)
        let a = try read("hold position", book: book, group: room)
        let b = try read("hold position", book: book, group: room, room: "north")
        XCTAssertEqual(try book.record(a, group: room, room: ""), .new)
        XCTAssertEqual(try book.record(b, group: room, room: "north"), .new)
    }

    func testReceiveReadsRoomMessageAndSendUsesRoom() async throws {
        let vault = makeVault()
        let groups = GroupModel(vault: vault)
        try groups.save(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        groups.addRoom("north", to: try XCTUnwrap(groups.groups.first))
        XCTAssertEqual(groups.groups.first?.rooms, ["north"])

        let compose = ComposeModel(groups: groups)
        compose.syncGroup()
        compose.room = "north"
        compose.text = "room message"
        XCTAssertTrue(compose.prepareWords())
        let decode = DecodeModel(groups: groups)
        decode.refreshKeys()
        for word in compose.words { decode.add(word) }
        guard case .message(let message, _) = decode.outcome else { return XCTFail("room message not read") }
        XCTAssertEqual(message.text, "room message")
        // Receive keeps only a fingerprint (no words), filed under the room it was sealed for.
        XCTAssertEqual(try GroupBook(vault: vault).messages().first?.room, "north")

        // The same words with the default room cannot be read.
        compose.room = ""
        compose.text = "main message"
        XCTAssertTrue(compose.prepareWords())
        decode.clear()
        for word in compose.words { decode.add(word) }
        guard case .message(let main, _) = decode.outcome else { return XCTFail("main not read") }
        XCTAssertEqual(main.text, "main message")
        let stored = try GroupBook(vault: vault).messages()
        XCTAssertEqual(Set(stored.map(\.room)), ["", "north"])
        XCTAssertTrue(stored.allSatisfy { $0.text.isEmpty }, "Receive keeps no words")
    }

    func testLateSendResultCannotQueueOrRestoreADeletedMessage() throws {
        let (book, group) = try makeBook()
        let message = try read("waiting", book: book, group: group)
        try book.recordSent(message, group: group, room: "", via: "online", relays: nil)
        try book.deleteMessage(id: XCTUnwrap(book.messages().first).id)
        try book.recordSent(message, group: group, room: "", via: "queued", relays: 0, finishing: true)
        try book.recordSent(message, group: group, room: "", via: "online-direct", relays: 1, finishing: true)
        XCTAssertTrue(try book.messages().isEmpty)
        XCTAssertTrue(try book.queuedMessages(groupID: group.id).isEmpty)
    }

    func testSendCanRecoverAMissedInitialSaveWithoutChangingAFinishedRoute() throws {
        let (book, group) = try makeBook()
        let message = try read("sent", book: book, group: group)
        try book.recordSent(message, group: group, room: "", via: "online-direct", relays: 1, finishing: true)
        try book.recordSent(message, group: group, room: "", via: "queued", relays: 0, finishing: true)
        let rows = try book.messages()
        XCTAssertEqual(rows.map(\.via), ["online-direct"])
        XCTAssertEqual(rows.first?.relays, 1)
    }

    func testPendingSendDistinguishesHistoryChangeFromExplicitDelete() throws {
        let vault = makeVault()
        let book = GroupBook(vault: vault)
        let group = try book.add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        let groups = GroupModel(vault: vault)
        let keys = try XCTUnwrap(groups.keySets().first)
        let message = try read("waiting", book: book, group: group)
        groups.recordSent(message, from: keys, via: "online", relays: nil)
        let row = try XCTUnwrap(book.messages().first)
        let old = try XCTUnwrap(groups.trackSend(message, from: keys))
        XCTAssertNil(groups.trackSend(message, from: keys), "collision must not replace the current reservation")
        XCTAssertTrue(groups.isCurrent(old))
        groups.stopTracking(old)
        let current = try XCTUnwrap(groups.trackSend(message, from: keys))
        groups.stopTracking(old)
        XCTAssertFalse(groups.isCurrent(old))
        XCTAssertTrue(groups.isCurrent(current))
        XCTAssertFalse(current.purged)
        XCTAssertTrue(groups.setRetention(.off))
        XCTAssertTrue(try book.messages().isEmpty)
        XCTAssertTrue(groups.setRetention(.week))
        XCTAssertTrue(current.purged)
        XCTAssertTrue(groups.isCurrent(current))
        XCTAssertTrue(groups.deleteMessage(row))
        XCTAssertFalse(groups.isCurrent(current))
    }

    func testDeferredFirstSendsRecoverInTheirOwnRoomsAndKeepOnlyWaitingExclusions() throws {
        let vault = makeVault()
        let book = GroupBook(vault: vault)
        let group = try book.add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        try book.addRoom("north", to: group)
        let groups = GroupModel(vault: vault)
        let excluded = "wss://one.invalid/room"
        for keys in groups.keySets() {
            let frame = try Composer.composeNearby(text: "reply", keys: keys.keys, flags: 1, replyTo: ReplyTo(fingerprint: 19))
            let wire = NearbyWire.wire(frame: frame, ttl: 0)
            let message = try XCTUnwrap(Receiver.readNearby(wire: wire, trying: [keys.keys]))
            let send = try XCTUnwrap(groups.trackSend(message, from: keys))
            // One send saved an initial row. The other lost access before either write.
            if keys.room.isEmpty { groups.recordSent(message, from: keys, via: "online", relays: nil) }
            groups.settleSend(send, message: message, from: keys, wire: wire,
                              via: keys.room.isEmpty ? "online-direct" : "queued", relays: keys.room.isEmpty ? 2 : 0,
                              skipping: [excluded], canSave: false)
            XCTAssertTrue(groups.isPendingSend(message, from: keys))
            XCTAssertTrue(groups.holds(message, from: keys))
        }
        XCTAssertEqual(try book.messages().map(\.via), ["online"])
        groups.reload()
        XCTAssertTrue(groups.retryPendingSends())
        XCTAssertTrue(groups.retryPendingSends())
        let rows = try GroupBook(vault: vault).messages()
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.isOutgoing && $0.text == "reply" && $0.duress && $0.replyTo == 19 })
        let accepted = try XCTUnwrap(rows.first { $0.room.isEmpty })
        XCTAssertEqual(accepted.via, "online-direct")
        XCTAssertEqual(accepted.relays, 2)
        XCTAssertNil(accepted.skippedRelayIDs)
        let waiting = try XCTUnwrap(rows.first { $0.room == "north" })
        XCTAssertTrue(waiting.isQueued)
        XCTAssertEqual(waiting.skippedRelays(in: [excluded]), [excluded])
    }

    func testHistoryOffCancelsDeferredHistoryButKeepsARejectedSendUntilDeleted() throws {
        let vault = makeVault()
        let book = GroupBook(vault: vault)
        try book.add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        let groups = GroupModel(vault: vault)
        let keys = try XCTUnwrap(groups.keySets().first)
        for via in ["radio", "queued"] {
            let wire = NearbyWire.wire(frame: try Composer.composeNearby(text: via, keys: keys.keys), ttl: 0)
            let message = try XCTUnwrap(Receiver.readNearby(wire: wire, trying: [keys.keys]))
            let send = try XCTUnwrap(groups.trackSend(message, from: keys))
            groups.recordSent(message, from: keys, via: "online", relays: nil)
            groups.settleSend(send, message: message, from: keys, wire: wire, via: via, relays: 0, skipping: [], canSave: false)
        }
        XCTAssertTrue(groups.setRetention(.off))
        XCTAssertTrue(groups.setRetention(.week))
        XCTAssertTrue(groups.retryPendingSends())
        XCTAssertEqual(try book.messages().map(\.text), ["queued"])
        let row = try XCTUnwrap(book.messages().first)
        XCTAssertTrue(row.isQueued)
        XCTAssertTrue(groups.deleteMessage(row))
        XCTAssertTrue(groups.retryPendingSends())
        XCTAssertTrue(try book.messages().isEmpty)
    }

    func testDeleteBeforeRetryCancelsLocalSaveAndReservesTheIdentity() throws {
        let vault = makeVault()
        let book = GroupBook(vault: vault)
        try book.add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        let groups = GroupModel(vault: vault)
        let keys = try XCTUnwrap(groups.keySets().first)
        let frame = try Composer.composeNearby(text: "yes", keys: keys.keys)
        let wire = NearbyWire.wire(frame: frame, ttl: 0)
        let message = try XCTUnwrap(Receiver.readNearby(wire: wire, trying: [keys.keys]))
        XCTAssertFalse(groups.holds(message, from: keys))
        let send = try XCTUnwrap(groups.trackSend(message, from: keys))
        groups.recordSent(message, from: keys, via: "online", relays: nil)
        groups.settleSend(send, message: message, from: keys, wire: wire, via: "queued", relays: 0, skipping: [], canSave: false)
        XCTAssertTrue(groups.deleteMessage(try XCTUnwrap(book.messages().first)))
        XCTAssertFalse(groups.isPendingSend(message, from: keys))
        XCTAssertTrue(groups.holds(message, from: keys))
        XCTAssertTrue(groups.retryPendingSends())
        XCTAssertTrue(try book.messages().isEmpty)
    }

    func testExpiredFirstSendStaysGoneAfterReopening() throws {
        let (book, group) = try makeBook()
        let message = try read("waiting", book: book, group: group)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let end = start.addingTimeInterval(86_400)
        try book.setRetention(.day, now: start)
        try book.recordSent(message, group: group, room: "", via: "online", relays: nil, now: start)
        let id = try XCTUnwrap(book.messages().first?.id)
        try book.recordSent(message, group: group, room: "", via: "queued", relays: 0, finishing: true, now: end)
        book.dropCache()
        XCTAssertTrue(try book.messages().isEmpty)
        XCTAssertTrue(try book.isForgotten(id: id, now: end))
    }

    // MARK: Queued sends

    func testOnlyWaitingRowsRememberSkippedRelaysAfterReopening() throws {
        let vault = makeVault()
        let book = GroupBook(vault: vault)
        let group = try book.add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        let value = try read("waiting", book: book, group: group)
        let skipped = "wss://one.invalid/path"
        let allowed = "wss://one.invalid/other"
        let exclusions = StoredMessage.exclusions([skipped], groupID: group.id)
        try book.recordSent(value, group: group, room: "", via: "online", relays: nil, skippedRelayIDs: exclusions)
        XCTAssertNil(try book.messages().first?.skippedRelayIDs)
        try book.recordSent(value, group: group, room: "", via: "queued", relays: 0, finishing: true, skippedRelayIDs: exclusions)
        let queued = try XCTUnwrap(GroupBook(vault: vault).messages().first)
        XCTAssertEqual(queued.skippedRelays(in: [skipped, allowed]), [skipped])
        XCTAssertTrue(queued.skippedRelays(in: [allowed]).isEmpty)
        let encoded = String(decoding: try JSONEncoder().encode(queued), as: UTF8.self)
        XCTAssertFalse(encoded.contains("one.invalid"))
        var otherGroup = queued
        otherGroup.groupID = UUID()
        otherGroup.skippedRelayIDs = StoredMessage.exclusions([skipped], groupID: otherGroup.groupID)
        XCTAssertNotEqual(queued.skippedRelayIDs, otherGroup.skippedRelayIDs)
        let delivery = QueuedDelivery(queued: queued, sent: value, via: "online-direct", relays: 1)
        XCTAssertNil(try book.finishQueued(delivery))
        let sent = try XCTUnwrap(GroupBook(vault: vault).messages().first)
        XCTAssertNil(sent.skippedRelayIDs)
        XCTAssertFalse(sent.isQueued)
    }

    /// Control the identity while holding the text and five-minute send slot constant.
    private func reply(salt: UInt8, at time: Date, keys: Keys) throws -> ReadMessage {
        let body = WordCodec.pad(try TextCodec.encode("yes"), tagBits: QRTransport.tagBits)
        let frame = try Frame.seal(body: body, sentAt: time, keys: keys, tagBits: QRTransport.tagBits, salt: salt)
        return try XCTUnwrap(Receiver.readTone(payload: Data(frame.bits.bytes), trying: [keys]))
    }

    func testEarlyReceiptForResealedRetryCanBeAppliedOnceAfterDelivery() throws {
        let vault = makeVault()
        let book = GroupBook(vault: vault)
        let group = try book.add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        try book.setReceipts(true, for: group.id)
        let reader = try XCTUnwrap(book.receiptSetting(for: group.id)).reader &+ 1
        let groups = GroupModel(vault: vault)
        let keySet = try XCTUnwrap(groups.keySets().first)
        let now = Date()
        let earlier = try reply(salt: 1, at: now, keys: keySet.keys)
        let waiting = try reply(salt: 2, at: now, keys: keySet.keys)
        let sent = try reply(salt: 3, at: now, keys: keySet.keys)
        try book.recordSent(earlier, group: group, room: "", via: "online-direct", relays: 1)
        try book.recordSent(waiting, group: group, room: "", via: "queued", relays: nil)
        let row = try XCTUnwrap(book.queuedMessages(groupID: group.id).first)
        let pending = try XCTUnwrap(groups.trackSend(sent, groupID: group.id, room: row.room))
        XCTAssertTrue(groups.isPendingSend(sent, from: keySet))
        let refs = [earlier, sent].map { ReadReceipt.ref(of: $0, room: "") }
        let wire = try ReadReceipt.wire(reader: reader, refs: refs, keys: keySet.keys.receiptKeys)
        let receipt = try XCTUnwrap(ReadReceipt.open(wire: wire, trying: [keySet.keys.receiptKeys]))
        XCTAssertFalse(groups.applyReceipt(receipt, groupID: group.id), "keep this batch until the retry has its final reference")
        groups.stopTracking(pending)
        let delivery = QueuedDelivery(queued: row, sent: sent, via: "online-direct", relays: 1)
        XCTAssertNil(try groups.finishQueued(delivery))
        XCTAssertTrue(groups.applyReceipt(receipt, groupID: group.id))
        XCTAssertTrue(groups.applyReceipt(receipt, groupID: group.id))
        let rows = try GroupBook(vault: vault).messages()
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.isOutgoing && $0.readBy == [reader] })
        XCTAssertEqual(Set(rows.compactMap(\.receiptRef)), Set(refs))
    }

    func testQueueScanMatchesChatOrderInOneGroupIncludingTiedTimes() throws {
        let vault = makeVault()
        let book = GroupBook(vault: vault)
        let first = try book.add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        let second = try book.add(name: "Pine", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        let t = Date()
        for (text, group, route, offset) in [
            ("last", first, "queued", 2), ("sent", first, "online-direct", 0),
            ("other", second, "queued", 1), ("first", first, "queued", 0),
            ("same time", first, "queued", 0)
        ] {
            let message = try read(text, book: book, group: group)
            try book.recordSent(message, group: group, room: "", via: route, relays: nil, now: t.addingTimeInterval(Double(offset)))
        }
        try book.record(try read("received", book: book, group: first), group: first, room: "", chat: true)
        let rows = try book.queuedMessages(groupID: first.id)
        let model = GroupModel(vault: vault)
        XCTAssertEqual(rows, model.chatMessages(groupID: first.id).filter(\.isQueued))
        XCTAssertEqual(rows.map(\.text), ["first", "same time", "last"])
        XCTAssertEqual(try book.queuedMessages(groupID: second.id).map(\.text), ["other"])
        XCTAssertTrue(try book.queuedMessages(groupID: UUID()).isEmpty)
    }

    func testQueuedDeliveryDoesNotRestoreADeletedMessage() throws {
        let (book, group) = try makeBook()
        let keys = try XCTUnwrap(book.keys(for: group))
        let t = Date()
        let message = try reply(salt: 1, at: t, keys: keys)
        try book.recordSent(message, group: group, room: "", via: "queued", relays: nil)
        let row = try XCTUnwrap(book.messages().first)
        XCTAssertTrue(try book.isQueued(row))
        try book.deleteMessage(id: row.id)
        XCTAssertFalse(try book.isQueued(row))
        let sent = try reply(salt: 2, at: t, keys: keys)
        let result = QueuedDelivery(queued: row, sent: sent, via: "online-direct", relays: 1)
        XCTAssertNotEqual(row.id, result.sentID)
        XCTAssertFalse(try book.isForgotten(id: result.sentID))
        XCTAssertNil(try book.finishQueued(result))
        XCTAssertTrue(try book.messages().isEmpty)
        XCTAssertTrue(try book.isForgotten(id: row.id))
        XCTAssertTrue(try book.isForgotten(id: result.sentID))
    }

    func testAcknowledgingAnExpiredQueuePersistsExpiryEvenWithTheSameIdentity() throws {
        let vault = makeVault()
        let book = GroupBook(vault: vault)
        let group = try book.add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let end = start.addingTimeInterval(86_400)
        try book.setRetention(.day, now: start)
        let message = try read("waiting", book: book, group: group)
        try book.recordSent(message, group: group, room: "", via: "queued", relays: nil, now: start)
        let row = try XCTUnwrap(book.messages().first)
        XCTAssertTrue(try book.isQueued(row, now: end.addingTimeInterval(-1)))
        XCTAssertFalse(try book.isQueued(row, now: end))
        let result = QueuedDelivery(queued: row, sent: message, via: "online-direct", relays: 1, now: end)
        XCTAssertNil(try book.finishQueued(result, now: end))
        let reopened = GroupBook(vault: vault)
        XCTAssertTrue(try reopened.messages().isEmpty)
        XCTAssertTrue(try reopened.isForgotten(id: result.sentID, now: end))
    }

    func testQueuedDeliveryRespectsTheCurrentRetentionAndSettlesOnce() throws {
        for period in [Retention.week, .off] {
            let (book, group) = try makeBook()
            let message = try read("waiting", book: book, group: group, room: "north")
            try book.recordSent(message, group: group, room: "north", via: "queued", relays: nil)
            let queued = try XCTUnwrap(book.messages().first)
            let result = QueuedDelivery(queued: queued, sent: message, via: "online-tor", relays: 2)
            try book.setRetention(period)
            let transient = try book.finishQueued(result)
            XCTAssertNil(try book.finishQueued(result))
            let history = try book.messages()
            XCTAssertEqual(history.count, period == .off ? 0 : 1)
            XCTAssertEqual(transient != nil, period == .off)
            let row = try XCTUnwrap(transient ?? history.first)
            XCTAssertFalse(row.isQueued)
            XCTAssertEqual(row.via, "online-tor")
            XCTAssertEqual(row.relays, 2)
            XCTAssertEqual(row.text, "waiting")
            XCTAssertEqual(row.room, "north")
            XCTAssertEqual(row.receiptRef, ReadReceipt.ref(of: message, room: "north"))
            XCTAssertEqual(try book.isForgotten(id: result.sentID), period == .off)
        }
    }

    func testRepeatedRepliesDoNotReplaceAnotherWaitingRow() throws {
        let (book, group) = try makeBook()
        let keys = try XCTUnwrap(book.keys(for: group))
        let t = Date()
        let a = try reply(salt: 1, at: t, keys: keys), b = try reply(salt: 2, at: t, keys: keys)
        try book.recordSent(a, group: group, room: "", via: "queued", relays: nil)
        let first = try XCTUnwrap(book.messages().first)
        let accepted = QueuedDelivery(queued: first, sent: b, via: "online-direct", relays: 1)
        XCTAssertTrue(try book.canReplace(first, withID: accepted.sentID))
        // Another reply claimed that identity during publish.
        try book.recordSent(b, group: group, room: "", via: "queued", relays: nil)
        XCTAssertFalse(try book.canReplace(first, withID: accepted.sentID))
        XCTAssertNil(try book.finishQueued(accepted))
        let rows = try book.messages()
        XCTAssertEqual(Set(rows.map(\.id)), [first.id, accepted.sentID])
        XCTAssertEqual(rows.filter(\.isQueued).map(\.id), [accepted.sentID])
        XCTAssertEqual(rows.first { $0.id == first.id }?.receiptRef, accepted.receiptRef)
        try book.deleteMessage(id: accepted.sentID)
        XCTAssertFalse(try book.canReplace(first, withID: accepted.sentID), "a deleted identity still blocks reuse")
    }

    // MARK: Retention

    func testHistoryOffAfterClockRollbackKeepsOnlyPendingDelivery() {
        let recorded = Date(timeIntervalSince1970: 1_800_000_000)
        let now = recorded.addingTimeInterval(-3600)
        var row = StoredMessage(id: "sample", groupID: UUID(), room: "", text: "sample",
                                sentAt: recorded, recordedAt: recorded, repairedWord: nil, duress: false, timesHeard: 1)
        XCTAssertTrue(Retention.off.expires(row, at: now))
        XCTAssertFalse(Retention.day.expires(row, at: now))
        row.outgoing = true
        row.via = "online"
        XCTAssertTrue(Retention.off.expires(row, at: now))
        for state in ["queued", "unconfirmed"] {
            row.via = state
            XCTAssertFalse(Retention.off.expires(row, at: now))
        }
    }

    func testRetentionPurgesOnSchedule() throws {
        let (book, group) = try makeBook()
        let message = try read("old news", book: book, group: group)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(try book.retention(), .week, "default is 7 days")
        try book.record(message, group: group, room: "", now: t0)

        XCTAssertEqual(try book.purgeExpired(now: t0.addingTimeInterval(7 * 86_400 - 1)), 0)
        XCTAssertEqual(try book.messages().count, 1)
        XCTAssertEqual(try book.purgeExpired(now: t0.addingTimeInterval(7 * 86_400)), 1)
        XCTAssertTrue(try book.messages().isEmpty)
        // Forgotten, so hearing it again is new.
        XCTAssertEqual(try book.record(message, group: group, room: "", now: t0.addingTimeInterval(8 * 86_400)), .new)
    }

    func testRecordingAlsoPurges() throws {
        let (book, group) = try makeBook()
        let old = try read("first message from the bridge", book: book, group: group)
        let fresh = try read("second message from the gate", book: book, group: group)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        try book.record(old, group: group, room: "", now: t0)
        try book.record(fresh, group: group, room: "", now: t0.addingTimeInterval(10 * 86_400))
        XCTAssertEqual(try book.messages().map(\.text), ["second message from the gate"])
    }

    func testShorterRetentionPurgesAtOnceAndOffKeepsNothing() throws {
        let (book, group) = try makeBook()
        let a = try read("keep a day", book: book, group: group)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        try book.record(a, group: group, room: "", now: t0)

        try book.setRetention(.day, now: t0.addingTimeInterval(2 * 86_400))
        XCTAssertTrue(try book.messages().isEmpty)
        XCTAssertEqual(try book.retention(), .day)

        try book.setRetention(.off, now: t0)
        let b = try read("not kept", book: book, group: group)
        XCTAssertEqual(try book.record(b, group: group, room: "", now: t0), .new)
        XCTAssertEqual(try book.record(b, group: group, room: "", now: t0), .new, "off cannot tell a repeat")
        XCTAssertTrue(try book.messages().isEmpty)
    }

    func testForeverNeverPurges() throws {
        let (book, group) = try makeBook()
        try book.setRetention(.forever)
        let message = try read("we are still here at the bridge", book: book, group: group)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        try book.record(message, group: group, room: "", now: t0)
        XCTAssertEqual(try book.purgeExpired(now: t0.addingTimeInterval(3650 * 86_400)), 0)
        XCTAssertEqual(try book.messages().count, 1)
    }

    func testRetentionAndMessagesSurviveANewBookOnTheSameVault() throws {
        let vault = makeVault()
        let book = GroupBook(vault: vault)
        let group = try book.add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        try book.setRetention(.month)
        try book.record(try read("persisted", book: book, group: group), group: group, room: "")
        let reopened = GroupBook(vault: vault)
        XCTAssertEqual(try reopened.retention(), .month)
        XCTAssertEqual(try reopened.messages().map(\.text), ["persisted"])
    }

    func testGroupModelLoadsRetentionBeforeSettingsAndRefreshesChat() throws {
        let vault = makeVault()
        let book = GroupBook(vault: vault)
        let group = try book.add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        try book.setRetention(.forever)
        let groups = GroupModel(vault: vault)
        XCTAssertEqual(groups.retention, .forever)
        let message = try read("saved", book: book, group: group)
        let queued = try read("waiting", book: book, group: group)
        try book.record(message, group: group, room: "", chat: true)
        try book.recordSent(queued, group: group, room: "", via: "queued", relays: nil)
        let before = groups.chatVersion
        XCTAssertTrue(groups.setRetention(.off))
        XCTAssertGreaterThan(groups.chatVersion, before)
        XCTAssertEqual(groups.chatMessages(groupID: group.id).map(\.text), ["waiting"])
        XCTAssertEqual(GroupModel(vault: vault).retention, .off)
        try book.setRetention(.month)
        groups.reload()
        XCTAssertEqual(groups.retention, .month)
    }

    func testExpiryRefreshesAnOpenChatOnlyIfItRemovedSomething() throws {
        let vault = makeVault()
        let book = GroupBook(vault: vault)
        let group = try book.add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
        let groups = GroupModel(vault: vault)
        let old = try read("expired", book: book, group: group)
        try book.record(old, group: group, room: "", chat: true, now: Date().addingTimeInterval(-8 * 86_400))
        let before = groups.chatVersion
        groups.purgeExpired()
        XCTAssertTrue(groups.chatMessages(groupID: group.id).isEmpty)
        XCTAssertGreaterThan(groups.chatVersion, before)
        let after = groups.chatVersion
        groups.purgeExpired()
        XCTAssertEqual(groups.chatVersion, after)
    }
}
