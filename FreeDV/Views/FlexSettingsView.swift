// SPDX-License-Identifier: LGPL-2.1-only
import SwiftUI

/// Embedded in Settings. Both network paths use the same slice and DAX controls.
struct FlexSettingsView: View {
    @ObservedObject var flex: FlexRadioController
    @ObservedObject private var link: SmartLink
    @State private var portText: String

    init(flex: FlexRadioController) {
        self.flex = flex
        self.link = flex.link
        _portText = State(initialValue: String(flex.settings.port))
    }

    private var locked: Bool { flex.isConnecting || flex.isConnected }

    var body: some View {
        Section("FlexRadio") {
            Picker("Network", selection: $flex.settings.smartLink) {
                Text("Local network").tag(false)
                Text("SmartLink").tag(true)
            }
            .pickerStyle(.segmented)
            .disabled(locked || flex.isDiscovering || link.busy)
        }

        if flex.settings.smartLink {
            SmartLinkSettings(link: link, disabled: locked)
        } else {
            localNetwork
        }

        Section {
            Picker("Slice", selection: $flex.settings.slice) {
                Text("Independent").tag(Int?.none)
                ForEach(0...7, id: \.self) { index in
                    Text("Shared slice \(index)").tag(Int?.some(index))
                }
            }
            .disabled(locked)
            Picker("DAX RX channel", selection: $flex.settings.dax) {
                ForEach(1...8, id: \.self) { channel in
                    Text("\(channel)").tag(channel)
                }
            }
            .disabled(locked)
            if flex.settings.slice == nil || flex.isConnected {
                FlexDial(flex: flex)
            }
        } header: {
            Text("SmartSDR")
        } footer: {
            if flex.isConnected {
                Text(flex.settings.slice == nil
                     ? "Tap the frequency to tune or the mode to choose Auto, DIGL or DIGU."
                     : "Frequency and mode changes affect the shared slice in SmartSDR.")
            } else if flex.settings.slice == nil {
                Text("An independent station needs a free GUI slot and an unused DAX channel. Tap the frequency to set the starting dial.")
            } else {
                Text("Match the numeric slice ID and DAX channel in SmartSDR. Tuning here or tapping a station retunes that shared slice.")
            }
        }

        Section {
            Toggle("Allow transmit", isOn: $flex.settings.allowTX)
                .disabled(locked)
            if flex.settings.allowTX {
                TxMicGainControl()
                if flex.isConnected {
                    FlexPowerControl(flex: flex)
                }
            }
        } footer: {
            if flex.settings.allowTX {
                Text("Connecting may take DAX TX from another client. For a shared slice, select it for TX and enable DAX in SmartSDR first. Check RF power before pressing PTT.")
            } else if locked {
                Text("Receive only. Disconnect before changing transmit permission.")
            } else {
                Text("Receive only. You can still tune the radio.")
            }
        }

        Section {
            if flex.isConnected && !flex.radioName.isEmpty {
                LabeledContent("Radio", value: flex.radioName)
            }
            if !flex.statusText.isEmpty {
                Text(flex.statusText).font(.subheadline)
            }
            if flex.isConnected && !flex.streamStatusText.isEmpty && flex.streamStatusText != flex.statusText {
                Text(flex.streamStatusText).font(.subheadline).foregroundStyle(.orange)
            }
            if locked {
                Button(flex.isConnecting ? "Cancel connection" : "Disconnect", role: .destructive) {
                    flex.disconnect()
                }
            } else {
                Button("Connect") { flex.connect() }
                    .disabled(!canConnect)
            }
        } header: {
            Text("Connection")
        } footer: {
            if flex.isConnected {
                Text("To decode DAX audio, tap Start on the Receiver tab.")
            }
        }
    }

    private var canConnect: Bool {
        if flex.settings.smartLink { return link.canConnect }
        return !flex.isDiscovering && validPort != nil &&
            !flex.settings.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var validPort: UInt16? {
        guard let port = UInt16(portText), port > 0 else { return nil }
        return port
    }

    private var localNetwork: some View {
        Section {
            Button {
                flex.discover()
            } label: {
                HStack {
                    Label(flex.isDiscovering ? "Listening for radios…" : "Discover radios",
                          systemImage: "antenna.radiowaves.left.and.right")
                    Spacer()
                    if flex.isDiscovering { ProgressView() }
                }
            }
            .disabled(flex.isDiscovering)

            ForEach(flex.radios) { radio in
                Button {
                    flex.settings.host = radio.host
                    flex.settings.port = radio.port
                    portText = String(radio.port)
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(radio.nickname.isEmpty ? radio.model : "\(radio.nickname) · \(radio.model)")
                            Text("\(radio.host)  ·  \(radio.serial)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if flex.settings.host == radio.host && flex.settings.port == radio.port {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }

            LabeledContent("Radio address") {
                TextField("IP or hostname", text: $flex.settings.host)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.asciiCapable)
                    .autocorrectionDisabled()
                    .multilineTextAlignment(.trailing)
            }
            LabeledContent("TCP port") {
                TextField("4992", text: $portText)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .onChange(of: portText) {
                        if let validPort { flex.settings.port = validPort }
                    }
            }
            if validPort == nil {
                Text("Enter a TCP port from 1 to 65535. SmartSDR normally uses 4992.")
                    .font(.caption).foregroundStyle(.orange)
            }
        } footer: {
            Text("Use a trusted LAN or VPN. Enter the address manually if this build lacks Apple’s multicast entitlement or broadcasts cannot reach you.")
        }
        .disabled(locked)
    }
}

/// The label follows the radio. The menu checkmark follows the tuning preference.
struct FlexDial: View {
    @ObservedObject var flex: FlexRadioController
    @State private var editing = false

    private var canEdit: Bool {
        flex.isConnected ? flex.canTune : !flex.isConnecting && flex.settings.slice == nil
    }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                editing = true
            } label: {
                HStack(spacing: 5) {
                    let hz = flex.isConnected ? flex.frequencyHz : flex.settings.frequencyHz
                    Text(hz > 0 ? flexMHz(hz) : "— MHz")
                        .font(.system(.headline, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Image(systemName: "pencil").font(.caption)
                }
            }
            .buttonStyle(.borderless)
            .disabled(!canEdit)
            .accessibilityHint(flex.isConnected ? "Tune in kilohertz" : "Set starting frequency in kilohertz")
            .sheet(isPresented: $editing) {
                FlexFrequencyEntry(flex: flex)
            }

            Spacer(minLength: 0)

            if flex.isConnected {
                Menu {
                    Picker("Tuning mode", selection: Binding(
                        get: { flex.preference }, set: { flex.selectMode($0) }
                    )) {
                        ForEach(FlexMode.allCases, id: \.self) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(flex.modeName.isEmpty ? "Mode" : flex.modeName)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .font(.system(.subheadline, design: .monospaced, weight: .semibold))
                    .foregroundStyle(.cyan)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.cyan.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.borderless)
                .disabled(!flex.canTune)
            }
        }
    }
}

func flexMHz(_ hz: UInt64) -> String {
    String(format: "%.6f MHz", Double(hz) / 1_000_000)
}

private struct FlexFrequencyEntry: View {
    @ObservedObject var flex: FlexRadioController
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var text = ""

    /// Keep integer Hz throughout. A fractional kHz entry has at most three digits.
    private var hz: UInt64? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        let parts = input.split(separator: ".", omittingEmptySubsequences: false)
        guard let whole = parts.first, !whole.isEmpty, parts.count <= 2 else { return nil }
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard fraction.count <= 3, input.allSatisfy({ $0.isNumber || $0 == "." }),
              let result = UInt64(String(whole) + fraction.padding(toLength: 3, withPad: "0", startingAt: 0)),
              (1...1_000_000_000_000).contains(result) else { return nil }
        return result
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("kHz") {
                        TextField("14236", text: $text)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .focused($focused)
                    }
                    if let hz {
                        Text(flexMHz(hz)).monospacedDigit()
                    } else {
                        Text("Use a positive frequency with up to three decimal places.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                } footer: {
                    if let slice = flex.settings.slice {
                        Text("SmartSDR will also tune shared slice \(slice).")
                    }
                }
            }
            .navigationTitle(flex.isConnected ? "Tune FlexRadio" : "Starting frequency")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Set") {
                        if let hz { flex.setFrequency(hz) }
                        dismiss()
                    }
                    .disabled(hz == nil || flex.isConnecting || (flex.isConnected && !flex.canTune))
                }
            }
            .onAppear {
                let value = flex.isConnected ? flex.frequencyHz : flex.settings.frequencyHz
                text = value % 1000 == 0 ? String(value / 1000) : String(format: "%.3f", Double(value) / 1000)
                focused = true
            }
            .onChange(of: flex.isConnected) { dismiss() }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Preview a drag locally and issue only one RF drive command on release.
struct FlexPowerControl: View {
    @ObservedObject var flex: FlexRadioController
    @State private var preview: Int?

    var body: some View {
        HStack {
            Text("RF power")
            Slider(value: Binding(
                get: { Double(min(flex.maxPower, preview ?? flex.power ?? 0)) },
                set: { preview = Int($0) }
            ), in: 0...Double(max(1, flex.maxPower)), step: 1) { editing in
                if !editing, let value = preview {
                    preview = nil
                    if flex.canSetPower && value <= flex.maxPower {
                        flex.setPower(value)
                    }
                }
            }
            .accessibilityLabel("RF power")
            .disabled(!flex.canSetPower || flex.maxPower <= 0)
            Text((preview ?? flex.power).map { "\($0)%" } ?? "—")
                .monospacedDigit()
                .frame(minWidth: 44, alignment: .trailing)
        }
        .font(.subheadline)
        .onChange(of: flex.canSetPower) { if !flex.canSetPower { preview = nil } }
    }
}
