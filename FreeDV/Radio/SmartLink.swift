// SPDX-License-Identifier: LGPL-2.1-only
import Foundation
import Combine

/// Shared by Settings and the FlexRadio controller. UserDefaults holds only
/// public identifiers and confirmed fingerprints. Remembered grants use Keychain.
@MainActor
final class SmartLink: ObservableObject {
    @Published var clientID = UserDefaults.standard.string(forKey: "smartLinkClient") ?? ""
    @Published var remember = false
    @Published var serial = UserDefaults.standard.string(forKey: "smartLinkRadio") ?? "" {
        didSet { UserDefaults.standard.set(serial, forKey: "smartLinkRadio") }
    }
    @Published private(set) var radios = [SmartLinkRadio]()
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    @Published private(set) var signedIn = false
    @Published private(set) var hasSavedLogin = false
    @Published private var pins = UserDefaults.standard.dictionary(forKey: "smartLinkPins") as? [String: String] ?? [:]
    private var session: SmartLinkSession?

    init() {
        if let grant = SmartLinkGrant.load() {
            clientID = grant.client
            remember = true
            hasSavedLogin = true
        }
    }

    var fingerprint: String? { pins[serial].flatMap(SmartLinkWire.normalizedPin) }
    var canConnect: Bool {
        !busy && signedIn && fingerprint != nil && radios.contains { $0.id == serial && $0.reachable }
    }

    func pair(_ pin: String, to selected: String) {
        guard !busy, serial == selected, radios.contains(where: { $0.id == selected }),
              let normalized = SmartLinkWire.normalizedPin(pin) else { return }
        pins[selected] = normalized
        UserDefaults.standard.set(pins, forKey: "smartLinkPins")
        message = ""
    }

    func signOut() {
        guard !busy else { return }
        session = nil
        signedIn = false
        radios = []
        message = ""
        do {
            try SmartLinkGrant.forget()
            hasSavedLogin = false
            remember = false
        } catch { message = error.localizedDescription }
    }

    /// Persist a rotated refresh token before contacting the broker, even
    /// when the next operation fails because the radio is offline.
    private func accept(_ next: SmartLinkSession) throws {
        if remember {
            guard let grant = next.grant else {
                throw SmartLinkError("No refresh grant issued. Turn off Remember login and sign in again.")
            }
            try grant.save()
            hasSavedLogin = true
        }
        session = next
        signedIn = true
    }

    private func token() async throws -> String {
        if let session, session.expires > Date().timeIntervalSince1970 + 10 { return session.token }
        guard let grant = session?.grant ?? (hasSavedLogin ? SmartLinkGrant.load() : nil),
              grant.client == clientID else {
            throw SmartLinkError("Your SmartLink session expired. Sign out and sign in again.")
        }
        let next = try await SmartLinkAuth.refresh(grant)
        try accept(next)
        return next.token
    }

    func loadRadios() async {
        guard !busy else { return }
        busy = true
        message = ""
        defer { busy = false }
        do {
            if !signedIn && !hasSavedLogin {
                clientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
                try accept(await SmartLinkAuth.signIn(client: clientID, remember: remember))
                UserDefaults.standard.set(clientID, forKey: "smartLinkClient")
            }
            let list = try await SmartLinkDirectory.list(token: token())
            if !list.contains(where: { $0.id == serial }) { serial = list.first?.id ?? "" }
            radios = list
            if list.isEmpty { message = "No radios listed. Register your radio in SmartSDR." }
        } catch { message = error.localizedDescription }
    }

    func readLAN(_ address: String) async -> String? {
        guard !busy, radios.contains(where: { $0.id == serial }) else { return nil }
        busy = true
        message = ""
        defer { busy = false }
        do {
            let host = address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard SmartLinkWire.privateLAN(host) else { throw SmartLinkError("Enter the radio’s private LAN IPv4 address.") }
            // Some radios only accept a TLS handshake after broker authorization.
            // Discard this handle and request a fresh one when connecting.
            _ = try await SmartLinkDirectory.connect(token: token(), serial: serial)
            return try await SmartLinkEndpoint.inspect(host)
        } catch {
            message = error.localizedDescription
            return nil
        }
    }

    func prepare() async throws -> SmartLinkEndpoint {
        guard canConnect, let pin = fingerprint else {
            throw SmartLinkError("Sign in and pair the selected radio on its trusted LAN first.")
        }
        busy = true
        defer { busy = false }
        let (radio, handle) = try await SmartLinkDirectory.connect(token: token(), serial: serial)
        try Task.checkCancellation()
        return SmartLinkEndpoint(host: radio.host, tcpPort: radio.tcpPort, udpPort: radio.udpPort,
                                 handle: handle, fingerprint: pin)
    }
}
