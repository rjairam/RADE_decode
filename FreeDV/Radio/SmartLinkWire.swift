// SPDX-License-Identifier: LGPL-2.1-only
// SmartLink broker and Auth0 message formats, shared with the offline tests.
import Foundation
import CryptoKit

nonisolated struct SmartLinkError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

nonisolated struct SmartLinkRadio: Identifiable, Equatable, Sendable {
    let id: String   // serial
    let name: String
    let host: String
    let tcpPort: UInt16
    let udpPort: UInt16
    var reachable: Bool { !host.isEmpty && tcpPort != 0 && udpPort != 0 }
}

nonisolated enum SmartLinkWire {
    static let issuer = "https://frtest.auth0.com/"
    static let scheme = "io.github.rjairam.radeflex"
    static let callback = "\(scheme)://frtest.auth0.com/ios/callback"

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil
    }

    static func validClient(_ client: String) -> Bool {
        matches(client, "[A-Za-z0-9_-]{1,128}")
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func challenge(_ verifier: String) -> String {
        base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func callbackCode(_ url: URL, state: String) throws -> String {
        // Match the entire redirect URI before the query, including the path.
        guard url.absoluteString.hasPrefix(callback + "?"), url.fragment == nil,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.filter({ $0.name == "state" }).map(\.value) == [state],
              !items.contains(where: { $0.name == "error" }),
              items.filter({ $0.name == "code" }).count == 1,
              let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            throw SmartLinkError("SmartLink sign-in was declined or the callback was invalid.")
        }
        return code
    }

    struct Claims: Decodable {
        let iss, aud, sub: String
        let exp, iat: TimeInterval
        let azp, nonce: String?
    }

    // Only for a direct response from the authenticated, fixed HTTPS token
    // endpoint (OIDC Core §3.1.3.7). The broker validates the token on registration.
    static func claims(_ token: String, client: String, nonce: String?, previousSubject: String?,
                       now: TimeInterval = Date().timeIntervalSince1970) throws -> Claims {
        struct Header: Decodable { let alg: String }
        func decode<T: Decodable>(_ part: Substring, as: T.Type) -> T? {
            var base64 = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
            guard let bytes = Data(base64Encoded: base64) else { return nil }
            return try? JSONDecoder().decode(T.self, from: bytes)
        }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ matches(String($0), "[A-Za-z0-9_-]+") }),
              decode(parts[0], as: Header.self)?.alg == "RS256",
              let claims = decode(parts[1], as: Claims.self),
              claims.iss == issuer, claims.aud == client, claims.azp == nil || claims.azp == client,
              !claims.sub.isEmpty, previousSubject == nil || previousSubject == claims.sub,
              claims.exp > now, claims.iat <= now + 60, nonce == nil || nonce == claims.nonce else {
            throw SmartLinkError("Invalid or expired SmartLink session. Check the clock and sign in again.")
        }
        return claims
    }

    static func normalizedPin(_ raw: String) -> String? {
        let pin = raw.trimmingCharacters(in: .whitespacesAndNewlines).filter { $0 != ":" && $0 != " " }
        return matches(pin, "[a-fA-F0-9]{64}") ? pin.uppercased() : nil
    }

    static func fingerprint(_ certificate: Data) -> String {
        SHA256.hash(data: certificate).map { String(format: "%02X", $0) }.joined()
    }

    private static func octets(_ host: String) -> [UInt8]? {
        let values = host.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = values.compactMap { UInt8($0) }
        guard values.count == 4, numbers.count == 4,
              numbers.map({ String($0) }).joined(separator: ".") == host else { return nil }
        return numbers
    }

    static func privateLAN(_ host: String) -> Bool {
        guard let ip = octets(host) else { return false }
        return ip[0] == 10 || (ip[0] == 172 && (16...31).contains(ip[1])) ||
            (ip[0] == 192 && ip[1] == 168)
    }

    private static func publicIPv4(_ host: String) -> Bool {
        guard let ip = octets(host), !privateLAN(host) else { return false }
        return (1...223).contains(ip[0]) && ip[0] != 127 &&
            !(ip[0] == 169 && ip[1] == 254) && !(ip[0] == 100 && (64...127).contains(ip[1]))
    }

    private static func fields(_ text: Substring) -> [String: String] {
        var result = [String: String]()
        for part in text.split(separator: " ") {
            guard let equals = part.firstIndex(of: "=") else { continue }
            result[String(part[..<equals])] = String(part[part.index(after: equals)...])
        }
        return result
    }

    static func checkForError(_ line: String) throws {
        if line.hasPrefix("application registration_invalid") {
            throw SmartLinkError("SmartLink rejected the registration. Check the client ID and sign in again.")
        }
        if line.hasPrefix("radio connect_failed") || line.hasPrefix("radio connect_error") {
            throw SmartLinkError("SmartLink could not reach the selected radio.")
        }
    }

    static func radios(_ line: String) throws -> [SmartLinkRadio]? {
        guard line == "radio list" || line.hasPrefix("radio list ") else { return nil }
        var radios = [SmartLinkRadio]()
        for entry in line.dropFirst("radio list ".count).split(separator: "|") {
            let f = fields(entry)
            guard let serial = f["serial"], matches(serial, "[A-Za-z0-9-]{1,80}") else { continue }
            guard !radios.contains(where: { $0.id == serial }) else {
                throw SmartLinkError("SmartLink returned a duplicate serial number.")
            }
            let ip = f["public_ip"] ?? ""
            let name = (f["radio_name"] ?? f["name"] ?? f["model"] ?? "FlexRadio")
                .replacingOccurrences(of: "\u{7f}", with: " ")
            // Never mix manual and UPnP ports.
            func port(_ key: String) -> UInt16 { UInt16(f[key] ?? "") ?? 0 }
            let manual = port("public_tls_port") > 0 && port("public_udp_port") > 0
            radios.append(SmartLinkRadio(id: serial, name: name, host: publicIPv4(ip) ? ip : "",
                tcpPort: port(manual ? "public_tls_port" : "public_upnp_tls_port"),
                udpPort: port(manual ? "public_udp_port" : "public_upnp_udp_port")))
        }
        return radios
    }

    static func handle(_ line: String, for serial: String) throws -> String? {
        guard line.hasPrefix("radio connect_ready ") else { return nil }
        let f = fields(line[...])
        guard f["serial"] == serial else { return nil }
        guard let value = f["handle"], value.utf8.count <= 512,
              matches(value, "[A-Za-z0-9_.+/=-]+(?:[|][A-Za-z0-9_.+/=-]+)?") else {
            throw SmartLinkError("SmartLink returned an invalid connection handle.")
        }
        return value
    }
}
