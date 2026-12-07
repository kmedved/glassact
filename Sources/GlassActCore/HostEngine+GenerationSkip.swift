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
/// capture go first on it. No STOP and no repaint. The Viewer keeps the overlay it shows until
/// the new generation's sync frame decodes over it, and drops whatever of the old generation
/// still reaches it (§5).
///
/// Claims stay as a codec upgrade keeps them (`collectUpgradeClaims`: what the old stream
/// still shows or owes), plus the tiles whose REVEAL the viewer may not have got: abandoned with
/// the stream, they may still show old video. A REVEAL is known delivered once the transport's
/// acknowledged prefix covers it (`revealStreamOffset`); the region's START must be, too, or no
/// skip (whatever the stream lost before it would be unknown).
extension HostEngine {
    /// Once per `tick`. Off (`videoGenerationSkip` false), or a transport that doesn't count
    /// unacknowledged video: nothing.
    func checkGenerationSkip(nowUS: UInt64) {
        guard videoGenerationSkip, !videoRestartRefused, let unacked = transport.videoUnackedBytes else { return }
        genSkip.observe(nowUS: nowUS, handed: videoHandedBytes, unsent: transport.videoBacklogBytes, unacked: unacked)
        let delivered = videoHandedBytes &- min(videoHandedBytes, UInt64(max(0, unacked)))
        guard state == .running, regionActive, regionStartSent, !contentPaused,
              regionStartOffset <= delivered else { return }
        let syncFrames = stats.videoRegionsFormed + stats.videoRefreshes + stats.videoSyncRequestSyncs
            + stats.videoCodecUpgrades + stats.videoGenerationSkips
        let syncBytes = syncFrames > 0 ? stats.videoSyncBytesSent / syncFrames : 0
        let fresh = regionDemandUS != 0 && Self.elapsedUS(nowUS, since: regionDemandUS) <= VideoGenerationSkip.freshWaitUS
        guard genSkip.due(nowUS: nowUS, unacked: unacked, freshWaiting: fresh, rate: videoLinkBytesPerSecond,
                          syncBytes: syncBytes) else { return }
        skipVideoGeneration(nowUS: nowUS, delivered: delivered)
    }

    /// What the video stream is known to carry (bytes/s): the link estimate or the video gate's
    /// measured rate, else what the startup ramp has shown clean (uncapped: the ceiling).
    var videoLinkBytesPerSecond: Int {
        let video = videoRate.rate > 0 ? videoRate.rate
            : videoRate.startupCap.map { $0 / 8 } ?? VideoRateController.maxRate
        return max(linkCapacityBytesPerSecond, video)
    }

    /// The skip itself (`checkGenerationSkip` found it due; `delivered`: the engine's offset the
    /// viewer has). A new encoder that won't start leaves the stream as it is; a transport that
    /// won't restart (`restartVideoStream` false) does too, and isn't asked again this session.
    func skipVideoGeneration(nowUS: UInt64, delivered: UInt64) {
        guard let factory = videoEncoderFactory, let encoder = factory(regionCodec) else { return }
        let generation = regionGeneration &+ 1
        let r = regionPixelRect
        guard encoder.start(width: r.w, height: r.h, onFrame: { [weak self] data, sync, config in
            self?.videoEncoderDelivered(generation: generation, data: data, sync: sync, config: config)
        }) else { return }
        guard transport.restartVideoStream() else {
            encoder.stop()
            videoRestartRefused = true
            stats.videoGenerationSkipsRefused += 1
            return
        }
        // The old encoder's frames still in it come back under the old generation and are
        // dropped (`videoEncoderDelivered`); its frames on the old stream are gone with it.
        regionEncoder?.stop()
        // As a codec upgrade's (`upgradeRegionCodec`), plus REVEALs the viewer may not have got.
        let selective = handoffActive && firstBatchSent && selectiveInitialClaims
            && (regionStartSent || regionSelectiveClaims)
        var reclaimed = 0
        if selective {
            let (c0, r0, c1, r1) = regionTileBox
            for row in r0...r1 {
                for col in c0...c1 {
                    let idx = row * grid.cols + col
                    guard revealStreamOffset[idx] > delivered, !overlayUnrevealed[idx] else { continue }
                    claimMarks[idx] = true
                    reclaimed += 1
                }
            }
            collectUpgradeClaims()
        }
        regionShownGeneration = regionGeneration  // (its START reached the viewer: `checkGenerationSkip`)
        regionGeneration = generation
        beginRegionStream(encoder, codec: regionCodec, nowUS: nowUS)
        if selective { regionSelectiveClaims = true }
        generationSkipSyncOwed = true
        // The old stream's backlog went with it: not a drain reading.
        videoRate.noteStreamRestart()
        genSkip.noteSkip(nowUS: nowUS, offset: videoHandedBytes)
        stats.videoGenerationSkips += 1
        stats.videoGenerationSkipReclaims += reclaimed
        traceDrag("region generation skip tick=\(videoTickCounter) now=\(nowUS) generation=\(generation) "
                  + "reclaimed=\(reclaimed) claims=\(formationClaims.count) bytesOut=\(stats.bytesOut)")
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
