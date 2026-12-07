import Foundation
import Testing
import GlassActWire
import GlassActCodec
@testable import GlassActCore
import GlassActTransport
import GlassActTestSupport

/// The thin-link settle budget (Wave 10A, A/B `HostEngine.thinLinkSettleBudget`, off by default;
/// §4.6 "Thin-link settle budget"). Live on an iPhone hotspot the tile governor paced a
/// dissolve's repaint at twice what the viewer measured the link to carry, input and video
/// queued behind it, and a region re-formed ~2 s later with the repaint still in flight.
///
/// The rig: a 4 Mbit/s bottleneck with 200 ms of buffer, the governor capped at 1 MB/s (it
/// adapts under that, ~0.3–0.6 MB/s here, above the budget's 0.275 MB/s), and the link's capacity
/// as the viewer's RECEIVED reports give it (`LinkEstimate`): seeded as one queued second at the
/// bottleneck's rate, which a longer queued stretch reads too (a 1024×768 cold start measured
/// 0.49–0.50 MB/s on this rig; this smaller screen's is too short to). The screen is noise in the low three bits of every byte: lossless
/// tiles are expensive (a dissolve's repaint takes seconds at the link's rate) while the mock
/// video encoder, which drops those bits, codes it to almost nothing. Every test past the setup
/// drives explicit dirty rects; the still screen sends no captures, only the app's drain ticks,
/// here with no rects at all (only owed tiles are candidates; see StrandedTileTests) — except
/// where a test drives them as the app does, a full scan (`dirtyRects` nil), which it says.
@Suite struct ThinLinkSettleBudgetTests {
    /// 768×512: 12 × 8 = 96 tiles.
    static let width = 768, height = 512, cols = 12, rows = 8
    static let linkRate = 500_000
    static let thin = InProcLink.Bottleneck(bytesPerSecond: linkRate, bufferBytes: linkRate / 5)
    static let full = DirtyRect(x: 0, y: 0, width: 768, height: 512)
    /// Tiles 3–8 × 1–6: 36 tiles, enough to form a region.
    static let box = DirtyRect(x: 192, y: 64, width: 384, height: 384)

    /// Noise in the low three bits of every byte of `r`.
    static func noise(_ h: Harness, _ r: DirtyRect, _ rng: inout SplitMix64) {
        let w = h.frame.width
        h.frame.bytes.withUnsafeMutableBytes { buf in
            let p = buf.bindMemory(to: UInt8.self)
            for y in r.y..<(r.y + r.height) {
                var o = (y * w + r.x) * 4
                let end = o + r.width * 4
                while o < end {
                    var v = rng.next()
                    for _ in 0..<8 where o < end {
                        p[o] = 0x80 | UInt8(truncatingIfNeeded: v & 7)
                        v >>= 3
                        o += 1
                    }
                }
            }
        }
    }

    /// One tile filled with a single colour (a keystroke: tiny on the wire).
    static func solid(_ h: Harness, tile idx: Int, value: UInt8) -> DirtyRect {
        let w = h.frame.width
        let (x, y, tw, th) = TileGrid(width: w, height: h.frame.height).rect(of: idx)
        for r in 0..<th {
            let o = ((y + r) * w + x) * 4
            for i in 0..<(tw * 4) { h.frame.bytes[o + i] = value }
        }
        return DirtyRect(x: x, y: y, width: tw, height: th)
    }

    /// A session on the thin link (`thin` true, else no bottleneck at all), the toggle as given:
    /// the cold start's region has dissolved, its repaint has landed (the link measured meanwhile)
    /// and the next region's quiet limit is back at 2.1 s.
    func session(seed: UInt64, on: Bool, thin: Bool = true) -> (Harness, SplitMix64) {
        var rng = SplitMix64(seed: seed)
        let h = Harness(width: Self.width, height: Self.height, video: true, fastLink: true)
        if thin { h.link.bottleneck = Self.thin }
        h.host.rateLimit = .capped(bytesPerSecond: 1_000_000)
        h.host.thinLinkSettleBudget = on
        Self.noise(h, Self.full, &rng)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 60_000), "setup: the cold start settles")
        h.run(untilUS: h.now + 2_500_000)
        #expect(h.canvasMatchesFrame(), "setup: exact")
        if thin { seedCapacity(h, bytesPerSecond: Self.linkRate) }
        return (h, rng)
    }

    /// The viewer reported two seconds queued at both ends delivering `bytesPerSecond` (three
    /// RECEIVED a second apart, `LinkEstimate.noteReceived`): two capacity readings
    /// (`thinLinkMinReadings`), fresh for 10 s and the newest for 60. Their counters are past
    /// any real report's, so the viewer's next report starts the span ring over instead of
    /// measuring a span from these.
    func seedCapacity(_ h: Harness, bytesPerSecond: Int) {
        let base: UInt64 = 1 << 50
        for k: UInt64 in 0...2 {
            h.host.linkEstimate.noteReceived(bytes: base + k * UInt64(bytesPerSecond), viewerTUS: base + k * 1_000_000,
                                             nowUS: h.now, queued: true)
        }
    }

    /// The viewer's pointer moves to (`x`, `y`) (canvas pixels).
    func pointer(_ h: Harness, x: Int, y: Int) {
        h.viewer.sendInput(kind: 1, x: x, y: y, a: 0, b: 0)
        h.run(untilUS: h.now + 1_000)
    }

    /// The whole screen moves for `ticks` captures 20 ms apart (a region forms), ending on the last.
    func move(_ h: Harness, _ rng: inout SplitMix64, area: DirtyRect = full, ticks: Int = 60) {
        for k in 0..<ticks {
            if k > 0 { h.run(untilUS: h.now + 20_000) }
            Self.noise(h, area, &rng)
            h.encodeFrame(dirtyRects: [area])
        }
    }

    /// A still screen as the Host app drives it: `tick` every millisecond and, at ~30 Hz while the
    /// engine has work, a drain tick on the last frame with `rects` (the app's: nil, a full scan).
    /// `each` runs after every millisecond with the milliseconds driven.
    func driveStill(_ h: Harness, ms: Int, rects: [DirtyRect]? = [], each: ((Int) -> Void)? = nil) {
        var sinceDrain = 33
        for m in 1...ms {
            h.run(untilUS: h.now + 1_000)
            sinceDrain += 1
            if sinceDrain >= 33, h.host.pendingRepaintTiles > 0 || h.host.openBatchCount > 0
                || h.host.stats.lastTickQualifiedTiles > 0 {
                h.encodeFrame(dirtyRects: rects)
                sinceDrain = 0
            }
            each?(m)
        }
    }

    /// Still screen (drain ticks with `rects`) until `done` holds, at most `ms`; how long it took
    /// (nil: never).
    @discardableResult
    func driveStill(_ h: Harness, upTo ms: Int, rects: [DirtyRect]? = [], until done: () -> Bool) -> Int? {
        var sinceDrain = 33
        for m in 1...ms {
            h.run(untilUS: h.now + 1_000)
            sinceDrain += 1
            if sinceDrain >= 33, h.host.pendingRepaintTiles > 0 || h.host.openBatchCount > 0
                || h.host.stats.lastTickQualifiedTiles > 0 {
                h.encodeFrame(dirtyRects: rects)
                sinceDrain = 0
            }
            if done() { return m }
        }
        return nil
    }

    /// Still screen until exact (at most `ms`), drain ticks only; how long it took (nil: never).
    func untilExact(_ h: Harness, ms: Int, rects: [DirtyRect]? = []) -> Int? {
        var m = 0
        return driveStill(h, upTo: ms, rects: rects) {
            m += 1
            return m % 50 == 0 && h.host.activeVideoRegionCount == 0 && h.host.pendingRepaintTiles == 0
                && h.host.openBatchCount == 0 && h.canvasMatchesFrame()
        }
    }

    /// Off, the engine is today's: a session's bytes, tiles, batches, frames, regions, repaint,
    /// governor deferrals and handoffs, as the build before the toggle (0fb9c8f) ran the same
    /// steps (recorded there, these tests' off arms with the toggle lines left out). A deliberate
    /// change to the off engine re-records them.
    static let today: [String: [Int]] = [
        "repaint": [2_600_915, 2_032_426, 326, 44, 59, 568_489, 2, 2, 38, 663, 142, 0],
        "order": [2_600_605, 2_032_116, 320, 38, 59, 568_489, 2, 2, 129, 663, 56, 0],
        "reform": [2_978_534, 2_400_358, 378, 50, 60, 578_176, 3, 3, 38, 773, 178, 0],
    ]
    func expectToday(_ h: Harness, _ name: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let s = h.host.stats
        let got = [s.bytesOut, s.tileBytesOut, s.tilesSent, s.batchesSent, s.videoFramesSent, s.videoBytesSent,
                   s.videoRegionsFormed, s.videoRegionsDissolved, s.videoDissolveRepaintTiles,
                   s.governorDeferredTiles, s.overlayHandoffRecords, s.overlayHandoffReveals]
        print("TODAY \(name) \(got)")
        #expect(got == Self.today[name], "\(name): \(got)", sourceLocation: sourceLocation)
    }

    // MARK: - The toggle

    /// Off by default (the parent decides after the benches), named as documented, in the Host's
    /// `experiments` line, and read by the engine when it is made.
    @Test func theToggleIsAnOffByDefaultHostExperiment() {
        let toggle = RuntimeToggle.hostThinLinkSettleBudget
        #expect(toggle.defaultsKey == "glassact.host.thinLinkSettleBudget")
        #expect(toggle.environmentVariable == "GLASSACT_HOST_THIN_LINK_SETTLE_BUDGET")
        #expect(!toggle.defaultOn)
        #expect(RuntimeToggle.hostExperiments.contains(toggle))
        #expect(RuntimeToggle.logLine(RuntimeToggle.hostExperiments).contains("glassact.host.thinLinkSettleBudget="))
        let (host, _) = makeRunningHost(width: 128, height: 128)
        #expect(host.thinLinkSettleBudget == toggle.isOn, "the engine reads it when it is made")
    }

    // MARK: - The background budget

    /// The budget's gates: a capacity reading whose share is under the governor's rate (else
    /// nothing changes), and input or video within the last 2 s (else an idle screen's repaint
    /// goes at the governor's rate). A settle is costed at the lower of the two rates.
    @Test func theBudgetPacesOnlyOnAThinLinkWhileInputOrVideoIsRecent() throws {
        let (h, _) = session(seed: 10_001, on: true)
        h.encodeFrame(dirtyRects: []) // (the engine reads the link at its encode tick's time)
        let governor = h.host.governor.rate(h.host.rateLimit)
        let cap = Int(Double(h.host.linkCapacityBytesPerSecond) * HostEngine.thinLinkBackgroundShare)
        #expect(cap > 0 && cap < governor, "setup: thin, \(cap) under the governor's \(governor)")
        #expect(h.host.thinLinkCapRate() == cap)
        #expect(h.host.settleCostInputs().tileRate == cap, "a settle is costed at the budget's rate")

        let now = h.now
        let capacity = try #require(h.host.thinLinkCapacity())
        h.host.lastInputUS = 0
        h.host.lastDissolveUS = now - HostEngine.thinLinkActivityWindowUS
        h.host.thinBudgetRefillUS = 0 // (not pacing: an idle screen's repaint isn't relaxed, it's free)
        #expect(h.host.thinLinkBudgetRate(capacity: capacity, nowUS: now) == nil, "nothing recent: not paced")
        h.host.lastInputUS = now - HostEngine.thinLinkActivityWindowUS + 1
        #expect(h.host.thinLinkBudgetRate(capacity: capacity, nowUS: now) == cap, "input 2 s ago: paced")
        h.host.lastInputUS = 0
        h.host.lastDissolveUS = now - 1_000
        #expect(h.host.thinLinkBudgetRate(capacity: capacity, nowUS: now) == cap, "a region dissolved just now: paced")
        #expect(h.host.thinLinkBudgetRate(capacity: nil, nowUS: now) == nil, "not thin: not paced")

        h.host.thinLinkSettleBudget = false
        #expect(h.host.thinLinkCapRate() == nil, "off: nothing")
        #expect(h.host.settleCostInputs().tileRate == governor, "off: costed at the governor's rate")
        h.host.thinLinkSettleBudget = true
        h.host.rateLimit = .capped(bytesPerSecond: cap) // the governor at or under the share
        #expect(h.host.thinLinkCapRate() == nil, "a governor under the share: nothing")
    }

    /// Motion stops with the pointer and keys active: the still region's handoff records, then its
    /// dissolve's repaint. On, every second of it carries at most ~60 % of the link (the budget's
    /// 55 %, a tenth of a second's burst and record overhead), the bottleneck's queue stays short,
    /// and each keystroke's tile goes on the tick that captures it and lands within a few tens of
    /// ms; the repaint still finishes, byte-exact, and the idle session then sends nothing. Off,
    /// as today: the repaint runs at the governor's rate, past the link, behind a standing queue.
    @Test(arguments: [true, false])
    func theRepaintLeavesTheLinkRoomForInput(on: Bool) {
        var (h, rng) = session(seed: 10_101, on: on)
        let capacity = h.host.linkEstimate.capacityBytesPerSecond(nowUS: h.now)
        #expect(capacity > Self.linkRate * 9 / 10 && capacity <= Self.linkRate * 21 / 20, "setup: measured \(capacity)")
        pointer(h, x: 20, y: 20)
        move(h, &rng)
        #expect(h.host.activeVideoRegionCount == 1, "setup: a region carries the motion")
        let tileBytes = h.host.stats.tileBytesOut, dissolved = h.host.stats.videoRegionsDissolved
        var windows: [Int] = [], windowStart = tileBytes
        var worstBacklogUS: UInt64 = 0, backlogTrace: [Int] = []
        var keyLatenciesMS: [Int] = [], keysSentOnTheirTick = 0, keys = 0
        var pendingKey: (idx: Int, atMS: Int)?
        var dissolvedAtMS: Int?
        let grid = TileGrid(width: Self.width, height: Self.height)
        driveStill(h, ms: 6_000) { ms in
            if dissolvedAtMS == nil, h.host.stats.videoRegionsDissolved > dissolved { dissolvedAtMS = ms }
            // (from 1 s, when the background work starts: the motion's own queue has drained)
            if ms >= 1_000 { worstBacklogUS = max(worstBacklogUS, h.link.bottleneckBacklogUS) }
            if ms % 250 == 0 { backlogTrace.append(Int(h.link.bottleneckBacklogUS / 1000)) }
            if ms % 250 == 0 { h.viewer.sendInput(kind: 1, x: 20 + ms / 100, y: 20, a: 0, b: 0) }
            // A keystroke every 500 ms once the region has gone (inside it, video carries them).
            if let d = dissolvedAtMS, ms > d, (ms - d) % 500 == 250, keys < 6 {
                let idx = (Self.rows - 1) * Self.cols + 2 * keys // the bottom row, far from the pointer
                h.viewer.sendInput(kind: 5, x: 0, y: 0, a: 4, b: 0)
                h.run(untilUS: h.now + 1_000)
                let rect = Self.solid(h, tile: idx, value: UInt8(16 + keys))
                h.encodeFrame(dirtyRects: [rect])
                let sent = XXH64.hash(h.frame.tightTile(idx))
                if h.host.ledger[idx].inflightHash == sent { keysSentOnTheirTick += 1 }
                pendingKey = (idx, ms)
                keys += 1
            }
            if let key = pendingKey, canvasTileMatches(h, key.idx, grid: grid) {
                keyLatenciesMS.append(ms - key.atMS)
                pendingKey = nil
            }
            if ms % 1_000 == 0 {
                windows.append(h.host.stats.tileBytesOut - windowStart)
                windowStart = h.host.stats.tileBytesOut
            }
        }
        #expect(dissolvedAtMS != nil, "the region dissolved at its quiet limit")
        #expect(keys == 6 && keyLatenciesMS.count == 6, "every keystroke landed: \(keyLatenciesMS)")
        let busy = windows.filter { $0 > 50_000 } // the seconds the repaint ran
        #expect(busy.count >= 2, "setup: a repaint of seconds: \(windows)")
        let limit = Self.linkRate * 3 / 5
        if on {
            #expect(busy.allSatisfy { $0 <= limit }, "≤ 60 % of the link a second: \(windows)")
            // (one tick's owed batch, ~20 KB, is 40 ms of the link: under the governor's 60 ms
            // building-queue mark, never a standing queue)
            #expect(worstBacklogUS < 60_000, "the bottleneck's queue stays short: \(worstBacklogUS / 1000) ms")
            #expect(keysSentOnTheirTick == 6, "each keystroke's tile goes on its own tick")
            #expect(keyLatenciesMS.allSatisfy { $0 <= 40 }, "keystrokes land promptly: \(keyLatenciesMS) ms")
            #expect(h.host.stats.thinLinkDeferredTiles > 0 && h.host.stats.thinLinkBackgroundBytes > 0)
            #expect(h.host.stats.thinLinkCostlyDissolves == 1)
        } else {
            #expect(busy.contains { $0 > limit }, "the governor's pace runs past the link: \(windows)")
            #expect(worstBacklogUS >= 100_000, "a standing queue: \(worstBacklogUS / 1000) ms")
            #expect(h.host.stats.thinLinkDeferredTiles == 0 && h.host.stats.thinLinkBackgroundBytes == 0)
            #expect(h.host.stats.thinLinkCostlyDissolves == 0 && h.host.stats.thinLinkReformsHeld == 0)
        }
        print("thin budget \(on ? "on" : "off"): windows \(windows) worst backlog \(worstBacklogUS / 1000) ms "
              + "keys \(keyLatenciesMS) ms on-tick \(keysSentOnTheirTick) backlog/250ms \(backlogTrace)")

        // Converges byte-exact, then idles at zero bytes (INV-10).
        #expect(untilExact(h, ms: 15_000) != nil, "the repaint converges")
        #expect(h.canvasMatchesFrame())
        let idle = h.host.stats.bytesOut
        driveStill(h, ms: 3_000)
        #expect(h.host.stats.bytesOut == idle, "an idle session sends nothing")
        if !on { expectToday(h, "repaint") }
    }

    /// Fresh damage never waits on the budget, even on a tile still owed as the dissolve's repaint
    /// and on a tick whose background bucket a drain tick just spent: the keystroke's tile goes
    /// on the tick that captures it while that tick's repaint tiles wait.
    @Test func freshTilesNeverWaitOnTheBudget() {
        var (h, rng) = session(seed: 10_601, on: true)
        pointer(h, x: 20, y: 20)
        move(h, &rng)
        let dissolved = h.host.stats.videoRegionsDissolved
        driveStill(h, upTo: 4_000) { h.host.stats.videoRegionsDissolved > dissolved }
        #expect(h.host.stats.thinLinkCostlyDissolves == 1, "setup: a costly dissolve, its repaint paced")
        var checked = 0
        for k in 0..<6 {
            driveStill(h, ms: 40)
            h.viewer.sendInput(kind: 5, x: 0, y: 0, a: 4, b: 0)
            h.run(untilUS: h.now + 1_000)
            h.encodeFrame(dirtyRects: []) // a drain tick: the bucket spent on the repaint
            // (and the batch limit open: with two batches out INV-4 skips the tick whole)
            guard h.host.thinBudgetRefillUS != 0, h.host.thinBudgetTokens <= 0, h.host.openBatchCount < 2 else { continue }
            // A tile of the repaint not yet sent, far from the pointer (the bottom row).
            guard let idx = (0..<Self.cols).map({ (Self.rows - 1) * Self.cols + $0 })
                .first(where: { h.host.thinBackground[$0] && h.host.ledger[$0].inflightSeq == 0 }) else { break }
            let deferred = h.host.stats.thinLinkDeferredTiles
            let rect = Self.solid(h, tile: idx, value: UInt8(40 + k))
            h.encodeFrame(dirtyRects: [rect])
            #expect(h.host.ledger[idx].inflightHash == XXH64.hash(h.frame.tightTile(idx)),
                    "keystroke \(k): its tile went on its own tick")
            #expect(h.host.stats.thinLinkDeferredTiles > deferred, "…while that tick's repaint waited")
            checked += 1
        }
        #expect(checked >= 3, "setup: keystrokes on spent buckets: \(checked)")
        #expect(untilExact(h, ms: 15_000) != nil, "the repaint converges")
    }

    func canvasTileMatches(_ h: Harness, _ idx: Int, grid: TileGrid) -> Bool {
        canvasTile(h.viewer, idx) == h.frame.tightTile(idx)
    }

    // MARK: - Nearest the pointer first

    /// The dissolve's repaint, with no handoff before it (records off: `handoffStillUS` past the
    /// quiet limit; the fast focus settle off, so its timing gate never engages), the pointer held
    /// on one tile (a move there every 500 ms: parked 3 s, it gives way to the latest change,
    /// `aParkedPointerGivesWayToTheTyping`): on, every tile's first send goes by distance from the
    /// pointer, nearest first; off, as today, the rotor's raster order.
    @Test(arguments: [true, false])
    func theDissolveRepaintGoesNearestThePointerFirst(on: Bool) {
        var (h, rng) = session(seed: 10_201, on: on)
        h.host.fastFocusSettle = false
        h.host.handoffStillUS = 60_000_000
        let focus = (col: 10, row: 6)
        pointer(h, x: focus.col * 64 + 10, y: focus.row * 64 + 30)
        move(h, &rng)
        let dissolved = h.host.stats.videoRegionsDissolved
        // (the seq before the millisecond that saw the dissolve: its drain tick may already have
        // sent the repaint's first batch)
        var seqAtDissolve: UInt32?, seqBefore = h.host.currentFrameSeq
        var firstSeq: [Int: UInt32] = [:]
        driveStill(h, ms: 8_000) { ms in
            defer { seqBefore = h.host.currentFrameSeq }
            if ms % 500 == 0 { h.viewer.sendInput(kind: 1, x: focus.col * 64 + 10, y: focus.row * 64 + 30, a: 0, b: 0) }
            if seqAtDissolve == nil, h.host.stats.videoRegionsDissolved > dissolved {
                seqAtDissolve = seqBefore
            }
            guard let start = seqAtDissolve else { return }
            for idx in 0..<(Self.cols * Self.rows) where firstSeq[idx] == nil {
                let seq = h.host.ledger[idx].inflightSeq
                if seq != 0, seq >= start { firstSeq[idx] = seq }
            }
        }
        #expect(seqAtDissolve != nil, "setup: the region dissolved")
        #expect(firstSeq.count >= Self.cols * Self.rows * 9 / 10, "setup: the repaint went: \(firstSeq.count) tiles")
        func d2(_ idx: Int) -> Int {
            let dc = idx % Self.cols - focus.col, dr = idx / Self.cols - focus.row
            return dc * dc + dr * dr
        }
        var inversions = 0
        for (a, sa) in firstSeq {
            for (b, sb) in firstSeq where d2(a) < d2(b) && sa > sb { inversions += 1 }
        }
        let firstBatch = firstSeq.values.min() ?? 0
        let firstTiles = firstSeq.filter { $0.value == firstBatch }.map { d2($0.key) }
        if on {
            #expect(inversions == 0, "\(inversions) pairs went farther-first")
            #expect(firstTiles.contains(0), "the first batch carries the pointer's tile: d² \(firstTiles.sorted())")
        } else {
            #expect(inversions > 0, "today's order isn't by distance")
        }
        #expect(untilExact(h, ms: 15_000) != nil, "the repaint converges")
        if !on { expectToday(h, "order") }
    }

    // MARK: - The re-form hold

    /// Motion comes back 200 ms after a costly dissolve, its repaint unconfirmed: on, no region
    /// forms for 3 s of engine time (the motion goes by lossless tiles), then one forms on the
    /// next churning tick, with the usual quiet limit (past the re-form window, not a quick
    /// re-form); off, as today, the region re-forms at once. Either way the screen converges byte-exact once the motion stops.
    @Test(arguments: [true, false])
    func aCostlyDissolveHoldsTheReformForThreeSeconds(on: Bool) {
        var (h, rng) = session(seed: 10_301, on: on)
        pointer(h, x: 500, y: 400)
        move(h, &rng)
        let dissolved = h.host.stats.videoRegionsDissolved
        driveStill(h, upTo: 4_000) {
            h.host.stats.videoRegionsDissolved > dissolved && h.host.lastDissolveUS + 200_000 <= h.now
        }
        // Motion again: the box, 200 ms after the dissolve.
        #expect(h.host.stats.videoRegionsDissolved == dissolved + 1, "setup: the region dissolved")
        let dissolveUS = h.host.lastDissolveUS
        let formed = h.host.stats.videoRegionsFormed
        var reformedAfterUS: UInt64?
        for k in 0..<250 where reformedAfterUS == nil { // 5 s at 50 Hz
            if k % 12 == 0 { h.viewer.sendInput(kind: 1, x: 500 + k, y: 400, a: 0, b: 0) }
            Self.noise(h, Self.box, &rng)
            h.encodeFrame(dirtyRects: [Self.box])
            if h.host.stats.videoRegionsFormed > formed { reformedAfterUS = h.now - dissolveUS }
            h.run(untilUS: h.now + 20_000)
        }
        if on {
            #expect(h.host.stats.thinLinkCostlyDissolves == 1, "the dissolve was costly on the thin link")
            #expect((3_000_000...3_200_000).contains(reformedAfterUS ?? 0),
                    "re-formed \(reformedAfterUS.map { "\($0 / 1000)" } ?? "never") ms after the dissolve")
            #expect(h.host.stats.thinLinkReformsHeld == 1, "one hold, however many ticks it held")
            #expect(h.host.stats.thinLinkHoldsBroken == 0, "36 tiles a tick isn't heavy motion")
            #expect(h.host.regionQuietLimit == HostEngine.videoQuietTicksLimit, "past the re-form window: not quick")
        } else {
            #expect((reformedAfterUS ?? .max) < 400_000,
                    "re-formed \(reformedAfterUS.map { "\($0 / 1000)" } ?? "never") ms after the dissolve")
            #expect(h.host.stats.thinLinkReformsHeld == 0)
        }
        #expect(untilExact(h, ms: 20_000) != nil, "converges once the motion stops")
        if !on { expectToday(h, "reform") }
    }

    /// The hold ends as soon as the dissolve's repaint is confirmed: motion past that (here, the
    /// repaint confirmed before the motion comes back) forms a region as before.
    @Test func theHoldEndsOnceTheRepaintLands() {
        var (h, rng) = session(seed: 10_401, on: true)
        h.host.fastFocusSettle = false
        h.host.handoffStillUS = 60_000_000 // (no records: the box's whole repaint follows the dissolve)
        pointer(h, x: 500, y: 400)
        move(h, &rng, area: Self.box)
        let dissolved = h.host.stats.videoRegionsDissolved
        driveStill(h, upTo: 8_000) {
            h.host.stats.videoRegionsDissolved > dissolved && h.host.thinBackgroundCount == 0
        }
        #expect(h.host.stats.thinLinkCostlyDissolves == 1, "setup: a costly dissolve")
        #expect(h.host.thinBackgroundCount == 0, "setup: its repaint landed")
        h.run(untilUS: h.now + 20_000)
        #expect(h.now < h.host.lastDissolveUS + HostEngine.thinLinkReformHoldUS, "setup: inside the window")
        let formed = h.host.stats.videoRegionsFormed
        for _ in 0..<5 where h.host.stats.videoRegionsFormed == formed {
            Self.noise(h, Self.box, &rng)
            h.encodeFrame(dirtyRects: [Self.box])
            h.run(untilUS: h.now + 20_000)
        }
        #expect(h.host.stats.videoRegionsFormed == formed + 1, "nothing left to hold for: it forms")
        #expect(h.host.stats.thinLinkReformsHeld == 0)
    }

    // MARK: - The app's full-scan drain

    /// The Host app drains a still screen with full scans (`dirtyRects` nil,
    /// `HostController.drainPendingWhileStatic`; the bench's drain too), and a capture without
    /// rects is one: every tile a candidate, all of them fresh. The repaint's tiles haven't changed
    /// since they were last observed: still background, under the budget (each second ≤ 60 % of
    /// the link, the bottleneck's queue short), not fresh tiles at the governor's rate. A
    /// keystroke's tile, found by the same full scan, changed: fresh, on its own tick, landing
    /// promptly. The screen converges byte-exact.
    ///
    /// The same with an explicit full-screen damage rect (ScreenCaptureKit reports one for a whole-
    /// screen change, a keystroke among it): the rect's unchanged background tiles stay background.
    @Test(arguments: [false, true])
    func theAppsFullScanDrainKeepsTheRepaintUnderTheBudget(explicitFullRect: Bool) {
        let rects: [DirtyRect]? = explicitFullRect ? [DirtyRect(x: 0, y: 0, width: Self.width, height: Self.height)] : nil
        var (h, rng) = session(seed: 10_701, on: true)
        pointer(h, x: 20, y: 20)
        move(h, &rng)
        #expect(h.host.activeVideoRegionCount == 1, "setup: a region carries the motion")
        let dissolved = h.host.stats.videoRegionsDissolved
        var windows: [Int] = [], windowStart = h.host.stats.tileBytesOut
        var worstBacklogUS: UInt64 = 0
        var keyLatenciesMS: [Int] = [], keysSentOnTheirTick = 0, keys = 0
        var pendingKey: (idx: Int, atMS: Int)?
        var dissolvedAtMS: Int?
        let grid = TileGrid(width: Self.width, height: Self.height)
        driveStill(h, ms: 6_000, rects: rects) { ms in
            if dissolvedAtMS == nil, h.host.stats.videoRegionsDissolved > dissolved { dissolvedAtMS = ms }
            if ms >= 1_000 { worstBacklogUS = max(worstBacklogUS, h.link.bottleneckBacklogUS) }
            if ms % 250 == 0 { h.viewer.sendInput(kind: 1, x: 20 + ms / 100, y: 20, a: 0, b: 0) }
            if let d = dissolvedAtMS, ms > d, (ms - d) % 500 == 250, keys < 6 {
                let idx = (Self.rows - 1) * Self.cols + 2 * keys // the bottom row, far from the pointer
                h.viewer.sendInput(kind: 5, x: 0, y: 0, a: 4, b: 0)
                h.run(untilUS: h.now + 1_000)
                _ = Self.solid(h, tile: idx, value: UInt8(16 + keys))
                h.encodeFrame(dirtyRects: rects) // (a capture without rects, or a full-screen one: the scan finds it)
                if h.host.ledger[idx].inflightHash == XXH64.hash(h.frame.tightTile(idx)) { keysSentOnTheirTick += 1 }
                pendingKey = (idx, ms)
                keys += 1
            }
            if let key = pendingKey, canvasTileMatches(h, key.idx, grid: grid) {
                keyLatenciesMS.append(ms - key.atMS)
                pendingKey = nil
            }
            if ms % 1_000 == 0 {
                windows.append(h.host.stats.tileBytesOut - windowStart)
                windowStart = h.host.stats.tileBytesOut
            }
        }
        print("thin budget full-scan drain (explicit \(explicitFullRect)): windows \(windows) worst backlog \(worstBacklogUS / 1000) ms "
              + "keys \(keyLatenciesMS) ms on-tick \(keysSentOnTheirTick) deferred \(h.host.stats.thinLinkDeferredTiles)")
        #expect(dissolvedAtMS != nil, "setup: the region dissolved")
        let busy = windows.filter { $0 > 50_000 }
        #expect(busy.count >= 2, "setup: a repaint of seconds: \(windows)")
        #expect(busy.allSatisfy { $0 <= Self.linkRate * 3 / 5 }, "≤ 60 % of the link a second: \(windows)")
        #expect(worstBacklogUS < 60_000, "the bottleneck's queue stays short: \(worstBacklogUS / 1000) ms")
        #expect(h.host.stats.thinLinkDeferredTiles > 0, "the full scans' repaint waited on the budget")
        #expect(keys == 6 && keysSentOnTheirTick == 6, "each keystroke's tile goes on its own tick: \(keysSentOnTheirTick)")
        #expect(keyLatenciesMS.count == 6 && keyLatenciesMS.allSatisfy { $0 <= 40 }, "keystrokes land promptly: \(keyLatenciesMS) ms")
        #expect(untilExact(h, ms: 15_000, rects: rects) != nil, "the repaint converges")
        #expect(h.canvasMatchesFrame())
    }

    /// The full scan's split, alone: of a tick's fresh candidates, the dissolve's repaint tiles
    /// whose hash is the one last observed (or never observed) and every handoff record (its
    /// baseline is from before the region formed) move behind the rest, which keep their order; a
    /// repaint tile that changed (typing into it) stays fresh.
    @Test func aFullScanMovesOnlyUnchangedBackgroundTilesToTheOwedPass() {
        let (host, _) = makeRunningHost(width: Self.width, height: Self.height)
        host.thinLinkSettleBudget = true
        // Tiles 0…10 fresh: 2, 5 and 7 a dissolve's repaint (5 never observed, 7 changed since it
        // was observed), 8 and 9 handoff records (9's baseline stale).
        host.worklist = ContiguousArray((0..<11).map { Int32($0) })
        host.hashResults = ContiguousArray((0..<11).map { 100 + UInt64($0) })
        host.worklistFresh = 11
        for idx in [2, 5, 7] {
            host.thinBackground[idx] = true
            host.thinBackgroundCount += 1
        }
        host.handoffDue[8] = true
        host.handoffDue[9] = true
        for idx in 0..<11 where idx != 5 { host.lastObservedHash[idx] = 100 + UInt64(idx) }
        host.lastObservedHash[7] = 1 // (it showed something else last time: changed)
        host.lastObservedHash[9] = 1
        #expect(host.demoteUnchangedThinBackground() == 4)
        #expect(host.worklistFresh == 7)
        #expect(Array(host.worklist[0..<7]) == [0, 1, 3, 4, 6, 7, 10], "the fresh keep their order; 7 changed")
        #expect(Set(host.worklist[7...]) == [2, 5, 8, 9], "unchanged repaint, never observed, handoff records")
        for i in 0..<11 { #expect(host.hashResults[i] == 100 + UInt64(host.worklist[i]), "hashes move with tiles") }
        for idx in [2, 5, 7] { host.clearThinBackground(idx) }
        host.handoffDue[8] = false
        host.handoffDue[9] = false
    }

    /// 1536×896: 24 × 14 = 336 tiles, over `webpTileLimit` when they all change, and a repaint
    /// (~2 MB) that outlasts the 2 s of activity after its dissolve.
    static let bigWidth = 1536, bigHeight = 896, bigCols = 24
    static let bigAll = DirtyRect(x: 0, y: 0, width: bigWidth, height: bigHeight)

    /// A session on the thin link as `session` makes one (the toggle on), on the 1536×896 screen.
    func bigSession(seed: UInt64) -> (Harness, SplitMix64) {
        var rng = SplitMix64(seed: seed)
        let h = Harness(width: Self.bigWidth, height: Self.bigHeight, video: true, fastLink: true)
        h.link.bottleneck = Self.thin
        h.host.rateLimit = .capped(bytesPerSecond: 1_000_000)
        h.host.thinLinkSettleBudget = true
        Self.noise(h, Self.bigAll, &rng)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 90_000), "setup: the cold start settles")
        h.run(untilUS: h.now + 2_500_000)
        #expect(h.canvasMatchesFrame(), "setup: exact")
        seedCapacity(h, bytesPerSecond: Self.linkRate)
        return (h, rng)
    }

    // MARK: - What counts as thin

    /// A host to script the link's readings on: the toggle on, the governor capped at 1 MB/s, and
    /// no RECEIVED reports but the ones scripted.
    func linkHost() -> HostEngine {
        let (host, _) = makeRunningHost(width: Self.width, height: Self.height)
        host.thinLinkSettleBudget = true
        host.rateLimit = .capped(bytesPerSecond: 1_000_000)
        return host
    }

    /// The viewer's side of scripted RECEIVED reports: its byte counter and clock.
    struct ScriptedViewer { var bytes: UInt64 = 1 << 40, tUS: UInt64 = 1 << 40 }

    /// `seconds` of the viewer's reports, every 250 ms, while the link delivers `bitsPerSecond`
    /// (0: idle, no reports), queued at both ends as given; host time `atUS` goes with them, and
    /// the link's room is judged once a second as `tick` does. `each` runs after every second.
    func report(_ host: HostEngine, _ v: inout ScriptedViewer, atUS: inout UInt64, seconds: Int,
                bitsPerSecond: Int, queued: Bool, each: (() -> Void)? = nil) {
        for q in 1...(seconds * 4) {
            atUS += 250_000
            v.tUS += 250_000
            if bitsPerSecond > 0 {
                v.bytes += UInt64(bitsPerSecond / 32)
                host.linkEstimate.noteReceived(bytes: v.bytes, viewerTUS: v.tUS, nowUS: atUS, queued: queued)
            }
            guard q % 4 == 0 else { continue }
            host.lastEncodeNowUS = atUS
            _ = host.linkRoom.noteSecond(
                deliveredBytesPerSecond: host.linkEstimate.deliveredBytesPerSecond(nowUS: atUS),
                recentCapacityBytesPerSecond: host.linkEstimate.recentCapacityBytesPerSecond(nowUS: atUS),
                reports: host.linkReports)
            each?()
        }
    }

    /// A Wi-Fi session's startup stall: its first readings go 2.3–2.9 Mbit/s, queued, then the
    /// link delivers 26.7 Mbit/s for a second (the cold start's burst) and the screen goes quiet.
    /// The minute's peak (`linkCapacityBytesPerSecond`) is the stall's for the next minute, and
    /// alone it read thin; once the link has room, the budget never paces.
    @Test func aWiFiStartupStallIsntAThinLink() {
        let host = linkHost()
        var v = ScriptedViewer(), t: UInt64 = 1_000_000
        for bps in [2_300_000, 2_900_000, 2_600_000] {
            report(host, &v, atUS: &t, seconds: 1, bitsPerSecond: bps, queued: true)
        }
        #expect(!host.linkRoom.hasRoom, "setup: no room yet")
        #expect(host.thinLinkCapacity() != nil, "the stall alone reads thin")
        report(host, &v, atUS: &t, seconds: 1, bitsPerSecond: 26_700_000, queued: false)
        #expect(host.linkRoom.hasRoom, "setup: the burst proves room")
        var thinAt: [Int] = [], stale: [Int] = []
        var second = 0
        report(host, &v, atUS: &t, seconds: 50, bitsPerSecond: 0, queued: false) {
            second += 1
            if host.thinLinkCapacity() != nil { thinAt.append(second) }
            stale.append(host.linkCapacityBytesPerSecond)
        }
        #expect(host.linkRoom.hasRoom, "setup: a quiet screen keeps the room")
        #expect(stale.allSatisfy { $0 >= 2_300_000 / 8 && $0 <= 2_900_000 / 8 * 21 / 20 },
                "setup: the minute's peak is the stall's all along")
        #expect(thinAt.isEmpty, "with room, never thin: \(thinAt)")
    }

    /// One capacity reading isn't enough: the second is.
    @Test func oneCapacityReadingIsntEnough() {
        let host = linkHost()
        let base: UInt64 = 1 << 40
        host.lastEncodeNowUS = 3_000_000
        for k: UInt64 in 0...1 {
            host.linkEstimate.noteReceived(bytes: base + k * 300_000, viewerTUS: base + k * 1_000_000,
                                           nowUS: 1_000_000 + k * 1_000_000, queued: true)
        }
        #expect(host.linkEstimate.queuedSamples == 1, "setup: one reading")
        #expect(host.thinLinkCapacity() == nil)
        host.linkEstimate.noteReceived(bytes: base + 600_000, viewerTUS: base + 2_000_000, nowUS: 3_000_000, queued: true)
        #expect(host.thinLinkCapacity() == 300_000, "two: thin")
    }

    /// A cellular link steps down, 12 → 2 Mbit/s. Once its room is gone (the 10 s the delivered
    /// rate remembers 12 Mbit/s, then 3 thin seconds) the budget works from the link as it is now,
    /// 2 Mbit/s, while the minute's peak still reads 12 (its share, 0.83 MB/s, would pace nothing).
    @Test func aStepDownFollowsTheFreshCapacity() {
        let host = linkHost()
        var v = ScriptedViewer(), t: UInt64 = 1_000_000
        report(host, &v, atUS: &t, seconds: 10, bitsPerSecond: 12_000_000, queued: true)
        #expect(host.linkRoom.hasRoom, "setup: 12 Mbit/s has room")
        var capacities: [Int] = []
        report(host, &v, atUS: &t, seconds: 40, bitsPerSecond: 2_000_000, queued: true) {
            capacities.append(host.thinLinkCapacity() ?? 0)
        }
        #expect(!host.linkRoom.hasRoom, "setup: 2 Mbit/s hasn't")
        #expect(host.linkCapacityBytesPerSecond == 1_500_000, "setup: the minute's peak is still 12 Mbit/s")
        let roomGone = capacities.firstIndex { $0 != 0 } ?? capacities.count
        #expect(roomGone <= 14, "thin \(roomGone + 1) s after the step: \(capacities)")
        #expect(capacities[roomGone...].allSatisfy { $0 == 250_000 }, "the link as it is: \(capacities)")
    }

    /// What the link delivered lately, a lower bound on it, raises a lower capacity reading: 2 s
    /// queued at 2 Mbit/s, then a second's burst at 3 Mbit/s that the host didn't hold back (too
    /// short a clean span to disprove the readings).
    @Test func whatWasDeliveredLatelyRaisesTheReading() {
        let host = linkHost()
        var v = ScriptedViewer(), t: UInt64 = 1_000_000
        report(host, &v, atUS: &t, seconds: 3, bitsPerSecond: 2_000_000, queued: true)
        #expect(host.thinLinkCapacity() == 250_000, "setup: the readings")
        report(host, &v, atUS: &t, seconds: 1, bitsPerSecond: 3_000_000, queued: false)
        #expect(host.linkEstimate.recentCapacityBytesPerSecond(nowUS: t) == 250_000, "setup: the readings stand")
        #expect(host.thinLinkCapacity() == 375_000)
    }

    /// The bucket's rate once activity subsides with a repaint the budget was pacing still
    /// unconfirmed: the share until 2 s after the last input or dissolve, then a ramp over 1.5 s to
    /// 80 % of the link, which stands until the repaint lands. A repaint it wasn't pacing (an idle
    /// screen's) or one that landed: not paced.
    @Test func afterActivityTheBudgetRampsToEightyPercentOfTheLink() {
        let host = linkHost()
        let capacity = 500_000, cap = HostEngine.thinLinkShare(capacity), relaxed = 400_000
        let t0: UInt64 = 10_000_000, window = HostEngine.thinLinkActivityWindowUS, ramp = HostEngine.thinLinkRelaxRampUS
        host.lastInputUS = t0
        host.thinBudgetRefillUS = t0 // (pacing)
        host.thinBackgroundCount = 1 // (a repaint unconfirmed)
        defer { host.thinBackgroundCount = 0 }
        func rate(_ us: UInt64) -> Int? { host.thinLinkBudgetRate(capacity: capacity, nowUS: t0 + us) }
        #expect(rate(window - 1) == cap)
        #expect(rate(window) == cap, "the ramp starts at the share")
        #expect(rate(window + ramp / 3) == cap + (relaxed - cap) / 3)
        #expect(rate(window + ramp) == relaxed)
        #expect(rate(window + 20 * ramp) == relaxed, "and stays there")
        host.lastDissolveUS = t0 + ramp // (a dissolve later than the input: activity until then)
        #expect(rate(window + ramp / 3) == cap)
        host.lastDissolveUS = 0
        host.thinBudgetRefillUS = 0
        #expect(rate(window + ramp) == nil, "a repaint the budget wasn't pacing: the governor's")
        host.thinBudgetRefillUS = t0
        host.thinBackgroundCount = 0
        #expect(rate(window + ramp) == nil, "the repaint landed")
    }

    /// The session goes idle mid-repaint: the last input, then nothing. The budget doesn't let go
    /// at once: its rate ramps to 80 % of the link, keeping its bucket (never restarted until the
    /// repaint lands), so the bottleneck's queue stays short and a click 2.1 s after the last
    /// activity (100 ms after the window) lands promptly. Snapped off at 2 s (the build before),
    /// the governor's rate queued 28 ms ahead of the click and 125 ms at worst.
    @Test func goingIdleMidRepaintRelaxesTheBudget() {
        // The big screen: its repaint outlasts the 2 s of activity after the dissolve.
        var (h, rng) = bigSession(seed: 10_801)
        pointer(h, x: 20, y: 20)
        move(h, &rng, area: Self.bigAll, ticks: 30)
        let dissolved = h.host.stats.videoRegionsDissolved
        driveStill(h, upTo: 4_000) { h.host.stats.videoRegionsDissolved > dissolved }
        #expect(h.host.stats.videoRegionsDissolved == dissolved + 1, "setup: the region dissolved")
        #expect(h.host.stats.thinLinkCostlyDissolves == 1, "setup: a costly repaint")
        let idleAtUS = max(h.host.lastInputUS, h.host.lastDissolveUS) + HostEngine.thinLinkActivityWindowUS
        var worstBacklogUS: UInt64 = 0, restarts = 0, peakRate = 0
        driveStill(h, upTo: 6_000) {
            if h.now >= idleAtUS {
                worstBacklogUS = max(worstBacklogUS, h.link.bottleneckBacklogUS)
                if h.host.thinBudgetRefillUS == 0 && h.host.thinBackgroundCount > 0 { restarts += 1 }
            }
            return h.now >= idleAtUS + 100_000
        }
        #expect(h.host.thinBackgroundCount > 0, "setup: the repaint still going at the click")
        let backlogAtClickMS = h.link.bottleneckBacklogUS / 1000
        // The click: its button lights up (one tile, in the middle).
        let idx = 7 * Self.bigCols + 12
        h.viewer.sendInput(kind: 2, x: 12 * 64 + 10, y: 7 * 64 + 10, a: 0, b: 0)
        h.run(untilUS: h.now + 1_000)
        let rect = Self.solid(h, tile: idx, value: 200)
        h.encodeFrame(dirtyRects: [rect])
        #expect(h.host.ledger[idx].inflightHash == XXH64.hash(h.frame.tightTile(idx)), "the click's tile went on its tick")
        let grid = TileGrid(width: Self.bigWidth, height: Self.bigHeight)
        let landedMS = driveStill(h, upTo: 1_000) { canvasTileMatches(h, idx, grid: grid) }
        // (the click is input: 2 s of the share again, then the ramp, to the repaint's end)
        let clickIdleAtUS = h.host.lastInputUS + HostEngine.thinLinkActivityWindowUS
        var rates: [Int] = []
        driveStill(h, upTo: 12_000) {
            worstBacklogUS = max(worstBacklogUS, h.link.bottleneckBacklogUS)
            if h.host.thinBudgetRefillUS == 0 && h.host.thinBackgroundCount > 0 { restarts += 1 }
            if h.now >= clickIdleAtUS, h.host.thinBudgetRefillUS != 0 { peakRate = max(peakRate, h.host.thinBudgetCap * 10) }
            if h.now >= clickIdleAtUS, (h.now - clickIdleAtUS) % 250_000 < 1_000 { rates.append(h.host.thinBudgetRefillUS == 0 ? 0 : h.host.thinBudgetCap * 10) }
            return h.host.thinBackgroundCount == 0
        }
        print("thin budget idle rates /250ms from the click's idle: \(rates) tiles left \(h.host.thinBackgroundCount) "
              + "costly \(h.host.stats.thinLinkCostlyDissolves) governor \(h.host.governor.rate(h.host.rateLimit))")
        print("thin budget idle mid-repaint: backlog at click \(backlogAtClickMS) ms, click landed \(landedMS.map { "\($0)" } ?? "never") ms, "
              + "worst backlog \(worstBacklogUS / 1000) ms, restarts \(restarts), peak bucket rate \(peakRate)")
        #expect(restarts == 0, "the bucket kept its debt through the relax")
        #expect(peakRate > HostEngine.thinLinkShare(Self.linkRate), "the rate relaxed past the share")
        #expect(worstBacklogUS < 60_000, "no standing queue once idle: \(worstBacklogUS / 1000) ms")
        #expect((landedMS ?? .max) <= 15, "the click lands promptly: \(landedMS.map { "\($0)" } ?? "never") ms")
        #expect(untilExact(h, ms: 20_000) != nil, "the repaint converges")
    }

    // MARK: - Heavy motion ends the hold

    /// The hold's bookkeeping alone: it ends on the second consecutive video tick whose demand is
    /// over `webpTileLimit` (one tick consulted twice counts once; a tick between breaks the run),
    /// and each hold counts once in `thinLinkReformsHeld` however many ticks it held.
    @Test func theHoldEndsOnTwoHeavyTicksAndCountsOnce() {
        let host = linkHost()
        func arm() {
            host.thinReformHoldUntilUS = 10_000_000
            host.thinHoldHeavyTick = Int.min / 2
            host.thinHoldHeavyStreak = 0
            host.thinHoldCounted = false
        }
        host.thinBackgroundCount = 1
        defer { host.thinBackgroundCount = 0 }
        let heavy = HostEngine.webpTileLimit + 1, light = HostEngine.webpTileLimit
        arm()
        #expect(host.thinLinkHoldsReform(nowUS: 1, demand: light, tick: 10))
        #expect(host.thinLinkHoldsReform(nowUS: 2, demand: heavy, tick: 11))
        #expect(host.thinLinkHoldsReform(nowUS: 2, demand: heavy, tick: 11), "the same tick, a second path: once")
        #expect(host.thinLinkHoldsReform(nowUS: 3, demand: light, tick: 12), "a tick at the limit breaks the run")
        #expect(host.thinLinkHoldsReform(nowUS: 4, demand: heavy, tick: 13))
        #expect(host.thinLinkHoldsReform(nowUS: 5, demand: heavy, tick: 15), "not consecutive")
        #expect(!host.thinLinkHoldsReform(nowUS: 6, demand: heavy, tick: 16), "two in a row: the hold ends")
        #expect(host.thinReformHoldUntilUS == 0)
        #expect(!host.thinLinkHoldsReform(nowUS: 7, demand: light, tick: 17), "and stays ended")
        #expect(host.stats.thinLinkReformsHeld == 1, "one hold, six ticks held")
        #expect(host.stats.thinLinkHoldsBroken == 1)
        arm()
        #expect(host.thinLinkHoldsReform(nowUS: 8, demand: light, tick: 20))
        #expect(host.stats.thinLinkReformsHeld == 2, "the next hold counts again")
        #expect(host.stats.thinLinkHoldsBroken == 1)
    }

    /// A scroll 300 ms after a costly dissolve, every tile changing each capture: the hold ends on
    /// its second heavy tick and a region forms (held 3 s, the scroll would go as lossless tiles at
    /// the governor's rate, past the link). The hold counted once.
    @Test func aScrollDuringTheHoldFormsARegionAtOnce() {
        var (h, rng) = bigSession(seed: 10_901)
        let all = Self.bigAll
        pointer(h, x: 700, y: 400)
        move(h, &rng, area: all, ticks: 30)
        #expect(h.host.activeVideoRegionCount == 1, "setup: a region")
        let dissolved = h.host.stats.videoRegionsDissolved
        driveStill(h, upTo: 4_000) {
            h.host.stats.videoRegionsDissolved > dissolved && h.host.lastDissolveUS + 300_000 <= h.now
        }
        #expect(h.host.stats.thinLinkCostlyDissolves == 1, "setup: a costly dissolve arms the hold")
        #expect(h.host.thinReformHoldUntilUS > h.now, "setup: inside the hold")
        let formed = h.host.stats.videoRegionsFormed
        var ticks = 0
        for _ in 0..<50 where h.host.stats.videoRegionsFormed == formed {
            Self.noise(h, all, &rng)
            h.encodeFrame(dirtyRects: [all])
            ticks += 1
            h.run(untilUS: h.now + 20_000)
        }
        #expect(h.host.stats.videoRegionsFormed == formed + 1, "the scroll formed a region")
        #expect(ticks <= 3, "on its second heavy tick, not after the hold: \(ticks) ticks")
        #expect(h.host.stats.thinLinkHoldsBroken == 1)
        #expect(h.host.stats.thinLinkReformsHeld == 1, "its first tick was held, once")
    }

    // MARK: - A parked pointer

    /// Where the user is looking, with the toggle on: the pointer while it moved within 3 s; once
    /// it's parked, whichever came last of the latest input's change, the pointer and the region's
    /// latest change (nil: the region's). Off: the pointer, however long it's been parked.
    @Test func aParkedPointerGivesWayToTheLatestChange() {
        let host = linkHost()
        let parkedUS = HostEngine.focusPointerParkedUS
        host.focusPointerTile = 11
        host.focusPointerUS = 1_000_000
        host.regionLastChangeUS = 0
        #expect(host.thinLinkFocus(nowUS: 1_000_000 + parkedUS - 1) == 11, "moved within 3 s")
        #expect(host.thinLinkFocus(nowUS: 1_000_000 + parkedUS) == 11, "parked, nothing since")
        host.regionLastChangeUS = 2_000_000
        #expect(host.thinLinkFocus(nowUS: 1_000_000 + parkedUS - 1) == 11, "moved within 3 s: still the pointer")
        #expect(host.thinLinkFocus(nowUS: 1_000_000 + parkedUS) == nil, "parked: the region's later change")
        host.noteFocusChange(84, nowUS: 2_500_000)
        #expect(host.thinLinkFocus(nowUS: 1_000_000 + parkedUS) == 84, "parked: the typing after it")
        host.regionLastChangeUS = 2_600_000
        #expect(host.thinLinkFocus(nowUS: 1_000_000 + parkedUS) == nil, "the region changed since the typing")
        host.focusPointerUS = 2_700_000
        #expect(host.thinLinkFocus(nowUS: 2_700_000 + parkedUS) == 11, "parked after both")
        host.focusPointerTile = -1
        #expect(host.thinLinkFocus(nowUS: 10_000_000) == nil, "no pointer: the region's latest change")
        host.noteFocusChange(85, nowUS: 3_000_000)
        #expect(host.thinLinkFocus(nowUS: 10_000_000) == 85, "no pointer: the typing")
        #expect(host.fastSettleFocus(nowUS: 10_000_000) == 85)
        host.thinLinkSettleBudget = false
        host.focusPointerTile = 11
        #expect(host.fastSettleFocus(nowUS: 60_000_000) == 11, "off: the pointer, as today")
    }

    /// The pointer parked (top right) since before the motion, the user types at the far side
    /// (bottom left) as the region dissolves: the repaint from the keystroke on goes nearest the
    /// typing, not the parked pointer (a pointer that moved within 3 s still leads:
    /// `theDissolveRepaintGoesNearestThePointerFirst`).
    @Test func aParkedPointerGivesWayToTheTyping() {
        var (h, rng) = session(seed: 10_951, on: true)
        h.host.fastFocusSettle = false
        h.host.handoffStillUS = 60_000_000
        let parked = (col: 11, row: 0), typing = (col: 0, row: 7)
        pointer(h, x: parked.col * 64 + 10, y: parked.row * 64 + 10)
        h.run(untilUS: h.now + HostEngine.focusPointerParkedUS)
        move(h, &rng)
        let dissolved = h.host.stats.videoRegionsDissolved
        driveStill(h, upTo: 4_000) { h.host.stats.videoRegionsDissolved > dissolved }
        #expect(h.host.stats.videoRegionsDissolved == dissolved + 1, "setup: the region dissolved")
        let key = typing.row * Self.cols + typing.col
        h.viewer.sendInput(kind: 5, x: 0, y: 0, a: 4, b: 0)
        h.run(untilUS: h.now + 1_000)
        let rect = Self.solid(h, tile: key, value: 99)
        h.encodeFrame(dirtyRects: [rect])
        #expect(h.host.focusChangeTile == key, "the keystroke's tile is the latest change")
        #expect(h.host.fastSettleFocus(nowUS: h.now) == key, "…and the focus")
        let start = h.host.currentFrameSeq &+ 1
        var firstSeq: [Int: UInt32] = [:]
        driveStill(h, ms: 8_000) { _ in
            for idx in 0..<(Self.cols * Self.rows) where firstSeq[idx] == nil {
                let seq = h.host.ledger[idx].inflightSeq
                if seq != 0, seq >= start { firstSeq[idx] = seq }
            }
        }
        #expect(firstSeq.count >= Self.cols * Self.rows / 2, "setup: the repaint went on: \(firstSeq.count) tiles")
        func d2(_ idx: Int) -> Int {
            let dc = idx % Self.cols - typing.col, dr = idx / Self.cols - typing.row
            return dc * dc + dr * dr
        }
        var inversions = 0
        for (a, sa) in firstSeq {
            for (b, sb) in firstSeq where d2(a) < d2(b) && sa > sb { inversions += 1 }
        }
        #expect(inversions == 0, "\(inversions) pairs went farther from the typing first")
        #expect(untilExact(h, ms: 15_000) != nil, "the repaint converges")
    }

    // MARK: - Not a thin link

    /// No bottleneck: the link is never measured thin (no queued span), so on changes nothing —
    /// the same bytes, tiles, frames and regions as off, to the byte.
    @Test func onAFastLinkItChangesNothing() {
        func run(on: Bool) -> [Int] {
            var (h, rng) = session(seed: 10_501, on: on, thin: false)
            #expect(h.host.linkCapacityBytesPerSecond == 0, "setup: never measured thin")
            pointer(h, x: 20, y: 20)
            move(h, &rng, ticks: 15)
            driveStill(h, ms: 3_000) { ms in
                if ms % 250 == 0 { h.viewer.sendInput(kind: 1, x: 20 + ms / 100, y: 20, a: 0, b: 0) }
            }
            move(h, &rng, area: Self.box, ticks: 10)
            #expect(untilExact(h, ms: 10_000) != nil)
            #expect(h.canvasMatchesFrame())
            let s = h.host.stats
            #expect(s.thinLinkDeferredTiles == 0 && s.thinLinkBackgroundBytes == 0
                    && s.thinLinkCostlyDissolves == 0 && s.thinLinkReformsHeld == 0)
            return [s.bytesOut, s.tileBytesOut, s.tilesSent, s.batchesSent, s.videoFramesSent, s.videoBytesSent,
                    s.videoRegionsFormed, s.videoRegionsDissolved, s.videoDissolveRepaintTiles,
                    s.governorDeferredTiles, s.overlayHandoffRecords, s.overlayHandoffReveals]
        }
        let on = run(on: true), off = run(on: false)
        #expect(on == off, "on \(on) off \(off)")
    }
}

// MARK: - INV-7 (in the serialized allocation suite: `just test-alloc`)

extension ScrollAllocationTests {
    /// A full scan's thin-link work on a paced repaint — the unchanged background tiles moved to
    /// the owed pass in place, then ordered nearest the focus over preallocated scratch —
    /// allocates nothing.
    @Test func INV_7_aThinLinkFullScanAllocatesNothing() throws {
        switch MallocCounter.install() {
        case .installed: break
        case .missing:
            Issue.record("libmalloc exports no malloc_logger")
            return
        case .busy: return
        }
        defer { MallocCounter.uninstall() }

        let suite = ThinLinkSettleBudgetTests()
        var (h, rng) = suite.session(seed: 10_991, on: true)
        suite.pointer(h, x: 20, y: 20)
        suite.move(h, &rng)
        let dissolved = h.host.stats.videoRegionsDissolved
        suite.driveStill(h, upTo: 4_000) { h.host.stats.videoRegionsDissolved > dissolved }
        #expect(h.host.thinBackgroundCount > 0, "setup: the dissolve's repaint is owed")
        h.encodeFrame(dirtyRects: nil) // a full scan: its candidates and their hashes stay in the scratch
        h.host.worklistFresh = h.host.worklist.count // (fresh again, as the scan had them)
        var moved = 0
        let allocations = try #require(MallocCounter.count {
            moved = h.host.demoteUnchangedThinBackground()
            h.host.orderOwedNearestFocus(lo: h.host.worklistFresh, count: h.host.worklist.count - h.host.worklistFresh,
                                         nowUS: h.now)
        })
        #expect(moved > 0, "setup: the scan's repaint tiles moved")
        if Self.assertsCounts {
            #expect(allocations == 0, "a thin-link full scan allocated \(allocations)")
        }
    }
}
