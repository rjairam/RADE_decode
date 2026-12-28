// SPDX-License-Identifier: LGPL-2.1-only
import XCTest
@testable import FlexCore

final class FlexSessionTests: XCTestCase {
    @MainActor
    func testStandaloneReceiveOnlyAndSilentTuningAcknowledgements() async throws {
        let radio = try FakeFlexRadio()
        radio.omitStreamIDs = true
        let session = try await radio.session()
        defer { session.close() }
        let received = expectation(description: "8 kHz modem audio")
        session.onAudio = { samples in
            XCTAssertEqual(samples.count, 160)
            XCTAssertEqual(samples.last, 1500)
            received.fulfill()
        }
        try await session.start()
        XCTAssertTrue(session.connected)
        XCTAssertEqual(session.frequency, 14_236_000)
        XCTAssertEqual(session.mode, "DIGU")
        XCTAssertTrue(radio.commands.contains("client gui"))
        XCTAssertTrue(radio.commands.contains("slice set 2 dax=1"))
        // TCP tuning remains possible before UDP arrives.
        try await session.tune(7_177_125, preference: .auto)
        XCTAssertEqual(session.frequency, 7_177_125)
        XCTAssertEqual(session.mode, "DIGL")
        XCTAssertTrue(radio.commands.contains("slice tune 2 7.177125 autopan=1"))
        try await session.selectMode(.digu)
        XCTAssertEqual(session.mode, "DIGU")
        XCTAssertEqual(session.frequency, 7_177_125)
        try radio.sendAudio()
        await fulfillment(of: [received], timeout: 2)
        XCTAssertFalse(session.canKey)
        try? await session.key()
        session.close()
        try await radio.waitFor("standalone cleanup") { radio.commands.contains("slice remove 2") }
        XCTAssertTrue(radio.commands.contains("stream remove 0x84000012"))
        XCTAssertFalse(radio.commands.contains {
            $0.contains("dax_tx") || $0.contains("meter") || $0.hasPrefix("transmit set") || $0.hasPrefix("xmit ")
        })
    }

    @MainActor
    func testRestoredSliceIsReusedAndRetained() async throws {
        let radio = try FakeFlexRadio(.restored)
        let session = try await radio.session(v2: true)
        defer { session.close() }
        try await session.start()
        XCTAssertEqual(session.frequency, 14_236_000)
        XCTAssertFalse(radio.commands.contains { $0.hasPrefix("slice create") })
        try await session.tune(7_177_000, preference: .auto)
        XCTAssertEqual(session.mode, "DIGU")
        session.close()
        try await radio.waitFor("stream removal") { radio.commands.contains("stream remove 0x84000012") }
        XCTAssertFalse(radio.commands.contains("slice remove 2"))
    }

    @MainActor
    func testExplicitAttachmentDoesNotChangeSharedSliceOnConnect() async throws {
        let radio = try FakeFlexRadio(.attached)
        let session = try await radio.session()
        defer { session.close() }
        try await session.start()
        XCTAssertEqual(session.frequency, 14_100_000)
        XCTAssertEqual(session.mode, "USB")
        XCTAssertTrue(radio.commands.contains("client bind client_id=ABCDEF12-ABCD-1234-5678-ABCDEF012345"))
        XCTAssertFalse(radio.commands.contains { $0 == "client gui" || $0.hasPrefix("slice ") && $0 != "slice list" })
        radio.send("S0|slice 2 RF_frequency=14.270001 mode=DIGU")
        try await radio.waitFor("shared dial") { session.frequency == 14_270_001 && session.mode == "DIGU" }
        radio.send("S0|slice 2 client_handle=0x00002222")
        try await radio.waitFor("ownership loss") { radio.failure != nil }
        XCTAssertFalse(session.canKey)
        session.close()
        try await radio.waitFor("stream removal") { radio.commands.contains("stream remove 0x84000012") }
        XCTAssertFalse(radio.commands.contains("slice remove 2"))
    }

    @MainActor
    func testConfirmedPTTAndReadbackGateRealUDPTransmission() async throws {
        let radio = try FakeFlexRadio()
        let session = try await radio.session(tx: true)
        defer { session.close() }
        try await session.start()
        XCTAssertFalse(session.canKey)
        try? await session.key()
        XCTAssertFalse(radio.commands.contains("xmit 1"))
        XCTAssertFalse(radio.commands.contains { $0.hasPrefix("transmit set rfpower=") })
        XCTAssertEqual(session.status.power, 35)
        XCTAssertEqual(session.status.limit, 75)
        try radio.sendAudio(stream: 0x840000ff)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(session.canKey)
        try radio.sendAudio()
        try await radio.waitFor("DAX readiness") { session.canKey }
        try await session.setPower(20)
        XCTAssertEqual(session.status.power, 20)
        XCTAssertTrue(radio.commands.contains("transmit set rfpower=20"))
        try await session.key()
        XCTAssertTrue(session.confirmed)
        XCTAssertFalse(session.canKey)
        try? await session.tune(7_177_000, preference: .auto)
        XCTAssertEqual(session.frequency, 14_236_000)
        session.audio?.enqueue(.init(repeating: 4000, count: 128))
        var sent = [Data]()
        try await radio.waitFor("paced DAX TX packets") {
            if let packet = radio.readAudio() { sent.append(packet) }
            return sent.count == 3
        }
        for (index, data) in sent.enumerated() {
            let frame = try XCTUnwrap(FlexDaxFrame.decode(data, streamID: 0x84000013))
            XCTAssertEqual(frame.sequence, index)
            XCTAssertEqual(frame.samples.last, 4000)
        }
        try await session.release()
        XCTAssertFalse(session.confirmed)
        session.audio?.enqueue(.init(repeating: 2000, count: 128))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(radio.readAudio())
        XCTAssertEqual(radio.commands.filter { $0.hasPrefix("xmit ") }, ["xmit 1", "xmit 0"])
        XCTAssertEqual(radio.commands.filter { $0.hasPrefix("sub meter ") }, ["sub meter 12", "sub meter 14"])
    }

    @MainActor
    func testMissedKeyConfirmationSendsReleaseAndNoAudio() async throws {
        let radio = try FakeFlexRadio()
        radio.confirmKey = false
        let session = try await radio.session(tx: true)
        defer { session.close() }
        try await session.start()
        try radio.sendAudio()
        try await radio.waitFor("DAX readiness") { session.canKey }
        try? await session.key()
        XCTAssertFalse(session.confirmed)
        try await radio.waitFor("release after missing confirmation") { radio.commands.contains("xmit 0") }
        XCTAssertTrue(radio.commands.contains("xmit 1"))
        XCTAssertNil(radio.readAudio())
    }

    @MainActor
    func testPowerWithoutReadbackBlocksPTT() async throws {
        let radio = try FakeFlexRadio()
        let session = try await radio.session(tx: true)
        defer { session.close() }
        try await session.start()
        try radio.sendAudio()
        try await radio.waitFor("DAX readiness") { session.canKey }
        radio.rejectPowerRefresh = true
        try? await session.setPower(12)
        XCTAssertTrue(radio.commands.contains("transmit set rfpower=12"))
        XCTAssertFalse(session.canKey)
        try? await session.key()
        XCTAssertFalse(radio.commands.contains("xmit 1"))
    }

    @MainActor
    func testCloseDuringTransmissionUnkeysAndRestoresDAX() async throws {
        let radio = try FakeFlexRadio()
        radio.legacyTX = true
        let session = try await radio.session(tx: true)
        defer { session.close() }
        try await session.start()
        try radio.sendAudio()
        try await radio.waitFor("DAX readiness") { session.canKey }
        try await session.key()
        XCTAssertTrue(session.confirmed)
        session.close()
        try await radio.waitFor("TX teardown") { radio.commands.contains("slice remove 2") }
        let unkey = try XCTUnwrap(radio.commands.firstIndex(of: "xmit 0"))
        let remove = try XCTUnwrap(radio.commands.firstIndex(of: "stream remove 0x84000013"))
        XCTAssertLessThan(unkey, remove)
        XCTAssertTrue(radio.commands.contains("transmit set dax=0"))
        XCTAssertFalse(session.connected)
        XCTAssertFalse(session.canKey)
    }

    @MainActor
    func testReleaseBeforeKeyReplyCannotRestartAudio() async throws {
        let radio = try FakeFlexRadio()
        radio.delayKeyReply = true
        let session = try await radio.session(tx: true)
        defer { session.close() }
        try await session.start()
        try radio.sendAudio()
        try await radio.waitFor("DAX readiness") { session.canKey }
        let pending = Task { try await session.key() }
        try await radio.waitFor("pending PTT") { radio.commands.contains("xmit 1") }
        session.audio?.enqueue(.init(repeating: 4000, count: 128))
        try await session.release()
        // The simulator only acknowledges key-on after acknowledging release.
        if case .success = await pending.result { XCTFail("A released PTT was confirmed.") }
        session.audio?.enqueue(.init(repeating: 4000, count: 128))
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(session.keyed)
        XCTAssertFalse(session.confirmed)
        XCTAssertTrue(session.connected)
        XCTAssertNil(radio.readAudio())
        XCTAssertEqual(radio.commands.filter { $0.hasPrefix("xmit ") }, ["xmit 1", "xmit 0"])
    }

    @MainActor
    func testStaleReadyCannotConfirmKeyUp() async throws {
        let radio = try FakeFlexRadio()
        radio.delayKeyReply = true
        radio.confirmRelease = false
        let session = try await radio.session(tx: true)
        defer { session.close() }
        try await session.start()
        try radio.sendAudio()
        try await radio.waitFor("DAX readiness") { session.canKey }
        let pending = Task { try await session.key() }
        try await radio.waitFor("pending PTT") { radio.commands.contains("xmit 1") }
        do {
            try await session.release()
            XCTFail("A cached READY from before xmit 1 must not count as a confirmed release.")
        } catch {
            XCTAssertFalse(session.connected)
            XCTAssertTrue(radio.failure?.contains("unconfirmed") == true)
        }
        _ = await pending.result
        XCTAssertFalse(session.confirmed)
    }

    @MainActor
    func testSharedSliceRetuneWhileKeyedForcesRelease() async throws {
        let radio = try FakeFlexRadio(.attached)
        let session = try await radio.session(tx: true)
        defer { session.close() }
        try await session.start()
        try radio.sendAudio()
        try await radio.waitFor("DAX readiness") { session.canKey }
        try await session.key()
        radio.send("S0|slice 2 RF_frequency=14.300000")
        try await radio.waitFor("unkey after retune") { radio.commands.contains("xmit 0") }
        XCTAssertFalse(session.connected)
        XCTAssertFalse(radio.commands.contains("slice remove 2"))
    }

    @MainActor
    func testStreamMovedToWrongSliceBlocksTransmission() async throws {
        let radio = try FakeFlexRadio()
        let session = try await radio.session(tx: true)
        defer { session.close() }
        try await session.start()
        try radio.sendAudio()
        try await radio.waitFor("DAX readiness") { session.canKey }
        radio.send("S0|stream 0x84000012 slice=1")
        try await radio.waitFor("wrong slice") { !session.connected }
        XCTAssertFalse(session.canKey)
        XCTAssertFalse(radio.commands.contains("xmit 1"))
    }

    @MainActor
    func testWANValidatesBeforeHelloAndReceivesOnRegisteredSocket() async throws {
        // Exercise SmartSDR WAN signalling over local TCP. No cloud or TLS endpoint.
        let radio = try FakeFlexRadio()
        let session = try await radio.session(wan: true)
        defer { session.close() }
        try await session.start()
        XCTAssertEqual(radio.commands.first, "wan validate handle=test|loopback=")
        XCTAssertFalse(radio.commands.contains { $0.hasPrefix("client udpport ") })
        var registration: Data?
        try await radio.waitFor("WAN UDP registration") {
            registration = radio.readAudio()
            return registration != nil
        }
        XCTAssertEqual(registration, Data("client udp_register handle=0xAABBCCDD".utf8))
        try radio.sendAudio()
        try await radio.waitFor("DAX via WAN UDP registration") { session.audio?.receiving == true }
        XCTAssertFalse(session.canKey)
    }

    @MainActor
    func testLosingTXStreamOwnershipUnkeysWithoutRemovingOtherClientsStream() async throws {
        let radio = try FakeFlexRadio()
        let session = try await radio.session(tx: true)
        defer { session.close() }
        try await session.start()
        try radio.sendAudio()
        try await radio.waitFor("DAX readiness") { session.canKey }
        try await session.key()
        XCTAssertTrue(session.confirmed)
        radio.send("S0|stream 0x84000013 client_handle=0xFEDCBA98")
        try await radio.waitFor("TX ownership loss") { radio.failure != nil }
        try await radio.waitFor("cleanup after TX ownership loss") { radio.commands.contains("slice remove 2") }
        XCTAssertFalse(session.connected)
        XCTAssertFalse(session.confirmed)
        XCTAssertTrue(radio.commands.contains("xmit 0"))
        XCTAssertFalse(radio.commands.contains("stream set 0x84000013 tx=0"))
        XCTAssertFalse(radio.commands.contains("stream remove 0x84000013"))
    }
}
