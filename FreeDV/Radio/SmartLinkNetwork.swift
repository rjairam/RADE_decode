// SPDX-License-Identifier: LGPL-2.1-only
import Foundation
import Network
import Security

/// The broker provides the endpoint and a one-use handle. Only the operator's
/// previously paired certificate authenticates the radio behind that endpoint.
nonisolated struct SmartLinkEndpoint: Sendable {
    let host: String
    let tcpPort: UInt16
    let udpPort: UInt16
    let handle: String
    let fingerprint: String

    func parameters() -> NWParameters {
        let pin = fingerprint
        return Self.radioParameters { $0 == pin }
    }

    private static func radioParameters(verify: @escaping @Sendable (String) -> Bool) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let trustRef = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(trustRef) as? [SecCertificate],
                  let leaf = chain.first else { complete(false); return }
            complete(verify(SmartLinkWire.fingerprint(SecCertificateCopyData(leaf) as Data)))
        }, .global(qos: .userInitiated))
        return NWParameters(tls: tls)
    }

    /// Pairing reads only the certificate on a user-specified private LAN.
    /// Always abort the handshake, even if we have paired this radio before.
    static func inspect(_ host: String) async throws -> String {
        guard SmartLinkWire.privateLAN(host) else {
            throw SmartLinkError("Enter the radio’s private LAN IPv4 address.")
        }
        let (pins, output) = AsyncStream<String>.makeStream()
        let options = radioParameters { fingerprint in
            output.yield(fingerprint)
            return false
        }
        let radio = NWConnection(host: NWEndpoint.Host(host), port: 4994, using: options)
        radio.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled, .ready: output.finish()
            default: break
            }
        }
        radio.start(queue: .global(qos: .userInitiated))
        defer { radio.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { output.finish() }
        for await pin in pins { return pin }
        throw SmartLinkError("Cannot read the radio certificate on LAN port 4994. Check your address and SmartLink setup.")
    }
}

/// One short-lived TLS broker session per list, pairing or connection attempt.
/// The broker uses the system CA store and DNS hostname verification. Neither
/// its messages, the registration token nor the radio handle enter the log.
nonisolated private final class SmartLinkBroker {
    private let connection = NWConnection(host: "smartlink.flexradio.com", port: 443, using: .tls)
    private var buffer = Data()
    private let failure = SmartLinkError("SmartLink broker connection failed or timed out.")

    private func send(_ line: String) async throws {
        try Task.checkCancellation()
        let error: NWError? = await withCheckedContinuation { continuation in
            connection.send(content: Data((line + "\n").utf8), completion: .contentProcessed {
                continuation.resume(returning: $0)
            })
        }
        if error != nil { throw failure }
    }

    private func receive<T>(_ decode: (String) throws -> T?) async throws -> T {
        while true {
            try Task.checkCancellation()
            while let lf = buffer.firstIndex(of: 10) {
                guard let raw = String(data: buffer[..<lf], encoding: .utf8) else { throw failure }
                buffer.removeSubrange(...lf)
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                try SmartLinkWire.checkForError(line)
                if let result = try decode(line) { return result }
            }
            let chunk: Data? = await withCheckedContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                    continuation.resume(returning: data)
                }
            }
            guard let chunk, !chunk.isEmpty, buffer.count + chunk.count <= 256 * 1024 else { throw failure }
            buffer.append(chunk)
        }
    }

    func request<T>(token: String, body: ([SmartLinkRadio]) async throws -> T) async throws -> T {
        let socket = connection
        socket.start(queue: .global(qos: .userInitiated))
        defer { socket.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15) { socket.cancel() }
        return try await withTaskCancellationHandler {
            // Only the ID token parsed and checked by SmartLinkWire.claims reaches this point.
            try await send("application register name=RADEdecode platform=iOS token=\(token)")
            let radios = try await receive(SmartLinkWire.radios)
            return try await body(radios)
        } onCancel: { socket.cancel() }
    }

    func handle(for radio: SmartLinkRadio) async throws -> String {
        try await send("application connect serial=\(radio.id) hole_punch_port=0")
        return try await receive { try SmartLinkWire.handle($0, for: radio.id) }
    }
}

nonisolated enum SmartLinkDirectory {
    static func list(token: String) async throws -> [SmartLinkRadio] {
        try await SmartLinkBroker().request(token: token) { $0 }
    }

    static func connect(token: String, serial: String) async throws -> (SmartLinkRadio, String) {
        let broker = SmartLinkBroker()
        return try await broker.request(token: token) { radios in
            guard let radio = radios.first(where: { $0.id == serial }) else {
                throw SmartLinkError("The selected radio is no longer on SmartLink.")
            }
            guard radio.reachable else {
                throw SmartLinkError("SmartLink needs a working pair of forwarded or UPnP ports.")
            }
            return (radio, try await broker.handle(for: radio))
        }
    }
}
