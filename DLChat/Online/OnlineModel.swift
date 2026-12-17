import DLCore
import Foundation
import Observation
import TorKit
import UIKit

/// Online chat over Nostr relays: asks once, then stays on until turned off in Settings. Sends the
/// same sealed frame Nearby sends; receives into the same message store; queues while offline.
@MainActor
@Observable
final class OnlineModel {
    /// Chosen 2026-11-07 (owner asked for Tor-friendly relays); each passed a real sealed round trip
    /// both through Tor and directly. Dropped: nos.lol (unreachable from Tor exits), Damus and
    /// relay.nostr.net (require NIP-42 sign-in to read gift wraps, then refuse every sign-in:
    /// "relay needs serviceUrl to be configured before AUTH can work"). Changeable in Settings.
    static let defaultRelays = ["wss://relay.primal.net", "wss://relay.nostrhub.fr", "wss://nostr.data.haus"]
    /// Relays that now refuse every DLChat post, dropped from saved lists too. nostr.bitcoiner.social
    /// (2026-11-12): "pubkey is not in our web of trust"; DLChat signs each post with a throwaway key.
    static let refusingRelays: Set<String> = ["wss://nostr.bitcoiner.social"]

    /// nil until the person has been asked.
    private(set) var enabled: Bool?
    private(set) var relays: [String]
    private(set) var connected = 0
    /// iCloud mailbox with push, off until the person turns it on in Settings.
    private(set) var cloudOn: Bool
    /// Read-once messages: shown in the chat while the app runs, never stored.
    private(set) var transient: [StoredMessage] = []
    /// Retention "Don't keep": messages this phone sent, shown for this session only.
    private(set) var unkept: [StoredMessage] = []
    /// Relay traffic through Tor (owner decision 2026-11-07): on by default, can be turned off in Settings.
    private(set) var torOn: Bool
    /// Tor's bootstrap percentage while it connects; its proxy port once ready.
    private(set) var torProgress = 0
    private(set) var torPort: UInt16?
    private(set) var torFailed = false
    /// Radio only (owner decision 2026-11-15): while on, DLChat uses no internet at all. Every relay socket is
    /// closed, Tor's network is paused, and nothing is sent, received, queued out or downloaded online, for
    /// group chats, Internet Messages and the map alike. Saved, so it holds across launches until turned off.
    private(set) var radioOnly: Bool

    @ObservationIgnored private let groups: GroupModel
    @ObservationIgnored private let defaults: UserDefaults
    /// One pool per group id: separate sockets (and Tor circuits), so relays cannot tell that two groups
    /// share a member, and each relay is only ever signed in to one group's mailboxes.
    @ObservationIgnored private var pools: [UUID: RelayPool] = [:]
    @ObservationIgnored private let cloud: CloudCarrier
    @ObservationIgnored private var active = false
    /// Counts messages newly stored from any carrier, so RootView can show the in-app banner.
    private(set) var arrivals = 0
    /// The group the newest arrival was for, so the banner can name it and open it.
    private(set) var lastArrivalGroup: UUID?
    /// Messages that came in for each group while its chat was not showing. Memory only: nothing new on disk.
    private(set) var unread: [UUID: Int] = [:]
    /// The group whose chat is on screen: its messages are not counted as unread.
    var openGroup: UUID? { didSet { if let openGroup { unread[openGroup] = nil } } }
    /// Leaving the screen keeps relays open this long (iOS allows about 30 seconds), so a quick reply still notifies.
    static let backgroundGrace: Duration = .seconds(25)
    @ObservationIgnored private var graceTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var seen: Set<String> = []
    /// Groups whose relays have handed over everything stored since the last `refresh()`.
    @ObservationIgnored private var caughtUp: Set<UUID> = []
    /// Sealed messages that could not be opened or saved because the iPhone was locked (its keys and store
    /// cannot be read then). Memory only; tried again when the app is next in front.
    @ObservationIgnored private var heldWires: [Data] = []
    static let maxHeldWires = 200
    /// False while the iPhone is locked. Tests replace it.
    @ObservationIgnored var canReadKeys: () -> Bool = { UIApplication.shared.isProtectedDataAvailable }
    @ObservationIgnored private var torStarting = false
    /// The start in flight, so it can be cancelled the moment Tor is no longer wanted.
    @ObservationIgnored private var torTask: Task<Void, Never>?
    /// Bumped whenever Tor is turned off or wiped, so a start that finishes late is ignored.
    @ObservationIgnored private var torRun = 0
    /// Internet Messages asked for Tor (`requestTor`), so a start that went stale is made again for them.
    @ObservationIgnored private var torAsked = false
    @ObservationIgnored private var flushing = false
    @ObservationIgnored private var flushRequested = false
    @ObservationIgnored private var pendingDelivery: QueuedDelivery?
    @ObservationIgnored private var sendGeneration = 0
    @ObservationIgnored private let torStart: TorStart

    typealias TorStart = @MainActor (_ progress: @escaping @Sendable (Int) -> Void) async throws -> UInt16
    static let torDirectory = URL.applicationSupportDirectory.appending(path: "tor", directoryHint: .isDirectory)

    static let enabledKey = "online.enabled", relaysKey = "online.relays", syncKey = "online.lastSync", cloudKey = "online.cloud", torKey = "online.tor"
    static let radioOnlyKey = "online.radioOnly"

    init(groups: GroupModel, defaults: UserDefaults = .standard, torStart: TorStart? = nil) {
        self.groups = groups
        self.defaults = defaults
        self.torStart = torStart ?? { progress in
            var dir = OnlineModel.torDirectory
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            // Tor's guard state stays on this phone: not in iCloud or computer backups.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
            return try await Tor.shared.start(dataDirectory: dir, progress: progress)
        }
        torOn = defaults.object(forKey: Self.torKey) == nil ? true : defaults.bool(forKey: Self.torKey)
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool
        radioOnly = defaults.bool(forKey: Self.radioOnlyKey)
        let saved = defaults.stringArray(forKey: Self.relaysKey)?.filter { !Self.refusingRelays.contains($0) }
        relays = saved.flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultRelays
        defaults.removeObject(forKey: Self.syncKey)  // older builds kept the last sync time in plain settings
        cloudOn = CloudCarrier.isConfigured && defaults.bool(forKey: Self.cloudKey)
        cloud = CloudCarrier(defaults: defaults)
        cloud.onEvent = { [weak self] in self?.receive($0) }
        HygieneAppDelegate.onPush = { [weak self] in await self?.fetchCloud() ?? false }
    }

    /// The relays connected for a group right now, for Chat's ^ menu.
    func openRelays(for groupID: UUID) -> [String] { pools[groupID]?.openRelays ?? [] }

    private func pool(for groupID: UUID) -> RelayPool {
        if let existing = pools[groupID] { return existing }
        let pool = RelayPool()
        pool.onEvent = { [weak self] in self?.receive($0) }
        // Signs in with this group's mailboxes only.
        pool.authEvents = { [weak self] challenge, url in
            guard let self, let group = self.groups.groups.first(where: { $0.id == groupID }),
                  let keys = try? self.groups.keys(for: group) else { return [] }
            return (try? Online.authEvents(challenge: challenge, relay: url, keys: [keys])) ?? []
        }
        pool.onCaughtUp = { [weak self] in self?.noteCaughtUp(groupID) }
        pool.onConnected = { [weak self] _ in
            guard let self else { return }
            let count = self.pools.values.map(\.connectedCount).max() ?? 0
            self.connected = count
            if count > 0 { Task { await self.flushQueue() } }
        }
        pools[groupID] = pool
        return pool
    }

    private func disconnectAll() {
        pools.values.forEach { $0.disconnect() }
        pools = [:]
        caughtUp = []
        connected = 0
    }

    /// When this phone last had everything its relays hold. Kept in the Keychain (this device only, never in
    /// a backup), not in plain settings: it tells when the app was last used.
    private var lastSync: Date? {
        guard let data = try? groups.vault.secret(account: Self.syncKey),
              let seconds = String(data: data, encoding: .utf8).flatMap({ TimeInterval($0) }) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    /// A relay of this group has sent everything it stored. Only once every group has heard that does the
    /// next launch start from now: moving it on at the first message would skip older ones that a slower
    /// relay had not handed over yet.
    private func noteCaughtUp(_ groupID: UUID) {
        caughtUp.insert(groupID)
        guard !pools.isEmpty, caughtUp.isSuperset(of: pools.keys) else { return }
        try? groups.vault.setSecret(Data(String(Date().timeIntervalSince1970).utf8), account: Self.syncKey)
    }

    /// Online group chat may use the internet right now: turned on, and Radio only is not holding it closed.
    /// Every online path (relay sockets, sends, receipts, the queue, support reports, the map) asks this.
    var isOn: Bool { enabled == true && !radioOnly }

    /// Online group chat is turned on in Settings, whether or not Radio only is holding it closed.
    var wantsOnline: Bool { enabled == true }

    // MARK: Settings

    func setEnabled(_ on: Bool) {
        enabled = on
        defaults.set(on, forKey: Self.enabledKey)
        refresh()
    }

    /// Radio only on: closes every relay socket and pauses Tor at once. Off: connects again, and messages
    /// that were waiting go out.
    func setRadioOnly(_ on: Bool) {
        guard on != radioOnly else { return }
        radioOnly = on
        defaults.set(on, forKey: Self.radioOnlyKey)
        if on {
            torFailed = false
            stopTor()
        }
        refresh()
    }

    /// Tor is no longer wanted (turned off, Radio only, wipe): forget its port, cancel a start in flight and
    /// pause its network. A cancelled start pauses once more as it ends (`settleStaleTor`), in case its
    /// "network on" reached Tor after this pause.
    private func stopTor() {
        torRun += 1
        torAsked = false
        torPort = nil
        torProgress = 0
        torTask?.cancel()
        Task { await Tor.shared.pause() }
    }

    /// wss, or plain ws only to this phone, a home network or an onion address (Tor encrypts that
    /// itself), so a public relay typed as ws:// cannot carry the mailbox keys in the clear.
    static func isAllowedRelay(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        switch url.scheme?.lowercased() {
        case "wss": return true
        case "ws":
            if ["localhost", "::1"].contains(host) || host.hasSuffix(".onion") || host.hasSuffix(".local") { return true }
            let o = host.split(separator: ".").compactMap { Int($0) }
            guard o.count == 4 else { return false }
            return o[0] == 127 || o[0] == 10 || (o[0] == 192 && o[1] == 168) || (o[0] == 172 && (16...31).contains(o[1]))
        default: return false
        }
    }

    func setRelays(_ list: [String]) {
        let clean = list.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { URL(string: $0).map(Self.isAllowedRelay) ?? false }
        relays = Array(NSOrderedSet(array: clean)) as? [String] ?? clean
        defaults.set(relays, forKey: Self.relaysKey)
        refresh()
    }

    /// Tor on: relays see a Tor exit's address instead of this phone's. Off: Tor stops all traffic.
    func setTor(_ on: Bool) {
        torOn = on
        defaults.set(on, forKey: Self.torKey)
        torFailed = false
        if !on { stopTor() }
        refresh()
    }

    private func startTor() {
        guard !torStarting else { return }
        torStarting = true
        torFailed = false
        torProgress = 0
        let myRun = torRun
        torTask = Task { [weak self] in
            guard let self else { return }
            do {
                let port = try await torStart { [weak self] p in
                    Task { @MainActor in if let self, self.torRun == myRun { self.torProgress = p } }
                }
                torStarting = false
                // Turned off, Radio only or wiped while connecting: this start is stale.
                guard torOn, !radioOnly, myRun == torRun else { await settleStaleTor(); return }
                torPort = port
                torAsked = false
            } catch {
                torStarting = false
                guard myRun == torRun else { await settleStaleTor(); return }
                torFailed = true
            }
            refresh()
        }
    }

    /// A Tor start that finished after it was no longer wanted. Its "network on" may have reached Tor after
    /// the pause did, so pause again; if Tor is wanted once more by now, start afresh instead.
    private func settleStaleTor() async {
        await Tor.shared.pause()
        guard !radioOnly, torOn else { return }
        if torAsked { startTor() } else { refresh() }
    }

    /// Internet Messages run only over Tor, even with no group or group online chat off: starts it if needed.
    func requestTor() {
        guard !radioOnly, torOn, torPort == nil, !torFailed else { return }
        torAsked = true
        startTor()
    }

    /// Tor failed: clear the failure and connect again.
    func retryTor() {
        torFailed = false
        refresh()
    }

    /// Turns the iCloud mailbox on (asking for notification permission first) or off.
    func setCloud(_ on: Bool) async {
        guard CloudCarrier.isConfigured else { return }
        if on, !(await CloudCarrier.askForNotifications()) { return }
        cloudOn = on
        defaults.set(on, forKey: Self.cloudKey)
        if on { UIApplication.shared.registerForRemoteNotifications() } else { await cloud.wipe() }
        refresh()
    }

    private var masterKeys: [Keys] { groups.groups.compactMap { try? groups.keys(for: $0) } }

    private var watchedMailboxes: [String] {
        masterKeys.flatMap { Online.mailboxes(for: $0, now: Date()) }
    }

    /// True when the fetch brought anything in.
    private func fetchCloud() async -> Bool {
        guard isOn, cloudOn else { return false }
        await cloud.start()
        return await cloud.fetch(mailboxes: watchedMailboxes) > 0
    }

    /// Foreground or not: sockets only run while the app is active.
    func setActive(_ value: Bool) {
        graceTask?.cancel()
        graceTask = nil
        guard !value else {
            endBackgroundTask()
            active = true
            // Held echoes and receipts need the saved outgoing identity first.
            finishPendingDelivery()
            storeHeldWires()
            refresh()
            // A short background stay can keep the same connection, with no new callback.
            if connected > 0 { Task { await self.flushQueue() } }
            return
        }
        guard active, backgroundTask == .invalid else { return }
        // Leaving the screen: keep listening briefly, then close every socket as before.
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "dlchat-relays") { [weak self] in
            MainActor.assumeIsolated { self?.goInactive() }
        }
        graceTask = Task { [weak self] in
            try? await Task.sleep(for: Self.backgroundGrace)
            guard !Task.isCancelled else { return }
            self?.goInactive()
        }
    }

    private func goInactive() {
        graceTask?.cancel()
        graceTask = nil
        active = false
        refresh()
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// Groups changed: watch their mailboxes.
    func refresh() {
        guard isOn, active, !groups.groups.isEmpty else { disconnectAll(); return }
        if torOn, torPort == nil {
            // Fail closed: never a direct socket while Tor is meant to be on but not ready.
            disconnectAll()
            if !torFailed { startTor() }
            return
        }
        let last = lastSync ?? Date().addingTimeInterval(-Online.lifetime)
        caughtUp = []  // each subscription below makes the relays send their stored events again
        let urls = relays.compactMap(URL.init(string:))
        let keyed = groups.groups.compactMap { group in (try? groups.keys(for: group)).map { (group.id, $0) } }
        for (id, pool) in pools where !keyed.contains(where: { $0.0 == id }) { pool.disconnect(); pools[id] = nil }
        for (id, keys) in keyed {
            let pool = pool(for: id)
            pool.connect(urls, via: torOn ? torPort : nil)
            // Back past the last look by the blur on created_at, so nothing sent while we were away is missed.
            pool.subscribe(Online.filter(mailboxes: Online.mailboxes(for: keys, now: Date()), since: last.addingTimeInterval(-3 * 86_400)))
        }
        let mailboxes = watchedMailboxes
        if cloudOn {
            Task {
                await cloud.start()
                await cloud.subscribe(mailboxes: mailboxes)
                await cloud.fetch(mailboxes: mailboxes)
                await cloud.deleteExpired()
            }
        }
    }

    // MARK: Send

    /// Sends a Nearby wire message for `keySet`'s group online. Returns how many relays took it
    /// (0 means it is queued and goes out when a relay is reachable).
    /// `sentBy`: another carrier already took it (e.g. "radio"), so it is recorded that way rather
    /// than as waiting when no relay does.
    @discardableResult
    /// `useRelays` false: every connected relay is switched off for this message (Chat's ^ menu), so it
    /// does not go online. With Radio only on, `isOn` is false and nothing here reaches a relay at all.
    func send(wire: Data, keySet: KeySet, sentBy: String? = nil, useRelays: Bool = true, skipping: Set<String> = [],
              reservation: GroupModel.PendingSend? = nil) async -> Int {
        let wipes = groups.vault.wipesStarted
        let generation = sendGeneration
        // Losing access to the group list while publishing does not mean the person left.
        // Only save that result locally until membership can be checked again.
        var stillJoined: Bool {
            sendGeneration == generation && groups.vault.wipesStarted == wipes &&
                (groups.loadFailed || groups.groups.contains { $0.id == keySet.groupID })
        }
        guard !groups.loadFailed, stillJoined, let message = Receiver.readNearby(wire: wire, trying: [keySet.keys]) else {
            if let reservation { groups.stopTracking(reservation) }
            return 0
        }
        guard let token = reservation ?? groups.trackSend(message, from: keySet), groups.isCurrent(token) else { return 0 }
        defer { if message.readOnce { groups.stopTracking(token) } }
        let event = isOn && useRelays ? try? Online.event(wire: wire, keys: keySet.keys) : nil
        let keep = groups.retention != .off
        let pending = message.readOnce ? nil : token
        let transientID = UUID().uuidString
        if message.readOnce {
            transient.append(StoredMessage(id: transientID, groupID: keySet.groupID, room: keySet.room, text: message.text,
                                           sentAt: message.sentAt, recordedAt: Date(), repairedWord: nil, duress: message.duress,
                                           timesHeard: 1, outgoing: true, via: "online", replyTo: message.replyTo?.fingerprint))
        } else if keep, event != nil {
            groups.recordSent(message, from: keySet, via: "online", relays: nil)
        }
        defer {
            if !stillJoined {
                if let pending { groups.stopTracking(pending) }
                transient.removeAll { $0.id == transientID }
            }
            // A receipt can arrive while another relay is still answering.
            if active { storeHeldWires() }
        }
        var current: Bool { stillJoined && (pending.map(groups.isCurrent) ?? true) }
        var accepted = 0
        if let event {
            seen.insert(event.id)
            accepted = await pool(for: keySet.groupID).publish(event, skipping: skipping)
            guard current else { return accepted }
            if !groups.loadFailed {
                if isOn, cloudOn, let mailbox = event.tags.first?.last, await cloud.send(event, mailbox: mailbox) { accepted += 1 }
            }
            guard current else { return accepted }
        }
        let via = route(sentBy: sentBy, relays: accepted)
        if let pending {
            if !keep, let via {
                groups.stopTracking(pending)
                showUnkept(message, keySet, via: via, relays: accepted > 0 ? accepted : nil)
            } else {
                groups.settleSend(pending, message: message, from: keySet, wire: wire, via: via ?? "queued",
                                  relays: keep && event != nil ? accepted : nil, skipping: skipping, canSave: canReadKeys())
            }
        } else {
            settleTransient(transientID, via: via, relays: accepted > 0 ? accepted : nil)
        }
        return accepted
    }

    /// Every route that took a message, joined by "+": "radio", and "online-tor" or "online-direct" for
    /// relays (whether Tor carried it). Chat shows each one. ("online" alone is an older or in-flight record.)
    private func route(sentBy: String?, relays: Int) -> String? {
        let parts = [sentBy, relays > 0 ? (torOn ? "online-tor" : "online-direct") : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "+")
    }

    /// A read-once message is never stored, so it cannot wait in the queue: once sending is over its bubble
    /// says how it left, or "unsent" when nothing took it, instead of "sending" for ever.
    private func settleTransient(_ id: String, via: String?, relays: Int?) {
        guard let i = transient.firstIndex(where: { $0.id == id }) else { return }
        transient[i].via = via ?? "unsent"
        transient[i].relays = relays
        // Chat displays a snapshot. Finishing changes the label without changing the row count.
        groups.chatVersion += 1
    }

    /// Retention off: a sent message is shown for this session only. One that nothing took is stored
    /// as queued all the same, so it still goes out when a relay is reachable.
    private func showUnkept(_ message: ReadMessage, _ keySet: KeySet, via: String, relays: Int?) {
        unkept.append(StoredMessage(id: UUID().uuidString, groupID: keySet.groupID, room: keySet.room, text: message.text,
                                    sentAt: message.sentAt, recordedAt: Date(), repairedWord: nil, duress: message.duress,
                                    timesHeard: 1, outgoing: true, via: via, relays: relays, replyTo: message.replyTo?.fingerprint))
    }

    /// Saving the result of an initial send or an accepted retry can fail while the phone
    /// is locked. Retry local writes before sending anything else from the queue.
    @discardableResult
    private func finishPendingDelivery() -> Bool {
        guard canReadKeys() else { return false }
        if let pendingDelivery {
            do {
                if let row = try groups.finishQueued(pendingDelivery) { unkept.append(row) }
                self.pendingDelivery = nil
            } catch { return false }
        }
        return groups.retryPendingSends()
    }

    /// Re-sends messages that were waiting for a connection, newly sealed. One flush at a time: each
    /// relay that connects asks for one, and overlapping flushes would send each message again.
    func flushQueue() async {
        guard isOn else { return }
        guard !flushing else { flushRequested = true; return }
        flushing = true
        defer { flushing = false }
        repeat {
            flushRequested = false
            await flushAvailable()
        } while flushRequested
    }

    private func flushAvailable() async {
        guard finishPendingDelivery() else { return }
        if active { storeHeldWires() }
        let wipes = groups.vault.wipesStarted
        let generation = sendGeneration
        var canSend: Bool {
            active && isOn && !Task.isCancelled && canReadKeys() && groups.vault.wipesStarted == wipes
        }
        for group in groups.groups {
            guard canSend else { return }
            for stored in groups.queuedMessages(groupID: group.id) {
                guard canSend else { return }
                guard let (wire, message, keys) = groups.queuedWire(for: stored),
                      let event = try? Online.event(wire: wire, keys: keys) else { continue }
                let via = torOn ? "online-tor" : "online-direct"
                seen.insert(event.id)
                // A retry has a fresh identity. Reserve it before an echo or a read receipt
                // can arrive, even if no relay has acknowledged the publish yet.
                guard let pending = groups.trackSend(message, groupID: stored.groupID, room: stored.room) else { continue }
                // A crash after publish must never leave an automatically retryable row.
                guard groups.claimRetry(stored, sent: message) else {
                    groups.stopTracking(pending)
                    return
                }
                let accepted = await pool(for: group.id).publish(event, skipping: stored.skippedRelays(in: relays))
                groups.stopTracking(pending)
                guard generation == sendGeneration, groups.vault.wipesStarted == wipes else { return }
                pendingDelivery = QueuedDelivery(queued: stored, sent: message, via: via, relays: accepted)
                guard finishPendingDelivery() else { return }
                if active { storeHeldWires() }
            }
        }
    }

    /// A read receipt to the group's relays. Not stored, not queued: if no relay takes it, it is dropped.
    func sendReceipt(wire: Data, groupID: UUID, keys: Keys) async {
        guard isOn, let event = try? Online.event(wire: wire, keys: keys) else { return }
        seen.insert(event.id)
        _ = await pool(for: groupID).publish(event)
    }

    // MARK: Support

    /// Settings → Send anonymously needs online chat on, with Tor.
    var canSendSupport: Bool { isOn && torOn }

    /// Settings → Send anonymously: the report sealed to the developer (DLCore `SupportReport`), through
    /// Tor only, on a pool of its own (its own sockets and Tor circuit), so no relay can tie it to a
    /// group. Returns how many relays took it. Throws `OnlineError.tooLarge` for a report over 4 KB.
    func sendSupport(_ text: String) async throws -> Int {
        guard canSendSupport else { return 0 }
        let event = try SupportReport.event(text: text)
        // Tor may still be starting, or not started at all when there are no groups yet.
        if torPort == nil, !torStarting { startTor() }
        let deadline = ContinuousClock.now + .seconds(90)
        while torPort == nil, torOn, !radioOnly, !torFailed, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(500)) }
        guard torOn, !radioOnly, let torPort else { return 0 }
        let pool = RelayPool()
        pool.connect(relays.compactMap(URL.init(string:)), via: torPort)
        let accepted = await pool.publish(event, timeout: .seconds(30))
        pool.disconnect()
        return accepted
    }

    // MARK: Receive

    private func receive(_ event: Online.Event) {
        guard !seen.contains(event.id) else { return }
        // Marked seen only once it opens, so a forged event reusing a real id cannot block the real one.
        guard let opened = Online.wire(from: event, trying: masterKeys), store(wire: opened.wire, id: event.id) else { return }
        seen.insert(event.id)
    }

    /// A sealed message the radio heard. The radio can stay connected while the iPhone is locked, when
    /// neither the keys nor the store can be read: the message waits in memory until the app is in front.
    func storeFromRadio(_ wire: Data) {
        if !canReadKeys() || groupsUnavailable { _ = hold(wire) } else { store(wire: wire) }
    }

    private var groupsUnavailable: Bool {
        groups.loadFailed || (!groups.groups.isEmpty && groups.keySets().isEmpty)
    }

    /// A relay event must remain eligible for redelivery if it did not fit.
    private func hold(_ wire: Data) -> Bool {
        if heldWires.contains(wire) { return true }
        guard heldWires.count < Self.maxHeldWires else { return false }
        heldWires.append(wire)
        return true
    }

    private func storeHeldWires() {
        guard !heldWires.isEmpty, canReadKeys() else { return }
        if groups.loadFailed { groups.reload() }
        guard !groupsUnavailable else { return }
        let wires = heldWires
        heldWires = []
        wires.forEach { store(wire: $0) }
    }

    /// A sealed Nearby wire message from any carrier (relays, a Meshtastic radio): stored, or kept
    /// in memory only if it is read once. False if not opened or the retry queue was full.
    @discardableResult
    func store(wire: Data, id: String = UUID().uuidString) -> Bool {
        // A read receipt: noted on our sent messages (if receipts are on here), never shown as a message.
        let receiptKeys = groups.receiptKeySets()
        if let receipt = ReadReceipt.open(wire: wire, trying: receiptKeys.map { $0.keys }) {
            let id = receiptKeys[receipt.keysIndex].groupID
            if let pendingDelivery, pendingDelivery.groupID == id, receipt.refs.contains(pendingDelivery.receiptRef) {
                return hold(wire)
            }
            return groups.applyReceipt(receipt, groupID: id) || hold(wire)
        }
        let keySets = groups.keySets()
        guard let message = Receiver.readNearby(wire: wire, trying: keySets.map(\.keys)) else { return false }
        let keySet = keySets[message.keysIndex]
        // A copy can arrive before our own outgoing record has been saved.
        if groups.isPendingSend(message, from: keySet) { return true }
        if let pendingDelivery, pendingDelivery.groupID == keySet.groupID,
           pendingDelivery.sentID == StoredMessage.identity(of: message, groupID: keySet.groupID, room: keySet.room) { return true }
        // A failed lookup is not evidence that this message is new. Wait for
        // the replay check and any read-once marker before displaying it.
        do {
            guard try !groups.isForgotten(message, from: keySet) else { return true }
            if message.readOnce { try groups.forget(message, from: keySet) }
        } catch {
            return hold(wire)
        }
        if message.readOnce {
            transient.append(StoredMessage(id: id, groupID: keySet.groupID, room: keySet.room, text: message.text,
                                           sentAt: message.sentAt, recordedAt: Date(), repairedWord: nil, duress: message.duress, timesHeard: 1,
                                           callSign: message.callSign, replyTo: message.replyTo?.fingerprint))
            arrived(in: keySet.groupID)
        } else {
            // Not saved (the store is locked): keep the sealed bytes and try again, and announce nothing yet.
            guard let result = groups.recordChat(message, from: keySet) else { return hold(wire) }
            if result == .new { arrived(in: keySet.groupID) }
        }
        return true
    }

    private func arrived(in groupID: UUID) {
        if openGroup != groupID { unread[groupID, default: 0] += 1 }
        lastArrivalGroup = groupID
        arrivals += 1
        Notifier.newMessage()
    }

    /// Chat > long press > Delete on a message held only in memory (read once, or "Don't keep").
    func dismiss(id: String) {
        transient.removeAll { $0.id == id }
        unkept.removeAll { $0.id == id }
    }

    /// Panic wipe and duress: drop every socket, forget the settings and anything in memory.
    func wipe() {
        sendGeneration += 1
        groups.cancelPendingSends()
        graceTask?.cancel()
        graceTask = nil
        endBackgroundTask()
        disconnectAll()
        let cloud = cloud
        if CloudCarrier.isConfigured { Task { await cloud.wipe() } }
        cloudOn = false
        torOn = true  // back to the default; online itself is off again until asked
        radioOnly = false
        torRun += 1
        torAsked = false
        torPort = nil
        torProgress = 0
        torFailed = false
        torTask?.cancel()
        // Tor's cache holds which entry relay this phone uses; pause it and erase it (best effort).
        Task {
            await Tor.shared.pause()
            try? FileManager.default.removeItem(at: Self.torDirectory)
        }
        [Self.enabledKey, Self.relaysKey, Self.syncKey, Self.cloudKey, Self.torKey, Self.radioOnlyKey].forEach(defaults.removeObject(forKey:))
        enabled = nil
        relays = Self.defaultRelays
        try? groups.vault.removeSecret(account: Self.syncKey)
        transient = []
        unkept = []
        seen = []
        heldWires = []
        caughtUp = []
        pendingDelivery = nil
        flushRequested = false
        unread = [:]
        lastArrivalGroup = nil
        connected = 0
    }
}
