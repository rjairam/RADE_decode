// SPDX-License-Identifier: LGPL-2.1-only
import AuthenticationServices
import Foundation
import Security
import UIKit

/// Keep only an explicitly remembered refresh grant, bound to one client and
/// subject. The ID token stays in memory and passwords never enter the app.
nonisolated struct SmartLinkGrant: Codable {
    let client: String
    let subject: String
    let refreshToken: String

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "\(Bundle.main.bundleIdentifier ?? "RADE").SmartLink",
         kSecAttrAccount as String: "refresh"]
    }

    static func load() -> Self? {
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess,
              let bytes = item as? Data else { return nil }
        return try? JSONDecoder().decode(Self.self, from: bytes)
    }

    func save() throws {
        let attributes = [kSecValueData as String: try JSONEncoder().encode(self),
                          kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly] as [String: Any]
        var status = SecItemUpdate(Self.query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(Self.query.merging(attributes) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SmartLinkError("Could not save the SmartLink login to Keychain.") }
    }

    static func forget() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SmartLinkError("Could not remove the SmartLink login from Keychain. Unlock your iPhone and try again.")
        }
    }
}

nonisolated struct SmartLinkSession {
    let token: String
    let expires: TimeInterval
    let grant: SmartLinkGrant?
}

nonisolated private final class RejectTokenRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class SmartLinkAuth: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let window: UIWindow
    init(window: UIWindow) { self.window = window }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }

    private static func random() -> String {
        SmartLinkWire.base64url(Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }))
    }

    static func signIn(client: String, remember: Bool) async throws -> SmartLinkSession {
        guard SmartLinkWire.validClient(client) else {
            throw SmartLinkError("Enter the native client ID issued for this app by FlexRadio.")
        }
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?.keyWindow else {
            throw SmartLinkError("Open the app to sign in to SmartLink.")
        }
        let state = random(), nonce = random(), verifier = random()
        var url = URLComponents(string: SmartLinkWire.issuer + "authorize")!
        let params = ["response_type": "code", "client_id": client, "redirect_uri": SmartLinkWire.callback,
                      "scope": remember ? "openid profile email offline_access" : "openid profile email",
                      "nonce": nonce, "state": state, "code_challenge_method": "S256",
                      "code_challenge": SmartLinkWire.challenge(verifier)]
        url.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        let presenter = SmartLinkAuth(window: window)
        let redirect: URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: url.url!, callback: .customScheme(SmartLinkWire.scheme)) {
                [presenter] callback, _ in
                _ = presenter // ASWebAuthenticationSession holds its presentation provider weakly.
                if let callback { continuation.resume(returning: callback) }
                else { continuation.resume(throwing: SmartLinkError("SmartLink sign-in was cancelled.")) }
            }
            session.presentationContextProvider = presenter
            session.prefersEphemeralWebBrowserSession = true
            if !session.start() { continuation.resume(throwing: SmartLinkError("Could not open SmartLink sign-in.")) }
        }
        let code = try SmartLinkWire.callbackCode(redirect, state: state)
        return try await exchange(client: client, nonce: nonce, previous: nil,
                                  body: ["grant_type": "authorization_code", "redirect_uri": SmartLinkWire.callback,
                                         "code": code, "code_verifier": verifier])
    }

    static func refresh(_ grant: SmartLinkGrant) async throws -> SmartLinkSession {
        try await exchange(client: grant.client, nonce: nil, previous: grant,
                           body: ["grant_type": "refresh_token", "refresh_token": grant.refreshToken])
    }

    private static func exchange(client: String, nonce: String?, previous: SmartLinkGrant?,
                                 body: [String: String]) async throws -> SmartLinkSession {
        var request = URLRequest(url: URL(string: SmartLinkWire.issuer + "oauth/token")!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body.merging(["client_id": client]) { $1 })
        let session = URLSession(configuration: .ephemeral, delegate: RejectTokenRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        struct Tokens: Decodable { let id_token: String; let refresh_token: String? }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == request.url,
              let tokens = try? JSONDecoder().decode(Tokens.self, from: data) else {
            throw SmartLinkError("SmartLink sign-in failed. Check the app registration or sign in again.")
        }
        let claims = try SmartLinkWire.claims(tokens.id_token, client: client, nonce: nonce,
                                              previousSubject: previous?.subject)
        let refresh = tokens.refresh_token.flatMap { $0.isEmpty ? nil : $0 } ?? previous?.refreshToken
        let grant = refresh.map { SmartLinkGrant(client: client, subject: claims.sub, refreshToken: $0) }
        return SmartLinkSession(token: tokens.id_token, expires: claims.exp, grant: grant)
    }
}
