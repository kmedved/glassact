import Foundation
import Testing
import GlassActSession

/// The opt-in input → changed pixel probe (`InputProbe`), driven on a fake clock: what it parses, what it sends,
/// what it measures, and its summary.
@Suite struct InputProbeTests {
    /// A fake clock and `after` scheduler; `advance` runs what comes due, in order.
    final class Rig {
        var now: UInt64 = 1_000_000
        var timers: [(at: UInt64, work: () -> Void)] = []
        var sent: [(kind: UInt8, x: Int, y: Int)] = []
        var lines: [(String, String)] = []
        lazy var probe = InputProbe(
            point: InputProbe.Point(nx: 0.5, ny: 0.25),
            steps: [InputProbe.Step(count: 2, idleUS: 250_000), InputProbe.Step(count: 1, idleUS: 2_000_000)],
            clock: { [unowned self] in self.now },
            after: { [unowned self] delay, work in self.timers.append((self.now + delay, work)) },
            send: { [unowned self] kind, x, y, _, _ in self.sent.append((kind, x, y)) },
            log: { [unowned self] kind, fields in self.lines.append((kind, fields)) })

        func advance(by us: UInt64) {
            let end = now + us
            while let i = timers.indices.filter({ timers[$0].at <= end }).min(by: { timers[$0].at < timers[$1].at }) {
                let t = timers.remove(at: i)
                now = max(now, t.at)
                t.work()
            }
            now = end
        }

        func present(_ pixel: UInt32) { probe.presented(pixelValue: pixel, width: 1000, height: 800) }
    }

    @Test func itReadsTheArgumentOrTheEnvironment() {
        #expect(InputProbe.configured(arguments: ["Viewer", "--input-probe", "0.5,0.25"], environment: [:])
                    == InputProbe.Point(nx: 0.5, ny: 0.25))
        #expect(InputProbe.configured(arguments: ["Viewer"], environment: ["GLASSACT_INPUT_PROBE": " 1 , 0 "])
                    == InputProbe.Point(nx: 1, ny: 0))
        #expect(InputProbe.configured(arguments: ["Viewer"], environment: [:]) == nil, "off by default")
        #expect(InputProbe.parse("1.5,0.2") == nil && InputProbe.parse("0.5") == nil && InputProbe.parse("a,b") == nil)
    }

    @Test func itClicksAndTimesTheFirstChangedPresent() {
        let rig = Rig()
        rig.present(0x00FF_0000)
        #expect(rig.lines.first?.0 == "input_probe" && rig.probe.pixel! == (500, 200))
        rig.advance(by: 2_999_000)
        #expect(rig.sent.isEmpty, "3 s after the first present")
        rig.advance(by: 1_000)
        #expect(rig.sent.map { $0.kind } == [1, 2, 3], "a move, then a click, at the point")
        #expect(rig.sent.allSatisfy { $0.x == 500 && $0.y == 200 })
        rig.advance(by: 16_000)
        rig.present(0x00FF_0000 + 10) // a small change: under the threshold
        rig.advance(by: 16_000)
        rig.present(0x0000_FF00)      // the click's answer, 32 ms after it
        #expect(rig.probe.results.last?.latencyUS == 32_000)

        // 250 ms idle, the second click; it never answers: a timeout after 2 s, counted as a stall.
        rig.advance(by: 250_000)
        #expect(rig.sent.count == 6)
        rig.advance(by: 2_000_000)
        #expect(rig.probe.results.last?.latencyUS == nil)

        // The next step: 2 s idle, then the last click, answered at 120 ms; the run ends.
        rig.advance(by: 2_000_000)
        #expect(rig.sent.count == 9)
        rig.advance(by: 120_000)
        rig.present(0x00FF_00FF)
        #expect(rig.probe.isFinished)
        #expect(rig.probe.results.map { $0.latencyUS } == [32_000, nil, 120_000])
        #expect(rig.lines.last?.0 == "input_probe_summary")
        #expect(rig.lines.last?.1 == "n=2 p50=120.0 p95=120.0 max=120.0 stalls_250ms=1 timeouts=1")
        #expect(rig.lines.contains { $0.1.contains("seq=1 idle_ms=250 latency_ms=32.0") })
    }

    /// A timeout's line says what the point showed: its newest presented pixel and the pre-click
    /// baseline, as hex (a change under the threshold, or none, reads at a glance).
    @Test func aTimeoutLogsThePixelAndItsBaseline() {
        let rig = Rig()
        rig.present(0x00FF_0000)
        rig.advance(by: 3_000_000)
        #expect(rig.sent.count == 3, "setup: the first click")
        rig.present(0x00FF_0000 + 10) // under the threshold: no answer
        rig.advance(by: 2_000_000)
        #expect(rig.probe.results.last?.latencyUS == nil)
        #expect(rig.lines.last?.0 == "input_probe")
        #expect(rig.lines.last?.1 == "seq=1 idle_ms=250 timeout=1 pixel=0x00FF000A baseline=0x00FF0000")

        // A session that ends with a click unanswered logs it the same way.
        rig.advance(by: 250_000)
        #expect(rig.sent.count == 6, "setup: the second click")
        rig.probe.stop()
        #expect(rig.lines.contains { $0.1 == "seq=2 idle_ms=250 timeout=1 pixel=0x00FF000A baseline=0x00FF000A" })
        #expect(InputProbe.hex(0x10) == "0x00000010" && InputProbe.hex(0xFF20_50A0) == "0xFF2050A0")
    }

    @Test func theSummaryCountsSlowAnswersAsStalls() {
        let r = [UInt64(30_000), 40_000, 260_000, 50_000].enumerated().map {
            InputProbe.Result(seq: $0.offset + 1, idleUS: 250_000, latencyUS: $0.element)
        }
        #expect(InputProbe.summary(r) == "n=4 p50=50.0 p95=260.0 max=260.0 stalls_250ms=1 timeouts=0")
        #expect(InputProbe.delta(0x0010_2030, 0x0012_1E30) == 4)
    }
}
