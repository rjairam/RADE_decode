// SPDX-License-Identifier: LGPL-2.1-only
// SmartSDR datagrams, adapted from RADE_decode_Android's FlexRadio transport.
// Each receiver, transmitter and meter bank belongs to a single serial queue.

import Foundation

/// VITA-49 fields common to FlexRadio IF and Extended Data packets. Do all
/// offset checks before reading payloads, including optional timestamps/trailer.
private nonisolated struct FlexVita {
    let flags: UInt16
    let stream: UInt32
    let classID: UInt32
    let payload: Range<Int>

    init?(_ bytes: UnsafeRawBufferPointer) {
        guard bytes.count >= 16 else { return nil }
        func word(_ offset: Int) -> UInt32 {
            UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        }
        let header = word(0)
        flags = UInt16(header >> 16)
        guard flags & 0xf800 == 0x1800 || flags & 0xf800 == 0x3800,
              Int(header & 0xffff) * 4 == bytes.count, word(8) == 0x001c2d else { return nil }
        stream = word(4)
        classID = word(12)
        var start = 16
        if flags & 0xc0 != 0 { start += 4 }
        if flags & 0x30 != 0 { start += 8 }
        let end = bytes.count - (flags & 0x0400 == 0 ? 0 : 4)
        guard start < end else { return nil }
        payload = start..<end
    }

    var extended: Bool { flags & 0xf800 == 0x3800 }
}

nonisolated struct FlexAdvertisement: Identifiable, Equatable {
    let host: String
    let port: UInt16
    let model: String
    let serial: String
    let nickname: String
    var id: String { serial }

    static func parse(_ data: Data, source: String) -> Self? {
        data.withUnsafeBytes { bytes -> Self? in
            guard let vita = FlexVita(bytes), vita.extended, vita.stream == 0x800,
                  vita.classID == 0x534cffff else { return nil }
            let text = String(decoding: bytes[vita.payload].prefix { $0 != 0 }, as: UTF8.self)
            var fields: [String: String] = [:]
            for pair in text.split(separator: " ") {
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                if parts.count == 2 { fields[parts[0].lowercased()] = String(parts[1]) }
            }
            // Only offer a connection to the observed sender, never a redirected IP.
            guard fields["ip"] ?? source == source, !source.isEmpty,
                  let model = fields["model"], !model.isEmpty,
                  let serial = fields["serial"], !serial.isEmpty,
                  let port = UInt16(fields["port"] ?? "4992"), port > 0 else { return nil }
            let nickname = (fields["nickname"] ?? fields["name"] ?? "")
                .replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: "\u{7f}", with: " ")
            return Self(host: source, port: port, model: model, serial: serial, nickname: nickname)
        }
    }
}

nonisolated struct FlexDaxFrame {
    let sequence: Int
    let stereo: Bool
    let samples: [Int16]

    static func decode(_ data: Data, streamID: UInt32) -> Self? {
        data.withUnsafeBytes { bytes -> Self? in
            guard let vita = FlexVita(bytes), vita.stream == streamID else { return nil }
            let stereo: Bool
            switch vita.classID {
            case 0x534c0123: stereo = false   // reduced bandwidth, signed mono
            case 0x534c03e3: stereo = true    // full bandwidth, stereo Float32
            default: return nil
            }
            let step = stereo ? 8 : 2
            guard vita.payload.count.isMultiple(of: step) else { return nil }
            func channel(_ offset: Int) -> Float {
                Float(bitPattern: UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            }
            var pcm = [Int16]()
            pcm.reserveCapacity(vita.payload.count / step)
            for i in stride(from: vita.payload.lowerBound, to: vita.payload.upperBound, by: step) {
                if stereo {
                    let mono = (channel(i) + channel(i + 4)) * 0.5
                    pcm.append(mono.isFinite ? Int16(max(-32768, min(32767, mono * 32768))) : 0)
                } else {
                    pcm.append(Int16(bigEndian: bytes.loadUnaligned(fromByteOffset: i, as: Int16.self)))
                }
            }
            return Self(sequence: Int(vita.flags & 15), stereo: stereo, samples: pcm)
        }
    }

    static let packetSamples = 128

    /// TX uses a seven-word IF header. Timestamps are zero because our clock
    /// is independent of the radio. The sequence field wraps every 16 packets.
    static func packet(streamID: UInt32, sequence: Int, samples: [Int16]) -> Data {
        precondition(samples.count == packetSamples)
        let size = 28 + packetSamples * 2
        var packet = Data(count: size)
        packet.withUnsafeMutableBytes { bytes in
            let flags: UInt32 = 0x18d00000 | UInt32(sequence & 15) << 16 | UInt32(size / 4)
            let header: [UInt32] = [flags, streamID, 0x001c2d, 0x534c0123]
            for (i, word) in header.enumerated() {
                bytes.storeBytes(of: word.bigEndian, toByteOffset: 4 * i, as: UInt32.self)
            }
            for (i, sample) in samples.enumerated() {
                bytes.storeBytes(of: sample.bigEndian, toByteOffset: 28 + 2 * i, as: Int16.self)
            }
        }
        return packet
    }
}

/// Streaming Blackman-Harris windowed sinc, using the Android modem's
/// filter lengths and cutoffs. Preserve history across UDP and codec frames.
private nonisolated struct FlexFIR {
    private var history: [Double]
    private var head = 0

    init(length: Int) { history = .init(repeating: 0, count: length) }

    static func prototype(length: Int, cutoff: Double) -> [Double] {
        let m = Double(length - 1)
        return (0..<length).map { i in
            let x = Double.pi * (Double(i) - m / 2)
            let w = 2 * Double.pi * Double(i) / m
            let window = 0.35875 - 0.48829 * cos(w) + 0.14128 * cos(2 * w) - 0.01168 * cos(3 * w)
            return window * (x == 0 ? 2 * cutoff : sin(2 * cutoff * x) / x)
        }
    }

    static func normalized(_ taps: [Double], gain: Double = 1) -> [Double] {
        let scale = gain / taps.reduce(0, +)
        return taps.map { $0 * scale }
    }

    mutating func push(_ sample: Int16) {
        head = head > 0 ? head - 1 : history.count - 1
        history[head] = Double(sample)
    }

    func filtered(_ taps: [Double]) -> Int16 {
        var sum = 0.0
        var index = head
        for tap in taps {
            sum += tap * history[index]
            index += 1
            if index == history.count { index = 0 }
        }
        return Int16(max(-32767, min(32767, sum.rounded())))
    }
}

nonisolated struct FlexDaxReceiver {
    // Match the RADE network-input attenuation used by both Android and IC-705.
    private static func taps(factor: Int) -> [Double] {
        let prototype = FlexFIR.prototype(length: factor * 48, cutoff: 0.5 / Double(factor))
        return FlexFIR.normalized(prototype, gain: 0.15)
    }
    private static let taps24 = taps(factor: 3)
    private static let taps48 = taps(factor: 6)
    private var history = FlexFIR(length: taps24.count)
    private var phase = 0
    private var chunk = [Int16]()
    private var faster = false
    private var intervalStart: TimeInterval = 0
    private var sampleCount = 0
    private var pending: [Int: [Int16]] = [:]
    private var expected = 0
    private var lastPacket: TimeInterval = 0
    private var stream: UInt32?
    private var stereo = false
    private var blockSize = 0

    /// Returns nil on invalid, unrelated, late or duplicate packets. An empty
    /// array means valid audio was buffered pending a full 20 ms modem chunk.
    mutating func receive(_ data: Data, streamID: UInt32,
                          now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [[Int16]]? {
        guard let frame = FlexDaxFrame.decode(data, streamID: streamID) else { return nil }
        let seq = frame.sequence
        if stream != streamID || now - lastPacket > 0.05 || blockSize != frame.samples.count || stereo != frame.stereo {
            // A pause can span an entire sequence cycle. Never replay old audio.
            pending.removeAll()
            expected = seq
            stream = streamID
            stereo = frame.stereo
            blockSize = frame.samples.count
            intervalStart = now
            sampleCount = 0
            chunk.removeAll()
            resetFilter(fast: stereo && blockSize >= 256)
        }
        guard (seq - expected) & 15 < 8, pending[seq] == nil else { return nil }
        lastPacket = now
        pending[seq] = frame.samples
        var output = [[Int16]]()
        // Allow three packets of reordering, then insert silence to preserve clock.
        while pending[expected] != nil || (3...7).contains((seq - expected) & 15) {
            let pcm = pending.removeValue(forKey: expected) ?? [Int16](repeating: 0, count: blockSize)
            expected = (expected + 1) & 15
            // Neither DAX class carries sample rate. Verify the initial estimate
            // by cadence since some radios deliver 24 kHz stereo or 48 kHz mono.
            sampleCount += pcm.count
            let elapsed = now - intervalStart
            if elapsed >= 1 {
                let rate = Double(sampleCount) / elapsed
                if !faster && (40_000...56_000).contains(rate) { resetFilter(fast: true) }
                if faster && (20_000...28_000).contains(rate) { resetFilter(fast: false) }
                intervalStart = now
                sampleCount = 0
            }
            let factor = faster ? 6 : 3
            let taps = faster ? Self.taps48 : Self.taps24
            for sample in pcm {
                history.push(sample)
                phase += 1
                if phase == factor {
                    phase = 0
                    chunk.append(history.filtered(taps))
                    if chunk.count == 160 {
                        output.append(chunk)
                        chunk.removeAll()
                    }
                }
            }
        }
        return output
    }

    private mutating func resetFilter(fast: Bool) {
        faster = fast
        phase = 0
        history = FlexFIR(length: fast ? Self.taps48.count : Self.taps24.count)
    }
}

nonisolated struct FlexDaxTransmitter {
    static let packetDuration = Double(FlexDaxFrame.packetSamples) / 24_000
    private static let phaseLength = 24
    private static let phases: [[Double]] = {
        let taps = FlexFIR.prototype(length: 3 * phaseLength, cutoff: 3_500 / 24_000)
        return (0..<3).map { phase in
            FlexFIR.normalized(stride(from: phase, to: taps.count, by: 3).map { taps[$0] })
        }
    }()
    private var history = FlexFIR(length: phaseLength)
    private var pending = [Int16]()
    private var sequence = 0
    private var stream: UInt32?
    private var active = false

    /// Polyphase interpolation from the 8 kHz modem to 24 kHz signed mono.
    mutating func encode(_ samples: [Int16], streamID: UInt32) -> [Data] {
        guard !samples.isEmpty else { return [] }
        if stream != streamID {
            self = Self()
            stream = streamID
        }
        active = true
        var packets = [Data]()
        for sample in samples {
            history.push(sample)
            for taps in Self.phases {
                pending.append(history.filtered(taps))
                if pending.count == FlexDaxFrame.packetSamples {
                    packets.append(nextPacket(streamID))
                }
            }
        }
        return packets
    }

    /// Drain the filter and pad just the final datagram. Preserve sequence on re-key.
    mutating func finish(streamID: UInt32) -> [Data] {
        guard active, stream == streamID else { return [] }
        var tail = encode(.init(repeating: 0, count: Self.phaseLength - 1), streamID: streamID)
        if !pending.isEmpty {
            pending += [Int16](repeating: 0, count: FlexDaxFrame.packetSamples - pending.count)
            tail.append(nextPacket(streamID))
        }
        active = false
        history = FlexFIR(length: Self.phaseLength)
        return tail
    }

    private mutating func nextPacket(_ streamID: UInt32) -> Data {
        let data = FlexDaxFrame.packet(streamID: streamID, sequence: sequence, samples: pending)
        sequence = (sequence + 1) & 15
        pending.removeAll(keepingCapacity: true)
        return data
    }
}

nonisolated struct FlexTxMeters {
    private var powerID: Int?
    private var swrID: Int?
    private var power: (value: Double, time: TimeInterval)?
    private var ratio: (value: Double, time: TimeInterval)?

    /// Select the radio transmitter only, excluding slice and amplifier meters.
    @discardableResult
    mutating func configure(_ reply: String) -> [Int] {
        self = Self()
        var fields: [Int: [String: String]] = [:]
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = text.dropFirst(text.hasPrefix("meter ") ? 6 : 0)
        for entry in list.split(separator: "#") {
            let parts = entry.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces).split(separator: ".")
            guard key.count == 2, let id = UInt16(key[0]) else { continue }
            fields[Int(id), default: [:]][key[1].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces).uppercased()
        }
        for (id, meter) in fields where meter["src"] == "TX" || meter["src"] == "TX-" {
            if meter["nam"] == "FWDPWR", meter["unit"] == "DBM" { powerID = id }
            if meter["nam"] == "SWR", meter["unit"] == "SWR" { swrID = id }
        }
        return [powerID, swrID].compactMap { $0 }
    }

    mutating func receive(_ data: Data, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard powerID != nil || swrID != nil else { return }
        data.withUnsafeBytes { bytes in
            guard let vita = FlexVita(bytes), vita.extended, vita.stream == 0x700,
                  vita.classID == 0x534c8002 else { return }
            for i in stride(from: vita.payload.lowerBound, to: vita.payload.upperBound, by: 4) {
                let id = Int(UInt16(bigEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt16.self)))
                let raw = Int16(bigEndian: bytes.loadUnaligned(fromByteOffset: i + 2, as: Int16.self))
                let value = Double(raw) / 128
                if id == powerID {
                    power = (-100...63).contains(value) ? (pow(10, (value - 30) / 10), now) : nil
                } else if id == swrID {
                    ratio = value >= 1 ? (value, now) : nil
                }
            }
        }
    }

    /// Do not show stale or pre-key measurements, or SWR at negligible output.
    func snapshot(keyedAt: TimeInterval, now: TimeInterval = ProcessInfo.processInfo.systemUptime)
        -> (watts: Double?, swr: Double?) {
        func fresh(_ sample: (value: Double, time: TimeInterval)?) -> Double? {
            guard let sample, sample.time >= keyedAt, (0...1).contains(now - sample.time) else { return nil }
            return sample.value
        }
        let watts = fresh(power)
        return (watts, powerID == nil || (watts ?? 0) >= 0.05 ? fresh(ratio) : nil)
    }
}
