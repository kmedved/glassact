import Foundation
import GlassActTransport
import GlassActWire

/// The skip-to-now generation restart (darko-display Wave 7.4, an A/B: `videoGenerationSkip`,
/// `RuntimeToggle.hostVideoGenerationSkip`, off by default; §4.6). HostEngine extension:
/// encodeQueue-confined like the engine itself.
///
/// After a stall the reliable video stream drains what it held before anything newer: the
/// viewer sees the stall's stale frames first, for as long as they take. When the judgement
/// (`VideoGenerationSkip`) says the stream is head-of-line blocked — stale video the viewer
/// hasn't got, a fresh capture waiting, the path just back — the region moves to its next
/// generation in place, as a codec upgrade does (`upgradeRegionCodec`): a new encoder of the
/// same codec, the transport resets the old stream and opens a new one
/// (`GlassActTransport.restartVideoStream`), and a VIDEO_START and a sync frame of the newest
/// capture go first on it. No STOP and no repaint. Not for a region whose encoder can't run
/// beside a second one (`VideoRegionEncoder.supportsConcurrentReplacement`: Glass Act's AV1).
/// The Viewer keeps the overlay it shows until the new generation's sync frame decodes over it,
/// and drops whatever of the old generation still reaches it (§5).
///
/// The replacement encoder starts without holding the engine's queue (`VideoRegionEncoder.startAsync`:
/// VideoToolbox makes its session on its own queue, which can take up to its 2 s start timeout), at
/// most one at a time (`genSkipPrep`). Nothing of the skip happens until it answers: the old stream
/// goes on meanwhile. Then, on the engine's queue, the skip is judged again from scratch — the same
/// region and generation, not paused, not about to dissolve, and still due on what the transport
/// says now — and only then is the stream restarted; otherwise the new encoder is stopped and the
/// region carries on as it was.
///
/// Claims stay as a codec upgrade keeps them (`collectUpgradeClaims`: what the old stream still
/// shows or owes), plus the tiles whose REVEAL the viewer may not have got: abandoned with the
/// stream, they may still show old video, so they're marked so (`overlayUnrevealed`) before
/// anything else reads the claims, and a dissolve before the new generation's first frame repaints
/// or reclaims them as any unrevealed tile. A REVEAL is known delivered once the transport's
/// acknowledged prefix covers it (`revealStreamOffset`); the region's START must be, too, or no
/// skip (whatever the stream lost before it would be unknown). The region keeps its chroma: a
/// 4:4:4 region's new encoder is asked for it again, and `regionChroma` follows what it took.
extension HostEngine {
    /// Once per `tick`, after its quiet dissolve. Off (`videoGenerationSkip` false), or a transport
    /// that doesn't count unacknowledged video: nothing.
    func checkGenerationSkip(nowUS: UInt64) {
        // A start that never answers (VideoToolbox's own timeout is 2 s) holds no later skip.
        if let prep = genSkipPrep, Self.elapsedUS(nowUS, since: prep.sinceUS) > Self.videoEncoderStallUS {
            genSkipPrep = nil
        }
        guard generationSkipDue(nowUS: nowUS) != nil, genSkipPrep == nil else { return }
        beginGenerationSkip(nowUS: nowUS)
    }

    /// Observes the stream (`VideoGenerationSkip.observe`) and judges the skip now: the engine's
    /// offset the viewer has (`delivered`) when it's due, else nil. Never for a region whose
    /// encoder can't run beside its replacement (`supportsConcurrentReplacement` false: Glass
    /// Act's AV1, whose start would take the one encoder from the region's stream before the
    /// skip is sure to happen).
    func generationSkipDue(nowUS: UInt64) -> UInt64? {
        guard videoGenerationSkip, !videoRestartRefused, let unacked = transport.videoUnackedBytes else { return nil }
        genSkip.observe(nowUS: nowUS, handed: videoHandedBytes, unsent: transport.videoBacklogBytes, unacked: unacked)
        let delivered = videoHandedBytes &- min(videoHandedBytes, UInt64(max(0, unacked)))
        guard state == .running, regionActive, regionStartSent, !contentPaused,
              regionEncoder?.supportsConcurrentReplacement == true,
              regionStartOffset <= delivered, !regionQuietDue(nowUS: nowUS) else { return nil }
        let syncFrames = stats.videoRegionsFormed + stats.videoRefreshes + stats.videoSyncRequestSyncs
            + stats.videoCodecUpgrades + stats.videoGenerationSkips
        let syncBytes = syncFrames > 0 ? stats.videoSyncBytesSent / syncFrames : 0
        let fresh = regionDemandUS != 0 && Self.elapsedUS(nowUS, since: regionDemandUS) <= VideoGenerationSkip.freshWaitUS
        guard genSkip.due(nowUS: nowUS, unacked: unacked, freshWaiting: fresh, rate: videoLinkBytesPerSecond,
                          syncBytes: syncBytes) else { return nil }
        return delivered
    }

    /// What the video stream is known to carry (bytes/s): the link estimate or the video gate's
    /// measured rate, else what the startup ramp has shown clean (uncapped: the ceiling).
    var videoLinkBytesPerSecond: Int {
        let video = videoRate.rate > 0 ? videoRate.rate
            : videoRate.startupCap.map { $0 / 8 } ?? VideoRateController.maxRate
        return max(linkCapacityBytesPerSecond, video)
    }

    /// The skip is due (`checkGenerationSkip`): a new encoder of the region's codec, started
    /// without holding the engine's queue; `generationSkipPrepared` takes its answer. A 4:4:4
    /// region's is asked for 4:4:4 again (before its start, as at a formation).
    func beginGenerationSkip(nowUS: UInt64) {
        guard let factory = videoEncoderFactory, let encoder = factory(regionCodec) else { return }
        if regionChroma.isFull { encoder.setChroma444(true) }
        // The motion scale (Wave 10A) carries over: a skip mustn't put a 50 % stream back at full
        // size on the link that needed it.
        if !regionChroma.isFull, effectiveMotionScalePercent < 100,
           regionCodec == VideoCodec.hevc {
            encoder.setMotionScale(effectiveMotionScalePercent)
        }
        let prep = GenerationSkipPrep(encoder: encoder, fromGeneration: regionGeneration, rect: regionPixelRect,
                                      codec: regionCodec, sinceUS: nowUS)
        genSkipPrep = prep
        let generation = prep.fromGeneration &+ 1
        encoder.startAsync(width: prep.rect.w, height: prep.rect.h, onFrame: { [weak self] data, sync, config in
            self?.videoEncoderDelivered(generation: generation, data: data, sync: sync, config: config)
        }, completion: { [weak self] started in
            guard let self else {
                if started { prep.encoder.stop() }
                return
            }
            self.generationSkipPrepared(prep, started: started)
        })
    }

    /// The replacement encoder answered (engine queue; inline from `beginGenerationSkip`, or
    /// later). Abandoned or superseded, or the skip no longer due: stopped, nothing changes. A new
    /// encoder that won't start leaves the stream as it is.
    func generationSkipPrepared(_ prep: GenerationSkipPrep, started: Bool) {
        guard genSkipPrep === prep else {
            if started { prep.encoder.stop() }
            return
        }
        genSkipPrep = nil
        guard started else { return }
        // (The judgement's last reading, or the engine's clock if it has one: no earlier.)
        let nowUS = max(clock?() ?? 0, genSkip.observedUS)
        let r = regionPixelRect
        guard regionActive, regionGeneration == prep.fromGeneration, regionCodec == prep.codec,
              r.x == prep.rect.x, r.y == prep.rect.y, r.w == prep.rect.w, r.h == prep.rect.h,
              let delivered = generationSkipDue(nowUS: nowUS) else {
            prep.encoder.stop()
            stats.videoGenerationSkipsAbandoned += 1
            traceDrag("region generation skip abandoned now=\(nowUS) generation=\(prep.fromGeneration) "
                      + "live=\(regionActive ? Int64(regionGeneration) : -1)")
            return
        }
        skipVideoGeneration(prep, nowUS: nowUS, delivered: delivered)
    }

    /// The skip itself (`generationSkipPrepared` found it still due; `delivered`: the engine's
    /// offset the viewer has). A transport that won't restart (`restartVideoStream` false) leaves
    /// the stream as it is, and isn't asked again this session.
    func skipVideoGeneration(_ prep: GenerationSkipPrep, nowUS: UInt64, delivered: UInt64) {
        let encoder = prep.encoder
        guard transport.restartVideoStream() else {
            encoder.stop()
            videoRestartRefused = true
            stats.videoGenerationSkipsRefused += 1
            return
        }
        // The old encoder's frames still in it come back under the old generation and are
        // dropped (`videoEncoderDelivered`); its frames on the old stream are gone with it.
        regionEncoder?.stop()
        // REVEALs the viewer may not have got went with the stream: their tiles may show the old
        // generation's video again, so they're unrevealed (INV-3), whatever claims the new
        // generation's first frame makes. Marked before anything reads them: the upgrade's
        // claims below, and a dissolve before that first frame (its STOP, its repaint, and
        // `reclaimOverlaidTile` for a tile that reverts before its repaint goes).
        var reclaimed = 0
        if handoffActive {
            let (c0, r0, c1, r1) = regionTileBox
            for row in r0...r1 {
                for col in c0...c1 {
                    let idx = row * grid.cols + col
                    guard revealStreamOffset[idx] > delivered, !overlayUnrevealed[idx] else { continue }
                    overlayUnrevealed[idx] = true
                    reclaimed += 1
                }
            }
        }
        // As a codec upgrade's (`upgradeRegionCodec`), which claims every unrevealed tile.
        let selective = handoffActive && firstBatchSent && selectiveInitialClaims
            && (regionStartSent || regionSelectiveClaims)
        if selective { collectUpgradeClaims() }
        regionShownGeneration = regionGeneration  // (its START reached the viewer: `generationSkipDue`)
        regionGeneration = prep.fromGeneration &+ 1
        beginRegionStream(encoder, codec: prep.codec, nowUS: nowUS)
        if selective { regionSelectiveClaims = true }
        generationSkipSyncOwed = true
        // The region's chroma is what the new encoder runs (Wave 7.5): a 4:4:4 region whose new
        // encoder refused it is 4:2:0 from here.
        let full = encoder.chroma444Active
        let chromaChanged = full != regionChroma.isFull
        if chromaChanged { regionChroma = full ? .full : .encoderRefused }
        // The old stream's backlog went with it: not a drain reading.
        videoRate.noteStreamRestart()
        genSkip.noteSkip(nowUS: nowUS, offset: videoHandedBytes)
        stats.videoGenerationSkips += 1
        stats.videoGenerationSkipReclaims += reclaimed
        traceDrag("region generation skip tick=\(videoTickCounter) now=\(nowUS) generation=\(regionGeneration) "
                  + "reclaimed=\(reclaimed) claims=\(formationClaims.count) bytesOut=\(stats.bytesOut)")
        if chromaChanged { onVideoCodecChanged?(prep.codec) }
        submitRegionFrame(forceSync: true)
    }

    /// A REVEAL just went (`reveal`, its tile bitmap): its tiles' offset in the video stream, for
    /// the skip to tell whether the viewer has it (`skipVideoGeneration`).
    func noteRevealOffsets(_ reveal: [UInt8]) {
        let end = videoHandedBytes
        for (i, byte) in reveal.enumerated() where byte != 0 {
            for bit in 0..<8 where byte & (1 << UInt8(bit)) != 0 {
                let idx = i * 8 + bit
                if idx < revealStreamOffset.count { revealStreamOffset[idx] = end }
            }
        }
    }
}

/// A generation skip's replacement encoder while it starts (`HostEngine.beginGenerationSkip`), and
/// what the skip was judged on: the region (its generation, rect and codec) it would replace.
/// Engine queue only; the encoder is the encoder's own until `startAsync` answers.
/// A motion-scale step's replacement encoder while it starts (`HostEngine.rescaleRegion`).
final class RescalePrep {
    let encoder: any VideoRegionEncoder
    let fromGeneration: UInt32
    let rect: (x: Int, y: Int, w: Int, h: Int)
    let codec: UInt8
    let percent: Int

    init(encoder: any VideoRegionEncoder, fromGeneration: UInt32, rect: (x: Int, y: Int, w: Int, h: Int),
         codec: UInt8, percent: Int) {
        self.encoder = encoder
        self.fromGeneration = fromGeneration
        self.rect = rect
        self.codec = codec
        self.percent = percent
    }
}

final class GenerationSkipPrep {
    let encoder: any VideoRegionEncoder
    let fromGeneration: UInt32
    let rect: (x: Int, y: Int, w: Int, h: Int)
    let codec: UInt8
    let sinceUS: UInt64

    init(encoder: any VideoRegionEncoder, fromGeneration: UInt32, rect: (x: Int, y: Int, w: Int, h: Int),
         codec: UInt8, sinceUS: UInt64) {
        self.encoder = encoder
        self.fromGeneration = fromGeneration
        self.rect = rect
        self.codec = codec
        self.sinceUS = sinceUS
    }
}
