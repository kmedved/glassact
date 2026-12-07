import Foundation
import Testing
import GlassActWire
import GlassActCodec
@testable import GlassActCore
import GlassActTransport
import GlassActTestSupport

/// The fast focus settle (Wave 7.3, A/B `HostEngine.fastFocusSettle`, off by default; §4.6): on a
/// path with proven clean headroom a still region's handoff starts ~250 ms after its motion stops
/// instead of at 1 s (or the dissolve), its records in waves the governor paces, nearest the
/// viewer's pointer first. Every test drives explicit dirty rects; the still screen sends no
/// captures, only the app's drain ticks, here with no rects at all (only owed tiles are
/// candidates; see StrandedTileTests). The clean path is a bottleneck far above the session's
/// rate, which gives the Host the RTT view a QUIC path always has.
///
/// The region forms on the top two rows, whose forming tick also sends them as records: those win
/// the tie with the forming frame and hand the tiles straight back, so motion that went on over
/// them would back their next record off (2 s, the handoff's backoff, which the fast settle
/// honours). The motion then runs elsewhere (`area`), as a drag or a scroll beside a still
/// toolbar does.
@Suite struct FastFocusSettleTests {
    /// 1024×768: 16 × 12 = 192 tiles.
    static let width = 1024, height = 768, cols = 16, rows = 12
    /// Rows 0–1 (32 tiles, just enough to form the region) and rows 2–11 (160 tiles).
    static let top = DirtyRect(x: 0, y: 0, width: 1024, height: 128)
    static let rest = DirtyRect(x: 0, y: 128, width: 1024, height: 640)
    static let clean = InProcLink.Bottleneck(bytesPerSecond: 500_000_000, bufferBytes: 64 << 20)

    static func tiles(_ r: DirtyRect) -> [Int] {
        var out: [Int] = []
        for row in r.y / 64..<(r.y + r.height) / 64 {
            for col in r.x / 64..<(r.x + r.width) / 64 { out.append(row * cols + col) }
        }
        return out
    }

    /// A session whose cold start's region has dissolved and whose repaint has landed (`settled`:
    /// the frame then, every tile's ACKed content), the next region's quiet limit back at 2.1 s
    /// (past the re-form window), the fast settle as given.
    func session(seed: UInt64, fast: Bool, rate: Int? = nil, bottleneck: InProcLink.Bottleneck = clean,
                 faults: FaultConfig = .none) -> (Harness, SplitMix64, settled: [UInt8]) {
        var rng = SplitMix64(seed: seed)
        let h = Harness(width: Self.width, height: Self.height, faults: faults, video: true, fastLink: true)
        h.link.bottleneck = bottleneck
        h.host.fastFocusSettle = fast
        if let rate { h.host.rateLimit = .capped(bytesPerSecond: rate) }
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 60_000), "setup: the cold start settles")
        h.run(untilUS: h.now + 2_500_000)
        #expect(h.canvasMatchesFrame(), "setup: exact")
        return (h, rng, h.frame.bytes)
    }

    /// The top rows change until the region forms (a capture every 20 ms), then `area` moves for
    /// `ticks` captures; on the last one the `revert` tiles go back to `settled` (their ACKed
    /// copy: a free REVEAL). Ends on the last capture: the motion stops there.
    func formThenMove(_ h: Harness, _ rng: inout SplitMix64, area: DirtyRect = rest, ticks: Int = 12,
                      revert: [Int] = [], settled: [UInt8] = []) {
        for _ in 0..<6 where h.host.activeVideoRegionCount == 0 {
            h.frame.fillRect(x: 0, y: 0, w: Self.width, h: 128, &rng)
            h.encodeFrame(dirtyRects: [Self.top])
            h.run(untilUS: h.now + 20_000)
        }
        #expect(h.host.activeVideoRegionCount == 1, "setup: the top rows formed a region")
        for k in 0..<ticks {
            if k > 0 { h.run(untilUS: h.now + 20_000) }
            h.frame.fillRect(x: area.x, y: area.y, w: area.width, h: area.height, &rng)
            if k == ticks - 1 { restore(h, revert, from: settled) }
            h.encodeFrame(dirtyRects: [area])
        }
        #expect(Self.tiles(area).allSatisfy { h.host.videoShown[$0] }, "setup: the moving area is on video")
        #expect(Self.tiles(area).allSatisfy { h.host.handoffBackoffUS[$0] == 0 }, "setup: no backoff")
    }

    func restore(_ h: Harness, _ tiles: [Int], from bytes: [UInt8]) {
        let w = h.frame.width
        let grid = TileGrid(width: w, height: h.frame.height)
        for idx in tiles {
            let (x, y, tw, th) = grid.rect(of: idx)
            for r in 0..<th {
                let o = ((y + r) * w + x) * 4
                h.frame.bytes.replaceSubrange(o..<(o + tw * 4), with: bytes[o..<(o + tw * 4)])
            }
        }
    }

    /// A still screen as the Host app drives it: `tick` every millisecond and, at ~30 Hz while the
    /// engine has work, a drain tick on the last frame. `each` runs after every millisecond (after
    /// that millisecond's drain tick, if any) with the milliseconds since the motion stopped.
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

    /// The viewer's pointer moves to (`x`, `y`) (canvas pixels).
    func pointer(_ h: Harness, x: Int, y: Int) {
        h.viewer.sendInput(kind: 1, x: x, y: y, a: 0, b: 0)
        h.run(untilUS: h.now + 1_000)
    }

    /// The viewer's canvas tile `idx` holds the current frame's pixels.
    func canvasHolds(_ h: Harness, _ idx: Int) -> Bool {
        let w = h.frame.width
        let (x, y, tw, th) = TileGrid(width: w, height: h.frame.height).rect(of: idx)
        return h.viewer.withCanvas { canvas in
            h.frame.bytes.withUnsafeBytes { f in
                (0..<th).allSatisfy { r in
                    let o = ((y + r) * w + x) * 4
                    return memcmp(canvas.baseAddress! + o, f.baseAddress! + o, tw * 4) == 0
                }
            }
        } ?? false
    }

    static func tile(_ bytes: [UInt8], _ idx: Int) -> [UInt8] {
        var f = TestFrame(width: width, height: height)
        f.bytes = bytes
        return f.tightTile(idx)
    }

    // MARK: - The toggle

    /// On by default since Wave 9 (live-proven in Build 8).
    @Test func theToggleIsAnOnByDefaultHostExperiment() {
        let toggle = RuntimeToggle.hostFastFocusSettle
        #expect(toggle.defaultsKey == "glassact.host.fastFocusSettle")
        #expect(toggle.environmentVariable == "GLASSACT_HOST_FAST_FOCUS_SETTLE")
        #expect(toggle.defaultOn)
        #expect(RuntimeToggle.hostExperiments.contains(toggle))
        #expect(RuntimeToggle.logLine(RuntimeToggle.hostExperiments).contains("glassact.host.fastFocusSettle="))
        let (host, _) = makeRunningHost(width: 128, height: 128)
        #expect(host.fastFocusSettle == toggle.isOn, "the engine reads it when it is made")
    }

    // MARK: - When the handoff starts

    /// Motion stops on a clean fast path: with the toggle on, the handoff (the free REVEALs and the
    /// first records) starts 250–300 ms later, every tile is exact well before today's 1 s while the
    /// region lives, and its dissolve at the quiet limit repaints nothing. Off: REVEALs at 1 s and no
    /// records before the dissolve (a cheap link), as before.
    @Test(arguments: [true, false])
    func theHandoffStartsAQuarterSecondAfterTheMotion(fast: Bool) {
        var (h, rng, settled) = session(seed: 7301, fast: fast)
        let reverted = [34, 35, 50, 51] // four tiles of the moving area, back to their ACKed copy
        formThenMove(h, &rng, revert: reverted, settled: settled)
        #expect(reverted.allSatisfy { h.host.ledger[$0].ackedHash == XXH64.hash(Self.tile(settled, $0)) },
                "setup: the reverted tiles' ACKed copy is their content")
        let settles = h.host.stats.fastFocusSettles, fastRecords = h.host.stats.fastFocusRecords
        let reveals = h.host.stats.overlayHandoffReveals, sent = h.host.stats.tilesSent
        var firstReveal: Int?, firstRecord: Int?, exactAt: Int?
        driveStill(h, ms: 1_500) { ms in
            if firstReveal == nil, h.host.stats.overlayHandoffReveals > reveals { firstReveal = ms }
            if firstRecord == nil, h.host.stats.tilesSent > sent { firstRecord = ms }
            if exactAt == nil, h.host.activeVideoRegionCount == 1, h.canvasMatchesFrame() { exactAt = ms }
        }
        if fast {
            #expect((250...300).contains(firstReveal ?? 0), "REVEALs at \(firstReveal ?? -1) ms")
            #expect((250...300).contains(firstRecord ?? 0), "records from \(firstRecord ?? -1) ms")
            #expect((exactAt ?? .max) < 1_000, "exact at \(exactAt ?? -1) ms, the region live")
            #expect(h.host.stats.fastFocusSettles == settles + 1)
            #expect(h.host.stats.fastFocusRecords - fastRecords == Self.tiles(Self.rest).count - reverted.count)
            let repaint = h.host.stats.videoDissolveRepaintTiles
            let dissolved = h.host.stats.videoRegionsDissolved
            driveStill(h, ms: 1_000)
            #expect(h.host.stats.videoRegionsDissolved == dissolved + 1, "dissolves at its quiet limit")
            #expect(h.host.stats.videoDissolveRepaintTiles == repaint, "…and repaints nothing: all exact")
        } else {
            #expect((1_000...1_050).contains(firstReveal ?? 0), "REVEALs at \(firstReveal ?? -1) ms")
            #expect(firstRecord == nil, "no records before the dissolve")
            #expect(exactAt == nil)
            #expect(h.host.stats.fastFocusSettles == 0 && h.host.stats.fastFocusRecords == 0)
            driveStill(h, ms: 3_000)
        }
        #expect(h.canvasMatchesFrame())
    }

    // MARK: - Focus first

    /// Every tile's first send (its batch seq) from the moment the motion stops, the most tiles
    /// one batch carried, and the largest wave the engine sized meanwhile.
    func recordOrder(_ h: Harness, ms: Int) -> (firstSeq: [Int: UInt32], perBatch: Int, waveTiles: Int) {
        var firstSeq: [Int: UInt32] = [:]
        var waveTiles = 0
        driveStill(h, ms: ms) { _ in
            waveTiles = max(waveTiles, h.host.fastSettleWaveTiles)
            for idx in 0..<(Self.cols * Self.rows) where firstSeq[idx] == nil {
                let seq = h.host.ledger[idx].inflightSeq
                if seq != 0 { firstSeq[idx] = seq }
            }
        }
        var counts: [UInt32: Int] = [:]
        for seq in firstSeq.values { counts[seq, default: 0] += 1 }
        return (firstSeq, counts.values.max() ?? 0, waveTiles)
    }

    /// No tile nearer `focus` (squared tile distance) goes after one farther from it.
    func expectFocusFirst(_ firstSeq: [Int: UInt32], focus: (col: Int, row: Int),
                          sourceLocation: SourceLocation = #_sourceLocation) {
        func d2(_ idx: Int) -> Int {
            let dc = idx % Self.cols - focus.col, dr = idx / Self.cols - focus.row
            return dc * dc + dr * dr
        }
        var inversions: [String] = []
        for (a, sa) in firstSeq {
            for (b, sb) in firstSeq where d2(a) < d2(b) && sa > sb {
                inversions.append("\(a)(d²\(d2(a)) seq \(sa)) after \(b)(d²\(d2(b)) seq \(sb))")
            }
        }
        #expect(inversions.isEmpty, "\(inversions.count) inversions, e.g. \(inversions.prefix(3))",
                sourceLocation: sourceLocation)
    }

    /// The pointer at a corner of the moving area and inside it: its still tiles' records go
    /// strictly by distance from the pointer, a wave (one tick's owed work at the governor's rate)
    /// at a time — never all at once.
    @Test(arguments: [(0, 11), (10, 5)])
    func recordsGoNearestThePointerFirst(col: Int, row: Int) {
        var (h, rng, _) = session(seed: 7302 &+ UInt64(row * Self.cols + col), fast: true)
        formThenMove(h, &rng)
        pointer(h, x: col * 64 + 20, y: row * 64 + 40)
        let settles = h.host.stats.fastFocusSettles
        let (firstSeq, perBatch, waveTiles) = recordOrder(h, ms: 1_000)
        #expect(h.host.stats.fastFocusSettles == settles + 1)
        #expect(Set(firstSeq.keys) == Set(Self.tiles(Self.rest)), "every moved tile, and only those, by record")
        #expect(Set(firstSeq.values).count >= 5, "in waves: \(Set(firstSeq.values).count) batches")
        #expect(perBatch <= waveTiles, "a batch carried \(perBatch) records, a wave is \(waveTiles)")
        expectFocusFirst(firstSeq, focus: (col, row))
        driveStill(h, ms: 4_000)
        #expect(h.canvasMatchesFrame())
    }

    /// Every INPUT that carries the pointer moves the focus: a move, a click, a wheel or trackpad
    /// scroll, and a trackpad scroll with its phases (Wave 8.1's kind 8); a key doesn't.
    @Test func everyPointerInputMovesTheFocus() {
        let (h, _, _) = session(seed: 7309, fast: true)
        let cols = h.host.grid.cols
        for (n, kind) in ([1, 2, 3, 4, 7, 8] as [UInt8]).enumerated() {
            let x = 64 * (n + 1) + 5, y = 64 * 2 + 5
            h.host.noteFocusPointer(kind: kind, x: x, y: y, nowUS: h.now)
            #expect(h.host.focusPointerTile == 2 * cols + (n + 1), "kind \(kind)")
        }
        h.host.noteFocusPointer(kind: 5, x: 0, y: 0, nowUS: h.now)
        #expect(h.host.focusPointerTile == 2 * cols + 6, "a key leaves it")
    }

    /// No pointer this session: the focus is the middle of the region's latest change — a box in
    /// the lower right (columns 8–15, rows 6–11), centred on tile (12, 9), not the screen's middle.
    @Test func withoutAPointerTheLatestChangeIsTheFocus() {
        var (h, rng, _) = session(seed: 7303, fast: true)
        let box = DirtyRect(x: 512, y: 384, width: 512, height: 384)
        formThenMove(h, &rng, area: box)
        #expect(h.host.focusPointerTile == -1)
        let (firstSeq, _, _) = recordOrder(h, ms: 1_000)
        #expect(Set(firstSeq.keys) == Set(Self.tiles(box)), "the box's tiles, by record")
        #expect(Set(firstSeq.values).count >= 2, "in waves")
        expectFocusFirst(firstSeq, focus: (12, 9))
        driveStill(h, ms: 4_000)
        #expect(h.canvasMatchesFrame())
    }

    /// With the thin-link settle budget on (§4.6; on a path it doesn't measure thin, so only its
    /// focus rule): a pointer parked 3 s before the motion stops gives way to the latest change —
    /// watching motion with the pointer parked aside, the records go nearest the motion (the
    /// box's middle, as with no pointer) — while one that moved within 3 s still leads.
    @Test(arguments: [true, false])
    func aParkedPointerGivesWayToTheMotion(parked: Bool) {
        var (h, rng, _) = session(seed: 7310, fast: true)
        h.host.thinLinkSettleBudget = true
        let box = DirtyRect(x: 512, y: 384, width: 512, height: 384)
        pointer(h, x: 20, y: 140) // tile (0, 2)
        if parked { h.run(untilUS: h.now + HostEngine.focusPointerParkedUS) }
        formThenMove(h, &rng, area: box)
        let (firstSeq, _, _) = recordOrder(h, ms: 1_000)
        #expect(h.host.thinLinkCapacity() == nil, "setup: not a thin link")
        #expect(Set(firstSeq.keys) == Set(Self.tiles(box)), "the box's tiles, by record")
        #expect(Set(firstSeq.values).count >= 2, "in waves")
        expectFocusFirst(firstSeq, focus: parked ? (12, 9) : (0, 2))
        driveStill(h, ms: 4_000)
        #expect(h.canvasMatchesFrame())
    }

    /// Tiles a record handed back and video then re-claimed back off their next record (2 s): here
    /// the top rows, whose forming tick's records won the tie with the forming frame, and the
    /// motion then went on over the whole screen. The fast settle honours that backoff: only the
    /// other tiles' records go early, and the backed-off ones stay on video meanwhile.
    @Test func aBackedOffTileWaitsOutItsBackoff() {
        var (h, rng, _) = session(seed: 7308, fast: true)
        let full = DirtyRect(x: 0, y: 0, width: Self.width, height: Self.height)
        for _ in 0..<6 where h.host.activeVideoRegionCount == 0 {
            h.frame.fillRect(x: 0, y: 0, w: Self.width, h: 128, &rng)
            h.encodeFrame(dirtyRects: [Self.top])
            h.run(untilUS: h.now + 20_000)
        }
        for k in 0..<12 {
            if k > 0 { h.run(untilUS: h.now + 20_000) }
            h.frame.fillRandom(&rng)
            h.encodeFrame(dirtyRects: [full])
        }
        let top = Self.tiles(Self.top)
        #expect(top.allSatisfy { h.host.handoffBackoffUS[$0] >= 2_000_000 }, "setup: the top rows backed off")
        let settles = h.host.stats.fastFocusSettles
        let (firstSeq, _, _) = recordOrder(h, ms: 1_500)
        #expect(h.host.stats.fastFocusSettles == settles + 1)
        #expect(Set(firstSeq.keys) == Set(Self.tiles(Self.rest)), "only the tiles without a backoff went early")
        #expect(top.allSatisfy { h.viewer.tileShowsVideo($0) }, "the backed-off tiles stay on video")
        driveStill(h, ms: 4_000)
        #expect(h.canvasMatchesFrame())
    }

    // MARK: - Never a stale canvas

    /// Loss, reordering and jitter: from the moment the motion stops, no tile the viewer presents
    /// from its canvas is ever behind the screen — a tile shows video until its exact copy is
    /// there — while the fast settle hands the region back (REVEALs and records before 1 s).
    @Test func noTileEverShowsAStaleCanvas() {
        var faults = FaultConfig()
        faults.dropPermille = 20
        faults.reorderPermille = 50
        faults.latencyMinUS = 1_000
        faults.latencyMaxUS = 4_000
        faults.seed = 7304
        var (h, rng, settled) = session(seed: 7304, fast: true, faults: faults)
        formThenMove(h, &rng, revert: [40, 41, 56, 57, 120], settled: settled)
        pointer(h, x: 300, y: 300)
        let settles = h.host.stats.fastFocusSettles
        let reveals = h.host.stats.overlayHandoffReveals, records = h.host.stats.overlayHandoffRecords
        var stale: [Int: [Int]] = [:]
        func check(_ ms: Int) {
            let s = (0..<(Self.cols * Self.rows)).filter { !h.viewer.tileShowsVideo($0) && !canvasHolds(h, $0) }
            if !s.isEmpty { stale[ms] = s }
        }
        driveStill(h, ms: 990, each: check)
        #expect(stale.isEmpty, "stale canvas tiles shown: \(stale.sorted { $0.key < $1.key }.prefix(3))")
        #expect(h.host.stats.fastFocusSettles == settles + 1, "the fast settle ran")
        #expect(h.host.stats.overlayHandoffReveals > reveals && h.host.stats.overlayHandoffRecords > records,
                "REVEALs and records before 1 s")
        driveStill(h, ms: 4_000) { check(990 + $0) }
        #expect(stale.isEmpty)
        #expect(h.canvasMatchesFrame())
    }

    /// A page; then a 64 px scroll whose SCROLL the viewer's control stream holds back, its
    /// uncovered strip forming the region, and nothing more moves. The fast settle hands the strip
    /// back from ~250 ms, but the scrolled tiles' ACKed hashes are the host's prediction: no free
    /// REVEAL may show the pre-scroll canvas, so they stay on video until the SCROLL lands.
    @Test func aLateScrollKeepsItsTilesOnVideoThroughTheFastSettle() {
        let width = 2048, height = 1024, cols = 32
        let h = Harness(width: width, height: height, video: true, fastLink: true)
        h.link.bottleneck = Self.clean
        h.host.fastFocusSettle = true
        func paint(offset: Int) {
            for y in 0..<height {
                let row = y + offset
                for x in 0..<width {
                    let o = (y * width + x) * 4
                    h.frame.bytes[o] = UInt8(truncatingIfNeeded: row &* 7)
                    h.frame.bytes[o + 1] = UInt8(truncatingIfNeeded: row &* 13 &+ x / 64)
                    h.frame.bytes[o + 2] = UInt8(truncatingIfNeeded: (x / 256) * 30 + (row / 18) % 4 * 20)
                    h.frame.bytes[o + 3] = 0xFF
                }
            }
        }
        paint(offset: 0)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 120_000))
        h.run(untilUS: h.now + 2_500_000)
        for _ in 0..<12 { // capture ticks: past the re-form guard (3 ticks after a dissolve)
            h.encodeFrame(dirtyRects: [])
            h.run(untilUS: h.now + 16_000)
        }
        let deliver = h.link.b.onControl
        nonisolated(unsafe) var held: [Data] = []
        h.link.b.onControl = { data in
            if data.first == 0x06 { held.append(data) } else { deliver(data) } // SCROLL
        }
        paint(offset: 64)
        h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 0, width: width, height: height)])
        #expect(h.host.stats.scrollsSent == 1, "setup: a SCROLL")
        #expect(h.host.activeVideoRegionCount == 1, "setup: its strip formed the region")
        var scrolled: [Int] = []
        if let s = h.host.recentScrolls.last {
            for tr in s.rectY / 64...(s.rectY + s.rectH - 1) / 64 {
                for tc in s.rectX / 64...(s.rectX + s.rectW - 1) / 64 { scrolled.append(tr * cols + tc) }
            }
        }
        #expect(!scrolled.isEmpty)
        let settles = h.host.stats.fastFocusSettles
        let handedBack = h.host.stats.overlayHandoffRecords + h.host.stats.overlayHandoffReveals
        var jumpedBack: [Int: Int] = [:]
        driveStill(h, ms: 900) { ms in
            let back = scrolled.filter { !h.viewer.tileShowsVideo($0) && !canvasHolds(h, $0) }
            if !back.isEmpty { jumpedBack[ms] = back.count }
        }
        #expect(jumpedBack.isEmpty, "scrolled tiles showed the pre-scroll canvas: \(jumpedBack.sorted { $0.key < $1.key }.prefix(3))")
        #expect(h.host.stats.fastFocusSettles == settles + 1, "the fast settle ran")
        #expect(h.host.stats.overlayHandoffRecords + h.host.stats.overlayHandoffReveals > handedBack,
                "the strip went back before 1 s")
        #expect(h.host.stats.scrollUnconfirmedHandoffWaits > 0, "the handoff held the scrolled tiles' reveals back")
        h.link.b.onControl = deliver
        for data in held { deliver(data) }
        driveStill(h, ms: 6_000)
        #expect(h.viewer.overlayVisibleTileCount == 0)
        #expect(h.canvasMatchesFrame())
    }

    // MARK: - Not on a thin or queued path

    enum Path: String, CaseIterable, Sendable { case thin, queued }

    /// A thin tile path (250 KB/s: the still tiles' repaint takes seconds, a costly settle), and a
    /// path with a standing queue (a 3 MB/s bottleneck that video keeps full: a small panel animates
    /// on after the large motion stops). Neither engages the fast settle: nothing is handed off
    /// before 1 s.
    @Test(arguments: Path.allCases)
    func notOnAThinOrQueuedPath(path: Path) {
        var (h, rng, _) = path == .thin
            ? session(seed: 7305, fast: true, rate: 250_000)
            : session(seed: 7306, fast: true, bottleneck: .init(bytesPerSecond: 3_000_000, bufferBytes: 8 << 20))
        formThenMove(h, &rng)
        let settles = h.host.stats.fastFocusSettles
        let reveals = h.host.stats.overlayHandoffReveals
        let sent = h.host.stats.tilesSent
        var recordsOwed = false
        var queuedAt300 = false
        var sinceFrame = 0
        let panel = DirtyRect(x: 0, y: 704, width: 128, height: 64) // 2 tiles: too few to keep the motion going
        driveStill(h, ms: 990) { ms in
            if path == .queued {
                sinceFrame += 1
                if sinceFrame >= 20 {
                    sinceFrame = 0
                    h.frame.fillRect(x: panel.x, y: panel.y, w: panel.width, h: panel.height, &rng)
                    h.encodeFrame(dirtyRects: [panel])
                }
            }
            if ms == 300 {
                queuedAt300 = (h.host.fastSettleQueueUS(nowUS: h.now) ?? 0) > HostEngine.fastSettleQueueMaxUS
                    || h.link.a.videoBacklogBytes > 0
            }
            if h.host.handoffDue.contains(true) { recordsOwed = true }
        }
        #expect(h.host.stats.fastFocusSettles == settles, "the fast settle never engaged")
        #expect(h.host.stats.overlayHandoffReveals == reveals, "no REVEAL before 1 s")
        #expect(!recordsOwed, "no handoff record owed before 1 s")
        if path == .queued {
            #expect(queuedAt300, "setup: a standing queue")
        } else {
            #expect(h.host.stats.tilesSent == sent, "no records before 1 s")
        }
    }

    /// The queue gate alone, on an otherwise clean path (nothing waiting, nothing held back, a
    /// cheap settle): while the tile governor reads a standing queue — 60 ms path samples every
    /// 10 ms, as its ACKs would give them, over a baseline of a few — the fast settle stays off
    /// and nothing is handed off; once the reading is gone (no sample for two of its windows) it
    /// engages.
    @Test func aStandingQueueReadingHoldsItOff() {
        var (h, rng, _) = session(seed: 7309, fast: true)
        formThenMove(h, &rng)
        let settles = h.host.stats.fastFocusSettles, reveals = h.host.stats.overlayHandoffReveals
        var queuedAt300 = false, heldAt600 = false
        var engagedAt: Int?
        driveStill(h, ms: 990) { ms in
            if ms <= 400 && ms % 10 == 0 { h.host.governor.notePathDelay(60_000, nowUS: h.now) }
            if ms == 300 {
                queuedAt300 = (h.host.fastSettleQueueUS(nowUS: h.now) ?? 0) > HostEngine.fastSettleQueueMaxUS
            }
            if ms == 600 {
                heldAt600 = h.host.stats.fastFocusSettles == settles && !h.host.handoffDue.contains(true)
                    && h.host.stats.overlayHandoffReveals == reveals
            }
            if engagedAt == nil, h.host.stats.fastFocusSettles > settles { engagedAt = ms }
        }
        #expect(queuedAt300, "setup: the governor reads a standing queue")
        #expect(heldAt600, "nothing handed off while the queue stands")
        #expect((700..<990).contains(engagedAt ?? 0), "engaged at \(engagedAt ?? -1) ms, once the reading is gone")
        driveStill(h, ms: 4_000)
        #expect(h.canvasMatchesFrame())
    }

    /// Once engaged, each wave re-reads the path: a small panel's frame on a link that has just got
    /// thin (2 MB/s, a shallow buffer) leaves video waiting to send, which holds the next wave back
    /// for as long as it waits — the records already scheduled go on at the governor's pace — and
    /// the settle still ends exact.
    @Test func videoWaitingHoldsTheNextWaveBack() {
        var (h, rng, _) = session(seed: 7310, fast: true)
        formThenMove(h, &rng)
        let settles = h.host.stats.fastFocusSettles
        driveStill(h, ms: 260)
        #expect(h.host.stats.fastFocusSettles == settles + 1, "setup: engaged")
        #expect(Self.tiles(Self.rest).contains { h.host.videoShown[$0] }, "setup: tiles still to hand back")
        h.link.bottleneck = .init(bytesPerSecond: 2_000_000, bufferBytes: 256 << 10)
        h.frame.fillRect(x: 0, y: 704, w: 128, h: 64, &rng) // 2 tiles: too few to restart the motion
        h.encodeFrame(dirtyRects: [DirtyRect(x: 0, y: 704, width: 128, height: 64)])
        #expect(h.link.a.videoBacklogBytes > 0, "setup: video waits to send")
        let records = h.host.stats.fastFocusRecords, blocked = h.host.stats.fastFocusWavesBlocked
        var waitedMS = 0, scheduledWhileWaiting = 0
        driveStill(h, ms: 600) { _ in
            guard h.link.a.videoBacklogBytes > 0 else { return }
            waitedMS += 1
            scheduledWhileWaiting = h.host.stats.fastFocusRecords - records
        }
        #expect(waitedMS >= 100, "setup: video waited \(waitedMS) ms")
        #expect(scheduledWhileWaiting == 0, "\(scheduledWhileWaiting) records scheduled while video waited")
        #expect(h.host.stats.fastFocusWavesBlocked > blocked)
        h.link.bottleneck = Self.clean
        driveStill(h, ms: 6_000)
        #expect(h.canvasMatchesFrame())
    }
}

// MARK: - INV-7 (in the serialized allocation suite: `just test-alloc`)

extension ScrollAllocationTests {
    /// A fast focus settle pass that rebuilds its focus order (the pointer moved) and schedules a
    /// wave allocates nothing: its order, histogram, marks and wave are preallocated scratch.
    @Test func INV_7_aFastSettleWaveAllocatesNothing() throws {
        switch MallocCounter.install() {
        case .installed: break
        case .missing:
            Issue.record("libmalloc exports no malloc_logger")
            return
        case .busy: return
        }
        defer { MallocCounter.uninstall() }

        let suite = FastFocusSettleTests()
        var (h, rng, _) = suite.session(seed: 7307, fast: true)
        suite.formThenMove(h, &rng)
        let settles = h.host.stats.fastFocusSettles
        // The first wave goes from `tick` at 250 ms; a drain tick sends it, and its own pass
        // schedules the second (warming every path the counted pass takes).
        h.run(untilUS: h.now + 260_000)
        #expect(h.host.stats.fastFocusSettles == settles + 1, "setup: engaged")
        let first = h.host.stats.fastFocusRecords
        h.encodeFrame(dirtyRects: [])
        #expect(h.host.stats.fastFocusRecords > first, "setup: a second wave")
        h.viewer.sendInput(kind: 1, x: 1000, y: 740, a: 0, b: 0) // tile (15, 11)
        h.run(untilUS: h.now + 1_000) // (no pass from `tick`: an encode tick ran within 100 ms)
        // The counted pass: the second wave not sent yet, the third goes on its time bound.
        h.host.regionSettle.fastWaveUS = 0
        let records = h.host.stats.fastFocusRecords
        let allocations = try #require(MallocCounter.count {
            h.host.settleStillRegion(nowUS: h.now, hashBudget: HostEngine.handoffHashesPerTick)
        })
        #expect(h.host.stats.fastFocusRecords > records, "the counted pass scheduled a wave")
        #expect(h.host.regionSettle.fastFocus == 11 * FastFocusSettleTests.cols + 15, "…around the moved pointer")
        if Self.assertsCounts {
            #expect(allocations == 0, "a fast settle pass allocated \(allocations)")
        }
    }
}
