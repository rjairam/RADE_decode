// SPDX-License-Identifier: LGPL-2.1-only
import SwiftUI

struct SmartLinkSettings: View {
    @ObservedObject var link: SmartLink
    let disabled: Bool
    @State private var lanHost = ""
    @State private var manualPin = ""
    @State private var pending: Pairing?

    private struct Pairing: Identifiable {
        let id: String
        let pin: String
        let host: String
    }

    var body: some View {
        Section {
            if !link.signedIn && !link.hasSavedLogin {
                TextField("Public native client ID", text: $link.clientID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Toggle("Remember login on this iPhone", isOn: $link.remember)
                Button("Sign in with SmartLink") { Task { await link.loadRadios() } }
                    .disabled(link.clientID.isEmpty)
            } else {
                Button(link.signedIn ? "Refresh radios" : "Use saved login") { Task { await link.loadRadios() } }
                Button("Sign out and forget login", role: .destructive) { link.signOut() }
            }
            if link.busy { ProgressView("Contacting SmartLink…") }
            if !link.message.isEmpty { Text(link.message).font(.footnote).foregroundStyle(.orange) }
            if !link.radios.isEmpty {
                Picker("Radio", selection: $link.serial) {
                    ForEach(link.radios) { radio in
                        Text("\(radio.name) · \(radio.id)").tag(radio.id)
                    }
                }
                if link.radios.first(where: { $0.id == link.serial })?.reachable == false {
                    Text("Check the radio’s SmartLink network test. Both TCP and UDP ports must be available.")
                        .font(.footnote).foregroundStyle(.orange)
                } else {
                    pairing
                }
            }
        } header: {
            Text("SmartLink")
        } footer: {
            if !link.signedIn {
                Text("Browser sign-in requires a public client ID registered with FlexRadio for this iOS app.")
            } else {
                Text("SmartLink encrypts radio control. DAX audio travels separately over unencrypted UDP.")
            }
        }
        .disabled(disabled || link.busy)
        .onChange(of: link.serial) { lanHost = ""; manualPin = ""; pending = nil }
        .alert(item: $pending) { pair in
            Alert(title: Text("Pair radio \(pair.id)?"),
                  message: Text("Confirm the certificate on your trusted LAN before accepting.\n\(pair.host)\n\(pair.pin)"),
                  primaryButton: .default(Text("Pair")) { link.pair(pair.pin, to: pair.id) },
                  secondaryButton: .cancel())
        }
    }

    @ViewBuilder private var pairing: some View {
        if let pin = link.fingerprint {
            Label("Certificate paired", systemImage: "lock.shield")
            Text(pin).font(.caption.monospaced()).textSelection(.enabled)
        }
        DisclosureGroup(link.fingerprint == nil ? "Pair on trusted LAN" : "Replace paired certificate") {
            TextField("Radio LAN IPv4 address", text: $lanHost)
                .keyboardType(.decimalPad)
            Button("Read LAN certificate") {
                let serial = link.serial, address = lanHost
                Task {
                    if let pin = await link.readLAN(address) {
                        pending = Pairing(id: serial, pin: pin, host: address)
                    }
                }
            }
            .disabled(lanHost.isEmpty)

            TextField("Or paste verified SHA-256 fingerprint", text: $manualPin, axis: .vertical)
                .font(.footnote.monospaced())
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button("Check fingerprint") {
                if let pin = SmartLinkWire.normalizedPin(manualPin) {
                    pending = Pairing(id: link.serial, pin: pin, host: "Manual SHA-256 fingerprint")
                }
            }
            .disabled(SmartLinkWire.normalizedPin(manualPin) == nil)
        }
    }
}
