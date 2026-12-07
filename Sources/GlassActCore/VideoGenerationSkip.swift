/// The skip-to-now generation restart's judgement (darko-display Wave 7.4, an A/B:
/// `HostEngine.videoGenerationSkip`, §4.6): when the reliable video stream is head-of-line
/// blocked after a stall — the oldest video the viewer hasn't got is stale, fresh captures wait
/// behind it, and the path has just resumed — the Host abandons the stream and starts the live
/// region's next generation on a new one from the newest capture, instead of draining the
/// stale frames first.
///
/// Offsets count the engine's video bytes handed to the transport (`HostEngine.videoHandedBytes`),
/// across streams. The transport says how many of them its peer hasn't acknowledged
/// (`GlassActTransport.videoUnackedBytes`) and how many it hasn't sent (`videoBacklogBytes`):
/// handed − unacked is the prefix the viewer has (its QUIC stack acknowledged it, and delivered
/// it in order before acknowledging), handed − unsent the prefix that left the Host.
///
/// - **A stall:** bytes outstanding and neither prefix moved for `stallUS`. A thin link drains
///   all the time (a frame's packets keep being acknowledged), so it never stalls by this rule.
/// - **Resumed:** the first move of either prefix after a stall; a skip may follow within
///   `resumeWindowUS` of it, never during the stall (its reset and new stream couldn't get
///   through either) and never long after (the stall's backlog has drained by then).
/// - **Due** (`due`): the oldest frame the viewer hasn't got was handed `staleUS` ago or more,
///   the region changed within `freshWaitUS` (a fresh capture waits behind it), what the
///   viewer hasn't got is at least a sync frame's bytes (else draining it costs no more than
///   the sync frame that would replace it), and the link is fast: at least `minRateBytesPerSecond`,
///   with a sync frame taking at most `maxSyncUS` of it.
/// - **Rate limit:** `cooldownUS` after a skip; a skip within `cooldownResetUS` of the last one
///   doubles it, up to `maxCooldownUS`.
///
/// Engine-queue confined; plain value type, deterministic for tests. Fixed storage: no
/// allocation per frame.
struct VideoGenerationSkip {
    static let stallUS: UInt64 = 200_000
    static let staleUS: UInt64 = 300_000
    static let resumeWindowUS: UInt64 = 1_000_000
    static let freshWaitUS: UInt64 = 100_000
    static let cooldownUS: UInt64 = 2_000_000
    static let maxCooldownUS: UInt64 = 16_000_000
    static let cooldownResetUS: UInt64 = 30_000_000
    /// 8 Mbit/s: thinner links never skip.
    static let minRateBytesPerSecond = 1_000_000
    static let maxSyncUS: UInt64 = 250_000
    /// Frames remembered (end offset, hand-off time): ~1 s at 60 fps. Older ones fall out,
    /// which only makes the oldest one left read younger (a skip less likely).
    static let logCapacity = 64

    private var logEnd = [UInt64](repeating: 0, count: VideoGenerationSkip.logCapacity)
    private var logAt = [UInt64](repeating: 0, count: VideoGenerationSkip.logCapacity)
    private var logHead = 0
    private var logCount = 0

    private var lastDelivered: UInt64 = 0
    private var lastSent: UInt64 = 0
    /// When either prefix last moved, or nothing was outstanding (0: not yet observed).
    private var progressUS: UInt64 = 0
    /// The last `observe`'s time (0: none yet).
    private(set) var observedUS: UInt64 = 0
    /// The first move after a stall (0: none since the last skip).
    private(set) var resumedUS: UInt64 = 0
    private(set) var stalls = 0
    private(set) var lastSkipUS: UInt64 = 0
    private(set) var cooldown = VideoGenerationSkip.cooldownUS
    private(set) var skips = 0

    /// A frame (or a START) was handed: the stream holds the engine's bytes up to `endOffset`.
    mutating func noteHanded(endOffset: UInt64, atUS: UInt64) {
        let i = (logHead + logCount) % Self.logCapacity
        logEnd[i] = endOffset
        logAt[i] = atUS
        if logCount == Self.logCapacity {
            logHead = (logHead + 1) % Self.logCapacity
        } else {
            logCount += 1
        }
    }

    /// Once per engine tick: `handed` (the engine's offset), and the transport's `unsent` and
    /// `unacked` bytes.
    mutating func observe(nowUS: UInt64, handed: UInt64, unsent: Int, unacked: Int) {
        let delivered = handed &- min(handed, UInt64(max(0, unacked)))
        let sent = handed &- min(handed, UInt64(max(0, unsent)))
        // Frames the viewer has got are done with.
        while logCount > 0, logEnd[logHead] <= delivered {
            logHead = (logHead + 1) % Self.logCapacity
            logCount -= 1
        }
        let moved = delivered > lastDelivered || sent > lastSent
        if moved, progressUS != 0, nowUS &- progressUS >= Self.stallUS {
            resumedUS = max(nowUS, 1)
            stalls += 1
        }
        if moved || unacked <= 0 || progressUS == 0 { progressUS = max(nowUS, 1) }
        lastDelivered = delivered
        lastSent = sent
        observedUS = nowUS
    }

    /// When the oldest frame the viewer hasn't got was handed (nil: it has them all).
    var oldestUndeliveredUS: UInt64? { logCount > 0 ? logAt[logHead] : nil }

    /// Bytes outstanding and no move for `stallUS`.
    func stalled(nowUS: UInt64) -> Bool {
        progressUS != 0 && logCount > 0 && nowUS &- progressUS >= Self.stallUS
    }

    /// The skip is due now (after this tick's `observe`). `freshWaiting`: the region changed
    /// within `freshWaitUS`. `rate`: the link's (bytes/s; 0 unknown). `syncBytes`: a sync
    /// frame's, as the session has sent them.
    func due(nowUS: UInt64, unacked: Int, freshWaiting: Bool, rate: Int, syncBytes: Int) -> Bool {
        guard resumedUS != 0, nowUS &- resumedUS <= Self.resumeWindowUS,
              lastSkipUS == 0 || nowUS &- lastSkipUS >= cooldown,
              freshWaiting, rate >= Self.minRateBytesPerSecond, syncBytes > 0,
              UInt64(syncBytes) &* 1_000_000 / UInt64(rate) <= Self.maxSyncUS,
              unacked >= syncBytes,
              let oldest = oldestUndeliveredUS, nowUS &- oldest >= Self.staleUS else { return false }
        return true
    }

    /// The engine skipped at `nowUS`: the stream it abandoned held everything up to `offset`,
    /// and none of it is waited for any more.
    mutating func noteSkip(nowUS: UInt64, offset: UInt64) {
        if lastSkipUS != 0, nowUS &- lastSkipUS < Self.cooldownResetUS {
            cooldown = min(cooldown * 2, Self.maxCooldownUS)
        } else {
            cooldown = Self.cooldownUS
        }
        lastSkipUS = max(nowUS, 1)
        skips += 1
        resumedUS = 0
        logHead = 0
        logCount = 0
        lastDelivered = offset
        lastSent = offset
        progressUS = max(nowUS, 1)
    }
}
