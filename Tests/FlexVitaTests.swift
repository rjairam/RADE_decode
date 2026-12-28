// SPDX-License-Identifier: LGPL-2.1-only
import Foundation
import XCTest
@testable import FlexCore

final class FlexVitaTests: XCTestCase {
    private let stream: UInt32 = 0x84000012

    private func bytes(_ words: [UInt32]) -> Data {
        words.map { $0.bigEndian }.withUnsafeBytes { Data($0) }
    }

    private func mono(_ seq: Int, _ amplitude: Int16 = 10_000) -> Data {
        FlexDaxFrame.packet(streamID: stream, sequence: seq, samples: .init(repeating: amplitude, count: 128))
    }

    func testSignedMonoIFAndExtendedPackets() throws {
        let samples = (0..<128).map { Int16($0 * 512 - 32768) }
        var packet = FlexDaxFrame.packet(streamID: stream, sequence: 31, samples: samples)
        XCTAssertEqual(packet.count, 284)
        XCTAssertEqual(packet.prefix(32), bytes([0x18df0047, stream, 0x001c2d, 0x534c0123, 0, 0, 0, 0x80008200]))
        let frame = try XCTUnwrap(FlexDaxFrame.decode(packet, streamID: stream))
        XCTAssertEqual(frame.sequence, 15)
        XCTAssertEqual(frame.samples, samples)
        XCTAssertFalse(frame.stereo)
        packet.replaceSubrange(0..<4, with: bytes([0x38590047]))
        let extended = try XCTUnwrap(FlexDaxFrame.decode(packet, streamID: stream))
        XCTAssertEqual(extended.sequence, 9)
        XCTAssertEqual(extended.samples, samples)
    }

    func testStereoFloatDownmixSaturationAndTrailer() throws {
        let samples: [Float] = [-0.5, 0, 1, 1, -2, -2, .nan, .infinity]
        let packet = bytes([0x1c04000d, stream, 0x001c2d, 0x534c03e3] + samples.map(\.bitPattern) + [123])
        let frame = try XCTUnwrap(FlexDaxFrame.decode(packet, streamID: stream))
        XCTAssertEqual(frame.sequence, 4)
        XCTAssertTrue(frame.stereo)
        XCTAssertEqual(frame.samples, [-8192, 32767, -32768, 0])
    }

    func testRejectsTruncatedAndNonDaxDatagrams() {
        let packet = mono(0)
        for size in packet.indices {
            XCTAssertNil(FlexDaxFrame.decode(packet.prefix(size), streamID: stream))
        }
        XCTAssertNil(FlexDaxFrame.decode(packet + Data([0]), streamID: stream))
        XCTAssertNil(FlexDaxFrame.decode(packet, streamID: stream + 1))
        for i in [0, 3, 11, 12, 14, 15] {
            var bad = packet
            bad[i] = 0
            XCTAssertNil(FlexDaxFrame.decode(bad, streamID: stream))
        }
        let noPayload = bytes([0x18d00007, stream, 0x001c2d, 0x534c0123, 0, 0, 0])
        let halfStereo = bytes([0x18000005, stream, 0x001c2d, 0x534c03e3, 0])
        let meter = bytes([0x38000005, stream, 0x001c2d, 0x534c8002, 100])
        for data in [noPayload, halfStereo, meter] {
            XCTAssertNil(FlexDaxFrame.decode(data, streamID: stream))
        }
    }

    func testReordersAcrossWrapAndConcealsLossWithoutReplayingOldData() throws {
        var rx = FlexDaxReceiver()
        var clock = 0.0
        func feed(_ sequence: Int) -> [[Int16]]? {
            clock += 0.005
            return rx.receive(mono(sequence, Int16((sequence + 1) * 1000)), streamID: stream, now: clock)
        }
        XCTAssertEqual(feed(14), [])
        XCTAssertEqual(feed(0), [])
        XCTAssertNil(feed(0))
        XCTAssertEqual(feed(15), [])
        XCTAssertEqual(feed(2), [])
        XCTAssertEqual(feed(3), [])
        let first = try XCTUnwrap(feed(4)?.first)
        XCTAssertNil(feed(1))
        XCTAssertEqual(first.count, 160)
        // Allow for the 72-sample input filter delay; seq 1 is concealed.
        XCTAssertEqual(first[45], 2250)
        XCTAssertEqual(first[87], 2400)
        XCTAssertEqual(first[130], 150)
        let second = try XCTUnwrap(feed(5)?.first)
        XCTAssertEqual(second[12], 0)
        XCTAssertEqual(second[55], 450)
        clock += 0.2
        XCTAssertEqual(feed(14), [])
        XCTAssertEqual(feed(15), [])
        XCTAssertEqual(feed(0), [])
        XCTAssertEqual(feed(1)?.count, 1)
    }

    func testCadenceDetects48kMonoAndDecimatesTo8k() throws {
        var rx = FlexDaxReceiver()
        for i in 0..<400 {
            _ = try XCTUnwrap(rx.receive(mono(i), streamID: stream, now: Double(i) / 375))
        }
        var count = 0
        for i in 400..<775 {
            let chunks = try XCTUnwrap(rx.receive(mono(i), streamID: stream, now: Double(i) / 375))
            count += chunks.count
            if let chunk = chunks.first { XCTAssertEqual(chunk.last, 1500) }
        }
        XCTAssertEqual(count, 50)
    }

    func testPolyphaseAudioRoundTripAndTail() throws {
        let tone = (0..<1600).map { Int16(12_000 * sin(Double($0) * Double.pi / 4)) }
        var tx = FlexDaxTransmitter()
        var packets = [Data]()
        for i in stride(from: 0, to: tone.count, by: 160) {
            packets += tx.encode(Array(tone[i..<(i + 160)]), streamID: stream)
        }
        packets += tx.finish(streamID: stream)
        XCTAssertEqual(tx.finish(streamID: stream), [])
        XCTAssertEqual(packets.count, 39) // 4800 samples + 69 filter tail + final packet padding
        var single = FlexDaxTransmitter()
        let entire = single.encode(tone, streamID: stream)
        XCTAssertEqual(packets, entire + single.finish(streamID: stream))
        let next = try XCTUnwrap(tx.encode(tone, streamID: stream).first)
        XCTAssertEqual(FlexDaxFrame.decode(next, streamID: stream)?.sequence, 7)
        var rx = FlexDaxReceiver()
        var samples = [Int16]()
        for (index, packet) in packets.enumerated() {
            let frame = try XCTUnwrap(FlexDaxFrame.decode(packet, streamID: stream))
            XCTAssertEqual(frame.sequence, index & 15)
            let now = Double(index) * FlexDaxTransmitter.packetDuration
            let chunks = try XCTUnwrap(rx.receive(packet, streamID: stream, now: now))
            for chunk in chunks { samples += chunk }
        }
        XCTAssertEqual(samples.count, 1600)
        // 35.5 + 71.5 samples of filter delay, first decimated output at index 2.
        for i in 100..<1500 {
            XCTAssertEqual(Double(samples[i + 35]), Double(tone[i]) * 0.15, accuracy: 2)
        }
    }

    func testMeterSourceUnitsExpiryAndKeyOwnership() {
        var meters = FlexTxMeters()
        let definitions = "meter 9.src=AMP#9.nam=FWDPWR#9.unit=dBm#12.src=TX-#12.nam=FWDPWR#" +
            "12.desc=RF Power Forward#12.unit=dBm#14.src=TX-#14.nam=SWR#14.unit=SWR#"
        XCTAssertEqual(meters.configure(definitions), [12, 14])
        let both = bytes([0x38520009, 0x700, 0x001c2d, 0x534c8002, 0, 0, 0, 0x000c1900, 0x000e00c0])
        meters.receive(both, now: 1)
        XCTAssertEqual(meters.snapshot(keyedAt: 1, now: 1).watts, 100)
        XCTAssertEqual(meters.snapshot(keyedAt: 1, now: 1).swr, 1.5)
        XCTAssertNil(meters.snapshot(keyedAt: 1.1, now: 1.2).watts)
        XCTAssertNil(meters.snapshot(keyedAt: 1.1, now: 1.2).swr)
        let trailer = bytes([0x3c000006, 0x700, 0x001c2d, 0x534c8002, 0x000c1400, 0x000e0180])
        meters.receive(trailer, now: 1.5)
        XCTAssertEqual(meters.snapshot(keyedAt: 1, now: 2.1).watts, 10)
        XCTAssertNil(meters.snapshot(keyedAt: 1, now: 2.1).swr)
        XCTAssertNil(meters.snapshot(keyedAt: 1, now: 3).watts)
        let noPower = bytes([0x38000006, 0x700, 0x001c2d, 0x534c8002, 0x000c0000, 0x000e00c0])
        meters.receive(noPower, now: 3)
        XCTAssertNil(meters.snapshot(keyedAt: 1, now: 3).swr)
        XCTAssertTrue(meters.configure("12.src=TX-#12.nam=FWDPWR#12.unit=volts#").isEmpty)
        XCTAssertEqual(meters.configure("40961.nam=swr#40961.src=tx-#40961.unit=swr"), [40961])
        meters.receive(bytes([0x38000005, 0x700, 0x001c2d, 0x534c8002, 0xa0010180]), now: 5)
        XCTAssertEqual(meters.snapshot(keyedAt: 5, now: 5).swr, 3)
    }

    func testDiscoveryUsesDatagramSourceAndChecksVitaIdentity() {
        var text = Data("model=FLEX-6600 serial=1111-2222 nickname=Main_Radio ip=192.168.1.3 port=4992\0".utf8)
        while !text.count.isMultiple(of: 4) { text.append(0) }
        let words = UInt32(7 + text.count / 4)
        var packet = bytes([0x38d00000 | words, 0x800, 0x001c2d, 0x534cffff, 0, 0, 0]) + text
        let host = "192.168.1.3"
        XCTAssertEqual(FlexAdvertisement.parse(packet, source: host),
                       FlexAdvertisement(host: host, port: 4992, model: "FLEX-6600", serial: "1111-2222", nickname: "Main Radio"))
        XCTAssertNil(FlexAdvertisement.parse(packet, source: "10.0.0.2"))
        XCTAssertNil(FlexAdvertisement.parse(packet.dropLast(4), source: host))
        packet[15] = 0
        XCTAssertNil(FlexAdvertisement.parse(packet, source: host))
    }
}
