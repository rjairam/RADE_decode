// SPDX-License-Identifier: LGPL-2.1-only
// SmartSDR v3+ radio state. See rjairam/RADE_decode_Android, branch feature/flexradio.
import Foundation

nonisolated enum FlexMode: String, CaseIterable {
    case auto = "Auto", digl = "DIGL", digu = "DIGU"

    func sideband(hz: UInt64, v2: Bool) -> String {
        self == .auto ? (!v2 && hz < 10_000_000 ? "DIGL" : "DIGU") : rawValue
    }
}

nonisolated struct FlexSettings: Codable, Equatable {
    var host = ""
    var port: UInt16 = 4992
    var slice: Int?
    var dax = 1
    var smartLink = false
    var frequencyHz: UInt64 = 14_236_000
    private var localTX = false
    private var remoteTX = false
    var allowTX: Bool {
        get { smartLink ? remoteTX : localTX }
        set {
            if smartLink { remoteTX = newValue } else { localTX = newValue }
        }
    }

    static var saved: Self {
        get {
            guard let data = UserDefaults.standard.data(forKey: "flexSettings"),
                  let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
            return value
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "flexSettings") }
    }
}

nonisolated struct FlexError: LocalizedError {
    let message: String
    let code: UInt32?
    init(_ message: String, code: UInt32? = nil) {
        self.message = message
        self.code = code
    }
    var errorDescription: String? { message }
}

nonisolated extension UInt32 {
    static func flexID(_ value: String) -> UInt32? {
        UInt32(value.lowercased().hasPrefix("0x") ? String(value.dropFirst(2)) : value, radix: 16)
    }
    var flexHex: String { String(format: "0x%08X", self) }
}

nonisolated struct FlexStatus {
    struct Slice {
        var owner: UInt32?
        var hz: UInt64 = 0
        var mode = ""
        var dax = 0
        var active = false
        var tx = false
        var xit = false
    }

    struct Stream {
        var owner: UInt32?
        var type: String?
        var channel: Int?
        var slice: Int?
        var tx: Bool?
    }

    var clients = [UInt32: String]()
    var slices = [Int: Slice]()
    var streams = [UInt32: Stream]()
    var removedStream: UInt32?
    var interlock = ""
    var interlockRevision = 0
    var txOwner: UInt32?
    var txAllowed: Bool?
    var daxSource: Bool?
    var power: Int?
    var limit: Int?
    var powerRevision = 0
    var powerAllowed = false
    var tune = false
    var receiving: Bool { ["READY", "RECEIVE", "NOT_READY", "TIMEOUT", "TX_FAULT"].contains(interlock) }

    // S-prefix is the originator, not necessarily the owner. A status may
    // update only one property, including when it precedes a command reply.
    mutating func update(_ line: String) {
        removedStream = nil
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { return }
        let id = String(parts[1])
        var fields = [String: String]()
        for word in parts.dropFirst() {
            guard let i = word.firstIndex(of: "=") else { continue }
            fields[word[..<i].lowercased()] = String(word[word.index(after: i)...])
        }
        let removed = fields["in_use"] == "0" || parts.last == "removed"
        switch parts[0] {
        case "client":
            guard let key = UInt32.flexID(id) else { return }
            if parts.dropFirst(2).first == "disconnected" {
                clients[key] = nil
            } else if let value = fields["client_id"], (1...64).contains(value.utf8.count),
                      value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) {
                clients[key] = value
            }
        case "slice":
            guard let index = Int(id), (0...7).contains(index) else { return }
            if removed { slices[index] = nil; return }
            var value = slices[index] ?? Slice()
            if let s = fields["client_handle"] { value.owner = UInt32.flexID(s) }
            if let s = fields["rf_frequency"] {
                let mhz = Double(s) ?? 0
                value.hz = (0...1_000_000).contains(mhz) ? UInt64((mhz * 1e6).rounded()) : 0
            }
            if let s = fields["mode"] { value.mode = s.uppercased() }
            if let s = fields["dax"] { value.dax = Int(s) ?? 0 }
            if let s = fields["active"] { value.active = s == "1" }
            if let s = fields["tx"] { value.tx = s == "1" }
            if let s = fields["xit_on"] { value.xit = s != "0" }
            slices[index] = value
        case "stream":
            guard let key = UInt32.flexID(id) else { return }
            if removed {
                removedStream = key
                streams[key] = nil
                return
            }
            var value = streams[key] ?? Stream()
            if let s = fields["client_handle"] { value.owner = UInt32.flexID(s) }
            if let s = fields["type"] { value.type = s }
            if let s = fields["slice"] { value.slice = Int(s) }
            if let s = fields["dax_channel"] { value.channel = Int(s) }
            if let s = fields["tx"] { value.tx = s == "1" }
            streams[key] = value
        case "interlock":
            if let s = fields["state"] {
                interlockRevision += 1
                interlock = s
                if receiving { txOwner = nil }
            }
            if let s = fields["tx_client_handle"] { txOwner = UInt32.flexID(s) }
            if let s = fields["tx_allowed"] { txAllowed = s == "1" }
        case "transmit" where id != "band":
            // Band records describe recalled settings for other bands.
            func percent(_ field: String) -> Int? {
                guard let n = Int(field), (0...100).contains(n) else { return nil }
                return n
            }
            if let s = fields["dax"] { daxSource = s == "1" }
            if let s = fields["tune"] { tune = s != "0" }
            if let s = fields["tx_rf_power_changes_allowed"] { powerAllowed = s == "1" }
            if let s = fields["max_power_level"] { limit = percent(s) }
            if let s = fields["rfpower"] { power = percent(s); powerRevision += 1 }
        default: break
        }
    }
}
