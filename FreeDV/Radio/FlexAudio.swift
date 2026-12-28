// SPDX-License-Identifier: LGPL-2.1-only
import Foundation
import Network
import Darwin

/// One IPv4 UDP socket for the lifetime of a stream. A connected UDP socket
/// would filter out FLEX-8000 packets arriving from a second source port.
nonisolated final class FlexDatagrams {
    private let fd: Int32
    private let source: DispatchSourceRead
    let port: UInt16

    init(port: UInt16 = 0, queue: DispatchQueue,
         receive: @escaping (Data, sockaddr_in) -> Void) throws {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socket >= 0 else { throw FlexError("Cannot open UDP socket.") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        var length = socklen_t(address.sin_len)
        if port != 0 {
            var yes: Int32 = 1
            setsockopt(socket, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        }
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socket, $0, length) == 0 && getsockname(socket, $0, &length) == 0
            }
        }
        guard bound, fcntl(socket, F_SETFL, O_NONBLOCK) == 0 else {
            Darwin.close(socket)
            throw FlexError("Cannot bind FlexRadio UDP port.")
        }
        self.port = UInt16(bigEndian: address.sin_port)
        fd = socket
        source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
        source.setCancelHandler { Darwin.close(socket) }
        source.setEventHandler {
            var bytes = [UInt8](repeating: 0, count: 8192)
            // Limit each pass so a continuous stream cannot starve TX pacing.
            for _ in 0..<32 {
                var remote = sockaddr_in()
                var size = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &remote) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(socket, &bytes, 8192, 0, $0, &size)
                    }
                }
                guard n > 0 else { break }
                receive(Data(bytes.prefix(n)), remote)
            }
        }
        source.resume()
    }

    func send(_ data: Data, to peer: sockaddr_in) -> Bool {
        var address = peer
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { destination in
                data.withUnsafeBytes {
                    sendto(fd, $0.baseAddress, $0.count, 0, destination, socklen_t(peer.sin_len)) == $0.count
                }
            }
        }
    }
    deinit { source.cancel() }
}

/// All DSP, packet scheduling and socket operations are serialized on queue.
/// A short initial cushion evens out the encoder's bursts of modem samples.
nonisolated final class FlexAudio: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.freedv.flex.dax", qos: .userInitiated)
    private let peer: sockaddr_in
    private let wan: Bool
    private let onFailure: (String) -> Void
    private let onAudio: ([Int16]) -> Void
    private var socket: FlexDatagrams?
    private var rx = FlexDaxReceiver()
    private var tx = FlexDaxTransmitter()
    private var meters = FlexTxMeters()
    private var rxID: UInt32?
    private var txID: UInt32?
    private var lastRX: TimeInterval?
    private var registration: DispatchSourceTimer?
    private var clock: DispatchSourceTimer?
    private var packets = ArraySlice<Data>()
    private var lastTX: TimeInterval?
    private(set) var port: UInt16 = 0

    init(address: IPv4Address, port: UInt16, wan: Bool,
         onAudio: @escaping ([Int16]) -> Void, onFailure: @escaping (String) -> Void) throws {
        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_addr.s_addr = address.rawValue.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        destination.sin_port = port.bigEndian
        self.peer = destination
        self.wan = wan
        self.onAudio = onAudio
        self.onFailure = onFailure
        let bound = try FlexDatagrams(queue: queue) { [weak self] data, remote in
            self?.receive(data, remote)
        }
        self.port = bound.port
        queue.sync { socket = bound }
    }

    func register(handle: UInt32) {
        guard wan else { return }
        queue.async {
            guard self.socket != nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            self.registration = timer
            timer.schedule(deadline: .now(), repeating: .milliseconds(50))
            let data = Data("client udp_register handle=\(handle.flexHex)".utf8)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.send(data)
                if self.lastRX != nil {
                    self.registration?.schedule(deadline: .now() + 5, repeating: .seconds(5))
                }
            }
            timer.resume()
        }
    }

    func listen(stream: UInt32) { queue.sync { rxID = stream } }

    private func receive(_ data: Data, _ remote: sockaddr_in) {
        guard socket != nil, let rxID, remote.sin_addr.s_addr == peer.sin_addr.s_addr,
              wan || remote.sin_port == peer.sin_port || remote.sin_port == UInt16(4993).bigEndian else { return }
        if let frames = rx.receive(data, streamID: rxID) {
            if !frames.isEmpty { lastRX = ProcessInfo.processInfo.systemUptime }
            for samples in frames where txID == nil { onAudio(samples) }
        } else {
            meters.receive(data)
        }
    }

    var receiving: Bool {
        queue.sync { lastRX.map { ProcessInfo.processInfo.systemUptime - $0 < 2 } ?? false }
    }

    func configureMeters(_ reply: String) -> [Int] { queue.sync { meters.configure(reply) } }
    func levels(since start: TimeInterval) -> (watts: Double?, swr: Double?) {
        queue.sync { meters.snapshot(keyedAt: start) }
    }

    func startTX(stream: UInt32) {
        queue.sync {
            txID = stream
            lastTX = ProcessInfo.processInfo.systemUptime
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            clock = timer
            timer.schedule(deadline: .now() + .milliseconds(180),
                           repeating: FlexDaxTransmitter.packetDuration, leeway: .microseconds(200))
            timer.setEventHandler { [weak self] in
                guard let self, self.txID != nil, let last = self.lastTX else { return }
                if let data = self.packets.popFirst() {
                    self.send(data)
                } else if ProcessInfo.processInfo.systemUptime - last > 2 {
                    self.fail("No TX audio. Check the microphone and radio.")
                }
            }
            timer.resume()
        }
    }

    func enqueue(_ samples: [Int16], finish: Bool = false) {
        queue.async {
            guard let id = self.txID else { return }
            let data = finish ? self.tx.finish(streamID: id) : self.tx.encode(samples, streamID: id)
            self.packets.append(contentsOf: data)
            self.lastTX = ProcessInfo.processInfo.systemUptime
            if self.packets.count > 188 { self.fail("DAX TX audio queue overrun.") }
        }
    }

    private func send(_ data: Data) {
        if let socket, !socket.send(data, to: peer) { fail("Failed to send FlexRadio UDP data.") }
    }

    private func fail(_ message: String) {
        shutdown()
        onFailure(message)
    }

    private func stopClock() {
        clock?.cancel()
        clock = nil
        if let id = txID { _ = tx.finish(streamID: id) }
        txID = nil
        lastTX = nil
        packets = []
    }

    private func shutdown() {
        stopClock()
        registration?.cancel()
        registration = nil
        socket = nil
    }

    func stopTX() { queue.sync { stopClock() } }
    func close() { queue.sync { shutdown() } }
}
