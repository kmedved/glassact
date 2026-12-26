import Foundation
import Security
import GlassActSync
import Testing
import GlassActTestSupport
@testable import GlassActTransport

/// Mutual TLS: a host that authorizes viewers admits only approved viewer
/// fingerprints — on both tunnels, before any application data flows.
@Suite(.serialized, .tags(.quic), .notInFastLane) struct ViewerAuthTests {
    final class Seen: Sendable {
        let fingerprints = Mutex<[String]>([])
    }

    @Test func approvedViewerConnects() throws {
        let (hostID, hostFP) = try QUICLoopbackTests.makeTestIdentity()
        let (viewerID, viewerFP) = try QUICLoopbackTests.makeTestIdentity()
        let session = try QUICLoopbackTests.makeSession(
            fingerprint: hostFP, identity: hostID, clientIdentity: viewerID,
            authorizeViewer: { $0 == viewerFP },
            configureHost: { _ in }, configureClient: { _ in })
        #expect(session != nil, "an approved viewer must connect")
        session?.client.cancel()
        session?.server.cancel()
    }

    /// The two tunnels reach the host at different addresses (#164): a Viewer dials the
    /// host's `.local` name once per tunnel, and each races its addresses on its own, so
    /// control can arrive over IPv6 and datagrams over IPv4. Paired by address alone, the
    /// datagram tunnel was parked and never attached, and the session failed at its 10 s
    /// deadline; the Viewer's retry connected. Both tunnels present the viewer's key, so
    /// they pair by that.
    @Test func tunnelsFromTwoAddressesPairByTheViewersKey() throws {
        let (hostID, hostFP) = try QUICLoopbackTests.makeTestIdentity()
        let (viewerID, viewerFP) = try QUICLoopbackTests.makeTestIdentity()
        let started = Date()
        let session = try QUICLoopbackTests.makeSession(
            fingerprint: hostFP, identity: hostID, clientIdentity: viewerID,
            authorizeViewer: { $0 == viewerFP },
            clientHost: "::1",
            configureHost: { _ in }, configureClient: { $0.dialDatagramHost = "127.0.0.1" })
        #expect(session != nil, "control over IPv6 and datagrams over IPv4 must still make one session")
        #expect(Date().timeIntervalSince(started) < 5, "and at once, not at a deadline")
        session?.client.cancel()
        session?.server.cancel()
    }

    /// The host's transport names its peer: the viewer certificate's
    /// fingerprint and common name ("glassact-agent" marks an agent), read
    /// from the established connection — what scopes are enforced against.
    @Test func hostTransportReportsThePeerCertificate() throws {
        let (hostID, hostFP) = try QUICLoopbackTests.makeTestIdentity()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glassact-agent-id-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let agentID = try QUICIdentity.loadOrCreate(directory: dir, name: "agent", commonName: "glassact-agent")
        let agentFP = try QUICIdentity.fingerprint(of: agentID)
        let session = try QUICLoopbackTests.makeSession(
            fingerprint: hostFP, identity: hostID, clientIdentity: agentID,
            authorizeViewer: { $0 == agentFP },
            configureHost: { _ in }, configureClient: { _ in })
        let peer = try #require(session?.host.peerCertificate)
        #expect(peer.fingerprint == agentFP)
        #expect(peer.commonName == "glassact-agent")
        session?.client.cancel()
        session?.server.cancel()
    }

    /// The fingerprint the host sees is the viewer's own — what the host
    /// user is asked to approve.
    @Test func unapprovedViewerIsRefusedAndReported() throws {
        let (hostID, hostFP) = try QUICLoopbackTests.makeTestIdentity()
        let (viewerID, viewerFP) = try QUICLoopbackTests.makeTestIdentity()
        let seen = Seen()
        let session = try QUICLoopbackTests.makeSession(
            fingerprint: hostFP, identity: hostID, clientIdentity: viewerID,
            authorizeViewer: { fp in seen.fingerprints.withLock { $0.append(fp) }; return false },
            configureHost: { _ in }, configureClient: { _ in })
        #expect(session == nil, "an unapproved viewer must never become ready")
        #expect(seen.fingerprints.withLock { $0.contains(viewerFP) },
                "the host must learn the refused viewer's fingerprint")
    }

    @Test func viewerWithoutCertificateIsRefused() throws {
        let (hostID, hostFP) = try QUICLoopbackTests.makeTestIdentity()
        let session = try QUICLoopbackTests.makeSession(
            fingerprint: hostFP, identity: hostID, clientIdentity: nil,
            authorizeViewer: { _ in true },
            configureHost: { _ in }, configureClient: { _ in })
        #expect(session == nil, "no client certificate, no session")
    }

    @Test func identityFilesAreOwnerOnly() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("glassact-id-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? fm.removeItem(at: dir) }
        let first = try QUICIdentity.loadOrCreate(directory: dir, name: "identity", commonName: "t")
        // Loosened permissions are tightened again on the next load.
        try fm.setAttributes([.posixPermissions: 0o644],
                             ofItemAtPath: dir.appendingPathComponent("identity.p12").path)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)

        let again = try QUICIdentity.loadOrCreate(directory: dir, name: "identity", commonName: "t")
        #expect(try QUICIdentity.fingerprint(of: again) == QUICIdentity.fingerprint(of: first),
                "an existing identity is reused, not regenerated")
        let p12Perms = try fm.attributesOfItem(atPath: dir.appendingPathComponent("identity.p12").path)[.posixPermissions] as? Int
        let dirPerms = try fm.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int
        #expect(p12Perms == 0o600)
        #expect(dirPerms == 0o700)
    }

    /// An identity file that can't be imported — sealed with another
    /// passphrase or just corrupt — must not
    /// brick the app: it is replaced by a fresh identity, owner-only, and
    /// the replacement is what later loads return.
    @Test(arguments: ["old passphrase", "garbage"])
    func undecryptableIdentityIsReplaced(kind: String) throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("glassact-id-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let p12 = dir.appendingPathComponent("identity.p12")
        let unreadable = kind == "garbage"
            ? Data("not a PKCS#12 container".utf8)
            : try SelfSignedIdentity.makePKCS12(commonName: "t", passphrase: "not-glassact")
        try unreadable.write(to: p12)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: p12.path)
        #expect(throws: QUICError.self) { try QUICIdentity.load(p12URL: p12) }

        let fresh = try QUICIdentity.loadOrCreate(directory: dir, name: "identity", commonName: "t")
        let freshFP = try QUICIdentity.fingerprint(of: fresh)
        if kind != "garbage" {
            #expect(throws: QUICError.self, "the old file is gone") {
                try QUICIdentity.load(p12URL: p12, passphrase: "not-glassact")
            }
        }
        #expect(try QUICIdentity.fingerprint(of: QUICIdentity.load(p12URL: p12)) == freshFP,
                "the replacement is on disk, sealed with the current passphrase")
        let perms = try fm.attributesOfItem(atPath: p12.path)[.posixPermissions] as? Int
        #expect(perms == 0o600)
        #expect(try fm.contentsOfDirectory(atPath: dir.path) == ["identity.p12"], "no staging files left behind")
        let again = try QUICIdentity.loadOrCreate(directory: dir, name: "identity", commonName: "t")
        #expect(try QUICIdentity.fingerprint(of: again) == freshFP, "replaced once, then reused")
    }

    @Test func allowlistPersists() throws {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent("glassact-allow-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? fm.removeItem(at: url) }
        let fp = String(repeating: "ab", count: 32)
        let list = AuthorizedViewers(url: url)
        #expect(!list.contains(fp))
        try list.add("AB:" + String(repeating: "ab", count: 30) + "AB") // normalized on the way in
        #expect(throws: QUICError.self) { try list.add("not-a-fingerprint") }
        #expect(list.contains(fp))
        #expect(AuthorizedViewers(url: url).contains(fp), "approvals survive a relaunch")
        #expect(try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
        try list.removeAll()
        #expect(!AuthorizedViewers(url: url).contains(fp))
    }

    /// View-only approvals (offered for agents) survive a restart, and an
    /// upgrade to control replaces them.
    @Test func viewOnlyApprovalsPersist() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("av-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? FileManager.default.removeItem(at: url) }
        let watcher = String(repeating: "ab", count: 32), driver = String(repeating: "cd", count: 32)
        let list = AuthorizedViewers(url: url)
        try list.add(watcher, viewOnly: true)
        try list.add(driver)
        let reloaded = AuthorizedViewers(url: url)
        #expect(reloaded.contains(watcher) && reloaded.isViewOnly(watcher))
        #expect(reloaded.contains(driver) && !reloaded.isViewOnly(driver))
        try reloaded.add(watcher, viewOnly: false)
        #expect(!AuthorizedViewers(url: url).isViewOnly(watcher))
        // What it is, its name and where it came from survive a restart;
        // forgetting one leaves the rest.
        try reloaded.add(driver, kind: .agent)
        reloaded.noteSeen(driver, kind: .agent, address: "100.64.0.7")
        reloaded.noteLabel(driver, label: "claude test/1")
        reloaded.noteSeen(watcher, kind: .viewer, address: "::1")
        reloaded.noteSeen(driver, kind: .viewer, address: "")
        reloaded.noteSeen(watcher, kind: .agent, address: "")
        let again = AuthorizedViewers(url: url)
        let agent = try #require(again.all.first { $0.fingerprint == driver })
        #expect(agent.kind == .agent && agent.label == "claude test/1" && agent.address == "100.64.0.7")
        #expect(agent.lastSeenAt != nil && agent.approvedAt != nil)
        #expect(again.all.first { $0.fingerprint == watcher }?.kind == .viewer)
        #expect(!again.admits(driver, asAgent: false) && again.admits(driver, asAgent: true))
        #expect(again.admits(watcher, asAgent: true) && again.admits(watcher, asAgent: false))
        again.noteDevice(watcher, device: "Alex’s MacBook Air")
        try again.rename(watcher, to: "  Laptop  ")
        try again.setViewOnly(driver, true)
        let named = AuthorizedViewers(url: url)
        #expect(named.all.first { $0.fingerprint == watcher }.map { ($0.device, $0.name) }! == ("Alex’s MacBook Air", "Laptop"))
        #expect(named.isViewOnly(driver))
        #expect(try again.remove(driver))
        #expect(!(try again.remove(driver)))
        #expect(AuthorizedViewers(url: url).all.map(\.fingerprint) == [watcher])
        // A bare fingerprint per line (no scope) means control.
        try Data("\(driver)\n".utf8).write(to: url)
        #expect(AuthorizedViewers(url: url).contains(driver) && !AuthorizedViewers(url: url).isViewOnly(driver))
        #expect(AuthorizedViewers(url: url).admits(driver, asAgent: false))
    }

    /// In-process generation (no openssl): the container imports memory-only
    /// as an identity whose key is P-256 and whose certificate is valid for
    /// ~10 years. (Import itself proves the PKCS#12 MAC and PBES2 layers.)
    /// macOS 15+: the file identity needs memory-only import.
    @available(macOS 15, *)
    @Test func generatedIdentityIsP256() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("glassact-p256-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? fm.removeItem(at: dir) }
        let identity = try QUICIdentity.loadOrCreate(directory: dir, name: "id", commonName: "glassact-test")
        var key: SecKey?
        #expect(SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess)
        let attrs = key.flatMap { SecKeyCopyAttributes($0) as? [String: Any] } ?? [:]
        #expect(attrs[kSecAttrKeyType as String] as? String == kSecAttrKeyTypeECSECPrimeRandom as String)
        #expect(attrs[kSecAttrKeySizeInBits as String] as? Int == 256)
        var cert: SecCertificate?
        #expect(SecIdentityCopyCertificate(identity, &cert) == errSecSuccess)
        let summary = cert.flatMap { SecCertificateCopySubjectSummary($0) as String? }
        #expect(summary == "glassact-test")
        let notAfter = cert.flatMap { SecCertificateCopyNotValidAfterDate($0) as Date? }
        #expect(notAfter.map { $0.timeIntervalSinceNow > 9 * 365 * 86_400 } == true)
    }

    @Test func verificationCodeIsShortStableAndPairSpecific() {
        let h = String(repeating: "a1", count: 32)
        let v = String(repeating: "b2", count: 32)
        let w = String(repeating: "c3", count: 32)
        let code = QUICIdentity.verificationCode(hostFingerprint: h, viewerFingerprint: v)
        #expect(code.count == 19 && code.split(separator: "-").count == 4, "XXXX-XXXX-XXXX-XXXX")
        #expect(code.allSatisfy { $0 == "-" || "0123456789ABCDEFGHJKMNPQRSTVWXYZ".contains($0) })
        #expect(QUICIdentity.verificationCode(hostFingerprint: h.uppercased(), viewerFingerprint: v) == code,
                "fingerprint case/colons don't matter")
        #expect(QUICIdentity.verificationCode(hostFingerprint: h, viewerFingerprint: w) != code)
        #expect(QUICIdentity.verificationCode(hostFingerprint: v, viewerFingerprint: h) != code,
                "roles are part of the code")
    }

    @Test func knownHostsPersist() throws {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent("glassact-known-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? fm.removeItem(at: url) }
        let fp = String(repeating: "cd", count: 32)
        let hosts = KnownHosts(url: url)
        #expect(hosts.fingerprint(host: "Mac.local", port: 4433) == nil)
        try hosts.remember(host: "Mac.local", port: 4433, fingerprint: fp)
        #expect(KnownHosts(url: url).fingerprint(host: "mac.local", port: 4433) == fp)
        #expect(KnownHosts(url: url).fingerprint(host: "mac.local", port: 4434) == nil, "per host:port")
        #expect(try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
        try hosts.forget(host: "mac.local", port: 4433)
        #expect(KnownHosts(url: url).fingerprint(host: "mac.local", port: 4433) == nil)
    }

    @Test func knownHostsListAndForgetByKey() throws {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent("glassact-known-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? fm.removeItem(at: url) }
        let hosts = KnownHosts(url: url)
        try hosts.remember(host: "b.local", port: 4433, fingerprint: String(repeating: "ab", count: 32))
        try hosts.remember(host: "A.local", port: 4433, fingerprint: String(repeating: "cd", count: 32))
        #expect(hosts.all.map(\.key) == ["a.local:4433", "b.local:4433"], "sorted, lowercased keys")
        try hosts.forget(key: "a.local:4433")
        #expect(KnownHosts(url: url).all.map(\.key) == ["b.local:4433"])
    }

    /// Every spelling of an IPv6 address shares one pin (darko-display Wave 10B-2 review: a pin for
    /// `2001:db8::89` wasn't found for `2001:db8:0:0:0:0:0:89`, so that dial trusted on first use). The
    /// scope and the port still count; a key written under another spelling reads back canonical.
    @Test func knownHostsPinEverySpellingOfAnIPv6Address() throws {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent("glassact-known-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? fm.removeItem(at: url) }
        let fp = String(repeating: "cd", count: 32)
        let hosts = KnownHosts(url: url)
        try hosts.remember(host: "2001:db8::89", port: 4433, fingerprint: fp)
        for spelling in ["2001:db8:0:0:0:0:0:89", "2001:DB8::0:89", "[2001:0db8::0089]"] {
            #expect(hosts.fingerprint(host: spelling, port: 4433) == fp, "\(spelling)")
        }
        #expect(hosts.fingerprint(host: "2001:db8::89", port: 4434) == nil, "per port")
        try hosts.remember(host: "FE80:0:0::1%en0", port: 4433, fingerprint: fp)
        #expect(hosts.fingerprint(host: "fe80::1%en0", port: 4433) == fp, "its scope kept")
        #expect(hosts.fingerprint(host: "fe80::1%en1", port: 4433) == nil, "another interface's isn't it")
        #expect(hosts.fingerprint(host: "fe80::1", port: 4433) == nil)
        #expect(KnownHosts.key(host: "Mac.Local", port: 4433) == "mac.local:4433", "a name: lower-cased, as before")
        #expect(KnownHosts.key(host: "192.168.50.89", port: 4433) == "192.168.50.89:4433")
        // A file written under another spelling (before canonical keys) still pins it, kept as written.
        try Data("2001:db8:0:0:0:0:0:90:4433 \(fp)\n".utf8).write(to: url)
        let reread = KnownHosts(url: url)
        #expect(reread.fingerprint(host: "2001:db8::90", port: 4433) == fp)
        #expect(reread.pin(host: "[2001:db8::90]", port: 4433) == .key(fp))
        #expect(reread.all.map(\.key) == ["2001:db8:0:0:0:0:0:90:4433"])
        try reread.forget(host: "2001:0db8::90", port: 4433)
        #expect(KnownHosts(url: url).fingerprint(host: "2001:db8::90", port: 4433) == nil, "every spelling forgotten")
    }

    /// Two spellings of one IPv6 address holding different keys (an older Viewer's file): both kept
    /// on disk, neither picked by file order for another spelling (`isConflicted`: no trust on first
    /// use), each still pinning its own spelling as before; `remember` settles it for every spelling
    /// (darko-display Wave 10B-2 re-review).
    @Test func knownHostsNeverPickBetweenSpellingsThatDisagree() throws {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent("glassact-known-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? fm.removeItem(at: url) }
        let a = String(repeating: "ab", count: 32), b = String(repeating: "cd", count: 32)
        let c = String(repeating: "ef", count: 32)
        try Data("2001:db8::89:4433 \(a)\n2001:db8:0:0:0:0:0:89:4433 \(b)\n".utf8).write(to: url)
        let hosts = KnownHosts(url: url)
        #expect(hosts.pin(host: "2001:db8::89", port: 4433) == .conflicting([a, b]))
        #expect(hosts.fingerprint(host: "2001:db8::89", port: 4433) == a, "its own spelling's key, as before")
        #expect(hosts.fingerprint(host: "2001:db8:0:0:0:0:0:89", port: 4433) == b)
        #expect(hosts.fingerprint(host: "2001:0db8::0089", port: 4433) == nil, "another spelling: neither")
        #expect(hosts.isConflicted(host: "2001:0db8::0089", port: 4433))
        #expect(!hosts.isConflicted(host: "2001:db8::90", port: 4433))
        // Another host's change rewrites the file: both spellings are still there.
        try hosts.remember(host: "mac.local", port: 4433, fingerprint: c)
        let kept = KnownHosts(url: url)
        #expect(kept.all.map(\.key) == ["2001:db8:0:0:0:0:0:89:4433", "2001:db8::89:4433", "mac.local:4433"])
        #expect(kept.pin(host: "2001:db8::89", port: 4433) == .conflicting([a, b]))
        // Remembering a key (a pinned dial, a confirmed key change) settles every spelling.
        try kept.remember(host: "[2001:DB8::89]", port: 4433, fingerprint: c)
        let settled = KnownHosts(url: url)
        #expect(settled.all.map(\.key) == ["2001:db8::89:4433", "mac.local:4433"])
        for spelling in ["2001:db8::89", "2001:db8:0:0:0:0:0:89", "2001:0db8::0089"] {
            #expect(settled.fingerprint(host: spelling, port: 4433) == c, "\(spelling)")
        }
        // A saved Mac's directory key is seeded only where nothing is pinned: never over spellings
        // that disagree, never over a key held.
        try Data("2001:db8::89:4433 \(a)\n2001:db8:0:0:0:0:0:89:4433 \(b)\nmac.local:4433 \(c)\n".utf8).write(to: url)
        let seeded = KnownHosts(url: url)
        #expect(try !seeded.seed(host: "2001:0db8::89", port: 4433, fingerprint: c), "conflicting: left alone")
        #expect(try !seeded.seed(host: "2001:db8::89", port: 4433, fingerprint: c))
        #expect(KnownHosts(url: url).pin(host: "2001:db8::89", port: 4433) == .conflicting([a, b]), "both kept")
        #expect(try !seeded.seed(host: "mac.local", port: 4433, fingerprint: a), "a key held: left alone")
        #expect(seeded.fingerprint(host: "mac.local", port: 4433) == c)
        #expect(try seeded.seed(host: "[2001:DB8::99]", port: 4433, fingerprint: a), "nothing held: seeded")
        #expect(KnownHosts(url: url).fingerprint(host: "2001:db8:0:0:0:0:0:99", port: 4433) == a)
        // Spellings that agree aren't a conflict.
        try Data("2001:db8::7:4433 \(a)\n2001:db8:0:0:0:0:0:7:4433 \(a)\n".utf8).write(to: url)
        let agreeing = KnownHosts(url: url)
        #expect(agreeing.pin(host: "2001:0db8::7", port: 4433) == .key(a))
        #expect(agreeing.fingerprint(host: "2001:0db8::7", port: 4433) == a)
    }

    /// A Host key the user entered (the connect form's field), proven by a session, is pinned for its
    /// address the way a saved Mac's is: where nothing is held, so the next dial is pinned with the field
    /// empty. Never over a key held there or spellings that disagree: true only when the address now pins
    /// exactly the entered key, which is when the field can be cleared.
    @Test func knownHostsRememberAnEnteredKeyOnlyWhereNothingIsHeld() throws {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent("glassact-known-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? fm.removeItem(at: url) }
        let a = String(repeating: "ab", count: 32), b = String(repeating: "cd", count: 32)
        let hosts = KnownHosts(url: url)
        // Entered as people copy it (Copy Host Key's short key string): pinned, stored as hex.
        #expect(try hosts.rememberEntered(host: "Studio.local", port: 4433, fingerprint: QUICIdentity.keyString(a)))
        #expect(KnownHosts(url: url).fingerprint(host: "studio.local", port: 4433) == a, "on disk")
        #expect(try hosts.rememberEntered(host: "studio.local", port: 4433, fingerprint: a), "held already: still true")
        // Another key held for the address: left as it was (forgetting it is the user's call).
        #expect(try !hosts.rememberEntered(host: "studio.local", port: 4433, fingerprint: b))
        #expect(KnownHosts(url: url).fingerprint(host: "studio.local", port: 4433) == a)
        #expect(hosts.fingerprint(host: "studio.local", port: 4434) == nil, "per port")
        // Spellings that disagree: neither replaced, and a spelling with neither key still needs the field.
        try Data("2001:db8::89:4433 \(a)\n2001:db8:0:0:0:0:0:89:4433 \(b)\n".utf8).write(to: url)
        let conflicted = KnownHosts(url: url)
        #expect(try !conflicted.rememberEntered(host: "2001:0db8::89", port: 4433, fingerprint: a))
        #expect(KnownHosts(url: url).pin(host: "2001:db8::89", port: 4433) == .conflicting([a, b]))
        #expect(try conflicted.rememberEntered(host: "2001:db8::89", port: 4433, fingerprint: a),
                "the spelling dialed pins it already (`fingerprint`)")
        #expect(throws: QUICError.self) { try conflicted.rememberEntered(host: "x.local", port: 4433, fingerprint: "nope") }
    }

    /// One store per file (darko-display Wave 10B-2 sign-off): every window of an iPad Viewer shares
    /// it, so a key change confirmed in one survives another's seed of another Mac, on disk too (a
    /// copy per window wrote its stale file back), and mutations from many threads all reach the file
    /// (each writes it under the lock).
    @Test func knownHostsSharedByEveryWindowNeverWriteBackAStaleCopy() throws {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent("glassact-known-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? fm.removeItem(at: url) }
        let a = String(repeating: "ab", count: 32), b = String(repeating: "cd", count: 32)
        let c = String(repeating: "ef", count: 32)
        try Data("2001:db8::89:4433 \(a)\n2001:db8:0:0:0:0:0:89:4433 \(b)\n".utf8).write(to: url)
        let window1 = KnownHosts.shared(url: url)
        let window2 = KnownHosts.shared(url: URL(fileURLWithPath: url.path))
        #expect(window1 === window2, "one store for the file")
        try window1.remember(host: "2001:db8::89", port: 4433, fingerprint: c) // a key change confirmed
        #expect(try window2.seed(host: "studio.local", port: 4433, fingerprint: a)) // another Mac, elsewhere
        let reloaded = KnownHosts(url: url)
        #expect(reloaded.pin(host: "2001:db8:0:0:0:0:0:89", port: 4433) == .key(c), "the replaced pins stay gone")
        #expect(reloaded.all.map(\.key) == ["2001:db8::89:4433", "studio.local:4433"])
        #expect(reloaded.fingerprint(host: "studio.local", port: 4433) == a)
        // Concurrent mutations, each writing the file whole: none writes back an older copy.
        let n = 48
        DispatchQueue.concurrentPerform(iterations: n) { i in
            try? window2.remember(host: "mac\(i).local", port: 4433,
                                  fingerprint: String(repeating: "0", count: 62) + String(format: "%02x", i))
        }
        let after = KnownHosts(url: url)
        #expect((0..<n).filter { after.fingerprint(host: "mac\($0).local", port: 4433) == nil }.isEmpty,
                "every mutation on disk")
        #expect(after.pin(host: "2001:db8::89", port: 4433) == .key(c))
    }

    /// A write that fails changes nothing in memory either: every mutation writes its new map first
    /// and takes it only once the file has it (darko-display Wave 10B-2 sign-off).
    @Test func knownHostsChangeNothingWhenTheWriteFails() throws {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent("glassact-known-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? fm.removeItem(at: url) }
        let a = String(repeating: "ab", count: 32), b = String(repeating: "cd", count: 32)
        try Data("mac.local:4433 \(a)\n2001:db8::89:4433 \(a)\n".utf8).write(to: url)
        let hosts = KnownHosts(url: url)
        // The file can't be replaced any more: a directory stands where it was.
        try fm.removeItem(at: url)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try hosts.remember(host: "mac.local", port: 4433, fingerprint: b) }
        #expect(throws: (any Error).self) { try hosts.seed(host: "studio.local", port: 4433, fingerprint: b) }
        #expect(throws: (any Error).self) { try hosts.forget(host: "2001:0db8::89", port: 4433) }
        #expect(throws: (any Error).self) { try hosts.forget(key: "mac.local:4433") }
        #expect(hosts.fingerprint(host: "mac.local", port: 4433) == a, "the key the file had")
        #expect(hosts.pin(host: "studio.local", port: 4433) == .none)
        #expect(hosts.fingerprint(host: "2001:db8:0:0:0:0:0:89", port: 4433) == a)
        #expect(hosts.all.map(\.key) == ["2001:db8::89:4433", "mac.local:4433"])
        let dir = url.deletingLastPathComponent()
        let leftovers = try fm.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(".\(url.lastPathComponent).") }
        #expect(leftovers.isEmpty, "no temporary file left behind")
    }

    /// A save replaces the pin file with one made 0600 from the start: an older file of a wider mode
    /// is replaced, not chmodded after the fact, and nothing temporary stays.
    @Test func knownHostsSaveAFileOnlyTheOwnerReads() throws {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent("glassact-known-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? fm.removeItem(at: url) }
        let a = String(repeating: "ab", count: 32)
        try Data("mac.local:4433 \(a)\n".utf8).write(to: url)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        let hosts = KnownHosts(url: url)
        try hosts.remember(host: "studio.local", port: 4433, fingerprint: a)
        #expect(try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
        #expect(KnownHosts(url: url).all.map(\.key) == ["mac.local:4433", "studio.local:4433"])
        let leftovers = try fm.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            .filter { $0.hasPrefix(".\(url.lastPathComponent).") }
        #expect(leftovers.isEmpty)
    }

    /// Trust on first use: no pin → the dial succeeds and reports the key the
    /// host presented, for the caller to remember.
    @Test func unpinnedDialTrustsOnFirstUseAndReportsTheKey() throws {
        let (hostID, hostFP) = try QUICLoopbackTests.makeTestIdentity()
        var clientRef: QUICTransport?
        let session = try QUICLoopbackTests.makeSession(
            fingerprint: "", identity: hostID,
            configureHost: { _ in }, configureClient: { clientRef = $0 })
        #expect(session != nil, "an unpinned dial must connect")
        #expect(clientRef?.observedHostFingerprint == hostFP)
        session?.client.cancel()
        session?.server.cancel()
    }

    /// A pinned host presenting another key is refused — and the key it
    /// presented is reported, so the app can say "host key changed" instead
    /// of retrying forever.
    @Test func changedHostKeyIsRefusedAndReported() throws {
        let (hostID, hostFP) = try QUICLoopbackTests.makeTestIdentity()
        var clientRef: QUICTransport?
        let stale = String(repeating: "ee", count: 32)
        let session = try QUICLoopbackTests.makeSession(
            fingerprint: stale, identity: hostID,
            configureHost: { _ in }, configureClient: { clientRef = $0 })
        #expect(session == nil)
        #expect(clientRef?.observedHostFingerprint == hostFP)
    }
}
