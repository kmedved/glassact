public import Foundation
public import GlassActWire
import GlassActCodec
public import GlassActTransport
import os

public struct HostStats: Sendable {
    public init() {}
    public var cacheStoresSent = 0
    public var cacheRefsSent = 0
    public var scrollsSent = 0
    public var scrollSatisfiedTiles = 0
    public var bytesOut = 0
    public var datagramsSent = 0
    public var tilesSent = 0
    public var batchesSent = 0
    /// Captures INV-4 skipped because sending was busy (both batches open, or the pacer holding
    /// more than its limit; §4.3 step 1): the Host's `send-busy-skips`. Not ScreenCaptureKit's own
    /// drops (the app's latest slot superseding an unprocessed frame, its `superseded` count).
    public var batchesDropped = 0
    /// `batchesDropped` by its log name (darko-display Wave 10B).
    public var sendBusySkips: Int { batchesDropped }
    public var lastTickQualifiedTiles = 0
    public var acksReceived = 0
    public var webpProbes = 0
    public var webpProbesSkipped = 0
    public var videoRegionsFormed = 0
    /// Of those, formed on a tick INV-4 dropped (both batches open), §4.6.
    public var videoSaturatedForms = 0
    /// Still periods under a live region judged costly to settle (§4.6):
    /// handoff records from 1 s; of those, the ones whose region was also
    /// held instead of dissolved (only with `HostEngine.settleHold`).
    public var videoSettlesCostly = 0
    public var videoSettlesHeld = 0
    /// The fast focus settle (§4.6, `HostEngine.fastFocusSettle`): still
    /// periods it engaged for, the handoff records its waves scheduled, and
    /// the waves its gate held back (a queue, or video waiting to send).
    public var fastFocusSettles = 0
    public var fastFocusRecords = 0
    public var fastFocusWavesBlocked = 0
    /// The thin-link settle budget (§4.6, `HostEngine.thinLinkSettleBudget`): background repaint
    /// tiles it held for a later tick, the bytes of background tiles sent while it paced them,
    /// dissolves it judged costly on a thin link (each arms the re-form hold), the holds that put
    /// a formation off (each once, however many ticks it held), and the holds heavy motion ended
    /// early (`thinLinkHoldBreakTicks`).
    public var thinLinkDeferredTiles = 0
    public var thinLinkBackgroundBytes = 0
    public var thinLinkCostlyDissolves = 0
    public var thinLinkReformsHeld = 0
    public var thinLinkHoldsBroken = 0
    /// Tiles a dissolve sent again (its repaint; ~0 once records settled).
    public var videoDissolveRepaintTiles = 0
    public var videoRegionsDissolved = 0
    /// Re-sharpening keyframes: the region went quiet after a large change.
    public var videoRefreshes = 0
    /// Region tiles handed back to their exact canvas copy while the region
    /// kept running: by REVEAL (the canvas already held them) and by a
    /// confirmed lossless record.
    public var overlayHandoffReveals = 0
    public var overlayHandoffRecords = 0
    public var videoFramesSent = 0
    public var videoBytesSent = 0
    /// Of `videoBytesSent`, the sync frames' (a region's first picture,
    /// re-sharpens, answered sync requests).
    public var videoSyncBytesSent = 0
    public var videoBacklogSkips = 0
    /// Frames the gate skipped because the encoder still had its
    /// `maxPendingFrames` in flight: the encoder, not the link, is
    /// behind.
    public var videoEncoderFullSkips = 0
    /// Sessions' video given up because a frame stayed in the encoder past
    /// `HostEngine.videoEncoderStallUS` (0 or 1 per engine).
    public var videoEncoderStalls = 0
    /// Input → update latency (`noteUpdateSent`): from a viewer's key,
    /// click, scroll or text arriving to the first update that leaves after
    /// it (tile datagrams or a video frame). The host's share of
    /// responsiveness; the round trip is the rest. Sum, count, session max.
    public var inputUpdateUSSum: UInt64 = 0
    public var inputUpdateCount = 0
    public var inputUpdateMaxUS: UInt64 = 0
    /// The same split by the path that carried that first update (darko-display Wave 10B, the
    /// stage probe; `InputUpdatePath`): tile datagrams; a video frame of a region formed after
    /// the input arrived (its sync frame: the formation's cost); a frame of a region already live
    /// then. Sums and counts as above; their counts add up to `inputUpdateCount`.
    public var inputUpdateLosslessUSSum: UInt64 = 0
    public var inputUpdateLosslessCount = 0
    public var inputUpdateVideoFormUSSum: UInt64 = 0
    public var inputUpdateVideoFormCount = 0
    public var inputUpdateVideoLiveUSSum: UInt64 = 0
    public var inputUpdateVideoLiveCount = 0
    /// Regions formed on another codec because the link had no room for the
    /// preferred AV1 (`LinkRoomPolicy`).
    public var videoRegionsWithoutAV1 = 0
    /// Regions formed HEVC Main 4:4:4 (Wave 7.5, `HostEngine.regionChroma`).
    public var videoRegionsHEVC444 = 0
    /// Live regions moved to a codec the link came to allow ahead of theirs
    /// (`upgradeRegionCodec`: AV1 once the link has room or its encoder is ready).
    public var videoCodecUpgrades = 0
    /// Submit → delivery time of encoded frames, summed (with `clock`;
    /// virtual-time rigs record 0), and how many.
    public var videoEncodeUSSum: UInt64 = 0
    public var videoEncodeCount = 0
    /// Capture → handed to the transport, per video frame, summed (with
    /// `clock`, in the capture stamps' clock; 0 where a rig's stamps can't
    /// be compared), and how many: the Host's share of glass-to-glass.
    public var videoFrameAgeUSSum: UInt64 = 0
    public var videoFrameAgeCount = 0
    /// Scroll detection (§4.8): heavy ticks searched for a shift, 2-D probe
    /// searches run, and 2-D searches skipped by the miss backoff.
    public var scrollSearches = 0
    public var scroll2DProbes = 0
    public var scroll2DBackoffSkips = 0
    /// Tiles a dissolve revealed for free (unchanged under the video)
    /// instead of repainting.
    public var overlayTilesRevealed = 0
    /// Regions formed mid-session whose first frame claimed only the tiles
    /// not exact on the viewer's canvas, and the exact tiles left unclaimed.
    public var selectiveFormations = 0
    public var formationTilesLeftExact = 0
    /// Formation tiles claimed although their content hash matched: the
    /// viewer may still show an old region's video there
    /// (`overlayUnrevealed`), or an unacknowledged SCROLL wrote them.
    public var formationClaimsForced = 0
    /// Codec upgrades whose first frame claimed only what still shows (or
    /// owes) video, not the whole region (`collectUpgradeClaims`).
    public var selectiveCodecUpgrades = 0
    /// Tiles outside any region back to their ACKed content while the viewer
    /// may still show video there: marked cold, so a fresh copy newer than
    /// the claim goes out (`reclaimOverlaidTile`).
    public var overlayRevertRepaints = 0
    /// Tiles a scroll repair made unknown inside a live region, unclaimed:
    /// claimed, so video shows them until their handoff.
    public var scrollRepairClaims = 0
    /// Free reveals held back (handoff) or refused (a dissolve's STOP, the
    /// tile repainted absolutely instead) while a SCROLL that wrote the tile
    /// awaits its SCROLL_ACK (`scrollUnconfirmed`).
    public var scrollUnconfirmedHandoffWaits = 0
    public var scrollUnconfirmedDissolveRepaints = 0
    /// The lossless scroll lease: scrolls that granted (or renewed) it, the
    /// formations it held off, and its releases — a search that found no
    /// scroll, residual work piling up (deferred tiles, a saturated tick, a
    /// residual over budget), or a SCROLL_ACK needing a large repair.
    public var scrollLeasesGranted = 0
    public var scrollLeaseFormationsHeld = 0
    public var scrollLeaseReleasesMiss = 0
    public var scrollLeaseReleasesResidual = 0
    public var scrollLeaseReleasesRepair = 0
    /// Encode ticks skipped because the viewer paused content.
    public var ticksPaused = 0
    public var keyframesSent = 0
    public var keyframeBytesSent = 0
    public var keyframeFallbacks = 0
    public var deltasSent = 0
    public var deltaNacksRepaired = 0
    public var scrollDigestRepairs = 0
    public var qualityDowngrades = 0
    public var qualityUpgrades = 0
    /// Prefer sharpness: times the sharper frame-QP ceiling went on, and
    /// times bandwidth pressure took it off again (§4.6).
    public var sharpCeilingOn = 0
    public var sharpCeilingOff = 0
    public var smoothFloorOn = 0
    public var smoothFloorOff = 0
    /// The LAN headroom unlock (§4.9, `lanHeadroomUnlock`): times it went on, and times a queue
    /// spike or pressure took it off again.
    public var videoHeadroomOn = 0
    public var videoHeadroomOff = 0
    /// Wave 10B (`videoBurstBound`): stretches in which the unlock held but the region's motion was
    /// too small for its encoder side (counted once each).
    public var videoHeadroomWithheld = 0
    /// Region encoders handed the stamp-gap cap (`videoPTSGapCapUS`): the
    /// link had room.
    public var videoPTSGapCapOn = 0
    /// The motion scale (darko-display Wave 10A, `motionScaleLadder`): steps down and up the
    /// ladder, regions formed below full size, and in-place rescales of a live region.
    public var videoMotionScaleDowns = 0
    public var videoMotionScaleUps = 0
    public var videoRegionsScaled = 0
    /// Regions whose formation stepped the ladder down on a thin link (Wave 12B, `formThin`).
    public var videoRegionsFormedThin = 0
    public var videoMotionRescales = 0
    /// Rescale encoders that started after the region had moved on (dissolved, another
    /// generation or scale): stopped, nothing changed.
    public var videoMotionRescalesAbandoned = 0
    /// Thin-link motion relief (`thinLinkMotionRelief`) put in force and ended.
    public var videoMotionReliefOn = 0
    public var videoMotionReliefOff = 0
    /// The express slot (Wave 10B, `expressTileSlot`): express batches sent, their tiles, and their
    /// timeouts (each tile then repainted cold, as any batch's).
    public var expressBatches = 0
    public var expressTiles = 0
    public var expressTimeouts = 0
    /// Express batches packed but not sent: over the governor's tokens, or too long on the link at
    /// its rate (`HostEngine.expressFits`).
    public var expressRefusedQueue = 0
    /// Two ticks of churn (Wave 10B, `twoTickVideoForm`): ticks whose churn would have formed a
    /// region, put off to the next tick (their tiles went as records).
    public var videoFormsDeferred = 0
    /// Motion-scale windows judged over budget by the link-fit rule (Wave 11), session-long.
    public var videoMotionOverBudgetWindows = 0
    /// Times the thin-link held settle came into force (`thinLinkHoldVideo`), and regions formed under it.
    public var thinLinkHoldVideoOn = 0
    public var thinLinkHoldVideoRegions = 0
    /// Drains of the retained frame whose churn cast no formation vote (two ticks of churn or a
    /// thin-link hold in force: `encodeTick`'s `retainedFrameDrain`).
    public var videoDrainVotesIgnored = 0
    /// Small changes to an idle region (Wave 10B, `idleRegionLossless`): captures that sent theirs by
    /// records, the region tiles those carried, and the frames that saved (no other change, no
    /// forced sync).
    public var idleRegionLosslessTicks = 0
    public var idleRegionLosslessTiles = 0
    public var idleRegionFramesSaved = 0
    /// The wire bytes of those tiles' records as packed (Wave 11.5): each fragment's record, its
    /// header and payload (`DatagramPacker.recordSize`), not the datagram headers they share
    /// (`routedRecordBytes`). Against `idleRegionLosslessTiles`, what a routed tile really cost.
    public var idleRegionLosslessBytes = 0
    /// Changes to an idle region within `idleRegionLosslessMaxTiles` that went as a frame anyway
    /// (Wave 11): their records over the byte budget (`idleRegionRecordsFit`), or a second change of
    /// 32 tiles or more within `idleRegionLosslessUS` (motion).
    public var idleRegionOverBudget = 0
    public var idleRegionMotionOnVideo = 0
    /// Frames stamped one frame past the last after an idle spell (Wave 11.5, `videoIdleStamps`).
    public var videoIdleStamps = 0
    /// Session reuse (Wave 10B, `videoSessionReuse`): encoders a quiet dissolve parked, regions
    /// that restarted one, reused streams whose first frame failed and got a new encoder at once,
    /// and parked encoders stopped unused (another region formed, or `videoSessionParkUS` passed).
    public var videoSessionsParked = 0
    public var videoSessionsReused = 0
    public var videoSessionReuseRecreated = 0
    public var videoSessionsReleased = 0
    public var governorDeferredTiles = 0
    /// RECEIVED reports whose path read queued while the host held back, not
    /// counted as capacity readings: the stack had over half its window
    /// free and nothing of ours waited (`receivedSpanQueued`).
    public var receivedSpansUnderUsed = 0
    /// Cache slots dropped after a viewer REF miss (DELTA_NACK on a REF).
    public var cacheSlotsPoisoned = 0
    /// Tiles an ACKed cache entry held (by hash) when they qualified: no
    /// codec ran on them, they went to packing as REFs; and those whose
    /// verified lookup then missed (LZ4'd at packing).
    public var cacheEncodesSkipped = 0
    /// Qualifying tiles hot enough to skip VP8L (`hotTileFastCodec`).
    public var hotTileBypasses = 0
    public var cacheCandidateMisses = 0
    /// Scrolls dropped from the SCROLL_ACK repair list before their ACK.
    public var scrollsEvictedUnacked = 0
    /// Regions dissolved because the encoder kept delivering nothing.
    public var videoEncoderFailures = 0
    /// Regions dissolved because the transport lost the video stream.
    public var videoChannelResets = 0
    /// The skip-to-now generation restart (§4.6, `videoGenerationSkip`): skips; restarts the
    /// transport refused (no more tries that session); and tiles a skip unrevealed again (for its
    /// new generation's first frame to claim) because a REVEAL the viewer may not have got went
    /// with the old stream.
    public var videoGenerationSkips = 0
    public var videoGenerationSkipsRefused = 0
    public var videoGenerationSkipReclaims = 0
    /// Replacement encoders that started, by when the skip was no longer due or the region had
    /// moved on (`generationSkipPrepared`): stopped, nothing changed.
    public var videoGenerationSkipsAbandoned = 0
    /// SYNC_REQUESTs for the live region (§4.6), sync frames sent in answer
    /// (requests coalesce: at most one every `syncRequestMinIntervalUS`), and
    /// requests ignored (no live region, or a stale generation).
    public var videoSyncRequests = 0
    public var videoSyncRequestSyncs = 0
    public var videoSyncRequestsIgnored = 0
    /// Qualified tiles deferred because the batch reached its datagram cap.
    public var batchCapDeferredTiles = 0
    public var tileBytesOut = 0 // datagram (tile-record) bytes only — the governed path
    public var lossyFirstPaintsSent = 0
    /// The governor's current refill rate (bytes/s) under the rate policy.
    public var governorRate = 0
    /// The governor's decreases so far, by cause (§4.9): a building queue
    /// (> 60 ms), a severe one (> 200 ms), a loss event.
    public var governorQueueCuts = 0
    public var governorSevereCuts = 0
    public var governorLossCuts = 0
    /// Building-queue readings it held as not its own (app-limited, #143).
    public var governorQueueHolds = 0
    /// The governor's standing-queue estimate at its last decision (µs).
    public var governorQueueUS: UInt64 = 0
    /// Encode time as a share of the capture interval (EWMA, %; 0 when the
    /// host doesn't measure it) — Auto's headroom bound.
    public var encodeDutyPercent = 0
    /// Adaptive datagram pace (bytes/s) and how often it moved.
    public var datagramPaceRate = PaceController.initialRate
    public var paceDecreases = 0
    public var paceIncreases = 0
    /// Batches the pace held as a stall: mostly unconfirmed while the
    /// transport's stack declared next to nothing lost (§4.9).
    public var paceStalls = 0
    /// Silences from the viewer while its re-ACKs were due (path stalls,
    /// §4.9), and the path samples they held that the governor ignored.
    public var pathStalls = 0
    public var pathStallSamplesIgnored = 0
    /// Ticks skipped because the transport's pacer was backlogged (also
    /// counted in batchesDropped).
    public var pacerBacklogSkips = 0
    public var videoColdStarts = 0
    /// INPUT and TEXT_INPUT that arrived before the session opened (HELLO_OK) and were dropped by the
    /// handshake gate (§13; ups and key ups pass it): an in-session rebuild's new engine drops what the
    /// Viewer sent before it answered the new HELLO (darko-display Wave 11, `in_drop_pre_handshake`).
    public var inputsDroppedBeforeHandshake = 0
}

/// Which path carried the first update after an input (`HostStats.inputUpdate*`, darko-display
/// Wave 10B).
public enum InputUpdatePath: Sendable, Equatable {
    /// Tile datagrams (lossless records).
    case lossless
    /// A video frame of a region formed after the input arrived.
    case videoForm
    /// A video frame of a region that was already live when the input arrived.
    case videoLive
}

/// §4 — host engine.
///
/// Queue confinement: every method must be called from one serial context (the
/// app's `encodeQueue`); `@unchecked Sendable` reflects confinement, not
/// internal locking. No actors/await in the pixel path (§2, §8.8). Time is
/// always injected (`nowUS`) so the trace/replay rig is deterministic.
public final class HostEngine: @unchecked Sendable {
    public enum EngineState: Equatable, Sendable {
        case idle
        case helloSent
        case running
        case failed
    }

    struct BatchTile {
        var tileIdx: UInt16
        var hash: UInt64
        var firstDgram: Int32
        var lastDgram: Int32
        /// Tile-cache involvement: 0 none, 1 this send STOREs into cacheSlot,
        /// 2 this send is a REF to cacheSlot.
        var cacheKind: UInt8 = 0
        var cacheSlot: UInt16 = 0
        /// Unconfirmed datagrams still carrying fragments of this tile. The
        /// tile's send is ACK-confirmed only when this reaches zero — for a
        /// fragmented tile, *every* datagram carrying one of its fragments
        /// must be confirmed, else the viewer cannot have applied it (its
        /// reassembly is all-or-nothing) and marking it acked would diverge.
        var remaining: Int32
    }

    struct OpenBatch {
        var active = false
        var frameSeq: UInt32 = 0
        var sendTimeUS: UInt64 = 0
        /// Time for this batch's last datagram to leave the host: its own
        /// bytes plus whatever the transport's pacer still held at send
        /// time, at the pace in effect then. The timeout's serialization
        /// allowance.
        var serializationUS: UInt64 = 0
        /// The same split for path-delay samples: time for what the pacer
        /// held ahead of this batch, and for the batch's own bytes; and how
        /// much of that own time the pacer's instant burst covered (nothing
        /// waited ahead, so the bucket's tokens left at once).
        var aheadUS: UInt64 = 0
        var ownUS: UInt64 = 0
        var burstCreditUS: UInt64 = 0
        /// The adaptive pace this batch was sent at (0 = transport doesn't
        /// pace), the loss controller's generation then, and its own bytes —
        /// the controller's input on resolution.
        var paceRate = 0
        var paceGeneration = 0
        /// The transport stack's declared-lost count when it was sent
        /// (`stackLostPackets`; −1: it keeps none). What it declares while
        /// the batch is out tells loss from a stall (`stackLostSinceSend`).
        var stackLostAtSend = -1
        /// Its first datagram's index among all the transport was handed
        /// (`datagramHandoffUS`).
        var firstDatagramIndex: UInt64 = 0
        var byteSize = 0
        var dgramCnt = 0
        var confirmed: [Bool] = []
        var confirmedCnt = 0
        var tiles: [BatchTile] = []
        /// Per datagram, the first tile entry it carries a record for (tiles
        /// are packed in order and each spans consecutive datagrams, so a
        /// datagram's tiles are the contiguous run starting here). Lets an
        /// ACK touch only the tiles in newly confirmed datagrams — a full scan
        /// would be O(datagrams × tiles), ~47M steps for a 16 MB batch.
        var dgramFirstTile: [Int32] = []
    }

    public let grid: TileGrid
    public private(set) var state: EngineState = .idle
    public internal(set) var stats = HostStats()
    public internal(set) var srttUS: UInt64 = 0
    /// The latest PING round trip, unsmoothed, when it came back, and the
    /// best seen: a queueing reading that's at most a second old.
    var pingRTTLatestUS: UInt64 = 0
    var pingRTTAtUS: UInt64 = 0
    var pingRTTMinUS: UInt64 = .max
    /// The video gate also cuts on the latest PING's queue reading, not only
    /// the transport's smoothed one (`videoPingQueueUS`). Off only to
    /// measure against (the bench).
    public var freshQueueSignal = true
    /// What the link delivers, from the viewer's RECEIVED reports, which
    /// this host asks for in HELLO (`WireCaps.deliveryReports`). Off only to
    /// measure against (the bench).
    public var requestDeliveryReports = true
    var linkEstimate = LinkEstimate()
    /// When the host last held back something it had to send, and when the
    /// stretch of that it's in began (`hostLimited`).
    var lastLimitedUS: UInt64 = 0
    var limitedSinceUS: UInt64 = 0
    public var linkDeliveredBytesPerSecond: Int { linkEstimate.deliveredBytesPerSecond(nowUS: lastEncodeNowUS) }
    public var linkCapacityBytesPerSecond: Int { linkEstimate.capacityBytesPerSecond(nowUS: lastEncodeNowUS) }
    public var linkReports: Int { linkEstimate.reports }

    let transport: any GlassActTransport
    /// §4.2 per-tile bookkeeping + owed-send queues (TileLedger).
    var ledger: TileLedger
    /// The two regular batch slots (INV-4), and the express slot (`expressSlot`, Wave 10B).
    var batches = [OpenBatch(), OpenBatch(), OpenBatch()]
    var nextFrameSeq: UInt32 = 1
    private var deframer = ControlDeframer()
    let tileScratch: UnsafeMutableRawBufferPointer
    private let lz4Out: UnsafeMutableRawBufferPointer
    private let bitmapOut: UnsafeMutableRawBufferPointer
    private let encodeOut: UnsafeMutableRawBufferPointer
    struct EncodedMeta {
        var opcode: UInt8 = 0
        var length: Int32 = 0
        /// VP8L probe result for routing memory: 0 = not attempted,
        /// 1 = won decisively (≥ 1/16 below the cheap best — worth the probe
        /// time), 2 = lost, failed the smaller-than-RAW gate, or won by a
        /// margin too thin to buy its ~240 µs (photographic tiles: LZBITMAP
        /// lands within tenths of a percent of VP8L, measured on the video
        /// synth — a hair-thin win still routes the position away).
        var webpOutcome: UInt8 = 0
    }
    var encodeMeta: ContiguousArray<EncodedMeta>
    var qualTiles = ContiguousArray<Int32>()
    private var qualHashes = ContiguousArray<UInt64>()
    // Codec routing memory (positional; design from BENCHMARKS "Codec
    // routing measurement"): no cheap static signal separates AA text
    // (LZ4-hostile, VP8L-friendly) from photographic content (hostile to
    // both), but content *class* is positionally coherent even when exact
    // pixels churn — so the expensive codec's own outcome, remembered per
    // tile position, is the classifier.
    // A tile whose VP8L probe fails to win *decisively* (photographic tiles:
    // LZBITMAP lands within tenths of a percent of VP8L, so a strict win can
    // still be worthless) skips VP8L for `webpBackoff` subsequent probes
    // (8, doubling to 64 on repeated failure); a decisive win clears the
    // backoff. Byte regret is bounded by one backoff window
    // after a class change; on photographic churn ≥ 87 % of probe time is
    // avoided.
    private var webpSkips: ContiguousArray<UInt8>
    private var webpBackoff: ContiguousArray<UInt8>
    private var webpTryFlags: ContiguousArray<UInt8>
    // DELTA (§4.8) — per-qualifying-tile ACKed base hash (0 = delta ineligible). A
    // tile qualifies for a delta only when quiescent-acked: the viewer's
    // content is then provably the ACKed shadow, which the encoder holds
    // pixel-for-pixel.
    private var deltaBases: ContiguousArray<UInt64>
    /// Hot tiles (`hotTileFastCodec`): each tile's last `hotChanges` change
    /// times (a ring per tile, `hotChanges` slots each) and its next slot.
    /// Fixed size from the grid (INV-7).
    var hotChangeUS: ContiguousArray<UInt64>
    var hotChangeNext: ContiguousArray<UInt8>
    /// Qualifying tiles a second, smoothed over ~`sustainedRateWindowUS`.
    var sustainedTileRate = 0.0
    static let webpBackoffInitial: UInt8 = 8
    static let webpBackoffMax: UInt8 = 64

    // Video (§4.6): pinned full-screen HEVC on the dedicated video
    // stream, drawn by the viewer as an overlay above the canvas. The only
    // multi-frame state in the system.
    //
    // Lifecycle: churn on ≥ `pinnedFormMinTiles` tiles forms one full-screen
    // region (generation++, encoder session, VIDEO_START once config
    // arrives). While active, region tiles are excluded from candidates —
    // no records, no scroll, no cache — except still tiles owed a handoff
    // record; the region ships encoder frames, paced newest-wins by encoder
    // backlog and transport backlog. Quiescence (`regionQuietLimit` quiet
    // ticks, or the matching wall time) dissolves it: VIDEO_STOP reveals the
    // tiles the canvas already holds, and the rest go back through the
    // lossless path. Exactness is restored at settle; the golden bar holds.
    //
    // Codecs: the factory is codec-keyed (a hardware AV1 encoder can slot in
    // beside HEVC). The host's preference order is intersected with the
    // viewer's caps to form `negotiatedVideoCodecs`; a region starts on the
    // first of them whose encoder starts, and VIDEO_START carries its id.
    let videoEncoderFactory: ((UInt8) -> any VideoRegionEncoder?)?
    private let videoCodecPreference: [UInt8]
    /// The factory's AV1 is Glass Act's encoder (the hybrid), not libaom's:
    /// it goes to a viewer offering `videoAV1` or `videoAV1GlassAct`, and
    /// HELLO says so (§3.8). libaom's only to `videoAV1`.
    let videoAV1FromGlassAct: Bool
    var negotiatedVideoCodecs: [UInt8] = []
    // Adaptive quality (bandwidth pressure): level 0 = best; raise on
    // bandwidth pressure (backlog high while the ENCODER keeps up —
    // network-bound, not CPU-bound), lower when healthy.
    var qualityLevel = 0
    var qualityWindowAttempts = 0
    var qualityWindowPressure = 0
    var qualityHealthyStreak = 0
    // Client quality policy (§3.5 QUALITY TLV): bounds the bandwidth loop.
    var policyScaleLevel = 0      // floor from presented scale (<100% → shed detail)
    var policyMaxLevel = 3        // cap from the client's quality floor (QualityFloor)
    var policyPreferSharpness = false // freeze quality, let framerate absorb pressure
    /// The QUALITY the policy came from, for an in-session rebuild to hand
    /// on (`continueSession`): the viewer sends it on connect and when its
    /// scale or preferences change, never on a re-HELLO.
    var clientQuality: (scalePct: Int, floor: UInt8, preferSharpness: Bool, preferSmoothness: Bool)?
    /// Prefer sharpness, on a link with headroom: the encoder runs under
    /// `sharpMaxFrameQP` instead of the default ceiling. Earned by
    /// `sharpHealthyNeeded` pressure-free quality windows in a row; any
    /// pressured window drops it and doubles what the next try needs.
    var sharpCeiling = false
    var sharpHealthyStreak = 0
    var sharpHealthyNeeded = HostEngine.sharpHealthyWindowsMin
    static let sharpMaxFrameQP = 28
    /// Prefer smooth motion, on a thin link: the encoder runs under
    /// `smoothMaxFrameQP` instead of the default ceiling while `linkRoom`
    /// says there's no room (BENCHMARKS "Prefer smooth motion"), with its own
    /// smooth trade on top (`setSmoothMotion`); AV1 is allowed on a thin link
    /// too (`allowedVideoCodecs`).
    var policyPreferSmoothness = false
    var smoothFloor = false
    static let smoothMaxFrameQP = 38
    /// The LAN headroom unlock (darko-display Wave 7.4, an A/B: `RuntimeToggle.hostLANHeadroomUnlock`,
    /// off by default; read when the engine is made): on a clean link carrying video at
    /// `VideoRateController.maxRate`, the video ceiling rises to 80 Mbit/s
    /// (`VideoRateController.headroom`), the encoder's base bitrate to `headroomBitrateCeiling`,
    /// and its frame-QP ceiling tightens to `headroomMaxFrameQP`; all three drop back at once on
    /// the first queue spike or pressure (§4.9). Off: nothing changes.
    public var lanHeadroomUnlock = RuntimeToggle.hostLANHeadroomUnlock.isOn
    /// The unlock as the live encoder has it (`applyVideoHeadroom`).
    var headroomApplied = false
    /// darko-display Wave 10B, Wi-Fi typing over video (an A/B: `RuntimeToggle.hostVideoBurstBound`,
    /// off by default; read when the engine is made): the LAN headroom unlock's encoder side (its
    /// 80 Mbit/s base ceiling and frame-QP 27) goes only to a region with large sustained motion
    /// (`largeMotion`: at least half its tiles changing, smoothed over half a second), so a
    /// video playing in a window under typing keeps the normal ceilings while a full-screen scroll
    /// still gets the unlock; and HEVC bounds its bursts with no link cap too
    /// (`VTHEVCRegionEncoder.boundsUncappedBursts`, read from the same toggle). Off: nothing changes.
    public var videoBurstBound = RuntimeToggle.hostVideoBurstBound.isOn
    /// The share of the region's tiles a serviced capture changed, over the captures that changed
    /// it, time-weighted over `largeMotionWindowUS` (`noteRegionMotion`); the last capture that
    /// changed at least `largeMotionOnShare` of them (a large change); and large motion, on at
    /// `largeMotionOnShare` on the second large change within the window, off under
    /// `largeMotionOffShare`. Kept across regions while motion goes on (a region re-formed
    /// mid-scroll keeps it); a still window expires it all (`expireRegionMotion`).
    var regionMotionShare = 0.0
    var regionMotionShareAtUS: UInt64 = 0
    var regionLargeChangeUS: UInt64 = 0
    var largeMotion = false
    /// The unlock held while small motion kept its encoder side off (counted once a stretch).
    var headroomWithheld = false
    static let largeMotionWindowUS: UInt64 = 500_000
    static let largeMotionOnShare = 0.5
    static let largeMotionOffShare = 0.35
    static let headroomMaxFrameQP = 27
    static let headroomBitrateCeiling = 80_000_000
    static let sharpHealthyWindowsMin = 4
    static let sharpHealthyWindowsMax = 64
    static let maxQualityLevel = 3
    static let videoQualityWindow = 30       // frames per evaluation
    static let videoQualityHealthyWindows = 4 // sustained-healthy windows to recover a level
    private(set) var videoNegotiated = false
    // Last hash observed per tile position (any diff tick, acked or not) —
    // the formation rule's churn signal (`churningCandidateCount`). It must
    // key on the content actually CHANGING between observations:
    // `h != ackedHash` conflates "changed" with "not yet ACKed", and on a
    // slow link (~1 s RTT) a dissolve repaint's cold static tiles then read
    // as churn for the whole ACK round trip — the region re-forms from its
    // own repaint, dissolves, re-colds, and the session livelocks.
    var lastObservedHash: ContiguousArray<UInt64>
    var inRegion: ContiguousArray<Bool>
    // Repaint tiles volunteered into THIS tick's worklist (the drain empties
    // the ledger's repaint queue, so the settle-drain probe widening below
    // needs the per-tick snapshot).
    private var tickSettleVolunteers = 0
    var regionActive = false
    var regionGeneration: UInt32 = 0
    var regionTileBox = (c0: 0, r0: 0, c1: 0, r1: 0)
    var regionPixelRect = (x: 0, y: 0, w: 0, h: 0)
    var regionEncoder: any VideoRegionEncoder?
    var regionStartSent = false
    var regionFrameSeq: UInt32 = 0
    var regionPixels: UnsafeMutableRawBufferPointer?
    var regionScratch: UnsafeMutableRawBufferPointer?
    /// Per 64×64 of the region's frame (raster, `(w + 63) / 64` a row): changed since the frame
    /// last passed to `regionEncoder`, from `diffRegionTiles` (exact, not dirty rects). Passed
    /// with each frame (`encode(…changed:)`) when `regionChangesKnown`: since that encoder's first.
    var regionChanged: UnsafeMutableBufferPointer<UInt8>?
    var regionChangesKnown = false
    var regionFramesPending = 0
    /// When the oldest input not yet followed by an update arrived; 0 none.
    var inputPendingSinceUS: UInt64 = 0
    /// When the live region formed (`formRegion`, engine time): a frame of it closing an input →
    /// update measurement that opened earlier is the formation's (`InputUpdatePath.videoForm`).
    var regionFormedUS: UInt64 = 0
    static let inputUpdateGiveUpUS: UInt64 = 5_000_000
    /// When the oldest frame still in the encoder went in (engine time); 0
    /// with none pending.
    var regionPendingSinceUS: UInt64 = 0
    /// Every negotiated codec's encoder stopped answering this session
    /// (`checkEncoderStall`): no more regions form; lossless tiles carry
    /// everything.
    var videoStalled = false
    /// Codecs whose encoder stopped answering this session, dropped from
    /// `negotiatedVideoCodecs`: regions form on the next codec instead.
    var stalledVideoCodecs: [UInt8] = []
    /// The codec the live region's stream runs (its last VIDEO_START's).
    var regionCodec: UInt8 = 0
    /// The live region tried to move to a better codec and its encoder wouldn't start
    /// (`upgradeRegionCodec`): no more tries until the next region.
    var regionUpgradeFailed = false
    /// After an upgrade, until the new stream's VIDEO_START goes: the generation the Viewer
    /// still shows (its last START), which a dissolve in that window stops.
    var regionShownGeneration: UInt32?
    /// Experiment (the bench's `--no-codec-upgrade`): false keeps a live region's codec until it
    /// dissolves, as before 26.11.3.
    public var upgradesLiveRegions = true
    /// The skip-to-now generation restart (darko-display Wave 7.4, an A/B:
    /// `RuntimeToggle.hostVideoGenerationSkip`, off by default; read when the engine is made):
    /// after a stall that left the video stream head-of-line blocked behind stale frames, the
    /// live region moves to its next generation on a new stream, from the newest capture
    /// (`HostEngine+GenerationSkip`, §4.6). Off: nothing changes.
    public var videoGenerationSkip = RuntimeToggle.hostVideoGenerationSkip.isOn
    /// The motion scale (darko-display Wave 10A, an A/B: `RuntimeToggle.hostMotionScaleLadder`, off
    /// by default; read when the engine is made): with a Viewer that shows reduced HEVC
    /// (`reducedHEVCNegotiated`), a moving region whose HEVC overshoots a thin link's cap is coded
    /// at a fraction of its size (`MotionScaleLadder`), formed so or rescaled in place
    /// (`rescaleRegion`), and back up as the link allows (§4.6). Off: every region at full size.
    public var motionScaleLadder = RuntimeToggle.hostMotionScaleLadder.isOn
    /// Thin-link motion relief (darko-display Wave 10A, an A/B: `RuntimeToggle.hostThinLinkMotionRelief`,
    /// off by default): while the live region is over budget on a link with no room, a 50 ms
    /// stamp-gap cap and a looser frame-QP ceiling (`motionReliefActive`), until the motion stops
    /// or the link has room. Off: nothing changes.
    public var thinLinkMotionRelief = RuntimeToggle.hostThinLinkMotionRelief.isOn
    /// Compressed's held settle on a thinner link (Wave 11, an A/B: `RuntimeToggle.hostThinLinkHoldVideo`,
    /// off by default): while the link's measured capacity (`motionFitCapacityBps`) is under
    /// `thinLinkHoldVideoMaxBps`, a region's quiet limit has the floor `thinLinkHoldVideoFloorTicks`
    /// (as `regionQuietFloorTicks`), so its lossless settle waits ~5 s past the motion.
    public var thinLinkHoldVideo = RuntimeToggle.hostThinLinkHoldVideo.isOn
    static let thinLinkHoldVideoMaxBps = 20_000_000
    /// Compressed's `holdVideoQuietFloorTicks` (darko-display): ~5 s by the wall-time rule.
    static let thinLinkHoldVideoFloorTicks = 215
    /// `thinLinkHoldVideo` in force now (`updateThinLinkHoldVideo`).
    var thinLinkHoldVideoActive = false
    /// The motion budget's judgement and the scale's level (`MotionScaleLadder`), session-long.
    var motionLadder = MotionScaleLadder()
    /// The ladder's level, percent each way (the next region forms at it; 100: full size).
    public var motionScaleLevelPercent: Int { motionLadder.percent }
    /// When the relief began (0: not in force).
    var motionReliefSinceUS: UInt64 = 0
    /// When the motion scale last stepped (0: never): the resolution rung waits it out
    /// (`motionScaleSettleUS`).
    var lastMotionStepUS: UInt64 = 0
    /// After a motion-scale step, this long for it to take effect before the resolution rung's
    /// capacity rules (`ScalePressure`) may count a thin second toward halving the whole capture.
    static let motionScaleSettleUS: UInt64 = 6_000_000
    /// A region forming this long after the last one ended starts the motion scale's ladder over.
    static let motionLadderResetUS: UInt64 = 10_000_000
    /// The Viewer shows HEVC coded smaller than its region (`WireCaps.videoReducedHEVC`).
    public internal(set) var reducedHEVCNegotiated = false
    /// The largest motion scale a region's HEVC may be coded at, percent each way (nil: full size):
    /// an app's fixed choice (darko-display's Compressed mode, in place of halving the capture), on
    /// top of the ladder's. Honoured with the Viewer's bit (`reducedHEVCNegotiated`) whatever
    /// `motionScaleLadder` says; a change moves the live region at once (`rescaleRegion`).
    public var motionScaleCeilingPercent: Int? {
        didSet {
            guard motionScaleCeilingPercent != oldValue, regionActive,
                  regionCodec == VideoCodec.hevc,
                  regionEncoder?.motionScalePercent != effectiveMotionScalePercent else { return }
            rescaleRegion(nowUS: lastEncodeNowUS)
        }
    }
    /// The relief's stamp-gap cap: frames after a run of gate skips get at most this much time's
    /// bits (50 ms: 20 frames a second's worth), not the skipped seconds'.
    static let motionReliefPTSGapCapUS: UInt64 = 50_000
    /// The relief's frame-QP ceiling (the default ceiling is `VTHEVCRegionEncoder.defaultMaxFrameQP`,
    /// 34), and under prefer smooth motion, whose own ceiling is `smoothMaxFrameQP`.
    static let motionReliefMaxFrameQP = 38
    static let motionReliefSmoothMaxFrameQP = 40
    /// The relief ends once the region has been still this long: what's left on screen settles
    /// sharp (records, re-sharpen or the dissolve's lossless repaint).
    static let motionReliefStillUS: UInt64 = 1_000_000
    /// Its judgement: the stream's progress, its frames' ages, the cooldown.
    var genSkip = VideoGenerationSkip()
    /// The transport refused a restart: no more skips this session.
    var videoRestartRefused = false
    /// A skip's replacement encoder while it starts (`VideoRegionEncoder.startAsync`, off the
    /// engine's queue for VideoToolbox): at most one; nil when none.
    var genSkipPrep: GenerationSkipPrep?
    /// A motion-scale step's encoder while it starts (`rescaleRegion`): at most one; nil when none.
    var rescalePrep: RescalePrep?
    /// Inside `submitRegionFrame` (an inline rescale owes its sync frame instead of nesting a submit).
    var submittingRegionFrame = false
    /// When `tick` last tried an owed sync frame on a still screen, and how often it may.
    var owedSyncRetryAtUS: UInt64 = 0
    static let owedSyncRetryUS: UInt64 = 250_000
    /// A skip's new generation hasn't had a frame go to its encoder yet: the next serviced
    /// capture sends one, changed or not.
    var generationSkipSyncOwed = false
    /// Video bytes handed to the transport (`sendVideoMessage`), across streams: the offsets
    /// the skip reads against the transport's unacknowledged count.
    var videoHandedBytes: UInt64 = 0
    /// `videoHandedBytes` once the live generation's START was handed.
    var regionStartOffset: UInt64 = 0
    /// When a serviced capture last found the live region changed.
    var regionDemandUS: UInt64 = 0
    /// Per tile (grid-sized): `videoHandedBytes` once the last REVEAL that included it was
    /// handed (with `videoGenerationSkip`; 0: none).
    var revealStreamOffset = ContiguousArray<UInt64>()
    /// An encoder stopped answering (engine queue): its codec, and whether
    /// video goes on with another (false: lossless tiles from now on).
    public var onVideoEncoderStalled: ((_ codec: UInt8, _ videoContinues: Bool) -> Void)?
    /// Submit times of the frames in flight, oldest at `regionSubmitHead`
    /// (deliveries come back in order). Fixed size: no allocation per frame.
    var regionSubmitUS = [UInt64](repeating: 0, count: HostEngine.videoPendingFramesCap)
    /// The capture each of those frames shows (`currentCaptureUS` at its
    /// submit), the same ring: an encode delivered after a newer tick began
    /// is stamped with its own capture, not the newer one (which read
    /// encode-straddled frames as up to a tick younger on the Viewer's g2g).
    var regionCaptureUS = [UInt64](repeating: 0, count: HostEngine.videoPendingFramesCap)
    var regionSubmitHead = 0
    /// The last delivered frame's stages (telemetry): its capture, submit,
    /// encoder return and hand-off to the transport (engine clock; 0 unknown).
    /// When it leaves the wire is the stack's pacer's (not seen here).
    public internal(set) var lastVideoFrameStages = VideoFrameStages()
    /// Whether the link has room for AV1, judged once a second.
    var linkRoom = LinkRoomPolicy()
    /// The encoder `videoPTSGapCapUS` was last applied to, and what it was.
    var ptsGapCapEncoder: ObjectIdentifier?
    var ptsGapCapApplied: UInt64?
    // Re-sharpen (engine queue): VideoToolbox never re-codes content that
    // stops changing, so whatever a large change got coded at — the startup
    // cap, a thin moment, the frame after a blank first capture — is what
    // the viewer sees for as long as the region lives (e.g. minutes of soft
    // text while a 704×1024 strip animates; BENCHMARKS 'Soft video for
    // minutes: capture-time PTS, QP 34 floor, re-sharpen'). One keyframe
    // once things settle re-codes it at the budget the gap earned.
    /// Region pixels changed by large updates since the last keyframe.
    var refreshDamagePixels = 0
    // Per-tile handoff inside a live region (engine queue). A tile that
    // stops changing goes back to its exact canvas copy while the region
    // keeps running — REVEAL when the canvas already holds its content, else
    // an ordinary lossless record newer than the frame that last claimed it
    // (VideoClaims). Grid-sized.
    /// When each region tile last changed between region frames.
    var regionTileChangedUS = ContiguousArray<UInt64>()
    /// The viewer shows video on the tile (a delivered frame claimed it),
    /// and no lossless record at least as new has been confirmed since.
    var videoShown = ContiguousArray<Bool>()
    /// Stamp of the frame that last claimed the tile.
    var videoClaimSeq = ContiguousArray<UInt32>()
    /// The viewer may still present video on the tile: set by every claim
    /// (`claimTile`) and kept past the region's end, cleared only once the
    /// overlay is known gone there (a REVEAL or a STOP's reveal bit sent, or
    /// a lossless copy at least as new as the claim confirmed,
    /// `noteExactCopyConfirmed`). `videoShown` is the live region's view and
    /// is reset with each region; this is the viewer's: a tile a dissolve
    /// left unrevealed keeps its last video frame there until a newer record
    /// lands, so it is neither "exact" to a later formation
    /// (`computeFormationClaims` claims it) nor done when its content goes
    /// back to the ACKed copy (`reclaimOverlaidTile` sends it afresh).
    var overlayUnrevealed = ContiguousArray<Bool>()
    /// The seq of the newest SCROLL that wrote the tile and isn't acknowledged
    /// yet (0 = none): its ACKed hash is the host's mirror of the op
    /// (`emitScroll`), which the viewer's canvas holds only once the SCROLL
    /// lands. Until then video covering the tile must not be lifted for free
    /// — a REVEAL or a STOP's reveal bit would show the pre-scroll canvas
    /// (the SCROLL rides the control stream, video its own) — so the handoff
    /// keeps it on video and a dissolve repaints it absolutely. Cleared by
    /// its SCROLL_ACK (or eviction) and by a confirmed copy at least as new.
    var scrollUnconfirmed = ContiguousArray<UInt32>()
    /// Scratch marks (grid-sized, all false between uses): the formation's
    /// tiles claimed without a hash (`computeFormationClaims`), and the
    /// tiles a codec upgrade's first frame claims (`collectUpgradeClaims`).
    var claimMarks = ContiguousArray<Bool>()
    /// Still and owed a lossless record: the tile path may send it although
    /// it lies in the region.
    var handoffDue = ContiguousArray<Bool>()
    /// The batch that carried a tile's small change to an idle region as a record (Wave 10B,
    /// `idleRegionLossless`): lost, its tile is owed a handoff record at once (no frame carried
    /// the change, so the Viewer shows the tile older than the screen, canvas or video).
    var routedRecordSeq = ContiguousArray<UInt32>()
    /// The record bytes this tick's batch packed for a tile, on a tick that routes a change to an
    /// idle region (`tickRoutesRegionChange`; written only then, read only for a tile the region's
    /// diff confirms the batch carried, `idleRegionLosslessBytes`).
    var routedRecordBytes = ContiguousArray<Int32>()
    /// The tile's content hash, taken once it went still (0 = not yet).
    var stillHash = ContiguousArray<UInt64>()
    /// When a lossless record last handed the tile back (0 = not recently),
    /// and how long it must now be still before the next record handoff: a
    /// tile video reclaims soon after (a slideshow, a page that keeps
    /// changing) doubles it — the record was bytes thrown away.
    var recordHandoffUS = ContiguousArray<UInt64>()
    var handoffBackoffUS = ContiguousArray<UInt64>()
    /// Selective initial claims (§4.6, Wave 6B): a region formed mid-session
    /// claims, with its first frame, only the tiles not already exact on the
    /// viewer's canvas (`computeFormationClaims`), and a codec upgrade's new
    /// stream only what the old one still shows or owes (`collectUpgradeClaims`);
    /// one formed at cold start claims them all. Off: every first frame
    /// claims the whole region, as before.
    public var selectiveInitialClaims = true
    /// The lossless scroll lease (A/B, `RuntimeToggle.hostLosslessScrollLease`,
    /// off by default): a verified scroll that explains ≥ 70 % of the fresh
    /// damage, its residual within one or two refreshes of the tile budget,
    /// holds video formation off for `scrollLeaseUS` (renewed by each such
    /// scroll): the uncovered strip ships as lossless tiles and the scrolled
    /// text stays exact, instead of the strip's ≥ 32 tiles forming the
    /// full-screen region on the first tick. It ends — video forms on the
    /// next tick that would form it — on a search that finds no scroll,
    /// residual work piling up, or a SCROLL_ACK needing a large repair. Read
    /// from the toggle when the engine is made.
    public var losslessScrollLease = RuntimeToggle.hostLosslessScrollLease.isOn
    /// The forward one-way delay of video frames (Wave 7.2, §4.9): VIDEO_ARRIVAL
    /// reports matched to each frame's hand-off. Asked for
    /// (`WireCaps.videoArrivalReports` in HELLO) only with `forwardOWDTelemetry`
    /// or `forwardOWDQueueControl` on, and logged whenever the viewer reports.
    var forwardOWD = ForwardOWDEstimator()
    /// A/B (`RuntimeToggle.hostForwardOWDTelemetry`, off by default): ask for
    /// the reports for their telemetry alone. With it and the control both off
    /// (the baseline), HELLO doesn't carry the bit and no VIDEO_ARRIVAL is sent.
    /// Set before `start` (read from the toggle when the engine is made).
    public var forwardOWDTelemetry = RuntimeToggle.hostForwardOWDTelemetry.isOn
    /// HELLO's `videoArrivalReports`, when either asks for the reports, and
    /// with it `videoArrivalFirstByte` (Wave 9.1): this host reads a first
    /// byte's arrival when the viewer echoes the bit.
    var arrivalReportsCaps: UInt32 {
        forwardOWDTelemetry || forwardOWDQueueControl ? WireCaps.videoArrivalReports | WireCaps.videoArrivalFirstByte : 0
    }
    /// A/B (`RuntimeToggle.hostForwardOWDQueueControl`, off by default): while
    /// fresh, the forward standing queue, not the transport's RTT queue, is
    /// the video rate's queue signal, in real µs against its own bands
    /// (`VideoRateController.forwardQueueHighUS` 15 ms / `LowUS` 7.5 ms), and
    /// the tile path's queue reading doesn't clamp it. A reverse path that
    /// holds ACKs (the Viewer's radio dozing) inflates the RTT, not this.
    /// Only with `arrivalFirstByteNegotiated` (Wave 9.1): a last byte's
    /// arrival carries the frame's own serialization. Stale or unnegotiated:
    /// the RTT signal, as before. Read from the toggle when the engine is made.
    public var forwardOWDQueueControl = RuntimeToggle.hostForwardOWDQueueControl.isOn
    /// The viewer's VIDEO_ARRIVAL stamps a frame's first byte: this host's
    /// HELLO offered `WireCaps.videoArrivalFirstByte` and its HELLO_OK echoed
    /// it (Wave 9.1, §4.9). Without it a report is the frame's last byte, so
    /// every frame reads its own bytes over the path's rate as queue (100 KB
    /// at 40 Mbit/s: 20 ms, over the 15 ms cut band): the forward signal is
    /// telemetry alone then, and the video rate keeps the RTT's. Set at the
    /// handshake.
    public internal(set) var arrivalFirstByteNegotiated = false

    /// The forward one-way delay's standing queue now, and the newest frame's
    /// (nil before any frame's arrival was matched, or once stale): telemetry.
    public var forwardOWDStandingUS: UInt64? { forwardOWD.standingQueueUS(nowUS: max(lastEncodeNowUS, lastControlNowUS)) }
    public var forwardOWDLatestUS: UInt64? { forwardOWD.samples > 0 ? forwardOWD.latestQueueUS : nil }
    public var forwardOWDSamples: Int { forwardOWD.samples }
    /// HEVC 4:4:4 (A/B, `RuntimeToggle.hostVideoHEVC444`, off by default; darko-display Wave 7.5,
    /// §4.6, §15): HELLO offers `WireCaps.videoHEVC444` with HEVC, and when the Viewer's HELLO_OK
    /// offers it too (`hevc444Negotiated`) an HEVC region asks its encoder for Main 4:4:4 at
    /// formation if the link has proven the headroom (`HEVC444Headroom`); otherwise, or if the
    /// encoder refuses, 4:2:0 as before. Set before `start` (read from the toggle when the engine is
    /// made).
    public var videoHEVC444 = RuntimeToggle.hostVideoHEVC444.isOn
    /// darko-display Wave 10B, session reuse (an A/B: `RuntimeToggle.hostVideoSessionReuse`, off by
    /// default; read when the engine is made; §4.6 "Session reuse"): a region that dissolves
    /// quietly parks its encoder (`VideoRegionEncoder.parkStream`) when the encoder can keep its
    /// session, and the next region of the same codec, size, motion scale and chroma restarts it
    /// (`restartStream`) instead of making a new one (VideoToolbox: no session to create through the
    /// encoder service, ~50 ms at 5K on the engine's queue). Off: every region makes its own.
    public var videoSessionReuse = RuntimeToggle.hostVideoSessionReuse.isOn
    struct ParkedEncoder {
        let encoder: any VideoRegionEncoder
        let codec: UInt8
        let width: Int, height: Int
        /// The motion scale it was asked for (100: none) and whether it codes 4:4:4.
        let scale: Int
        let chroma444: Bool
        let sinceUS: UInt64
    }
    /// The encoder a quiet dissolve kept (`videoSessionReuse`), at most one; stopped once a region
    /// forms on another, or after `videoSessionParkUS` unused.
    var parkedEncoder: ParkedEncoder?
    /// The live region's stream restarted a parked session: until its START goes, an empty
    /// delivery (`kVTInvalidSessionErr` after a sleep, any error) or one that isn't a sync frame
    /// replaces it with a new encoder at once (`recreateReusedRegionEncoder`) instead of counting
    /// toward the dissolve.
    var regionStreamReused = false
    /// What the live region's encoder was asked for at its formation (or its last rescale): its
    /// motion scale (100: none) and 4:4:4.
    var regionRequestedScale = 100
    var regionRequested444 = false
    static let videoSessionParkUS: UInt64 = 30_000_000
    /// `videoHEVC444` and the Viewer's HELLO_OK bit, with HEVC negotiated. Set at the handshake.
    public internal(set) var hevc444Negotiated = false
    /// The live (or last) region's chroma and why (`HEVC444Choice.logField`): `.off` unless
    /// `videoHEVC444`; set when a region forms, `.off` again for a codec upgrade's stream (never
    /// HEVC: the upgrade only moves up from it). Engine queue, like `onVideoCodecChanged`, which
    /// fires right after it's set.
    public internal(set) var regionChroma: HEVC444Choice = .off
    /// The fast focus settle (Wave 7.3, A/B `RuntimeToggle.hostFastFocusSettle`,
    /// off by default; §4.6 "Fast focus settle"): on a path with proven clean
    /// headroom a still region's handoff starts `fastSettleStillUS` after its
    /// motion stops instead of `handoffStillUS`, its records in waves nearest
    /// the viewer's pointer first. Read from the toggle when the engine is made.
    public var fastFocusSettle = RuntimeToggle.hostFastFocusSettle.isOn
    /// The tile under the viewer's pointer, from the last INPUT that carried
    /// it (a move, click or scroll; -1: none this session), and when (engine time).
    var focusPointerTile = -1
    var focusPointerUS: UInt64 = 0
    /// With the thin-link settle budget on: the latest fresh tile that changed on a tick answering
    /// input (`noteFocusChange`; -1: none), and when — the focus once the pointer is parked.
    var focusChangeTile = -1
    var focusChangeUS: UInt64 = 0
    /// The fast settle's scratch, sized from the grid at init: the region's
    /// tiles nearest its focus first (`fastSettleOrder`, built by a counting
    /// sort over squared tile distances, whose histogram is
    /// `fastSettleKeyCounts`), the wave last scheduled, and a pass's record
    /// candidates (all false between passes).
    var fastSettleOrder = ContiguousArray<Int32>()
    var fastSettleKeyCounts = ContiguousArray<Int32>()
    var fastSettleWave = ContiguousArray<Int32>()
    var fastSettleMarks = ContiguousArray<Bool>()
    /// The thin-link settle budget (Wave 10A, A/B `RuntimeToggle.hostThinLinkSettleBudget`, off by
    /// default; §4.6 "Thin-link settle budget", `HostEngine+ThinLinkSettle`): on a link the viewer
    /// measured thinner than the tile governor's rate, the background repaint is paced under the
    /// link while input or video is recent, goes nearest the pointer first, and a costly
    /// dissolve's repaint holds off a re-formation. Off: nothing changes. Read from the toggle
    /// when the engine is made.
    public var thinLinkSettleBudget = RuntimeToggle.hostThinLinkSettleBudget.isOn
    /// When the last INPUT (any kind, a move too) or text arrived (engine time; 0: none).
    var lastInputUS: UInt64 = 0
    /// Per tile: owed as a dissolve's repaint (set by `noteThinLinkDissolve`, cleared once a
    /// copy is confirmed); with `handoffDue`, what the budget counts as background. And how many.
    var thinBackground = ContiguousArray<Bool>()
    var thinBackgroundCount = 0
    /// The background budget's bucket (bytes, may run into bounded debt), its cap, and its last
    /// refill (0: not pacing).
    var thinBudgetTokens = 0
    var thinBudgetCap = 0
    var thinBudgetRefillUS: UInt64 = 0
    /// What a background tile costs, as the budget's packed tiles measured it (0: none yet, the
    /// governor's estimate stands in): a repaint's tiles can be far smaller than the session's
    /// mean, which admitted a twentieth of the budget's bytes.
    var thinTileEstimate = 0
    /// Scratch for ordering a tick's owed tiles nearest the focus (`orderOwedNearestFocus`):
    /// worklist positions by squared tile distance, and the counting sort's histogram (all zero
    /// between uses). Sized from the grid at init.
    var thinOwedOrder = ContiguousArray<Int32>()
    var thinOwedKeyCounts = ContiguousArray<Int32>()
    /// No region forms before this (engine time; 0: no hold) while the costly dissolve's repaint
    /// is unconfirmed. The video tick (`videoTickCounter`) of the hold's last heavy tick and how
    /// many in a row (`thinLinkHoldsReform`), and whether the hold has put a formation off yet.
    var thinReformHoldUntilUS: UInt64 = 0
    var thinHoldHeavyTick = Int.min / 2
    var thinHoldHeavyStreak = 0
    var thinHoldCounted = false
    /// This tick's candidates came from a full scan (`collectCandidates` with no rects, or not yet
    /// trusting them): all fresh, the background repaint's too (`demoteUnchangedThinBackground`).
    var tickFullScan = false
    var regionSelectiveClaims = false
    /// The formation's claims (ascending tile indices), and the scratch its
    /// hashes go through: settled tiles to hash, their hashes, and each by
    /// tile. Sized from the grid at init.
    var formationClaims = ContiguousArray<Int32>()
    var formationHashTiles = ContiguousArray<Int32>()
    var formationHashes = ContiguousArray<UInt64>()
    var formationHashByTile = ContiguousArray<UInt64>()
    /// Changed since the last submitted frame: claims ride the next one.
    var claimPending = ContiguousArray<Bool>()
    var claimPendingTiles = ContiguousArray<Int32>()
    /// Claims of submitted, undelivered frames (one per submit, in order).
    var claimsInFlight: [ContiguousArray<Int32>] = []
    var claimBufferPool: [ContiguousArray<Int32>] = []
    /// Per-tile-column "changed" marks for one band of the region diff.
    var diffBandScratch = ContiguousArray<Bool>()
    /// Per-tile handoff inside live regions (default on). Off only for
    /// bench comparisons: every frame then claims the whole region.
    public var overlayHandoff = true
    var handoffActive: Bool { overlayHandoff }
    static let handoffHashesPerTick = 256
    /// Reclaimed within this of a record handoff → that tile's record
    /// threshold doubles, up to the max.
    static let handoffRechurnWindowUS: UInt64 = 10_000_000
    static let handoffMaxBackoffUS: UInt64 = 16_000_000
    /// Record handoffs wait until the region has had no large update (¼ of
    /// its area) for this long: during scrolls, drags and slideshows a
    /// lossless copy of a tile is soon overwritten — and photographic tiles
    /// are the most expensive to encode and send (measured ungated: photos
    /// 38 → 95 MB, host encode p95 5 → 20 ms; BENCHMARKS 'Per-tile handoff
    /// inside a live video region'). A small animating
    /// panel doesn't count as large, so the still rest of the screen still
    /// gets its records. REVEAL (free) isn't gated.
    static let handoffRecordQuietUS: UInt64 = 2_000_000
    /// …and only while the region is kept alive by a change this recent.
    static let handoffRecordActiveUS: UInt64 = 1_000_000
    /// See `defaultHandoffStillUS` (a bench knob).
    public var handoffStillUS = HostEngine.defaultHandoffStillUS
    /// When the region last went quiet (only small updates since); 0 = busy.
    var refreshQuietSinceUS: UInt64 = 0
    /// When the last keyframe went to the encoder, and the cap it had then.
    var lastRegionSyncUS: UInt64 = 0
    var capAtLastSync = 0
    /// The viewer asked for a sync frame (SYNC_REQUEST) and none has gone
    /// to the encoder since; and when the last answer did (0 = never).
    var syncRequestPending = false
    var lastRequestedSyncUS: UInt64 = 0
    var regionEmptyDeliveries = 0 // consecutive empty encoder deliveries
    public static let videoMaxEmptyDeliveries = 30 // ~0.5 s of failed encodes at 60 Hz
    var regionLastChangeUS: UInt64 = 0
    var regionQuietTicks = 0
    /// Post-motion settle of the live region (§4.6; HostEngine+Video.swift).
    var regionSettle = RegionSettle()
    /// The last still period's judgement (`judgeSettle`), for the app's log:
    /// the still tiles' repaint at the tile path's rate, a re-formation's
    /// keyframe at video's (0: unknown), and that tile rate (bytes/s).
    public internal(set) var lastSettleJudgement: (repaintUS: UInt64, reformUS: UInt64, tileRate: Int) = (0, 0, 0)
    /// Whether a costly still period holds its region, and re-sharpens it
    /// (§4.6 "Settling a still region"). Off: on the hotspot rig (BENCHMARKS,
    /// Wave 2b) the held region's re-sharpen and its records under live video
    /// settled the InProc rows later than a dissolve's repaint (panel vt
    /// 1.55 s → 5.9 s held, 3.2 s not; after4 1.55 s), and the held region
    /// fired the thin-link rung on 15 Mbit/s (desk vt 2/3 runs, 0/3 not).
    /// Its records, gate and backoff cap run either way. Tests turn it on.
    var settleHold = false
    /// A full-screen region is media browsing until proven otherwise: it
    /// starts with gap-surviving patience (measured: starting at a 30-tick
    /// limit leaves ~800 MB of uncovered transitions on the photos trace
    /// while it learns through dissolve/repaint cycles).
    static let videoQuietTicksLimit = 90
    /// Paging anti-thrash: a region re-formed shortly after its predecessor
    /// dissolved means the quiet limit was shorter than the workload's gaps
    /// (Photos pages every ~2 s; each dissolve costs a lossless repaint of
    /// whatever changed). A quick re-form triples the limit to this; a
    /// re-form that wasn't quick resets it.
    static let videoQuietTicksMax = 270
    static let videoReformWindowTicks = 120 // ~6 s at 20 fps
    /// Wall-time bound matching `videoReformWindowTicks`: ScreenCaptureKit
    /// stops emitting frames on a static desktop, so tick count alone stays
    /// under 120 even minutes later and locks every subsequent region into
    /// `videoQuietTicksMax` (6.3 s). 2 s catches ~2–4 s slideshow paging
    /// (2.1 s dissolve + 2.0 s window) while letting real pauses reset to 2.1 s.
    static let videoReformWindowUS: UInt64 = 2_000_000
    var regionQuietLimit = HostEngine.videoQuietTicksLimit
    var videoTickCounter = 0
    /// Video ticks that were captures: their own dirty rects, or motion a full scan found
    /// (`videoTickCounter` counts the quiet full-scan drain ticks too). The thin-link hold's heavy
    /// streak counts captures, so a 100 ms drain between two heavy captures neither counts nor
    /// breaks it (Wave 10B review).
    var freshCaptureCounter = 0
    var lastDissolveTick = Int.min / 2
    var lastDissolveUS: UInt64 = 0
    /// darko-display Wave 10B, the express slot (an A/B: `RuntimeToggle.hostExpressTileSlot`, off by
    /// default; read when the engine is made; §1 INV-4's extension, §4.3 step 1): on a tick INV-4
    /// skips because both regular batches are open (the pacer not holding back), a few fresh tiles
    /// — at most `expressMaxTiles`, every one under this capture's own dirty rects, nothing in
    /// flight on them (INV-9), at most `expressMaxBytes` coded, within the governor's tokens and
    /// `expressMaxQueueUS` of the link as packed — go at once as one express batch
    /// in a slot of their own (`expressSlot`, at most one open), strictly newer than every batch,
    /// charged to the governor. The pace controller never reads it (no pace stamped), nor do the
    /// governor's path-delay samples and loss events; a loss times out into the usual cold
    /// repaint (INV-5). A keystroke then lands while a power-saving radio holds both batches'
    /// ACKs. Off: the tick waits, as before.
    public var expressTileSlot = RuntimeToggle.hostExpressTileSlot.isOn
    static let expressSlot = 2
    static let expressMaxTiles = 8
    static let expressMaxBytes = 24 * 1024
    /// The longest an express batch may take on the link at the tile path's rate: 24 KB is 98 ms at
    /// 2 Mbit/s (655 ms at 0.3), ahead of whatever comes next on a cellular link, and 3 ms on a LAN.
    static let expressMaxQueueUS: UInt64 = 20_000

    /// Whether an express batch of `packedBytes` (its datagrams, headers and all) may go: the
    /// governor's `tokens` cover it, and at `rate` (bytes/s, the tile path's: the governor's) it
    /// takes at most `expressMaxQueueUS` on the link.
    static func expressFits(packedBytes: Int, tokens: Int, rate: Int) -> Bool {
        guard packedBytes <= tokens, rate > 0 else { return false }
        return UInt64(packedBytes) &* 1_000_000 <= UInt64(rate) &* expressMaxQueueUS
    }
    /// darko-display Wave 10B, two ticks of churn (an A/B: `RuntimeToggle.hostTwoTickVideoForm`, off
    /// by default; read when the engine is made; §4.6 Formation): a region forms only on the
    /// second capture in a row whose fresh candidates churn on ≥ `pinnedFormMinTiles` tiles (a
    /// normal tick's rule or a saturated tick's look), within `twoTickFormWindowUS` of the first;
    /// the first one's tiles go out as lossless records meanwhile. A capture with rects that
    /// doesn't churn starts the run over; a full scan (nil rects: a drain tick) neither counts nor
    /// breaks it. Large fresh churn (> `webpTileLimit`, a saturated tick's by its sample) and the
    /// cold start still form at once. Off: the first such capture forms.
    public var twoTickVideoForm = RuntimeToggle.hostTwoTickVideoForm.isOn
    /// When the last capture that churned enough to form came without forming (engine time; 0:
    /// none since a quiet capture or a formation), `twoTickVideoForm`.
    var formChurnUS: UInt64 = 0
    /// How soon after a churning capture the next must come to form (`twoTickVideoForm`): two
    /// clicks seconds apart on a quiet screen are two first captures, never a region.
    static let twoTickFormWindowUS: UInt64 = 150_000
    /// darko-display Wave 10B, byte-bounded in Wave 11 (an A/B: `RuntimeToggle.hostIdleRegionLossless`,
    /// off by default; read when the engine is made; §4.6 "Small changes to an idle region"): a
    /// capture whose dirty rects touch at most `idleRegionLosslessMaxTiles` tiles of a live region
    /// no frame went to for `idleRegionLosslessUS`, whose records the tile path's rate carries
    /// within `idleRegionLosslessBudgetUS` (`idleRegionRecordsFit`), sends them as lossless records
    /// in its own batch (`tickRoutesRegionChange`), not as a frame from an idle encoder; their
    /// tiles go unclaimed, and a frame is submitted only for what else changed (or a forced sync).
    /// One of `pinnedFormMinTiles` tiles or more goes so only if no other did within
    /// `idleRegionLosslessUS` (`lastLargeIdleRouteUS`: a second is motion). Off: a frame.
    public var idleRegionLossless = RuntimeToggle.hostIdleRegionLossless.isOn
    static let idleRegionLosslessUS: UInt64 = 200_000
    /// The most region tiles one change sends by records (`idleRegionLossless`, Wave 11): a
    /// megapixel (a menu, a popup, a dialog; more is a window's or a page's change), and
    /// `webpTileLimit` (320) less a fifth for the tick's other fresh and owed tiles, so the change
    /// keeps VP8L (the tick's gate is all-or-nothing, and LZ4 is ~3× the bytes on text) at ~6 ms
    /// of fanned-out encode.
    static let idleRegionLosslessMaxTiles = 256
    /// The records of a change to an idle region must leave within this much of the tile path's
    /// rate (`idleRegionRecordsFit`, Wave 11): about what a cold frame takes to show (live, Studio ↔
    /// Air Wi-Fi: a 48-tile box's p50 was 124 ms by video, 65 ms by records; ~40 ms of the frame's
    /// is its encode). Past it (a thin link, tiles the governor knows as costly; on a constrained
    /// link, `idleRegionThinLinkTileFloor` a tile at least) the frame shows first, and its handoff
    /// records follow it anyway.
    static let idleRegionLosslessBudgetUS: UInt64 = 100_000
    /// On a constrained link the byte bound charges each tile at least this (`idleRegionTileCharge`,
    /// Wave 11.5; Fable, Sol): right after typing the governor's estimate is what text costs (a few
    /// hundred bytes a tile), so one noisy capture — a photo popup, a video thumbnail — of up to
    /// 256 tiles would pass at it and burst many times the 100 ms on a thin link before the
    /// estimate learned. 2 KB is four times what a tile of text or UI costs by VP8L (381–501 B on
    /// the `dumptiles` corpora, BENCHMARKS 2026-11-17), under a photo tile's 3.3 KB; a noisy tile
    /// is RAW, 16 KB. So at 16 Mbit/s a 48-tile click box (96 KB of 200 KB) still goes by records
    /// and a 150-tile popup (300 KB) is a frame, whatever the typing taught.
    static let idleRegionThinLinkTileFloor = 2_048
    /// The governor's rate (or the user's cap) under which the link is constrained: 20 Mbit/s
    /// (2.5 MB/s, 250 KB in the 100 ms budget: 122 tiles at the floor). At or over it (a LAN, good
    /// Wi-Fi) the learned estimate stands: the floor would put a 150-tile dialog of UI (300 KB)
    /// over the budget there, and such a link carries its real ~75 KB in 30 ms.
    static let idleRegionConstrainedRate = 2_500_000
    /// When a change of `pinnedFormMinTiles` region tiles or more last went by records
    /// (`idleRegionLossless`, engine time; 0: none). Another within `idleRegionLosslessUS` is motion
    /// (a scroll, an animation, a sheet sliding in): video carries it, as a busy region's would.
    var lastLargeIdleRouteUS: UInt64 = 0
    /// When the live region's encoder last got a frame (`submitRegionFrame`, engine time).
    var lastRegionSubmitUS: UInt64 = 0
    /// darko-display Wave 11.5 (an A/B: `RuntimeToggle.hostVideoIdleStamps`, off by default; read
    /// when the engine is made; §4.6 "Stamps after an idle spell"): an HEVC frame that ends an idle
    /// spell — at least `VideoIdleStamps.minGapUS` since the region's encoder last got a frame, none
    /// refused meanwhile (`regionFrameRefused`: the send gate, a full encoder) — and isn't forced is
    /// stamped `VideoIdleStamps.gapUS` past the frame before it instead of at its capture time, and
    /// every stamp after it runs that much further behind capture time (`idleStamps`). VideoToolbox
    /// spends its average bitrate over presentation time and reads the frame rate from it: given an
    /// idle spell's seconds, a click under an idle 4K region came back 190–355 KB and took 45–50 ms
    /// (p50) to code (M5 Max, clicks 250 ms–2 s apart; the Studio's live `venc` 36–43 ms), against ~15 KB
    /// and 15–17 ms stamped a frame on (`glassact-bench encodercold`). A forced frame (a re-sharpen, a sync
    /// answer, a stream's first) keeps its time's bits, and so does a frame after a refused one (a thin
    /// link's gate skips: the capture-time rule, `setPTSGapCap`). Off: capture time, as before.
    public var videoIdleStamps = RuntimeToggle.hostVideoIdleStamps.isOn
    /// The stamps the region's encoders get (`videoIdleStamps`; capture time while it's off).
    var idleStamps = VideoIdleStamps()
    /// A frame the send gate or a full encoder refused since the region's encoder last got one.
    var regionFrameRefused = false
    /// This tick's small change to an idle region goes by records (`idleRegionLossless`): its
    /// region tiles join the tick's candidates, and those of them it sends (`routedRegionSeq`)
    /// the region's diff leaves unclaimed.
    var tickRoutesRegionChange = false
    var routedRegionSeq: UInt32 = 0
    /// Of this serviced capture's changed region tiles, those it sent as records.
    var routedRegionTiles = 0
    /// Wall-time quiet limit at `videoQuietTicksLimit`, scaled with the
    /// adaptive limit (captures may stop entirely on a static screen).
    static let videoQuietUSLimit: UInt64 = 2_100_000
    /// Frames waiting in a region's encoder before the engine skips new ones, unless the encoder
    /// says otherwise (`VideoRegionEncoder.maxPendingFrames`, at most `videoPendingFramesCap`).
    public static let videoMaxPendingFrames = 2
    public static let videoPendingFramesCap = 4
    /// Video send gate + encoder bitrate cap from the measured drain rate.
    public internal(set) var videoRate = VideoRateController()

    public var activeVideoRegionCount: Int { regionActive ? 1 : 0 }
    public var activeVideoRegionRect: (x: Int, y: Int, width: Int, height: Int)? {
        regionActive
            ? (regionPixelRect.x, regionPixelRect.y, regionPixelRect.w, regionPixelRect.h)
            : nil
    }
    /// Codec id currently carrying the active region (0 = no region).
    public var activeVideoCodec: UInt8 { regionActive ? regionEncoder?.codecID ?? 0 : 0 }
    /// Tiles owed a lossless send that dirty rects won't volunteer (dissolve
    /// repaint, timeout invalidation). The settle loop must drain this to
    /// zero before declaring convergence.
    public var pendingRepaintTiles: Int { ledger.pendingRepaintCount }
    /// Per-worker codec state for the parallel payload-encode phase.
    final class EncodeWorker {
        let codec = LZ4Codec()
        let scratch: UnsafeMutableRawBufferPointer
        // DELTA: per-tick budget for VP8L trials on delta sub-rects, in pixels
        // (worker-local ⇒ deterministic under the strided assignment). Reset
        // by the engine before each job.
        var webpSubPixelBudget = 0
        // DELTA scratch: ACKed-base extraction, XOR image, sub-rect, and
        // inner-encode output.
        let base: UnsafeMutableRawBufferPointer
        let delta: UnsafeMutableRawBufferPointer
        let sub: UnsafeMutableRawBufferPointer
        let inner: UnsafeMutableRawBufferPointer
        init() {
            scratch = .allocate(byteCount: HostEngine.tileBytes, alignment: 64)
            base = .allocate(byteCount: HostEngine.tileBytes, alignment: 64)
            delta = .allocate(byteCount: HostEngine.tileBytes, alignment: 64)
            sub = .allocate(byteCount: HostEngine.tileBytes, alignment: 64)
            // Two full-tile halves: mode-0 inner at [0, tileBytes),
            // mode-1 inner at [tileBytes, 2×tileBytes).
            inner = .allocate(byteCount: 2 * HostEngine.tileBytes, alignment: 64)
        }
        deinit {
            scratch.deallocate()
            base.deallocate()
            delta.deallocate()
            sub.deallocate()
            inner.deallocate()
        }
    }
    private let encodeWorkers: [EncodeWorker]
    private var packer: DatagramPacker
    var worklist = ContiguousArray<Int32>()
    /// worklist[0..<worklistFresh] came from this tick's dirty rects (or a
    /// full scan); the rest are owed tiles (carry, repaint) volunteered by
    /// the ledger. Admission serves fresh first (see encodeTick).
    var worklistFresh = 0
    var hashResults: ContiguousArray<UInt64>
    var candidateMark: ContiguousArray<UInt32>
    var candidateEpoch: UInt32 = 0
    /// Dirty tiles of captures whose tick returned before collecting
    /// candidates (INV-4 skip, pause). Dirty rects
    /// are deltas against the PREVIOUS capture: drop a tick's rects and the
    /// tiles changed in that capture are never hashed again unless they
    /// change again — stale on the viewer indefinitely (capture drops run
    /// at up to 47 per 2 s; BENCHMARKS 'Stale tiles: damage from skipped
    /// captures is carried forward'). "The pixels re-qualify next tick"
    /// (INV-4) holds only if next tick looks at them; this is what makes it
    /// look.
    var missedDirty: ContiguousArray<Bool>
    var missedDirtyTiles = ContiguousArray<Int32>()
    /// A skipped tick had no usable rects: the next tick scans every tile.
    var missedScanAll = false
    /// This tick's candidates included skipped ticks' damage (read by the
    /// region service, which runs after candidates are collected).
    var tickMissedDamage = false
    var firstBatchSent = false
    // ACKed shadow canvas (§4.2): the viewer's canvas in pixels as far as
    // ACKs prove it (INV-3 — only ACKed content is ever referenced; scroll,
    // DELTA and the cache read it), a snapshot scratch for shifting it, and
    // per-batch retention of sent tile pixels so ACKs can promote them into
    // the shadow. Sized for the worst case once, at init (§8.1: never per
    // frame) — at 5K that is ~59 MB for the shadow and twice that for the
    // two retention slots.
    static let tileBytes = TileGrid.tileSize * TileGrid.tileSize * 4
    let shadow: UnsafeMutableRawBufferPointer
    /// emitScroll scratch, per rect tile: 0 = no span, 1 = shifted but its
    /// post-scroll content is unknown, 2 = shifted and known (promote).
    var scrollPlan: ContiguousArray<UInt8>
    var retention: [UnsafeMutableRawBufferPointer] = []
    var scrollSatisfied = ContiguousArray<Bool>()
    var scrollQualified = ContiguousArray<Bool>()
    /// The 2-D probe's miss backoff (§4.8, `maybeEmitScroll`): consecutive
    /// heavy ticks whose probe found no verified shift, the backoff they
    /// earned, and until when the probe is skipped. When the last heavy tick
    /// was (a new burst of motion after a pause resets the backoff).
    /// The lossless scroll lease (`HostEngine+Scroll`): until when a
    /// verified scroll holds off video formation (0: none), and whether this
    /// tick's search emitted one.
    var scrollLeaseUntilUS: UInt64 = 0
    var scrollEmittedThisTick = false
    var scroll2DMisses = 0
    var scroll2DBackoffUS: UInt64 = 0
    var scroll2DSkipUntilUS: UInt64 = 0
    var lastHeavyScrollTickUS: UInt64 = 0
    struct RecentScroll {
        var frameSeq: UInt32
        var dx: Int
        var dy: Int
        // Verified scroll promotion: the rect and the emit-time post-mirror tile
        // hashes (every rect tile, KNOWN or not). At SCROLL_ACK time the host
        // folds these over rect ∖ skipped and compares the viewer's digest —
        // mismatch demotes the whole rect. Snapshotted because the live
        // shadow/acked state may legitimately move on before the ACK arrives.
        var rectX: Int
        var rectY: Int
        var rectW: Int
        var rectH: Int
        /// Post-mirror hash per rect tile, row-major over the rect's tiles
        /// (not the whole grid — retained until the SCROLL_ACK).
        var marks: ContiguousArray<UInt64>
    }
    // Scrolls awaiting their SCROLL_ACK (reliable control stream: every
    // applied scroll is ACKed). Entries leave on ACK. The cap only bounds a
    // stalled viewer; an entry evicted unACKed can never be verified, so its
    // rect is demoted (see emitScroll). A fixed ring of 8 would silently drop
    // the repair for scrolls older than the 8 most recent — > 8 scrolls per
    // RTT is ~130 ms RTT at 60 Hz, and scroll ticks with no residual tiles
    // open no batch, so INV-4 doesn't slow them.
    var recentScrolls: [RecentScroll] = []
    public static let recentScrollCap = 32
    /// Marks buffers of resolved or evicted scrolls, each with capacity for
    /// the whole grid, reused by the next emitScroll (INV-7).
    var scrollMarksPool: [ContiguousArray<UInt64>] = []
    /// Scroll detection and repair scratch (§4.8, INV-7), sized at init.
    let scrollScratch: ScrollScratch
    /// Wire limit on datagrams per batch (u16 dgram_cnt).
    public static let wireMaxBatchDatagrams = 65_535
    /// This engine's per-batch datagram cap (the wire limit; tests lower it).
    private let maxBatchDatagrams: Int

    // Session tile cache (§4.8; host mirror, see HostTileCache).
    var cache = HostTileCache()
    /// PAUSE_HINT: the viewer can't be seen — ship no content at all
    /// (keep-alives only). Skipped captures are the INV-4 principle again:
    /// changed pixels re-qualify on the first tick after resume. The active
    /// region is kept (not dissolved) so resume is a plain P-frame
    /// continuation and no settle repaint burns CPU for a window nobody can
    /// see.
    public private(set) var contentPaused = false
    /// Fired on the engine queue when the viewer pauses or resumes — the
    /// app can drop the capture rate itself (SCK reconfigure), which is
    /// where most of the host-side battery lives.
    public var onPausedChanged: ((_ paused: Bool) -> Void)?
    /// RESIZE (viewer → host): (mode, widthPoints, heightPoints, scale).
    /// The app owns display switching / capture scaling + session reset.
    public var onResizeRequested: ((Int, Int, Int, Int) -> Void)?
    /// Remote input (viewer → host): (kind, canvasX, canvasY, a, b). The app
    /// maps canvas→display and injects CGEvents (needs Accessibility TCC).
    public var onInput: ((Int, Int, Int, Int, Int) -> Void)?
    /// Engine queue: return false to drop a stale/rejected input BEFORE `onInput` injects it
    /// (darko-display, DESIGN §15). Wire values: `kind` with its flags. Default nil allows all.
    public var onFilterInput: ((_ kind: UInt8, _ x: Int32, _ y: Int32, _ a: Int32, _ b: Int32) -> Bool)?
    /// `onFilterInput` with the input's arrival (darko-display, DESIGN §15): `arrivedUS` is the
    /// `nowUS` its `handleControl` got, the owner's stamp on the transport's queue, before the hop
    /// to the engine queue (`MonotonicClock`). Asked instead of `onFilterInput` when set.
    public var onFilterInputAt: ((_ kind: UInt8, _ x: Int32, _ y: Int32, _ a: Int32, _ b: Int32,
                                  _ arrivedUS: UInt64) -> Bool)?
    /// Engine queue: a mouse button's down (`kind` with its flags, `b` the button) the handshake
    /// gate dropped because it came before the session opened (`HostStats.inputsDroppedBeforeHandshake`;
    /// darko-display Wave 11: the Host's immediate drop line). Default nil.
    public var onInputDroppedBeforeHandshake: ((_ kind: UInt8, _ b: Int32) -> Void)?
    /// Clipboard sync (bidirectional): fired on inbound; the app applies.
    public var onClipboard: ((_ format: UInt8, _ data: [UInt8]) -> Void)?
    public func sendClipboard(format: UInt8, data: [UInt8]) {
        guard state == .running, data.count <= ControlMessage.maxClipboardBytes else { return }
        sendControl(.clipboard(format: format, data: data))
    }
    /// Active video codec changed: region formed (codec id), or region
    /// dissolved (nil = back to lossless tiles). Status/log surface for the
    /// app; fires on the engine's confining queue.
    public var onVideoCodecChanged: ((UInt8?) -> Void)?
    /// Once per engine: the first video frame went to the transport —
    /// its size, whether it is a sync frame, and submit → delivery time (µs).
    public var onFirstVideoFrame: ((_ bytes: Int, _ sync: Bool, _ encodeUS: UInt64) -> Void)?
    var firstVideoSubmitUS: UInt64 = 0
    /// Single-window mode (§4.10): the viewer picked a window (0 = revert to full
    /// display). The app rebuilds its SCK capture filter around that window.
    public var onWindowSelect: ((_ windowID: UInt32) -> Void)?
    /// DISPLAY_SELECT — share this screen
    /// (0 = send the list), optionally placing the pointer (global points).
    public var onDisplaySelect: ((_ displayID: UInt32, _ placePointer: Bool, _ x: Int32, _ y: Int32) -> Void)?
    /// Single-window mode: the viewer issued a window-chrome action (see
    /// WindowAction). The app drives the host window via Accessibility
    /// (fullscreen / resize) or ends the single-window session.
    public var onWindowControl: ((_ action: UInt8, _ width: UInt16, _ height: UInt16) -> Void)?
    /// A chunk of an uploaded viewer log (VIEWER_LOG): the app stores it.
    /// Engine queue; validated by the parser (safe name, bounded sizes).
    public var onViewerLog: ((_ name: String, _ offset: UInt32, _ total: UInt32, _ data: [UInt8]) -> Void)?
    /// Agents: TEXT_INPUT — type this text (the app posts Unicode key events).
    public var onTextInput: ((_ text: String) -> Void)?
    /// Agents: AGENT_STATE — an agent started or stopped driving this session.
    public var onAgentState: ((_ active: Bool, _ label: String) -> Void)?
    /// VIEWER_INFO: the computer the viewer runs on (display only).
    public var onViewerInfo: ((_ name: String) -> Void)?
    /// VIEWER_BYE: the viewer is closing the session, and why (`ViewerBye`).
    public var onViewerBye: ((_ reason: UInt8) -> Void)?
    /// What the viewer is told about the host (`HostNotice`), kept so a
    /// viewer that connects while one is in force hears it too.
    private var hostNotice = HostNotice.none
    /// Agents: UI_TREE_REQUEST — the app answers with `sendUITree`.
    public var onUITreeRequest: ((_ requestID: UInt32, _ windowID: UInt32, _ maxNodes: Int) -> Void)?
    /// Agents: answer a UI_TREE_REQUEST. A tree too big for one control
    /// message goes back as `UITreeStatus.tooLarge` instead of killing the stream.
    public func sendUITree(requestID: UInt32, status: UInt8, json: [UInt8]) {
        guard state == .running else { return }
        if json.count + 5 > Int(ControlMessage.maxBodyLength) {
            sendControl(.uiTree(requestID: requestID, status: UITreeStatus.tooLarge, json: []))
        } else {
            sendControl(.uiTree(requestID: requestID, status: status, json: json))
        }
    }
    /// Agents: tell the viewer whether agent input is accepted right now.
    public func sendAgentScope(control: Bool, reason: String) {
        guard state == .running else { return }
        sendControl(.agentScope(control: control, reason: String(reason.utf8Prefix(ControlMessage.maxAgentReasonBytes))))
    }
    /// Single-window mode: push the pickable-window snapshot to the viewer (host must hold
    /// Screen Recording to have enumerated them). Bounded so the TLV stays
    /// under maxBodyLength — the app caps count and thumbnail size.
    /// Single-window mode, host → viewer: the shared window is gone, the session is over
    /// (WINDOW_CONTROL endSession, the viewer's own close message, reversed).
    /// HOST_DISPLAY (`WireCaps.hostDisplaySize`): the shared display's pixel size, and whether
    /// this session's viewer asked for it.
    private var hostDisplaySize: (width: UInt16, height: UInt16)?
    private var hostDisplayNegotiated = false
    /// The pixel size of the display this session shares (its current mode's), or nil (single-window
    /// mode, or unknown): the viewer shows it beside its picture's when they differ. Sent on a
    /// change, and at the handshake, to a viewer that asked (`WireCaps.hostDisplaySize`).
    public func setHostDisplaySize(width: Int, height: Int) {
        let d = width > 0 && height > 0 ? (width: UInt16(clamping: width), height: UInt16(clamping: height)) : nil
        guard d?.width != hostDisplaySize?.width || d?.height != hostDisplaySize?.height else { return }
        hostDisplaySize = d
        guard let d, state == .running, hostDisplayNegotiated else { return }
        sendControl(.hostDisplay(width: d.width, height: d.height))
    }

    /// Tell the viewer (now, and any that connects later) a `HostNotice`.
    /// Sent only on a change: an unchanged notice costs nothing (INV-10).
    public func setHostNotice(_ code: UInt8) {
        guard code != hostNotice else { return }
        hostNotice = code
        guard state == .running else { return }
        sendControl(.hostNotice(code: code))
    }

    public func sendSharedWindowClosed() {
        sendControl(.windowControl(action: WindowAction.endSession, width: 0, height: 0))
    }

    /// Push the screen list (DISPLAY_LIST).
    /// Dropped, not sent, if it would exceed maxBodyLength (sendControl's bound).
    public func sendDisplayList(_ displays: [WireDisplay]) {
        guard state == .running else { return }
        sendControl(.displayList(displays: displays))
    }

    /// Answer one DISPLAY_SELECT (DISPLAY_SELECTED).
    public func sendDisplaySelected(_ result: WireDisplaySelection) {
        guard state == .running else { return }
        sendControl(.displaySelected(result))
    }

    public func sendWindowList(_ windows: [WireWindow]) {
        guard state == .running else { return }
        sendControl(.windowList(windows: windows))
    }
    // Lossless region keyframes (§4.7; striped VP8L on the video stream).
    // One whole-rect image instead of N tile records: the encoder's window
    // spans tiles (measured 1.1–3× smaller), and the cold start needs no
    // datagram flood (the blob rides the reliable stream). A
    // keyframe is a batch of one giant record: seq-stamped, per-tile LWW at
    // the viewer, confirmed by KEYFRAME_ACK, promoted into acked/shadow
    // exactly like a datagram batch. One in flight at a time.
    //
    // Tests only: the cold-start keyframe and DELTA records are always on
    // (every viewer decodes them); these switch them off so a test can
    // watch the plain tile path.
    var coldStartKeyframes = true
    var deltaRecords = true
    var kfActive = false
    var kfSeq: UInt32 = 0
    var kfSentUS: UInt64 = 0
    var kfSentBytes = 0
    var kfBox = (c0: 0, r0: 0, c1: 0, r1: 0)
    var kfRect = (x: 0, y: 0, w: 0, h: 0)
    var kfHashes: [UInt64] = []
    var kfPixels: UnsafeMutableRawBufferPointer? // retained until resolution (shadow promotion)
    var kfPixelsCapacity = 0
    var kfOut: UnsafeMutableRawBufferPointer?
    var kfOutCapacity = 0
    static let keyframeStripes = 8
    static let keyframeMaxBytes = 7 << 20 // fits the 8 MB video-TLV bound with headroom
    public var keyframeInFlight: Bool { kfActive }
    private var helloSentUS: UInt64 = 0
    /// `continueSession` carried the link's readings over: the re-HELLO's
    /// round trip doesn't seed SRTT or the governor.
    private var linkCarriedOver = false
    private var lastPingUS: UInt64 = 0
    var currentCaptureUS: UInt64 = 0 // capture_ts of the frame being processed (video g2g)
    /// Liveness: time of the last PONG (0 until the first). PINGs go out 1/s;
    /// a running session with no PONG for many seconds is a dead peer the
    /// transport hasn't noticed (otherwise a host can stream video into a
    /// torn-down viewer for 30+ s).
    public private(set) var lastPongUS: UInt64 = 0
    private var pingNonce: UInt64 = 0
    private var budget: Int
    /// Real time (µs, the same domain callers pass as `nowUS`), read at the
    /// moment a batch, keyframe, HELLO or PING is handed to the transport
    /// (everything whose age later becomes an RTT/ACK-delay sample or a
    /// timeout). `nowUS` is the
    /// tick's START: stamped with it, a slow tick (a 2048² noise cold start
    /// takes 2.3 s to encode) would date its batch that much in the past, so
    /// the next tick would time it out before the viewer could ACK it —
    /// every tile re-sent, and the adaptive pace reading the phantom loss
    /// and halving itself. Nil (virtual-time tests) stamps with `nowUS`.
    let clock: (@Sendable () -> UInt64)?
    /// Real time (µs, any monotonic domain — only differences are used) for
    /// measuring encode duty, which bounds Auto's growth (SendGovernor).
    /// Defaults to `clock`; nil (virtual-time tests, deterministic replays)
    /// disables the bound. The bench passes one to measure it.
    let encodeTimer: (@Sendable () -> UInt64)?
    var lastEncodeNowUS: UInt64 = 0
    private var outgoingDatagrams: [Data] = [] // per-batch handoff, capacity reused
    /// CACHE record prefix (STORE_APPLY 4 B / REF 11 B), reused per tile.
    private let cachePrefix = UnsafeMutableRawBufferPointer.allocate(byteCount: 16, alignment: 8)

    public var openBatchCount: Int {
        regularOpenBatchCount + (batches[Self.expressSlot].active ? 1 : 0)
    }
    /// The regular slots open: INV-4's gate (an express batch isn't one of them).
    var regularOpenBatchCount: Int {
        (batches[0].active ? 1 : 0) + (batches[1].active ? 1 : 0)
    }

    /// The next batch seq the encoder will emit. Read before an
    /// in-session geometry rebuild and fed to the replacement engine's
    /// `startFrameSeq` so the LWW domain stays monotonic across the swap (the
    /// viewer resets tileSeq to 0, so continuity is what keeps new records
    /// winning over in-flight old-geometry stragglers).
    public var currentFrameSeq: UInt32 { nextFrameSeq }

    public init(width: Int, height: Int, transport: any GlassActTransport,
                videoEncoderFactory: ((UInt8) -> any VideoRegionEncoder?)? = nil,
                videoCodecPreference: [UInt8] = [VideoCodec.hevc],
                videoAV1FromGlassAct: Bool = false,
                startFrameSeq: UInt32 = 1,
                maxBatchDatagrams: Int = HostEngine.wireMaxBatchDatagrams,
                clock: (@Sendable () -> UInt64)? = nil,
                encodeTimer: (@Sendable () -> UInt64)? = nil) {
        precondition(maxBatchDatagrams > 256 && maxBatchDatagrams <= Self.wireMaxBatchDatagrams)
        self.maxBatchDatagrams = maxBatchDatagrams
        self.clock = clock
        self.encodeTimer = encodeTimer ?? clock
        grid = TileGrid(width: width, height: height)
        nextFrameSeq = startFrameSeq == 0 ? 1 : startFrameSeq
        self.transport = transport
        self.videoEncoderFactory = videoEncoderFactory
        self.videoCodecPreference = videoCodecPreference
        self.videoAV1FromGlassAct = videoAV1FromGlassAct
        ledger = TileLedger(count: grid.count)
        hashResults = ContiguousArray(repeating: 0, count: grid.count)
        candidateMark = ContiguousArray(repeating: 0, count: grid.count)
        missedDirty = ContiguousArray(repeating: false, count: grid.count)
        missedDirtyTiles.reserveCapacity(grid.count)
        let tileBytes = TileGrid.tileSize * TileGrid.tileSize * 4
        tileScratch = .allocate(byteCount: tileBytes, alignment: 64)
        lz4Out = .allocate(byteCount: tileBytes, alignment: 64)
        bitmapOut = .allocate(byteCount: tileBytes, alignment: 64)
        encodeOut = .allocate(byteCount: grid.count * tileBytes, alignment: 64)
        encodeMeta = ContiguousArray(repeating: EncodedMeta(), count: grid.count)
        webpSkips = ContiguousArray(repeating: 0, count: grid.count)
        webpBackoff = ContiguousArray(repeating: 0, count: grid.count)
        webpTryFlags = ContiguousArray(repeating: 0, count: grid.count)
        deltaBases = ContiguousArray(repeating: 0, count: grid.count)
        hotChangeUS = ContiguousArray(repeating: 0, count: grid.count * Self.hotChanges)
        hotChangeNext = ContiguousArray(repeating: 0, count: grid.count)
        lastObservedHash = ContiguousArray(repeating: 0, count: grid.count)
        inRegion = ContiguousArray(repeating: false, count: grid.count)
        regionTileChangedUS = ContiguousArray(repeating: 0, count: grid.count)
        videoShown = ContiguousArray(repeating: false, count: grid.count)
        videoClaimSeq = ContiguousArray(repeating: 0, count: grid.count)
        overlayUnrevealed = ContiguousArray(repeating: false, count: grid.count)
        scrollUnconfirmed = ContiguousArray(repeating: 0, count: grid.count)
        revealStreamOffset = ContiguousArray(repeating: 0, count: grid.count)
        claimMarks = ContiguousArray(repeating: false, count: grid.count)
        handoffDue = ContiguousArray(repeating: false, count: grid.count)
        routedRecordSeq = ContiguousArray(repeating: 0, count: grid.count)
        routedRecordBytes = ContiguousArray(repeating: 0, count: grid.count)
        stillHash = ContiguousArray(repeating: 0, count: grid.count)
        recordHandoffUS = ContiguousArray(repeating: 0, count: grid.count)
        handoffBackoffUS = ContiguousArray(repeating: 0, count: grid.count)
        claimPending = ContiguousArray(repeating: false, count: grid.count)
        formationClaims.reserveCapacity(grid.count)
        formationHashTiles.reserveCapacity(grid.count)
        formationHashes = ContiguousArray(repeating: 0, count: grid.count)
        formationHashByTile = ContiguousArray(repeating: 0, count: grid.count)
        claimPendingTiles = ContiguousArray()
        claimPendingTiles.reserveCapacity(grid.count)
        diffBandScratch = ContiguousArray(repeating: false, count: grid.cols)
        fastSettleOrder = ContiguousArray(repeating: 0, count: grid.count)
        fastSettleKeyCounts = ContiguousArray(repeating: 0, count: (grid.cols - 1) * (grid.cols - 1)
                                              + (grid.rows - 1) * (grid.rows - 1) + 1)
        fastSettleWave.reserveCapacity(grid.count)
        fastSettleMarks = ContiguousArray(repeating: false, count: grid.count)
        thinBackground = ContiguousArray(repeating: false, count: grid.count)
        thinOwedOrder = ContiguousArray(repeating: 0, count: grid.count)
        thinOwedKeyCounts = ContiguousArray(repeating: 0, count: fastSettleKeyCounts.count)
        encodeWorkers = (0..<max(2, min(12, ProcessInfo.processInfo.activeProcessorCount - 2))).map { _ in EncodeWorker() }
        qualTiles.reserveCapacity(grid.count)
        qualHashes.reserveCapacity(grid.count)
        // §3.3: budget queried from the transport at runtime.
        precondition(width <= TileGrid.maxDimension && height <= TileGrid.maxDimension,
                     "capture \(width)×\(height) exceeds TileGrid.maxDimension — the app must clamp")
        budget = Self.datagramBudget(forTransportMax: transport.maxDatagramSize) ?? 1168
        // Worst case: every tile RAW plus record/fragment overhead plus headers.
        packer = DatagramPacker(capacity: grid.count * (tileBytes + 512) + 65_536)
        let canvasBytes = width * height * 4
        shadow = .allocate(byteCount: canvasBytes, alignment: 16_384)
        shadow.baseAddress!.initializeMemory(as: UInt8.self, repeating: 0, count: canvasBytes)
        scrollPlan = ContiguousArray(repeating: 0, count: grid.count)
        retention = [
            .allocate(byteCount: grid.count * Self.tileBytes, alignment: 64),
            .allocate(byteCount: grid.count * Self.tileBytes, alignment: 64),
            .allocate(byteCount: Self.expressMaxTiles * Self.tileBytes, alignment: 64), // (the express slot's)
        ]
        scrollSatisfied = ContiguousArray(repeating: false, count: grid.count)
        scrollQualified = ContiguousArray(repeating: false, count: grid.count)
        scrollScratch = ScrollScratch(grid: grid)
        recentScrolls.reserveCapacity(Self.recentScrollCap + 1)
        scrollMarksPool.reserveCapacity(Self.recentScrollCap + 1)
        worklist.reserveCapacity(grid.count)
        outgoingDatagrams.reserveCapacity(4096)
        for i in 0..<batches.count {
            batches[i].tiles.reserveCapacity(grid.count)
            batches[i].confirmed.reserveCapacity(4096)
            batches[i].dgramFirstTile.reserveCapacity(4096)
        }
    }

    deinit {
        cachePrefix.deallocate()
        scrollScratch.deallocate()
        tileScratch.deallocate()
        lz4Out.deallocate()
        bitmapOut.deallocate()
        encodeOut.deallocate()
        shadow.deallocate()
        for r in retention { r.deallocate() }
        regionChanged?.deallocate()
        regionPixels?.deallocate()
        regionScratch?.deallocate()
        kfPixels?.deallocate()
        kfOut?.deallocate()
    }

    // MARK: - darko-display extensions (§15)

    /// DARKO_EXT (0xDA) from the viewer: (sub-op, payload), on the engine
    /// queue. Not held for the handshake (`waitsForHandshake`): a viewer
    /// sends its mode ahead of HELLO_OK, so it applies before the first
    /// encode tick.
    public var onDarkoExtension: ((_ sub: UInt8, _ body: [UInt8]) -> Void)?
    /// `onDarkoExtension` with the message's arrival, `arrivedUS` (as `onFilterInputAt`'s).
    /// Called instead of `onDarkoExtension` when set.
    public var onDarkoExtensionAt: ((_ sub: UInt8, _ body: [UInt8], _ arrivedUS: UInt64) -> Void)?
    /// DARKO_EXT to the viewer, once this engine's HELLO went out. A stock
    /// viewer skips the type by its length.
    public func sendDarkoExtension(sub: UInt8, body: [UInt8]) {
        guard state == .helloSent || state == .running else { return }
        sendControl(.darkoExtension(sub: sub, body: body))
    }
    /// The cold start's q90 lossy first paint ahead of its lossless keyframe
    /// (§4.7). Off, the first picture is the lossless keyframe alone. Set
    /// before the first encode tick; every engine (an in-session rebuild
    /// too) starts with it on.
    public var lossyFirstPaintEnabled = true
    /// Holds the session on lossless tiles: no region forms (`formRegion`),
    /// and turning it on dissolves a live one — tiles whose ACKed canvas
    /// matches are revealed, the rest repainted losslessly. Engine queue.
    public var videoSuppressed = false {
        didSet { if videoSuppressed { dissolveRegion() } }
    }
    /// Floor under a region's quiet limit, in ticks (nil = upstream's
    /// adaptive limit alone). Raising it delays the lossless settle; the
    /// wall-time dissolve in `tick` scales from the same limit. Applies to
    /// the next region formed and raises a live one's limit.
    public var regionQuietFloorTicks: Int? {
        didSet { if regionActive { regionQuietLimit = max(regionQuietLimit, regionQuietFloor) } }
    }
    /// `regionQuietFloorTicks`, bounded (an hour at 20 fps) so the wall-time
    /// scaling can't overflow.
    var regionQuietFloor: Int {
        max(min(max(regionQuietFloorTicks ?? 0, 0), 72_000), thinLinkHoldVideoActive ? Self.thinLinkHoldVideoFloorTicks : 0)
    }

    // MARK: - Control plane

    public func start(nowUS: UInt64) {
        guard state == .idle else { return }
        state = .helloSent
        helloSentUS = sendStampUS(nowUS)
        hellosSent += 1
        sendControl(.hello(ver: WireVersion.current,
                           width: UInt16(grid.width), height: UInt16(grid.height),
                           tileSize: UInt8(TileGrid.tileSize),
                           pixfmt: PixelFormat.bgra8sRGB,
                           caps: extraHelloCaps | videoCaps | deliveryReportsCaps | WireCaps.smoothnessPreference
                               | arrivalReportsCaps))
    }

    public func handleControl(_ data: Data, nowUS: UInt64) {
        guard state != .failed else { return }
        noteInbound(nowUS: nowUS)
        deframer.append(data)
        while let event = deframer.next() {
            guard case let .message(message) = event else { continue }
            // Input and the changes like it wait for the handshake (§13):
            // the app loads this session's policy (View Only, agent access)
            // as the session comes up, and a viewer sends none of these
            // before its HELLO_OK.
            if !sessionOpen && Self.waitsForHandshake(message) {
                noteDroppedBeforeHandshake(message)
                continue
            }
            switch message {
            case let .helloOK(ver, caps, geoMode, geoWidth, geoHeight, geoScale):
                guard WireVersion.isCompatible(ver) else {
                    enterFailed("incompatible viewer version \(ver)")
                    return
                }
                if geoMode != GeometryMode.none {
                    // Geometry requested in the handshake: hold ALL pixel
                    // data (never enter .running), surface to the app — it
                    // applies (display switch / capture scale) and resets the
                    // session; the re-offered HELLO carries geometryFinal.
                    // A switch/scale request with nonsense dimensions (the
                    // parser only bounds the mode) is answered as native
                    // (mode 3) — the viewer still gets its final HELLO, and
                    // the app never computes a 0×0 capture from it.
                    let sane = geoWidth >= 1 && geoHeight >= 1 && (1...4).contains(geoScale)
                    let resizes = geoMode == GeometryMode.clientResolution || geoMode == GeometryMode.scale
                    let mode = resizes && !sane ? GeometryMode.native : geoMode
                    onResizeRequested?(Int(mode), Int(geoWidth), Int(geoHeight), Int(geoScale))
                    break
                }
                if state == .helloSent {
                    state = .running
                    // The viewer reset its ACK state on this HELLO (`acks.reset()`): no
                    // re-ACKs are due until our first batch reaches it, so its silence
                    // until then is no stall (an in-session rebuild carried the old
                    // engine's deadline, up to 4.5 s ahead).
                    reAcksDueUntilUS = 0
                    sessionOpen = true
                    negotiatedVideoCodecs = videoEncoderFactory == nil ? []
                        : videoCodecPreference.filter {
                            caps & WireCaps.viewerBits(forVideoCodec: $0, glassActAV1: videoAV1FromGlassAct) != 0
                                && !stalledVideoCodecs.contains($0)
                        }
                    videoNegotiated = !negotiatedVideoCodecs.isEmpty
                    hevc444Negotiated = Self.negotiatesHEVC444(hostOffers: hevc444Offered, viewerCaps: caps,
                                                              negotiatedCodecs: negotiatedVideoCodecs)
                    cursorNegotiated = caps & WireCaps.cursor != 0
                    reducedFramesNegotiated = videoAV1FromGlassAct && caps & WireCaps.videoReducedFrames != 0
                    reducedHEVCNegotiated = caps & WireCaps.videoReducedHEVC != 0
                    viewerSentEarlyGeometry = caps & WireCaps.earlyGeometry != 0
                    arrivalFirstByteNegotiated = arrivalReportsCaps & caps & WireCaps.videoArrivalFirstByte != 0
                    // The handshake round trip seeds SRTT so the first batch
                    // timeout and tile-governor start are already RTT-aware.
                    // (An arrival stamp can predate a re-offered HELLO's
                    // stamp only for a stale reply; no sample beats a
                    // wrapped one.)
                    // (Not after an in-session rebuild: `continueSession` kept the
                    // session's readings, and this exchange waited on the Viewer
                    // rebuilding its canvas.)
                    if nowUS > helloSentUS, !linkCarriedOver {
                        updateSRTT(sample: nowUS - helloSentUS)
                        // The governor's start reads the path's length: the
                        // transport's minimum RTT bounds it where it has one.
                        // One round trip can carry a dozing radio's wake each
                        // way: with both ends in power save the HELLO took
                        // ~300 ms on a 37 ms path, and the governor opened at
                        // 32 KB a round trip (0.16 MB/s) on 15 Mbit/s.
                        let roundTripUS = min(nowUS - helloSentUS,
                                              transport.transportRTT.map { max($0.minUS, 1) } ?? .max)
                        governor.start(roundTripUS: roundTripUS, nowUS: nowUS)
                    }
                    lastPingUS = nowUS
                    if hostNotice != HostNotice.none { sendControl(.hostNotice(code: hostNotice)) }
                    hostDisplayNegotiated = caps & WireCaps.hostDisplaySize != 0
                    if hostDisplayNegotiated, let d = hostDisplaySize { sendControl(.hostDisplay(width: d.width, height: d.height)) }
                }
            case let .ack(frameSeq, dgramCnt, bitmap):
                lastControlNowUS = nowUS
                applyAck(frameSeq: frameSeq, dgramCnt: dgramCnt, bitmap: bitmap)
            case let .pong(_, tUS, _):
                lastPongUS = nowUS
                if nowUS > tUS {
                    updateSRTT(sample: nowUS - tUS)
                    pingRTTLatestUS = nowUS - tUS
                    pingRTTAtUS = nowUS
                    pingRTTMinUS = min(pingRTTMinUS, pingRTTLatestUS)
                }
            case let .ping(nonce, tUS):
                sendControl(.pong(nonce: nonce, tUS: tUS, recvTUS: nowUS))
            case let .scrollAck(frameSeq, skipped, digest):
                repairAfterScrollAck(frameSeq: frameSeq, skipped: skipped, digest: digest)
            case let .deltaNack(frameSeq, tiles):
                repairAfterDeltaNack(frameSeq: frameSeq, tiles: tiles)
            case let .keyframeAck(seq):
                commitKeyframeAck(seq: seq)
            case let .pauseHint(paused):
                guard paused != contentPaused else { break }
                contentPaused = paused
                // The resolution rung starts over either way (§4.9): what
                // the paused stretch read is no evidence about the link.
                scalePressure.restart()
                if !paused && regionActive {
                    // Quiet accumulated while paused must not dissolve the
                    // region the instant we resume.
                    regionLastChangeUS = nowUS
                }
                onPausedChanged?(paused)
            case let .resize(mode, width, height, scale):
                onResizeRequested?(Int(mode), Int(width), Int(height), Int(scale))
            case let .input(kind, x, y, a, b):
                // A dropped input opens no input → update measurement.
                if let filter = onFilterInputAt {
                    if !filter(kind, Int32(x), Int32(y), a, b, nowUS) { break }
                } else if let filter = onFilterInput, !filter(kind, Int32(x), Int32(y), a, b) { break }
                noteFocusPointer(kind: kind & 0x7F, x: Int(x), y: Int(y), nowUS: nowUS)
                lastInputUS = max(nowUS, 1)
                // Moves don't count: the viewer draws the pointer itself.
                // Downs, scrolls and key-downs are what change the screen.
                switch kind & 0x7F {
                case 2, 4, 5, 7: noteInputArrived(nowUS: nowUS)
                // A phased scroll (§3.8 kind 8) only when it scrolls: a phase boundary
                // without a delta may change nothing on screen.
                case PhasedScroll.kind where PhasedScroll(a: a, b: b).movesContent: noteInputArrived(nowUS: nowUS)
                default: break
                }
                onInput?(Int(kind), Int(x), Int(y), Int(a), Int(b))
            case let .clipboard(format, data):
                onClipboard?(format, data)
            case let .quality(scale, floor, pref):
                applyQualityPolicy(scalePct: Int(scale), floor: floor, preferSharpness: pref == 1,
                                   preferSmoothness: pref == 2)
            case let .windowSelect(windowID):
                onWindowSelect?(windowID)
            case let .displaySelect(displayID, place, x, y):
                onDisplaySelect?(displayID, place, x, y)
            case let .windowControl(action, width, height):
                onWindowControl?(action, width, height)
            case let .viewerLog(name, offset, total, data):
                onViewerLog?(name, offset, total, data)
            case let .textInput(text):
                noteInputArrived(nowUS: nowUS)
                lastInputUS = max(nowUS, 1)
                onTextInput?(text)
            case let .agentState(active, label):
                onAgentState?(active, label)
            case let .uiTreeRequest(requestID, windowID, maxNodes):
                onUITreeRequest?(requestID, windowID, Int(maxNodes))
            case let .viewerInfo(name):
                onViewerInfo?(name)
            case let .viewerBye(reason):
                onViewerBye?(reason)
            case let .received(bytes, tUS):
                // Not a PING: one between bursts reads empty while the link
                // is full. The standing queue's lag after a burst only marks
                // slow spans, which the max filter passes over.
                // Queued: a standing queue on the path, and the host holding
                // back what it had to send (§4.9, #144).
                let videoBacklog = transport.videoBacklogBytes
                let videoBacklogged = videoBacklog > 0
                if videoBacklogged { noteLimited(nowUS: nowUS) }
                let pathQueued = Self.pathQueued(standingUS: pathStandingQueueUS(nowUS: nowUS),
                                                 smoothedUS: videoSmoothedQueueUS, videoBacklogged: videoBacklogged)
                let queued = Self.receivedSpanQueued(pathQueued: pathQueued, hostLimited: hostLimited(nowUS: nowUS),
                                                     stack: transport.stackWindow, videoBacklogBytes: videoBacklog,
                                                     queuedDatagramBytes: transport.queuedDatagramBytes,
                                                     openBatches: openBatchCount)
                if pathQueued && !queued && transport.stackWindow != nil && hostLimited(nowUS: nowUS) {
                    stats.receivedSpansUnderUsed += 1
                }
                linkEstimate.noteReceived(bytes: bytes, viewerTUS: tUS, nowUS: nowUS, queued: queued,
                                          limitedSinceUS: limitedSinceUS, stallEndedUS: stallEndedUS)
            case let .syncRequest(region, generation):
                noteSyncRequest(region: region, generation: generation)
            case let .videoArrival(captureUS, arrivalUS):
                forwardOWD.noteArrival(captureUS: captureUS, arrivalUS: arrivalUS, nowUS: nowUS)
            case let .darkoExtension(sub, body):
                if let handler = onDarkoExtensionAt {
                    handler(sub, body, nowUS)
                } else {
                    onDarkoExtension?(sub, body)
                }
            case .earlyGeometry:
                // Wave 8.3: the hint is the app's, read before this engine exists (§4.10); one
                // that reaches an engine came after its HELLO and changes nothing.
                break
            case .hello, .scroll, .cursorPos, .cursorImage, .windowList, .uiTree, .agentScope, .hostNotice, .hostDisplay, .displayList, .displaySelected:
                break // host-originated / not addressed to the host
            }
        }
        if deframer.isMalformed {
            enterFailed("malformed control stream")
        }
    }

    /// True once this session's handshake completed: only then are input
    /// and the changes like it acted on. An in-session rebuild (§4.10)
    /// carries it over from the engine it replaces (`continueSession`), so
    /// input keeps flowing through the re-HELLO.
    public var sessionOpen = false

    /// An in-session rebuild (§4.10): this engine replaces `previous` on the
    /// same connection, before `start`. It keeps what the session already
    /// settled: that it's open, and the viewer's quality policy, which the
    /// viewer won't send again. Live 2026-10-29 on a plane, a rebuild for
    /// auto-scale dropped Prefer Smooth Motion for the rest of the session:
    /// the next region formed on HEVC, and the one after on AV1 at its
    /// default ceiling, on a 0.3–0.8 Mbit/s link.
    ///
    /// It keeps what it learned of the link, too: the round trip (SRTT and the
    /// PING readings), the tile governor, the datagram pacer, and what the
    /// link delivered. The link didn't change, only the picture did, and the
    /// re-HELLO's round trip is no reading of it: the Viewer rebuilds its
    /// canvas before it answers. Seeded from that exchange (205 ms live on a LAN
    /// at ~10 ms, #165), SRTT took ~20 s to decay, and the governor started over
    /// at a rate set by it (2.0 → 0.2 MB/s), so a resize's repaint took ~10 s.
    ///
    /// And where its datagrams stand in the transport's count: the transport
    /// numbers every datagram the connection is handed (`datagramHandoffUS`),
    /// and only engines hand it any, one at a time, so its count is this
    /// engine's `datagramsHanded` only if this engine continues the last
    /// one's. Restarted at 0, a rebuilt engine's first batches read the
    /// departures of the session's first datagrams, 5–59 s old: severe
    /// readings that halved the governor to its floor just as the resized
    /// canvas needed its repaint. The busy-stretch and ACK history (§4.9)
    /// is in that numbering, so it carries over with the governor.
    public func continueSession(from previous: HostEngine) {
        sessionOpen = previous.sessionOpen
        datagramsHanded = previous.datagramsHanded
        if previous.sessionOpen {
            srttUS = previous.srttUS
            pingRTTLatestUS = previous.pingRTTLatestUS
            pingRTTAtUS = previous.pingRTTAtUS
            pingRTTMinUS = previous.pingRTTMinUS
            governor = previous.governor
            pace = previous.pace
            linkEstimate = previous.linkEstimate
            scalePressure.seedLinkReadings(previous.linkEstimate.queuedSamples)
            linkRoom = previous.linkRoom
            linkCarriedOver = true
            lastDepartureUS = previous.lastDepartureUS
            ackLogIndex = previous.ackLogIndex
            ackLogUS = previous.ackLogUS
            ackLogNext = previous.ackLogNext
            stretchStartIndex = previous.stretchStartIndex
            stretchStartUS = previous.stretchStartUS
            stretchNext = previous.stretchNext
            countedStretch = previous.countedStretch
            countedStretchIndex = previous.countedStretchIndex
            lastInboundUS = previous.lastInboundUS
            reAcksDueUntilUS = previous.reAcksDueUntilUS
            stallEndedUS = previous.stallEndedUS
        }
        // (an encoder that stopped answering stays given up: a resize doesn't revive it)
        stalledVideoCodecs = previous.stalledVideoCodecs
        videoStalled = previous.videoStalled
        if let q = previous.clientQuality {
            applyQualityPolicy(scalePct: q.scalePct, floor: q.floor, preferSharpness: q.preferSharpness,
                               preferSmoothness: q.preferSmoothness)
        }
    }

    /// Messages that act on this Mac, held back until `sessionOpen`.
    /// Releases pass, so nothing held down stays down.
    /// An input the handshake gate dropped (darko-display Wave 11): counted, and a button's down
    /// reported (`onInputDroppedBeforeHandshake`) for the Host's immediate drop line.
    private func noteDroppedBeforeHandshake(_ message: ControlMessage) {
        switch message {
        case let .input(kind, _, _, _, b):
            stats.inputsDroppedBeforeHandshake += 1
            if InputDropLine.isButton(kind) { onInputDroppedBeforeHandshake?(kind, b) }
        case .textInput:
            stats.inputsDroppedBeforeHandshake += 1
        default:
            break
        }
    }

    static func waitsForHandshake(_ message: ControlMessage) -> Bool {
        switch message {
        case let .input(kind, _, _, _, _):
            let k = kind & 0x7F
            return k != 3 && k != 6 // mouse-up, key-up
        case let .windowControl(action, _, _):
            return action != WindowAction.endSession
        case .clipboard, .textInput, .windowSelect, .uiTreeRequest, .agentState, .resize, .displaySelect:
            return true
        default:
            return false
        }
    }

    /// `.failed` is terminal — no pixels, no PINGs — so the app must hear
    /// about it: its PONG liveness check only runs while `.running`, and a
    /// silently failed engine otherwise wedges the session until the viewer
    /// gives up.
    private func enterFailed(_ reason: String) {
        guard state != .failed else { return }
        state = .failed
        onFailed?(reason)
    }

    /// The transport lost the video stream (QUICTransport `onVideoReset`):
    /// frames and keyframes in flight are gone, and the viewer has discarded
    /// any partial message. A live region can't continue — its decoder is
    /// missing references and its encoder emits config only once — so it
    /// dissolves (lossless repaint) and re-forms later with a fresh START
    /// and sync frame. A keyframe in flight times out into the tile path.
    public func videoChannelReset() {
        guard state == .running else { return }
        stats.videoChannelResets += 1
        dissolveRegion(revealUnchanged: false)
    }

    /// Timeout resolution + PING cadence (1/s). Call regularly.
    public func tick(nowUS: UInt64) {
        resolveTimeouts(nowUS: nowUS)
        updateMotionRelief(nowUS: nowUS)  // (ends once the motion stopped; applies the stamp cap)
        // A new generation's sync frame the gate refused (a rescale's, an upgrade's, a skip's) on a
        // screen that stopped moving: no capture comes to send it, so the tick does once the gate
        // allows, and the Viewer isn't left on a stream that ended.
        // At most every `owedSyncRetryUS`, on the engine's clock moved up to now (the send gate's
        // budget refills on it; nothing else does while no capture comes).
        if generationSkipSyncOwed, regionActive, !regionStartSent, state == .running, !contentPaused,
           Self.elapsedUS(nowUS, since: owedSyncRetryAtUS) >= Self.owedSyncRetryUS {
            owedSyncRetryAtUS = nowUS
            lastEncodeNowUS = max(lastEncodeNowUS, nowUS)
            submitRegionFrame(forceSync: true)
        }
        applyVideoPTSGapCap()
        if let parked = parkedEncoder, Self.elapsedUS(nowUS, since: parked.sinceUS) >= Self.videoSessionParkUS {
            releaseParkedEncoder()
        }
        // An input nothing followed (it changed nothing on screen).
        if inputPendingSinceUS != 0, nowUS &- inputPendingSinceUS > Self.inputUpdateGiveUpUS { inputPendingSinceUS = 0 }
        checkEncoderStall(nowUS: nowUS)
        serviceStillRegion(nowUS: nowUS)
        if regionQuietDue(nowUS: nowUS) {
            dissolveRegion(nowUS: nowUS)
        }
        // After the quiet dissolve: a skip never spends its restart on a region this tick
        // tears down.
        checkGenerationSkip(nowUS: nowUS)
        // No application keepalive datagrams (INV-10 holds exactly): QUIC's
        // own keepalive on both tunnels (QUICTransport.keepAliveS) keeps an
        // idle flow — pinned mode can idle it for minutes — alive through
        // idle timers and middleboxes; `silentSessionOutlivesTheIdleTimeout`
        // proves it.
        if state == .running && nowUS &- lastPingUS >= 1_000_000 {
            pingNonce &+= 1
            sendControl(.ping(nonce: pingNonce, tUS: sendStampUS(nowUS)))
            lastPingUS = nowUS
            evaluateScalePressure(nowUS: nowUS)
            evaluateScaleRecovery(nowUS: nowUS)
            // The next region forms on what this allows (`allowedVideoCodecs`).
            if linkRoom.noteSecond(deliveredBytesPerSecond: linkEstimate.deliveredBytesPerSecond(nowUS: nowUS),
                                   recentCapacityBytesPerSecond: linkEstimate.recentCapacityBytesPerSecond(nowUS: nowUS),
                                   reports: linkReports) {
                updateSmoothFloor()
            }
            // A region that formed before AV1 was allowed (a session starts without room) or
            // ready (its kernels compiling) moves to it: a moving screen never dissolves.
            upgradeRegionCodec(nowUS: nowUS)
        }
    }

    /// The live region has been quiet for its wall-time limit: `tick` dissolves it.
    /// Video: captures may stop entirely (video paused on an otherwise-static
    /// screen) — quiescence dissolve must not depend on encode ticks.
    /// Scaled by the same adaptive patience as the tick-based limit: an
    /// unscaled 700 ms would fire in every Photos page gap (~2 s between
    /// pages) and silently bypass the anti-thrash escalation.
    /// contentPaused: quiet is expected (nothing is fed to the encoder) —
    /// dissolving would queue a settle repaint for a window nobody sees.
    func regionQuietDue(nowUS: UInt64) -> Bool {
        let quietUS = Self.videoQuietUSLimit
            &* UInt64(regionQuietLimit) / UInt64(Self.videoQuietTicksLimit)
        return regionActive && !contentPaused && nowUS &- regionLastChangeUS >= quietUS
    }

    // MARK: - Auto-scale pressure (thin links)

    /// Resolution is the adaptive ladder's rung below quality: when the
    /// link's ack-delay sits above the severe threshold for a sustained
    /// window (and quality has nowhere left to go), the app should downscale
    /// the capture — fewer pixels shrink video bitrate and settle size at
    /// once. Latched for the session: native restores
    /// on disconnect (the app's captureModified path), never mid-session —
    /// a healthy-streak swap-back would cost a renegotiation blink and invite
    /// an immediate return trip on an intermittently-healthy link.
    /// Fires at most once; evaluated on the 1 Hz PING cadence, from fresh
    /// readings only (`ScalePressure`).
    public var onScalePressureConstrained: (() -> Void)?
    /// The engine entered `.failed` (terminal). Engine queue, once.
    public var onFailed: ((_ reason: String) -> Void)?
    public static let autoScaleSevereSeconds = ScalePressure.severeSeconds
    public static let autoScaleThinVideoSeconds = ScalePressure.thinVideoSeconds
    private var scalePressure = ScalePressure()

    func noteInputArrived(nowUS: UInt64) {
        if inputPendingSinceUS == 0 { inputPendingSinceUS = max(nowUS, 1) }
    }

    /// An update left by `path`: close the input → update measurement, if one is open. A video
    /// frame is the formation's (`.videoForm`) when its region formed after the input arrived.
    func noteUpdateSent(nowUS: UInt64, path: InputUpdatePath) {
        guard inputPendingSinceUS != 0 else { return }
        let latency = nowUS &- inputPendingSinceUS
        let since = inputPendingSinceUS
        inputPendingSinceUS = 0
        guard latency < Self.inputUpdateGiveUpUS else { return }
        stats.inputUpdateUSSum &+= latency
        stats.inputUpdateCount += 1
        stats.inputUpdateMaxUS = max(stats.inputUpdateMaxUS, latency)
        switch path == .lossless ? .lossless : regionFormedUS >= since ? .videoForm : InputUpdatePath.videoLive {
        case .lossless:
            stats.inputUpdateLosslessUSSum &+= latency
            stats.inputUpdateLosslessCount += 1
        case .videoForm:
            stats.inputUpdateVideoFormUSSum &+= latency
            stats.inputUpdateVideoFormCount += 1
        case .videoLive:
            stats.inputUpdateVideoLiveUSSum &+= latency
            stats.inputUpdateVideoLiveCount += 1
        }
    }

    /// The viewer-reported link for the resolution rung: the recent queued
    /// capacity, but never under what the link delivered in the last ~10 s
    /// (a lower bound on it). A stall queues data while almost nothing
    /// arrives, so on its own it reads as a very thin link: in the lounge, a
    /// few seconds' stall right after 5.4 Mbit/s fired the rung. 0 without a
    /// queued reading.
    func thinLinkEvidence(nowUS: UInt64) -> Int {
        let capacity = linkEstimate.recentCapacityBytesPerSecond(nowUS: nowUS)
        return capacity == 0 ? 0 : max(capacity, linkEstimate.deliveredBytesPerSecond(nowUS: nowUS))
    }

    /// The host had more to send than went (§4.9): within the last
    /// `limitedHoldUS` the tile governor deferred tiles, a tick waited on
    /// the pacer, the video gate skipped a frame, or video waited in the
    /// transport. Otherwise it is app-limited, sending well
    /// under its budget: what arrives is what it chose to send, whatever the
    /// path's queue reads, and it says nothing about the link (#144).
    func hostLimited(nowUS: UInt64) -> Bool {
        lastLimitedUS != 0 && Self.elapsedUS(nowUS, since: lastLimitedUS) <= Self.limitedHoldUS
    }
    static let limitedHoldUS: UInt64 = 1_000_000

    /// The host held something back just now: extends the limited stretch,
    /// or starts one after a break longer than `limitedHoldUS`.
    func noteLimited(nowUS: UInt64) {
        let t = max(nowUS, 1)
        if !hostLimited(nowUS: t) { limitedSinceUS = t }
        lastLimitedUS = max(lastLimitedUS, t)
    }

    /// Why the resolution rung last moved, with the numbers behind it, for
    /// the app's log. Set just before `onScalePressureConstrained` or
    /// `onLinkRoomForFullResolution` fires (engine queue).
    public private(set) var scaleReason = ""

    /// The viewer-reported link (`LinkEstimate`, bytes/s; 0 = no reading):
    /// the most it delivered in ~10 s (a lower bound), and what arrived
    /// while the path was queued in ~10 s and ~60 s (its capacity).
    public struct LinkReading: Sendable {
        public var reports: Int
        public var delivered: Int
        public var recentCapacity: Int
        public var capacity: Int
    }

    public func linkReading(nowUS: UInt64) -> LinkReading {
        LinkReading(reports: linkEstimate.reports,
                    delivered: linkEstimate.deliveredBytesPerSecond(nowUS: nowUS),
                    recentCapacity: linkEstimate.recentCapacityBytesPerSecond(nowUS: nowUS),
                    capacity: linkEstimate.capacityBytesPerSecond(nowUS: nowUS))
    }

    private static func mbit(_ bytesPerSecond: Int) -> String {
        String(format: "%.1f Mbit/s", Double(bytesPerSecond) * 8 / 1e6)
    }

    private var scaleRecovery: ScaleRecovery?
    /// Time to try the full capture again: the link hasn't shown it's too
    /// thin (`armScaleRecovery`). Engine queue, once.
    public var onLinkRoomForFullResolution: (() -> Void)?

    /// This engine runs a capture the resolution rung halved: try
    /// `fullPixels` again unless the link shows it's too thin (§4.9,
    /// `ScaleRecovery`), no sooner than `holdUS` from now.
    public func armScaleRecovery(fullPixels: Int, holdUS: UInt64) {
        scaleRecovery = ScaleRecovery(fullPixels: fullPixels, holdUS: holdUS)
    }

    private func evaluateScaleRecovery(nowUS: UInt64) {
        // (nor is a paused second evidence of room: the count holds)
        guard var recovery = scaleRecovery, !contentPaused else { return }
        let queued = (pathStandingQueueUS(nowUS: nowUS) ?? 0) >= VideoRateController.queueLowUS
        let capacity = linkEstimate.capacityBytesPerSecond(nowUS: nowUS)
        if recovery.noteSecond(nowUS: nowUS, linkCapacityBytesPerSecond: capacity, queued: queued) {
            let room = ScaleRecovery.roomFactor * ScalePressure.thinBitsPerSecond(pixels: recovery.fullPixels) / 8
            scaleReason = "\(ScaleRecovery.roomySeconds) s without a queue after a \(recovery.holdUS / 1_000_000) s hold; "
                + "capacity " + (capacity == 0 ? "unmeasured" : Self.mbit(capacity))
                + " (room for the full capture: \(Self.mbit(room)))"
            onLinkRoomForFullResolution?()
        }
        scaleRecovery = recovery
    }

    /// The standing queue on the path (µs, §4.9) for the link estimate's
    /// queued spans and the rung's recovery: with video live, the video
    /// controller's short-window minimum of the transport's smoothed
    /// reading (`VideoRateController.standingQueueUS`, 300 ms), else that
    /// reading. A queue that stands shows in every reading; a Wi-Fi
    /// power-save wake's spike doesn't. Not the tile governor's
    /// per-datagram minimum: the governor keeps its own queue drained
    /// between bursts, so on a 1 Mbit/s link it read 0–30 ms while the
    /// smoothed RTT stood at 100–150 ms, and the thin-link rule waited
    /// 19 s instead of 9 for a queued span.
    func pathStandingQueueUS(nowUS: UInt64) -> UInt64? {
        (regionActive ? videoRate.standingQueueUS(nowUS: nowUS) : nil) ?? videoSmoothedQueueUS
    }

    /// Is the path queued, for a RECEIVED report (§4.9)? A queue that stands
    /// (`standingUS`, `pathStandingQueueUS`), or the smoothed reading with
    /// video backed up in the transport right now: real backlog, not a
    /// wake's spike. (The standing reading lags a queue that is still
    /// building by its window, and the first reports anchor spans: alone it
    /// put a 1 Mbit/s link's first capacity reading 2 s later.)
    static func pathQueued(standingUS: UInt64?, smoothedUS: UInt64?, videoBacklogged: Bool) -> Bool {
        (standingUS ?? 0) >= VideoRateController.queueLowUS
            || (videoBacklogged && (smoothedUS ?? 0) >= VideoRateController.queueLowUS)
    }

    /// Is a RECEIVED report a capacity reading (`LinkEstimate`, queued)? The
    /// path read queued and the host was holding back (§4.9, #144), and
    /// some of what it held was on the path: not when the stack had over
    /// half its congestion window free (`stack`: its window and bytes in
    /// flight; nil, a transport that keeps none, leaves the rule as before)
    /// while nothing of ours waited anywhere — no video backlog, nothing in
    /// the datagram pacer, the batch slots not both open. Then the delay the
    /// path showed isn't a queue we built: a radio dozing between sparse
    /// sends delays every round trip by its wakes. Live (2026-12-06, a cold
    /// LAN connect over 6 GHz Wi-Fi): srtt 114–176 ms with 0–5 KB in flight
    /// of a 99–144 KB window; what arrived (the governor's own starved rate)
    /// read as the link's capacity, 1.56–3.4 Mbit/s, and the rung halved a
    /// 4K capture 10 s in. A saturated thin link keeps its window full
    /// (300 kbit/s–2 Mbit/s cellular: a 4.9–10 KB window, all in flight) or
    /// its video backed up, and its readings stand.
    static func receivedSpanQueued(pathQueued: Bool, hostLimited: Bool,
                                   stack: (cwnd: Int, bytesInFlight: Int)?, videoBacklogBytes: Int,
                                   queuedDatagramBytes: Int, openBatches: Int) -> Bool {
        guard pathQueued, hostLimited else { return false }
        if let stack, stack.cwnd > 0, 2 * stack.bytesInFlight < stack.cwnd,
           videoBacklogBytes == 0, queuedDatagramBytes == 0, openBatches < 2 {
            return false
        }
        return true
    }

    /// Can what arrives now measure the link, for the resolution rung's
    /// capacity rules (`ScalePressure.evidenceMeasurable`)? Not while a
    /// sender holds back only under its own startup limit below the rung's
    /// bar (`barBitsPerSecond`) — the video region capped only by its
    /// startup cap, the tile governor deferring in slow start — and neither
    /// has measured the link. Readings then are the host's own rate.
    func rungEvidenceMeasurable(nowUS: UInt64, barBitsPerSecond: Int) -> Bool {
        ScalePressure.evidenceMeasurable(
            videoActive: regionActive, videoRateBytesPerSecond: videoRate.rate,
            videoStartupCapBps: videoRate.startupCap, governorSlowStart: governor.slowStart,
            governorDeferring: lastGovernorDeferUS != 0
                && Self.elapsedUS(nowUS, since: lastGovernorDeferUS) <= Self.limitedHoldUS,
            governorRateBytesPerSecond: governor.rate(rateLimit), barBitsPerSecond: barBitsPerSecond)
    }

    /// The motion scale (Wave 10A) stepped within `motionScaleSettleUS`, or a step's encoder is
    /// starting: the resolution rung's capacity rules wait for it to take effect.
    func motionScaleSettling(nowUS: UInt64) -> Bool {
        rescalePrep != nil || (lastMotionStepUS != 0 && Self.elapsedUS(nowUS, since: lastMotionStepUS) < Self.motionScaleSettleUS)
    }

    private func evaluateScalePressure(nowUS: UInt64) {
        // Paused (the viewer can't be seen): the host sends nothing, and
        // nothing it reads is evidence (#144).
        guard !contentPaused else { return }
        let evidence = thinLinkEvidence(nowUS: nowUS)
        let pixels = grid.width * grid.height
        let measurable = rungEvidenceMeasurable(nowUS: nowUS,
                                                barBitsPerSecond: ScalePressure.thinBitsPerSecond(pixels: pixels))
        guard scalePressure.noteSecond(ackSampleUS: ackDelaySampleUS, ackDelayUS: ackDelayUS,
                                       severeAckDelayUS: Self.governorSevereAckDelayUS,
                                       videoLinkMeasurements: videoRate.linkMeasurements,
                                       videoRateBytesPerSecond: videoRate.rate,
                                       videoLastDrainBytesPerSecond: videoRate.lastLinkDrain,
                                       linkCapacityBytesPerSecond: evidence,
                                       linkCapacityReadings: linkEstimate.queuedSamples, pixels: pixels,
                                       measurable: measurable, capacityRulesHeld: motionScaleSettling(nowUS: nowUS))
        else { return }
        let bar = Self.mbit(ScalePressure.thinBitsPerSecond(pixels: pixels) / 8)
        switch scalePressure.firedBy {
        case .thinLink?:
            scaleReason = "the viewer received \(Self.mbit(evidence)) while the path was queued, "
                + "under the \(bar) bar, \(ScalePressure.thinVideoSeconds) s in a row"
                + (transport.stackWindow.map { " (stack: \($0.bytesInFlight / 1024) KB in flight of a \($0.cwnd / 1024) KB window)" } ?? "")
        case .thinVideo?:
            scaleReason = "video drained \(Self.mbit(max(videoRate.rate, videoRate.lastLinkDrain))), "
                + "under the \(bar) bar, \(ScalePressure.thinVideoSeconds) s in a row"
        case .slowAcks?, nil:
            scaleReason = "tile ACK delay \(ackDelayUS / 1000) ms, over \(Self.governorSevereAckDelayUS / 1000) ms, "
                + "\(ScalePressure.severeSeconds) s in a row"
        }
        onScalePressureConstrained?()
    }

    // MARK: - Encode tick (§4.3)

    /// §3.3 budget: `min(transport max − 32, 1200)`. Nil below 1024 — no QUIC
    /// path is that small (Initial packets need 1200-byte UDP payloads), and
    /// the arena's per-tile record/header headroom assumes it.
    static func datagramBudget(forTransportMax max: Int) -> Int? {
        let b = min(max - 32, 1200)
        return b >= 1024 ? b : nil
    }

    /// `retainedFrameDrain`: the tick re-scans the frame already captured (the app's drain while
    /// captures are quiet, `dirtyRects` nil), not a new capture. Whatever it finds is no motion: it
    /// is never a capture for the thin-link hold's heavy streak (`freshCaptureCounter`) and, with two
    /// ticks of churn or a thin-link hold in force, casts no formation vote (Wave 10B review).
    public func encodeTick(
        frame: UnsafeRawBufferPointer,
        bytesPerRow: Int,
        dirtyRects: [DirtyRect]?,
        captureTimestampUS: UInt64,
        nowUS: UInt64,
        retainedFrameDrain: Bool = false
    ) {
        // Encode duty (Auto's headroom bound): this tick's real encode time
        // over the capture interval since the previous tick (`nowUS` — real
        // in the app, trace time in a replay).
        let encodeStartUS = encodeTimer?()
        let encodeIntervalUS = lastEncodeNowUS == 0 ? 0 : Self.elapsedUS(nowUS, since: lastEncodeNowUS)
        lastEncodeNowUS = nowUS
        defer {
            if let encodeStartUS, let encodeTimer {
                governor.noteEncode(durationUS: Self.elapsedUS(encodeTimer(), since: encodeStartUS),
                                    intervalUS: encodeIntervalUS)
            }
        }
        // Re-read every tick: QUIC reports the path's usable datagram size
        // only once the flow is ready — after this engine was built — and a
        // budget above it makes every full datagram fail to send, looping
        // the same tiles through timeout forever.
        if let live = Self.datagramBudget(forTransportMax: transport.maxDatagramSize), live != budget {
            budget = live
        }
        resolveTimeouts(nowUS: nowUS)
        guard state == .running else { return }
        // The video controller reads the tile path's standing queue too
        // (§4.9): its per-datagram minimum sees through power-save jitter.
        if let standing = governor.standingQueue(nowUS: nowUS) {
            videoRate.notePathQueue(standing.queueUS, sampledAtUS: standing.sampledAtUS)
        }
        // Paused: viewer invisible — ship nothing at all. Changed pixels
        // still differ from the ACKed map and re-qualify on resume (INV-4's
        // argument); the active region idles un-dissolved.
        if contentPaused {
            stats.ticksPaused += 1
            noteSkippedRects(dirtyRects)
            return
        }
        currentCaptureUS = captureTimestampUS
        tickRoutesRegionChange = false  // (`collectCandidates` decides it for a tick that collects)
        // INV-4: newest wins, never queue. Changed pixels still differ from the
        // ACKed map and re-qualify on the next allowed tick.
        //
        // The same holds for the transport's pacer: a batch encoded behind a
        // deep backlog only waits there, and an overflowing pacer queue
        // drops the OLDEST datagrams — the ones about to leave. Measured at
        // cold start (2048² over QUIC) without this wait: the first batch
        // (~14.6k datagrams) plus the second open batch overflow the queue,
        // 1,431 datagrams die on the host, and the adaptive pace reads them
        // as viewer loss and halves itself. Waiting for the backlog to drain
        // sends fresher pixels no later.
        applyPace(nowUS: nowUS) // the stack's rate moves per ACK
        let pacerBacklogged = transport.pacesDatagrams
            && transport.queuedDatagramBytes > Self.pacerBacklogLimitBytes(pace: transportPace)
        guard regularOpenBatchCount < 2 && !pacerBacklogged else {
            stats.batchesDropped += 1
            if pacerBacklogged {
                stats.pacerBacklogSkips += 1
                // (Waiting on two open batches is latency, not the link's
                // rate: on Wi-Fi power save every ACK can wait for a wake.)
                noteLimited(nowUS: nowUS)
            }
            noteSkippedRects(dirtyRects)
            // Video: the path is exempt from record-pipeline saturation —
            // an active region keeps streaming (its frames don't ride
            // batches) — and motion under this capture's own dirty rects
            // can form one (`formOnSaturatedTick`, §4.6). No batch goes out
            // either way.
            // Both batches open or the pacer backed up: residual work piles
            // up under a lossless scroll — let video form.
            releaseScrollLease(.residual)
            // The express slot (Wave 10B, `expressTileSlot`): both slots open, the pacer not
            // holding back, a few fresh tiles may go at once (INV-4's extension).
            if expressTileSlot && !pacerBacklogged, let rects = dirtyRects {
                sendExpressBatch(frame: frame, bytesPerRow: bytesPerRow, rects: rects,
                                 captureTimestampUS: captureTimestampUS, nowUS: nowUS)
            }
            if videoNegotiated {
                videoSaturatedTick(frame: frame, bytesPerRow: bytesPerRow,
                                   dirtyRects: dirtyRects, nowUS: nowUS)
            }
            return
        }
        precondition(bytesPerRow >= grid.width * 4, "bytesPerRow too small")
        precondition(frame.count >= (grid.height - 1) * bytesPerRow + grid.width * 4, "frame too small")

        let signpostState = Signposts.host.beginInterval("encode", id: Signposts.host.makeSignpostID())
        defer { Signposts.host.endInterval("encode", signpostState) }

        collectCandidates(dirtyRects: dirtyRects)

        let slot = batches[0].active ? 1 : 0
        batches[slot].tiles.removeAll(keepingCapacity: true)
        packer.reset()
        var qualified = 0
        let maxFragPayload = budget - DatagramHeader.byteSize - 8

        // Hash candidates in place (no copies; §4.5 canonical
        // row order via XXH64.hashRows). Read-only over the frame and disjoint
        // writes per candidate, so wide candidate sets fan out across cores;
        // encodeTick itself stays synchronous on the encode queue (§8.8 —
        // this is data parallelism, not actors/await).
        hashCandidates(frame: frame, bytesPerRow: bytesPerRow)

        // Cold start with video (§4.3 step 3): the first paint
        // IS the video stream — form the full-screen region on the very
        // first tick and let the encoder's sync frame carry the picture. Wire cost is one streaming-sized frame
        // instead of the striped WebP pair (lossy paint + lossless keyframe
        // is ~MBs of reliable-stream data at 5K — tens of seconds on a
        // residential uplink). Every tile stays cold (ackedHash = 0), so the
        // usual dissolve → pendingRepaint → governed tile path performs the
        // lossless settle behind the already-presented picture.
        if !firstBatchSent && videoNegotiated && !regionActive {
            formRegion(frame: frame, bytesPerRow: bytesPerRow, nowUS: nowUS)
            if regionActive {
                firstBatchSent = true
                stats.videoColdStarts += 1
                stats.lastTickQualifiedTiles = 0
                return
            }
            // Encoder refused to start — fall through to the keyframe path.
        }

        // Cold start without video (§4.3 step 3, §4.7) — a video-less
        // session, or the encoder refused to start: the entire first frame as one striped
        // VP8L keyframe on the reliable stream — 2–3× smaller than the tile
        // flood and immune to datagram loss. Falls through to the normal
        // path when the frame is too incompressible to fit the budget.
        // A lossy q90 first paint goes out ahead of it on the same
        // ordered stream — a full picture in a blink, transient by
        // construction (see KeyframeCodec.webpLossyStriped).
        if !firstBatchSent && coldStartKeyframes && !kfActive {
            if lossyFirstPaintEnabled {
                sendLossyFirstPaint(c0: 0, r0: 0, c1: grid.cols - 1, r1: grid.rows - 1,
                                    frame: frame, bytesPerRow: bytesPerRow)
            }
            if sendKeyframe(c0: 0, r0: 0, c1: grid.cols - 1, r1: grid.rows - 1,
                            frame: frame, bytesPerRow: bytesPerRow, nowUS: nowUS) {
                firstBatchSent = true
                stats.lastTickQualifiedTiles = 0
                return
            }
            stats.keyframeFallbacks += 1
        }

        // Scroll detection (§4.3 step 4, §4.8): if the tick is heavy, try to
        // explain it as a shift of ACKed content (vertical, horizontal or a
        // 2-D drag); on success the SCROLL op ships via control, the
        // shadow/acked maps shift, and qualification sees most tiles already
        // satisfied.
        maybeEmitScroll(frame: frame, bytesPerRow: bytesPerRow)

        // Large fresh churn with video negotiated (§4.6): when a single
        // capture invalidates more fresh tiles than the 60 Hz VP8L budget
        // (`webpTileLimit`), packing them on the forming tick would dump
        // megabytes of un-VP8L'd LZ4 datagrams right alongside the new
        // region's sync frame — saturating Wi-Fi for ~500–800 ms on scroll or
        // window-drag start and full-screen page swaps. Form the region first
        // (like cold start above) so one streaming-sized sync frame paints the
        // screen immediately; if motion stops, dissolve/settle paints the
        // lossless copy with VP8L behind the already-shown picture. Smaller
        // changes (≤ `webpTileLimit`) keep the normal forming-tick tile path.
        if videoNegotiated, !regionActive, dirtyRects != nil,
           worklistFresh > Self.webpTileLimit,
           videoEncoderFactory != nil, !videoStalled, !videoSuppressed,
           (videoTickCounter + 1) - lastDissolveTick >= Self.videoReformGuardTicks {
            var freshDemand = 0, freshChurning = 0
            for i in 0..<worklistFresh {
                let idx = Int(worklist[i])
                let h = hashResults[i]
                if ledger.qualifies(idx, hash: h) { freshDemand += 1 }
                let seen = lastObservedHash[idx]
                if seen != 0 && h != seen && h != ledger[idx].ackedHash { freshChurning += 1 }
            }
            if freshDemand > Self.webpTileLimit && freshChurning >= Self.pinnedFormMinTiles
                && !thinLinkHoldsReform(nowUS: nowUS, demand: freshDemand, tick: freshCaptureCounter + 1) {
                videoTickCounter += 1
                freshCaptureCounter += 1
                formRegion(frame: frame, bytesPerRow: bytesPerRow, nowUS: nowUS)
                if regionActive {
                    for i in 0..<worklist.count {
                        let idx = Int(worklist[i])
                        reclaimOverlaidTile(idx, hash: hashResults[i])
                        if !inRegion[idx] && ledger.qualifies(idx, hash: hashResults[i]) {
                            deferQualifiedTile(idx)
                        }
                    }
                    stats.lastTickQualifiedTiles = 0
                    return
                }
                videoTickCounter -= 1
                freshCaptureCounter -= 1
            }
        }

        // The batch seq is claimed AFTER any scroll emission: the scroll
        // consumes a seq of its own, and the residual batch must be strictly
        // newer or the viewer's LWW gate (tileSeq = scrollSeq) blocks every
        // same-tick residual (a same-seq collision diverges the real-trace
        // golden).
        let frameSeq = nextFrameSeq

        // Qualify (§4.3 step 5; serial, cheap): send iff changed vs ACKed AND
        // not identical to what is already in flight (skip-if-identical-in-
        // flight covers the ACK round trip).
        //
        // Send governor (§4.9): qualification is where the global send-rate cap
        // lives. A deferred tile is NOT queued — it simply fails to qualify
        // this tick and re-qualifies next tick against the CURRENT frame, so
        // pacing degrades temporal resolution under overload, never
        // freshness (the INV-4 property, applied per tile). Deferrals still
        // count as pending work (lastTickQualifiedTiles) so settle knows the
        // canvas hasn't converged.
        governor.adapt(nowUS: nowUS, ceiling: governorCeiling)
        governor.refill(nowUS: nowUS, limit: rateLimit)
        applyPace(nowUS: nowUS)
        stats.governorRate = governor.rate(rateLimit)
        stats.governorQueueCuts = governor.queueCuts
        stats.governorSevereCuts = governor.severeCuts
        stats.governorLossCuts = governor.lossCuts
        stats.governorQueueHolds = governor.queueHolds
        stats.governorQueueUS = governor.queueDelayUS
        stats.encodeDutyPercent = Int((governor.encodeDuty ?? 0) * 100)
        var governorBudget = governor.tokens
        var governorDeferred = 0
        // This tick's fresh tiles that wanted to send, admitted or deferred:
        // video formation's demand (`videoPhase`). Owed tiles (pass 1: a
        // repaint, a carry) are debt, not motion: counted, a still screen's
        // owed tiles — a dissolve's cold repaint, governor-starved carry —
        // could re-form the region from its own repaint.
        var freshDemand = 0
        var freshDeferred = 0
        let estimate = governor.admissionEstimate
        qualTiles.removeAll(keepingCapacity: true)
        qualHashes.removeAll(keepingCapacity: true)
        // Fresh before owed: admitted in the same rotation as what the user
        // just typed, a dissolve's repaint — hundreds of owed tiles — would
        // queue a keystroke behind up to 1.8 s of catch-up on a 150 ms
        // tether (BENCHMARKS 'Fresh-before-owed admission; video cap on an
        // unmeasured queue'). Pass 0 admits this tick's dirty
        // rects; pass 1 the owed tiles, capped at `owedBurstUS` of the rate
        // per tick so a repaint trickles instead of bursting into the path
        // ahead of the next keystroke. Rotating admission (SendGovernor.rotor)
        // within each pass.
        var exhaustedAt = -1
        let owedCap = max(estimate, governor.rate(rateLimit) * Self.owedBurstUS / 1_000_000)
        // The thin-link settle budget (§4.6, off unless `thinLinkSettleBudget`): on a thin link
        // the owed pass goes nearest the focus first, and while input or video is recent (then
        // relaxing, while its repaint is unconfirmed) its background tiles (a dissolve's repaint,
        // handoff records) spend a bucket of their own, refilled at `thinLinkBackgroundShare` of
        // the link. Fresh tiles never wait on it; a full scan's unchanged background tiles aren't
        // fresh.
        let thinCapacity = thinLinkCapacity()
        let thinOrdered = thinCapacity != nil
        let thinRate = thinLinkBudgetRate(capacity: thinCapacity, nowUS: nowUS)
        if thinRate != nil && tickFullScan { demoteUnchangedThinBackground() }
        var thinBudget = refillThinBudget(rate: thinRate, nowUS: nowUS, estimate: estimate)
        let thinCharge = thinTileEstimate > 0 ? thinTileEstimate : estimate
        var thinDeferred = 0
        var qualFresh = 0
        for pass in 0..<2 {
        if pass == 1 { qualFresh = qualTiles.count }
        let lo = pass == 0 ? 0 : worklistFresh
        let span = (pass == 0 ? worklistFresh : worklist.count) - lo
        guard span > 0 else { continue }
        let ordered = pass == 1 && thinOrdered
        if ordered { orderOwedNearestFocus(lo: lo, count: span, nowUS: nowUS) }
        var start = 0
        if governor.rotor > 0 && !ordered {
            while start < span && Int(worklist[lo + start]) < governor.rotor { start += 1 }
            if start == span { start = 0 }
        }
        let passBudgetStart = governorBudget
        for n in 0..<span {
            let i = ordered ? Int(thinOwedOrder[n]) : lo + (start + n) % span
            let idx = Int(worklist[i])
            let h = hashResults[i]
            reclaimOverlaidTile(idx, hash: h)
            if !ledger.qualifies(idx, hash: h) {
                // (a dissolve's repaint tile already exact: nothing of it left to land)
                if thinLinkSettleBudget && thinBackground[idx] && ledger[idx].inflightSeq == 0 {
                    clearThinBackground(idx)
                }
            } else {
                if pass == 0 { freshDemand += 1 }
                let owedSpent = passBudgetStart - governorBudget
                guard governorBudget > 0, pass == 0 || owedSpent < owedCap else {
                    governorDeferred += 1
                    if pass == 0 { freshDeferred += 1 }
                    if exhaustedAt < 0 { exhaustedAt = idx }
                    // A deferred tile is owed a send that dirty rects may
                    // never volunteer again: capture only reports tiles whose
                    // pixels CHANGE, and "qualified" means "differs from the
                    // ACKed copy", not "still changing" — a tile that changed
                    // once and lost the budget would otherwise sit stale for
                    // as long as captures stay busy elsewhere (the app's
                    // quiet-gap full scans never fire). COLD tiles (cold
                    // start, dissolve repaint, timeout, NACK) re-arm
                    // pendingRepaint — they are settle work. WARM tiles ride
                    // the separate carry mask, which re-volunteers them
                    // without counting as settle volunteers: churn overload
                    // is not a settle drain (tickSettleVolunteers gates VP8L
                    // probing).
                    deferQualifiedTile(idx)
                    continue
                }
                if pass == 1 && thinRate != nil && isThinBackground(idx) {
                    // Not the governor's deferral: the governor isn't the limit here, and
                    // counted as one its growth and the link's capacity readings would read
                    // the budget's own pace back (§4.9 `hostLimited`).
                    guard thinBudget > 0 else {
                        thinDeferred += 1
                        deferQualifiedTile(idx)
                        continue
                    }
                    thinBudget -= thinCharge
                }
                governorBudget -= estimate
                qualTiles.append(worklist[i])
                qualHashes.append(h)
            }
        }
        }
        stats.thinLinkDeferredTiles += thinDeferred
        governor.rotor = exhaustedAt >= 0 ? exhaustedAt : 0
        if governorDeferred > 0 {
            governor.noteDeferred()
            noteLimited(nowUS: nowUS)
        }
        if governorDeferred > 0 { lastGovernorDeferUS = max(nowUS, 1) }
        stats.governorDeferredTiles += governorDeferred
        // Fresh tiles the governor couldn't take: the lossless scroll's
        // residual is piling up — video carries the motion from here.
        if freshDeferred > 0 { releaseScrollLease(.residual) }
        let qualCount = qualTiles.count

        // Per-tile codec choice (§4.3 step 6): parallel per-tile payload
        // encode. Each qualifying tile is extracted into its retention slot
        // (which doubles as the RAW payload and the shadow-promotion source)
        // and compressed best-of:
        // RAW/LZ4/LZBITMAP always; WEBPL (VP8L, ~240 µs/tile at z4) only when
        // the tick is small enough that its fanned-out cost fits the 60 Hz
        // tick interval.
        // Settle drain (post-dissolve repaint, captures quiet): the content
        // is static and the CPU idle, so probe VP8L at the settle cap
        // instead of the 60 Hz limit — the governor's burst bucket admits a
        // dissolve repaint in ticks of 1000s of tiles, and the all-or-
        // nothing gate below would ship ENTIRE settles as LZ4 (~3× the
        // bytes on text; measured in BENCHMARKS.md "Settle coalescing").
        // A full 5K settle (3,600 tiles) fits the 4096 cap ≈ 100 ms fanned
        // out — a one-time stall on a quiet queue.
        // The sustained tile rate (`tileEffortNow`): qualifying tiles a
        // second, smoothed over ~half a second of ticks.
        if encodeIntervalUS > 0 {
            let alpha = min(1.0, Double(encodeIntervalUS) / Double(Self.sustainedRateWindowUS))
            let sample = Double(qualCount) * 1_000_000 / Double(encodeIntervalUS)
            sustainedTileRate += alpha * (sample - sustainedTileRate)
        }
        let settleDrain = (!regionActive || regionSettling) && tickSettleVolunteers > 0
        let webpLimit = settleDrain ? Self.webpTileLimitSettleCap : Self.webpTileLimit
        let tryWebP = qualCount > 0 && qualCount <= webpLimit
        if qualCount > 0 {
            // Routing memory gate: even inside the global time budget, tiles
            // whose recent VP8L probes lost sit out until their backoff
            // countdown re-probes them. Countdown ticks only when the global
            // gate is open (a heavy tick probes nobody and teaches nothing).
            for q in 0..<qualCount {
                let idx = Int(qualTiles[q])
                deltaBases[q] = deltaRecords && ledger[idx].inflightSeq == 0
                    ? ledger[idx].ackedHash : 0
                // An ACKed cache entry holds this content (a repeating
                // animation frame, a revert): it becomes a REF at packing,
                // so no codec runs on it — LZ4, VP8L and DELTA trials all
                // lose to an 11-byte REF anyway (Diag 4, 2026-12-06: VP8L
                // was 22 % of an idle desktop's encode, 25–30 % of its tiles
                // cache hits).
                let changed = qualHashes[q] != lastObservedHash[idx]
                if changed && thinLinkSettleBudget && q < qualFresh && inputPendingSinceUS != 0 {
                    noteFocusChange(idx, nowUS: nowUS) // (§4.6: where the user is looking, the pointer parked)
                }
                let hot = changed ? noteTileChange(idx, nowUS: nowUS) : tileIsHot(idx, nowUS: nowUS)
                let (_, _, tw, th) = grid.rect(of: idx)
                if tw == TileGrid.tileSize && th == TileGrid.tileSize && cache.hasStored(hash: qualHashes[q]) {
                    webpTryFlags[q] = Self.webpTryCacheCandidate
                    stats.cacheEncodesSkipped += 1
                    continue
                }
                if hot && hotTileFastCodec {
                    webpTryFlags[q] = Self.webpTryHot
                    stats.hotTileBypasses += 1
                    continue
                }
                if tryWebP {
                    if webpSkips[idx] > 0 {
                        webpSkips[idx] -= 1
                        webpTryFlags[q] = Self.webpTryNo
                        stats.webpProbesSkipped += 1
                    } else {
                        webpTryFlags[q] = Self.webpTryProbe
                        stats.webpProbes += 1
                    }
                } else {
                    webpTryFlags[q] = Self.webpTryNo
                }
            }
            qualTiles.withUnsafeBufferPointer { tilesBuf in
                encodeMeta.withUnsafeMutableBufferPointer { metaBuf in
                    webpTryFlags.withUnsafeBufferPointer { flagsBuf in
                        for worker in encodeWorkers {
                            worker.webpSubPixelBudget = Self.deltaWebpPixelBudgetPerWorker
                        }
                        deltaBases.withUnsafeBufferPointer { basesBuf in
                            let job = PayloadEncodeJob(
                                frame: frame, bytesPerRow: bytesPerRow, grid: grid,
                                tiles: tilesBuf,
                                retentionBase: retention[slot].baseAddress!,
                                outBase: encodeOut.baseAddress!,
                                meta: metaBuf,
                                count: qualCount, workers: encodeWorkers, webpTry: flagsBuf,
                                deltaBases: basesBuf,
                                shadow: UnsafeRawBufferPointer(shadow), canvasWidth: grid.width,
                                vp8lEffort: tileEffortNow(qualifiedTiles: qualCount))
                            if qualCount >= 8 {
                                DispatchQueue.concurrentPerform(iterations: encodeWorkers.count) { job.run($0) }
                            } else {
                                job.runSerially()
                            }
                        }
                    }
                }
            }
            for q in 0..<qualCount where encodeMeta[q].webpOutcome != 0 {
                let idx = Int(qualTiles[q])
                if encodeMeta[q].webpOutcome == 1 {
                    webpBackoff[idx] = 0
                } else {
                    let next = webpBackoff[idx] == 0
                        ? Self.webpBackoffInitial
                        : min(webpBackoff[idx] &* 2, Self.webpBackoffMax)
                    webpBackoff[idx] = next
                    webpSkips[idx] = next
                }
            }
        }

        // Pack (§4.3 step 7): serial fragmentation + packing (arena order matters).
        var capDeferred = 0
        var thinBytes = 0, thinTiles = 0 // (the background tiles' real bytes: what the thin budget is charged)
        for q in 0..<qualCount {
            // dgram_cnt is a u16 and one tile can span up to 255 datagrams:
            // stop admitting before the count could overflow (a 6K/8K screen
            // of incompressible RAW tiles can pass the governor's estimate and
            // would trip the precondition below). The rest ship next tick.
            if packer.closedCount > maxBatchDatagrams - 256 {
                for rest in q..<qualCount { deferQualifiedTile(Int(qualTiles[rest])) }
                capDeferred = qualCount - q
                stats.batchCapDeferredTiles += capDeferred
                break
            }
            let idx = Int(qualTiles[q])
            let hash = qualHashes[q]
            let (_, _, tw, th) = grid.rect(of: idx)
            let tight = UnsafeRawBufferPointer(
                start: retention[slot].baseAddress!.advanced(by: q * Self.tileBytes),
                count: tw * th * 4)

            // Tile-cache decision (full 64×64 tiles only): a verified hit ships
            // an 11-byte REF; a miss with an allocatable slot wraps the payload
            // in STORE_APPLY so the content seeds the cache.
            //
            // A REF (11 B) beats every encoding, DELTA included — only the
            // STORE is barred for DELTA-coded tiles (a STORE wraps absolute
            // content). Skipping the lookup for DELTA tiles too would make a
            // revert to cached content (blink, window switch-back) always
            // ship the larger DELTA.
            var cacheKind: UInt8 = 0
            var cacheSlot: UInt16 = 0
            var meta = encodeMeta[q]
            if tw == TileGrid.tileSize && th == TileGrid.tileSize {
                if let hit = cache.lookup(hash: hash, tight: tight) {
                    cacheKind = 2
                    cacheSlot = UInt16(hit)
                    cache.pinRef(hit)
                    stats.cacheRefsSent += 1
                } else if webpTryFlags[q] == Self.webpTryCacheCandidate {
                    // A candidate whose verified lookup missed (its slot was
                    // reused for a STORE earlier in this pack, or a hash
                    // collision): LZ4 it here rather than ship 16 KB RAW.
                    stats.cacheCandidateMisses += 1
                    let out = UnsafeMutableRawBufferPointer(
                        start: encodeOut.baseAddress!.advanced(by: q * Self.tileBytes), count: Self.tileBytes)
                    let n = encodeWorkers[0].codec.encode(src: tight, dst: out)
                    if n > 0 && n < tight.count {
                        meta = EncodedMeta(opcode: Opcode.lz4, length: Int32(n), webpOutcome: 0)
                        encodeMeta[q] = meta
                    }
                } else if meta.opcode != Opcode.delta, let slot = cache.beginStore(hash: hash) {
                    cacheKind = 1
                    cacheSlot = UInt16(slot)
                    stats.cacheStoresSent += 1
                }
            }

            let opcode: UInt8
            let body: UnsafeRawBufferPointer
            var prefixLen = 0
            switch cacheKind {
            case 2: // REF: the whole payload is the prefix
                opcode = Opcode.cache
                prefixLen = CachePayload.writeRef(slot: cacheSlot, contentHash: hash, into: cachePrefix)
                body = UnsafeRawBufferPointer(start: nil, count: 0)
            case 1: // STORE_APPLY prefix ++ the tile's own payload
                opcode = Opcode.cache
                prefixLen = CachePayload.writeStoreApplyPrefix(slot: cacheSlot, innerOpcode: meta.opcode,
                                                               into: cachePrefix)
                body = UnsafeRawBufferPointer(
                    start: meta.opcode == Opcode.raw
                        ? retention[slot].baseAddress!.advanced(by: q * Self.tileBytes)
                        : encodeOut.baseAddress!.advanced(by: q * Self.tileBytes),
                    count: Int(meta.length))
            default:
                opcode = meta.opcode
                if opcode == Opcode.delta { stats.deltasSent += 1 }
                body = UnsafeRawBufferPointer(
                    start: meta.opcode == Opcode.raw
                        ? retention[slot].baseAddress!.advanced(by: q * Self.tileBytes)
                        : encodeOut.baseAddress!.advanced(by: q * Self.tileBytes),
                    count: Int(meta.length))
            }

            let logicalLen = prefixLen + body.count
            let fragCnt = max(1, (logicalLen + maxFragPayload - 1) / maxFragPayload)
            precondition(fragCnt <= 255, "tile payload cannot exceed 255 fragments")
            if thinRate != nil && q >= qualFresh && isThinBackground(idx) {
                thinBytes += logicalLen + fragCnt * Self.thinLinkRecordOverheadBytes
                thinTiles += 1
            }
            var firstDgram = Int32(-1)
            var lastDgram = Int32(-1)
            var offset = 0
            var recordBytes = 0
            for frag in 0..<fragCnt {
                let fragLen = min(maxFragPayload, logicalLen - offset)
                let dgramIdx = packer.append(
                    opcode: opcode, tileIdx: UInt16(idx), fragIdx: UInt8(frag), fragCnt: UInt8(fragCnt),
                    prefix: UnsafeRawBufferPointer(start: cachePrefix.baseAddress, count: prefixLen),
                    body: body, logicalOffset: offset, length: fragLen, budget: budget)
                if firstDgram < 0 { firstDgram = dgramIdx }
                lastDgram = dgramIdx
                offset += fragLen
                recordBytes += DatagramPacker.recordSize(payloadLength: fragLen)
            }
            // (Wave 11.5: what a routed change to an idle region really cost, `idleRegionLosslessBytes`)
            if tickRoutesRegionChange { routedRecordBytes[idx] = Int32(recordBytes) }

            batches[slot].tiles.append(BatchTile(tileIdx: UInt16(idx), hash: hash,
                                                 firstDgram: firstDgram, lastDgram: lastDgram,
                                                 cacheKind: cacheKind, cacheSlot: cacheSlot,
                                                 remaining: 0))
            // INV-9: one in-flight slot per tile — overwrites any prior send;
            // ACKs for the overwritten send are ignored by the seq guard.
            ledger.markInflight(idx, hash: hash, seq: frameSeq)
            traceTile(idx, "host send seq=\(frameSeq) hash=\(String(hash, radix: 16)) op=\(opcode)")
            qualified += 1
            stats.tilesSent += 1
        }
        if thinRate != nil { settleThinBudget(bytes: thinBytes, tiles: thinTiles) }
        if tickRoutesRegionChange { routedRegionSeq = qualified > 0 ? frameSeq : 0 }

        // Video (§4.6): formation, region service
        // (extract/diff/submit) and dissolve. Runs regardless of
        // `qualified` — a tick that is *pure* video churn has no records at
        // all, only encoder frames on the video stream.
        if videoNegotiated {
            videoPhase(frame: frame, bytesPerRow: bytesPerRow, dirtyRects: dirtyRects,
                       demandCount: freshDemand, nowUS: nowUS, retainedFrameDrain: retainedFrameDrain)
        } else {
            // A lossless-only peer keeps the same observations: scroll
            // detection keys on fresh damage (`maybeEmitScroll`).
            noteObservedHashes()
        }

        stats.lastTickQualifiedTiles = qualified + governorDeferred + capDeferred + thinDeferred
        guard qualified > 0 else { return } // INV-10: idle = zero bytes

        let dgramCnt = packer.finish(frameSeq: frameSeq, captureTimestampUS: captureTimestampUS)
        precondition(dgramCnt >= 1 && dgramCnt <= maxBatchDatagrams)

        for i in 0..<batches[slot].tiles.count {
            batches[slot].tiles[i].remaining =
                batches[slot].tiles[i].lastDgram - batches[slot].tiles[i].firstDgram + 1
        }

        var batchBytes = 0
        outgoingDatagrams.removeAll(keepingCapacity: true)
        for i in 0..<dgramCnt {
            let datagram = packer.datagram(i)
            let size = datagram.count
            outgoingDatagrams.append(Data(datagram))
            stats.datagramsSent += 1
            if i == 0 { noteUpdateSent(nowUS: lastEncodeNowUS, path: .lossless) }
            stats.bytesOut += size
            stats.tileBytesOut += size
            batchBytes += size
        }
        let queuedAhead = transport.queuedDatagramBytes
        let nothingInFlight = openBatchCount == 0 && queuedAhead == 0
        let firstDatagramIndex = datagramsHanded
        datagramsHanded &+= UInt64(outgoingDatagrams.count)
        transport.sendDatagrams(outgoingDatagrams) // one handoff per batch
        outgoingDatagrams.removeAll(keepingCapacity: true)

        governor.settle(batchBytes: batchBytes, tilesSent: qualified)

        batches[slot].active = true
        batches[slot].frameSeq = frameSeq
        batches[slot].sendTimeUS = sendStampUS(nowUS)
        // At the pace the transport runs now (`applyPace`, this tick), the
        // first burst of it leaving at once.
        let serializationRate = transport.pacesDatagrams ? transportPace : DatagramPacing.bytesPerSecond
        batches[slot].aheadUS = UInt64(queuedAhead) &* 1_000_000 / UInt64(serializationRate)
        batches[slot].ownUS = UInt64(batchBytes) &* 1_000_000 / UInt64(serializationRate)
        batches[slot].serializationUS = batches[slot].aheadUS &+ batches[slot].ownUS
        batches[slot].burstCreditUS = transport.pacesDatagrams
            ? notePacedBatch(sendUS: batches[slot].sendTimeUS, aheadUS: batches[slot].aheadUS,
                             ownUS: batches[slot].ownUS, pace: serializationRate)
            : 0
        batches[slot].paceRate = transport.pacesDatagrams ? transportPace : 0
        batches[slot].paceGeneration = pace.generation
        batches[slot].stackLostAtSend = transport.stackLostPackets ?? -1
        batches[slot].firstDatagramIndex = firstDatagramIndex
        noteStretch(firstIndex: firstDatagramIndex, sendUS: batches[slot].sendTimeUS, nothingInFlight: nothingInFlight)
        batches[slot].byteSize = batchBytes
        batches[slot].dgramCnt = dgramCnt
        batches[slot].confirmed.removeAll(keepingCapacity: true)
        batches[slot].confirmed.append(contentsOf: repeatElement(false, count: dgramCnt))
        batches[slot].confirmedCnt = 0
        batches[slot].dgramFirstTile.removeAll(keepingCapacity: true)
        batches[slot].dgramFirstTile.append(contentsOf: repeatElement(-1, count: dgramCnt))
        for t in stride(from: batches[slot].tiles.count - 1, through: 0, by: -1) {
            let tile = batches[slot].tiles[t]
            for d in Int(tile.firstDgram)...Int(tile.lastDgram) {
                batches[slot].dgramFirstTile[d] = Int32(t) // descending: ends at the lowest
            }
        }
        stats.batchesSent += 1
        firstBatchSent = true
        nextFrameSeq &+= 1
        if nextFrameSeq == 0 { nextFrameSeq = 1 }
    }

    // The tile-path send governor (SendGovernor, §4.9); constants public
    // for tests and telemetry.
    var governor = SendGovernor()

    /// Tests only: start the send governor as if the link were already
    /// known fast (fast-link start: 8.4 MB/s, full 16 MB burst) — for tests of
    /// scroll/encoder logic that assume one tick ships a whole frame.
    public func assumeFastLinkForTests() {
        governor = SendGovernor(fastLinkStart: true)
    }
    /// The tile path's send-rate policy (the host app's Bandwidth setting).
    /// Engine queue.
    public var rateLimit: RateLimit = .auto
    /// libwebp lossless preset (0–9) overrides; nil = the measured policy
    /// below (BENCHMARKS "VP8L effort sweep"). Engine queue.
    public var vp8lEffort: Int32?
    public var keyframeEffort: Int32?
    /// Per-tile VP8L (and DELTA sub-rects): small ticks keep effort 4 —
    /// bytes matter there and CPU is noise (typing: effort 1 costs +5 %
    /// steady bytes for nothing); ticks past `vp8lBurstTiles` drop to 1,
    /// which costs 0.4–1.5 % bytes for 23–40 % less encode CPU on scroll /
    /// drag traces. 3 ≈ 4 and 5–6 buy only CPU.
    static let vp8lSmallTickEffort: Int32 = 4
    static let vp8lBurstEffort: Int32 = 1
    static let vp8lBurstTiles = 32
    /// Keyframes: time to exact ≈ encode + bytes / rate. Effort 0 encodes a
    /// 5K cold start in ~190 ms vs ~730–920 ms at 4 (+11 % bytes), winning
    /// above ~2.2 MB/s; effort 1 (~425 ms, +2.6 %) wins below that.
    static let keyframeFastEffort: Int32 = 0
    static let keyframeSlowEffort: Int32 = 1
    static let keyframeFastRateBytesPerSecond = 2_500_000

    /// This tick's tile effort.
    func tileEffort(qualifiedTiles: Int) -> Int32 {
        vp8lEffort ?? (qualifiedTiles > Self.vp8lBurstTiles ? Self.vp8lBurstEffort : Self.vp8lSmallTickEffort)
    }

    /// `tileEffort`, and with `hotTileFastCodec` the burst effort too while
    /// the sustained tile rate stays past `vp8lSustainedTilesPerSecond`: 60
    /// small ticks a second each at effort 4 cost what one burst's do at 1
    /// (Diag 4, 2026-12-06: an idle desktop's ~1,000 animating tiles a
    /// second, 15–20 a tick — VP8L at effort 4 the most of its encode).
    func tileEffortNow(qualifiedTiles: Int) -> Int32 {
        if vp8lEffort == nil, hotTileFastCodec, sustainedTileRate > Self.vp8lSustainedTilesPerSecond {
            return Self.vp8lBurstEffort
        }
        return tileEffort(qualifiedTiles: qualifiedTiles)
    }
    static let vp8lSustainedTilesPerSecond = 300.0
    static let sustainedRateWindowUS: UInt64 = 500_000

    /// Hot tiles (A/B, `RuntimeToggle.hostHotTileFastCodec`, on by default):
    /// a tile that changed `hotChanges` times within `hotWindowUS` skips VP8L
    /// — full-tile and a DELTA's sub-rect alike — and ships LZ4, LZBITMAP
    /// or their DELTAs (and REFs: `webpTryCacheCandidate`): a spinner, a
    /// progress bar or an animating ad recodes 20–60 times a second, and a
    /// ~240 µs VP8L encode a time is the bill. All lossless: nothing is
    /// re-sent later (an LZ4 tile is byte-exact; a VP8L copy would cost the
    /// bytes again for nothing). Read from the toggle when the engine is made.
    public var hotTileFastCodec = RuntimeToggle.hostHotTileFastCodec.isOn
    static let hotChanges = 4
    static let hotWindowUS: UInt64 = 500_000

    /// A change to `idx` at `nowUS`; true if the tile is hot now (its last
    /// `hotChanges` changes, this one included, within `hotWindowUS`).
    func noteTileChange(_ idx: Int, nowUS: UInt64) -> Bool {
        let base = idx * Self.hotChanges
        let slot = Int(hotChangeNext[idx])
        hotChangeUS[base + slot] = max(nowUS, 1)
        let next = (slot + 1) % Self.hotChanges
        hotChangeNext[idx] = UInt8(next)
        let oldest = hotChangeUS[base + next] // the slot written `hotChanges` changes ago
        return oldest != 0 && nowUS &- oldest <= Self.hotWindowUS
    }

    /// Whether `idx` is hot without a new change (its last changes recent).
    func tileIsHot(_ idx: Int, nowUS: UInt64) -> Bool {
        let base = idx * Self.hotChanges
        let oldest = hotChangeUS[base + Int(hotChangeNext[idx])]
        return oldest != 0 && nowUS &- oldest <= Self.hotWindowUS
    }

    /// The effort for a keyframe sent now.
    var currentKeyframeEffort: Int32 {
        keyframeEffort ?? (governor.rate(rateLimit) >= Self.keyframeFastRateBytesPerSecond
                           ? Self.keyframeFastEffort : Self.keyframeSlowEffort)
    }
    public static let governorSevereAckDelayUS = SendGovernor.severeAckDelayUS
    public static let governorBucketCap = SendGovernor.bucketCap
    public internal(set) var ackDelayUS: UInt64 = 0
    /// When ackDelayUS last took a sample (0 = never) — lets consumers tell
    /// a fresh congestion reading from a value frozen since the last batch.
    var ackDelaySampleUS: UInt64 = 0
    var lastControlNowUS: UInt64 = 0
    var pace = PaceController()
    /// The pace last handed to the transport (`applyPace`; 0 before).
    var paceApplied = 0
    /// The pace datagrams actually leave at (`applyPace`; 0 before): the
    /// loss controller's, or what the transport's stack pacer leaves them if
    /// that's lower.
    var paceModeled = 0
    /// The pace the engine models departures at (batch deadlines, path-delay
    /// samples, the pacer-backlog gate): `paceModeled`, else the transport's
    /// starting pace.
    var transportPace: Int { paceModeled > 0 ? paceModeled : DatagramPacing.bytesPerSecond }
    /// Video bytes handed to the transport per second (EWMA over ~50 ms
    /// steps): video goes through a stack pacer ahead of datagrams.
    var videoSendRate = 0
    var videoSendSampleUS: UInt64 = 0
    var videoSendSampleBytes = 0
    /// The host's model of the transport's pacer, a GCRA as InProcLink's: the
    /// theoretical arrival time of the next byte (host send-stamp clock).
    var paceTATUS: UInt64 = 0

    /// A batch of `ownUS` at `pace` was handed to the pacer at `sendUS` with
    /// `aheadUS` of bytes still waiting in it. Returns how much of its own
    /// time the instant burst covers: what the bucket held left at once. At
    /// a thin pace that is most of a batch (32 KB is 128 ms of 0.25 MB/s),
    /// and a departure model that spread it over the batch read the path
    /// that much short. (Measured with a pace at 4× the governor: on a
    /// 250 KB/s link the governor grew to 731 KB/s into a queue it couldn't
    /// see.)
    func notePacedBatch(sendUS: UInt64, aheadUS: UInt64, ownUS: UInt64, pace: Int) -> UInt64 {
        let burstUS = UInt64(DatagramPacing.burstBytes(bytesPerSecond: pace)) * 1_000_000 / UInt64(max(pace, 1))
        // Something waiting ahead: the bucket is empty, and the transport's
        // count (not the model) says when it drains.
        let tat = aheadUS > 0 ? sendUS &+ aheadUS &+ burstUS : max(paceTATUS, sendUS)
        let held = tat &- sendUS // ≤ burstUS while nothing waits
        let credit = aheadUS > 0 || held >= burstUS ? 0 : min(ownUS, burstUS - held)
        paceTATUS = tat &+ ownUS
        return credit
    }
    /// When the tile governor last deferred tiles (0: never).
    var lastGovernorDeferUS: UInt64 = 0

    // MARK: Queue evidence (§4.9)

    /// A Wi-Fi radio stays awake this long after traffic (the rig's
    /// power-save model: 50 ms); departures closer than this are one busy
    /// stretch.
    static let awakeHoldUS: UInt64 = 50_000
    /// A dozing radio wakes within this of the traffic that woke it (the
    /// live hotspot: 20–130 ms): after this much continuous sending, the
    /// path is awake whether or not an ACK came back yet. A round trip
    /// longer than this (a 700 ms path) waits no longer for proof.
    static let wakeBoundUS: UInt64 = 150_000
    /// Datagrams handed to the transport so far (`datagramHandoffUS`'s index).
    var datagramsHanded: UInt64 = 0
    /// Path samples the governor ignored as no queue evidence (telemetry).
    public var governorIdleSamplesIgnored: Int { governor.idleSamplesIgnored }
    /// Recent ACKs that confirmed something new: the highest datagram index
    /// each confirmed, and when it arrived (a ring, oldest overwritten).
    var ackLogIndex = [UInt64](repeating: 0, count: 256)
    var ackLogUS = [UInt64](repeating: 0, count: 256)
    var ackLogNext = 0

    /// Path stalls (§4.9). The viewer re-ACKs its newest batch every 100 ms
    /// for 5 s after it arrived (§3.5), over an uplink a queue on the
    /// downlink doesn't touch: while those re-ACKs are due, this long without
    /// a word from it is the path (or the viewer) stalled, not a queue. A
    /// Wi-Fi stall holds both ways and lets what it held through in one burst
    /// at its end (a 6 GHz LAN: 0.4–1.6 s at a time, 2026-12-05). Longer than
    /// a dozing radio's wake each way (`SendGovernor.idleQueueSevereUS`).
    static let inboundSilenceUS: UInt64 = 400_000
    /// An ACKed batch's re-ACKs are due this long after it was sent (the
    /// viewer keeps them up for 5 s from its arrival).
    static let reAckDueUS: UInt64 = 4_500_000
    /// When the viewer was last heard from (`handleControl`), and until when
    /// its re-ACKs are due (the newest ACKed batch's send + `reAckDueUS`).
    var lastInboundUS: UInt64 = 0
    var reAcksDueUntilUS: UInt64 = 0
    /// When the last stall ended (the first word after it; 0: none). A path
    /// sample of a datagram that left before then and was confirmed after it
    /// carries the stall, not a queue (`samplePathDelay`).
    var stallEndedUS: UInt64 = 0

    /// The silence that is a stall: `inboundSilenceUS`, or twice the path's
    /// best PING round trip on a long path (a 300 ms plane link's uplink
    /// jitter alone can hold its re-ACKs that long, and a stall there would
    /// hide a real queue's evidence).
    var stallSilenceUS: UInt64 {
        max(Self.inboundSilenceUS, pingRTTMinUS == .max ? 0 : pingRTTMinUS &* 2)
    }

    /// Something arrived from the viewer at `nowUS`: a silence of
    /// `stallSilenceUS` or more, begun while its re-ACKs were due, was a
    /// stall that ends now.
    func noteInbound(nowUS: UInt64) {
        let silenceUS = stallSilenceUS
        if lastInboundUS != 0, nowUS > lastInboundUS, nowUS - lastInboundUS >= silenceUS,
           lastInboundUS &+ silenceUS <= reAcksDueUntilUS {
            stallEndedUS = nowUS
            stats.pathStalls += 1
        }
        lastInboundUS = max(lastInboundUS, nowUS)
    }

    func noteAckArrival(maxIndex: UInt64, nowUS: UInt64) {
        ackLogIndex[ackLogNext] = maxIndex
        ackLogUS[ackLogNext] = max(nowUS, 1)
        ackLogNext = (ackLogNext + 1) % ackLogUS.count
    }

    /// Busy stretches (§4.9): one starts with a batch sent while nothing of
    /// ours is in flight (no batch open, nothing in the pacer) and nothing
    /// left in the last `awakeHoldUS`. Their first datagrams' indices and
    /// send times, oldest overwritten.
    var stretchStartIndex = [UInt64](repeating: .max, count: 64)
    var stretchStartUS = [UInt64](repeating: 0, count: 64)
    var stretchNext = 0
    var lastDepartureUS: UInt64 = 0

    /// A batch whose first datagram is `firstIndex` goes out at `sendUS`.
    func noteStretch(firstIndex: UInt64, sendUS: UInt64, nothingInFlight: Bool) {
        // The datagram before it: when it left (`nothingInFlight`: it has).
        let previousUS = firstIndex == 0 ? nil : transport.datagramHandoffUS(index: firstIndex - 1) ?? lastDepartureUS
        if nothingInFlight, previousUS.map({ sendUS > $0 &+ Self.awakeHoldUS }) ?? true {
            stretchStartIndex[stretchNext] = firstIndex
            stretchStartUS[stretchNext] = max(sendUS, 1)
            stretchNext = (stretchNext + 1) % stretchStartUS.count
        }
        lastDepartureUS = sendUS
    }

    /// Can a sample from `batch`'s datagram `d`, which left at `departUS`,
    /// show a queue we're feeding? Only once its busy stretch has proven the
    /// path awake: an ACK for one of the stretch's datagrams arrived before
    /// it left, or it left `wakeBoundUS` into the stretch (a wake is over by
    /// then). A batch sent onto an idle path finds the radio asleep, and its
    /// delay carries the 10–130 ms wake; so does every datagram behind it
    /// until the radio is awake, and with both ends in power save its ACK can
    /// wait for a second one. On a still desktop that changes once a second,
    /// every change read as a building queue and one reading cut the
    /// governor from 2.25 MB/s to its 32 KB/s floor (0.9 × a delivery rate
    /// measured across the idle gaps). The ignored part is at most one round
    /// trip or one wake per busy period, and a path carrying our datagrams
    /// stays one busy period however its departures bunch (two batches per
    /// round trip on a 700 ms path). Also its stretch (the first datagram's
    /// index; `.max` before any).
    func pathSampleEvidence(index: UInt64, departUS: UInt64) -> (stretch: UInt64, proven: Bool) {
        // Its stretch: the latest start at or before it.
        var start = UInt64.max, startUS: UInt64 = 0
        for i in 0..<stretchStartIndex.count where stretchStartIndex[i] != .max && stretchStartIndex[i] <= index
            && (start == .max || stretchStartIndex[i] > start) {
            start = stretchStartIndex[i]
            startUS = stretchStartUS[i]
        }
        guard start != .max else { return (start, true) }
        let leftUS = transport.datagramHandoffUS(index: start) ?? startUS
        if departUS >= leftUS &+ Self.wakeBoundUS { return (start, true) }
        for i in 0..<ackLogUS.count where ackLogUS[i] != 0 && ackLogUS[i] <= departUS && ackLogIndex[i] >= start {
            return (start, true)
        }
        return (start, false)
    }
    /// The stretch whose unproven sample first counted, and that sample's
    /// datagram: an ignored sample behind it in the same stretch is a queue
    /// building behind a clean head (it holds slow start; a wake delays the
    /// head itself).
    var countedStretch = UInt64.max
    var countedStretchIndex: UInt64 = 0

    /// Encode ticks are skipped while the pacer holds more than this much
    /// sending time (at the current pace) — a new batch waits ≤ ~20 ms —
    /// and never for less than one instant burst at it: a thin pace's
    /// 20 ms (5 KB at 2 Mbit/s) would hold back every tick behind a batch
    /// the pacer is still allowed to release at once.
    static let pacerBacklogLimitUS = 20_000
    static func pacerBacklogLimitBytes(pace: Int) -> Int {
        max(DatagramPacing.burstBytes(bytesPerSecond: pace), max(pace, 0) * pacerBacklogLimitUS / 1_000_000)
    }

    /// Couples the transport's pace to the tile governor (§4.9,
    /// `PaceController`): the loss controller keeps to its floor at the
    /// governor's current rate. Datagrams leave at that pace, or at what the
    /// transport's own stack pacer leaves them if that's lower
    /// (`stackPacingRate`: rust/quic meters every 1-RTT packet at ~1.25× its
    /// bandwidth estimate, video and datagrams taking turns), and the engine
    /// models their departures at that (`paceModeled`). Modeled at the loss
    /// controller's 50 MB/s instead, a batch's wait behind the stack's pacer
    /// read as path delay: on a 15 Mbit/s path's QUIC model the governor cut
    /// itself from 44 to 0.08 MB/s. The transport is handed the loss
    /// controller's pace: its own pacer, or under the stack (whose rate grows
    /// per ACK, ×2.89 a round in its startup) the stack's ceiling, never the
    /// share, which a tick-old reading would hold a cold-start paint under.
    /// Engine queue; every tick, and after every governor or loss-controller
    /// move.
    func applyPace(nowUS: UInt64) {
        guard transport.pacesDatagrams else { return }
        let governorRate = governor.rate(rateLimit)
        pace.follow(governorRate: governorRate)
        let stack = transport.stackPacingRate
        if stack != nil { noteVideoSendRate(nowUS: nowUS) }
        let set = pace.pace(governorRate: governorRate)
        let modeled = Self.datagramPace(lossPace: set, stackPacingRate: stack, videoSendRate: videoSendRate)
        // Under a stack that paces its own packets, cap the governor's rate
        // (and slow-start growth) via `shareCeiling` rather than crushing its
        // own `autoRate` estimate via `governorCeiling`: transient stack dips
        // (cold start, video pauses) otherwise pin `autoRate` low and slow
        // post-video repaints and page swaps while the stack climbs back.
        if let stack, stack > 0 {
            governor.shareCeiling = videoSendRate > 0
                ? Self.datagramPace(lossPace: .max, stackPacingRate: stack, videoSendRate: videoSendRate)
                : stack
        } else {
            governor.shareCeiling = .max
        }
        paceModeled = modeled
        stats.datagramPaceRate = modeled
        guard set != paceApplied else { return }
        paceApplied = set
        transport.setDatagramPaceRate(bytesPerSecond: set)
    }

    /// What datagrams leave at: the loss controller's pace, or, under a
    /// stack that paces its packets, the share video leaves datagrams of the
    /// stack's rate (at least a quarter; rust/quic alternates the two) if
    /// that's lower. (The transport is handed the loss controller's pace
    /// either way: under the stack it's the stack's ceiling.)
    static func datagramPace(lossPace: Int, stackPacingRate: Int?, videoSendRate: Int) -> Int {
        guard let stack = stackPacingRate, stack > 0 else { return lossPace }
        return min(lossPace, max(stack / 4, stack - max(videoSendRate, 0)))
    }

    /// While the link has room (`linkRoom`), the video encoder stamps a
    /// frame at most this far past the last (§4.6). VideoToolbox spends its
    /// average bitrate over presentation time, and capture time let a frame
    /// after a second of gate skips spend a second's bits: on a 15 Mbit/s
    /// path, 1.3–4 MB frames, each 1–3 s of the link, the gate skipping that
    /// long again; 25 frames in a 25 s typing session against ~270 (2 to 7
    /// runs in 18 matched ones, every build). Capped at 70 ms, none in 27
    /// (100 ms: 1, with a higher p95; 150–300 ms: worse again). A thin link
    /// keeps capture time: frames ≤ 5 fps at 1 Mbit/s still get their time's
    /// bits (2026-10-10, "Soft video for minutes").
    static let videoPTSGapCapUS: UInt64 = 70_000

    /// Hands the live region's encoder the cap this link calls for, on a
    /// change or a new encoder. Every tick; a comparison when nothing moved.
    func applyVideoPTSGapCap() {
        guard let encoder = regionEncoder else {
            ptsGapCapEncoder = nil
            return
        }
        // Relief first (Wave 11: relief no longer waits for a link with no room, and its 50 ms cap is
        // the tighter one), then room's 70 ms.
        let want: UInt64? = motionReliefActive ? Self.motionReliefPTSGapCapUS
            : linkRoom.hasRoom ? Self.videoPTSGapCapUS : nil
        let id = ObjectIdentifier(encoder)
        guard id != ptsGapCapEncoder || want != ptsGapCapApplied else { return }
        encoder.setPTSGapCap(want)
        if want != nil { stats.videoPTSGapCapOn += 1 }
        ptsGapCapEncoder = id
        ptsGapCapApplied = want
    }

    /// The governor's ceiling: the loss controller's rate. Under a stack that
    /// paces its own packets, the stack's rate (and what video leaves of it)
    /// bounds `SendGovernor.rate` and slow-start growth via `shareCeiling`
    /// (set in `applyPace`) without overwriting `autoRate`: a transient dip
    /// in the stack's pacing rate then caps sending while it lasts, and
    /// releases back to `autoRate` immediately once the stack climbs.
    var governorCeiling: Int {
        guard transport.pacesDatagrams else { return SendGovernor.maxAutoRate }
        return pace.rate
    }

    /// `videoSendRate` from `stats.videoBytesSent`.
    private func noteVideoSendRate(nowUS: UInt64) {
        if videoSendSampleUS == 0 || nowUS < videoSendSampleUS {
            videoSendSampleUS = nowUS
            videoSendSampleBytes = stats.videoBytesSent
            return
        }
        let elapsed = nowUS - videoSendSampleUS
        guard elapsed >= 50_000 else { return }
        let sample = Int(UInt64(max(0, stats.videoBytesSent - videoSendSampleBytes)) &* 1_000_000 / elapsed)
        // A step over 250 ms is stale history: start from the sample. Under
        // 16 KB/s with nothing sent, video has stopped.
        videoSendRate = elapsed > 250_000 ? sample : (videoSendRate * 3 + sample) / 4
        if sample == 0 && videoSendRate < 16_384 { videoSendRate = 0 }
        videoSendSampleUS = nowUS
        videoSendSampleBytes = stats.videoBytesSent
    }
    /// Extra caps bits for the outgoing HELLO (the app sets geometryFinal
    /// after applying a handshake geometry request).
    public var extraHelloCaps: UInt32 = 0
    /// Wave 8.3: the viewer's HELLO_OK said it sent EARLY_GEOMETRY (`WireCaps.earlyGeometry`).
    /// Informational, for the app's connect log.
    public private(set) var viewerSentEarlyGeometry = false
    /// HELLOs this engine sent (`start`, `reofferHelloFinal`): the app's connect log sums them.
    public private(set) var hellosSent = 0

    /// Handshake fast path: the viewer requested a geometry the host already
    /// satisfies (e.g. native when already native). Re-send HELLO with
    /// geometryFinal on the SAME connection so the viewer proceeds without a
    /// reconnect. Valid only while still in the handshake.
    public func reofferHelloFinal(nowUS: UInt64) {
        guard state == .helloSent else { return }
        extraHelloCaps |= WireCaps.geometryFinal
        // The SRTT seed is THIS exchange's round trip. Left at start()'s
        // stamp, the seed would span the whole negotiation (the app's display
        // switch takes seconds): SRTT, and 3 × SRTT batch timeouts, would run
        // seconds long until PINGs decayed it (~20 s at α = 1/8, 1 Hz).
        helloSentUS = sendStampUS(nowUS)
        hellosSent += 1
        sendControl(.hello(ver: WireVersion.current,
                           width: UInt16(grid.width), height: UInt16(grid.height),
                           tileSize: UInt8(TileGrid.tileSize),
                           pixfmt: PixelFormat.bgra8sRGB,
                           caps: extraHelloCaps | videoCaps | deliveryReportsCaps | WireCaps.smoothnessPreference
                               | arrivalReportsCaps))
    }
    private var deliveryReportsCaps: UInt32 { requestDeliveryReports ? WireCaps.deliveryReports : 0 }

    /// Video caps for HELLO: one bit per codec the encoder factory may be
    /// asked for (none without a factory — `GLASSACT_TILE_ONLY`, agents),
    /// and `videoAV1GlassAct` beside `videoAV1` when the AV1 is Glass Act's.
    private var videoCaps: UInt32 {
        videoEncoderFactory == nil ? 0
            : videoCodecPreference.reduce(0) { $0 | WireCaps.viewerBits(forVideoCodec: $1, glassActAV1: videoAV1FromGlassAct) }
                | (videoAV1FromGlassAct ? WireCaps.videoReducedFrames : 0)
                | (hevc444Offered ? WireCaps.videoHEVC444 : 0)
    }
    /// HELLO offers `WireCaps.videoHEVC444`: the toggle, and HEVC among the codecs (the rig's mock
    /// HEVC stand-in included).
    var hevc444Offered: Bool {
        videoHEVC444 && videoEncoderFactory != nil
            && videoCodecPreference.contains { WireCaps.bit(forVideoCodec: $0) == WireCaps.videoHEVC }
    }
    /// 4:4:4 regions are in play: this Host offered them, the Viewer's HELLO_OK offers them, and
    /// HEVC (or the rig's stand-in for it) was negotiated.
    static func negotiatesHEVC444(hostOffers: Bool, viewerCaps: UInt32, negotiatedCodecs: [UInt8]) -> Bool {
        hostOffers && viewerCaps & WireCaps.videoHEVC444 != 0
            && negotiatedCodecs.contains { WireCaps.bit(forVideoCodec: $0) == WireCaps.videoHEVC }
    }
    /// Reduced frames (§4.6): the Viewer shows them and the AV1 is Glass Act's, so its regions may
    /// code video smaller than the region (`VideoRegionEncoder.setReducedFrames`).
    public private(set) var reducedFramesNegotiated = false
    /// Cursor as metadata: the viewer composites the pointer from control messages; while
    /// negotiated the host should capture with showsCursor = false.
    public private(set) var cursorNegotiated = false

    /// Cursor as metadata: publish pointer state (encodeQueue-confined, like everything).
    /// No-ops until negotiated; the app polls position and calls on change.
    public func publishCursor(x: Int, y: Int, visible: Bool) {
        guard state == .running, cursorNegotiated else { return }
        sendControl(.cursorPos(x: UInt16(clamping: x), y: UInt16(clamping: y), visible: visible))
    }

    public func publishCursorImage(width: Int, height: Int, hotspotX: Int, hotspotY: Int,
                                   scale: Int, bgra: [UInt8]) {
        guard state == .running, cursorNegotiated,
              width >= 1, height >= 1,
              width <= ControlMessage.maxCursorDimension,
              height <= ControlMessage.maxCursorDimension,
              scale >= 1, scale <= ControlMessage.maxCursorScale,
              bgra.count == width * height * 4,
              bgra.count <= ControlMessage.maxCursorImageBytes else { return }
        sendControl(.cursorImage(width: UInt16(width), height: UInt16(height),
                                 hotspotX: UInt16(clamping: hotspotX),
                                 hotspotY: UInt16(clamping: hotspotY),
                                 scale: UInt8(scale), bgra: bgra))
    }
    /// Formation: this many tiles churning in one tick form the region; a
    /// frame touching fewer counts as quiet (typing returns to tiles).
    static let pinnedFormMinTiles = 32
    /// Re-sharpen once the region has been quiet this long…
    public static let refreshQuietUS: UInt64 = 1_000_000
    /// …at most this often (a keyframe costs a second or two of a thin link)…
    public static let refreshMinIntervalUS: UInt64 = 5_000_000
    /// SYNC_REQUEST answers: at most one sync frame this often. A sync
    /// frame is the most expensive frame there is, and the request comes
    /// from the peer: a viewer asking every frame must not turn the region
    /// into all-keyframe video. Requests inside the window aren't dropped —
    /// they coalesce into one sync when it ends.
    public static let syncRequestMinIntervalUS: UInt64 = 500_000
    /// A region tile still this long goes back to its exact canvas copy.
    public static let defaultHandoffStillUS: UInt64 = 1_000_000
    /// …when large changes since the last keyframe covered ≥ 1/this of the
    /// region, or the cap grew this many times over since it.
    static let refreshDamageDivisor = 10
    static let refreshCapGrowth = 2
    /// An update under 1/this of the region's area is "small" (a caret, a
    /// spinner, one animating panel) and doesn't hold off the re-sharpen.
    static let refreshSmallUpdateDivisor = 4
    /// Owed tiles (repaint, carry) admitted per tick: at most this much of
    /// the send rate's time — they trickle; fresh changes get the bucket.
    static let owedBurstUS = 50_000

    // MARK: - Candidate selection

    private func collectCandidates(dirtyRects: [DirtyRect]?) {
        worklist.removeAll(keepingCapacity: true)
        tickRoutesRegionChange = false
        candidateEpoch &+= 1
        if candidateEpoch == 0 {
            candidateEpoch = 1
            for i in 0..<candidateMark.count { candidateMark[i] = 0 }
        }
        // First frame after connect scans all tiles (cold start; ackedHash == 0
        // guarantees send). Dirty rects are hints and only trusted after that.
        // Skipped ticks' damage is this tick's damage too (missedDirty).
        let scanAll = missedScanAll
        missedScanAll = false
        tickMissedDamage = scanAll || !missedDirtyTiles.isEmpty
        tickFullScan = false
        guard let rects = dirtyRects, firstBatchSent, !scanAll else {
            tickFullScan = true
            clearMissedDirty()
            for i in 0..<grid.count where !videoHolds(i) {
                candidateMark[i] = candidateEpoch
                worklist.append(Int32(i))
            }
            worklistFresh = worklist.count
            drainPendingRepaint()
            return
        }
        // A damage rect covering the whole screen (ScreenCaptureKit reports one for a full-screen
        // change, a keystroke among it) is a full scan too: the thin-link settle budget then keeps
        // its unchanged background tiles background (`demoteUnchangedThinBackground`).
        tickFullScan = rects.contains { r in
            Int(r.x) <= 0 && Int(r.y) <= 0 && Int(r.x) + Int(r.width) >= grid.width && Int(r.y) + Int(r.height) >= grid.height
        }
        let ts = TileGrid.tileSize
        // (Wave 10B, `idleRegionLossless`: a small change to an idle region goes by records)
        let routed = idleRegionLossless && !tickMissedDamage ? idleRegionChangeTiles(rects) : 0
        let route = routed > 0
        for r in rects {
            guard r.width > 0 && r.height > 0 else { continue }
            let c0 = max(0, r.x) / ts
            let c1 = min(grid.width - 1, r.x + r.width - 1) / ts
            let r0 = max(0, r.y) / ts
            let r1 = min(grid.height - 1, r.y + r.height - 1) / ts
            guard c0 <= c1 && r0 <= r1 && c0 < grid.cols && r0 < grid.rows else { continue }
            for row in r0...r1 {
                for col in c0...c1 {
                    let idx = row * grid.cols + col
                    if candidateMark[idx] != candidateEpoch
                        && (!videoHolds(idx) || route && scrollUnconfirmed[idx] == 0) {
                        candidateMark[idx] = candidateEpoch
                        worklist.append(Int32(idx))
                    }
                }
            }
        }
        if route {
            tickRoutesRegionChange = true
            stats.idleRegionLosslessTicks += 1
            // (the 200 ms motion check starts from the tiles the records carried, once the region's
            // diff confirms them: `serviceRegion`, not this damage's box)
        }
        for t in missedDirtyTiles {
            let idx = Int(t)
            missedDirty[idx] = false
            if candidateMark[idx] != candidateEpoch && !videoHolds(idx) {
                candidateMark[idx] = candidateEpoch
                worklist.append(t)
            }
        }
        missedDirtyTiles.removeAll(keepingCapacity: true)
        worklistFresh = worklist.count
        drainPendingRepaint()
    }

    /// A tick is returning before `collectCandidates`: keep its damage for
    /// the next tick that runs (see `missedDirty`). No rects (or not yet
    /// trusted) → that tick scans everything.
    private func noteSkippedRects(_ dirtyRects: [DirtyRect]?) {
        guard !missedScanAll else { return }
        guard let rects = dirtyRects, firstBatchSent else {
            missedScanAll = true
            clearMissedDirty()
            return
        }
        let ts = TileGrid.tileSize
        for r in rects {
            guard r.width > 0 && r.height > 0 else { continue }
            let c0 = max(0, r.x) / ts
            let c1 = min(grid.width - 1, r.x + r.width - 1) / ts
            let r0 = max(0, r.y) / ts
            let r1 = min(grid.height - 1, r.y + r.height - 1) / ts
            guard c0 <= c1 && r0 <= r1 && c0 < grid.cols && r0 < grid.rows else { continue }
            for row in r0...r1 {
                for col in c0...c1 {
                    let idx = row * grid.cols + col
                    if !missedDirty[idx] {
                        missedDirty[idx] = true
                        missedDirtyTiles.append(Int32(idx))
                    }
                }
            }
        }
    }

    private func clearMissedDirty() {
        for t in missedDirtyTiles { missedDirty[Int(t)] = false }
        missedDirtyTiles.removeAll(keepingCapacity: true)
    }

    /// Tiles owed a send that dirty rects will not volunteer (TileLedger's
    /// repaint + carry queues) join this tick's candidates; the repaint
    /// count is this tick's settle work.
    private func drainPendingRepaint() {
        tickSettleVolunteers = ledger.drainOwed { i in
            if candidateMark[i] != candidateEpoch && !videoHolds(i) {
                candidateMark[i] = candidateEpoch
                worklist.append(Int32(i))
            }
        }
    }

    /// A small change to an idle region (Wave 10B, `idleRegionLossless`; byte-bounded, Wave 11): the
    /// live region's START went, no frame went to its encoder for `idleRegionLosslessUS` and none
    /// is still in it (so no claim can land after this tick's records, newer than them), no sync
    /// frame is owed or asked for, and `rects` touch at least one and at most
    /// `idleRegionLosslessMaxTiles` of its tiles, whose records fit the byte budget
    /// (`idleRegionRecordsFit`); 32 or more (`pinnedFormMinTiles`), only if no change that large
    /// went by records within `idleRegionLosslessUS` (`lastLargeIdleRouteUS`). Its tiles then go as
    /// this tick's records over the overlay, newer than any claim. Returns how many (0: a frame).
    func idleRegionChangeTiles(_ rects: [DirtyRect]) -> Int {
        guard regionActive, regionStartSent, handoffActive, firstBatchSent, regionFramesPending == 0,
              !generationSkipSyncOwed, !syncRequestPending,
              Self.elapsedUS(lastEncodeNowUS, since: lastRegionSubmitUS) >= Self.idleRegionLosslessUS
        else { return 0 }
        let ts = TileGrid.tileSize
        let (bc0, br0, bc1, br1) = regionTileBox
        var count = 0
        candidateEpoch &+= 1  // (a scratch pass over `candidateMark`; the caller's epoch is this one)
        if candidateEpoch == 0 {
            candidateEpoch = 1
            for i in 0..<candidateMark.count { candidateMark[i] = 0 }
        }
        defer {
            candidateEpoch &+= 1
            if candidateEpoch == 0 {
                candidateEpoch = 1
                for i in 0..<candidateMark.count { candidateMark[i] = 0 }
            }
        }
        for r in rects {
            guard r.width > 0 && r.height > 0 else { continue }
            let c0 = max(max(0, r.x) / ts, bc0)
            let c1 = min(min(grid.width - 1, r.x + r.width - 1) / ts, bc1)
            let r0 = max(max(0, r.y) / ts, br0)
            let r1 = min(min(grid.height - 1, r.y + r.height - 1) / ts, br1)
            guard c0 <= c1 && r0 <= r1 else { continue }
            if (c1 - c0 + 1) * (r1 - r0 + 1) > Self.idleRegionLosslessMaxTiles { return 0 }
            for row in r0...r1 {
                for col in c0...c1 {
                    let idx = row * grid.cols + col
                    if candidateMark[idx] != candidateEpoch {
                        candidateMark[idx] = candidateEpoch
                        count += 1
                        if count > Self.idleRegionLosslessMaxTiles { return 0 }
                    }
                }
            }
        }
        guard count > 0 else { return 0 }
        if count >= Self.pinnedFormMinTiles && lastLargeIdleRouteUS != 0
            && Self.elapsedUS(lastEncodeNowUS, since: lastLargeIdleRouteUS) < Self.idleRegionLosslessUS {
            stats.idleRegionMotionOnVideo += 1
            return 0
        }
        guard idleRegionRecordsFit(tiles: count) else {
            stats.idleRegionOverBudget += 1
            return 0
        }
        return count
    }

    /// The byte bound on a change to an idle region (Wave 11, `idleRegionLossless`): its records,
    /// at `idleRegionTileCharge` each, leave within `idleRegionLosslessBudgetUS` at the governor's
    /// rate (the link's as the governor follows it, or the user's cap). A thin link or costly
    /// tiles: the frame.
    func idleRegionRecordsFit(tiles: Int) -> Bool {
        let rate = governor.rate(rateLimit)
        let budget = rate * Int(Self.idleRegionLosslessBudgetUS) / 1_000_000
        return tiles * idleRegionTileCharge(rate: rate) <= budget
    }

    /// What `idleRegionRecordsFit` charges a tile at the governor's `rate`: the governor's per-tile
    /// estimate (`admissionEstimate`: what the tile path's records have been costing, RAW-sized
    /// until it learns; the charge they'll be admitted at), and on a constrained link (under
    /// `idleRegionConstrainedRate`) at least `idleRegionThinLinkTileFloor` (Wave 11.5).
    func idleRegionTileCharge(rate: Int) -> Int {
        let estimate = governor.admissionEstimate
        return rate < Self.idleRegionConstrainedRate ? max(estimate, Self.idleRegionThinLinkTileFloor) : estimate
    }
    /// `idleRegionTileCharge` at the rate the governor runs at now (tests).
    var idleRegionTileCharge: Int { idleRegionTileCharge(rate: governor.rate(rateLimit)) }

    /// The region's video owns this tile: the lossless path keeps out of it,
    /// unless the tile is still and owed its handoff record.
    @inline(__always)
    func videoHolds(_ idx: Int) -> Bool {
        inRegion[idx] && !handoffDue[idx]
    }

    /// A tile that qualified but won't ship this tick (governor budget, batch
    /// cap) re-volunteers next tick without needing a dirty rect.
    @inline(__always)
    private func deferQualifiedTile(_ idx: Int) {
        ledger.deferTile(idx)
    }

    func sendControl(_ message: ControlMessage) {
        // An oversize message would kill the control stream: not sent.
        guard let bytes = message.encodedForSend() else { return }
        transport.sendControl(Data(bytes))
    }

    // MARK: - Test hooks

    public func ackedHash(forTile idx: Int) -> UInt64 {
        ledger[idx].ackedHash
    }

    public func inflight(forTile idx: Int) -> (hash: UInt64, seq: UInt32) {
        (ledger[idx].inflightHash, ledger[idx].inflightSeq)
    }

    /// Arena identity — INV-7 smoke check (full allocation validation is a
    /// bench/Instruments job).
    public var debugArenaBase: UInt {
        packer.arenaAddress
    }

    /// Forensics: hash of the host's ACKed-shadow pixels for a tile.
    public func debugShadowHash(forTile idx: Int) -> UInt64 {
        let (x, y, tw, th) = grid.rect(of: idx)
        return XXH64.hashRows(frame: UnsafeRawBufferPointer(shadow),
                              bytesPerRow: grid.width * 4, x: x, y: y, tw: tw, th: th)
    }
}

// MARK: - The express slot (darko-display Wave 10B)

extension HostEngine {
    /// The express batch (`expressTileSlot`, INV-4's extension): on a tick INV-4 skips because both
    /// regular slots are open while the pacer holds nothing back, the fresh tiles under this
    /// capture's own dirty rects (no missed damage, no owed tiles) — at most `expressMaxTiles` of
    /// them outside any region, every one changed from its ACKed copy with nothing in flight
    /// (INV-9: one in-flight slot each, so this send is a tile's only one), at most
    /// `expressMaxBytes` coded, their datagrams (as packed, headers and all) within the governor's
    /// tokens and at most `expressMaxQueueUS` on the link at its rate (`expressFits`: on a thin
    /// cellular link a burst would hold up what comes next, on Wi-Fi it goes) — go as one batch in
    /// the express slot, its seq strictly newer than every batch's (INV-2), absolute payloads only
    /// (no DELTA, no cache). Anything short of that and nothing goes: the tick waits as before, its
    /// damage carried (`missedDirty`). The capture's damage is carried either way; the tiles sent
    /// are in flight with this content and don't qualify again unless they change. No pace is
    /// stamped (the pace controller never reads it), its ACKs give the governor no path-delay
    /// sample and its timeout no loss event; it times out into the usual cold repaint (INV-5).
    func sendExpressBatch(frame: UnsafeRawBufferPointer, bytesPerRow: Int, rects: [DirtyRect],
                          captureTimestampUS: UInt64, nowUS: UInt64) {
        let slot = Self.expressSlot
        guard firstBatchSent, !batches[slot].active, !rects.isEmpty else { return }
        // This capture's own tiles, at most one over the cap (that many and nothing goes).
        worklist.removeAll(keepingCapacity: true)
        candidateEpoch &+= 1
        if candidateEpoch == 0 {
            candidateEpoch = 1
            for i in 0..<candidateMark.count { candidateMark[i] = 0 }
        }
        let ts = TileGrid.tileSize
        for r in rects {
            guard r.width > 0 && r.height > 0 else { continue }
            let c0 = max(0, r.x) / ts, c1 = min(grid.width - 1, r.x + r.width - 1) / ts
            let r0 = max(0, r.y) / ts, r1 = min(grid.height - 1, r.y + r.height - 1) / ts
            guard c0 <= c1 && r0 <= r1 && c0 < grid.cols && r0 < grid.rows else { continue }
            for row in r0...r1 {
                for col in c0...c1 {
                    let idx = row * grid.cols + col
                    guard candidateMark[idx] != candidateEpoch else { continue }
                    candidateMark[idx] = candidateEpoch
                    if videoHolds(idx) { continue }
                    worklist.append(Int32(idx))
                    if worklist.count > Self.expressMaxTiles { return }
                }
            }
        }
        worklistFresh = worklist.count
        guard !worklist.isEmpty else { return }
        hashCandidates(frame: frame, bytesPerRow: bytesPerRow)
        qualTiles.removeAll(keepingCapacity: true)
        qualHashes.removeAll(keepingCapacity: true)
        for i in 0..<worklist.count {
            let idx = Int(worklist[i])
            let h = hashResults[i]
            // (one in flight: a regular send decides it; it goes with the carried damage)
            guard ledger.qualifies(idx, hash: h), ledger[idx].inflightSeq == 0 else { continue }
            qualTiles.append(worklist[i])
            qualHashes.append(h)
        }
        let count = qualTiles.count
        guard count > 0 else { return }
        governor.refill(nowUS: nowUS, limit: rateLimit)
        let estimate = governor.admissionEstimate
        guard governor.tokens >= estimate * count else { return }
        for q in 0..<count {
            deltaBases[q] = 0
            webpTryFlags[q] = Self.webpTryProbe
        }
        qualTiles.withUnsafeBufferPointer { tilesBuf in
            encodeMeta.withUnsafeMutableBufferPointer { metaBuf in
                webpTryFlags.withUnsafeBufferPointer { flagsBuf in
                    deltaBases.withUnsafeBufferPointer { basesBuf in
                        PayloadEncodeJob(frame: frame, bytesPerRow: bytesPerRow, grid: grid, tiles: tilesBuf,
                                         retentionBase: retention[slot].baseAddress!, outBase: encodeOut.baseAddress!,
                                         meta: metaBuf, count: count, workers: encodeWorkers, webpTry: flagsBuf,
                                         deltaBases: basesBuf, shadow: UnsafeRawBufferPointer(shadow),
                                         canvasWidth: grid.width, vp8lEffort: tileEffort(qualifiedTiles: count))
                            .runSerially()
                    }
                }
            }
        }
        var coded = 0
        for q in 0..<count { coded += Int(encodeMeta[q].length) }
        guard coded <= Self.expressMaxBytes else { return }

        let frameSeq = nextFrameSeq
        let maxFragPayload = budget - DatagramHeader.byteSize - 8
        packer.reset()
        batches[slot].tiles.removeAll(keepingCapacity: true)
        for q in 0..<count {
            let idx = Int(qualTiles[q])
            let meta = encodeMeta[q]
            let body = UnsafeRawBufferPointer(
                start: meta.opcode == Opcode.raw
                    ? retention[slot].baseAddress!.advanced(by: q * Self.tileBytes)
                    : encodeOut.baseAddress!.advanced(by: q * Self.tileBytes),
                count: Int(meta.length))
            let fragCnt = max(1, (body.count + maxFragPayload - 1) / maxFragPayload)
            var firstDgram = Int32(-1), lastDgram = Int32(-1), offset = 0
            for frag in 0..<fragCnt {
                let fragLen = min(maxFragPayload, body.count - offset)
                let d = packer.append(opcode: meta.opcode, tileIdx: UInt16(idx), fragIdx: UInt8(frag), fragCnt: UInt8(fragCnt),
                                      prefix: UnsafeRawBufferPointer(start: nil, count: 0),
                                      body: body, logicalOffset: offset, length: fragLen, budget: budget)
                if firstDgram < 0 { firstDgram = d }
                lastDgram = d
                offset += fragLen
            }
            batches[slot].tiles.append(BatchTile(tileIdx: UInt16(idx), hash: qualHashes[q],
                                                 firstDgram: firstDgram, lastDgram: lastDgram, remaining: 0))
        }
        let dgramCnt = packer.finish(frameSeq: frameSeq, captureTimestampUS: captureTimestampUS)
        // What actually goes, headers and all: within the governor's tokens, and a short wait on
        // the link at the tile path's rate (`expressFits`), or nothing goes (nothing marked yet).
        var packedBytes = 0
        for i in 0..<dgramCnt { packedBytes += packer.datagram(i).count }
        guard Self.expressFits(packedBytes: packedBytes, tokens: governor.tokens, rate: governor.rate(rateLimit)) else {
            batches[slot].tiles.removeAll(keepingCapacity: true)
            stats.expressRefusedQueue += 1
            return
        }
        for q in 0..<count {
            let idx = Int(qualTiles[q])
            ledger.markInflight(idx, hash: qualHashes[q], seq: frameSeq)
            traceTile(idx, "host send express seq=\(frameSeq) hash=\(String(qualHashes[q], radix: 16)) op=\(encodeMeta[q].opcode)")
            stats.tilesSent += 1
        }
        for i in 0..<batches[slot].tiles.count {
            batches[slot].tiles[i].remaining = batches[slot].tiles[i].lastDgram - batches[slot].tiles[i].firstDgram + 1
        }
        var batchBytes = 0
        outgoingDatagrams.removeAll(keepingCapacity: true)
        for i in 0..<dgramCnt {
            let datagram = packer.datagram(i)
            outgoingDatagrams.append(Data(datagram))
            stats.datagramsSent += 1
            if i == 0 { noteUpdateSent(nowUS: lastEncodeNowUS, path: .lossless) }
            stats.bytesOut += datagram.count
            stats.tileBytesOut += datagram.count
            batchBytes += datagram.count
        }
        let queuedAhead = transport.queuedDatagramBytes
        let firstDatagramIndex = datagramsHanded
        datagramsHanded &+= UInt64(outgoingDatagrams.count)
        transport.sendDatagrams(outgoingDatagrams)
        outgoingDatagrams.removeAll(keepingCapacity: true)
        governor.settle(batchBytes: batchBytes, tilesSent: count)

        let serializationRate = transport.pacesDatagrams ? transportPace : DatagramPacing.bytesPerSecond
        batches[slot].active = true
        batches[slot].frameSeq = frameSeq
        batches[slot].sendTimeUS = sendStampUS(nowUS)
        batches[slot].aheadUS = UInt64(queuedAhead) &* 1_000_000 / UInt64(serializationRate)
        batches[slot].ownUS = UInt64(batchBytes) &* 1_000_000 / UInt64(serializationRate)
        batches[slot].serializationUS = batches[slot].aheadUS &+ batches[slot].ownUS
        batches[slot].burstCreditUS = 0
        batches[slot].paceRate = 0  // (never read by the pace controller)
        batches[slot].paceGeneration = pace.generation
        batches[slot].stackLostAtSend = transport.stackLostPackets ?? -1
        batches[slot].firstDatagramIndex = firstDatagramIndex
        noteStretch(firstIndex: firstDatagramIndex, sendUS: batches[slot].sendTimeUS, nothingInFlight: false)
        batches[slot].byteSize = batchBytes
        batches[slot].dgramCnt = dgramCnt
        batches[slot].confirmed.removeAll(keepingCapacity: true)
        batches[slot].confirmed.append(contentsOf: repeatElement(false, count: dgramCnt))
        batches[slot].confirmedCnt = 0
        batches[slot].dgramFirstTile.removeAll(keepingCapacity: true)
        batches[slot].dgramFirstTile.append(contentsOf: repeatElement(-1, count: dgramCnt))
        for t in stride(from: batches[slot].tiles.count - 1, through: 0, by: -1) {
            let tile = batches[slot].tiles[t]
            for d in Int(tile.firstDgram)...Int(tile.lastDgram) { batches[slot].dgramFirstTile[d] = Int32(t) }
        }
        stats.expressBatches += 1
        stats.expressTiles += count
        nextFrameSeq &+= 1
        if nextFrameSeq == 0 { nextFrameSeq = 1 }
    }
}
