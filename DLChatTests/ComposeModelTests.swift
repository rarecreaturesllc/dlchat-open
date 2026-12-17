import DLCore
import SwiftUI
import XCTest
@testable import DLChat

@MainActor
final class ComposeModelTests: XCTestCase {
    private var cleanup: [() -> Void] = []

    override func tearDown() {
        cleanup.forEach { $0() }
        cleanup = []
    }

    private func makeVault() -> Vault {
        let dir = FileManager.default.temporaryDirectory.appending(path: "dlchat-compose-\(UUID().uuidString)", directoryHint: .isDirectory)
        let vault = Vault(service: "app.dlchat.tests.\(UUID().uuidString)", directory: dir)
        cleanup.append { try? vault.wipe() }
        return vault
    }

    private func addGroup(_ vault: Vault) throws {
        _ = try GroupBook(vault: vault).add(name: "Maple", prepared: PreparedGroup(phrase: try Phrase.generate(words: 10)))
    }

    /// the owner's rule: if the app crashes or is killed, nothing typed in Send remains.
    func testDraftDoesNotSurviveRelaunch() throws {
        let vault = makeVault()
        try addGroup(vault)

        let first = ComposeModel(groups: GroupModel(vault: vault))
        first.syncGroup()
        first.text = "need water at north gate"
        first.flush()
        XCTAssertEqual(first.text, "need water at north gate")

        // A new model on the same vault is what a killed and relaunched app builds.
        let second = ComposeModel(groups: GroupModel(vault: vault))
        second.syncGroup()
        XCTAssertEqual(second.text, "")
        XCTAssertEqual(second.count, 0)
        let id = try XCTUnwrap(try GroupBook(vault: vault).groups().first?.id)
        XCTAssertEqual(try GroupBook(vault: vault).draft(for: id), "", "no draft reaches the store")
    }

    /// Builds up to 15 saved drafts in the store; the first launch of this build erases them.
    func testDraftSavedByAnOlderBuildIsErasedAtLaunch() throws {
        let vault = makeVault()
        try addGroup(vault)
        let book = GroupBook(vault: vault)
        let id = try XCTUnwrap(try book.groups().first?.id)
        try book.setDraft("left by build 15", for: id)
        try book.setDraft("typed before a group", for: nil)

        let compose = ComposeModel(groups: GroupModel(vault: vault))
        compose.syncGroup()

        XCTAssertEqual(compose.text, "")
        XCTAssertEqual(try book.draft(for: id), "")
        XCTAssertEqual(try book.draft(for: nil), "")
    }

    func testDraftIsKeptWhenSwitchingGroups() throws {
        let vault = makeVault()
        try addGroup(vault)
        try addGroup(vault)
        let model = GroupModel(vault: vault)
        let compose = ComposeModel(groups: model)
        compose.syncGroup()
        compose.text = "meet at the old barn"

        model.setActive(try XCTUnwrap(model.groups.last))
        compose.syncGroup()
        XCTAssertEqual(compose.text, "")
        model.setActive(try XCTUnwrap(model.groups.first))
        compose.syncGroup()
        XCTAssertEqual(compose.text, "meet at the old barn")
    }

    func testDraftIsPerGroupAndNotInTheStoreInPlaintext() throws {
        let vault = makeVault()
        try addGroup(vault)
        let model = ComposeModel(groups: GroupModel(vault: vault))
        model.syncGroup()
        model.text = "marker plaintext zebra"
        model.flush()
        let file = try Data(contentsOf: vault.storeURL)
        XCTAssertNil(file.range(of: Data("zebra".utf8)))
        XCTAssertEqual(try GroupBook(vault: vault).draft(for: nil), "")
    }

    func testTextTypedBeforeAnyGroupMovesToTheFirstGroup() throws {
        let vault = makeVault()
        let groups = GroupModel(vault: vault)
        let model = ComposeModel(groups: groups)
        model.syncGroup()
        model.text = "meet at the church"
        model.flush()

        try addGroup(vault)
        groups.reload()
        model.syncGroup()
        XCTAssertEqual(model.text, "meet at the church")
        XCTAssertEqual(groups.draft(for: groups.groups.first?.id), "meet at the church")
        XCTAssertEqual(groups.draft(for: nil), "")
    }

    func testRemovingTheActiveGroupDoesNotWriteItsDraftBack() throws {
        let vault = makeVault()
        try addGroup(vault)
        try addGroup(vault)
        let model = GroupModel(vault: vault)
        let compose = ComposeModel(groups: model)
        compose.syncGroup()
        let removed = try XCTUnwrap(model.activeGroup)
        compose.text = "meet at the old barn"
        compose.flush()

        XCTAssertTrue(model.remove(removed))
        compose.syncGroup()

        XCTAssertEqual(compose.text, "")
        XCTAssertEqual(model.draft(for: removed.id), "", "the removed group's draft stays erased")
    }

    func testSwitchingGroupsClearsTheRoom() throws {
        let vault = makeVault()
        try addGroup(vault)
        try addGroup(vault)
        let model = GroupModel(vault: vault)
        let compose = ComposeModel(groups: model)
        compose.syncGroup()
        compose.room = "north"

        model.setActive(try XCTUnwrap(model.groups.last))
        compose.syncGroup()

        XCTAssertEqual(compose.room, "")
    }

    func testAddingAGroupKeepsDrafts() throws {
        let vault = makeVault()
        try addGroup(vault)
        let book = GroupBook(vault: vault)
        let id = try XCTUnwrap(try book.groups().first?.id)
        try book.setDraft("keep me", for: id)
        try addGroup(vault)
        XCTAssertEqual(try book.draft(for: id), "keep me")
    }

    func testPrepareWordsMatchesCountAndOpensWithGroupKeys() throws {
        let vault = makeVault()
        try addGroup(vault)
        let groups = GroupModel(vault: vault)
        let model = ComposeModel(groups: groups)
        model.syncGroup()
        model.text = "doctor needed at the smith house now"
        XCTAssertTrue(model.prepareWords())
        XCTAssertEqual(model.words.count, model.count)

        let keys = try XCTUnwrap(try groups.keys(for: XCTUnwrap(groups.groups.first)))
        let opened = try XCTUnwrap(Frame.open(try WordCodec.decode(model.words), tagBits: 64, trying: [keys]))
        XCTAssertEqual(try TextCodec.decode(opened.body), "doctor needed at the smith house now")
    }

    func testNoGroupOrEmptyTextGivesAMessageNotWords() throws {
        let model = ComposeModel(groups: GroupModel(vault: makeVault()))
        model.syncGroup()
        model.text = "hello"
        XCTAssertFalse(model.prepareWords())
        XCTAssertNotNil(model.problem)
        XCTAssertTrue(model.words.isEmpty)
    }

    /// Voice typing writes the text it heard back into the box after Send empties it. That echo is
    /// dropped, and the emptied box is what gets saved as the draft.
    func testSentTextWrittenBackByVoiceTypingIsDropped() async throws {
        let vault = makeVault()
        try addGroup(vault)
        let groups = GroupModel(vault: vault)
        let model = ComposeModel(groups: groups)
        model.syncGroup()
        model.text = "meet at the bridge"
        model.flush()
        model.sent()
        XCTAssertEqual(model.text, "")

        model.text = "meet at the bridge"  // dictation's write-back
        XCTAssertEqual(model.text, "")
        XCTAssertEqual(model.count, 0)
        model.text = "meet at the bridge "  // with the space dictation adds
        XCTAssertEqual(model.text, "")

        // Something new is typed as usual.
        model.text = "meet at the gate"
        XCTAssertEqual(model.text, "meet at the gate")
        model.text = ""
        try await Task.sleep(for: .milliseconds(600))  // past the draft autosave
        XCTAssertEqual(ComposeModel(groups: GroupModel(vault: vault)).draftAfterSync, "")
    }

    func testPostingToAnotherGroupKeepsItsMatchingDraft() throws {
        let vault = makeVault()
        try addGroup(vault)
        try addGroup(vault)
        let groups = GroupModel(vault: vault)
        let compose = ComposeModel(groups: groups)
        compose.syncGroup()
        let target = try XCTUnwrap(groups.activeGroup)
        let source = try XCTUnwrap(groups.groups.first { $0.id != target.id })
        compose.text = "  check in "
        groups.setActive(source)
        compose.syncGroup()
        compose.text = "check in"

        // Send posts to the chosen chat, then immediately opens that group's draft.
        compose.sent()
        groups.setActive(target)
        compose.syncGroup()
        XCTAssertEqual(compose.text, "  check in ")
        XCTAssertEqual(compose.count, Composer.wordCount(text: "check in"))
        compose.text += " "
        compose.flush()
        XCTAssertEqual(groups.draft(for: target.id), "  check in  ")
        XCTAssertEqual(groups.draft(for: source.id), "")
        groups.setActive(source)
        compose.syncGroup()
        groups.setActive(target)
        compose.syncGroup()
        XCTAssertEqual(compose.text, "  check in  ")
    }

    func testLateDictationDoesNotEraseTheNextDraft() throws {
        let vault = makeVault()
        try addGroup(vault)
        try addGroup(vault)
        let groups = GroupModel(vault: vault)
        let compose = ComposeModel(groups: groups)
        compose.syncGroup()
        let target = try XCTUnwrap(groups.activeGroup)
        let source = try XCTUnwrap(groups.groups.first { $0.id != target.id })
        compose.text = "waiting here"
        groups.setActive(source)
        compose.syncGroup()
        compose.text = "sent"
        compose.sent()
        compose.text = "new text"
        compose.text = "sent "
        XCTAssertEqual(compose.text, "new text")
        groups.setActive(target)
        compose.syncGroup()
        compose.text = "sent"
        XCTAssertEqual(compose.text, "waiting here")
        XCTAssertEqual(compose.count, Composer.wordCount(text: "waiting here"))
        compose.flush()
        XCTAssertEqual(groups.draft(for: target.id), "waiting here")
        XCTAssertEqual(groups.draft(for: source.id), "new text")
    }

    func testLateDictationDoesNotEnterAnEmptyGroup() throws {
        let vault = makeVault()
        try addGroup(vault)
        try addGroup(vault)
        let groups = GroupModel(vault: vault)
        let compose = ComposeModel(groups: groups)
        compose.syncGroup()
        let target = try XCTUnwrap(groups.groups.first { $0.id != groups.activeGroup?.id })
        compose.text = "new text"
        compose.sent()
        groups.setActive(target)
        compose.syncGroup()
        compose.text = "new text "
        XCTAssertEqual(compose.text, "")
        XCTAssertEqual(compose.count, 0)
    }

    func testDiscardForgetsTheLastSentText() {
        let compose = ComposeModel(groups: GroupModel(vault: makeVault()))
        compose.syncGroup()
        compose.text = "hello"
        compose.sent()
        compose.discard()
        compose.syncGroup()
        compose.text = "hello"
        XCTAssertEqual(compose.text, "hello")
    }

    func testSendKeepsWordAndNumberBoundariesAcrossPastedLines() throws {
        let compose = ComposeModel(groups: GroupModel(vault: makeVault()))
        compose.syncGroup()
        for separator in ["\n", "\r", "\r\n", "\n\n", "\u{2028}", "\u{2029}"] {
            let pasted = "gate 12\(separator)34 people\(separator)on foot"
            compose.text = ""
            XCTAssertTrue(compose.editSendText(pasted, for: compose.sendFieldID))
            XCTAssertEqual(compose.text, "gate 12 34 people on foot")
            XCTAssertEqual(compose.count, Composer.wordCount(text: compose.text))
            XCTAssertEqual(try TextCodec.encode(compose.text), try TextCodec.encode(pasted))
        }
        compose.text = "123456"
        XCTAssertTrue(compose.editSendText("12\n34\n56", for: compose.sendFieldID))
        XCTAssertEqual(compose.text, "12 34 56")
    }

    func testSendReturnKeepsTheExistingTextAndIgnoresStaleEdits() {
        let compose = ComposeModel(groups: GroupModel(vault: makeVault()))
        compose.syncGroup()
        compose.text = "gate 42"
        for edit in ["\ngate 42", "gate 4\n2", "gate 42\n", "gate \n", "\n"] {
            XCTAssertTrue(compose.editSendText(edit, for: compose.sendFieldID))
            XCTAssertEqual(compose.text, "gate 42")
        }
        XCTAssertFalse(compose.editSendText("gate 42", for: compose.sendFieldID))
        XCTAssertFalse(compose.editSendText("previous\ndraft", for: UUID()))
        XCTAssertEqual(compose.text, "gate 42")
    }

    func testSendLeavesExistingChatLineBreaksAlone() {
        let compose = ComposeModel(groups: GroupModel(vault: makeVault()))
        compose.syncGroup()
        compose.text = "gate 12\n34"
        XCTAssertFalse(compose.editSendText("gate 12\n34!", for: compose.sendFieldID))
        XCTAssertEqual(compose.text, "gate 12\n34!")
        XCTAssertTrue(compose.editSendText("gate 12\n34!\n", for: compose.sendFieldID))
        XCTAssertEqual(compose.text, "gate 12\n34!")
    }

    func testSendBeforeFirstGroupAndAfterDiscardIgnoresTheOldField() {
        let compose = ComposeModel(groups: GroupModel(vault: makeVault()))
        let old = compose.sendFieldID
        XCTAssertFalse(compose.editSendText("early input", for: old))
        compose.syncGroup()
        XCTAssertEqual(compose.text, "early input")
        compose.discard()
        XCTAssertFalse(compose.editSendText("stale", for: old))
        XCTAssertEqual(compose.text, "")
        let fresh = compose.sendFieldID
        XCTAssertFalse(compose.editSendText("new", for: fresh))
        XCTAssertFalse(compose.editSendText("stale", for: old))
        XCTAssertEqual(compose.text, "new")
    }

    func testChatAndSendIgnoreEditsAfterLeavingTheField() {
        let compose = ComposeModel(groups: GroupModel(vault: makeVault()))
        let send = compose.sendFieldID
        XCTAssertFalse(compose.editSendText("first draft", for: send))
        compose.retireField()
        let chat = compose.sendFieldID
        XCTAssertEqual(compose.text, "first draft")
        compose.editChatText("new\nline", for: chat)
        XCTAssertFalse(compose.editSendText("stale\npaste", for: send))
        XCTAssertEqual(compose.text, "new\nline")
        compose.sent()
        compose.editChatText("revised after posting", for: chat)
        XCTAssertTrue(compose.text.isEmpty)
        let nextChat = compose.sendFieldID
        compose.editChatText("new draft", for: nextChat)
        compose.retireField()
        compose.editChatText("stale", for: nextChat)
        XCTAssertEqual(compose.text, "new draft")
        XCTAssertEqual(compose.count, Composer.wordCount(text: "new draft"))
    }

    func testChatCannotOverwriteAnotherGroupsDraft() throws {
        let vault = makeVault()
        try addGroup(vault)
        try addGroup(vault)
        let groups = GroupModel(vault: vault)
        let compose = ComposeModel(groups: groups)
        compose.syncGroup()
        let a = try XCTUnwrap(groups.activeGroup)
        let b = try XCTUnwrap(groups.groups.first { $0.id != a.id })
        let first = compose.sendFieldID
        compose.editChatText("A", for: first)
        groups.setActive(b)
        compose.editChatText("late before sync", for: first)
        compose.syncGroup()
        let other = compose.sendFieldID
        compose.editChatText("B", for: other)
        compose.editChatText("late after sync", for: first)
        groups.setActive(a)
        compose.syncGroup()
        compose.editChatText("previous visit", for: first)
        compose.editChatText("other group", for: other)
        XCTAssertEqual(compose.text, "A")
        XCTAssertEqual(groups.draft(for: b.id), "B")
        let last = compose.sendFieldID
        compose.discard()
        compose.editChatText("late after discard", for: last)
        XCTAssertTrue(compose.text.isEmpty)
    }

    func testDirectAndMeshKeepNewDraftWhenAnOldKeyboardWritesBack() {
        var draft = ChatDraft()
        let binding = Binding(get: { draft }, set: { draft = $0 })
        let first = draft.field
        let keyboard = binding[field: first]
        keyboard.wrappedValue = "yes"
        draft.sent()
        let second = draft.field
        draft[field: second] = " yes "
        XCTAssertTrue(draft.text.isEmpty)
        draft[field: second] = "new\nmessage"
        draft[field: second] = "yes\n"
        keyboard.wrappedValue = "revised old message"
        XCTAssertEqual(draft.text, "new\nmessage")
        XCTAssertTrue(draft[field: first].isEmpty)
        draft.sent()
        draft[field: second] = "late"
        XCTAssertTrue(draft.text.isEmpty)
        draft[field: draft.field] = "🚲 café"
        XCTAssertEqual(draft.text.utf8.count, 10)
    }

    func testTypingANewMessageCanPassThroughThePreviousText() {
        let compose = ComposeModel(groups: GroupModel(vault: makeVault()))
        compose.syncGroup()
        var draft = ChatDraft()
        draft[field: draft.field] = "yes"
        compose.text = "yes"
        draft.sent()
        compose.sent()
        for character in "yesterday" {
            draft[field: draft.field].append(character)
            compose.editChatText(compose.text + String(character), for: compose.sendFieldID)
        }
        XCTAssertEqual(draft.text, "yesterday")
        XCTAssertEqual(compose.text, "yesterday")
        for edit in ["yes!", "yes", "yes "] {
            draft[field: draft.field] = edit
            compose.editChatText(edit, for: compose.sendFieldID)
            XCTAssertEqual(draft.text, edit)
            XCTAssertEqual(compose.text, edit)
        }
        draft[field: draft.field] = "gate 1"
        draft.sent()
        for character in "gate 12" { draft[field: draft.field].append(character) }
        XCTAssertEqual(draft.text, "gate 12")
    }

    func testRestoredPrefixDoesNotAcceptALateReplacement() throws {
        let vault = makeVault()
        try addGroup(vault)
        try addGroup(vault)
        let groups = GroupModel(vault: vault)
        let other = try XCTUnwrap(groups.groups.first { $0.id != groups.activeGroup?.id })
        try groups.setDraft("sen", for: other.id)
        let compose = ComposeModel(groups: groups)
        compose.syncGroup()
        let original = compose.sendFieldID
        compose.editChatText("sent", for: original)
        compose.sent()
        groups.setActive(other)
        compose.syncGroup()
        compose.editChatText("sent", for: original)
        compose.editChatText("sent ", for: compose.sendFieldID)
        compose.flush()
        XCTAssertEqual(compose.text, "sen")
        XCTAssertEqual(groups.draft(for: other.id), "sen")
    }

    func testSentEchoOnlyMatchesTheSameTextSoonAfter() {
        var echo = SentEcho()
        let start = ContinuousClock.now
        XCTAssertFalse(echo.isEcho("", now: start), "nothing sent yet")
        echo.sent("hello porch", now: start)
        XCTAssertFalse(echo.isEcho("hello porch", now: start - .seconds(1)))
        XCTAssertTrue(echo.isEcho("hello porch", now: start))
        XCTAssertFalse(echo.isEcho("hello porch", now: start + SentEcho.window))
        XCTAssertTrue(echo.isEcho("hello porch", now: start + .seconds(1)))
        XCTAssertTrue(echo.isEcho(" hello porch ", now: start + .seconds(1)))
        XCTAssertFalse(echo.isEcho("hello", now: start + .seconds(1)))
        XCTAssertFalse(echo.isEcho("", now: start + .seconds(1)))
        XCTAssertFalse(echo.isEcho("hello porch", now: start + SentEcho.window + .seconds(1)), "sending it again later is fine")
    }
}

private extension ComposeModel {
    /// The draft a fresh model loads for the first group.
    var draftAfterSync: String { syncGroup(); return text }
}
