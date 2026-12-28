// SPDX-License-Identifier: LGPL-2.1-only
// Port of RADE_decode_Android's FlexControl and FlexSession.
import Foundation
import Network

/// Owns exactly one TCP/UDP pair. Never reuse a session after disconnect.
/// Control is main-actor serialized. Audio is delivered on FlexAudio's queue.
@MainActor
final class FlexSession {
    private let settings: FlexSettings
    private let v2: Bool
    private let wire: FlexWire
    private let wanHandle: String?
    private let udpPort: UInt16
    private var station: UInt32 = 0
    private var created = false
    private var rxStream: UInt32?
    private var txStream: UInt32?
    private var restoreMic = false
    private var legacyTX = false
    private var changing = false
    private var tuneFailed = false
    private var modeFailed = false
    private var powerUnknown = false
    private var releasing = false
    private var keyGeneration = 0
    private var keyedFrequency: UInt64 = 0
    private var keyedMode = ""
    private var watchdog: Task<Void, Never>?

    private(set) var audio: FlexAudio?
    private(set) var status = FlexStatus()
    private(set) var slice = -1
    private(set) var connected = false
    private(set) var keyed = false
    private(set) var keyedAt: TimeInterval?
    var confirmed: Bool { keyedAt != nil }
    var onAudio: (([Int16]) -> Void)?
    var onFailure: ((String) -> Void)?
    var onChange: (() -> Void)?

    init(settings: FlexSettings, v2: Bool, parameters: NWParameters = .tcp,
         wanHandle: String? = nil, udpPort: UInt16 = 4991) throws {
        guard (1...8).contains(settings.dax), settings.slice.map({ (0...7).contains($0) }) ?? true,
              settings.frequencyHz > 0, udpPort > 0, settings.smartLink == (wanHandle != nil) else {
            throw FlexError("Check the FlexRadio connection, DAX channel, slice and dial frequency.")
        }
        self.settings = settings
        self.v2 = v2
        self.wanHandle = wanHandle
        self.udpPort = udpPort
        wire = try FlexWire(host: settings.host.trimmingCharacters(in: .whitespacesAndNewlines),
                            port: settings.port, parameters: parameters)
        wire.onStatus = { [weak self] in self?.update($0) }
        wire.onFailure = { [weak self] in self?.fail($0) }
    }

    private var target: FlexStatus.Slice? { status.slices[slice] }
    var frequency: UInt64 { target?.hz ?? 0 }
    var mode: String { target?.mode ?? "" }
    private var ownsSlice: Bool { station != 0 && target?.owner == station && frequency > 0 }
    private var matches: Bool { ownsSlice && target?.dax == settings.dax }
    private var idle: Bool { status.receiving && !status.tune }
    var canTune: Bool { connected && matches && idle && !keyed && !changing }

    private var hasTX: Bool {
        guard let id = txStream, let stream = status.streams[id] else { return false }
        return stream.owner == wire.handle && stream.type == "dax_tx" &&
            (stream.tx == true || (legacyTX && stream.tx == nil))
    }
    private var txRoute: Bool {
        matches && target?.tx == true && status.daxSource == true &&
            !status.slices.contains { $0.key != slice && $0.value.owner == station && $0.value.tx }
    }
    private var validTX: Bool {
        txRoute && hasTX && target?.xit == false && !status.tune &&
            ["DIGU", "DIGL", "USB", "LSB"].contains(mode)
    }
    private var ourTransmission: Bool {
        status.interlock == "TRANSMITTING" && (status.txOwner == station || status.txOwner == wire.handle)
    }
    var canKey: Bool {
        canTune && !tuneFailed && !modeFailed && !powerUnknown && validTX &&
            status.interlock == "READY" && status.txAllowed != false && audio?.receiving == true
    }
    var canSetPower: Bool {
        connected && !changing && validTX && status.powerAllowed && status.power != nil &&
            (status.limit ?? 0) > 0 && (keyed ? confirmed && ourTransmission : status.interlock == "READY")
    }

    func start() async throws {
        do {
            let address = try await wire.open(wanHandle: wanHandle)
            let dax = try FlexAudio(address: address, port: udpPort, wan: wanHandle != nil,
                                    onAudio: onAudio ?? { _ in }) { [weak self] message in
                DispatchQueue.main.async { self?.fail(message) }
            }
            audio = dax
            dax.register(handle: wire.handle)
            if settings.slice == nil { try await wire.command("client gui") }
            try await wire.optional("client program RADE")
            if settings.slice == nil { try await wire.optional("client station RADE") }
            try await wire.optional("client set enforce_network_mtu=1 network_mtu=1200")
            if wanHandle == nil { try await wire.command("client udpport \(dax.port)") }
            try await wire.optional("client set send_reduced_bw_dax=true")
            if settings.slice != nil { try await wire.command("sub client all") }
            try await wire.command("sub slice all")
            try await wire.command("sub radio all")
            if let index = settings.slice { try await attach(index) }
            try await wire.command("sub tx all")
            if settings.slice == nil { try await standalone() }
            try await wire.optional("sub stream all")
            try await wire.wait("Assign DAX RX \(settings.dax) to slice \(slice) in SmartSDR.") { matches }
            let id = try await createStream("dax_rx", options: " dax_channel=\(settings.dax)")
            rxStream = id
            try await wire.optional("audio stream \(id.flexHex) slice \(slice) gain 50")
            if settings.allowTX { try await configureTX() }
            guard !wire.closed, matches, validRX else { throw FlexError("DAX assignment changed during setup.") }
            dax.listen(stream: id)
            connected = true
            onChange?()
            if txStream != nil {
                Task { [weak self] in
                    guard let self, let reply = try? await wire.command("meter list") else { return }
                    for meter in dax.configureMeters(reply) {
                        try? await wire.optional("sub meter \(meter)")
                    }
                }
            }
        } catch {
            close()
            throw error
        }
    }

    private func attach(_ index: Int) async throws {
        slice = index
        try await wire.wait("No SmartSDR station on slice \(index).") {
            guard let owner = target?.owner, owner != 0 else { return false }
            return status.clients[owner] != nil
        }
        guard let owner = target?.owner, let client = status.clients[owner] else {
            throw FlexError("SmartSDR station left.")
        }
        station = owner
        let reply = try await wire.command("client bind client_id=\(client)")
        guard (reply.isEmpty || UInt32.flexID(reply) == station), status.clients[station] == client else {
            throw FlexError("SmartSDR station changed during binding.")
        }
    }

    private func mhz(_ hz: UInt64) -> String {
        String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), Double(hz) / 1e6)
    }

    private func standalone() async throws {
        station = wire.handle
        let occupied = try await wire.command("slice list").split(separator: " ").compactMap { Int($0) }
        try await wire.wait("Missing FlexRadio slice inventory.") {
            occupied.allSatisfy { status.slices[$0]?.owner != nil }
        }
        try await wire.wait("Missing SmartSDR interlock status.") { !status.interlock.isEmpty }
        guard idle else { throw FlexError("Wait for the radio to finish transmitting.") }
        let own = status.slices.filter { $0.value.owner == station }
        let hz = settings.frequencyHz
        let sideband = FlexMode.auto.sideband(hz: hz, v2: v2)
        if let restored = own.first(where: { $0.value.active }) ?? own.first {
            slice = restored.key
        } else {
            let reply = try await wire.command("slice create freq=\(mhz(hz)) mode=\(sideband)")
            guard let index = Int(reply), (0...7).contains(index) else { throw FlexError("Invalid new slice ID.") }
            slice = index
            created = true
        }
        try await wire.wait("Radio did not report our slice.") { ownsSlice }
        guard !status.slices.contains(where: { $0.key != slice && $0.value.dax == settings.dax }) else {
            throw FlexError("DAX RX \(settings.dax) is busy. Choose another channel.")
        }
        // Even newly created slices can recall a previous band's saved dial.
        if frequency != hz { try await tuneDial(hz) }
        if mode != sideband { try await changeSlice("mode=\(sideband)") }
        if target?.dax != settings.dax { try await changeSlice("dax=\(settings.dax)") }
        try await wire.command("sub slice all")
        try await wire.wait("Radio did not confirm the DAX assignment and mode.") {
            matches && mode == sideband && frequency == hz
        }
    }

    private func changeSlice(_ field: String) async throws {
        guard ownsSlice, idle, !keyed else { throw FlexError("Slice unavailable or radio busy.") }
        try await wire.command("slice set \(slice) \(field)")
    }

    private func createStream(_ type: String, options: String = "") async throws -> UInt32 {
        let command = "stream create type=\(type)\(options)"
        let reply: String
        do { reply = try await wire.command(command) }
        catch let error as FlexError where error.code == 0x50000064 {
            // WAN UDP registration can arrive just after the stream request.
            try await Task.sleep(for: .milliseconds(250))
            reply = try await wire.command(command)
        }
        if let id = UInt32.flexID(reply), id != 0 { return id }
        // Firmware may return a bare acknowledgement plus a stream status.
        var found: UInt32?
        try await wire.wait("Missing \(type) stream ID.") {
            let candidates = status.streams.filter { id, item in
                id != 0 && item.owner == wire.handle && item.type == type &&
                    (type != "dax_rx" || item.channel == settings.dax)
            }
            found = candidates.count == 1 ? candidates.first?.key : nil
            return found != nil
        }
        guard let found else { throw FlexError("Ambiguous DAX stream.") }
        return found
    }

    private func configureTX() async throws {
        try await wire.wait("No TX source or interlock status.") { status.daxSource != nil && !status.interlock.isEmpty }
        guard matches, idle else { throw FlexError("FlexRadio transmitter is busy.") }
        if settings.slice == nil {
            if target?.tx != true {
                try await changeSlice("tx=1")
                try await wire.command("sub slice all")
            }
            if status.daxSource == false && matches && idle {
                restoreMic = true
                try await wire.command("transmit set dax=1")
                if status.daxSource != true { try await wire.command("sub tx all") }
            }
        }
        try await wire.wait("Select slice \(slice) for TX and enable DAX TX in SmartSDR.") { txRoute && idle }
        let id = try await createStream("dax_tx")
        txStream = id
        try await wire.wait("Unconfirmed DAX TX stream ownership.") {
            status.streams[id]?.owner == wire.handle && status.streams[id]?.type == "dax_tx"
        }
        guard txRoute, idle else { throw FlexError("TX routing changed.") }
        do {
            try await wire.command("stream set \(id.flexHex) tx=1")
        } catch let error as FlexError where error.code != nil {
            if !hasTX {
                guard [0x50000016, 0x5000002c, 0x5000002d].contains(error.code),
                      txRoute, idle, status.streams[id]?.owner == wire.handle else { throw error }
                try await wire.command("dax audio set \(settings.dax) slice=\(slice) tx=1")
                legacyTX = true
            }
        }
        try await wire.wait("Radio did not grant DAX TX.") { hasTX && txRoute }
    }

    private func tuneDial(_ hz: UInt64) async throws {
        guard ownsSlice, idle, hz > 0, !keyed else { throw FlexError("Cannot tune while the radio is busy.") }
        try await wire.command("slice tune \(slice) \(mhz(hz)) autopan=1")
        // The command originator may get only an acknowledgement. Refresh
        // actual radio state before selecting a sideband or saving the dial.
        try await wire.command("sub slice all")
        try await wire.wait("Radio did not confirm the frequency.") { ownsSlice && frequency == hz }
    }

    private func apply(_ preference: FlexMode, hz: UInt64) async throws {
        let wanted = preference.sideband(hz: hz, v2: v2)
        if mode != wanted {
            try await changeSlice("mode=\(wanted)")
            try await wire.command("sub slice all")
        }
        try await wire.wait("Radio did not confirm \(wanted).") { matches && mode == wanted && frequency == hz }
    }

    func tune(_ hz: UInt64, preference: FlexMode) async throws {
        guard canTune else { throw FlexError("Radio busy.") }
        changing = true
        tuneFailed = true
        onChange?()
        defer { changing = false; onChange?() }
        try await tuneDial(hz)
        try await apply(preference, hz: hz)
        if txStream != nil { try await wire.optional("sub tx all") }
        tuneFailed = false
        modeFailed = false
    }

    func selectMode(_ preference: FlexMode) async throws {
        guard canTune else { throw FlexError("Radio busy.") }
        changing = true
        modeFailed = true
        onChange?()
        defer { changing = false; onChange?() }
        try await apply(preference, hz: frequency)
        modeFailed = false
    }

    func setPower(_ level: Int) async throws {
        guard canSetPower, let limit = status.limit, (0...limit).contains(level) else {
            throw FlexError("RF power adjustment unavailable.")
        }
        if status.power == level && !powerUnknown { return }
        changing = true
        onChange?()
        defer { changing = false; onChange?() }
        let revision = status.powerRevision
        let previousError = powerUnknown
        powerUnknown = true
        do { try await wire.command("transmit set rfpower=\(level)") }
        catch let error as FlexError where error.code != nil {
            powerUnknown = previousError
            throw error
        }
        if status.powerRevision == revision {
            do { try await wire.command("sub tx all") }
            catch { throw FlexError("RF power unconfirmed. Set power again or reconnect before TX.") }
        }
        try await wire.wait("RF power unconfirmed. Set power again or reconnect before TX.") {
            status.powerRevision > revision && status.power != nil
        }
        powerUnknown = false
        if let actual = status.power, actual != level {
            throw FlexError("Radio reported \(actual)% instead of \(level)%.")
        }
    }

    func key() async throws {
        guard canKey, let id = txStream else { throw FlexError("FlexRadio is not ready to transmit.") }
        keyGeneration += 1
        let generation = keyGeneration
        keyedFrequency = frequency
        keyedMode = mode
        keyed = true
        onChange?()
        do {
            try await wire.command("xmit 1", timeout: 1.8)
            try await wire.wait("Missing FlexRadio TX confirmation.", seconds: 1.5) {
                generation != keyGeneration || !keyed || releasing || (ourTransmission && validTX)
            }
            guard generation == keyGeneration, keyed, !releasing, ourTransmission, validTX else { throw CancellationError() }
            keyedAt = ProcessInfo.processInfo.systemUptime
            audio?.startTX(stream: id)
            watchdog = Task { [weak self] in
                try? await Task.sleep(for: .seconds(180))
                if !Task.isCancelled { self?.fail("Three-minute TX timeout.") }
            }
            onChange?()
        } catch {
            if generation == keyGeneration && keyed && !releasing {
                // A cancelled key request must still be able to send xmit 0.
                try await Task { try await self.release() }.value
            }
            throw error
        }
    }

    func release() async throws {
        guard keyed, !releasing else { return }
        keyGeneration += 1
        releasing = true
        watchdog?.cancel()
        keyedAt = nil
        audio?.stopTX()
        onChange?()
        do {
            // A short tap can leave the original READY cached while key-on
            // is still pending. Only a new radio report can confirm release.
            let revision = status.interlockRevision
            try await wire.command("xmit 0", timeout: 1.8)
            try await wire.wait("No PTT release.", seconds: 1.5) {
                status.interlockRevision > revision && status.receiving
            }
            keyed = false
            releasing = false
            onChange?()
        } catch {
            fail("No response to key-up.")
            throw error
        }
    }

    private var validRX: Bool {
        guard let id = rxStream else { return false }
        guard let rx = status.streams[id] else { return true } // Some radios only return a reply ID.
        return (rx.owner == nil || rx.owner == wire.handle) && (rx.type == nil || rx.type == "dax_rx") &&
            (rx.channel == nil || rx.channel == settings.dax) && (rx.slice == nil || rx.slice == slice)
    }

    private func update(_ message: String) {
        status.update(message)
        guard connected else { return }
        let removed = status.removedStream.map { $0 == rxStream || $0 == txStream } ?? false
        if !matches || removed || !validRX || (settings.slice != nil && status.clients[station] == nil) {
            fail("SmartSDR station, slice or DAX assignment changed.")
        } else if txStream != nil && !hasTX {
            fail("Lost DAX TX ownership.")
        } else if keyed && !releasing &&
                    (!validTX || keyedFrequency != frequency || keyedMode != mode || (confirmed && !ourTransmission)) {
            fail("FlexRadio TX routing or interlock changed.")
        } else {
            onChange?()
        }
    }

    private func fail(_ reason: String) {
        guard !wire.closed else { return }
        let warning = keyed ? " Check the radio immediately. PTT release unconfirmed." : ""
        close()
        onFailure?(reason + warning)
    }

    func close() {
        guard !wire.closed else { return }
        connected = false
        watchdog?.cancel()
        audio?.close()
        var cleanup: [String] = []
        if keyed { cleanup.append("xmit 0") }
        if hasTX, let txStream {
            if !legacyTX { cleanup.append("stream set \(txStream.flexHex) tx=0") }
            else if matches { cleanup.append("dax audio set \(settings.dax) slice=\(slice) tx=0") }
        }
        if restoreMic && status.daxSource == true && ownsSlice { cleanup.append("transmit set dax=0") }
        for id in [txStream, rxStream].compactMap({ $0 }) {
            if let owner = status.streams[id]?.owner, owner != wire.handle { continue }
            cleanup.append("stream remove \(id.flexHex)")
        }
        if created && target?.owner == wire.handle { cleanup.append("slice remove \(slice)") }
        wire.close(cleanup)
        keyed = false
        keyedAt = nil
    }
}
