import Testing
import GlassActShare

/// Client Resolution's mode pick (§4.10), factored out of the Host's `applyResize`, and Wave 8.3's
/// check that skips a switch the display is already in.
@Suite struct ClientResolutionFitTests {
    static func mode(_ w: Int, _ h: Int, _ s: Int = 2, usable: Bool = true) -> DisplayModeSize {
        DisplayModeSize(width: w, height: h, pixelWidth: w * s, pixelHeight: h * s, usableForDesktopGUI: usable)
    }

    /// A Mac Studio Display–like list: the largest that fits within the viewer's points.
    @Test func theLargestFittingModeWins() {
        let modes = [Self.mode(3008, 1692), Self.mode(2560, 1440), Self.mode(1920, 1080), Self.mode(1920, 1080, 1),
                     Self.mode(1600, 900), Self.mode(1280, 720)]
        #expect(ClientResolutionFit.bestFit(modes, widthPoints: 1920, heightPoints: 1200) == 2, "HiDPI at an equal size")
        #expect(ClientResolutionFit.bestFit(modes, widthPoints: 1470, heightPoints: 956) == 5)
        #expect(ClientResolutionFit.bestFit(modes, widthPoints: 1279, heightPoints: 956) == nil)
        #expect(ClientResolutionFit.bestFit(modes, widthPoints: 9999, heightPoints: 9999) == 0)
    }

    @Test func unusableModesAndTiesAreAsBefore() {
        let modes = [Self.mode(1920, 1080, usable: false), Self.mode(1680, 1050), Self.mode(1680, 1050)]
        #expect(ClientResolutionFit.bestFit(modes, widthPoints: 1920, heightPoints: 1200) == 1, "first among equals")
    }

    /// The pick is the one `applyResize` made inline: filter, then `max` by area, then pixels.
    @Test func thePickMatchesTheInlineOne() {
        var seed: UInt64 = 0x8_3
        func next(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(n))
        }
        for _ in 0..<500 {
            let modes = (0..<(1 + next(12))).map { _ in
                Self.mode(640 + 160 * next(16), 480 + 90 * next(16), 1 + next(2), usable: next(5) != 0)
            }
            let (w, h) = (800 + next(3000), 600 + next(1800))
            let inline = modes.filter { $0.width <= w && $0.height <= h && $0.usableForDesktopGUI }.max { a, b in
                let areaA = a.width * a.height, areaB = b.width * b.height
                if areaA != areaB { return areaA < areaB }
                return a.pixelWidth < b.pixelWidth
            }
            #expect(ClientResolutionFit.bestFit(modes, widthPoints: w, heightPoints: h).map { modes[$0] } == inline)
        }
    }

    /// Wave 8.3: switch only a display not in the mode (points and pixels); rebuild only a
    /// capture not at its pixels, or after a switch.
    @Test func aDisplayAlreadyInTheModeIsntSwitched() {
        let target = Self.mode(1920, 1080)
        #expect(ClientResolutionFit.plan(target: target, current: target, captureWidth: 3840, captureHeight: 2160)
                == .init(switchDisplay: false, rebuildCapture: false))
        #expect(ClientResolutionFit.plan(target: target, current: target, captureWidth: 1920, captureHeight: 1080)
                == .init(switchDisplay: false, rebuildCapture: true), "capture only: no WindowServer switch")
        #expect(ClientResolutionFit.plan(target: target, current: target, captureWidth: 0, captureHeight: 0)
                == .init(switchDisplay: false, rebuildCapture: true), "a capture yet to start")
        #expect(ClientResolutionFit.plan(target: target, current: Self.mode(3008, 1692), captureWidth: 3840,
                                         captureHeight: 2160) == .init(switchDisplay: true, rebuildCapture: true))
        #expect(ClientResolutionFit.plan(target: target, current: Self.mode(1920, 1080, 1), captureWidth: 3840,
                                         captureHeight: 2160) == .init(switchDisplay: true, rebuildCapture: true),
                "the same points at 1× aren't the mode")
        #expect(ClientResolutionFit.plan(target: target, current: nil, captureWidth: 3840, captureHeight: 2160)
                == .init(switchDisplay: true, rebuildCapture: true))
    }
}
