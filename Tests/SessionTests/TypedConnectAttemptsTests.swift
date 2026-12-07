import Testing
import GlassActSession

/// The connect window's Connect attempts (`TypedConnectAttempts`, darko-display Wave 10B-2
/// review): a probe an extension runs for one Connect dials only while that Connect is the
/// latest and wasn't cancelled.
@Suite struct TypedConnectAttemptsTests {
    /// An extension takes the Connect over, probes, then dials: the window shows it connecting
    /// (with Cancel) meanwhile, and the finish is allowed once.
    @Test func aProbeForTheLatestConnectDialsOnce() {
        var attempts = TypedConnectAttempts()
        #expect(!attempts.probing)
        let connect = attempts.begin()
        #expect(attempts.isCurrent(connect) && !attempts.probing, "asking the extensions")
        let taken = attempts.takenOver(connect)
        #expect(taken && attempts.probing, "probing: connecting, with Cancel")
        let finished = attempts.finish(connect)
        #expect(finished, "the probe's answer may dial")
        #expect(!attempts.probing && !attempts.isCurrent(connect))
        let again = attempts.finish(connect)
        #expect(!again, "once only")
    }

    /// Cancel while probing: the probe's answer dials nothing.
    @Test func cancelInvalidatesTheProbe() {
        var attempts = TypedConnectAttempts()
        let connect = attempts.begin()
        _ = attempts.takenOver(connect)
        attempts.cancel()
        #expect(!attempts.probing && !attempts.isCurrent(connect))
        let finished = attempts.finish(connect)
        #expect(!finished, "cancelled: nothing dialed")
    }

    /// Any newer Connect supersedes an older one's probe, whatever it dials: one the
    /// extension leaves to the Viewer (a raw address, a custom port) included.
    @Test func aNewerConnectSupersedesAnOlderProbe() {
        var attempts = TypedConnectAttempts()
        let first = attempts.begin()
        _ = attempts.takenOver(first)
        let raw = attempts.begin() // a custom-port Connect: no extension takes it over
        #expect(!attempts.isCurrent(first) && attempts.isCurrent(raw))
        #expect(!attempts.probing, "the newer Connect isn't probing")
        let rawDials = attempts.finish(raw)
        #expect(rawDials, "the Viewer dials the newer Connect")
        let firstDials = attempts.finish(first)
        #expect(!firstDials, "the older probe's answer dials nothing")
        let lateTakeOver = attempts.takenOver(first)
        #expect(!lateTakeOver)

        let third = attempts.begin()
        _ = attempts.takenOver(third)
        let fourth = attempts.begin()
        _ = attempts.takenOver(fourth)
        let thirdDials = attempts.finish(third)
        let fourthDials = attempts.finish(fourth)
        #expect(!thirdDials && fourthDials, "two probes: only the latest dials")
    }

    /// An extension that dials at once (it finished during the call) leaves nothing probing.
    @Test func aConnectFinishedDuringTheCallIsntProbing() {
        var attempts = TypedConnectAttempts()
        let connect = attempts.begin()
        let finished = attempts.finish(connect)
        #expect(finished)
        let taken = attempts.takenOver(connect)
        #expect(!taken && !attempts.probing, "dialed already: no connecting state to undo")
    }
}
