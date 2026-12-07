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
/// here with no rects at all (only owed tiles are candidates; see StrandedTileTests).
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
        let (x, y, tw, th) = TileGrid(width: width, height: height).rect(of: idx)
        for r in 0..<th {
            let o = ((y + r) * width + x) * 4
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

    /// The viewer reported one second queued at both ends delivering `bytesPerSecond` (two
    /// RECEIVED, `LinkEstimate.noteReceived`): a capacity reading for the next 60 s. Its counters
    /// are past any real report's, so the viewer's next report starts the span ring over instead
    /// of measuring a span from these.
    func seedCapacity(_ h: Harness, bytesPerSecond: Int) {
        let base: UInt64 = 1 << 50
        h.host.linkEstimate.noteReceived(bytes: base, viewerTUS: base, nowUS: h.now, queued: true)
        h.host.linkEstimate.noteReceived(bytes: base + UInt64(bytesPerSecond), viewerTUS: base + 1_000_000,
                                         nowUS: h.now, queued: true)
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
    /// engine has work, a drain tick on the last frame. `each` runs after every millisecond with
    /// the milliseconds driven.
    func driveStill(_ h: Harness, ms: Int, each: ((Int) -> Void)? = nil) {
        var sinceDrain = 33
        for m in 1...ms {
            h.run(untilUS: h.now + 1_000)
            sinceDrain += 1
            if sinceDrain >= 33, h.host.pendingRepaintTiles > 0 || h.host.openBatchCount > 0
                || h.host.stats.lastTickQualifiedTiles > 0 {
                h.encodeFrame(dirtyRects: [])
                sinceDrain = 0
            }
            each?(m)
        }
    }

    /// Still screen (drain ticks) until `done` holds, at most `ms`; how long it took (nil: never).
    @discardableResult
    func driveStill(_ h: Harness, upTo ms: Int, until done: () -> Bool) -> Int? {
        var sinceDrain = 33
        for m in 1...ms {
            h.run(untilUS: h.now + 1_000)
            sinceDrain += 1
            if sinceDrain >= 33, h.host.pendingRepaintTiles > 0 || h.host.openBatchCount > 0
                || h.host.stats.lastTickQualifiedTiles > 0 {
                h.encodeFrame(dirtyRects: [])
                sinceDrain = 0
            }
            if done() { return m }
        }
        return nil
    }

    /// Still screen until exact (at most `ms`), drain ticks only; how long it took (nil: never).
    func untilExact(_ h: Harness, ms: Int) -> Int? {
        var m = 0
        return driveStill(h, upTo: ms) {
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
    @Test func theBudgetPacesOnlyOnAThinLinkWhileInputOrVideoIsRecent() {
        let (h, _) = session(seed: 10_001, on: true)
        h.encodeFrame(dirtyRects: []) // (the engine reads the link at its encode tick's time)
        let governor = h.host.governor.rate(h.host.rateLimit)
        let cap = Int(Double(h.host.linkCapacityBytesPerSecond) * HostEngine.thinLinkBackgroundShare)
        #expect(cap > 0 && cap < governor, "setup: thin, \(cap) under the governor's \(governor)")
        #expect(h.host.thinLinkCapRate() == cap)
        #expect(h.host.settleCostInputs().tileRate == cap, "a settle is costed at the budget's rate")

        let now = h.now
        h.host.lastInputUS = 0
        h.host.lastDissolveUS = now - HostEngine.thinLinkActivityWindowUS
        #expect(h.host.thinLinkBudgetRate(cap: cap, nowUS: now) == nil, "nothing recent: not paced")
        h.host.lastInputUS = now - HostEngine.thinLinkActivityWindowUS + 1
        #expect(h.host.thinLinkBudgetRate(cap: cap, nowUS: now) == cap, "input 2 s ago: paced")
        h.host.lastInputUS = 0
        h.host.lastDissolveUS = now - 1_000
        #expect(h.host.thinLinkBudgetRate(cap: cap, nowUS: now) == cap, "a region dissolved just now: paced")
        #expect(h.host.thinLinkBudgetRate(cap: nil, nowUS: now) == nil, "not thin: not paced")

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
    /// quiet limit; the fast focus settle off, so its timing gate never engages): on, every tile's
    /// first send goes by distance from the pointer, nearest first; off, as today, the rotor's
    /// raster order.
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
        driveStill(h, ms: 8_000) { _ in
            defer { seqBefore = h.host.currentFrameSeq }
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
            #expect(h.host.stats.thinLinkReformsHeld > 0)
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
