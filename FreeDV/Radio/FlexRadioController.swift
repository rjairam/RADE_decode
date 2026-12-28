// SPDX-License-Identifier: LGPL-2.1-only
import Combine
import Darwin
import Foundation
import Network

@MainActor
final class FlexRadioController: ObservableObject {
    let link = SmartLink()
    @Published var settings = FlexSettings.saved {
        didSet { FlexSettings.saved = settings }
    }
    @Published private(set) var radios = [FlexAdvertisement]()
    @Published private(set) var isDiscovering = false
    @Published private(set) var isConnecting = false
    @Published private(set) var statusText = ""
    @Published private(set) var preference: FlexMode = .auto
    @Published private(set) var session: FlexSession?
    @Published private(set) var streamStatusText = ""
    @Published private(set) var watts: Double?
    @Published private(set) var swr: Double?
    var onRxAudio: (([Int16]) -> Void)?
    var onTXEnded: (() -> Void)?
    private var discovery: FlexDatagrams?
    private var scan: Task<Void, Never>?
    private var connection: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var request: Task<Void, Never>?
    private var warning = ""

    var isConnected: Bool { session?.connected == true }
    var isTransmitting: Bool { session?.confirmed == true }
    var frequencyHz: UInt64 { session?.frequency ?? 0 }
    var modeName: String { session?.mode ?? "" }
    var radioName: String {
        guard let session, session.connected else { return "FlexRadio" }
        return "FlexRadio · Slice \(session.slice) · DAX \(settings.dax)"
    }
    var canTune: Bool { session?.canTune == true }
    var canPTT: Bool { session?.canKey == true || isTransmitting }
    var canSetPower: Bool { session?.canSetPower == true }
    var power: Int? { session?.status.power }
    var maxPower: Int { session?.status.limit ?? 100 }

    func discover() {
        guard !isConnecting, !isConnected, !isDiscovering else { return }
        radios = []
        statusText = ""
        do {
            discovery = try FlexDatagrams(port: 4992, queue: .main) { [weak self] packet, sender in
                guard let self, self.isDiscovering else { return }
                var address = sender.sin_addr
                var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &address, &text, socklen_t(text.count)) != nil,
                      let radio = FlexAdvertisement.parse(packet, source: String(cString: text)),
                      !self.radios.contains(where: { $0.id == radio.id }), self.radios.count < 64 else { return }
                self.radios.append(radio)
            }
            isDiscovering = true
            scan = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self else { return }
                self.discovery = nil
                self.isDiscovering = false
                if self.radios.isEmpty {
                    self.statusText = "No broadcasts received. Enter the radio’s IPv4 address manually."
                }
            }
        } catch { statusText = error.localizedDescription }
    }

    func connect() {
        guard !isConnecting, !isConnected, !isDiscovering else { return }
        isConnecting = true
        warning = ""
        statusText = "Connecting…"
        connection = Task { [weak self] in
            guard let self else { return }
            do {
                var config = settings
                let remote = config.smartLink ? try await link.prepare() : nil
                try Task.checkCancellation()
                if let remote {
                    config.host = remote.host
                    config.port = remote.tcpPort
                }
                let client = try FlexSession(settings: config, v2: RADEMode.v2Enabled,
                                             parameters: remote?.parameters() ?? .tcp,
                                             wanHandle: remote?.handle, udpPort: remote?.udpPort ?? 4991)
                session = client
                client.onAudio = onRxAudio
                client.onFailure = { [weak self, weak client] reason in
                    guard let self, let client, self.session === client else { return }
                    self.end(reason)
                }
                client.onChange = { [weak self] in self?.refresh() }
                try await client.start()
                guard !Task.isCancelled, session === client else { client.close(); return }
                isConnecting = false
                refresh()
                monitor = Task { [weak self, weak client] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled, let self, let client, self.session === client else { return }
                        self.refresh()
                    }
                }
            } catch {
                if !Task.isCancelled { end(error.localizedDescription) }
            }
        }
    }

    private func refresh() {
        guard let session, session.connected else { return }
        objectWillChange.send()
        if settings.slice == nil, frequencyHz != 0, settings.frequencyHz != frequencyHz {
            settings.frequencyHz = frequencyHz
        }
        let audioOK = session.audio?.receiving == true
        let message = isTransmitting ? "Transmitting" : (audioOK ? "DAX audio received" : "Waiting for DAX audio")
        if statusText != message { statusText = message }
        let detail = !warning.isEmpty ? warning : (!audioOK && !session.keyed ? "Waiting for DAX audio" : "")
        if streamStatusText != detail { streamStatusText = detail }
        let levels = session.keyedAt.flatMap { session.audio?.levels(since: $0) }
        if watts != levels?.watts { watts = levels?.watts }
        if swr != levels?.swr { swr = levels?.swr }
    }

    func disconnect() {
        end(session?.keyed == true ? "Disconnected during PTT. Check the radio immediately." : "Disconnected")
    }

    private func end(_ reason: String) {
        scan?.cancel()
        discovery = nil
        isDiscovering = false
        connection?.cancel()
        monitor?.cancel()
        request?.cancel()
        request = nil
        session?.close()
        session = nil
        onTXEnded?()
        isConnecting = false
        preference = .auto
        statusText = reason
        streamStatusText = ""
        watts = nil
        swr = nil
    }

    private func perform(_ operation: @escaping (FlexSession) async throws -> Void) {
        guard let client = session, client.connected else { return }
        Task { [weak self] in
            guard let self, session === client else { return }
            warning = ""
            do { try await operation(client) }
            catch {
                guard session === client else { return }
                warning = error.localizedDescription
            }
            if session === client { refresh() }
        }
    }

    func setFrequency(_ hz: UInt64) {
        guard hz > 0, hz <= 1_000_000_000_000 else { return }
        if !isConnected {
            if !isConnecting, settings.slice == nil { settings.frequencyHz = hz }
            return
        }
        guard canTune else { return }
        perform { [preference] in try await $0.tune(hz, preference: preference) }
    }

    func selectMode(_ mode: FlexMode) {
        guard canTune else { return }
        perform { [weak self] client in
            try await client.selectMode(mode)
            if self?.session === client { self?.preference = mode }
        }
    }

    func setPower(_ level: Int) {
        guard canSetPower else { return }
        perform { try await $0.setPower(level) }
    }

    /// Only start the microphone, RADE encoder and Reporter TX announcement
    /// after this station's interlock has actually confirmed the request.
    func requestPTT(ready: @escaping () -> Void) {
        guard request == nil, let client = session, client.canKey else { return }
        request = Task { [weak self] in
            guard let self, !Task.isCancelled, session === client else { return }
            do {
                try await client.key()
                if !Task.isCancelled, session === client, client.confirmed { ready() }
            } catch is CancellationError {
                // Key-up won the race with the interlock. Nothing to start.
            } catch {
                if !Task.isCancelled, session === client {
                    warning = error.localizedDescription
                    refresh()
                }
            }
            if !Task.isCancelled { request = nil }
        }
    }

    func releasePTT() {
        // Suppress the mic callback even if confirmation is already queued.
        // Send release independently of any slow key-on acknowledgement.
        request?.cancel()
        request = nil
        guard let client = session, client.keyed else { return }
        Task { try? await client.release() }
    }
}
