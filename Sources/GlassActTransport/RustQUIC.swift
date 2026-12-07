import CryptoKit
import Darwin
import Foundation
import GlassActQUICC
import Security

// MARK: - Crypto bridge (Apple CryptoKit + Security.framework ↔ rust/quic C API)

/// Handshake-lifetime context holding the local P-256 signing key, ephemeral ECDH key,
/// and peer authorization closure. Owned by Rust via `Unmanaged.passRetained` and released
/// once via `drop_ctx` as soon as the TLS 1.3 handshake completes (or on connection free).
final class QUICCryptoContext {
    private let privateKey: SecKey?
    private var ephemeralKey: P256.KeyAgreement.PrivateKey?
    private let verifyPeer: (_ keyIDHex: String, _ commonName: String, _ alpn: String) -> Bool

    init(identity: SecIdentity?, verifyPeer: @escaping (_ keyIDHex: String, _ commonName: String, _ alpn: String) -> Bool) {
        if let identity {
            var key: SecKey?
            if SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess {
                self.privateKey = key
            } else {
                self.privateKey = nil
            }
        } else {
            self.privateKey = nil
        }
        self.verifyPeer = verifyPeer
    }

    static func certificateDER(of identity: SecIdentity?) -> Data {
        guard let identity else { return Data() }
        var cert: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert else {
            return Data()
        }
        return SecCertificateCopyData(cert) as Data
    }

    static func encodeALPNs(_ alpns: [String]) -> [UInt8] {
        var wire: [UInt8] = []
        for alpn in alpns {
            let bytes = Array(alpn.utf8)
            guard !bytes.isEmpty, bytes.count <= 255 else { continue }
            wire.append(UInt8(bytes.count))
            wire.append(contentsOf: bytes)
        }
        return wire
    }

    static func hexString(_ ptr: UnsafePointer<UInt8>, count: Int) -> String {
        let digits: [UInt8] = Array("0123456789abcdef".utf8)
        var out = [UInt8](repeating: 0, count: count * 2)
        for i in 0..<count {
            let b = ptr[i]
            out[i * 2] = digits[Int(b >> 4)]
            out[i * 2 + 1] = digits[Int(b & 0x0f)]
        }
        return String(decoding: out, as: UTF8.self)
    }

    func makeCallbacks() -> gq_callbacks_t {
        let ctx = Unmanaged.passRetained(self).toOpaque()
        return gq_callbacks_t(
            ctx: ctx,
            drop_ctx: { raw in
                guard let raw else { return }
                Unmanaged<QUICCryptoContext>.fromOpaque(raw).release()
            },
            random: { _, out, len in
                guard let out, len > 0 else { return }
                if SecRandomCopyBytes(kSecRandomDefault, len, out) != errSecSuccess {
                    arc4random_buf(out, len)
                }
            },
            ecdh_generate: { raw, pubOut in
                guard let raw, let pubOut else { return false }
                let me = Unmanaged<QUICCryptoContext>.fromOpaque(raw).takeUnretainedValue()
                let priv = P256.KeyAgreement.PrivateKey()
                me.ephemeralKey = priv
                let x963 = priv.publicKey.x963Representation
                guard x963.count == 65 else { return false }
                x963.withUnsafeBytes { src in
                    guard let base = src.baseAddress else { return }
                    memcpy(pubOut, base, 65)
                }
                return true
            },
            ecdh_agree: { raw, peerPub, secretOut in
                guard let raw, let peerPub, let secretOut else { return false }
                let me = Unmanaged<QUICCryptoContext>.fromOpaque(raw).takeUnretainedValue()
                guard let priv = me.ephemeralKey else { return false }
                me.ephemeralKey = nil
                let peerData = Data(bytes: peerPub, count: 65)
                guard let peerKey = try? P256.KeyAgreement.PublicKey(x963Representation: peerData),
                      let shared = try? priv.sharedSecretFromKeyAgreement(with: peerKey)
                else { return false }
                var ok = false
                shared.withUnsafeBytes { src in
                    guard src.count == 32, let base = src.baseAddress else { return }
                    memcpy(secretOut, base, 32)
                    ok = true
                }
                return ok
            },
            sign: { raw, msg, msgLen, sigOut, sigLen in
                guard let raw, let msg, let sigOut, let sigLen else { return false }
                let me = Unmanaged<QUICCryptoContext>.fromOpaque(raw).takeUnretainedValue()
                guard let key = me.privateKey else { return false }
                let digest = Data(SHA256.hash(data: Data(bytes: msg, count: msgLen)))
                guard let sig = SecKeyCreateSignature(key, .ecdsaSignatureDigestX962SHA256, digest as CFData, nil) as Data?,
                      sig.count <= sigLen.pointee
                else { return false }
                sig.withUnsafeBytes { src in
                    guard let base = src.baseAddress else { return }
                    memcpy(sigOut, base, sig.count)
                }
                sigLen.pointee = sig.count
                return true
            },
            verify: { _, peerPub, msg, msgLen, sig, sigLen in
                guard let peerPub, let msg, let sig else { return false }
                let peerData = Data(bytes: peerPub, count: 65)
                let sigData = Data(bytes: sig, count: sigLen)
                let msgData = Data(bytes: msg, count: msgLen)
                guard let pubKey = try? P256.Signing.PublicKey(x963Representation: peerData),
                      let ecdsaSig = try? P256.Signing.ECDSASignature(derRepresentation: sigData)
                else { return false }
                return pubKey.isValidSignature(ecdsaSig, for: msgData)
            },
            verify_peer: { raw, keyID, cn, cnLen, alpn, alpnLen in
                guard let raw, let keyID else { return false }
                let me = Unmanaged<QUICCryptoContext>.fromOpaque(raw).takeUnretainedValue()
                let hex = QUICCryptoContext.hexString(keyID, count: 32)
                let commonName: String
                if let cn, cnLen > 0 {
                    commonName = String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(cn).assumingMemoryBound(to: UInt8.self), count: cnLen), as: UTF8.self)
                } else {
                    commonName = ""
                }
                let proto: String
                if let alpn, alpnLen > 0 {
                    proto = String(decoding: UnsafeBufferPointer(start: alpn, count: alpnLen), as: UTF8.self)
                } else {
                    proto = ""
                }
                return me.verifyPeer(hex, commonName, proto)
            }
        )
    }
}

// MARK: - UDP Address & Socket

struct UDPAddress: Sendable {
    var storage: sockaddr_storage
    var length: socklen_t

    var family: sa_family_t { storage.ss_family }

    /// Host string with IPv4-mapped IPv6 (`::ffff:a.b.c.d`) normalized to IPv4 (`a.b.c.d`).
    var hostString: String {
        var copy = storage
        if Int32(copy.ss_family) == AF_INET {
            var addr = withUnsafeBytes(of: &copy) { $0.load(as: sockaddr_in.self).sin_addr }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count)) != nil else { return "" }
            return String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        if Int32(copy.ss_family) == AF_INET6 {
            var addr6 = withUnsafeBytes(of: &copy) { $0.load(as: sockaddr_in6.self).sin6_addr }
            let isV4Mapped = withUnsafeBytes(of: &addr6) { bytes -> Bool in
                bytes.count == 16
                    && bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 0 && bytes[3] == 0
                    && bytes[4] == 0 && bytes[5] == 0 && bytes[6] == 0 && bytes[7] == 0
                    && bytes[8] == 0 && bytes[9] == 0 && bytes[10] == 0xff && bytes[11] == 0xff
            }
            if isV4Mapped {
                var v4 = in_addr()
                withUnsafeBytes(of: &addr6) { src in
                    withUnsafeMutableBytes(of: &v4) { dst in
                        dst.copyBytes(from: src[12..<16])
                    }
                }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &v4, &buf, socklen_t(buf.count)) != nil else { return "" }
                return String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &addr6, &buf, socklen_t(buf.count)) != nil else { return "" }
            return String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return ""
    }

    var port: UInt16 {
        var copy = storage
        if Int32(copy.ss_family) == AF_INET {
            return UInt16(bigEndian: withUnsafeBytes(of: &copy) { $0.load(as: sockaddr_in.self).sin_port })
        }
        if Int32(copy.ss_family) == AF_INET6 {
            return UInt16(bigEndian: withUnsafeBytes(of: &copy) { $0.load(as: sockaddr_in6.self).sin6_port })
        }
        return 0
    }

    /// Updates `self` only when `raw` differs, avoiding a 128-byte copy on steady-state packets.
    @inline(__always)
    /// True if it changed.
    @discardableResult
    mutating func updateIfDifferent(from raw: UnsafePointer<sockaddr_storage>, length newLen: socklen_t) -> Bool {
        if self.length == newLen {
            let same = withUnsafePointer(to: &self.storage) { cur in
                memcmp(cur, raw, Int(newLen)) == 0
            }
            if same { return false }
        }
        self.storage = raw.pointee
        self.length = newLen
        return true
    }

    static func parseLiteral(host: String, port: UInt16) -> UDPAddress? {
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = port.bigEndian
            sin.sin_addr = v4
            var storage = sockaddr_storage()
            withUnsafeMutableBytes(of: &storage) { dst in
                withUnsafeBytes(of: &sin) { src in
                    dst.copyMemory(from: src)
                }
            }
            return UDPAddress(storage: storage, length: socklen_t(MemoryLayout<sockaddr_in>.size))
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = port.bigEndian
            sin6.sin6_addr = v6
            var storage = sockaddr_storage()
            withUnsafeMutableBytes(of: &storage) { dst in
                withUnsafeBytes(of: &sin6) { src in
                    dst.copyMemory(from: src)
                }
            }
            return UDPAddress(storage: storage, length: socklen_t(MemoryLayout<sockaddr_in6>.size))
        }
        return nil
    }

    static func resolve(
        host: String, port: UInt16, queue: DispatchQueue,
        completion: @escaping @Sendable (UDPAddress?) -> Void
    ) {
        if let literal = parseLiteral(host: host, port: port) {
            completion(literal)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_DGRAM
            hints.ai_protocol = IPPROTO_UDP
            var res: UnsafeMutablePointer<addrinfo>?
            let rc = getaddrinfo(host, "\(port)", &hints, &res)
            defer { if let res { freeaddrinfo(res) } }
            var found: UDPAddress?
            if rc == 0 {
                var cur = res
                while let info = cur {
                    let fam = info.pointee.ai_family
                    if (fam == AF_INET || fam == AF_INET6), let aiAddr = info.pointee.ai_addr {
                        var storage = sockaddr_storage()
                        let len = Int(info.pointee.ai_addrlen)
                        if len <= MemoryLayout<sockaddr_storage>.size {
                            withUnsafeMutableBytes(of: &storage) { dst in
                                _ = memcpy(dst.baseAddress!, aiAddr, len)
                            }
                            found = UDPAddress(storage: storage, length: socklen_t(len))
                            break
                        }
                    }
                    cur = info.pointee.ai_next
                }
            }
            let resolved = found
            queue.async { completion(resolved) }
        }
    }
}

/// Non-blocking POSIX UDP socket driven by a `DispatchSourceRead` on `queue`, with one
/// pre-allocated receive buffer (zero per-packet heap allocation).
final class UDPSocket: @unchecked Sendable {
    private static let rxBufferSize = 4096
    private static let maxPacketsPerDrain = 64
    /// RFC 3542's `IPV6_RECVPKTINFO` and `IPV6_PKTINFO` (Darwin's headers
    /// show them to C only under `__APPLE_USE_RFC_3542`), and room for one
    /// `in6_pktinfo` control message (`CMSG_SPACE(20)` is 32) with slack.
    private static let ipv6RecvPktInfo: Int32 = 61
    private static let ipv6PktInfo: Int32 = 46
    private static let controlBufferSize = 64

    let boundPort: UInt16
    /// The dialed peer ("192.168.1.7:4433"); "" for a listener.
    let peerDescription: String
    private let fd: Int32
    private let queue: DispatchQueue
    private let rxBuf: UnsafeMutablePointer<UInt8>
    /// A listener's control-message buffer (`recvmsg`); nil for a dialed socket.
    private let controlBuf: UnsafeMutableRawPointer?
    private var readSource: (any DispatchSourceRead)?
    private var started = false
    private var closed = false
    private let connected: Bool
    /// "Don't fragment" is set on it (`RuntimeToggle.probedPMTU1452`): a packet too big for the route
    /// fails to send (`EMSGSIZE`) instead of leaving in fragments, so a path MTU probe proves the path.
    let dontFragment: Bool
    /// Sends the kernel refused (`send`/`sendto` < 0), by kind. Nothing is
    /// retried here (QUIC's loss recovery repairs a dropped packet), but a
    /// steady count says the socket buffer or the interface queue overflowed
    /// (`ENOBUFS`, `EAGAIN`) or the route went away (other: `errno` kept).
    private(set) var sendErrors = UDPSendErrors()

    /// Connected client sockets receive packets without per-packet sockaddr copies.
    var onPacket: ((UnsafeMutablePointer<UInt8>, Int, UInt64) -> Void)?
    /// Unconnected listener sockets pass the source sockaddr by pointer (valid for the call).
    var onServerPacket: ((UnsafeMutablePointer<UInt8>, Int, UnsafePointer<sockaddr_storage>, socklen_t, UInt64) -> Void)?
    /// A listener: the index of the interface the packet `onServerPacket`
    /// is delivering arrived on (`IPV6_PKTINFO`, IPv4-mapped packets too),
    /// valid during that call; 0 when unknown. `LocalScope` reads it (§13).
    private(set) var arrivalInterface: UInt32 = 0
    /// Fires once at the end of a `drainReadable()` batch when at least one packet was read.
    var onDrainComplete: ((UInt64) -> Void)?
    /// `PacketTransport`: a socket's path never changes or fails on its own.
    var onPathChange: ((PacketPathInfo) -> Void)?
    var onFailure: ((String) -> Void)?

    private init(fd: Int32, boundPort: UInt16, connected: Bool, queue: DispatchQueue, peerDescription: String = "",
                 dontFragment: Bool = false) {
        self.fd = fd
        self.dontFragment = dontFragment
        self.boundPort = boundPort
        self.peerDescription = peerDescription
        self.connected = connected
        self.queue = queue
        self.rxBuf = .allocate(capacity: Self.rxBufferSize)
        self.controlBuf = connected
            ? nil : .allocate(byteCount: Self.controlBufferSize, alignment: MemoryLayout<UInt32>.alignment)
    }

    deinit {
        if !closed {
            if let src = readSource {
                src.cancel()
            } else {
                Darwin.close(fd)
            }
        }
        rxBuf.deallocate()
        controlBuf?.deallocate()
    }

    private static func configureCommon(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        for opt in [SO_SNDBUF, SO_RCVBUF] {
            for sz: Int32 in [4 << 20, 2 << 20, 1 << 20] {
                var val = sz
                if setsockopt(fd, SOL_SOCKET, opt, &val, socklen_t(MemoryLayout<Int32>.size)) == 0 {
                    break
                }
            }
        }
        // A/B (`RuntimeToggle.wifiVideoServiceType`, off by default): Wi-Fi's
        // WMM video access category for every packet of the session — the
        // Host's shared listener and the Viewer's dialed socket alike. Ahead
        // of best-effort traffic on the Mac's own radio (Diag 3, 2026-12-06:
        // one-way p95 38.7 → 21.1 ms under a competing TCP stream at 40
        // Mbit/s); its shorter transmit opportunities may cap a 4K stream's
        // throughput, unmeasured at 80–120 Mbit/s. Inside a VPN tunnel only
        // the inner packets carry it.
        if RuntimeToggle.wifiVideoServiceType.isOn { markVideoServiceType(fd) }
    }

    /// Puts `fd`'s packets in Wi-Fi's WMM video access category
    /// (`SO_NET_SERVICE_TYPE = NET_SERVICE_TYPE_VI`); true if the kernel took it.
    @discardableResult
    static func markVideoServiceType(_ fd: Int32) -> Bool {
        var serviceType: Int32 = NET_SERVICE_TYPE_VI
        return setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &serviceType, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    /// Sets "don't fragment" on `fd` for its family: `IPV6_DONTFRAG` on an IPv6 socket (a dual-stack
    /// listener's IPv4-mapped packets too — `IP_DONTFRAG` is refused there, EINVAL), `IP_DONTFRAG` on an
    /// IPv4 one. True if the kernel took it.
    @discardableResult
    static func setDontFragment(_ fd: Int32, family: Int32) -> Bool {
        var one: Int32 = 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        return family == AF_INET6
            ? setsockopt(fd, IPPROTO_IPV6, ipv6DontFrag, &one, size) == 0
            : setsockopt(fd, IPPROTO_IP, ipDontFrag, &one, size) == 0
    }
    /// `IPV6_DONTFRAG` and `IP_DONTFRAG` (Darwin's headers keep them from Swift).
    static let ipv6DontFrag: Int32 = 62
    static let ipDontFrag: Int32 = 28

    /// Whether "don't fragment" is set on `fd` (tests).
    static func dontFragment(of fd: Int32, family: Int32) -> Bool {
        var value: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        let rc = family == AF_INET6
            ? getsockopt(fd, IPPROTO_IPV6, ipv6DontFrag, &value, &len)
            : getsockopt(fd, IPPROTO_IP, ipDontFrag, &value, &len)
        return rc == 0 && value != 0
    }

    /// The socket's `SO_NET_SERVICE_TYPE` (`NET_SERVICE_TYPE_BE`, 0, unless set).
    static func serviceType(of fd: Int32) -> Int32 {
        var value: Int32 = -1
        var len = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &value, &len) == 0 ? value : -1
    }

    /// This socket's `SO_NET_SERVICE_TYPE` (tests, logs).
    var serviceType: Int32 { Self.serviceType(of: fd) }

    /// Dual-stack (`[::]` with `IPV6_V6ONLY = 0`) UDP listener accepting both IPv4 and IPv6.
    static func listen(port: UInt16, queue: DispatchQueue) throws -> UDPSocket {
        let fd = Darwin.socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var zero: Int32 = 0
        _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size))
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        // Each packet's arrival interface (`arrivalInterface`); without it, none is known.
        _ = setsockopt(fd, IPPROTO_IPV6, ipv6RecvPktInfo, &one, socklen_t(MemoryLayout<Int32>.size))
        configureCommon(fd)

        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = port.bigEndian
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bindRC == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        var actual = sockaddr_in6()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let nameRC = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &actualLen)
            }
        }
        guard nameRC == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        // A/B (`RuntimeToggle.probedPMTU1452`): "don't fragment", so a path MTU probe proves the path.
        let dontFragment = RuntimeToggle.probedPMTU1452.isOn && setDontFragment(fd, family: AF_INET6)
        return UDPSocket(fd: fd, boundPort: UInt16(bigEndian: actual.sin6_port), connected: false, queue: queue,
                         dontFragment: dontFragment)
    }

    /// Client UDP socket bound to an ephemeral port and associated with `address`.
    static func dial(to address: UDPAddress, queue: DispatchQueue) throws -> UDPSocket {
        let fd = Darwin.socket(Int32(address.family), SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        configureCommon(fd)
        var copy = address.storage
        let rc = withUnsafePointer(to: &copy) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, address.length)
            }
        }
        guard rc == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        let host = address.hostString
        let peer = host.contains(":") ? "[\(host)]:\(address.port)" : "\(host):\(address.port)"
        let dontFragment = RuntimeToggle.probedPMTU1452.isOn && setDontFragment(fd, family: Int32(address.family))
        return UDPSocket(fd: fd, boundPort: 0, connected: true, queue: queue, peerDescription: peer,
                         dontFragment: dontFragment)
    }

    func start() {
        guard !started, !closed else { return }
        started = true
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.drainReadable()
        }
        let closeFD = fd
        source.setCancelHandler {
            Darwin.close(closeFD)
        }
        readSource = source
        source.resume()
    }

    func cancel() {
        guard !closed else { return }
        closed = true
        onPacket = nil
        onServerPacket = nil
        onDrainComplete = nil
        onPathChange = nil
        onFailure = nil
        if let src = readSource {
            readSource = nil
            src.cancel()
        } else {
            Darwin.close(fd)
        }
    }

    func send(_ bytes: UnsafePointer<UInt8>, count: Int, toAddress destination: inout UDPAddress) {
        guard !closed, count > 0 else { return }
        let sent: Int
        if connected {
            sent = Darwin.send(fd, bytes, count, 0)
        } else {
            let len = destination.length
            sent = withUnsafePointer(to: &destination.storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.sendto(fd, bytes, count, 0, sa, len)
                }
            }
        }
        if sent < 0 { sendErrors.note(errno) }
    }

    private func drainReadable() {
        guard !closed else { return }
        let nowUS = MonotonicClock.nowUS
        var readAny = false
        if connected {
            for _ in 0..<Self.maxPacketsPerDrain {
                let n = Darwin.recv(fd, rxBuf, Self.rxBufferSize, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                readAny = true
                onPacket?(rxBuf, n, nowUS)
                if closed { return }
            }
        } else {
            var from = sockaddr_storage()
            var iov = iovec(iov_base: UnsafeMutableRawPointer(rxBuf), iov_len: Self.rxBufferSize)
            for _ in 0..<Self.maxPacketsPerDrain {
                var fromLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let n = withUnsafeMutablePointer(to: &from) { fromPtr in
                    withUnsafeMutablePointer(to: &iov) { iovPtr in
                        var msg = msghdr(
                            msg_name: UnsafeMutableRawPointer(fromPtr), msg_namelen: fromLen,
                            msg_iov: iovPtr, msg_iovlen: 1,
                            msg_control: controlBuf, msg_controllen: socklen_t(controlBuf == nil ? 0 : Self.controlBufferSize),
                            msg_flags: 0
                        )
                        let n = Darwin.recvmsg(fd, &msg, 0)
                        fromLen = msg.msg_namelen
                        arrivalInterface = n > 0 ? Self.arrivalInterface(control: controlBuf, length: Int(msg.msg_controllen)) : 0
                        return n
                    }
                }
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                readAny = true
                withUnsafePointer(to: &from) { ptr in
                    onServerPacket?(rxBuf, n, ptr, fromLen, nowUS)
                }
                if closed { return }
            }
        }
        if readAny && !closed {
            onDrainComplete?(nowUS)
        }
    }

    /// The `ipi6_ifindex` of an `IPV6_PKTINFO` control message among
    /// `length` bytes at `control` (`CMSG_FIRSTHDR`/`CMSG_NXTHDR` by hand:
    /// a 12-byte `cmsghdr`, data and headers 4-byte aligned); 0 if none.
    static func arrivalInterface(control: UnsafeMutableRawPointer?, length: Int) -> UInt32 {
        guard let control else { return 0 }
        let header = MemoryLayout<cmsghdr>.size
        let pktinfo = MemoryLayout<in6_pktinfo>.size
        let indexOffset = MemoryLayout<in6_pktinfo>.offset(of: \.ipi6_ifindex) ?? 16
        var offset = 0
        while offset + header <= length {
            let cmsg = control.loadUnaligned(fromByteOffset: offset, as: cmsghdr.self)
            let cmsgLen = Int(cmsg.cmsg_len)
            guard cmsgLen >= header, offset + cmsgLen <= length else { return 0 }
            if cmsg.cmsg_level == IPPROTO_IPV6, cmsg.cmsg_type == ipv6PktInfo, cmsgLen >= header + pktinfo {
                return control.loadUnaligned(fromByteOffset: offset + header + indexOffset, as: UInt32.self)
            }
            offset += (cmsgLen + 3) & ~3
        }
        return 0
    }
}

/// A dialed (connected) socket is the default packet path (DESIGN §6.10).
/// A listener is not one: its packets come from many peers, demuxed by
/// `QUICServer` through `onServerPacket`.
extension UDPSocket: PacketTransport {
    var maxPacket: Int { RustQUICConnection.defaultMaxPacket }
    var pathInfo: PacketPathInfo { .directUDP }

    /// A socket is bound to its queue when made: `queue` must be that one.
    func start(on queue: DispatchQueue) {
        precondition(queue === self.queue, "a UDPSocket runs on the queue it was made with")
        start()
    }

    func send(_ bytes: UnsafePointer<UInt8>, count: Int) {
        guard !closed, count > 0, connected else { return }
        if Darwin.send(fd, bytes, count, 0) < 0 { sendErrors.note(errno) }
    }
}

/// A UDP socket's refused sends (`UDPSocket.sendErrors`), cumulative.
public struct UDPSendErrors: Sendable, Equatable {
    /// `EAGAIN` / `EWOULDBLOCK`: the socket's send buffer was full.
    public var wouldBlock = 0
    /// `ENOBUFS`: the interface's output queue (or the kernel's buffers) was full.
    public var noBuffers = 0
    /// `EMSGSIZE`: too big for the route with "don't fragment" set (a validated path MTU that no longer
    /// holds: the connection goes back to its base packet size).
    public var messageTooBig = 0
    /// Anything else (no route, the interface went down, …).
    public var other = 0
    /// The latest refusal's `errno` (0: none yet).
    public var lastErrno: Int32 = 0

    public init() {}

    public var total: Int { wouldBlock + noBuffers + messageTooBig + other }

    /// Counts one refused send by its `errno`.
    public mutating func note(_ code: Int32) {
        switch code {
        case EAGAIN: wouldBlock += 1 // (EWOULDBLOCK is EAGAIN on Darwin)
        case ENOBUFS: noBuffers += 1
        case EMSGSIZE: messageTooBig += 1
        default: other += 1
        }
        lastErrno = code
    }
}

// MARK: - Rust QUIC connection wrapper

/// Serial-queue-confined wrapper around `gq_conn_t`, handling packet transmission,
/// loss/ACK/idle timers, keepalive PINGs, and stream/datagram event delivery without
/// per-packet heap allocations.
final class RustQUICConnection: @unchecked Sendable {
    static let defaultMaxPacket = 1232
    static let localCIDLength = 8

    private static let txBufferSize = 2048
    private static let streamReadBufferSize = 65_536
    private static let maxPolledStreams = 32

    let queue: DispatchQueue
    let localCID: Data
    /// First 8 bytes of `localCID` as an unaligned little-endian `UInt64` for zero-alloc
    /// short-header demux on `QUICServer`.
    let localCID64: UInt64
    /// Listener egress: where packets go. Moves only on an authenticated,
    /// confirmed packet from a new source (`receiveOnly(…from:fromLen:)`, §13);
    /// `private(set)` so nothing else can move it. Unused on a path.
    private(set) var peerAddress: UDPAddress

    /// Where a connection's packets go: a listener socket (to `peerAddress`),
    /// or a connected path (DESIGN §6.10).
    enum Egress {
        case listener(UDPSocket, UDPAddress)
        case path(any PacketTransport)
    }

    private var raw: OpaquePointer?
    private let txBuf: UnsafeMutablePointer<UInt8>
    private let streamReadBuf: UnsafeMutablePointer<UInt8>
    private let streamIDsBuf: UnsafeMutablePointer<UInt64>
    /// Listener egress (weak: the server owns its sockets).
    private weak var socket: UDPSocket?
    /// Path egress (weak: the transport or server owns the path).
    private weak var path: (any PacketTransport)?

    private var protocolTimer: (any DispatchSourceTimer)?
    private var scheduledDeadlineUS: UInt64 = .max
    private var keepAliveTimer: (any DispatchSourceTimer)?
    private var keepAliveArmed = false
    private var notifiedEstablished = false
    private var notifiedConfirmed = false
    private var notifiedClosed = false
    private var batchDirty = false
    private var endedRecvStreams: Set<UInt64> = []

    var onEstablished: (() -> Void)?
    var onConfirmed: (() -> Void)?
    var onClosed: ((_ info: gq_close_info_t, _ reason: String) -> Void)?
    var onStreamData: ((_ streamID: UInt64, _ data: Data) -> Void)?
    var onStreamFinished: ((_ streamID: UInt64, _ wasReset: Bool) -> Void)?
    var onDatagram: ((_ data: Data) -> Void)?
    /// A step of the connection (input processed, or its timer fired) is about to flush: hand
    /// the stack what it may take now (`datagramRoom`) without flushing, so it leaves in this
    /// flush and shares the pacer's release with the streams (rust/quic takes turns, a packet
    /// each). Pumped only after the flush, datagrams found every release already spent on a
    /// draining video frame. Must not call `flush()`.
    var onBeforeFlush: (() -> Void)?
    var onAfterStep: (() -> Void)?

    private init(
        raw: OpaquePointer,
        queue: DispatchQueue,
        egress: Egress
    ) {
        self.raw = raw
        switch egress {
        case let .listener(socket, address):
            self.peerAddress = address
            self.socket = socket
            self.path = nil
        case let .path(path):
            self.peerAddress = UDPAddress(storage: sockaddr_storage(), length: 0)
            self.socket = nil
            self.path = path
        }
        self.queue = queue
        self.txBuf = .allocate(capacity: Self.txBufferSize)
        self.streamReadBuf = .allocate(capacity: Self.streamReadBufferSize)
        self.streamIDsBuf = .allocate(capacity: Self.maxPolledStreams)

        var cidBytes = [UInt8](repeating: 0, count: 20)
        let cidLen = cidBytes.withUnsafeMutableBufferPointer { buf in
            gq_local_cid(raw, buf.baseAddress)
        }
        self.localCID = Data(cidBytes.prefix(cidLen))
        if cidLen >= 8 {
            self.localCID64 = cidBytes.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        } else {
            self.localCID64 = 0
        }
    }

    deinit {
        invalidate()
        txBuf.deallocate()
        streamReadBuf.deallocate()
        streamIDsBuf.deallocate()
    }

    /// `maxPacket`: the largest UDP payload either side may send (rust/quic
    /// advertises it as `max_udp_payload_size`; at least 1200): the path's.
    static func makeClient(
        alpns: [String],
        identity: SecIdentity?,
        serverName: String?,
        idleTimeoutMS: UInt64 = UInt64(QUICTransport.idleTimeoutMS),
        maxPacket: Int = defaultMaxPacket,
        path: any PacketTransport,
        queue: DispatchQueue,
        verifyPeer: @escaping (_ keyIDHex: String, _ commonName: String, _ alpn: String) -> Bool
    ) -> RustQUICConnection? {
        let alpnsWire = QUICCryptoContext.encodeALPNs(alpns)
        let certDER = QUICCryptoContext.certificateDER(of: identity)
        let sniBytes = serverName.map { Array($0.utf8) } ?? []
        let cryptoCtx = QUICCryptoContext(identity: identity, verifyPeer: verifyPeer)
        let callbacks = cryptoCtx.makeCallbacks()

        let ptr: OpaquePointer? = alpnsWire.withUnsafeBufferPointer { alpnBuf in
            certDER.withUnsafeBytes { certBuf in
                sniBytes.withUnsafeBufferPointer { sniBuf in
                    var cfg = gq_config_t(
                        alpns_wire: alpnBuf.baseAddress,
                        alpns_wire_len: alpnBuf.count,
                        cert_der: certBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        cert_der_len: certBuf.count,
                        server_name: sniBuf.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self) },
                        server_name_len: sniBuf.count,
                        require_client_auth: false,
                        max_packet: maxPacket,
                        max_idle_timeout_ms: idleTimeoutMS,
                        initial_max_data: 0,
                        initial_max_stream_data_bidi: 0,
                        initial_max_stream_data_uni: 0,
                        initial_max_streams_bidi: 0,
                        initial_max_streams_uni: 0,
                        max_datagram_frame_size: UInt64(QUICTransport.requestedDatagramFrameSize),
                        max_udp_payload_receive: QUICTransport.receiveMaxUDPPayload
                    )
                    return gq_client_new(&cfg, callbacks)
                }
            }
        }
        guard let ptr else { return nil }
        let conn = RustQUICConnection(raw: ptr, queue: queue, egress: .path(path))
        if RuntimeToggle.thinLinkPacerBurst.isOn { conn.useThinLinkPacerBurst() }
        return conn
    }

    /// `presenting`: tests only — a certificate sent in place of `identity`'s,
    /// the handshake still signed with `identity`'s key (an impostor replaying
    /// another key's public certificate). Nil sends `identity`'s.
    static func makeServer(
        alpns: [String],
        identity: SecIdentity,
        requireClientAuth: Bool,
        idleTimeoutMS: UInt64 = UInt64(QUICTransport.idleTimeoutMS),
        maxPacket: Int = defaultMaxPacket,
        egress: Egress,
        queue: DispatchQueue,
        presenting certificate: Data? = nil,
        verifyPeer: @escaping (_ keyIDHex: String, _ commonName: String, _ alpn: String) -> Bool
    ) -> RustQUICConnection? {
        let alpnsWire = QUICCryptoContext.encodeALPNs(alpns)
        let certDER = certificate ?? QUICCryptoContext.certificateDER(of: identity)
        guard !certDER.isEmpty else { return nil }
        let cryptoCtx = QUICCryptoContext(identity: identity, verifyPeer: verifyPeer)
        let callbacks = cryptoCtx.makeCallbacks()

        let ptr: OpaquePointer? = alpnsWire.withUnsafeBufferPointer { alpnBuf in
            certDER.withUnsafeBytes { certBuf in
                var cfg = gq_config_t(
                    alpns_wire: alpnBuf.baseAddress,
                    alpns_wire_len: alpnBuf.count,
                    cert_der: certBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    cert_der_len: certBuf.count,
                    server_name: nil,
                    server_name_len: 0,
                    require_client_auth: requireClientAuth,
                    max_packet: maxPacket,
                    max_idle_timeout_ms: idleTimeoutMS,
                    initial_max_data: 0,
                    initial_max_stream_data_bidi: 0,
                    initial_max_stream_data_uni: 0,
                    initial_max_streams_bidi: 0,
                    initial_max_streams_uni: 0,
                    max_datagram_frame_size: UInt64(QUICTransport.requestedDatagramFrameSize),
                    max_udp_payload_receive: QUICTransport.receiveMaxUDPPayload
                )
                return gq_server_new(&cfg, callbacks)
            }
        }
        guard let ptr else { return nil }
        let conn = RustQUICConnection(raw: ptr, queue: queue, egress: egress)
        if RuntimeToggle.wifiTightPacerBurst.isOn { conn.useTightPacerBurst() }
        if RuntimeToggle.thinLinkPacerBurst.isOn { conn.useThinLinkPacerBurst() }
        return conn
    }

    static func peekDCID(_ pkt: UnsafePointer<UInt8>, count: Int) -> (dcid: Data, isInitial: Bool)? {
        var cidBuf = [UInt8](repeating: 0, count: 20)
        var cidLen = 0
        var isInitial = false
        let ok = cidBuf.withUnsafeMutableBufferPointer { buf in
            gq_peek_dcid(pkt, count, Self.localCIDLength, buf.baseAddress, &cidLen, &isInitial)
        }
        guard ok else { return nil }
        return (Data(cidBuf.prefix(cidLen)), isInitial)
    }

    // MARK: - State inspection

    var isEstablished: Bool {
        guard let raw else { return false }
        return gq_is_established(raw)
    }

    var isConfirmed: Bool {
        guard let raw else { return false }
        return gq_is_confirmed(raw)
    }

    var isClosed: Bool {
        guard let raw else { return true }
        return gq_is_closed(raw)
    }

    var negotiatedALPN: String? {
        guard let raw else { return nil }
        var buf = [UInt8](repeating: 0, count: 64)
        let n = buf.withUnsafeMutableBufferPointer { ptr in
            gq_negotiated_alpn(raw, ptr.baseAddress, ptr.count)
        }
        guard n > 0 else { return nil }
        return String(decoding: buf.prefix(min(n, buf.count)), as: UTF8.self)
    }

    var peerCertificate: QUICTransport.PeerCertificate? {
        guard let raw else { return nil }
        var keyID = [UInt8](repeating: 0, count: 32)
        var cn = [CChar](repeating: 0, count: 256)
        var cnLen = 0
        let ok = keyID.withUnsafeMutableBufferPointer { keyBuf in
            cn.withUnsafeMutableBufferPointer { cnBuf in
                gq_peer_cert(raw, keyBuf.baseAddress, cnBuf.baseAddress, cnBuf.count, &cnLen)
            }
        }
        guard ok else { return nil }
        let fp = keyID.withUnsafeBufferPointer { QUICCryptoContext.hexString($0.baseAddress!, count: 32) }
        let nameLen = min(cnLen, cn.count - 1)
        let commonName = String(decoding: cn.prefix(nameLen).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return QUICTransport.PeerCertificate(fingerprint: fp, commonName: commonName)
    }

    var maxDatagramPayload: Int {
        guard let raw else { return 0 }
        return gq_max_datagram_payload(raw)
    }

    var datagramRoom: UInt64 {
        guard let raw else { return 0 }
        return gq_datagram_room(raw)
    }

    var rtt: (smoothedUS: UInt64, minUS: UInt64)? {
        guard let raw else { return nil }
        var smoothed: UInt64 = 0
        var minRTT: UInt64 = 0
        guard gq_rtt(raw, &smoothed, &minRTT) else { return nil }
        return (smoothed, minRTT)
    }

    var latestRTTUS: UInt64? {
        guard let raw else { return nil }
        let v = gq_latest_rtt_us(raw)
        return v > 0 ? v : nil
    }

    /// The packet size a path MTU probe tries (`RuntimeToggle.probedPMTU1452`): a 1500-byte link's,
    /// for IPv6 and IPv4 alike.
    static let probedMaxPacket = 1452
    private var mtuProbeStarted = false

    /// The UDP socket this connection sends on, if it's one (a listener's, or a dialed socket).
    private var egressSocket: UDPSocket? { socket ?? (path as? UDPSocket) }

    /// Once the handshake is confirmed, one 1452-byte probe (`gq_probe_mtu`) on a UDP socket with
    /// "don't fragment" set — never on another kind of path (AWDL, a relay) or without the flag, where
    /// a fragmented probe would prove nothing. On its ACK packets go out at 1452.
    ///
    /// A route that later stops carrying 1452 with no NAT rebinding or `EMSGSIZE` to say so (a black
    /// hole, RFC 8899 §4.3) is found by rust/quic itself: full-size packets lost while base-size ones
    /// are acknowledged → back to 1232, and 1452 probed again 30 s later (DESIGN, "Path MTU probe").
    private func probeMTUIfEligible() {
        guard let raw, !mtuProbeStarted, egressSocket?.dontFragment == true,
              RuntimeToggle.probedPMTU1452.isOn else { return }
        mtuProbeStarted = gq_probe_mtu(raw, Self.probedMaxPacket)
    }

    /// A send of this connection's too big for the route (`EMSGSIZE`, with "don't fragment" set): the
    /// validated size no longer holds (the route changed), so back to the base size; QUIC recovers what
    /// was refused. Only refusals during this connection's own flush count (`tooBigBefore`, the socket's
    /// count as the flush began): a Host's listener is shared, and its count runs across every
    /// connection it has served, a previous session's or another peer's refusals included.
    private func noteTooBigSends(_ raw: OpaquePointer, sock: UDPSocket?, tooBigBefore: Int) {
        guard let sock, sock.dontFragment, sock.sendErrors.messageTooBig != tooBigBefore else { return }
        gq_reset_mtu(raw)
    }

    /// Sends the egress socket refused (a listener's, or a dialed socket's
    /// path); nil on another kind of path (AWDL, a relay), which keeps no count.
    var socketSendErrors: UDPSendErrors? {
        if let socket { return socket.sendErrors }
        return (path as? UDPSocket)?.sendErrors
    }

    /// The stack's pacer and congestion state (`gq_path_stats`), for telemetry.
    var pathStats: gq_path_stats_t? {
        guard let raw else { return nil }
        var s = gq_path_stats_t()
        return gq_path_stats(raw, &s) ? s : nil
    }

    /// The stack paces 1-RTT packets by default; false sends as the window allows (A/B only).
    func setPacing(_ enabled: Bool) {
        guard let raw else { return }
        gq_set_pacing(raw, enabled)
    }

    /// A ceiling on the stack's pacing rate (bytes/s; 0: none, at least 16 KB/s).
    func setMaxPacingRate(bytesPerSecond: UInt64) {
        guard let raw else { return }
        gq_set_max_pacing_rate(raw, bytesPerSecond)
    }

    /// The Host's burst ceiling (A/B `RuntimeToggle.wifiTightPacerBurst`, Wave 7.1).
    static let tightPaceBurstBytes: UInt64 = 16 * 1024
    /// Live 4K, Studio → Air on 6 GHz (Build 7): at 8.6–10.1 MB/s the pacer's 4 ms bursts were
    /// 33–39 KB and the path queued (srtt 113–139 ms); Probe B's paced sender passed 16 KB bursts
    /// at 100 Mbit/s with no loss where 48 KB ones lost 18.7 %. With this on, the stack bursts at
    /// most 16 KB once its controller leaves startup (its rate untouched), and `updateTimer` keeps
    /// the ~1 ms half-burst wakes that takes from coalescing back into one large burst.
    private(set) var tightPacerBurst = false

    func useTightPacerBurst() {
        guard let raw else { return }
        tightPacerBurst = true
        gq_set_max_pace_burst(raw, Self.tightPaceBurstBytes)
    }

    /// The thin-link burst (A/B `RuntimeToggle.thinLinkPacerBurst`, Wave 10A), either side: past
    /// startup, a path the controller paces under 11 Mbit/s bursts under 16 KB, down to 6 ms of its
    /// rate (at least 2 packets) at 8 Mbit/s and under; faster paths, the rate and the tight burst's
    /// ceiling are as before. `updateTimer` needs nothing new: a late wake sends at most the
    /// (smaller) burst, the bucket's capacity.
    private(set) var thinLinkPacerBurst = false

    func useThinLinkPacerBurst() {
        guard let raw else { return }
        thinLinkPacerBurst = true
        gq_set_thin_link_pace_burst(raw, true)
    }

    // MARK: - Stream & datagram operations

    func openStream(bidi: Bool, controlPriority: Bool) -> UInt64? {
        guard let raw else { return nil }
        var id: UInt64 = 0
        guard gq_open_stream(raw, bidi, controlPriority, &id) else { return nil }
        return id
    }

    func setStreamPriority(_ streamID: UInt64, controlPriority: Bool) {
        guard let raw else { return }
        gq_set_stream_priority(raw, streamID, controlPriority)
    }

    /// The stack's send priorities (`GQ_PRIORITY_*`): control first, then
    /// real-time (one packet of pacer borrow, half of control's window
    /// reserve left free), then normal streams taking turns with datagrams.
    enum StreamPriority: UInt8 { case control = 0, realTime = 1, normal = 2 }

    func openStream(bidi: Bool, priority: StreamPriority) -> UInt64? {
        guard let raw else { return nil }
        var id: UInt64 = 0
        guard gq_open_stream_ex(raw, bidi, priority.rawValue, &id) else { return nil }
        return id
    }

    func writeStream(_ streamID: UInt64, data: Data) {
        guard let raw, !data.isEmpty else { return }
        data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            gq_stream_write(raw, streamID, base, buf.count)
        }
    }

    func finishStream(_ streamID: UInt64) {
        guard let raw else { return }
        gq_stream_finish(raw, streamID)
    }

    func resetStream(_ streamID: UInt64, error: UInt64 = 0) {
        guard let raw else { return }
        gq_stream_reset(raw, streamID, error)
    }

    func streamUnacked(_ streamID: UInt64) -> UInt64 {
        guard let raw else { return 0 }
        return gq_stream_unacked(raw, streamID)
    }

    func streamUnsent(_ streamID: UInt64) -> UInt64 {
        guard let raw else { return 0 }
        return gq_stream_unsent(raw, streamID)
    }

    @discardableResult
    func sendDatagram(_ data: Data, nowUS: UInt64 = MonotonicClock.nowUS) -> Bool {
        guard let raw else { return false }
        return data.withUnsafeBytes { buf in
            let base = buf.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return gq_send_datagram(raw, nowUS, base, buf.count)
        }
    }

    func setDatagramMaxWaitUS(_ us: UInt64) {
        guard let raw else { return }
        gq_set_dg_max_wait_us(raw, us)
    }

    // MARK: - Packet I/O & timers

    @discardableResult
    func receive(_ bytes: UnsafeMutablePointer<UInt8>, count: Int, nowUS: UInt64 = MonotonicClock.nowUS) -> Bool {
        guard let raw else { return false }
        let accepted = gq_recv(raw, nowUS, bytes, count)
        if accepted {
            stepAfterInput(nowUS: nowUS)
        }
        return accepted
    }

    /// Feeds one incoming packet without flushing or delivering app callbacks until
    /// `finishReceiveBatch(nowUS:)` runs at the end of `UDPSocket.drainReadable()`.
    /// During the handshake (or on close), steps immediately so server classification
    /// and state transitions observe the packet right away.
    @discardableResult
    func receiveOnly(_ bytes: UnsafeMutablePointer<UInt8>, count: Int, nowUS: UInt64) -> Bool {
        guard let raw else { return false }
        let accepted = gq_recv(raw, nowUS, bytes, count)
        if accepted { stepOrBatch(raw, nowUS: nowUS) }
        return accepted
    }

    /// Listener ingress (§13): whether a packet from a new source address
    /// moves `peerAddress` there. Only when rust/quic authenticated it
    /// (`accepted`: AEAD opened a packet number it hadn't seen, nor forgot —
    /// numbers below the ACK ranges it keeps count as seen), it carried the
    /// highest packet number so far and wasn't a probe (`highest`, RFC 9000
    /// §9.3: a reordered or replayed old packet never moves the address
    /// back), AND the handshake is confirmed: Initial keys derive from the
    /// client's DCID, so before confirmation anyone who saw it can forge one.
    @inline(__always)
    static func adoptsSource(accepted: Bool, highest: Bool, confirmed: Bool) -> Bool {
        accepted && highest && confirmed
    }

    /// Listener ingress: `receiveOnly`, following the peer to `from` only as
    /// `adoptsSource` allows (NAT rebinding), before anything is flushed. A
    /// spoofed, forged, reordered or replayed packet from another address
    /// never redirects the session; until confirmation the address stays the
    /// first Initial's.
    @discardableResult
    func receiveOnly(_ bytes: UnsafeMutablePointer<UInt8>, count: Int, nowUS: UInt64,
                     from: UnsafePointer<sockaddr_storage>, fromLen: socklen_t) -> Bool {
        guard let raw else { return false }
        let result = gq_recv_ex(raw, nowUS, bytes, count)
        let accepted = result & GQ_RECV_ACCEPTED != 0
        if Self.adoptsSource(accepted: accepted, highest: result & GQ_RECV_MAY_MIGRATE != 0,
                             confirmed: accepted && gq_is_confirmed(raw)),
           peerAddress.updateIfDifferent(from: from, length: fromLen) {
            // A new path (NAT rebinding): its MTU is unproven.
            gq_reset_mtu(raw)
            mtuProbeStarted = false
            probeMTUIfEligible()
        }
        if accepted { stepOrBatch(raw, nowUS: nowUS) }
        return accepted
    }

    @inline(__always)
    private func stepOrBatch(_ raw: OpaquePointer, nowUS: UInt64) {
        if !notifiedEstablished || !notifiedConfirmed || gq_is_closed(raw) {
            batchDirty = false
            stepAfterInput(nowUS: nowUS)
        } else {
            batchDirty = true
        }
    }

    func finishReceiveBatch(nowUS: UInt64) {
        guard batchDirty, raw != nil else { return }
        batchDirty = false
        stepAfterInput(nowUS: nowUS)
    }

    func flush(nowUS: UInt64 = MonotonicClock.nowUS) {
        guard let raw else { return }
        let egress = egressSocket
        let tooBigBefore = egress?.sendErrors.messageTooBig ?? 0
        if let path {
            while true {
                let n = gq_poll_transmit(raw, nowUS, txBuf, Self.txBufferSize)
                if n == 0 { break }
                path.send(txBuf, count: n)
            }
        } else if let sock = socket {
            while true {
                let n = gq_poll_transmit(raw, nowUS, txBuf, Self.txBufferSize)
                if n == 0 { break }
                sock.send(txBuf, count: n, toAddress: &peerAddress)
            }
        }
        noteTooBigSends(raw, sock: egress, tooBigBefore: tooBigBefore)
        updateTimer(nowUS: nowUS)
    }

    func closeAndFlush(app: Bool = true, error: UInt64 = 0, reason: String = "") {
        guard let raw else { return }
        let bytes = Array(reason.utf8)
        bytes.withUnsafeBufferPointer { buf in
            gq_close(raw, app, error, buf.baseAddress, buf.count)
        }
        flush()
    }

    func enableKeepAlive(intervalSeconds: Int = QUICTransport.keepAliveS) {
        guard !keepAliveArmed, raw != nil else { return }
        keepAliveArmed = true
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(intervalSeconds),
                       repeating: .seconds(intervalSeconds),
                       leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self, let raw = self.raw, !gq_is_closed(raw) else { return }
            gq_send_ping(raw)
            self.flush()
        }
        keepAliveTimer = timer
        timer.resume()
    }

    /// Re-delivers any already-buffered stream data/FINs (useful when ownership transfers
    /// from `QUICServer` classification to `SignInExchange` or `QUICTransport`).
    func drainPendingAppEvents() {
        guard raw != nil else { return }
        drainStreamsAndDatagrams()
    }

    func invalidate() {
        protocolTimer?.cancel()
        protocolTimer = nil
        scheduledDeadlineUS = .max
        keepAliveTimer?.cancel()
        keepAliveTimer = nil
        keepAliveArmed = false
        batchDirty = false
        socket = nil
        path = nil
        onEstablished = nil
        onConfirmed = nil
        onClosed = nil
        onStreamData = nil
        onStreamFinished = nil
        onDatagram = nil
        onBeforeFlush = nil
        onAfterStep = nil
        if let raw {
            self.raw = nil
            gq_conn_free(raw)
        }
    }

    private func stepAfterInput(nowUS: UInt64) {
        guard let raw else { return }
        if !notifiedEstablished && gq_is_established(raw) {
            notifiedEstablished = true
            onEstablished?()
        }
        guard self.raw != nil else { return }
        if !notifiedConfirmed && gq_is_confirmed(raw) {
            notifiedConfirmed = true
            onConfirmed?()
            probeMTUIfEligible()
        }
        guard self.raw != nil else { return }
        drainStreamsAndDatagrams()
        guard self.raw != nil else { return }
        onBeforeFlush?()
        guard self.raw != nil else { return }
        flush(nowUS: nowUS)
        guard self.raw != nil else { return }
        onAfterStep?()
        guard self.raw != nil else { return }
        checkClosed()
    }

    private func drainStreamsAndDatagrams() {
        guard let raw else { return }
        if onStreamData != nil || onStreamFinished != nil {
            let nStreams = gq_poll_streams(raw, streamIDsBuf, Self.maxPolledStreams)
            for i in 0..<nStreams {
                guard self.raw != nil else { return }
                let id = streamIDsBuf[i]
                if let onData = onStreamData {
                    while true {
                        let n = gq_stream_read(raw, id, streamReadBuf, Self.streamReadBufferSize)
                        if n == 0 { break }
                        onData(id, Data(bytes: streamReadBuf, count: n))
                        if self.raw == nil { return }
                    }
                }
                if !endedRecvStreams.contains(id) {
                    let reset = gq_stream_was_reset(raw, id)
                    let fin = gq_stream_finished(raw, id)
                    if reset || fin {
                        endedRecvStreams.insert(id)
                        onStreamFinished?(id, reset)
                        if self.raw == nil { return }
                    }
                }
            }
        }
        if let onDg = onDatagram {
            while self.raw != nil {
                let n = gq_recv_datagram(raw, txBuf, Self.txBufferSize)
                if n < 0 { break }
                onDg(Data(bytes: txBuf, count: Int(n)))
            }
        }
    }

    private func checkClosed() {
        guard let raw, !notifiedClosed, gq_is_closed(raw) else { return }
        notifiedClosed = true
        var reasonBuf = [CChar](repeating: 0, count: 256)
        var reasonLen = 0
        let info = reasonBuf.withUnsafeMutableBufferPointer { buf in
            gq_close_info(raw, buf.baseAddress, buf.count, &reasonLen)
        }
        let n = min(reasonLen, reasonBuf.count - 1)
        let reason = String(decoding: reasonBuf.prefix(n).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        onClosed?(info, reason)
    }

    private func updateTimer(nowUS: UInt64) {
        guard let raw else { return }
        let deadline = gq_timeout(raw)
        if deadline == UInt64.max {
            if scheduledDeadlineUS != .max {
                scheduledDeadlineUS = .max
                protocolTimer?.schedule(deadline: .distantFuture)
            }
            return
        }
        let deltaUS = deadline > nowUS ? deadline - nowUS : 0
        let slack = Self.timerSlack(deltaUS: deltaUS, tightBurst: tightPacerBurst)
        // Coalesce small forward deadline slides (PTO/idle moving slightly later on every
        // ACK/send during a burst) so we don't pay a kernel kevent syscall per packet.
        // Earlier deadlines always schedule immediately so ACK/loss timers never slip.
        if scheduledDeadlineUS != .max && deadline >= scheduledDeadlineUS
            && deadline &- scheduledDeadlineUS <= slack.slideUS {
            return
        }
        let timer: any DispatchSourceTimer
        if let existing = protocolTimer {
            timer = existing
        } else {
            timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in
                self?.onTimerFired()
            }
            timer.schedule(deadline: .distantFuture)
            timer.resume()
            protocolTimer = timer
        }
        scheduledDeadlineUS = deadline
        let clampedUS = Int(min(deltaUS, 60_000_000))
        timer.schedule(deadline: .now() + .microseconds(clampedUS), leeway: .microseconds(slack.leewayUS))
    }

    /// For a deadline `deltaUS` out: how far a later deadline may slide before the timer is set
    /// again, and the timer's leeway. A pacing wake a few ms out under the tight burst
    /// (`tightPacerBurst`) gets 200 µs and ≤ 250 µs: slid or leeway'd by a ms, two half-burst steps
    /// would merge into one burst again.
    static func timerSlack(deltaUS: UInt64, tightBurst: Bool) -> (slideUS: UInt64, leewayUS: Int) {
        let clampedUS = Int(min(deltaUS, 60_000_000))
        if tightBurst && deltaUS < 4_000 {
            return (200, min(max(clampedUS / 8, 100), 250))
        }
        return (2_000, min(max(clampedUS / 4, 100), 1_000))
    }

    private func onTimerFired() {
        guard let raw else { return }
        scheduledDeadlineUS = .max
        let now = MonotonicClock.nowUS
        gq_on_timeout(raw, now)
        onBeforeFlush?()
        guard self.raw != nil else { return }
        flush(nowUS: now)
        guard self.raw != nil else { return }
        onAfterStep?()
        guard self.raw != nil else { return }
        checkClosed()
    }
}
