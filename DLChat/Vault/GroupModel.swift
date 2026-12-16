import DLCore
import Foundation
import Observation

struct KeySet {
    let groupID: UUID
    let groupName: String
    let room: String
    let keys: Keys
}

/// App-level group state for the UI. Key derivation runs off the main actor.
@MainActor
@Observable
final class GroupModel {
    private(set) var groups: [ChatGroup] = []
    private(set) var loadFailed = false

    private(set) var wipeFailed = false
    /// Counts finished wipes, so screens left open behind the lock can close.
    private(set) var wipes = 0
    /// Bumped when saved history or a read-once delivery status changes, so Chat reloads.
    var chatVersion = 0
    private(set) var activeID: UUID?
    /// Groups this phone has read receipts on for (cached: each store read decrypts the file).
    private(set) var receiptGroups: Set<UUID> = []

    /// The group Send, History and rooms follow: the chosen one, else the first in the list.
    var activeGroup: ChatGroup? { groups.first { $0.id == activeID } ?? groups.first }

    let vault: Vault
    private let book: GroupBook
    /// Unsent Send text per group (`nil` key: no group yet). Memory only: a crash, kill or relaunch
    /// leaves no draft behind (the owner's rule: nothing from Send or Receive survives the app closing).
    @ObservationIgnored private var drafts: [UUID?: String] = [:]
    /// The key sets for `groups` as last read, see `keySets()`. Dropped on every `reload()`, so on a wipe too.
    @ObservationIgnored private var keySetCache: (groups: [ChatGroup], sets: [KeySet])?

    /// A settings purge can remove the provisional row while the send is awaiting a result.
    /// Distinguish it from an explicit Delete. A failed save holds only the already sealed
    /// frame and delivery metadata, never another copy of the text or a group key.
    final class PendingSend {
        fileprivate let id: String
        fileprivate let groupID: UUID
        fileprivate let receiptRef: UInt64
        fileprivate let startedAt = Date()
        fileprivate(set) var purged = false
        fileprivate struct Result {
            let wire: Data
            let via: String
            let relays: Int?
            let skippedRelayIDs: Set<Data>?
        }
        fileprivate var result: Result?
        fileprivate init(id: String, groupID: UUID, receiptRef: UInt64) {
            self.id = id
            self.groupID = groupID
            self.receiptRef = receiptRef
        }
    }
    @ObservationIgnored private var pendingSends: [String: PendingSend] = [:]

    @ObservationIgnored private var recovering = true

    init(vault: Vault = Vault()) {
        self.vault = vault
        book = GroupBook(vault: vault)
        // Builds up to 15 saved drafts in the store; erase any left there.
        try? book.dropDrafts()
        reload()
    }

    /// Panic wipe: the store key goes first, then every Keychain item and the store file. Callers
    /// reset any screen state that holds plaintext before calling this.
    @discardableResult
    func wipeEverything() -> Bool {
        cancelPendingSends()
        book.dropCache()
        do {
            try vault.wipe()
            wipeFailed = false
            wipes += 1
        } catch {
            wipeFailed = true
        }
        retention = .standard
        drafts = [:]
        reload()
        return !wipeFailed
    }

    func reload() {
        keySetCache = nil
        do {
            if recovering {
                try book.discardUnconfirmedWhenHistoryOff()
                recovering = false
            }
            groups = try book.groups()
            activeID = try book.activeGroupID()
            retention = try book.retention()
            callSign = try book.callSign()
            receiptGroups = try book.receiptGroups()
            loadFailed = false
        } catch {
            groups = []
            activeID = nil
            callSign = nil
            receiptGroups = []
            loadFailed = true
        }
    }

    func prepareNew(words: Int) async throws -> PreparedGroup {
        let phrase = try Phrase.generate(words: words)
        return await Task.detached { PreparedGroup(phrase: phrase) }.value
    }

    func prepareJoin(_ text: String) async -> Result<PreparedGroup, JoinProblem> {
        switch GroupBook.parse(text) {
        case .failure(let problem):
            return .failure(problem)
        case .success(let phrase):
            return .success(await Task.detached { PreparedGroup(phrase: phrase) }.value)
        }
    }

    func keys(for group: ChatGroup, room: String = "") throws -> Keys? {
        try book.keys(for: group, room: room)
    }

    /// Every key set a received message could belong to: each group's default room, then its named rooms.
    /// Order matches `Receiver`'s `keysIndex`.
    func keySets() -> [KeySet] {
        if let keySetCache, keySetCache.groups == groups { return keySetCache.sets }
        var out: [KeySet] = []
        var wanted = 0
        for group in groups {
            for room in [""] + group.rooms {
                wanted += 1
                if let keys = try? book.keys(for: group, room: room) {
                    out.append(KeySet(groupID: group.id, groupName: group.name, room: room, keys: keys))
                }
            }
        }
        // Every received message asks for these, and each ask was several Keychain reads. Kept only when
        // complete: a locked iPhone reads none, and that must not be remembered as "no keys".
        if out.count == wanted { keySetCache = (groups, out) }
        return out
    }

    // MARK: Group list

    func setActive(_ group: ChatGroup) {
        try? book.setActive(group.id)
        reload()
    }

    func move(from source: IndexSet, to destination: Int) {
        try? book.moveGroups(from: source, to: destination)
        reload()
    }

    /// Returns false when the group's keys could not be deleted; the group is then still listed.
    @discardableResult
    func remove(_ group: ChatGroup) -> Bool {
        defer { reload() }
        do {
            try book.removeGroup(group)
            drafts[group.id] = nil
            pendingSends = pendingSends.filter { $0.value.groupID != group.id }
            return true
        } catch { return false }
    }

    @discardableResult
    func deleteMessage(_ message: StoredMessage) -> Bool {
        do { try book.deleteMessage(id: message.id) }
        catch { return false }
        pendingSends[message.id] = nil
        chatVersion += 1  // Chat reloads, so a bubble deleted there disappears at once
        return true
    }

    func phrase(of group: ChatGroup) -> String? { (try? book.phraseText(for: group)) ?? nil }

    func safetyWords(of group: ChatGroup) -> [String] { ((try? book.keys(for: group)) ?? nil)?.safetyWords ?? [] }

    func draft(for groupID: UUID?) -> String { drafts[groupID] ?? "" }

    /// Keeps the draft in memory only; nothing is written to the store.
    func setDraft(_ text: String, for groupID: UUID?) throws {
        drafts[groupID] = text.isEmpty ? nil : text
    }

    // MARK: Rooms, received messages, retention

    func addRoom(_ name: String, to group: ChatGroup) {
        _ = try? book.addRoom(name, to: group)
        reload()
    }

    private(set) var retention = Retention.standard

    /// What friends see on this phone's Chat messages (Settings > Call sign). Sealed inside each message.
    private(set) var callSign: CallSign?

    func setCallSign(_ value: CallSign?) {
        try? book.setCallSign(value)
        callSign = value
    }

    @discardableResult
    func loadRetention() -> Bool {
        guard let saved = try? book.retention() else { return false }
        retention = saved
        return true
    }

    @discardableResult
    func setRetention(_ value: Retention) -> Bool {
        do { try book.setRetention(value) }
        catch { return false }
        if value == .off {
            for send in pendingSends.values {
                send.purged = true
                if let result = send.result, result.via != "queued" { stopTracking(send) }
            }
        }
        retention = value
        chatVersion += 1  // A shorter period may have removed messages from the open chat.
        return true
    }

    /// `opened`: decrypted in Receive. Only its fingerprint is kept (for "Already received"), never its words.
    /// `chat`: arrived by a chat carrier, so read receipts may report it.
    func record(_ message: ReadMessage, from keySet: KeySet, opened: Bool = false, chat: Bool = false) -> RecordResult {
        guard let group = groups.first(where: { $0.id == keySet.groupID }) else { return .new }
        defer { chatVersion += 1 }
        return (try? book.record(message, group: group, room: keySet.room, opened: opened, chat: chat)) ?? .new
    }

    /// Whether "Decrypted" was already posted for this message decrypted in Receive.
    func isAcknowledged(_ message: ReadMessage, from keySet: KeySet) -> Bool {
        (try? book.isAcknowledged(id: StoredMessage.identity(of: message, groupID: keySet.groupID, room: keySet.room))) ?? false
    }

    func markAcknowledged(_ message: ReadMessage, from keySet: KeySet) {
        try? book.markAcknowledged(id: StoredMessage.identity(of: message, groupID: keySet.groupID, room: keySet.room))
    }

    /// A message that came in by a chat carrier (relays, radio). Nil when it could not be saved (the store
    /// cannot be read while the iPhone is locked), so the caller keeps it and tries again instead of
    /// announcing a message that is not there.
    func recordChat(_ message: ReadMessage, from keySet: KeySet) -> RecordResult? {
        guard let group = groups.first(where: { $0.id == keySet.groupID }) else { return nil }
        guard let result = try? book.record(message, group: group, room: keySet.room, chat: true) else { return nil }
        chatVersion += 1
        return result
    }

    /// A new send must not take an in-flight, stored or recently deleted identity.
    func holds(_ message: ReadMessage, from keySet: KeySet) -> Bool {
        let id = StoredMessage.identity(of: message, groupID: keySet.groupID, room: keySet.room)
        return pendingSends[id] != nil || (try? book.canReplace(nil, withID: id)) != true
    }

    func isPendingSend(_ message: ReadMessage, from keySet: KeySet) -> Bool {
        !pendingSends.isEmpty && pendingSends[StoredMessage.identity(of: message, groupID: keySet.groupID, room: keySet.room)] != nil
    }

    /// Deleted, purged or already read once: a relay's copy is not shown again.
    func isForgotten(_ message: ReadMessage, from keySet: KeySet) throws -> Bool {
        try book.isForgotten(id: StoredMessage.identity(of: message, groupID: keySet.groupID, room: keySet.room))
    }

    func forget(_ message: ReadMessage, from keySet: KeySet) throws {
        try book.forget(id: StoredMessage.identity(of: message, groupID: keySet.groupID, room: keySet.room))
    }

    /// Received chat messages only (export); sent ones live in the chat, and Receive keeps no words.
    func messages() -> [StoredMessage] { ((try? book.messages()) ?? []).filter { !$0.isOutgoing && !$0.isOpenedInReceive } }

    func activeGroupMessages() -> [StoredMessage] { messages().filter { $0.groupID == activeGroup?.id } }

    /// Sent and received by chat for one group, oldest first. Messages decrypted in Receive are left out:
    /// their words never show in Chat.
    func chatMessages(groupID: UUID) -> [StoredMessage] {
        (try? loadChatMessages(groupID: groupID)) ?? []
    }

    /// A failed read must not be mistaken for a confirmed deletion of a reply target.
    func loadChatMessages(groupID: UUID) throws -> [StoredMessage] {
        try book.messages(groupID: groupID).filter { !$0.isOpenedInReceive }.sorted { $0.recordedAt < $1.recordedAt }
    }

    func trackSend(_ message: ReadMessage, from keySet: KeySet) -> PendingSend? {
        trackSend(message, groupID: keySet.groupID, room: keySet.room)
    }

    func trackSend(_ message: ReadMessage, groupID: UUID, room: String) -> PendingSend? {
        let id = StoredMessage.identity(of: message, groupID: groupID, room: room)
        guard pendingSends[id] == nil else { return nil }
        let send = PendingSend(id: id, groupID: groupID, receiptRef: ReadReceipt.ref(of: message, room: room))
        pendingSends[send.id] = send
        return send
    }

    func isCurrent(_ send: PendingSend) -> Bool { pendingSends[send.id] === send }

    func stopTracking(_ send: PendingSend) {
        if isCurrent(send) { pendingSends[send.id] = nil }
    }

    func cancelPendingSends() { pendingSends.removeAll() }

    /// The provisional row can be missing while the phone is locked. The final write also
    /// handles that case, so a failed provisional write need not be retried on its own.
    func recordSent(_ message: ReadMessage, from keySet: KeySet, via: String, relays: Int?) {
        guard let group = groups.first(where: { $0.id == keySet.groupID }),
              (try? book.recordSent(message, group: group, room: keySet.room, via: via, relays: relays)) != nil else { return }
        chatVersion += 1
    }

    func settleSend(_ send: PendingSend, message: ReadMessage, from keySet: KeySet, wire: Data,
                    via: String, relays: Int?, skipping: Set<String>, canSave: Bool) {
        guard isCurrent(send) else { return }
        guard !message.readOnce, keySet.groupID == send.groupID else { stopTracking(send); return }
        guard !send.purged || via == "queued" else { stopTracking(send); return }
        send.result = PendingSend.Result(wire: wire, via: via, relays: relays,
            skippedRelayIDs: via == "queued" ? StoredMessage.exclusions(skipping, groupID: send.groupID) : nil)
        if canSave { saveResult(send, message: message, from: keySet) }
    }

    @discardableResult
    private func saveResult(_ send: PendingSend, message: ReadMessage, from keySet: KeySet) -> Bool {
        guard let result = send.result, let group = groups.first(where: { $0.id == send.groupID }) else { return false }
        do {
            try book.recordSent(message, group: group, room: keySet.room, via: result.via, relays: result.relays,
                                finishing: true, skippedRelayIDs: result.skippedRelayIDs, afterPurge: send.purged,
                                startedAt: send.startedAt)
        } catch { return false }
        stopTracking(send)
        chatVersion += 1
        return true
    }

    /// Retry the local write, never the publish. Reopen only with this group's current keys.
    func retryPendingSends() -> Bool {
        guard !pendingSends.isEmpty else { return true }
        if loadFailed { reload() }
        guard !loadFailed else { return false }
        for send in pendingSends.values.filter({ $0.result != nil }).sorted(by: { $0.startedAt < $1.startedAt }) {
            guard groups.contains(where: { $0.id == send.groupID }) else { stopTracking(send); continue }
            let sets = keySets().filter { $0.groupID == send.groupID }
            guard let result = send.result, let message = Receiver.readNearby(wire: result.wire, trying: sets.map(\.keys)) else { continue }
            let keySet = sets[message.keysIndex]
            guard StoredMessage.identity(of: message, groupID: send.groupID, room: keySet.room) == send.id else { continue }
            guard saveResult(send, message: message, from: keySet) else { return false }
        }
        return true
    }

    func queuedMessages(groupID: UUID) -> [StoredMessage] {
        (try? book.queuedMessages(groupID: groupID)) ?? []
    }

    /// Match ChatSender's bounded retries for repeated text. If every identity is taken,
    /// leave this item queued instead of letting a duplicate hide a different message.
    func queuedWire(for row: StoredMessage) -> (wire: Data, message: ReadMessage, keys: Keys)? {
        guard (try? book.isQueued(row)) == true,
              let keySet = keySets().first(where: { $0.groupID == row.groupID && $0.room == row.room }) else { return nil }
        for _ in 0..<8 {
            guard let frame = try? Composer.composeNearby(text: row.text, keys: keySet.keys, sentAt: row.sentAt,
                                                         flags: row.duress ? 1 : 0, replyTo: row.replyTo.map(ReplyTo.init(fingerprint:)),
                                                         callSign: callSign) else { return nil }
            let wire = NearbyWire.wire(frame: frame, ttl: 0)
            guard let message = Receiver.readNearby(wire: wire, trying: [keySet.keys]) else { return nil }
            let id = StoredMessage.identity(of: message, groupID: row.groupID, room: row.room)
            guard pendingSends[id] == nil else { continue }
            guard let available = try? book.canReplace(row, withID: id) else { return nil }
            if available { return (wire, message, keySet.keys) }
        }
        return nil
    }

    func claimRetry(_ row: StoredMessage, sent: ReadMessage) -> Bool {
        let id = StoredMessage.identity(of: sent, groupID: row.groupID, room: row.room)
        return (try? book.claimRetry(row, sentID: id)) == true
    }

    func finishQueued(_ delivery: QueuedDelivery) throws -> StoredMessage? {
        let unkept = try book.finishQueued(delivery)
        chatVersion += 1
        return unkept
    }

    // MARK: Read receipts

    func setReceipts(_ on: Bool, for group: ChatGroup) {
        try? book.setReceipts(on, for: group.id)
        reload()
        chatVersion += 1
    }

    /// What to send for a group: this phone's reader tag, the group's receipt keys, and the messages not
    /// yet reported (now marked as reported). Nil when receipts are off or nothing is new.
    func takeReceipt(for group: ChatGroup) -> (reader: UInt16, keys: Keys, refs: [UInt64])? {
        guard receiptGroups.contains(group.id), let setting = (try? book.receiptSetting(for: group.id)) ?? nil,
              let keys = (try? book.keys(for: group)) ?? nil,
              let refs = try? book.takeUnreported(groupID: group.id), !refs.isEmpty else { return nil }
        return (setting.reader, keys.receiptKeys, refs)
    }

    /// Every group's receipt keys, in group order, for opening a receipt.
    func receiptKeySets() -> [(groupID: UUID, keys: Keys)] {
        keySets().filter { $0.room.isEmpty }.map { ($0.groupID, $0.keys.receiptKeys) }
    }

    /// False asks the caller to hold the sealed receipt until delivery settles or the app returns.
    func applyReceipt(_ receipt: ReadReceipt.Opened, groupID: UUID) -> Bool {
        guard !pendingSends.values.contains(where: { $0.groupID == groupID && receipt.refs.contains($0.receiptRef) }),
              let changed = try? book.applyReceipt(groupID: groupID, reader: receipt.reader, refs: receipt.refs)
        else { return false }
        if changed { chatVersion += 1 }
        return true
    }

    /// Drops what has outlived the retention period. Called at launch, on returning to the app, and on each record.
    func purgeExpired() {
        if let removed = try? book.purgeExpired(), removed > 0 { chatVersion += 1 }
    }

    func save(name: String, prepared: PreparedGroup) throws {
        try book.add(name: name, prepared: prepared)
        reload()
    }
}

#if DEBUG
extension GroupModel {
    /// `-seed-demo` for simulator screenshots: a separate vault with one throwaway group and a draft.
    /// Only seeds when that vault is empty. Add `-reset-demo` for a clean start.
    static func make(arguments: [String] = LaunchSwitches.arguments) -> GroupModel {
        guard arguments.contains("-seed-demo") else {
            let vault = Vault()
            vault.dropSecretsLeftFromEarlierInstall()
            return GroupModel(vault: vault)
        }
        let dir = URL.temporaryDirectory.appending(path: "dlchat-demo-vault", directoryHint: .isDirectory)
        let vault = Vault(service: "app.dlchat.demo", directory: dir)
        // `-reset-demo` starts clean. The demo Keychain items survive between simulator runs, so a PIN left
        // behind by an earlier or failed run would otherwise open the next launch on the lock screen.
        if arguments.contains("-reset-demo") { try? vault.wipe() }
        return GroupModel(vault: vault)
    }

    func seedDemoIfNeeded(arguments: [String] = LaunchSwitches.arguments) async {
        // `-no-demo-group`: the throwaway vault starts with no group, as a first run does (welcome UI test).
        guard arguments.contains("-seed-demo"), !arguments.contains("-no-demo-group"), groups.isEmpty else { return }
        guard let prepared = try? await prepareNew(words: 10) else { return }
        // `-store-shots`: the App Store screenshots' group, draft and conversation (`scripts/store-screenshots.sh`).
        guard arguments.contains("-store-shots") else {
            try? save(name: "Demo group", prepared: prepared)
            try? setDraft("need water at north gate", for: activeGroup?.id)
            return
        }
        try? save(name: "Maple Street", prepared: prepared)
        try? setDraft("Water truck is at the school until 4", for: activeGroup?.id)
        try? book.seedStoreChat()
        reload()
    }

    /// `-seed-history N`: fills the demo group's history (see `GroupBook.seedHistory`).
    func seedHistoryIfAsked(arguments: [String] = LaunchSwitches.arguments) {
        guard arguments.contains("-seed-demo"), let i = arguments.firstIndex(of: "-seed-history"),
              arguments.indices.contains(i + 1), let count = Int(arguments[i + 1]) else { return }
        try? book.seedHistory(count)
        reload()
    }
}
#else
extension GroupModel {
    static func make() -> GroupModel {
        let vault = Vault()
        vault.dropSecretsLeftFromEarlierInstall()
        return GroupModel(vault: vault)
    }
}
#endif
