public import Foundation

/// Opt-in diagnostic (darko-display Wave 6): the Viewer-originated input → changed pixel latency, on the Viewer's
/// own monotonic clock — no cross-machine clock, no screen recording or event-posting permission on either Mac.
/// Off unless the Viewer is launched with `--input-probe <nx,ny>` or `GLASSACT_INPUT_PROBE=<nx,ny>` (normalized
/// [0, 1] canvas coordinates); off, nothing of it exists.
///
/// Once the session presents, it waits 3 s, then clicks at the point through the normal input path
/// (`ViewerController.sendInput`: move, button down, up) on a fixed schedule — 20 clicks 250 ms apart, 10 after
/// 0.5 s idle, 6 after 2 s, 3 after 10 s (~65 s) — the idle gaps measured from the previous click's answer. Before
/// each click it keeps the point's last presented pixel; the first present after the click whose pixel differs by
/// |dR| + |dG| + |dB| ≥ 40 is the answer. Each click logs `input_probe seq=… idle_ms=… latency_ms=…` (or
/// `timeout=1 pixel=0x… baseline=0x…` after 2 s: the point's newest presented pixel and the pre-click one, as
/// `hex` writes them), and the run ends with `input_probe_summary n=… p50=… p95=… max=… stalls_250ms=…`.
/// Point it at something a click visibly changes (a button that toggles its colour).
///
/// Main thread only.
public final class InputProbe {
    public struct Point: Equatable, Sendable {
        public var nx: Double
        public var ny: Double

        public init(nx: Double, ny: Double) {
            self.nx = nx
            self.ny = ny
        }
    }

    public struct Step: Equatable, Sendable {
        public var count: Int
        public var idleUS: UInt64

        public init(count: Int, idleUS: UInt64) {
            self.count = count
            self.idleUS = idleUS
        }
    }

    public static let schedule = [Step(count: 20, idleUS: 250_000), Step(count: 10, idleUS: 500_000),
                                  Step(count: 6, idleUS: 2_000_000), Step(count: 3, idleUS: 10_000_000)]
    public static let startDelayUS: UInt64 = 3_000_000
    public static let timeoutUS: UInt64 = 2_000_000
    public static let threshold = 40
    public static let environmentVariable = "GLASSACT_INPUT_PROBE"
    public static let argument = "--input-probe"

    /// The point from the launch arguments, else the environment; nil when neither names a valid one.
    public static func configured(arguments: [String] = CommandLine.arguments,
                                  environment: [String: String] = ProcessInfo.processInfo.environment) -> Point? {
        if let i = arguments.firstIndex(of: argument), i + 1 < arguments.count, let p = parse(arguments[i + 1]) {
            return p
        }
        return environment[environmentVariable].flatMap(parse)
    }

    /// "nx,ny", each in [0, 1].
    public static func parse(_ text: String) -> Point? {
        let parts = text.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 2, let nx = parts[0], let ny = parts[1],
              (0...1).contains(nx), (0...1).contains(ny) else { return nil }
        return Point(nx: nx, ny: ny)
    }

    /// One click's answer.
    public struct Result: Equatable, Sendable {
        public var seq: Int
        public var idleUS: UInt64
        /// Nil: no change within `timeoutUS`.
        public var latencyUS: UInt64?

        public init(seq: Int, idleUS: UInt64, latencyUS: UInt64?) {
            self.seq = seq
            self.idleUS = idleUS
            self.latencyUS = latencyUS
        }
    }

    public let point: Point
    private let steps: [Step]
    private let startDelayUS: UInt64
    private let clock: () -> UInt64
    private let after: (UInt64, @escaping () -> Void) -> Void
    private let send: (_ kind: UInt8, _ x: Int, _ y: Int, _ a: Int, _ b: Int) -> Void
    private let log: (String, String) -> Void

    private var canvas: (width: Int, height: Int)?
    private var started = false
    private var finished = false
    private var stepIndex = 0
    private var inStep = 0
    private var seq = 0
    /// The point's pixel in the newest present (BGRA, as presented).
    private var lastPixel: UInt32?
    /// The click awaiting its answer: its baseline pixel and when it went.
    private var pending: (baseline: UInt32, sentUS: UInt64, idleUS: UInt64)?
    public private(set) var results: [Result] = []

    public init(point: Point, steps: [Step] = InputProbe.schedule, startDelayUS: UInt64 = InputProbe.startDelayUS,
                clock: @escaping () -> UInt64,
                after: @escaping (UInt64, @escaping () -> Void) -> Void,
                send: @escaping (_ kind: UInt8, _ x: Int, _ y: Int, _ a: Int, _ b: Int) -> Void,
                log: @escaping (String, String) -> Void) {
        self.point = point
        self.steps = steps
        self.startDelayUS = startDelayUS
        self.clock = clock
        self.after = after
        self.send = send
        self.log = log
    }

    /// The canvas pixel it watches and clicks (nil before the first present).
    public var pixel: (x: Int, y: Int)? {
        canvas.map { (min($0.width - 1, Int(point.nx * Double($0.width))),
                      min($0.height - 1, Int(point.ny * Double($0.height)))) }
    }

    public var isFinished: Bool { finished }

    /// A present landed: `pixelValue` is the watched point's pixel in it (BGRA), on a `width`×`height` canvas.
    public func presented(pixelValue: UInt32, width: Int, height: Int) {
        guard !finished else { return }
        canvas = (width, height)
        lastPixel = pixelValue
        if !started {
            started = true
            log("input_probe", "armed nx=\(point.nx) ny=\(point.ny) x=\(pixel!.x) y=\(pixel!.y)")
            after(startDelayUS) { [weak self] in self?.click() }
            return
        }
        guard let p = pending, Self.delta(p.baseline, pixelValue) >= Self.threshold else { return }
        let now = clock()
        record(latencyUS: now > p.sentUS ? now - p.sentUS : 0)
    }

    /// The session ended: whatever's left isn't measured; the summary goes out.
    public func stop() {
        guard !finished else { return }
        if pending != nil { record(latencyUS: nil, next: false) }
        finish()
    }

    private func click() {
        guard !finished, pending == nil, let baseline = lastPixel, let (x, y) = pixel else { return }
        let idle = steps[stepIndex].idleUS
        seq += 1
        let mine = seq
        send(1, x, y, 0, 0)
        pending = (baseline, clock(), idle)
        send(2, x, y, 1, 0)
        send(3, x, y, 1, 0)
        after(Self.timeoutUS) { [weak self] in
            guard let self, self.pending != nil, self.seq == mine else { return }
            self.record(latencyUS: nil)
        }
    }

    private func record(latencyUS: UInt64?, next: Bool = true) {
        guard let p = pending else { return }
        pending = nil
        let result = Result(seq: seq, idleUS: p.idleUS, latencyUS: latencyUS)
        results.append(result)
        log("input_probe", "seq=\(result.seq) idle_ms=\(p.idleUS / 1000)"
            + (latencyUS.map { String(format: " latency_ms=%.1f", Double($0) / 1000) }
                ?? " timeout=1 pixel=\(lastPixel.map(Self.hex) ?? "none") baseline=\(Self.hex(p.baseline))"))
        guard next else { return }
        inStep += 1
        if inStep >= steps[stepIndex].count {
            inStep = 0
            stepIndex += 1
        }
        guard stepIndex < steps.count else { return finish() }
        after(steps[stepIndex].idleUS) { [weak self] in self?.click() }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        log("input_probe_summary", Self.summary(results))
    }

    /// `n=… p50=… p95=… max=… stalls_250ms=… timeouts=…` (ms; a timeout counts as a stall, not a sample).
    public static func summary(_ results: [Result]) -> String {
        let samples = results.compactMap(\.latencyUS).sorted()
        let timeouts = results.count - samples.count
        let stalls = samples.filter { $0 > 250_000 }.count + timeouts
        func ms(_ us: UInt64) -> String { String(format: "%.1f", Double(us) / 1000) }
        guard !samples.isEmpty else { return "n=0 timeouts=\(timeouts) stalls_250ms=\(stalls)" }
        let p50 = samples[samples.count / 2], p95 = samples[min(samples.count - 1, samples.count * 95 / 100)]
        return "n=\(samples.count) p50=\(ms(p50)) p95=\(ms(p95)) max=\(ms(samples.last!)) "
            + "stalls_250ms=\(stalls) timeouts=\(timeouts)"
    }

    /// A pixel as the probe holds it (BGRA bytes read little-endian: `0xAARRGGBB`), `0x` and 8 hex digits.
    public static func hex(_ pixel: UInt32) -> String { String(format: "0x%08X", pixel) }

    /// |dR| + |dG| + |dB| between two BGRA pixels.
    public static func delta(_ a: UInt32, _ b: UInt32) -> Int {
        var d = 0
        for shift in [0, 8, 16] as [UInt32] {
            d += abs(Int((a >> shift) & 0xFF) - Int((b >> shift) & 0xFF))
        }
        return d
    }
}
