import Testing
@testable import glassact_bench

/// `glassact-bench encodercold` (darko-display Wave 11.5): its command line is checked as it parses,
/// before any encoder starts.
@Suite struct EncoderColdTests {
    @Test func theDefaultsAreBothSizesFourGapsFourCases() throws {
        let plan = try EncoderColdPlan(Options([], for: encoderColdCommand))
        #expect(plan.sizes.map(\.width) == [3840, 1920] && plan.sizes.map(\.height) == [2160, 1080])
        #expect(plan.gaps == [0, 500, 2000, 10_000])
        #expect(plan.cases == [.live, .liveidr, .restart, .fresh])
        #expect(plan.reps == 16 && plan.warm == 6)
        #expect(plan.poolAge == nil && plan.ptsGapCapUS == nil && !plan.idleStamps, "the product's pool and capture-time stamps")
        #expect(plan.expectedFPS == nil && !plan.lowLatency)
    }

    @Test func flagsAreCheckedWithTheCommandLine() throws {
        let plan = try EncoderColdPlan(Options(["--sizes", "1280x720", "--gaps", "0,30000", "--cases", "liverate,fresh",
                                                "--pool-age", "3600", "--pts-gap-cap", "70", "--idle-stamps",
                                                "--expected-fps", "60", "--low-latency", "--warm", "0"],
                                               for: encoderColdCommand))
        #expect(plan.sizes.map(\.width) == [1280] && plan.sizes.map(\.height) == [720])
        #expect(plan.gaps == [0, 30_000])
        #expect(plan.cases == [.liverate, .fresh])
        #expect(plan.poolAge == 3600 && plan.ptsGapCapUS == 70_000 && plan.idleStamps)
        #expect(plan.expectedFPS == 60 && plan.lowLatency && plan.warm == 0)
        let bad: [[String]] = [["--sizes", "1281x720"], ["--sizes", "128x128"], ["--sizes", "1280"], ["--sizes", "1280x720,"],
                               ["--gaps", "-5"], ["--gaps", "0,,5"], ["--cases", "warm"], ["--pool-age", "x"],
                               ["--pool-age", "-1"], ["--pts-gap-cap", "0"], ["--reps", "0"]]
        for args in bad {
            #expect(throws: UsageError.self, "\(args)") { try Options(args, for: encoderColdCommand) }
        }
    }

    @Test func onlyTheLiveCasesKeepTheirPFrame() {
        #expect(ColdCase.allCases.filter { !$0.forced } == [.live, .liverate])
    }
}
