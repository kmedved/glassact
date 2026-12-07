/// A display mode's sizes, points and pixels, so the Client Resolution pick (§4.10) and the
/// check for a redundant switch are plain code, not CoreGraphics' mode objects.
public struct DisplayModeSize: Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var usableForDesktopGUI: Bool

    public init(width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, usableForDesktopGUI: Bool = true) {
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.usableForDesktopGUI = usableForDesktopGUI
    }
}

/// Client Resolution (GeometryMode 1): the Host switches its display to the mode that fits the
/// viewer's logical size.
public enum ClientResolutionFit {
    /// The mode to switch to: of those fitting within the viewer's points (a viewer's panel
    /// geometry, a MacBook's 1470×956 say, is rarely in a monitor's list, so the viewer shows it
    /// near 1:1, letterboxed), the largest, preferring HiDPI (more pixels) at an equal size, and
    /// the first listed among equals. Its index in `modes`; nil when none fits.
    public static func bestFit(_ modes: [DisplayModeSize], widthPoints: Int, heightPoints: Int) -> Int? {
        modes.indices.filter {
            modes[$0].width <= widthPoints && modes[$0].height <= heightPoints && modes[$0].usableForDesktopGUI
        }.max { a, b in
            let (ma, mb) = (modes[a], modes[b])
            let areaA = ma.width * ma.height, areaB = mb.width * mb.height
            if areaA != areaB { return areaA < areaB }
            return ma.pixelWidth < mb.pixelWidth
        }
    }

    public struct Plan: Equatable, Sendable {
        /// Switch the display's mode (WindowServer reconfigures every display, ~350 ms).
        public var switchDisplay: Bool
        /// Restart capture at the mode's pixels.
        public var rebuildCapture: Bool

        public init(switchDisplay: Bool, rebuildCapture: Bool) {
            self.switchDisplay = switchDisplay
            self.rebuildCapture = rebuildCapture
        }
    }

    /// Wave 8.3 (`RuntimeToggle.fastColdConnect`): what bringing display and capture to `target`
    /// takes. The display switches only when it isn't in that mode already, points and pixels
    /// both (a 1920×1080 at 1× isn't the 2× one); capture rebuilds when it isn't at the mode's
    /// pixels, or after a switch. Neither: the geometry is already the viewer's.
    public static func plan(target: DisplayModeSize, current: DisplayModeSize?,
                            captureWidth: Int, captureHeight: Int) -> Plan {
        let displayIsThere = current.map {
            $0.width == target.width && $0.height == target.height
                && $0.pixelWidth == target.pixelWidth && $0.pixelHeight == target.pixelHeight
        } ?? false
        let captureIsThere = captureWidth == target.pixelWidth && captureHeight == target.pixelHeight
        return Plan(switchDisplay: !displayIsThere, rebuildCapture: !displayIsThere || !captureIsThere)
    }
}
