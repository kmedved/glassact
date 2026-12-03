import Darwin
import GlassActSync

/// darko-display fork (DESIGN §13): which source addresses the direct
/// listener admits under the Host's local policy (approved keys, the approval
/// prompt, sign-in). The listener binds `[::]` on every interface, so a Mac
/// with a global IPv6 address or a port forward is reachable from the
/// internet: any other source is admitted as `PacketAdmission.remotePinnedOnly`
/// (approved keys only; never a prompt or a password).
///
/// Local: IPv4 loopback, RFC 1918, link-local and `100.64/10` (CGNAT,
/// Tailscale); IPv6 loopback, link-local, `fc00::/7` (ULA, Tailscale's
/// `fd7a:115c:a1e0::/48` included) and any global prefix on-link at one of
/// this Mac's interfaces, so a dual-stack LAN viewer keeps sign-in. IPv4-mapped
/// IPv6 (the dual-stack listener's IPv4 peers) is judged as IPv4.
enum LocalScope {
    /// An IPv6 prefix: 16 address bytes (masked) and its length in bits.
    struct Prefix: Equatable, Sendable {
        var bytes: [UInt8]
        var length: Int

        func matches(_ address: [UInt8]) -> Bool {
            guard address.count == 16, bytes.count == 16, (0...128).contains(length) else { return false }
            var bits = length
            var i = 0
            while bits > 0 {
                let mask: UInt8 = bits >= 8 ? 0xFF : UInt8(truncatingIfNeeded: 0xFF << (8 - bits))
                if address[i] & mask != bytes[i] & mask { return false }
                bits -= 8
                i += 1
            }
            return true
        }
    }

    /// Server queue, once per new connection (not per packet).
    static func contains(_ address: UDPAddress) -> Bool {
        contains(address, onLink: nil)
    }

    /// `onLink`: the on-link IPv6 prefixes (nil: this Mac's, from a snapshot
    /// at most `refreshUS` old).
    static func contains(_ address: UDPAddress, onLink: [Prefix]?) -> Bool {
        var storage = address.storage
        switch Int32(storage.ss_family) {
        case AF_INET:
            let sin = withUnsafeBytes(of: &storage) { $0.load(as: sockaddr_in.self) }
            return isLocal(v4: UInt32(bigEndian: sin.sin_addr.s_addr))
        case AF_INET6:
            let addr = withUnsafeBytes(of: &storage) { $0.load(as: sockaddr_in6.self).sin6_addr }
            let bytes = withUnsafeBytes(of: addr) { Array($0) }
            return isLocal(v6: bytes, onLink: onLink ?? onLinkPrefixes())
        default:
            return false
        }
    }

    /// An address literal ("192.168.1.7", "fe80::1"); not a name.
    static func contains(host: String, onLink: [Prefix]? = nil) -> Bool {
        guard let address = UDPAddress.parseLiteral(host: host, port: 0) else { return false }
        return contains(address, onLink: onLink)
    }

    /// `v4` in host byte order.
    static func isLocal(v4: UInt32) -> Bool {
        let a = v4 >> 24
        let b = (v4 >> 16) & 0xFF
        return a == 127                         // loopback
            || a == 10                          // RFC 1918
            || (a == 172 && b & 0xF0 == 16)     // RFC 1918 172.16/12
            || (a == 192 && b == 168)           // RFC 1918
            || (a == 169 && b == 254)           // link-local
            || (a == 100 && b & 0xC0 == 64)     // 100.64/10: CGNAT, Tailscale
    }

    static func isLocal(v6 bytes: [UInt8], onLink: [Prefix]) -> Bool {
        guard bytes.count == 16 else { return false }
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            let v4 = UInt32(bytes[12]) << 24 | UInt32(bytes[13]) << 16 | UInt32(bytes[14]) << 8 | UInt32(bytes[15])
            return isLocal(v4: v4)
        }
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true } // ::1
        if bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 { return true }             // fe80::/10
        if bytes[0] & 0xFE == 0xFC { return true }                                  // fc00::/7
        return onLink.contains { $0.matches(bytes) }
    }

    // MARK: - This Mac's on-link IPv6 prefixes

    /// How old the interface snapshot may be (µs): addresses change as
    /// networks do, and a new connection is rare enough to re-read them.
    static let refreshUS: UInt64 = 2_000_000
    private static let snapshot = Mutex<(atUS: UInt64, prefixes: [Prefix])?>(nil)

    static func onLinkPrefixes(nowUS: UInt64 = MonotonicClock.nowUS) -> [Prefix] {
        let cached = snapshot.withLock { s -> [Prefix]? in
            guard let s, nowUS &- s.atUS < refreshUS else { return nil }
            return s.prefixes
        }
        if let cached { return cached }
        let fresh = readOnLinkPrefixes()
        snapshot.withLock { $0 = (nowUS, fresh) }
        return fresh
    }

    /// Global-unicast (`2000::/3`) prefixes of 48–128 bits on interfaces that
    /// are up, neither loopback nor point-to-point (a tunnel's peers are not
    /// this Mac's link).
    static func readOnLinkPrefixes() -> [Prefix] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var prefixes: [Prefix] = []
        var cursor = head
        while let ifa = cursor {
            cursor = ifa.pointee.ifa_next
            let flags = Int32(bitPattern: ifa.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, flags & IFF_POINTOPOINT == 0,
                  let addr = ifa.pointee.ifa_addr, Int32(addr.pointee.sa_family) == AF_INET6,
                  let mask = ifa.pointee.ifa_netmask else { continue }
            let a = in6Bytes(addr)
            guard a[0] & 0xE0 == 0x20 else { continue }
            let m = in6Bytes(mask)
            let length = m.reduce(0) { $0 + $1.nonzeroBitCount }
            guard (48...128).contains(length) else { continue }
            let prefix = Prefix(bytes: zip(a, m).map { $0 & $1 }, length: length)
            if !prefixes.contains(prefix) { prefixes.append(prefix) }
        }
        return prefixes
    }

    /// A `sockaddr_in6`'s 16 address bytes, reading no further than its
    /// `sa_len` (netmasks may come shortened); the rest are zero.
    private static func in6Bytes(_ sa: UnsafeMutablePointer<sockaddr>) -> [UInt8] {
        let length = Int(sa.pointee.sa_len)
        let offset = MemoryLayout<sockaddr_in6>.offset(of: \.sin6_addr) ?? 8
        let raw = UnsafeRawPointer(sa)
        var out = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 where offset + i < length {
            out[i] = raw.load(fromByteOffset: offset + i, as: UInt8.self)
        }
        return out
    }
}
