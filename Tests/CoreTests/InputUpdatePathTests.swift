import Foundation
import Testing
import GlassActWire
@testable import GlassActCore
import GlassActTestSupport

/// darko-display Wave 10B, the Host's stage probe: input → update split by the path that carried
/// the first update (`HostStats.inputUpdate{Lossless,VideoForm,VideoLive}*`): tile datagrams, a
/// region formed after the input (its sync frame), or a region already live. Explicit dirty rects
/// throughout.
@Suite struct InputUpdatePathTests {
    typealias Rig = SaturatedFormationTests.Rig

    private func key(_ rig: Rig) {
        rig.host.handleControl(Data(ControlMessage.input(kind: 5, x: 0, y: 0, a: 0, b: 0).encoded()), nowUS: rig.now)
    }

    private func counts(_ host: HostEngine) -> (Int, Int, Int) {
        (host.stats.inputUpdateLosslessCount, host.stats.inputUpdateVideoFormCount, host.stats.inputUpdateVideoLiveCount)
    }

    @Test func aKeyAnsweredByTilesIsLossless() {
        let rig = Rig(seed: 10_101)
        key(rig)
        rig.now += 5_000
        rig.frame.fillRect(x: 0, y: 0, w: 64, h: 64, &rig.rng)
        rig.encode([SaturatedFormationTests.tile0])
        #expect(counts(rig.host) == (1, 0, 0))
        #expect(rig.host.stats.inputUpdateLosslessUSSum == 5_000)
        #expect(rig.host.stats.inputUpdateCount == 1 && rig.host.stats.inputUpdateUSSum == 5_000)
    }

    /// Both batches open: the motion the key started forms a region on the saturated tick, and
    /// its sync frame is the first update: the formation's path.
    @Test func aKeyAnsweredByAFormingRegionIsVideoForm() {
        let rig = Rig(seed: 10_102)
        rig.openTwoBatches()
        key(rig)
        rig.now += 3_000
        rig.moveBox()
        rig.encode([SaturatedFormationTests.box], stepUS: 2_000)
        #expect(rig.host.activeVideoRegionCount == 1, "setup: the region formed on the saturated tick")
        #expect(counts(rig.host) == (0, 1, 0))
        #expect(rig.host.stats.inputUpdateVideoFormUSSum == 3_000)
    }

    /// A key while the region is live, answered by its next frame.
    @Test func aKeyAnsweredByALiveRegionIsVideoLive() {
        let rig = Rig(seed: 10_103)
        rig.openTwoBatches()
        rig.moveBox()
        rig.encode([SaturatedFormationTests.box], stepUS: 2_000)
        #expect(rig.host.activeVideoRegionCount == 1)
        rig.now += 4_000
        key(rig)
        rig.now += 6_000
        rig.moveBox()
        rig.encode([SaturatedFormationTests.box], stepUS: 2_000)
        #expect(counts(rig.host) == (0, 0, 1))
        #expect(rig.host.stats.inputUpdateVideoLiveUSSum == 6_000)
        #expect(rig.host.stats.inputUpdateCount == 1)
    }

    /// The send-busy skips keep their old counter, under their log name.
    @Test func sendBusySkipsAreTheINV4Drops() {
        let rig = Rig(seed: 10_104)
        rig.openTwoBatches()
        let before = rig.host.stats.batchesDropped
        rig.encode([SaturatedFormationTests.tile0], stepUS: 2_000)
        #expect(rig.host.stats.batchesDropped == before + 1)
        #expect(rig.host.stats.sendBusySkips == rig.host.stats.batchesDropped)
    }
}
