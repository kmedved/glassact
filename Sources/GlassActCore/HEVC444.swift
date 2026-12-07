import Foundation
import GlassActWire

/// Whether the link has proven the headroom for an HEVC 4:4:4 region (darko-display Wave 7.5,
/// `WireCaps.videoHEVC444`, §4.6, §15), read once, at the region's formation: a region never
/// switches chroma mid-stream. 4:4:4 keeps coloured text sharp under video, for more bytes a frame
/// than 4:2:0's, so it runs only where the link has carried well over what video needs:
/// - **Proven rate.** The Viewer reported at least `minBitsPerSecond` delivered over a span in the
///   last ~10 s (`LinkEstimate.deliveredBytesPerSecond`, a lower bound on the link).
/// - **No lower ceiling.** No span in the last ~60 s that queued at both ends read under it
///   (`LinkEstimate.capacityBytesPerSecond`, 0 when none queued): a link that saturated below it
///   recently has no room for it.
/// - **Clean now.** A standing queue on the path (`HostEngine.pathStandingQueueUS`) under
///   `maxQueueUS`, the video controller's own "no queue" line (`VideoRateController.queueLowUS`).
///   No reading counts as unproven.
///
/// The cold start's region forms before the first reports, so it is 4:2:0; later regions, once the
/// link has shown its rate, are 4:4:4.
public struct HEVC444Headroom: Equatable, Sendable {
    public static let minBitsPerSecond = 60_000_000
    public static let maxQueueUS: UInt64 = VideoRateController.queueLowUS

    /// Bytes/s, as `HostEngine.LinkReading`'s (0: no reading).
    public var deliveredBytesPerSecond: Int
    public var capacityBytesPerSecond: Int
    /// µs; nil: no reading.
    public var standingQueueUS: UInt64?

    public init(deliveredBytesPerSecond: Int, capacityBytesPerSecond: Int, standingQueueUS: UInt64?) {
        self.deliveredBytesPerSecond = deliveredBytesPerSecond
        self.capacityBytesPerSecond = capacityBytesPerSecond
        self.standingQueueUS = standingQueueUS
    }

    public var proven: Bool {
        deliveredBytesPerSecond * 8 >= Self.minBitsPerSecond
            && (capacityBytesPerSecond == 0 || capacityBytesPerSecond * 8 >= Self.minBitsPerSecond)
            && standingQueueUS.map { $0 < Self.maxQueueUS } == true
    }
}

/// The chroma a region's HEVC stream formed with, and why (Wave 7.5): the Host's region-start log.
public enum HEVC444Choice: Equatable, Sendable {
    /// Not in play: the Host's toggle is off (`HostEngine.videoHEVC444`), or the region isn't HEVC.
    case off
    /// The Viewer didn't offer `WireCaps.videoHEVC444` (its toggle off, or no hardware 4:4:4 decode).
    case notNegotiated
    /// 4:2:0: the link hadn't proven the headroom (what it read at the formation).
    case noHeadroom(HEVC444Headroom)
    /// 4:2:0: the encoder didn't take the 4:4:4 profile (`VideoRegionEncoder.chroma444Active`).
    case encoderRefused
    /// Main 4:4:4.
    case full

    public var isFull: Bool { self == .full }

    /// `chroma=4:4:4`, or `chroma=4:2:0 (why)`; empty for `.off`. Built off the pixel path (the
    /// app's region-start status line).
    public var logField: String {
        switch self {
        case .off: return ""
        case .full: return "chroma=4:4:4"
        case .notNegotiated: return "chroma=4:2:0 (viewer didn't offer 4:4:4)"
        case .encoderRefused: return "chroma=4:2:0 (encoder refused 4:4:4)"
        case let .noHeadroom(h):
            func mbit(_ bytes: Int) -> String { bytes == 0 ? "—" : String(format: "%.1f", Double(bytes) * 8 / 1e6) }
            let queue = h.standingQueueUS.map { String($0 / 1000) + " ms" } ?? "—"
            return "chroma=4:2:0 (headroom: rx \(mbit(h.deliveredBytesPerSecond)) cap \(mbit(h.capacityBytesPerSecond)) "
                + "Mbit/s, queue \(queue); needs \(HEVC444Headroom.minBitsPerSecond / 1_000_000) Mbit/s, "
                + "queue < \(HEVC444Headroom.maxQueueUS / 1000) ms)"
        }
    }
}
