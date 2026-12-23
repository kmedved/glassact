#if os(macOS)
public import CoreGraphics
#endif
public import GlassActWire

/// The Host's side of INPUT kind 8 (§3.8, darko-display): the Quartz scroll fields a
/// phased scroll posts with. Plain numbers here, so the mapping builds (and is tested) wherever the
/// package does; `makeCGEvent` sets them on a real event on macOS.
extension PhasedScroll {
    /// `CGScrollPhase`'s value for `phase`, 0 for none: began 1, changed 2, ended 4, cancelled 8,
    /// may begin 128. Quartz has no stationary: fingers resting mid-gesture post as changed (with
    /// no delta, as they come).
    public var cgScrollPhase: Int64 {
        switch phase {
        case .none: 0
        case .began: 1
        case .changed, .stationary: 2
        case .ended: 4
        case .cancelled: 8
        case .mayBegin: 128
        }
    }

    /// `CGMomentumScrollPhase`'s value for `momentum`: none 0, begin 1, continue 2, end 3. Quartz
    /// has no momentum cancel: it posts as an end, which is what it means to an app.
    public var cgMomentumPhase: Int64 {
        switch momentum {
        case .none: 0
        case .began: 1
        case .changed: 2
        case .ended, .cancelled: 3
        }
    }

    #if os(macOS)
    /// The event the Host posts: kind 7's pixel scroll (wheel 1 vertical, wheel 2 horizontal),
    /// marked continuous (a trackpad's, not a wheel's) and carrying both phases. Nil if Quartz
    /// can't make one.
    public func makeCGEvent(source: CGEventSource? = nil) -> CGEvent? {
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                  wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) else { return nil }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: cgScrollPhase)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: cgMomentumPhase)
        return event
    }
    #endif
}
