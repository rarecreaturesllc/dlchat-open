import DLCore
import SwiftUI

/// Radio settings, written to the radio the user confirmed is theirs. Changes are only picked here; Done sends
/// them all as one saved batch, so the radio restarts once. Region, frequency, duty cycle and channel keys are never offered or written.
struct MeshRadioSettingsView: View {
    let mesh: MeshtasticModel
    @State private var longName = ""
    @State private var shortName = ""
    @State private var pin = ""
    @State private var pendingPreset: UInt64?
    @State private var failed = false
    @State private var draft = MeshtasticModel.SettingsDraft()
    @Environment(\.dismiss) private var dismiss

    private var locked: Bool { !mesh.canChangeSettings }

    var body: some View {
        List {
            if let why = mesh.settingsBlocker {
                note(why).accessibilityIdentifier("mesh-settings-blocker")
            }
            if failed {
                Label("The radio did not take that change. Nothing was changed.", systemImage: "exclamationmark.triangle.fill")
                    .font(.dl(.subheadline, .semibold)).foregroundStyle(Color.dlWarn).listRowBackground(Color.dlNight)
                    .accessibilityIdentifier("mesh-settings-failed")
            }
            section("Transmit power", footer: "Region maximum (0) means the highest level legal where you are, not low power. A number from 1 to 30 dBm caps it lower; the radio still limits it to its own hardware and your region. After you pick Region maximum, the radio may report its top level (for example 30 dBm in the US); that is the same thing.") {
                // A radio may report its legal maximum (30 dBm in the US) after being set to 0, so 30 is shown as the
                // region maximum: for a 30 dBm region they are the same power, and below that the radio reports its own cap.
                Picker("Transmit power", selection: Binding(get: { let dBm = draft.txPower ?? mesh.txPower ?? 0; return dBm >= 30 ? 0 : dBm },
                                                            set: { draft.txPower = $0 == (mesh.txPower ?? 0) ? nil : $0 })) {
                    Text("Region maximum (0, default)").tag(0)
                    ForEach(1...30, id: \.self) { Text("\($0) dBm").tag($0) }
                }
                .accessibilityIdentifier("mesh-set-txpower")
            }
            section("Hop limit", footer: "How many radios may pass your messages on. Default 3. 7 adds airtime and congestion on a busy public mesh, for everyone.") {
                Stepper("Hops: \(draft.hops ?? mesh.hopLimit ?? 3)", value: Binding(get: { draft.hops ?? mesh.hopLimit ?? 3 }, set: { draft.hops = $0 == (mesh.hopLimit ?? 3) ? nil : $0 }), in: 1...7)
                    .frame(minHeight: DLSize.control).accessibilityIdentifier("mesh-set-hops")
            }
            section("Radio name", footer: "Long name up to \(Meshtastic.maxLongName) bytes, short name up to \(Meshtastic.maxShortName). Everyone on the mesh sees them.") {
                TextField("Long name", text: $longName).autocorrectionDisabled().onChange(of: longName) { _, _ in stageName() }.accessibilityIdentifier("mesh-set-longname")
                TextField("Short name", text: $shortName).autocorrectionDisabled().textInputAutocapitalization(.characters)
                    .onChange(of: shortName) { _, _ in stageName() }
                    .accessibilityIdentifier("mesh-set-shortname")
            }
            section("Role", footer: "Client relays and shows up in the node list. Client Mute stays quiet and does not relay. Tracker is for a radio that reports its position.") {
                Picker("Role", selection: Binding(get: { role }, set: { draft.role = $0 == mesh.role ? nil : $0 })) {
                    Text("Client").tag(Meshtastic.Role.client)
                    Text("Client Mute").tag(Meshtastic.Role.clientMute)
                    Text("Tracker").tag(Meshtastic.Role.tracker)
                }
                .accessibilityIdentifier("mesh-set-role")
            }
            section("Location sharing", footer: "Your radio's GPS position goes out to everyone who can hear it. A lower precision shares a wider area. A channel with the public key is capped at about 700 m by the radio.") {
                Toggle("Share my location", isOn: Binding(get: { draft.shareLocation ?? mesh.sharesLocation }, set: { draft.shareLocation = $0 == mesh.sharesLocation ? nil : $0 }))
                    .frame(minHeight: DLSize.control).accessibilityIdentifier("mesh-set-location")
            }
            section("Modem preset", footer: "Changing this can stop you hearing the default public channel (LongFast) and other people's radios, until they use the same preset. Only change it if everyone you want to reach does too.") {
                Picker("Preset", selection: Binding(get: { draft.preset ?? mesh.modemPreset ?? 0 }, set: { if $0 == mesh.modemPreset { draft.preset = nil } else { pendingPreset = $0 } })) {
                    ForEach(Meshtastic.modemPresets, id: \.code) { Text($0.name).tag($0.code) }
                }
                .accessibilityIdentifier("mesh-set-preset")
            }
            section("Bluetooth PIN", footer: "Six digits, not starting with 0. After a change iOS must forget the radio (iOS Settings > Bluetooth) and pair again.") {
                SecureField("New 6-digit PIN", text: $pin).keyboardType(.numberPad).autocorrectionDisabled()
                    .accessibilityIdentifier("mesh-set-pin")
                    .onChange(of: pin) { _, new in draft.pin = new.count == 6 && new.first != "0" ? UInt32(new) : nil }
            }
            section("Power saving", footer: role == Meshtastic.Role.tracker
                    ? "Sleeps Bluetooth and the radio between reports, so DLChat will lose the connection. Only for a stand-alone tracker."
                    : "On a T-Echo and similar radios this only works in the Tracker role, so it is off the table until you pick that role.") {
                Toggle("Power saving", isOn: Binding(get: { draft.powerSaving ?? mesh.powerSaving ?? false }, set: { draft.powerSaving = $0 == (mesh.powerSaving ?? false) ? nil : $0 }))
                    // Turning it off is always allowed, so it can never get stuck on after a role change.
                    .disabled(locked || (role != Meshtastic.Role.tracker && (draft.powerSaving ?? mesh.powerSaving) != true)).frame(minHeight: DLSize.control)
                    .accessibilityIdentifier("mesh-set-powersaving")
            }
            section("Relay mode", footer: "Which messages this radio passes on. All is the normal choice. None is only for the Tracker role.") {
                Picker("Relay mode", selection: Binding(get: { relay }, set: { draft.relay = $0 == mesh.rebroadcastMode ? nil : $0 })) {
                    Text("All").tag(Meshtastic.Rebroadcast.all)
                    Text("Local only").tag(Meshtastic.Rebroadcast.localOnly)
                    Text("Known radios only").tag(Meshtastic.Rebroadcast.knownOnly)
                    Text("Core messages only").tag(Meshtastic.Rebroadcast.corePortnumsOnly)
                    if role == Meshtastic.Role.tracker { Text("None").tag(Meshtastic.Rebroadcast.none) }
                }
                .accessibilityIdentifier("mesh-set-relay")
            }
            section("Internet bridge (MQTT)", footer: "\"OK to share\" is only a request: gateways running official firmware honour it on channels with the default key. It is off unless someone turned it on. \"Ignore\" drops messages that came to you through an internet bridge.") {
                let now = mesh.mqtt ?? (okToMQTT: false, ignoreMQTT: false)
                Toggle("OK to share my messages to internet bridges", isOn: Binding(get: { draft.okToMQTT ?? now.okToMQTT }, set: { draft.okToMQTT = $0 == now.okToMQTT ? nil : $0 }))
                    .frame(minHeight: DLSize.control).accessibilityIdentifier("mesh-set-oktomqtt")
                Toggle("Ignore messages from internet bridges", isOn: Binding(get: { draft.ignoreMQTT ?? now.ignoreMQTT }, set: { draft.ignoreMQTT = $0 == now.ignoreMQTT ? nil : $0 }))
                    .frame(minHeight: DLSize.control).accessibilityIdentifier("mesh-set-ignoremqtt")
            }
        }
        // Not .disabled on the List itself: that also switches off scrolling, so a change in progress (or a
        // radio slow to come back from its restart) left the screen stuck. Only the controls lock.
        .tint(Color.dlGo)
        .listStyle(.grouped).listRowSeparatorTint(Color.dlHairline).scrollContentBackground(.hidden)
        .background(Color.dlNight)
        .navigationTitle("Radio settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { done() }.accessibilityIdentifier("mesh-settings-done")
            }
        }
        .onAppear { longName = mesh.radioName ?? ""; shortName = mesh.shortName ?? "" }
        .confirmationDialog("Change the modem preset?", isPresented: Binding(get: { pendingPreset != nil }, set: { if !$0 { pendingPreset = nil } }),
                            titleVisibility: .visible) {
            Button("Use this preset", role: .destructive) { draft.preset = pendingPreset; pendingPreset = nil }
            Button("Cancel", role: .cancel) { pendingPreset = nil }
        } message: {
            Text("You may stop hearing LongFast and other people's radios until they use the same preset. The channel name and frequency slot can change with it.")
        }
    }

    private var role: UInt64 { draft.role ?? mesh.role ?? Meshtastic.Role.client }
    private var relay: UInt64 { draft.relay ?? mesh.rebroadcastMode ?? Meshtastic.Rebroadcast.all }

    private func stageName() {
        let valid = !longName.trimmingCharacters(in: .whitespaces).isEmpty && !shortName.trimmingCharacters(in: .whitespaces).isEmpty
            && longName.utf8.count <= Meshtastic.maxLongName && shortName.utf8.count <= Meshtastic.maxShortName
        draft.longName = valid && longName != mesh.radioName ? longName : nil
        draft.shortName = valid && shortName != mesh.shortName ? shortName : nil
    }

    /// Sends everything picked as one saved batch, then leaves; with nothing picked it just leaves.
    private func done() {
        if draft.isEmpty { dismiss(); return }
        if mesh.apply(draft) { Haptics.success(); dismiss() } else { failed = true; Haptics.error() }
    }

    private func section<C: View>(_ title: String, footer: String, @ViewBuilder _ content: () -> C) -> some View {
        Section {
            content().font(.dl(.body)).foregroundStyle(Color.dlText).listRowBackground(Color.dlNight).disabled(locked)
        } header: {
            Text(title).font(.dl(.footnote, .semibold)).foregroundStyle(Color.dlSoft)
        } footer: {
            Text(footer).font(.dl(.footnote)).foregroundStyle(Color.dlSoft)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.dl(.subheadline)).foregroundStyle(Color.dlSoft).listRowBackground(Color.dlNight)
    }
}

/// Shown once after the first connect: DLChat reads the radio but never changes it by itself.
struct RadioPrivacyNote: View {
    let mesh: MeshtasticModel

    var body: some View {
        VStack(alignment: .leading, spacing: DLSpace.xs) {
            Text("Check your radio's privacy settings").font(.dl(.headline)).foregroundStyle(Color.dlText)
            Text("DLChat does not change your radio by itself. Radios often share their GPS position by default, so check location, GPS and region in the Meshtastic app. Anything you change from DLChat is a button you tap.")
                .font(.dl(.footnote)).foregroundStyle(Color.dlSoft).fixedSize(horizontal: false, vertical: true)
            Button("Got it") { Haptics.tap(); mesh.dismissPrivacyNote() }.buttonStyle(.dlSecondary)
                .accessibilityIdentifier("mesh-privacy-note-dismiss")
        }
        .padding(DLSpace.md).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.dlPanel, in: RoundedRectangle.key)
        .accessibilityIdentifier("mesh-privacy-note")
    }
}
