import CryptoKit
public import Foundation
public import Security
import GlassActSync

/// TLS identities for both ends. Each side has a self-signed certificate;
/// the peer is authenticated by its key ID, the SHA-256 of the leaf's
/// public key (SPKI), not of the certificate:
///
///   - the viewer pins the host's fingerprint (typed in / passed by flag);
///   - the host admits only viewer fingerprints its user approved
///     (`AuthorizedViewers`) — mutual TLS on both tunnels, so an unapproved
///     viewer never receives a pixel or injects an event.
///
/// Identities (P-256, self-signed) are generated in-process on first use —
/// CryptoKit key, hand-encoded certificate and PKCS#12 (SelfSignedIdentity)
/// — and kept in `~/Library/Application Support/Glass Act` (directory 0700, PKCS#12 file 0600). They are
/// imported memory-only: nothing touches a keychain, so rebuilds never
/// prompt. (Issue #2 tracks keeping them in the Keychain instead.)
public enum QUICIdentity {
    /// The PKCS#12 container needs *a* passphrase; the file's secrecy comes
    /// from its permissions (0600 in a 0700 directory), not from this.
    public static let containerPassphrase = "glassact"

    public static func load(p12URL: URL, passphrase: String = containerPassphrase) throws -> SecIdentity {
        try importPKCS12(Data(contentsOf: p12URL), passphrase: passphrase)
    }

    static func importPKCS12(_ data: Data, passphrase: String = containerPassphrase) throws -> SecIdentity {
        // Memory-only import is macOS 15+; without it SecPKCS12Import adds
        // the key to the login keychain, which this file identity exists to
        // avoid (no prompts, nothing left behind).
        guard #available(macOS 15, iOS 18, *) else { throw QUICError.fileIdentityNeedsMacOS15 }
        let options: [String: Any] = [
            kSecImportExportPassphrase as String: passphrase,
            kSecImportToMemoryOnly as String: true,
        ]
        var items: CFArray?
        guard SecPKCS12Import(data as CFData, options as CFDictionary, &items) == errSecSuccess,
              let array = items as? [[String: Any]], let first = array.first,
              let identity = first[kSecImportItemIdentity as String]
        else { throw QUICError.identityImportFailed }
        return identity as! SecIdentity // CF type: the cast cannot fail
    }

    /// Loads `<directory>/<name>.p12`, generating it first if missing, and
    /// (re)asserts owner-only permissions.
    ///
    /// A file that can be read but not imported (sealed with another
    /// passphrase, or corrupt) is replaced with a fresh identity rather than
    /// failing: an app that can't load its key can't do anything, and the old
    /// key is unusable either way. Peers then see a new key — the host's
    /// viewers get the changed-key refusal, and a viewer or agent is approved
    /// again like a new one.
    public static func loadOrCreate(directory: URL, name: String, commonName: String) throws -> SecIdentity {
        // Before anything is written: below macOS 15 the import can't succeed,
        // and the unreadable-file path below would replace a good key.
        guard #available(macOS 15, iOS 18, *) else { throw QUICError.fileIdentityNeedsMacOS15 }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let p12 = directory.appendingPathComponent("\(name).p12")
        if !fm.fileExists(atPath: p12.path) {
            try writeFresh(to: p12, name: name, commonName: commonName, replacing: false)
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p12.path)
        let data = try Data(contentsOf: p12) // an I/O error is not a bad key: throw
        if let identity = try? importPKCS12(data) { return identity }
        try writeFresh(to: p12, name: name, commonName: commonName, replacing: true)
        return try load(p12URL: p12)
    }

    /// A new identity at `p12`: staged 0600 from the first byte, then renamed
    /// into place (atomically replacing an unusable one when `replacing`).
    private static func writeFresh(to p12: URL, name: String, commonName: String, replacing: Bool) throws {
        let fm = FileManager.default
        let pkcs12 = try SelfSignedIdentity.makePKCS12(commonName: commonName,
                                                       passphrase: containerPassphrase)
        let staged = p12.deletingLastPathComponent().appendingPathComponent(".\(name)-\(UUID().uuidString).p12")
        guard fm.createFile(atPath: staged.path, contents: pkcs12,
                            attributes: [.posixPermissions: 0o600]) else {
            throw QUICError.identityImportFailed
        }
        do {
            if replacing {
                guard rename(staged.path, p12.path) == 0 else {
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: p12.path])
                }
            } else {
                try fm.moveItem(at: staged, to: p12)
            }
        } catch {
            try? fm.removeItem(at: staged)
            throw error
        }
    }

    public static func fingerprint(of identity: SecIdentity) throws -> String {
        var cert: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert else {
            throw QUICError.identityImportFailed
        }
        return fingerprint(of: cert)
    }

    /// A device's key ID: SHA-256 of its public key's SubjectPublicKeyInfo
    /// DER (the "SPKI pin"), lowercase hex. Keyed by the public key, not the
    /// certificate, so a device keeps its identity when its certificate is
    /// re-issued, and a key can be approved before its certificate is ever
    /// seen. Every Glass Act key is P-256; anything else hashes its whole
    /// certificate, which matches nothing we approve.
    public static func fingerprint(of certificate: SecCertificate) -> String {
        guard let key = SecCertificateCopyKey(certificate),
              let point = SecKeyCopyExternalRepresentation(key, nil) as Data?,
              point.count == 65, point.first == 0x04
        else {
            return hex(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
        }
        return hex(SHA256.hash(data: p256SPKIPrefix + point))
    }

    /// SHA-256 SPKI pin of a raw P-256 public key (X9.63, 65 bytes).
    public static func fingerprint(p256PublicKey point: Data) -> String {
        hex(SHA256.hash(data: p256SPKIPrefix + point))
    }

    /// DER of SubjectPublicKeyInfo for a P-256 key, up to the 65-byte point:
    /// SEQUENCE { SEQUENCE { id-ecPublicKey, prime256v1 }, BIT STRING (0 unused) }.
    static let p256SPKIPrefix = Data([
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
        0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
    ])

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Fingerprint of the leaf certificate a TLS peer presented, if any.
    static func leafFingerprint(of trust: sec_trust_t) -> String? {
        leafPeer(of: trust)?.fingerprint
    }

    /// The presented leaf certificate: its fingerprint and common name.
    static func leafPeer(of trust: sec_trust_t) -> QUICTransport.PeerCertificate? {
        let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
        guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
              let leaf = chain.first else { return nil }
        var cn: CFString?
        SecCertificateCopyCommonName(leaf, &cn)
        return .init(fingerprint: fingerprint(of: leaf), commonName: (cn as String?) ?? "")
    }

    /// A key ID as stored and compared: 64 lowercase hex digits. Accepts the
    /// hex form (colons and case ignored) or a short key string
    /// (`keyString`); anything else comes back unchanged, lowercased, and
    /// fails the callers' 64-hex check.
    public static func normalize(_ fingerprint: String) -> String {
        let trimmed = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        if let bytes = KeyString.decode(trimmed) { return bytes.map { String(format: "%02x", $0) }.joined() }
        return trimmed.lowercased().replacingOccurrences(of: ":", with: "")
    }

    /// The short, checksummed form of a key ID for people to copy, paste and
    /// compare: Bech32 with the prefix `ga` ("ga1" then 58 characters). A
    /// typo fails the checksum instead of silently naming another key.
    /// Returns the input unchanged if it isn't a key ID.
    public static func keyString(_ fingerprint: String) -> String {
        let hex = normalize(fingerprint)
        guard hex.count == 64, let bytes = hexBytesStrict(hex) else { return fingerprint }
        return KeyString.encode(bytes)
    }

    /// The start and end of the key string, "ga1qz8fw3k5… …0d2yhqw4": enough
    /// to tell keys apart at a glance.
    public static func abbreviatedKeyString(_ fingerprint: String) -> String {
        let key = keyString(fingerprint)
        guard key.count > 24 else { return key }
        return key.prefix(11) + "… …" + key.suffix(8)
    }

    static func hexBytesStrict(_ hex: String) -> [UInt8]? {
        var out: [UInt8] = []
        var it = hex.makeIterator()
        while let hi = it.next() {
            guard let lo = it.next(), let byte = UInt8(String([hi, lo]), radix: 16) else { return nil }
            out.append(byte)
        }
        return out
    }
}

/// File names in the data directory. Key IDs changed from certificate to
/// public-key hashes, so the lists moved to new names: an old entry can
/// never match, and an old known host would read as a changed key.
public enum IdentityFiles {
    public static let approvedViewers = "approved_viewers"
    public static let knownHosts = "known_host_keys"
}

/// The host's allowlist of viewer key IDs (`QUICIdentity.fingerprint`), persisted one per
/// line (file 0600): `<fingerprint>` then optional space-separated fields —
/// `view` (approved to watch only; offered for agents), `kind=agent|viewer`,
/// `label=…` (an agent's name), `device=…` (the computer it said it runs
/// on), `name=…` (what the host's user called it), `addr=…` (where it last
/// connected from), `approved=…` / `seen=…` (Unix seconds). Values are
/// percent-encoded; unknown fields are ignored, and a bare fingerprint means
/// full control. Thread-safe: the TLS verify block consults it on the
/// listener queue while the app edits it on main.
///
/// Another process may edit the file too (darko-display's command line).
/// Every change is a read-modify-write under the file's `FileStoreLock`: it
/// applies to the list on disk now, not to this instance's copy, so an edit
/// made elsewhere is never written over; the file is replaced whole (0600,
/// atomic rename), and memory takes the new list only once the file has it.
/// `reloadFromDisk` takes another process's edit without making one.
public final class AuthorizedViewers: Sendable {
    public struct Entry: Sendable, Equatable {
        public enum Kind: String, Sendable { case viewer, agent, unknown }
        public var fingerprint: String
        public var viewOnly = false
        public var kind = Kind.unknown
        public var label = ""
        /// The computer it runs on, as it reported (VIEWER_INFO).
        public var device = ""
        /// What the host's user named it; wins over everything else.
        public var name = ""
        public var address = ""
        public var approvedAt: Date?
        public var lastSeenAt: Date?

        public init(fingerprint: String) { self.fingerprint = fingerprint }

        var line: String {
            var fields = [fingerprint]
            if viewOnly { fields.append("view") }
            if kind != .unknown { fields.append("kind=\(kind.rawValue)") }
            if !label.isEmpty { fields.append("label=\(Self.encode(label))") }
            if !device.isEmpty { fields.append("device=\(Self.encode(device))") }
            if !name.isEmpty { fields.append("name=\(Self.encode(name))") }
            if !address.isEmpty { fields.append("addr=\(Self.encode(address))") }
            if let approvedAt { fields.append("approved=\(Int(approvedAt.timeIntervalSince1970))") }
            if let lastSeenAt { fields.append("seen=\(Int(lastSeenAt.timeIntervalSince1970))") }
            return fields.joined(separator: " ")
        }

        init?(line: Substring) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard let first = fields.first else { return nil }
            let fp = QUICIdentity.normalize(String(first))
            guard fp.count == 64, fp.allSatisfy(\.isHexDigit) else { return nil }
            fingerprint = fp
            for field in fields.dropFirst() {
                if field == "view" { viewOnly = true; continue }
                guard let eq = field.firstIndex(of: "=") else { continue }
                let key = field[..<eq], value = String(field[field.index(after: eq)...])
                switch key {
                case "kind": kind = Kind(rawValue: value) ?? .unknown
                case "label": label = Self.decode(value)
                case "device": device = Self.decode(value)
                case "name": name = Self.decode(value)
                case "addr": address = Self.decode(value)
                case "approved": approvedAt = Double(value).map { Date(timeIntervalSince1970: $0) }
                case "seen": lastSeenAt = Double(value).map { Date(timeIntervalSince1970: $0) }
                default: break
                }
            }
        }

        private static let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~:"))
        static func encode(_ s: String) -> String {
            String(s.prefix(64)).addingPercentEncoding(withAllowedCharacters: safe) ?? ""
        }
        static func decode(_ s: String) -> String { s.removingPercentEncoding ?? s }
    }

    private let url: URL
    private let lock: FileStoreLock
    private let entries: Mutex<[String: Entry]>

    public init(url: URL) {
        self.url = url
        lock = FileStoreLock(store: url)
        entries = Mutex((try? Data(contentsOf: url)).map(Self.parse) ?? [:])
    }

    static func parse(_ data: Data) -> [String: Entry] {
        var loaded: [String: Entry] = [:]
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            if let entry = Entry(line: line) { loaded[entry.fingerprint] = entry }
        }
        return loaded
    }

    /// Takes the file as it is now (another process may have edited it), under its lock: the keys it added and
    /// removed against this instance's copy. No file is an empty list; a file that's there but can't be read
    /// throws and leaves the copy as it was, so the caller never takes "nothing changed" for a reload.
    @discardableResult
    public func reloadFromDisk() throws -> (added: Set<String>, removed: Set<String>) {
        let disk = try lock.withLock { try StoreFile.read(url).map(Self.parse) ?? [:] }
        return entries.withLock { map in
            let before = Set(map.keys), after = Set(disk.keys)
            map = disk
            return (after.subtracting(before), before.subtracting(after))
        }
    }

    public func contains(_ fingerprint: String) -> Bool {
        entries.withLock { $0[QUICIdentity.normalize(fingerprint)] != nil }
    }

    /// A viewer needs a viewer approval or one from before approvals recorded a kind.
    public func admits(_ fingerprint: String, asAgent: Bool) -> Bool {
        entries.withLock {
            guard let entry = $0[QUICIdentity.normalize(fingerprint)] else { return false }
            return asAgent || entry.kind != .agent
        }
    }

    public func entry(_ fingerprint: String) -> Entry? {
        entries.withLock { $0[QUICIdentity.normalize(fingerprint)] }
    }

    /// Approved to watch only (no input, clipboard or window changes).
    public func isViewOnly(_ fingerprint: String) -> Bool {
        entries.withLock { $0[QUICIdentity.normalize(fingerprint)]?.viewOnly ?? false }
    }

    public var count: Int { entries.withLock { $0.count } }

    /// Every approval, most recently seen (else approved) first.
    public var all: [Entry] {
        entries.withLock { Array($0.values) }.sorted {
            ($0.lastSeenAt ?? $0.approvedAt ?? .distantPast) > ($1.lastSeenAt ?? $1.approvedAt ?? .distantPast)
        }
    }

    /// Throws `QUICError.invalidFingerprint` unless it's 64 hex digits
    /// (colons and case ignored). Re-adding keeps what was known about it.
    public func add(_ fingerprint: String, viewOnly: Bool = false, kind: Entry.Kind = .unknown) throws {
        let normalized = QUICIdentity.normalize(fingerprint)
        guard normalized.count == 64, normalized.allSatisfy(\.isHexDigit) else {
            throw QUICError.invalidFingerprint
        }
        try update(normalized, create: true) { e in
            e.viewOnly = viewOnly
            if kind != .unknown { e.kind = kind }
            e.approvedAt = Date()
        }
    }

    /// Remember the connection and learn a legacy key's kind. Only approval
    /// changes a kind that is already known.
    public func noteSeen(_ fingerprint: String, kind: Entry.Kind, address: String) {
        try? update(QUICIdentity.normalize(fingerprint), create: false) { e in
            if e.kind == .unknown { e.kind = kind }
            if !address.isEmpty { e.address = address }
            e.lastSeenAt = Date()
        }
    }

    /// An agent named itself.
    public func noteLabel(_ fingerprint: String, label: String) {
        guard !label.isEmpty else { return }
        try? update(QUICIdentity.normalize(fingerprint), create: false) { e in e.label = label }
    }

    /// The computer it runs on, as reported.
    public func noteDevice(_ fingerprint: String, device: String) {
        guard !device.isEmpty else { return }
        try? update(QUICIdentity.normalize(fingerprint), create: false) { e in e.device = device }
    }

    /// The host's user named it (empty = back to the reported name).
    public func rename(_ fingerprint: String, to name: String) throws {
        try update(QUICIdentity.normalize(fingerprint), create: false) { e in
            e.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Switch between control and watching only.
    public func setViewOnly(_ fingerprint: String, _ viewOnly: Bool) throws {
        try update(QUICIdentity.normalize(fingerprint), create: false) { e in e.viewOnly = viewOnly }
    }

    /// Forget one key. True if it was there (on disk, when the change was made).
    @discardableResult
    public func remove(_ fingerprint: String) throws -> Bool {
        let normalized = QUICIdentity.normalize(fingerprint)
        return try modify { map in map.removeValue(forKey: normalized) != nil }
    }

    public func removeAll() throws {
        try modify { map in
            map.removeAll()
            return true
        }
    }

    private func update(_ fingerprint: String, create: Bool, _ change: (inout Entry) -> Void) throws {
        try modify { map in
            guard var entry = map[fingerprint] ?? (create ? Entry(fingerprint: fingerprint) : nil) else { return false }
            change(&entry)
            map[fingerprint] = entry
            return true
        }
    }

    /// One read-modify-write under the file's lock: `change` edits the list on disk now and says whether to write
    /// it (false: nothing changed). Memory takes the new list only once the file has it (or the disk's, when
    /// nothing was written); a read or write that fails leaves both as they were.
    @discardableResult
    private func modify(_ change: (inout [String: Entry]) -> Bool) throws -> Bool {
        try lock.withLock {
            var map = try StoreFile.read(url).map(Self.parse) ?? [:]
            let write = change(&map)
            if write {
                let lines = map.keys.sorted().map { map[$0]!.line + "\n" }
                try StoreFile.write(Array(lines.joined().utf8), to: url)
            }
            entries.withLock { $0 = map }
            return write
        }
    }
}

extension QUICIdentity {
    /// Short authentication string both screens show for a (host, viewer)
    /// pair: 80 bits of SHA-256 over the two fingerprints, as 16 Crockford
    /// base32 characters ("7K3M-Q9TD-X2HB-R5NW"). Matching codes mean both
    /// sides see the same two keys — no one in the middle.
    ///
    /// 80 bits because there is no commitment step: a first-contact MITM
    /// controls both of its keys and can search for a collision from both
    /// ends at once (~2^(bits/2) key generations per side). At 60 bits that
    /// is ~2^30 — hours; at 80 bits ~2^40 per side, which is not practical.
    public static func verificationCode(hostFingerprint: String, viewerFingerprint: String) -> String {
        // Domain separator: changing it changes every code both screens show.
        // v2: key IDs are public-key (SPKI) hashes, not certificate hashes.
        var input = Array("glassact-verification-code-v2\u{0}".utf8)
        input += hexBytes(normalize(hostFingerprint))
        input += hexBytes(normalize(viewerFingerprint))
        let digest = Array(SHA256.hash(data: Data(input)))
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ") // Crockford: no I L O U
        var bits = 0, value = 0, chars: [Character] = []
        for byte in digest where chars.count < 16 {
            value = (value << 8) | Int(byte)
            bits += 8
            while bits >= 5 && chars.count < 16 {
                bits -= 5
                chars.append(alphabet[(value >> bits) & 31])
            }
        }
        return stride(from: 0, to: 16, by: 4).map { String(chars[$0..<$0 + 4]) }.joined(separator: "-")
    }

    private static func hexBytes(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        var it = hex.makeIterator()
        while let hi = it.next(), let lo = it.next() {
            guard let byte = UInt8(String([hi, lo]), radix: 16) else { return Array(hex.utf8) }
            out.append(byte)
        }
        return out
    }
}

/// The viewer's remembered host keys (`host:port fingerprint` per line, file
/// 0600) — trust on first use, SSH "accept-new" semantics: an unknown host's
/// key is recorded after the first successful session; a known host that
/// presents a different key is refused, never silently re-trusted.
///
/// Every change is a read-modify-write under the file's `FileStoreLock`, so a
/// change another process made (darko-display's command line) is never written
/// over with this instance's older copy; `reloadFromDisk` takes one without
/// making a change.
public final class KnownHosts: Sendable {
    private let url: URL
    private let lock: FileStoreLock
    private let entries: Mutex<[String: String]>

    /// The one instance for the file at `url` in this process. Every window of a multi-window app
    /// (iPad) shares it: separate instances each held their own copy of the file and wrote it whole,
    /// so one window's stale copy could bring back pins another window had just replaced
    /// (darko-display Wave 10B-2 sign-off). `init(url:)` stays for a throwaway file (tests).
    public static func shared(url: URL) -> KnownHosts {
        let path = url.standardizedFileURL.path
        return registry.withLock { map in
            if let known = map[path] { return known }
            let made = KnownHosts(url: url)
            map[path] = made
            return made
        }
    }

    private static let registry = Mutex<[String: KnownHosts]>([:])

    public init(url: URL) {
        self.url = url
        lock = FileStoreLock(store: url)
        entries = Mutex((try? Data(contentsOf: url)).map(Self.parse) ?? [:])
    }

    /// Takes the file as it is now (another process may have edited it), under its lock. A file that can't be
    /// read leaves this instance's copy as it was.
    public func reloadFromDisk() {
        guard let disk = try? lock.withLock({ try StoreFile.read(url).map(Self.parse) ?? [:] }) else { return }
        entries.withLock { $0 = disk }
    }

    static func parse(_ data: Data) -> [String: String] {
        var loaded: [String: String] = [:]
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count == 2 else { continue }
            let fp = QUICIdentity.normalize(String(parts[1]))
            guard fp.count == 64, fp.allSatisfy(\.isHexDigit) else { continue }
            // As written: a key an older Viewer wrote under another spelling of an IPv6 address
            // (before `canonicalHost`) stays as it is, never merged into or dropped for another.
            loaded[String(parts[0])] = fp
        }
        return loaded
    }

    /// What this device holds for `host:port`, across every spelling of it (`canonicalHost`).
    public enum Pin: Equatable, Sendable {
        case none
        case key(String)
        /// Two spellings of one IPv6 address hold different keys (written by a Viewer from before
        /// canonical keys). Neither is picked for another spelling: the user chooses (a key typed, a
        /// saved key forgotten in Settings), or `remember` replaces both. Each spelling's own key
        /// still pins a dial of exactly that spelling, as it did (`fingerprint`).
        case conflicting([String])
    }

    public func pin(host: String, port: UInt16) -> Pin {
        entries.withLock { Self.pin(in: $0, host: host, port: port) }
    }

    static func pin(in map: [String: String], host: String, port: UInt16) -> Pin {
        let canonical = key(host: host, port: port)
        var keys = Set<String>()
        for (stored, fp) in map where canonicalKey(stored) == canonical { keys.insert(fp) }
        if keys.count > 1 { return .conflicting(keys.sorted()) }
        return keys.first.map(Pin.key) ?? .none
    }

    /// Whether two spellings of `host:port` hold different keys (`Pin.conflicting`): a dial of it
    /// that has no key of its own must not trust on first use.
    public func isConflicted(host: String, port: UInt16) -> Bool {
        if case .conflicting = pin(host: host, port: port) { return true }
        return false
    }

    public static func key(host: String, port: UInt16) -> String {
        "\(canonicalHost(host)):\(port)"
    }

    /// Lower-case; an IPv6 literal (bracketed or not) in its canonical text (RFC 5952, as `inet_ntop`
    /// writes it: `2001:DB8:0:0:0:0:0:89` is `2001:db8::89`), its `%scope` kept, so every spelling of
    /// one address shares one pin (darko-display Wave 10B-2 review: another spelling of a pinned IPv6
    /// address found no pin and was trusted on first use). Anything else is only lower-cased, as before.
    public static func canonicalHost(_ host: String) -> String {
        let lower = host.lowercased()
        var inner = Substring(lower)
        if inner.hasPrefix("["), inner.hasSuffix("]") { inner = inner.dropFirst().dropLast() }
        guard inner.contains(":") else { return lower }
        var address = inner
        var scope: Substring = ""
        if let percent = inner.firstIndex(of: "%") {
            address = inner[..<percent]
            scope = inner[percent...]
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, String(address), &v6) == 1 else { return lower }
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &v6, &text, socklen_t(text.count)) != nil else { return lower }
        return text.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } + scope
    }

    /// A stored `host:port` key under `canonicalHost` (the port after the last colon).
    static func canonicalKey(_ key: String) -> String {
        guard let colon = key.lastIndex(of: ":"), let port = UInt16(key[key.index(after: colon)...]) else {
            return key
        }
        return Self.key(host: String(key[..<colon]), port: port)
    }

    /// The key pinned for `host:port` in any spelling of it (`pin`). Where two spellings hold
    /// different keys (`Pin.conflicting`), only the key written under exactly this spelling (as
    /// before canonical keys); nil for any other spelling (`isConflicted` says why), never one
    /// picked by file order.
    public func fingerprint(host: String, port: UInt16) -> String? {
        entries.withLock { map in
            switch Self.pin(in: map, host: host, port: port) {
            case .none: return nil
            case .key(let fp): return fp
            case .conflicting: return map["\(host.lowercased()):\(port)"]
            }
        }
    }

    /// Pins `host:port` to `fingerprint` under its canonical key, replacing what any other spelling
    /// of it held (resolving `Pin.conflicting`).
    public func remember(host: String, port: UInt16, fingerprint: String) throws {
        let fp = QUICIdentity.normalize(fingerprint)
        guard fp.count == 64, fp.allSatisfy(\.isHexDigit) else { throw QUICError.invalidFingerprint }
        let canonical = Self.key(host: host, port: port)
        try modify { map in
            map = map.filter { stored, _ in Self.canonicalKey(stored) != canonical }
            map[canonical] = fp
            return ((), true)
        }
    }

    /// Pins `host:port` to `fingerprint` only when this device holds nothing for it in any spelling
    /// (`Pin.none`): true when it did. A key already held, or spellings that disagree
    /// (`Pin.conflicting`, kept on disk until the user settles them), are left as they are: a fork's
    /// saved-Mac dial still pins its directory key for the session, but never overwrites a local pin
    /// unasked (darko-display Wave 10B-2 re-review). Checked and written under one lock.
    @discardableResult
    public func seed(host: String, port: UInt16, fingerprint: String) throws -> Bool {
        let fp = QUICIdentity.normalize(fingerprint)
        guard fp.count == 64, fp.allSatisfy(\.isHexDigit) else { throw QUICError.invalidFingerprint }
        return try modify { map in
            guard Self.pin(in: map, host: host, port: port) == .none else { return (false, false) }
            map[Self.key(host: host, port: port)] = fp
            return (true, true)
        }
    }

    /// A Host key the user entered for `host:port`, proven by a session: pinned there as a saved Mac's key is
    /// (`seed`), only where nothing is held for it, so later dials are pinned without it being entered again. True
    /// when a dial of `host:port` now pins exactly this key (`fingerprint`), just pinned or held already: the entered
    /// key isn't needed any more. False when another key (or spellings that disagree) stays as it was: replacing a
    /// saved key is the user's call (forget it first), never a side effect of a session pinned to another one.
    @discardableResult
    public func rememberEntered(host: String, port: UInt16, fingerprint: String) throws -> Bool {
        try seed(host: host, port: port, fingerprint: fingerprint)
        return self.fingerprint(host: host, port: port) == QUICIdentity.normalize(fingerprint)
    }

    /// Forgets `host:port` in every spelling of it.
    public func forget(host: String, port: UInt16) throws {
        let canonical = Self.key(host: host, port: port)
        try modify { map in
            map = map.filter { stored, _ in Self.canonicalKey(stored) != canonical }
            return ((), true)
        }
    }

    /// Forget by `key(host:port:)`, as listed by `all`.
    public func forget(key: String) throws {
        try modify { map in
            map[key] = nil
            return ((), true)
        }
    }

    /// Every remembered host as (`host:port` key, fingerprint), sorted by key.
    public var all: [(key: String, fingerprint: String)] {
        entries.withLock { map in map.keys.sorted().map { ($0, map[$0]!) } }
    }

    /// One read-modify-write under the file's lock (`FileStoreLock`): `change` edits the map on disk now and
    /// says whether to write it. Mutations, in this process and others, replace the file in the order they took
    /// the lock, and none writes back a copy older than another's. The new map is written first (`StoreFile.write`:
    /// 0600 from the start, atomic rename) and taken into memory only once the file has it; a read or write that
    /// fails leaves both as they were (darko-display Wave 10B-2 sign-off).
    private func modify<R>(_ change: (inout [String: String]) -> (result: R, write: Bool)) throws -> R {
        try lock.withLock {
            var map = try StoreFile.read(url).map(Self.parse) ?? [:]
            let (result, write) = change(&map)
            if write {
                try StoreFile.write(Array(map.keys.sorted().map { "\($0) \(map[$0]!)\n" }.joined().utf8), to: url)
            }
            entries.withLock { $0 = map }
            return result
        }
    }
}

/// Bech32 (BIP-173) for key IDs: human-readable part `ga`, 32 data bytes.
/// Case-insensitive on input; lowercase on output.
enum KeyString {
    static let hrp = "ga"
    private static let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")

    static func encode(_ bytes: [UInt8]) -> String {
        let data = convertBits(bytes, from: 8, to: 5, pad: true)!
        let checksum = createChecksum(data)
        return hrp + "1" + String((data + checksum).map { charset[Int($0)] })
    }

    /// The 32 bytes of a valid `ga1…` string, or nil.
    static func decode(_ string: String) -> [UInt8]? {
        let s = string.lowercased()
        guard s.hasPrefix(hrp + "1"), s.count == hrp.count + 1 + 52 + 6 else { return nil }
        var values: [UInt8] = []
        for c in s.dropFirst(hrp.count + 1) {
            guard let v = charset.firstIndex(of: c) else { return nil }
            values.append(UInt8(v))
        }
        guard polymod(hrpExpand() + values) == 1 else { return nil }
        guard let bytes = convertBits(Array(values.dropLast(6)), from: 5, to: 8, pad: false),
              bytes.count == 32 else { return nil }
        return bytes
    }

    private static func hrpExpand() -> [UInt8] {
        let u = Array(hrp.utf8)
        return u.map { $0 >> 5 } + [0] + u.map { $0 & 31 }
    }

    private static func polymod(_ values: [UInt8]) -> UInt32 {
        let gen: [UInt32] = [0x3b6a_57b2, 0x2650_8e6d, 0x1ea1_19fa, 0x3d42_33dd, 0x2a14_62b3]
        var chk: UInt32 = 1
        for v in values {
            let top = chk >> 25
            chk = (chk & 0x1ff_ffff) << 5 ^ UInt32(v)
            for i in 0..<5 where (top >> i) & 1 == 1 { chk ^= gen[i] }
        }
        return chk
    }

    private static func createChecksum(_ data: [UInt8]) -> [UInt8] {
        let pm = polymod(hrpExpand() + data + [0, 0, 0, 0, 0, 0]) ^ 1
        return (0..<6).map { UInt8((pm >> (5 * (5 - $0))) & 31) }
    }

    private static func convertBits(_ data: [UInt8], from: Int, to: Int, pad: Bool) -> [UInt8]? {
        var acc = 0, bits = 0, out: [UInt8] = []
        let maxv = (1 << to) - 1
        for value in data {
            guard Int(value) >> from == 0 else { return nil }
            acc = (acc << from) | Int(value)
            bits += from
            while bits >= to {
                bits -= to
                out.append(UInt8((acc >> bits) & maxv))
            }
        }
        if pad {
            if bits > 0 { out.append(UInt8((acc << (to - bits)) & maxv)) }
        } else if bits >= from || ((acc << (to - bits)) & maxv) != 0 {
            return nil
        }
        return out
    }
}
