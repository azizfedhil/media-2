import Foundation
import Darwin

/// The router's hardware (MAC) address, read from the system's ARP table.
///
/// The Wi-Fi name (and the access point's BSSID) need the Access WiFi Information entitlement, which a sideloaded
/// build does not have. The ARP table needs nothing: iOS keeps an entry for the default gateway for as long as the
/// phone is talking through it. A router's MAC is unique and does not change when its IP does, so it tells two
/// networks apart even when both use 192.168.1.1.
///
/// The table is read with `sysctl` and parsed by hand. The kernel's route headers are not importable on iOS, so the
/// layout is spelled out below (it has been fixed for as long as Darwin has had `rt_msghdr`), and every read is
/// bounds-checked: a layout that is not what is expected just returns nil and the caller falls back to the IP.
enum GatewayMAC {
    // Values from <sys/socket.h> / <net/route.h>, which Swift does not see on iOS.
    private static let netRtFlags: Int32 = 2          // NET_RT_FLAGS
    private static let rtfLLInfo: Int32 = 0x400       // RTF_LLINFO: routes that carry a link-layer address
    private static let afInet: UInt8 = 2              // AF_INET
    private static let afLink: UInt8 = 18             // AF_LINK
    /// sizeof(struct rt_msghdr). A few neighbouring sizes are tried if the sockaddr does not start here.
    private static let headerSizes: [Int] = [92, 96, 88]

    /// "aa:bb:cc:dd:ee:ff" for the given IPv4 address, or nil when the table has no usable entry for it.
    nonisolated static func lookup(ip: String) -> String? {
        guard let wanted = ipv4Bytes(ip) else { return nil }
        guard let table = readTable() else { return nil }
        return findMAC(for: wanted, in: table)
    }

    // MARK: Reading

    private nonisolated static func readTable() -> [UInt8]? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, netRtFlags, rtfLLInfo]
        for _ in 0..<3 {
            var length: Int = 0
            let sized: Int32 = sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0)
            guard sized == 0, length > 0 else { return nil }
            // The table can grow between the two calls, so leave some room.
            var capacity: Int = length + 2048
            var buffer: [UInt8] = [UInt8](repeating: 0, count: capacity)
            let read: Int32 = sysctl(&mib, UInt32(mib.count), &buffer, &capacity, nil, 0)
            if read == 0 {
                return Array(buffer.prefix(capacity))
            }
            if errno != ENOMEM { return nil }
        }
        return nil
    }

    // MARK: Parsing

    private nonisolated static func ipv4Bytes(_ ip: String) -> [UInt8]? {
        let parts: [Substring] = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var out: [UInt8] = []
        for part in parts {
            guard let n = UInt8(part) else { return nil }
            out.append(n)
        }
        return out
    }

    /// Sockaddrs are padded to a multiple of four bytes (and an empty one still takes four).
    private nonisolated static func padded(_ length: Int) -> Int {
        length > 0 ? 1 + ((length - 1) | 3) : 4
    }

    private nonisolated static func findMAC(for wanted: [UInt8], in table: [UInt8]) -> String? {
        let total: Int = table.count
        var offset: Int = 0
        while offset + 4 <= total {
            let messageLength: Int = Int(table[offset]) | (Int(table[offset + 1]) << 8)
            guard messageLength >= 8, offset + messageLength <= total else { return nil }
            let end: Int = offset + messageLength
            if let mac = macInMessage(table, start: offset, end: end, wanted: wanted) { return mac }
            offset = end
        }
        return nil
    }

    /// One routing message: a header, then the destination sockaddr_inarp, then the sockaddr_dl with the MAC.
    private nonisolated static func macInMessage(_ t: [UInt8], start: Int, end: Int, wanted: [UInt8]) -> String? {
        for header in headerSizes {
            let sin: Int = start + header
            guard sin + 8 <= end, t[sin + 1] == afInet else { continue }
            let sinLength: Int = Int(t[sin])
            guard sinLength >= 8 else { continue }
            let address: [UInt8] = Array(t[(sin + 4)..<(sin + 8)])
            guard address == wanted else { return nil }
            let sdl: Int = sin + padded(sinLength)
            guard sdl + 8 <= end, t[sdl + 1] == afLink else { return nil }
            let nameLength: Int = Int(t[sdl + 5])
            let addressLength: Int = Int(t[sdl + 6])
            let mac: Int = sdl + 8 + nameLength
            guard addressLength == 6, mac + 6 <= end else { return nil }
            return format(Array(t[mac..<(mac + 6)]))
        }
        return nil
    }

    private nonisolated static func format(_ bytes: [UInt8]) -> String? {
        // An unresolved entry reads as all zeros, a broadcast one as all ones.
        let allZero: Bool = bytes.allSatisfy { $0 == 0 }
        let allOnes: Bool = bytes.allSatisfy { $0 == 0xFF }
        guard !allZero, !allOnes else { return nil }
        let hex: [String] = bytes.map { String(format: "%02x", $0) }
        return hex.joined(separator: ":")
    }
}
