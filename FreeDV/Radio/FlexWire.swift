// SPDX-License-Identifier: LGPL-2.1-only
import Foundation
import Network

/// A single reader multiplexes SmartSDR replies, unsolicited status and
/// heartbeat traffic. All control transitions and writes run on the main actor.
@MainActor
final class FlexWire {
    var onStatus: ((String) -> Void)?
    var onFailure: ((String) -> Void)?
    private(set) var handle: UInt32 = 0
    private(set) var closed = false
    private var ready = false
    private var sequence = 0
    private var buffer = Data()
    private var heartbeat: Task<Void, Never>?
    private let connection: NWConnection
    private var pending = [Int: CheckedContinuation<String, Error>]()

    init(host: String, port: UInt16, parameters: NWParameters) throws {
        guard !host.isEmpty, port > 0, let tcp = NWEndpoint.Port(rawValue: port) else {
            throw FlexError("Enter the radio address and TCP port.")
        }
        connection = NWConnection(host: NWEndpoint.Host(host), port: tcp, using: parameters)
    }

    func open(wanHandle: String?) async throws -> IPv4Address {
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                switch state {
                case .ready:
                    self.ready = true
                    self.read()
                case .failed, .cancelled:
                    self.onFailure?("FlexRadio control connection failed.")
                default: break
                }
            }
        }
        connection.start(queue: .main)
        try await wait("Cannot reach the radio. Check its address and network access.", seconds: 8) { ready }
        guard case let .hostPort(.ipv4(address), _) = connection.currentPath?.remoteEndpoint else {
            throw FlexError("An IPv4 radio address is required.")
        }
        if let token = wanHandle {
            guard (1...512).contains(token.utf8.count),
                  token.wholeMatch(of: #/[A-Za-z0-9_.+\/=-]+(?:\|[A-Za-z0-9_.+\/=-]+)?/#) != nil else {
                throw FlexError("Invalid SmartLink handle.")
            }
            try await command("wan validate handle=\(token)")
        }
        try await wait("Missing SmartSDR client handle.", seconds: 5) { handle != 0 }
        try await command("keepalive enable")
        heartbeat = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(1))
                    guard let self, !self.closed else { return }
                    try await self.command("ping")
                }
            } catch {
                if self?.closed == false { self?.onFailure?("Lost the FlexRadio heartbeat.") }
            }
        }
        return address
    }

    func wait(_ reason: String, seconds: Double = 2.5, until test: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while true {
            guard !closed, !Task.isCancelled else { throw CancellationError() }
            if test() { return }
            guard ContinuousClock.now < deadline else { throw FlexError(reason) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, eof, error in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                if let data {
                    self.buffer.append(data)
                    while let end = self.buffer.firstIndex(of: 10) {
                        let line = String(decoding: self.buffer[..<end], as: UTF8.self)
                        self.buffer.removeSubrange(...end)
                        self.process(line.trimmingCharacters(in: .newlines))
                        if self.closed { return }
                    }
                }
                if eof || error != nil || self.buffer.count > 65_536 {
                    self.onFailure?("Lost the FlexRadio control connection.")
                } else {
                    self.read()
                }
            }
        }
    }

    private func process(_ line: String) {
        let parts = line.dropFirst().split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
        switch line.first {
        case "H":
            if handle == 0, let id = UInt32.flexID(String(line.dropFirst())) { handle = id }
        case "S":
            if parts.count >= 2 { onStatus?(String(parts[1])) }
        case "R":
            guard parts.count >= 2, let id = Int(parts[0]), let reply = pending.removeValue(forKey: id) else { return }
            guard let code = UInt32(parts[1], radix: 16) else {
                reply.resume(throwing: FlexError("Malformed SmartSDR reply."))
                return
            }
            if code == 0 {
                reply.resume(returning: parts.count > 2 ? parts[2].trimmingCharacters(in: .whitespaces) : "")
            } else {
                // Never log arguments or radio response text, which can include WAN credentials.
                reply.resume(throwing: FlexError("Radio rejected command (\(code.flexHex)).", code: code))
            }
        default: break
        }
    }

    @discardableResult
    func command(_ text: String, timeout: Double = 4) async throws -> String {
        guard ready, !closed, !Task.isCancelled else { throw CancellationError() }
        sequence += 1
        let id = sequence
        return try await withCheckedThrowingContinuation { reply in
            pending[id] = reply
            connection.send(content: Data("C\(id)|\(text)\n".utf8), completion: .contentProcessed { [weak self] error in
                MainActor.assumeIsolated {
                    if error != nil, self?.closed == false { self?.onFailure?("FlexRadio write failed.") }
                }
            })
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.pending.removeValue(forKey: id)?.resume(throwing: FlexError("SmartSDR command timed out."))
            }
        }
    }

    func optional(_ text: String) async throws {
        do { try await command(text) }
        catch let error as FlexError where error.code != nil { /* Older firmware may reject this preference. */ }
    }

    /// Serialize teardown after all writes and prohibit any late key-on.
    func close(_ commands: [String]) {
        guard !closed else { return }
        closed = true
        heartbeat?.cancel()
        for reply in pending.values { reply.resume(throwing: CancellationError()) }
        pending.removeAll()
        guard ready, !commands.isEmpty else { connection.cancel(); return }
        var last = ""
        for command in commands {
            sequence += 1
            last += "C\(sequence)|\(command)\n"
        }
        connection.send(content: Data(last.utf8), contentContext: .finalMessage,
                        isComplete: true, completion: .idempotent)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [connection] in connection.cancel() }
    }
}
