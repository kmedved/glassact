/// The stamps the engine hands a region's encoder (§4.6 "Stamps after an idle spell"; darko-display
/// Wave 11.5, `HostEngine.videoIdleStamps`): capture time, except that a frame which ends an idle
/// spell — at least `minGapUS` after the frame before it — is stamped `gapUS` (one 60 Hz frame) past
/// that frame's stamp, and every stamp after it runs that spell, less a frame, further behind capture
/// time (`behindUS`), so later frames keep their real spacing. VideoToolbox spends its average
/// bitrate over presentation time and reads the frame rate from it: a spell's seconds made a small
/// change a 190–355 KB frame that took 45–50 ms (p50) to code at 4K (BENCHMARKS "The HEVC encoder's
/// first frame after idle"). The caller says whether a frame may end a spell (`mayEndSpell`: the
/// engine's rule: an HEVC region's frame, not forced, none refused since the last); one that may
/// not keeps its gap. `mayEndSpell` never true: capture time, exactly.
public struct VideoIdleStamps: Sendable, Equatable {
    /// The shortest gap that is an idle spell: `HostEngine.idleRegionLosslessUS`'s, so 24 or 10 fps
    /// content keeps its spacing.
    public static let minGapUS: UInt64 = 200_000
    /// How far past the frame before it a spell's frame is stamped: one 60 Hz frame, as a restarted
    /// stream's first (`VTHEVCRegionEncoder.restartStampGapUS`).
    public static let gapUS: UInt64 = 16_667
    /// How far the stamps run behind capture time: the spells' lengths less a frame each. It only
    /// grows (a constant offset changes no gap).
    public private(set) var behindUS: UInt64 = 0
    private var lastCaptureUS: UInt64?

    public init() {}

    /// The stamp for a frame captured at `captureUS` (not before the last one's), and whether it ended
    /// an idle spell.
    public mutating func stamp(captureUS: UInt64, mayEndSpell: Bool) -> (stampUS: UInt64, endedSpell: Bool) {
        var ended = false
        if mayEndSpell, let last = lastCaptureUS, captureUS >= last, captureUS - last >= Self.minGapUS {
            behindUS += captureUS - last - Self.gapUS
            ended = true
        }
        lastCaptureUS = captureUS
        return (captureUS - min(behindUS, captureUS), ended)
    }
}
