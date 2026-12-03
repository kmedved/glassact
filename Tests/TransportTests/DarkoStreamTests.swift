import Foundation
import Testing
import GlassActTestSupport
@testable import GlassActTransport

/// The darko streams (DESIGN §15, real QUIC over loopback): host-opened
/// streams beside control and video, demuxed by their preambles — `0xDA` at
/// Control priority, `0xDB` (bulk) at video's. Each delivers in order without
/// blocking the others, a viewer that ignores one still drains it, and losing
/// one stream leaves the rest alone.
@Suite(.serialized, .tags(.quic), .notInFastLane) struct DarkoStreamTests {
    final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var _darko = Data()
        private var _bulk = Data()
        private var _video = Data()
        private var _control = Data()
        private var _darkoResets = 0
        private var _bulkResets = 0
        private var _videoResets = 0
        private var _bulkAtFirstDarko: Int?
        func with<T>(_ body: (Received) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(self) }
        func darko(_ d: Data) {
            with {
                if $0._bulkAtFirstDarko == nil { $0._bulkAtFirstDarko = $0._bulk.count }
                $0._darko.append(d)
            }
        }
        func bulk(_ d: Data) { with { $0._bulk.append(d) } }
        func bulkReset() { with { $0._bulkResets += 1 } }
        func video(_ d: Data) { with { $0._video.append(d) } }
        func control(_ d: Data) { with { $0._control.append(d) } }
        func darkoReset() { with { $0._darkoResets += 1 } }
        func videoReset() { with { $0._videoResets += 1 } }
        var darko: Data { with { $0._darko } }
        var bulk: Data { with { $0._bulk } }
        var bulkCount: Int { with { $0._bulk.count } }
        var bulkResets: Int { with { $0._bulkResets } }
        /// Bulk bytes received when the first darko bytes arrived.
        var bulkAtFirstDarko: Int? { with { $0._bulkAtFirstDarko } }
        var video: Data { with { $0._video } }
        var control: Data { with { $0._control } }
        var darkoResets: Int { with { $0._darkoResets } }
        var videoResets: Int { with { $0._videoResets } }
    }

    private func waitUntil(_ seconds: Double, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { return false }
            usleep(10_000)
        }
        return true
    }

    private static func random(_ count: Int, _ rng: inout SplitMix64) -> Data { Data(rng.bytes(count)) }

    private func withSession(host: Received, client: Received, darkoOnClient: Bool = true,
                             bulkOnClient: Bool = true,
                             _ body: (QUICLoopbackTests.Session) throws -> Void) throws {
        let (identity, fingerprint) = try QUICLoopbackTests.makeTestIdentity()
        guard let session = try QUICLoopbackTests.makeSession(
            fingerprint: fingerprint, identity: identity,
            configureHost: { t in
                t.onDarkoStreamReset = { host.darkoReset() }
                t.onDarkoBulkStreamReset = { host.bulkReset() }
                t.onVideoReset = { host.videoReset() }
            },
            configureClient: { t in
                if darkoOnClient { t.onDarkoStream = { client.darko($0) } }
                t.onDarkoStreamReset = { client.darkoReset() }
                if bulkOnClient { t.onDarkoBulkStream = { client.bulk($0) } }
                t.onDarkoBulkStreamReset = { client.bulkReset() }
                t.onVideo = { client.video($0) }
                t.onVideoReset = { client.videoReset() }
                t.onControl = { client.control($0) }
            }
        ) else {
            Issue.record("QUIC loopback session failed to become ready")
            return
        }
        defer {
            session.client.cancel()
            session.host.cancel()
            session.server.cancel()
        }
        try body(session)
    }

    /// Darko, video and control sends interleaved: each channel arrives
    /// intact and in its own order, and the viewer sees no preamble.
    @Test func interleavedChannelsArriveIntactAndOrdered() throws {
        var rng = SplitMix64(seed: 0xDA50)
        let darko = [Self.random(200_000, &rng), Self.random(30_000, &rng), Data([0xDA, 1, 2])]
        let video = [Self.random(250_000, &rng), Self.random(9, &rng)]
        let control = [Data("first".utf8), Data("second".utf8)]
        let host = Received(), client = Received()
        try withSession(host: host, client: client) { s in
            s.host.sendControl(control[0])
            s.host.sendDarkoStream(darko[0])
            s.host.sendVideo(video[0])
            s.host.sendDarkoStream(darko[1])
            s.host.sendControl(control[1])
            s.host.sendVideo(video[1])
            s.host.sendDarkoStream(darko[2])
            let darkoAll = darko.reduce(Data(), +), videoAll = video.reduce(Data(), +)
            let controlAll = control.reduce(Data(), +)
            #expect(waitUntil(10) {
                client.darko.count >= darkoAll.count && client.video.count >= videoAll.count
                    && client.control.count >= controlAll.count
            })
            #expect(client.darko == darkoAll)
            #expect(client.video == videoAll)
            #expect(client.control == controlAll)
            #expect(client.darkoResets == 0 && host.darkoResets == 0)
        }
    }

    /// A viewer that never sets `onDarkoStream` (a stock-like viewer) still
    /// reads the stream, returning its flow-control credit: control and video
    /// keep flowing after megabytes of darko bytes.
    @Test(arguments: [2 << 20, 80 << 20])
    func viewerIgnoringItStillDrains(bytes: Int) throws {
        let host = Received(), client = Received()
        try withSession(host: host, client: client, darkoOnClient: false) { s in
            s.host.sendControl(Data("hello".utf8))
            #expect(waitUntil(5) { client.control.count == 5 })
            let chunk = Data(repeating: 0x5A, count: 1 << 20)
            for _ in 0..<(bytes >> 20) { s.host.sendDarkoStream(chunk) }
            // Past the connection's 64 MB window, video would stall unless
            // the darko bytes were read.
            let tail = Data(repeating: 0xC3, count: 300_000)
            s.host.sendVideo(tail)
            s.host.sendControl(Data("after".utf8))
            #expect(waitUntil(30) { client.video == tail && client.control.count == 10 },
                    "video and control must flow past an ignored darko stream")
        }
    }

    /// Losing the video stream resets video only.
    @Test func killingVideoLeavesDarkoAlone() throws {
        let host = Received(), client = Received()
        try withSession(host: host, client: client) { s in
            let first = Data(repeating: 0x11, count: 50_000)
            s.host.sendDarkoStream(first)
            s.host.sendVideo(Data(repeating: 0xA1, count: 1000))
            #expect(waitUntil(5) { client.darko.count == first.count && client.video.count == 1000 })

            s.host.testKillVideoStream()
            #expect(waitUntil(5) { host.videoResets == 1 && client.videoResets >= 1 })

            let second = Data(repeating: 0x22, count: 70_000)
            s.host.sendDarkoStream(second)
            s.host.sendVideo(Data(repeating: 0xB2, count: 500))
            #expect(waitUntil(5) { client.darko.count == first.count + second.count })
            #expect(client.darko == first + second)
            #expect(client.darkoResets == 0 && host.darkoResets == 0, "the darko stream must survive")
        }
    }

    /// A reset handler attached once the transport runs
    /// (`setOnDarkoStreamReset`, as a darko session does at `.ready`) is set
    /// on the transport's queue and fires there.
    @Test func resetHandlerSetAfterReadyFires() throws {
        let host = Received(), client = Received(), late = Received()
        try withSession(host: host, client: client) { s in
            s.host.setOnDarkoStreamReset { late.darkoReset() }
            let piece = Data([0x01, 0xEE])
            s.host.sendDarkoStream(piece)
            #expect(waitUntil(5) { client.darko == piece })
            s.host.testKillDarkoStream()
            #expect(waitUntil(5) { late.darkoResets == 1 && client.darkoResets >= 1 })
            #expect(host.darkoResets == 0, "the late handler replaced the first")
        }
    }

    /// A lost darko stream resets both sides and reopens on the next send —
    /// at most `maxDarkoStreams` times a connection (the viewer's stream
    /// budget is shared with control and video).
    @Test func lostDarkoStreamReopensUpToTheCap() throws {
        let host = Received(), client = Received()
        try withSession(host: host, client: client) { s in
            for n in 1...QUICTransport.maxDarkoStreams {
                let piece = Data([UInt8(n), 0xEE])
                s.host.sendDarkoStream(piece)
                #expect(waitUntil(5) { client.darko.suffix(2) == piece }, "stream \(n) must be adopted")
                s.host.testKillDarkoStream()
                #expect(waitUntil(5) { host.darkoResets == n && client.darkoResets >= n })
            }
            s.host.sendDarkoStream(Data([0xFF, 0xFF]))
            s.host.sendControl(Data("ping".utf8))
            #expect(waitUntil(5) { client.control == Data("ping".utf8) })
            usleep(200_000)
            #expect(client.darko.suffix(2) != Data([0xFF, 0xFF]), "no stream past the cap")
        }
    }

    // MARK: - Bulk stream (0xDB)

    /// Bulk, darko, video and control sends interleaved: all four arrive
    /// intact and in their own order, and the bulk stream is never mistaken
    /// for the darko stream or control.
    @Test func bulkStreamDeliversBesideTheOthers() throws {
        var rng = SplitMix64(seed: 0xDB50)
        let bulk = [Self.random(300_000, &rng), Data([0xDB, 0xDA, 1]), Self.random(40_000, &rng)]
        let darko = [Self.random(20_000, &rng), Data([0xDB, 2])]
        let video = [Self.random(120_000, &rng)]
        let control = [Data("one".utf8), Data("two".utf8)]
        let host = Received(), client = Received()
        try withSession(host: host, client: client) { s in
            s.host.sendDarkoBulkStream(bulk[0])
            s.host.sendControl(control[0])
            s.host.sendDarkoStream(darko[0])
            s.host.sendDarkoBulkStream(bulk[1])
            s.host.sendVideo(video[0])
            s.host.sendDarkoStream(darko[1])
            s.host.sendDarkoBulkStream(bulk[2])
            s.host.sendControl(control[1])
            let bulkAll = bulk.reduce(Data(), +), darkoAll = darko.reduce(Data(), +)
            let videoAll = video.reduce(Data(), +), controlAll = control.reduce(Data(), +)
            #expect(waitUntil(10) {
                client.bulkCount >= bulkAll.count && client.darko.count >= darkoAll.count
                    && client.video.count >= videoAll.count && client.control.count >= controlAll.count
            })
            #expect(client.bulk == bulkAll)
            #expect(client.darko == darkoAll)
            #expect(client.video == videoAll)
            #expect(client.control == controlAll)
            #expect(client.bulkResets == 0 && client.darkoResets == 0)
            #expect(host.bulkResets == 0 && host.darkoResets == 0)
        }
    }

    /// Bulk priority: megabytes already queued on the bulk stream don't hold
    /// up darko bytes sent after them — the darko stream (Control priority)
    /// goes first, long before the bulk bytes are through.
    @Test func bulkBacklogNeverHoldsUpTheDarkoStream() throws {
        let host = Received(), client = Received()
        try withSession(host: host, client: client) { s in
            s.host.sendControl(Data("hello".utf8))
            #expect(waitUntil(5) { client.control.count == 5 })
            let bulk = Data(repeating: 0xB0, count: 40 << 20)
            s.host.sendDarkoBulkStream(bulk)
            let audio = Data([0x01, 0xAD, 0x10])
            s.host.sendDarkoStream(audio)
            #expect(waitUntil(10) { client.darko == audio }, "the darko bytes must arrive")
            let behind = try #require(client.bulkAtFirstDarko)
            #expect(behind < bulk.count / 2,
                    "darko bytes waited behind \(behind) bulk bytes: bulk must not be at Control priority")
            #expect(waitUntil(30) { client.bulkCount == bulk.count })
            #expect(client.bulk == bulk)
        }
    }

    /// A viewer that never sets `onDarkoBulkStream` (stock-like) still reads
    /// the bulk stream, returning its flow-control credit: control, video and
    /// the darko stream keep flowing past megabytes of bulk bytes.
    @Test(arguments: [2 << 20, 80 << 20])
    func viewerIgnoringBulkStillDrains(bytes: Int) throws {
        let host = Received(), client = Received()
        try withSession(host: host, client: client, darkoOnClient: false, bulkOnClient: false) { s in
            s.host.sendControl(Data("hello".utf8))
            #expect(waitUntil(5) { client.control.count == 5 })
            let chunk = Data(repeating: 0x5B, count: 1 << 20)
            for _ in 0..<(bytes >> 20) { s.host.sendDarkoBulkStream(chunk) }
            s.host.sendDarkoStream(Data(repeating: 0x5A, count: 1 << 20))
            // Past the connection's 64 MB window, video would stall unless
            // the bulk bytes were read.
            let tail = Data(repeating: 0xC3, count: 300_000)
            s.host.sendVideo(tail)
            s.host.sendControl(Data("after".utf8))
            #expect(waitUntil(30) { client.video == tail && client.control.count == 10 },
                    "video and control must flow past an ignored bulk stream")
            #expect(client.bulkCount == 0 && client.bulkResets == 0)
        }
    }

    /// Losing the bulk stream resets bulk only (a late handler set with
    /// `setOnDarkoBulkStreamReset` fires); the darko stream carries on, and
    /// bulk reopens on the next send — at most `maxDarkoBulkStreams` times.
    @Test func lostBulkStreamReopensUpToTheCapAndLeavesDarkoAlone() throws {
        let host = Received(), client = Received(), late = Received()
        try withSession(host: host, client: client) { s in
            s.host.setOnDarkoBulkStreamReset { late.bulkReset() }
            let darkoFirst = Data(repeating: 0x11, count: 30_000)
            s.host.sendDarkoStream(darkoFirst)
            for n in 1...QUICTransport.maxDarkoBulkStreams {
                let piece = Data([UInt8(n), 0xEE])
                s.host.sendDarkoBulkStream(piece)
                #expect(waitUntil(5) { client.bulk.suffix(2) == piece }, "bulk stream \(n) must be adopted")
                s.host.testKillDarkoBulkStream()
                #expect(waitUntil(5) { late.bulkResets == n && client.bulkResets >= n })
            }
            #expect(host.bulkResets == 0, "the late handler replaced the first")
            s.host.sendDarkoBulkStream(Data([0xFF, 0xFF]))
            let darkoSecond = Data(repeating: 0x22, count: 40_000)
            s.host.sendDarkoStream(darkoSecond)
            #expect(waitUntil(5) { client.darko.count == darkoFirst.count + darkoSecond.count })
            #expect(client.darko == darkoFirst + darkoSecond)
            #expect(client.darkoResets == 0 && host.darkoResets == 0, "the darko stream must survive")
            usleep(200_000)
            #expect(client.bulk.suffix(2) != Data([0xFF, 0xFF]), "no bulk stream past the cap")
        }
    }

    // MARK: - Audio backlog cap

    /// `sendDarkoStream(_:maxUnsentBytes:)`: under the cap a send goes out;
    /// with a backlog past it (a stalled link), each send is dropped whole —
    /// nothing of it reaches the viewer — until the backlog drains.
    @Test func cappedSendDropsWholeMessagesPastTheBacklog() throws {
        let cap = QUICTransport.defaultDarkoAudioMaxUnsentBytes
        let host = Received(), client = Received()
        try withSession(host: host, client: client) { s in
            let first = Data([0x01, 0xAA])
            #expect(s.host.sendDarkoStream(first, maxUnsentBytes: cap))
            #expect(waitUntil(5) { client.darko == first })
            #expect(waitUntil(5) { s.host.darkoStreamBacklogBytes == 0 })

            // Megabytes queued ahead of the audio, as a stall leaves them.
            let backlog = Data(repeating: 0x5A, count: 4 << 20)
            s.host.sendDarkoStream(backlog)
            #expect(s.host.darkoStreamBacklogBytes > cap)
            let dropped = (0..<10).filter { n in
                !s.host.sendDarkoStream(Data([0x02, UInt8(n)]), maxUnsentBytes: cap)
            }.count
            #expect(dropped == 10, "every send past the cap must be dropped")

            #expect(waitUntil(20) { s.host.darkoStreamBacklogBytes == 0 }, "the backlog must drain")
            let after = Data([0x03, 0xBB])
            #expect(s.host.sendDarkoStream(after, maxUnsentBytes: cap))
            #expect(waitUntil(10) { client.darko.count >= first.count + backlog.count + after.count })
            #expect(client.darko == first + backlog + after, "a dropped send leaves no bytes behind")
            #expect(client.darkoResets == 0 && host.darkoResets == 0)
        }
    }
}
