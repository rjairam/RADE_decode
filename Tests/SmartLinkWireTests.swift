// SPDX-License-Identifier: LGPL-2.1-only
import Foundation
import XCTest
@testable import FlexCore

final class SmartLinkWireTests: XCTestCase {
    func testPKCEAndCallback() throws {
        // RFC 7636 Appendix B
        XCTAssertEqual(SmartLinkWire.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
                       "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let redirect = SmartLinkWire.callback + "?state=expected&code=abc%2B123"
        XCTAssertEqual(try SmartLinkWire.callbackCode(URL(string: redirect)!, state: "expected"), "abc+123")
        for bad in [redirect + "&state=expected", redirect + "&code=again", redirect + "#token",
                    redirect + "&error=denied", redirect.replacingOccurrences(of: "expected", with: "wrong"),
                    redirect.replacingOccurrences(of: "frtest.auth0.com", with: "example.org"),
                    redirect.replacingOccurrences(of: "/callback?", with: "/other?")] {
            XCTAssertThrowsError(try SmartLinkWire.callbackCode(URL(string: bad)!, state: "expected"))
        }
        XCTAssertFalse(SmartLinkWire.validClient("client\n"))
    }

    func testDirectTokenClaims() throws {
        func token(_ changes: [String: Any] = [:], algorithm: String = "RS256") throws -> String {
            let claims: [String: Any] = ["iss": SmartLinkWire.issuer, "aud": "app", "sub": "operator",
                                         "exp": 1100, "iat": 950, "nonce": "secret"]
            let header = SmartLinkWire.base64url(try JSONEncoder().encode(["alg": algorithm]))
            let bytes = try JSONSerialization.data(withJSONObject: claims.merging(changes) { $1 })
            return "\(header).\(SmartLinkWire.base64url(bytes)).placeholder"
        }
        func check(_ value: String) throws -> String {
            try SmartLinkWire.claims(value, client: "app", nonce: "secret", previousSubject: "operator", now: 1000).sub
        }
        XCTAssertEqual(try check(token()), "operator")
        for (key, value) in ["iss": "https://example.org/", "aud": "other", "sub": "other",
                             "nonce": "wrong", "azp": "other", "iat": 1080, "exp": 1000] as [String: Any] {
            XCTAssertThrowsError(try check(token([key: value])))
        }
        XCTAssertThrowsError(try check(token(algorithm: "none")))
        XCTAssertThrowsError(try check(token() + "\ncommand"))
    }

    func testRadioListKeepsCompletePortPairs() throws {
        let data = "radio list radio_name=Home\u{7f}Radio serial=R-1 public_ip=203.0.113.2 " +
            "public_tls_port=21001 public_udp_port=22001 public_upnp_udp_port=22000 public_upnp_tls_port=21000|" +
            "serial=R-2 public_ip=203.0.113.3 public_udp_port=22001 public_upnp_tls_port=21003 public_upnp_udp_port=22003|" +
            "serial=R-3 public_ip=203.0.113.4 public_tls_port=21000 public_upnp_udp_port=22000|" +
            "serial=R-4 public_ip=127.0.0.1 public_tls_port=21001 public_udp_port=22001|serial=invalid!"
        let radios = try XCTUnwrap(SmartLinkWire.radios(data))
        XCTAssertEqual(radios.count, 4)
        XCTAssertEqual(radios[0].name, "Home Radio")
        XCTAssertEqual(radios[0].tcpPort, 21001)
        XCTAssertEqual(radios[0].udpPort, 22001)
        XCTAssertEqual(radios[1].udpPort, 22003)
        XCTAssertFalse(radios[2].reachable)
        XCTAssertFalse(radios[3].reachable)
        XCTAssertThrowsError(try SmartLinkWire.radios(data + "|serial=R-1"))
        XCTAssertEqual(try SmartLinkWire.radios("radio list"), [])
        XCTAssertNil(try SmartLinkWire.radios("application info"))
    }

    func testOpaqueHandleAndBrokerErrors() throws {
        let prefix = "radio connect_ready serial=R-1 handle="
        XCTAssertEqual(try SmartLinkWire.handle(prefix + "realm|abc=", for: "R-1"), "realm|abc=")
        XCTAssertNil(try SmartLinkWire.handle(prefix + "realm|abc=", for: "R-2"))
        for bad in ["", "x|", "|x", "x|y|z", "x\ny", String(repeating: "x", count: 513)] {
            XCTAssertThrowsError(try SmartLinkWire.handle(prefix + bad, for: "R-1"))
        }
        XCTAssertThrowsError(try SmartLinkWire.checkForError("application registration_invalid token=private")) {
            XCTAssertFalse($0.localizedDescription.contains("private"))
        }
    }

    func testCertificatePairing() {
        for host in ["127.0.0.1", "10.0.0.256", "203.0.113.2", "010.0.0.1", "172.32.0.1", "localhost"] {
            XCTAssertFalse(SmartLinkWire.privateLAN(host))
        }
        for host in ["192.168.1.1", "10.1.2.3", "172.31.0.1"] { XCTAssertTrue(SmartLinkWire.privateLAN(host)) }
        let bytes = Data("abc".utf8)
        let fingerprint = "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD"
        XCTAssertEqual(SmartLinkWire.fingerprint(bytes), fingerprint)
        XCTAssertEqual(SmartLinkWire.normalizedPin("ba:78 " + fingerprint.dropFirst(4)), fingerprint)
        XCTAssertNil(SmartLinkWire.normalizedPin(fingerprint + "00"))
        XCTAssertNil(SmartLinkWire.normalizedPin("XX" + fingerprint.dropFirst(2)))
    }
}
