import Foundation
import Testing
import GlassActWire
import GlassActCodec
import GlassActCore
import GlassActTransport
import GlassActTestSupport

/// darko-display's Strict Lossless mode (DESIGN §15): `videoSuppressed` and
/// `lossyFirstPaintEnabled` hold a session to exact pixels, switch live in
/// both directions, and — applied to every engine — survive an in-session
/// rebuild. Also the handshake ordering the mode relies on: a DARKO_EXT sent
/// from `onHello` reaches the host ahead of HELLO_OK.
@Suite struct DarkoFidelityTests {
    /// 512×512: 64 tiles. The churn box (36 tiles) forms a region when video
    /// is allowed (≥ 32), as in `VideoRegionTests`.
    static let side = 512
    static let box = DirtyRect(x: 64, y: 64, width: 384, height: 384)

    private static func strict(_ host: HostEngine) {
        host.lossyFirstPaintEnabled = false
        host.videoSuppressed = true
    }

    private func churn(_ h: Harness, _ rng: inout SplitMix64, ticks: Int) {
        let box = Self.box
        for _ in 0..<ticks {
            h.frame.fillRect(x: box.x, y: box.y, w: box.width, h: box.height, &rng)
            h.encodeFrame(dirtyRects: [box])
            h.run(untilUS: h.now + 20_000)
        }
    }

    /// A session (video negotiated) whose cold start has settled byte-exact.
    private func settledSession(_ rng: inout SplitMix64, faults: FaultConfig = .none,
                                strict: Bool = false) -> Harness {
        let h = Harness(width: Self.side, height: Self.side, faults: faults, video: true)
        if strict { Self.strict(h.host) }
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle(maxSimMS: 120_000), "cold start must settle")
        return h
    }

    /// No q90 paint and no video cold start: the first picture is the
    /// lossless keyframe, even though video was negotiated.
    @Test func strict_coldStart_noLossyPaint_noVideo() {
        let h = Harness(width: 320, height: 320, video: true)
        Self.strict(h.host)
        for i in 0..<h.frame.bytes.count { // gradient: a lossy paint would differ
            h.frame.bytes[i] = (i & 3) == 3 ? 0xFF : UInt8((i / 320) & 0xFF)
        }
        h.encodeFrame()
        h.run(untilUS: h.now + 300_000)
        #expect(h.host.stats.lossyFirstPaintsSent == 0)
        #expect(h.viewer.stats.lossyPaintsApplied == 0)
        #expect(h.host.stats.videoColdStarts == 0)
        #expect(h.viewer.stats.videoStarts == 0)
        #expect(h.viewer.stats.keyframesApplied == 1)
        #expect(h.settle())
        #expect(h.canvasMatchesFrame())
    }

    /// The core promise, under datagram drop and reorder: churn that would
    /// form a region stays on lossless tiles, and after every 1 ms step every
    /// tile the viewer holds is exactly that tile of some frame the host
    /// captured (or the blank canvas before the first picture).
    @Test func strict_neverPresentsInexactTile() {
        var rng = SplitMix64(seed: 0xDA01)
        var faults = FaultConfig()
        faults.dropPermille = 30
        faults.reorderPermille = 50
        faults.latencyMinUS = 2_000
        faults.latencyMaxUS = 12_000
        faults.seed = 0xDA02
        let h = Harness(width: Self.side, height: Self.side, faults: faults, video: true)
        Self.strict(h.host)
        let grid = TileGrid(width: Self.side, height: Self.side)
        var history = [Set<UInt64>](repeating: [], count: grid.count)
        let blank = [UInt8](repeating: 0, count: Self.side * Self.side * 4)
        let stride = Self.side * 4
        let box = Self.box
        let boxTiles = (0..<grid.count).filter {
            let (x, y, tw, th) = grid.rect(of: $0)
            return x < box.x + box.width && box.x < x + tw && y < box.y + box.height && box.y < y + th
        }
        /// Records each tile of a frame fed to the host (only the box's
        /// tiles change after the first).
        func record(_ bytes: [UInt8], tiles: [Int]) {
            bytes.withUnsafeBytes { raw in
                for idx in tiles {
                    let (x, y, tw, th) = grid.rect(of: idx)
                    history[idx].insert(XXH64.hashRows(frame: raw, bytesPerRow: stride, x: x, y: y, tw: tw, th: th))
                }
            }
        }
        let allTiles = Array(0..<grid.count)
        record(blank, tiles: allTiles)
        var previous = blank
        var inexact = 0
        var overlaySteps = 0
        func check() {
            if h.viewer.overlayVisibleTileCount != 0 { overlaySteps += 1 }
            _ = h.viewer.withCanvas { canvas in
                guard let src = canvas.baseAddress,
                      memcmp(src, previous, canvas.count) != 0 else { return }
                previous.withUnsafeMutableBytes { prev in
                    let old = prev.baseAddress!
                    // Hash only the tiles that changed since the last step.
                    for idx in 0..<grid.count {
                        let (x, y, tw, th) = grid.rect(of: idx)
                        let changed = (y..<(y + th)).contains { row in
                            memcmp(src + (row * Self.side + x) * 4, old + (row * Self.side + x) * 4, tw * 4) != 0
                        }
                        guard changed else { continue }
                        let hash = XXH64.hashRows(frame: canvas, bytesPerRow: stride, x: x, y: y, tw: tw, th: th)
                        if !history[idx].contains(hash) { inexact += 1 }
                    }
                    old.copyMemory(from: src, byteCount: canvas.count)
                }
            }
        }
        func step(_ ms: Int) {
            for _ in 0..<ms {
                h.run(untilUS: h.now + 1_000)
                check()
            }
        }
        h.frame.fillRandom(&rng)
        record(h.frame.bytes, tiles: allTiles)
        h.encodeFrame()
        step(300)
        for _ in 0..<200 {
            h.frame.fillRect(x: box.x, y: box.y, w: box.width, h: box.height, &rng)
            record(h.frame.bytes, tiles: boxTiles)
            h.encodeFrame(dirtyRects: [box])
            step(20)
        }
        #expect(inexact == 0, "a tile the host never captured was presented")
        #expect(overlaySteps == 0, "video was presented")
        #expect(h.host.stats.videoRegionsFormed == 0)
        #expect(h.host.stats.videoColdStarts == 0)
        #expect(h.host.stats.scrollsSent == 0, "random fills must not be explained as a scroll")
        #expect(h.viewer.stats.lossyPaintsApplied == 0)
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
    }

    /// Hybrid → Strict mid-video: the live region dissolves (reveal plus a
    /// lossless repaint), no region re-forms under further churn, and the
    /// canvas settles byte-exact — on a clean link and under loss.
    @Test(arguments: [0, 1, 2])
    func liveSwitch_hybridToStrict(lossSeed: UInt64) {
        var rng = SplitMix64(seed: 0xDA10 &+ lossSeed)
        var faults = FaultConfig()
        if lossSeed > 0 {
            faults.dropPermille = 20
            faults.reorderPermille = 30
            faults.seed = lossSeed
        }
        let h = settledSession(&rng, faults: faults)
        churn(h, &rng, ticks: 2)
        #expect(h.host.activeVideoRegionCount == 1, "churn forms the region (hybrid)")
        let formed = h.host.stats.videoRegionsFormed
        let dissolved = h.host.stats.videoRegionsDissolved
        let stops = h.viewer.stats.videoStops

        h.host.videoSuppressed = true
        #expect(h.host.activeVideoRegionCount == 0)
        #expect(h.host.stats.videoRegionsDissolved == dissolved + 1)
        h.run(untilUS: h.now + 300_000)
        #expect(h.viewer.stats.videoStops == stops + 1)

        churn(h, &rng, ticks: 40)
        #expect(h.host.stats.videoRegionsFormed == formed, "no region forms while suppressed")
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
    }

    /// Strict → Hybrid: video comes back on the next churn.
    @Test func liveSwitch_strictToHybrid_reformsRegion() {
        var rng = SplitMix64(seed: 0xDA20)
        let h = settledSession(&rng, strict: true)
        churn(h, &rng, ticks: 20)
        #expect(h.host.stats.videoRegionsFormed == 0, "strict keeps churn on tiles")
        #expect(h.settle(maxSimMS: 120_000))

        h.host.videoSuppressed = false
        h.host.lossyFirstPaintEnabled = true
        churn(h, &rng, ticks: 3)
        #expect(h.host.stats.videoRegionsFormed == 1, "churn re-forms the region once allowed")
        #expect(h.host.activeVideoRegionCount == 1)
        #expect(h.viewer.stats.videoFramesApplied > 0)
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
    }

    /// Every engine starts in hybrid, so the mode is re-applied to each one the
    /// host builds: a resize's rebuilt engine cold-starts with neither a lossy
    /// paint nor video. Without that, the rebuild would do both.
    @Test(arguments: [true, false])
    func rebuild_keepsStrict(reapplied: Bool) {
        var rng = SplitMix64(seed: 0xDA30)
        let h = DarkoHarness(width: 384, height: 320) { if reapplied { Self.strict($0) } }
        Self.strict(h.host) // the session's first engine is strict either way
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        #expect(h.settle())
        #expect(h.viewer.stats.lossyPaintsApplied == 0 && h.viewer.stats.videoStarts == 0)

        h.reconfigure(width: 448, height: 320)
        h.frame.fillRandom(&rng)
        h.encodeFrame()
        h.run(untilUS: h.now + 300_000)
        let cold = h.host.stats.lossyFirstPaintsSent + h.host.stats.videoColdStarts
        if reapplied {
            #expect(cold == 0, "the rebuilt engine cold-starts lossless")
            #expect(h.viewer.stats.lossyPaintsApplied == 0 && h.viewer.stats.videoStarts == 0)
        } else {
            #expect(cold > 0, "control: an unconfigured rebuild cold-starts lossy")
        }
        #expect(h.settle(maxSimMS: 120_000))
        #expect(h.canvasMatchesFrame())
    }

    /// V1/H2: a DARKO_EXT sent from `onHello` goes out ahead of HELLO_OK on
    /// the ordered control stream, so the host applies it before the session
    /// opens (and before its first encode tick); and the host answers.
    @Test func extensionFromOnHelloArrivesBeforeHelloOK() {
        var hostSaw: [(sub: UInt8, body: [UInt8], state: HostEngine.EngineState, open: Bool)] = []
        var viewerSaw: [(UInt8, [UInt8])] = []
        var hellos: [UInt32] = []
        let h = DarkoHarness(width: 320, height: 240, configure: { host in
            host.onDarkoExtensionAt = { [weak host] sub, body, _ in
                guard let host else { return }
                hostSaw.append((sub, body, host.state, host.sessionOpen))
                if sub == 2, body.first == 1 { Self.strict(host) }
                host.sendDarkoExtension(sub: 3, body: [1])
            }
        }, configureViewer: { viewer in
            viewer.onHello = { [weak viewer] caps in
                hellos.append(caps)
                viewer?.sendDarkoExtension(sub: 2, body: [1, 0])
            }
            viewer.onDarkoExtension = { viewerSaw.append(($0, $1)) }
        })
        #expect(hellos.count == 1)
        #expect(hostSaw.count == 1)
        #expect(hostSaw.first?.sub == 2 && hostSaw.first?.body == [1, 0])
        #expect(hostSaw.first?.state == .helloSent && hostSaw.first?.open == false,
                "the extension must land before HELLO_OK opens the session")
        #expect(h.host.state == .running)
        #expect(viewerSaw.count == 1 && viewerSaw.first?.0 == 3 && viewerSaw.first?.1 == [1])
        h.encodeFrame()
        h.run(untilUS: h.now + 300_000)
        #expect(h.host.stats.lossyFirstPaintsSent == 0, "applied before the first encode tick")
        #expect(h.host.stats.videoColdStarts == 0)
    }

    /// H6: a quiet floor keeps an idle region alive past the adaptive limit
    /// (at most 270 ticks), which dissolves it without one.
    @Test(arguments: [nil, 600] as [Int?])
    func regionQuietFloorDelaysDissolve(floor: Int?) {
        var rng = SplitMix64(seed: 0xDA40)
        let h = settledSession(&rng)
        h.host.regionQuietFloorTicks = floor
        churn(h, &rng, ticks: 2)
        #expect(h.host.activeVideoRegionCount == 1)
        for _ in 0..<300 { // quiet: past the adaptive limit, short of the floor (ticks and wall time)
            h.encodeFrame()
            h.run(untilUS: h.now + 16_000)
        }
        #expect(h.host.activeVideoRegionCount == (floor == nil ? 0 : 1))
    }
}

/// `Harness` with a hook run on every host engine — the session's first and
/// each in-session rebuild — before its HELLO, as the Host app's
/// `HostSessionExtension.configure` is; and one on the viewer before the
/// handshake. Mirrors `Harness.init` / `reconfigure` (video on, mock codec).
final class DarkoHarness {
    let link: InProcLink
    private(set) var host: HostEngine
    let viewer: ViewerEngine
    var frame: TestFrame
    private let configure: (HostEngine) -> Void

    var now: UInt64 { link.nowUS }

    init(width: Int, height: Int, faults: FaultConfig = .none,
         configure: @escaping (HostEngine) -> Void, configureViewer: (ViewerEngine) -> Void = { _ in }) {
        frame = TestFrame(width: width, height: height)
        link = InProcLink(faults: faults)
        self.configure = configure
        host = Self.makeHost(width: width, height: height, link: link, startFrameSeq: 1)
        viewer = ViewerEngine(transport: link.b, videoDecoderFactory: { MockVideoDecoder() },
                              supportedVideoCodecs: [MockVideoEncoder.mockCodecID])
        configureViewer(viewer)
        configure(host)
        routeHostControl()
        link.b.onControl = { [weak self] data in
            guard let self else { return }
            self.viewer.handleControl(data, nowUS: self.link.nowUS)
        }
        link.b.onDatagram = { [weak self] data in
            guard let self else { return }
            self.viewer.handleDatagram(data, nowUS: self.link.nowUS)
        }
        link.b.onVideo = { [weak self] data in
            guard let self else { return }
            self.viewer.handleVideo(data, nowUS: self.link.nowUS)
        }
        host.start(nowUS: 0)
        run(untilUS: 300_000)
    }

    private static func makeHost(width: Int, height: Int, link: InProcLink, startFrameSeq: UInt32) -> HostEngine {
        HostEngine(width: width, height: height, transport: link.a,
                   videoEncoderFactory: { MockVideoEncoder(codecID: $0) },
                   videoCodecPreference: [MockVideoEncoder.mockCodecID],
                   startFrameSeq: startFrameSeq)
    }

    private func routeHostControl() {
        link.a.onControl = { [weak self] data in
            guard let self else { return }
            self.host.handleControl(data, nowUS: self.link.nowUS)
        }
    }

    /// An in-session rebuild (`HostController.reconfigureEngineInSession`).
    func reconfigure(width: Int, height: Int) {
        let previous = host
        host = Self.makeHost(width: width, height: height, link: link, startFrameSeq: previous.currentFrameSeq)
        configure(host)
        host.continueSession(from: previous)
        routeHostControl()
        host.start(nowUS: link.nowUS)
        frame = TestFrame(width: width, height: height)
        run(untilUS: now + 300_000)
    }

    func run(untilUS: UInt64) {
        var t = now
        while t < untilUS {
            t = min(t + 1_000, untilUS)
            link.advance(toUS: t)
            viewer.tick(nowUS: link.nowUS)
            host.tick(nowUS: link.nowUS)
        }
    }

    func encodeFrame(dirtyRects: [DirtyRect]? = nil) {
        frame.encode(host: host, dirtyRects: dirtyRects, nowUS: now)
    }

    func canvasMatchesFrame() -> Bool {
        guard viewer.overlayVisibleTileCount == 0 else { return false }
        return viewer.withCanvas { canvas in
            frame.bytes.withUnsafeBytes { expected in
                canvas.count == expected.count && memcmp(canvas.baseAddress, expected.baseAddress, expected.count) == 0
            }
        } ?? false
    }

    @discardableResult
    func settle(maxSimMS: Int = 60_000) -> Bool {
        var sinceEncodeMS = 16
        for _ in 0..<maxSimMS {
            if sinceEncodeMS >= 16 {
                encodeFrame()
                sinceEncodeMS = 0
                if host.openBatchCount == 0 && host.stats.lastTickQualifiedTiles == 0
                    && host.activeVideoRegionCount == 0 && host.pendingRepaintTiles == 0
                    && !host.keyframeInFlight
                    && link.pendingDatagramCount == 0 && link.pendingVideoCount == 0 {
                    return true
                }
            }
            run(untilUS: now + 1_000)
            sinceEncodeMS += 1
        }
        return false
    }
}
