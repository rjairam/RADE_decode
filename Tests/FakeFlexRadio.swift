// SPDX-License-Identifier: LGPL-2.1-only
import Darwin
import Foundation
import Network
@testable import FlexCore

/// A single SmartSDR client, with both test sockets bound to IPv4 loopback.
/// Vary the order of replies and status to exercise the real wire reader.
@MainActor
final class FakeFlexRadio {
    enum Station { case new, restored, attached }
    private let station: Station
    private let listener: NWListener
    private let udp: Int32
    private let udpPort: UInt16
    private var connection: NWConnection?
    private var received = Data()
    private var audioPort: UInt16?
    private var sequence = 0
    private(set) var commands = [String]()
    private(set) var failure: String?
    private var owner: String { station == .attached ? "0xFEDCBA98" : "0xAABBCCDD" }
    private var hasSlice: Bool
    private var dial = "14.100000"
    private var mode = "USB"
    private var channel: String
    private var daxTX: String
    private var power = "35"
    private var delayedKeyReply: String?
    var omitStreamIDs = false
    var confirmKey = true
    var confirmRelease = true
    var delayKeyReply = false
    var rejectPowerRefresh = false
    var legacyTX = false

    private static func address(_ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        address.sin_port = port.bigEndian
        return address
    }

    init(_ station: Station = .new) throws {
        self.station = station
        hasSlice = station != .new
        channel = station == .attached ? "1" : "0"
        daxTX = station == .attached ? "1" : "0"
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw FlexError("Cannot open test UDP socket.") }
        var local = Self.address(0)
        var size = socklen_t(local.sin_len)
        let bound = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        guard bound else {
            Darwin.close(fd)
            throw FlexError("Cannot bind test UDP socket on loopback.")
        }
        udp = fd
        udpPort = UInt16(bigEndian: local.sin_port)
    }

    deinit {
        listener.cancel()
        connection?.cancel()
        Darwin.close(udp)
    }

    func session(tx: Bool = false, v2: Bool = false, wan: Bool = false) async throws -> FlexSession {
        listener.newConnectionHandler = { [weak self] client in
            MainActor.assumeIsolated {
                guard let self, self.connection == nil else { client.cancel(); return }
                self.connection = client
                client.start(queue: .main)
                if !wan { self.send("V1.4.0.0\r\nHAABBCCDD") }
                self.read()
            }
        }
        listener.start(queue: .main)
        try await waitFor("loopback listener") { (self.listener.port?.rawValue ?? 0) > 0 }
        guard let port = listener.port else { throw FlexError("Loopback listener closed.") }
        var config = FlexSettings()
        config.host = "127.0.0.1"
        config.port = port.rawValue
        config.smartLink = wan
        config.allowTX = tx
        if station == .attached { config.slice = 2 }
        let session = try FlexSession(settings: config, v2: v2,
                                      wanHandle: wan ? "test|loopback=" : nil, udpPort: udpPort)
        session.onFailure = { [weak self] reason in self?.failure = reason }
        return session
    }

    func waitFor(_ event: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw FlexError("Waiting for \(event). Commands: \(commands). Failure: \(failure ?? "none").")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func send(_ message: String) {
        connection?.send(content: Data((message + "\r\n").utf8), completion: .idempotent)
    }

    func sendAudio(stream: UInt32 = 0x84000012) throws {
        guard let audioPort else { throw FlexError("Missing UDP port registration.") }
        var remote = Self.address(audioPort)
        let size = socklen_t(remote.sin_len)
        for _ in 0..<4 {
            let data = FlexDaxFrame.packet(streamID: stream, sequence: sequence,
                                           samples: .init(repeating: 10_000, count: 128))
            sequence += 1
            let sent = withUnsafePointer(to: &remote) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { destination in
                    data.withUnsafeBytes { sendto(udp, $0.baseAddress, $0.count, 0, destination, size) }
                }
            }
            guard sent == data.count else { throw FlexError("Failed to deliver test DAX samples.") }
        }
    }

    func readAudio() -> Data? {
        var data = [UInt8](repeating: 0, count: 1024)
        var sender = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &sender) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(udp, &data, 1024, MSG_DONTWAIT, $0, &size)
            }
        }
        guard n > 0, sender.sin_addr.s_addr == INADDR_LOOPBACK.bigEndian else { return nil }
        // WAN learns the audio port solely from the incoming UDP registration.
        if audioPort == nil { audioPort = UInt16(bigEndian: sender.sin_port) }
        return Data(data.prefix(n))
    }

    private func read() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, eof, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let data {
                    self.received.append(data)
                    while let end = self.received.firstIndex(of: 10) {
                        let line = String(decoding: self.received[..<end], as: UTF8.self)
                        self.received.removeSubrange(...end)
                        self.reply(to: line.trimmingCharacters(in: .newlines))
                    }
                }
                if !eof && error == nil { self.read() }
            }
        }
    }

    private func publishSlice() {
        send("S0|slice 2 in_use=1 RF_frequency=\(dial) client_handle=\(owner) mode=\(mode) tx=1 active=1 dax=\(channel)")
    }

    private func reply(to line: String) {
        let parts = line.dropFirst().split(separator: "|", maxSplits: 1)
        guard line.first == "C", parts.count == 2 else { return }
        let cmd = String(parts[1])
        commands.append(cmd)
        var result = ""
        let last = String(cmd.split(separator: " ").last ?? "")
        switch cmd {
        case "wan validate handle=test|loopback=": send("V1.4.0.0\r\nHAABBCCDD")
        case "sub client all" where station == .attached:
            send("S0|client \(owner) connected client_id=ABCDEF12-ABCD-1234-5678-ABCDEF012345 station=Desk")
        case "sub radio all":
            send("S0|interlock state=READY tx_client_handle=0x00000000 tx_allowed=1")
        case "sub tx all":
            if rejectPowerRefresh { send("R\(parts[0])|50000033|"); return }
            send("S0|transmit dax=\(daxTX) tx_rf_power_changes_allowed=1")
            send("S0|transmit max_power_level=75 tune=0 tunepower=10")
            send("S0|transmit rfpower=\(power)")
            send("S0|transmit band 2 band_name=80 rfpower=90 tunepower=15")
        case "meter list":
            result = "meter 12.src=TX-#12.nam=FWDPWR#12.unit=dBm#14.src=TX-#14.nam=SWR#14.unit=SWR#"
        case "sub slice all" where hasSlice: publishSlice()
        case "slice list" where hasSlice: result = "2 "
        case "xmit 1" where delayKeyReply:
            delayedKeyReply = "R\(parts[0])|0|"
            return
        case "xmit 1" where confirmKey:
            send("S0|interlock state=TRANSMITTING tx_client_handle=\(owner) source=SW")
        case "xmit 0" where confirmRelease:
            send("S0|interlock state=READY tx_client_handle=0x00000000")
        default:
            if cmd.hasPrefix("client udpport ") { audioPort = UInt16(last) }
            if cmd.hasPrefix("client bind ") { result = owner }
            if cmd.hasPrefix("slice create ") {
                hasSlice = true
                publishSlice()
                result = "2"
            }
            // Deliberately only acknowledge tuning and power. A new subscription
            // is required to see the value actually applied by the radio.
            if cmd.hasPrefix("slice tune 2 ") { dial = String(cmd.split(separator: " ")[3]) }
            if cmd.hasPrefix("slice set 2 mode=") { mode = String(last.dropFirst(5)) }
            if cmd.hasPrefix("slice set 2 dax=") {
                channel = String(last.dropFirst(4))
                send("S0|slice 2 \(last)")
            }
            if cmd.hasPrefix("transmit set rfpower=") { power = String(last.dropFirst(8)) }
            if cmd.hasPrefix("transmit set dax=") {
                daxTX = String(last.dropFirst(4))
                send("S0|transmit \(last)")
            }
            if cmd.hasPrefix("stream create type=dax_") {
                let tx = cmd.contains("dax_tx")
                let id = tx ? "84000013" : "84000012"
                let info = tx ? "type=dax_tx tx=0" : "type=dax_rx dax_channel=1 slice=2"
                send("S0|stream 0x\(id) \(info) client_handle=0xAABBCCDD")
                if !omitStreamIDs { result = id }
            }
            if cmd.hasPrefix("stream set ") && legacyTX { send("R\(parts[0])|50000016|"); return }
            if cmd.hasPrefix("stream set ") || cmd.hasPrefix("dax audio set ") {
                send("S0|stream 0x84000013 \(last)")
            }
        }
        send("R\(parts[0])|0|\(result)")
        if cmd == "xmit 0", let reply = delayedKeyReply {
            delayedKeyReply = nil
            send(reply)
        }
    }
}
