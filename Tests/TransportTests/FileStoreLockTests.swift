import Foundation
import GlassActSync
import Testing
@testable import GlassActTransport

/// Stores more than one process edits (darko-display's command line beside the Host or Viewer): each change is a
/// read-modify-write of the file under `<store>.lock`, so an instance's older copy never writes over an edit made
/// elsewhere, and `reloadFromDisk` takes such an edit without making one.
@Suite struct FileStoreLockTests {
    let directory: URL

    init() {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("glassact-store-\(UInt64.random(in: 0...UInt64.max))")
    }

    static func key(_ i: Int) -> String { String(repeating: "0", count: 62) + String(format: "%02x", i) }

    // MARK: - FileStoreLock

    @Test func theLockFileSitsBesideTheStoreOwnerOnly() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = directory.appendingPathComponent("nested").appendingPathComponent("approved_viewers")
        let lock = FileStoreLock(store: store)
        #expect(lock.url.path == store.path + ".lock")
        let ran = try lock.withLock { 42 }
        #expect(ran == 42)
        let fm = FileManager.default
        #expect(try fm.attributesOfItem(atPath: lock.url.path)[.posixPermissions] as? Int == 0o600)
        #expect(try fm.attributesOfItem(atPath: store.deletingLastPathComponent().path)[.posixPermissions] as? Int
            == 0o700)
        #expect(!fm.fileExists(atPath: store.path), "the store itself is never made or locked")
    }

    @Test func aSecondHolderWaitsForTheFirst() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let lock = FileStoreLock(store: directory.appendingPathComponent("store"))
        let order = Mutex<[String]>([])
        let held = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? lock.withLock {
                order.withLock { $0.append("first in") }
                held.signal()
                Thread.sleep(forTimeInterval: 0.2)
                order.withLock { $0.append("first out") }
            }
            done.signal()
        }
        held.wait()
        try lock.withLock { order.withLock { $0.append("second in") } } // its own descriptor: it waits
        done.wait()
        #expect(order.withLock { $0 } == ["first in", "first out", "second in"])
    }

    @Test func anErrorInTheBodyStillUnlocks() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let lock = FileStoreLock(store: directory.appendingPathComponent("store"))
        struct Boom: Error {}
        #expect(throws: Boom.self) { try lock.withLock { throw Boom() } }
        #expect(try lock.withLock { true }, "taken again at once")
    }

    // MARK: - AuthorizedViewers

    @Test func approvalsMadeByTwoInstancesBothSurvive() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(IdentityFiles.approvedViewers)
        let host = AuthorizedViewers(url: url), cli = AuthorizedViewers(url: url)
        let (a, b, c) = (Self.key(1), Self.key(2), Self.key(3))
        try host.add(a)
        try cli.add(b) // cli's copy never saw a
        #expect(Set(AuthorizedViewers(url: url).all.map(\.fingerprint)) == [a, b], "neither write lost the other")
        #expect(cli.contains(a), "cli took the file's list with its change")

        // The CLI revokes a; the Host's stale copy still has it, and its next change must not bring it back.
        #expect(try cli.remove(a))
        try host.rename(b, to: "Studio")
        host.noteSeen(c, kind: .viewer, address: "10.0.0.9") // not on the list: no write, no resurrection
        let disk = AuthorizedViewers(url: url)
        #expect(disk.all.map(\.fingerprint) == [b])
        #expect(disk.all.first?.name == "Studio")
        #expect(!host.contains(a), "the Host's copy is the file's after its own change")
        #expect(try host.remove(a) == false, "already gone on disk")
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
    }

    @Test func reloadReportsWhatAnotherProcessAddedAndRemoved() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(IdentityFiles.approvedViewers)
        let (a, b, c) = (Self.key(1), Self.key(2), Self.key(3))
        let host = AuthorizedViewers(url: url)
        try host.add(a)
        try host.add(b)
        let cli = AuthorizedViewers(url: url)
        try cli.remove(a)
        try cli.add(c, viewOnly: true)
        try cli.setViewOnly(b, true)
        #expect(host.contains(a) && !host.contains(c), "not seen until reloaded")
        let change = try host.reloadFromDisk()
        #expect(change.added == [c] && change.removed == [a])
        #expect(!host.contains(a) && host.isViewOnly(b) && host.isViewOnly(c))
        #expect(try host.reloadFromDisk() == ([], []), "nothing new")

        try cli.removeAll()
        #expect(try host.reloadFromDisk().removed == [b, c])
        #expect(host.count == 0)
    }

    @Test func concurrentApprovalsFromTwoInstancesAllReachTheFile() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(IdentityFiles.approvedViewers)
        let instances = [AuthorizedViewers(url: url), AuthorizedViewers(url: url)]
        let n = 40
        DispatchQueue.concurrentPerform(iterations: n) { i in try? instances[i % 2].add(Self.key(i)) }
        #expect(AuthorizedViewers(url: url).count == n)
    }

    @Test func approvalsChangeNothingWhenTheFileCantBeRead() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(IdentityFiles.approvedViewers)
        let list = AuthorizedViewers(url: url)
        try list.add(Self.key(1))
        // A directory stands where the file was: unreadable, so never taken for an empty list.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try list.add(Self.key(2)) }
        #expect(throws: (any Error).self) { try list.removeAll() }
        #expect(throws: (any Error).self) { try list.reloadFromDisk() }
        #expect(list.all.map(\.fingerprint) == [Self.key(1)])
    }

    // MARK: - KnownHosts

    @Test func pinsMadeByTwoInstancesBothSurviveAndAForgetStaysForgotten() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(IdentityFiles.knownHosts)
        let viewer = KnownHosts(url: url), cli = KnownHosts(url: url)
        let (a, b) = (Self.key(1), Self.key(2))
        try viewer.remember(host: "studio.local", port: 4433, fingerprint: a)
        try cli.remember(host: "mini.local", port: 4433, fingerprint: b) // cli's copy never saw studio
        #expect(KnownHosts(url: url).all.map(\.key) == ["mini.local:4433", "studio.local:4433"])

        try cli.forget(host: "studio.local", port: 4433)
        try viewer.forget(key: "unrelated:1") // the Viewer's stale copy still pins studio
        #expect(KnownHosts(url: url).all.map(\.key) == ["mini.local:4433"], "the forget stayed")
        #expect(viewer.fingerprint(host: "studio.local", port: 4433) == nil)
        // seed sees the file, not the stale copy: nothing is held for studio any more.
        #expect(try cli.seed(host: "studio.local", port: 4433, fingerprint: b))
        #expect(try viewer.seed(host: "studio.local", port: 4433, fingerprint: a) == false)
        #expect(viewer.fingerprint(host: "studio.local", port: 4433) == b)
    }

    @Test func knownHostsReloadTakesAnotherProcessesEdit() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(IdentityFiles.knownHosts)
        let viewer = KnownHosts(url: url)
        try viewer.remember(host: "studio.local", port: 4433, fingerprint: Self.key(1))
        let cli = KnownHosts(url: url)
        try cli.forget(host: "studio.local", port: 4433)
        try cli.remember(host: "mini.local", port: 4433, fingerprint: Self.key(2))
        #expect(viewer.fingerprint(host: "studio.local", port: 4433) == Self.key(1), "not seen until reloaded")
        viewer.reloadFromDisk()
        #expect(viewer.all.map(\.key) == ["mini.local:4433"])
    }

    @Test func concurrentPinsFromTwoInstancesAllReachTheFile() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(IdentityFiles.knownHosts)
        let instances = [KnownHosts(url: url), KnownHosts(url: url)]
        let n = 40
        DispatchQueue.concurrentPerform(iterations: n) { i in
            try? instances[i % 2].remember(host: "mac\(i).local", port: 4433, fingerprint: Self.key(i))
        }
        let after = KnownHosts(url: url)
        #expect((0..<n).allSatisfy { after.fingerprint(host: "mac\($0).local", port: 4433) == Self.key($0) })
    }
}
