import Darwin
import GlassActSync

/// darko-display fork (DESIGN §13): which source addresses the direct
/// listener admits under the Host's local policy (approved keys, the approval
/// prompt, sign-in). The listener binds `[::]` on every interface, so a Mac
/// with a global IPv6 address or a port forward is reachable from the
/// internet: any other source is admitted as `PacketAdmission.remotePinnedOnly`
/// (approved keys only; never a prompt or a password).
///
/// Local: IPv4 loopback, RFC 1918, link-local and, only while this Mac has a
/// point-to-point interface up with an address in it (Tailscale's `utun`),
/// `100.64/10`: that range is also ISPs' carrier-grade NAT, whose other
/// subscribers are strangers. IPv6 loopback, link-local, `fc00::/7` (ULA,
/// Tailscale's `fd7a:115c:a1e0::/48` included) and any global prefix on-link
/// at one of this Mac's interfaces, so a dual-stack LAN viewer keeps sign-in.
/// IPv4-mapped IPv6 (the dual-stack listener's IPv4 peers) is judged as IPv4.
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

    /// What the rules read from this Mac's interfaces.
    struct Interfaces: Equatable, Sendable {
        /// Global IPv6 prefixes on-link here.
        var onLink: [Prefix] = []
        /// An interface that is up and point-to-point (a tunnel: Tailscale's
        /// `utun`) has an IPv4 address in `100.64/10`. Only then is that range
        /// local: without one, a source there is a carrier-grade NAT neighbour.
        var hasPointToPointCGNAT = false
    }

    /// Server queue, once per new connection (not per packet).
    static func contains(_ address: UDPAddress) -> Bool {
        contains(address, interfaces: nil)
    }

    /// `interfaces`: nil reads this Mac's, from a snapshot at most
    /// `refreshUS` old (an IPv4 source only when it's in `100.64/10`).
    static func contains(_ address: UDPAddress, interfaces: Interfaces?) -> Bool {
        var storage = address.storage
        switch Int32(storage.ss_family) {
        case AF_INET:
            let sin = withUnsafeBytes(of: &storage) { $0.load(as: sockaddr_in.self) }
            return isLocal(v4: UInt32(bigEndian: sin.sin_addr.s_addr),
                           pointToPointCGNAT: (interfaces ?? current()).hasPointToPointCGNAT)
        case AF_INET6:
            let addr = withUnsafeBytes(of: &storage) { $0.load(as: sockaddr_in6.self).sin6_addr }
            let bytes = withUnsafeBytes(of: addr) { Array($0) }
            return isLocal(v6: bytes, interfaces: interfaces ?? current())
        default:
            return false
        }
    }

    /// An address literal ("192.168.1.7", "fe80::1"); not a name.
    static func contains(host: String, interfaces: Interfaces? = nil) -> Bool {
        guard let address = UDPAddress.parseLiteral(host: host, port: 0) else { return false }
        return contains(address, interfaces: interfaces)
    }

    /// `v4` in host byte order. `pointToPointCGNAT` is asked only for an
    /// address in `100.64/10`.
    static func isLocal(v4: UInt32, pointToPointCGNAT: @autoclosure () -> Bool) -> Bool {
        let a = v4 >> 24
        let b = (v4 >> 16) & 0xFF
        return a == 127                         // loopback
            || a == 10                          // RFC 1918
            || (a == 172 && b & 0xF0 == 16)     // RFC 1918 172.16/12
            || (a == 192 && b == 168)           // RFC 1918
            || (a == 169 && b == 254)           // link-local
            || (isCGNAT(v4: v4) && pointToPointCGNAT()) // 100.64/10: Tailscale's, not the ISP's
    }

    /// `100.64/10` (RFC 6598 shared address space: ISPs' CGNAT and Tailscale).
    static func isCGNAT(v4: UInt32) -> Bool {
        v4 >> 24 == 100 && (v4 >> 16) & 0xC0 == 64
    }

    static func isLocal(v6 bytes: [UInt8], interfaces: Interfaces) -> Bool {
        guard bytes.count == 16 else { return false }
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            let v4 = UInt32(bytes[12]) << 24 | UInt32(bytes[13]) << 16 | UInt32(bytes[14]) << 8 | UInt32(bytes[15])
            return isLocal(v4: v4, pointToPointCGNAT: interfaces.hasPointToPointCGNAT)
        }
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true } // ::1
        if bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 { return true }             // fe80::/10
        if bytes[0] & 0xFE == 0xFC { return true }                                  // fc00::/7
        return interfaces.onLink.contains { $0.matches(bytes) }
    }

    // MARK: - This Mac's interfaces

    /// How old the interface snapshot may be (µs): addresses change as
    /// networks do (Tailscale comes up or goes down), and a new connection is
    /// rare enough to re-read them.
    static let refreshUS: UInt64 = 2_000_000
    private static let snapshot = Mutex<(atUS: UInt64, interfaces: Interfaces)?>(nil)

    static func current(nowUS: UInt64 = MonotonicClock.nowUS) -> Interfaces {
        let cached = snapshot.withLock { s -> Interfaces? in
            guard let s, nowUS &- s.atUS < refreshUS else { return nil }
            return s.interfaces
        }
        if let cached { return cached }
        let fresh = readInterfaces()
        snapshot.withLock { $0 = (nowUS, fresh) }
        return fresh
    }

    /// One `getifaddrs` pass over interfaces that are up. `onLink`:
    /// global-unicast (`2000::/3`) prefixes of 48–128 bits on interfaces
    /// neither loopback nor point-to-point (a tunnel's peers are not this
    /// Mac's link). `hasPointToPointCGNAT`: a point-to-point one holds a
    /// `100.64/10` IPv4 address.
    static func readInterfaces() -> Interfaces {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return Interfaces() }
        defer { freeifaddrs(head) }
        var out = Interfaces()
        var cursor = head
        while let ifa = cursor {
            cursor = ifa.pointee.ifa_next
            let flags = Int32(bitPattern: ifa.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let addr = ifa.pointee.ifa_addr else { continue }
            let pointToPoint = flags & IFF_POINTOPOINT != 0
            switch Int32(addr.pointee.sa_family) {
            case AF_INET where pointToPoint && Int(addr.pointee.sa_len) >= MemoryLayout<sockaddr_in>.size:
                let s_addr = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                if isCGNAT(v4: UInt32(bigEndian: s_addr)) { out.hasPointToPointCGNAT = true }
            case AF_INET6 where !pointToPoint:
                guard let mask = ifa.pointee.ifa_netmask else { continue }
                let a = in6Bytes(addr)
                guard a[0] & 0xE0 == 0x20 else { continue }
                let m = in6Bytes(mask)
                let length = m.reduce(0) { $0 + $1.nonzeroBitCount }
                guard (48...128).contains(length) else { continue }
                let prefix = Prefix(bytes: zip(a, m).map { $0 & $1 }, length: length)
                if !out.onLink.contains(prefix) { out.onLink.append(prefix) }
            default:
                continue
            }
        }
        return out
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
