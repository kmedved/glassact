import Foundation
import Testing
import GlassActWire
@testable import GlassActCore
import GlassActTestSupport
import GlassActTransport

/// darko-display Wave 11.5, stamps after an idle spell (an A/B: `HostEngine.videoIdleStamps`,
/// `RuntimeToggle.hostVideoIdleStamps`, off by default; §4.6 "Stamps after an idle spell"): an HEVC
/// frame that ends an idle spell — at least `videoIdleStampMinGapUS` with no frame to the encoder and
/// none refused, not forced — is stamped one 60 Hz frame past the frame before it, and later frames
/// keep their real spacing from it. Forced frames, frames after a refused one, other codecs and the
/// toggle off keep capture time.
@Suite struct VideoIdleStampsTests {
    @Test func theClockStampsASpellsFrameAFrameOnAndKeepsLaterSpacing() {
        var c = VideoIdleStamps()
        #expect(c.stamp(captureUS: 1_000_000, mayEndSpell: true) == (1_000_000, false), "the first frame: capture time")
        #expect(c.stamp(captureUS: 1_016_667, mayEndSpell: true) == (1_016_667, false), "motion: capture time")
        #expect(c.stamp(captureUS: 1_216_000, mayEndSpell: false) == (1_216_000, false), "may not end one: its gap")
        #expect(c.stamp(captureUS: 1_216_000 + VideoIdleStamps.minGapUS - 1, mayEndSpell: true).endedSpell == false,
                "under the minimum: no spell")
        let last = 1_216_000 + VideoIdleStamps.minGapUS - 1
        let spell = c.stamp(captureUS: last + 2_000_000, mayEndSpell: true)
        #expect(spell == (last + VideoIdleStamps.gapUS, true), "a spell's frame: a frame on")
        #expect(c.behindUS == 2_000_000 - VideoIdleStamps.gapUS)
        #expect(c.stamp(captureUS: last + 2_016_000, mayEndSpell: true) == (last + VideoIdleStamps.gapUS + 16_000, false),
                "the next keeps its real spacing")
        #expect(c.stamp(captureUS: last + 2_400_000, mayEndSpell: false).stampUS == last + 2_400_000 - c.behindUS,
                "a frame that may not end a spell keeps its gap, behind as before")
        var off = VideoIdleStamps()
        for t: UInt64 in [5, 300_000, 3_000_000, 9_000_000] {
            #expect(off.stamp(captureUS: t, mayEndSpell: false) == (t, false), "never allowed: capture time, exactly")
        }
    }

    /// The mock codec under an id of choice, recording the stamp and the force of every frame it's
    /// handed; holding its frames while `holding` (one may wait: a second is refused as the encoder is
    /// full).
    final class StampEncoder: VideoRegionEncoder {
        let codecID: UInt8
        var maxPendingFrames: Int { 1 }
        private let inner: MockVideoEncoder
        private var onFrame: (([UInt8], Bool, [UInt8]?) -> Void)?
        var holding = false
        private var held: [(data: [UInt8], sync: Bool, config: [UInt8]?)] = []
        private(set) var frames: [(timeUS: UInt64, forced: Bool)] = []

        init(codecID: UInt8) {
            self.codecID = codecID
            inner = MockVideoEncoder(codecID: codecID)
        }

        func start(width: Int, height: Int, onFrame: @escaping ([UInt8], Bool, [UInt8]?) -> Void) -> Bool {
            self.onFrame = onFrame
            return inner.start(width: width, height: height) { [unowned self] data, sync, config in
                if self.holding { self.held.append((data, sync, config)) } else { self.onFrame?(data, sync, config) }
            }
        }

        func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
            frames.append((timeUS, forceSync))
            inner.encode(bgra: bgra, forceSync: forceSync, timeUS: timeUS)
        }

        func release() {
            holding = false
            let frames = held
            held.removeAll()
            for f in frames { onFrame?(f.data, f.sync, f.config) }
        }

        func stop() { inner.stop() }
    }

    /// A 1024 × 512 session whose region codes `codec` on a `StampEncoder`, after a cold start and
    /// five frames of motion 16 ms apart.
    final class Rig {
        let h: Harness
        let encoder: StampEncoder
        var rng: SplitMix64
        /// The capture time of each frame the engine had (`motion`, `click`), in order.
        var captures: [UInt64] = []

        init(idleStamps: Bool, codec: UInt8 = VideoCodec.hevc, seed: UInt64) {
            rng = SplitMix64(seed: seed)
            let encoder = StampEncoder(codecID: codec)
            self.encoder = encoder
            h = Harness(width: 1024, height: 512, video: true, hostCodecs: [codec], viewerCodecs: [codec],
                        encoderFactory: { _ in encoder })
            h.host.videoIdleStamps = idleStamps
            h.frame.fillRandom(&rng)
            h.encodeFrame()  // the cold start forms the region; its first frame is forced
            #expect(h.host.activeVideoRegionCount == 1, "setup: a region")
            for _ in 0..<5 {
                h.run(untilUS: h.now + 16_000)
                h.frame.fillRandom(&rng)
                capture()
            }
        }

        /// A capture of whatever changed in the frame, noted.
        func capture() {
            captures.append(h.now)
            h.encodeFrame()
        }

        /// A click under the region: a 512 × 256 box (32 tiles, not a low-activity change) after
        /// `idleUS` with no capture.
        func click(afterIdleUS idleUS: UInt64) {
            h.run(untilUS: h.now + idleUS)
            h.frame.fillRect(x: 256, y: 128, w: 512, h: 256, &rng)
            capture()
        }

        var stamps: [UInt64] { encoder.frames.map(\.timeUS) }
    }

    @Test func aFrameAfterAnIdleSpellIsStampedAFrameOnAndLaterOnesKeepTheirSpacing() {
        let rig = Rig(idleStamps: true, seed: 11_501)
        #expect(Array(rig.stamps.suffix(5)) == Array(rig.captures.suffix(5)), "motion keeps capture time")
        let before = rig.stamps.count
        rig.click(afterIdleUS: 600_000)
        rig.h.run(untilUS: rig.h.now + 16_000)
        rig.h.frame.fillRect(x: 256, y: 128, w: 512, h: 256, &rig.rng)
        rig.capture()
        #expect(rig.stamps.count == before + 2, "both changes went to the encoder")
        let s = rig.stamps, c = rig.captures
        #expect(s[before] - s[before - 1] == VideoIdleStamps.gapUS, "the idle spell's frame: one frame on")
        #expect(rig.encoder.frames[before].forced == false)
        #expect(s[before + 1] - s[before] == c[c.count - 1] - c[c.count - 2], "the next keeps its real spacing")
        #expect(rig.h.host.stats.videoIdleStamps == 1)
        #expect(rig.h.host.idleStamps.behindUS == (c[c.count - 2] - c[c.count - 3]) - VideoIdleStamps.gapUS)
    }

    @Test func spellsUnderTheMinimumKeepCaptureTime() {
        let rig = Rig(idleStamps: true, seed: 11_502)
        rig.click(afterIdleUS: VideoIdleStamps.minGapUS - 50_000)  // (10 or 24 fps content's gaps and more)
        #expect(rig.stamps.last == rig.captures.last)
        #expect(rig.h.host.stats.videoIdleStamps == 0)
    }

    /// A forced frame (here a sync request's answer) keeps its time's bits: capture time.
    @Test func aForcedFrameAfterAnIdleSpellKeepsCaptureTime() {
        let rig = Rig(idleStamps: true, seed: 11_503)
        rig.h.run(untilUS: rig.h.now + 600_000)
        rig.h.host.noteSyncRequest(region: 0, generation: rig.h.host.regionGeneration)
        rig.click(afterIdleUS: 0)
        #expect(rig.encoder.frames.last?.forced == true, "setup: the click's frame answers the request")
        #expect(rig.stamps.last == rig.captures.last)
        #expect(rig.h.host.stats.videoIdleStamps == 0)
    }

    /// A frame the full encoder refused before the spell ended: the next one carries its time's bits
    /// (a thin link's gate skips, §4.6's capture-time rule).
    @Test func aFrameAfterARefusedOneKeepsCaptureTime() {
        let rig = Rig(idleStamps: true, seed: 11_504)
        rig.encoder.holding = true
        rig.h.run(untilUS: rig.h.now + 16_000)
        rig.h.frame.fillRandom(&rig.rng)
        rig.capture()  // waits in the encoder
        let full = rig.h.host.stats.videoEncoderFullSkips
        rig.h.run(untilUS: rig.h.now + 16_000)
        rig.h.frame.fillRandom(&rig.rng)
        rig.h.encodeFrame()  // refused: the encoder is full
        #expect(rig.h.host.stats.videoEncoderFullSkips == full + 1, "setup: a refused frame")
        rig.encoder.release()
        rig.click(afterIdleUS: 600_000)
        #expect(rig.stamps.last == rig.captures.last, "its time's bits")
        #expect(rig.h.host.stats.videoIdleStamps == 0)
        // The refusal is forgotten once a frame went: the next spell's frame is stamped a frame on.
        let before = rig.stamps.count
        rig.click(afterIdleUS: 600_000)
        #expect(rig.stamps.count == before + 1)
        #expect(rig.stamps[before] - rig.stamps[before - 1] == VideoIdleStamps.gapUS)
    }

    @Test func offOrAnotherCodecKeepsCaptureTime() {
        for (on, codec) in [(false, VideoCodec.hevc), (true, MockVideoEncoder.mockCodecID)] {
            let rig = Rig(idleStamps: on, codec: codec, seed: 11_505)
            rig.click(afterIdleUS: 600_000)
            rig.click(afterIdleUS: 1_000_000)
            #expect(rig.stamps.suffix(7) == rig.captures.suffix(7), "on \(on), codec \(codec)")
            #expect(rig.h.host.stats.videoIdleStamps == 0)
            #expect(rig.h.host.idleStamps.behindUS == 0)
        }
    }

    @Test func theToggleIsNamedAsDocumentedOffByDefaultAndLogged() {
        let toggle = RuntimeToggle.hostVideoIdleStamps
        #expect(toggle.defaultsKey == "glassact.host.videoIdleStamps")
        #expect(toggle.environmentVariable == "GLASSACT_HOST_VIDEO_IDLE_STAMPS")
        #expect(!toggle.defaultOn)
        #expect(RuntimeToggle.hostExperiments.contains(toggle))
        #expect(RuntimeToggle.logLine(RuntimeToggle.hostExperiments).contains("glassact.host.videoIdleStamps="))
    }
}
