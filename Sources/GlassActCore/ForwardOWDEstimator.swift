// darko-display Wave 7.2: the video stream's forward one-way delay queue (§4.9).

/// The queue standing on the Host → Viewer path, from the video frames' own one-way delay: the
/// Viewer reports when each frame arrived (VIDEO_ARRIVAL: the frame's `captureUS`, its own clock),
/// the Host matches it to when it handed that frame to the transport.
///
/// The two clocks are unrelated (each Mac's uptime), so a delta `arrival − handed` is meaningful
/// only against other deltas: the baseline is the smallest delta of the last minute (six 10 s
/// buckets, so a drift either way between the clocks — tens of ppm, a few ms a minute — is tracked),
/// and the queue is how far a delta stands above it. Wrapping arithmetic throughout (`&-`), signed
/// deltas: any clock offset works.
///
/// What it sees that the transport's RTT can't: the forward direction alone. A Viewer whose ACKs
/// wait on its own radio (the reverse path) inflates the RTT, not this.
///
/// `standingQueueUS` is the smallest queue of the last `standingWindowUS` (one late frame on Wi-Fi
/// is jitter, not a queue); nil once no frame was matched for `staleUS`. Plain value type,
/// allocation-free after init (fixed rings), deterministic for tests.
///
/// A capture sent twice (a re-sharpen or a SYNC_REQUEST's sync frame re-codes a still capture) is
/// ambiguous: its arrival may be either send's, and matched to the later one it would read up to
/// the gap too short — dragging the baseline down for a minute, every later frame reading that
/// much queue. Such an arrival is skipped (`ambiguous`). (The FRAME's `seq` is no better a key:
/// it is the LWW stamp, the next tile batch's, shared by consecutive frames with no batch between.)
/// A bucket older than the baseline's minute — after an idle spell with no video — is dropped, so
/// its clocks' drift since doesn't stand as queue.
public struct ForwardOWDEstimator: Sendable {
    public static let sentRing = 64
    public static let bucketUS: UInt64 = 10_000_000
    public static let bucketCount = 6
    public static let standingWindowUS: UInt64 = 150_000
    public static let staleUS: UInt64 = 1_000_000
    static let sampleRing = 32

    private var sentCapture: [UInt64]
    private var sentHanded: [UInt64]
    private var sentNext = 0
    private var bucketMin: [Int64]
    private var bucketStartUS: [UInt64]
    private var bucket = 0
    private var bucketsUsed = 0
    private var sampleAtUS: [UInt64]
    private var sampleQueueUS: [UInt64]
    private var sampleNext = 0
    /// Arrivals matched to a frame, the reports that matched none (too old, or unknown), and those
    /// skipped because their capture was sent more than once.
    public private(set) var samples = 0
    public private(set) var unmatched = 0
    public private(set) var ambiguous = 0
    /// The newest matched frame's queue, and when (host clock) it was matched.
    public private(set) var latestQueueUS: UInt64 = 0
    public private(set) var latestAtUS: UInt64 = 0

    public init() {
        sentCapture = [UInt64](repeating: 0, count: Self.sentRing)
        sentHanded = [UInt64](repeating: 0, count: Self.sentRing)
        bucketMin = [Int64](repeating: .max, count: Self.bucketCount)
        bucketStartUS = [UInt64](repeating: 0, count: Self.bucketCount)
        sampleAtUS = [UInt64](repeating: 0, count: Self.sampleRing)
        sampleQueueUS = [UInt64](repeating: 0, count: Self.sampleRing)
    }

    /// A video frame of capture `captureUS` was handed to the transport at `handedUS` (host clock).
    public mutating func noteSent(captureUS: UInt64, handedUS: UInt64) {
        guard captureUS != 0 else { return }
        sentCapture[sentNext] = captureUS
        sentHanded[sentNext] = handedUS
        sentNext = (sentNext + 1) % Self.sentRing
    }

    /// The Viewer received the frame of capture `captureUS` at `arrivalUS` (its clock); `nowUS` is
    /// the host clock now. False when no frame sent recently has that capture.
    @discardableResult
    public mutating func noteArrival(captureUS: UInt64, arrivalUS: UInt64, nowUS: UInt64) -> Bool {
        guard captureUS != 0 else {
            unmatched += 1
            return false
        }
        let (handed, sends) = handedUS(captureUS: captureUS)
        guard sends == 1, let handed else {
            if sends > 1 { ambiguous += 1 } else { unmatched += 1 }
            return false
        }
        let delta = Int64(bitPattern: arrivalUS &- handed)
        // Buckets past the baseline's minute (an idle spell): gone, with what drift they hold.
        let span = Self.bucketUS * UInt64(Self.bucketCount)
        for i in 0..<Self.bucketCount where bucketMin[i] != .max && nowUS &- bucketStartUS[i] >= span {
            bucketMin[i] = .max
        }
        // The baseline's buckets: a new one every `bucketUS`, the oldest overwritten.
        if bucketsUsed == 0 {
            bucketStartUS[0] = nowUS
            bucketsUsed = 1
        } else if bucketMin[bucket] == .max || nowUS &- bucketStartUS[bucket] >= Self.bucketUS {
            bucket = (bucket + 1) % Self.bucketCount
            bucketMin[bucket] = .max
            bucketStartUS[bucket] = nowUS
            bucketsUsed = min(bucketsUsed + 1, Self.bucketCount)
        }
        bucketMin[bucket] = min(bucketMin[bucket], delta)
        var baseline = Int64.max
        for i in 0..<Self.bucketCount where bucketMin[i] != .max { baseline = min(baseline, bucketMin[i]) }
        let queue = UInt64(max(0, delta &- baseline))
        latestQueueUS = queue
        latestAtUS = nowUS
        sampleAtUS[sampleNext] = max(nowUS, 1)
        sampleQueueUS[sampleNext] = queue
        sampleNext = (sampleNext + 1) % Self.sampleRing
        samples += 1
        return true
    }

    /// The queue standing now: the smallest of the last `standingWindowUS` (nil when no frame was
    /// matched for `staleUS`). A `nowUS` behind the newest match (an encode tick's capture time,
    /// with a report handled since) counts that match as just made. (Wave 9.1: ages were wrapping
    /// differences, so such a match read as stale and the reading as none — live, `fowd_min
    /// 0.0 ms` beside `fowd_q 116.9 ms`.)
    public func standingQueueUS(nowUS: UInt64) -> UInt64? {
        guard samples > 0, Self.age(nowUS, latestAtUS) <= Self.staleUS else { return nil }
        var standing = latestQueueUS
        for i in 0..<Self.sampleRing where sampleAtUS[i] != 0 && Self.age(nowUS, sampleAtUS[i]) <= Self.standingWindowUS {
            standing = min(standing, sampleQueueUS[i])
        }
        return standing
    }

    /// How long before `nowUS` a match at `atUS` was (both the host's clock): 0 for one after it.
    private static func age(_ nowUS: UInt64, _ atUS: UInt64) -> UInt64 { nowUS > atUS ? nowUS - atUS : 0 }

    /// How fast the queue is rising now (µs of queue per window, 0 when level or falling): the
    /// newest half-window's smallest queue over the half-window's before it. Telemetry.
    public func risingUS(nowUS: UInt64) -> UInt64 {
        let half = Self.standingWindowUS / 2
        var recent = UInt64.max, earlier = UInt64.max
        for i in 0..<Self.sampleRing where sampleAtUS[i] != 0 {
            let age = Self.age(nowUS, sampleAtUS[i])
            if age <= half {
                recent = min(recent, sampleQueueUS[i])
            } else if age <= Self.standingWindowUS {
                earlier = min(earlier, sampleQueueUS[i])
            }
        }
        guard recent != .max, earlier != .max, recent > earlier else { return 0 }
        return recent - earlier
    }

    /// When the frame of `captureUS` was handed, and how many recent sends carried that capture
    /// (more than one: ambiguous).
    private func handedUS(captureUS: UInt64) -> (UInt64?, Int) {
        var handed: UInt64?
        var sends = 0
        for i in 0..<Self.sentRing where sentCapture[i] == captureUS {
            handed = sentHanded[i]
            sends += 1
        }
        return (handed, sends)
    }
}
