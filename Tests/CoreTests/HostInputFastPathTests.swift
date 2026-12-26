import Foundation
import os
import Testing
@testable import GlassActCore
import GlassActTestSupport
import GlassActWire

private let stampSub: UInt8 = 0x51, echoSub: UInt8 = 0x54, resyncSub: UInt8 = 0x52
private let order = InputExtensionOrder(qualifier: stampSub, unordered: [echoSub])
private let stamp = ControlMessage.darkoExtension(sub: stampSub, body: [0, 1, 0, 0, 0, 9, 0])
private let echo = ControlMessage.darkoExtension(sub: echoSub, body: [0, 1, 0, 0, 0, 9])
private let resync = ControlMessage.darkoExtension(sub: resyncSub, body: [1])
private let ack = ControlMessage.ack(frameSeq: 1, dgramCnt: 3, bitmap: [7])
private let clipboard = ControlMessage.clipboard(format: 0, data: Array("pasted".utf8))

private func key(_ code: UInt16) -> ControlMessage { .input(kind: 5, x: code, y: 0, a: 0, b: 0) }
private func bytes(_ messages: ControlMessage...) -> Data { Data(messages.flatMap { $0.encoded() }) }

/// `HostControlScanner`: which reads of the control stream may go past the engine queue.
@Suite struct HostControlScannerTests {
    private func scan(_ data: Data) -> HostControlRead {
        var scanner = HostControlScanner()
        return scanner.scan(data, order: order)
    }

    @Test func onlyInputAndItsStampIsInput() {
        #expect(scan(bytes(key(1))) == .input([key(1)]))
        #expect(scan(bytes(stamp, key(1), stamp, key(2))) == .input([stamp, key(1), stamp, key(2)]))
        // Without an extension that vouches for it, a stamp is any extension message.
        var stock = HostControlScanner()
        #expect(stock.scan(bytes(stamp, key(1)), order: InputExtensionOrder()) == .ordered)
    }

    @Test func frequentTrafficHoldsNoInput() {
        let messages: [ControlMessage] = [
            ack, echo, .ping(nonce: 1, tUS: 2), .pong(nonce: 1, tUS: 2, recvTUS: 3), .received(bytes: 9, tUS: 1),
            .scrollAck(frameSeq: 1, skipped: [], digest: 0), .keyframeAck(seq: 1), .deltaNack(frameSeq: 1, tiles: [1]),
            .quality(presentedScalePct: 100, floor: 0, preferSharpness: 0), .pauseHint(paused: true),
        ]
        for m in messages {
            #expect(scan(bytes(m)) == .unordered, "\(m)")
            #expect(scan(bytes(m, key(1))) == .mixedInput, "\(m)")
        }
    }

    @Test func whatInputMustFollowIsOrdered() {
        let messages: [ControlMessage] = [
            .helloOK(ver: WireVersion.current, caps: 0, geoMode: 0, geoWidth: 0, geoHeight: 0, geoScale: 0),
            .resize(mode: 1, width: 10, height: 10, scale: 1), clipboard, .windowSelect(windowID: 1),
            .displaySelect(displayID: 1, placePointer: false, pointerX: 0, pointerY: 0), .windowControl(action: 1, width: 1, height: 1),
            .textInput(text: "a"), .agentState(active: true, label: "a"), .viewerBye(reason: 0), resync,
        ]
        for m in messages {
            #expect(scan(bytes(m)) == .ordered, "\(m)")
            #expect(scan(bytes(key(1), m)) == .ordered, "\(m)")
        }
        #expect(scan(Data([0x7E, 1, 0])) == .ordered, "a type of a newer Viewer's")
    }

    /// A read is a run of stream bytes: cut anywhere, input goes ahead only from between messages, and
    /// the scanner is back in step for the next read.
    @Test func aReadCutInsideAMessageIsNeverInput() {
        let stream = bytes(stamp, key(1), key(2))
        let boundaries = [bytes(stamp).count, bytes(stamp, key(1)).count]
        for cut in 1 ..< stream.count {
            var scanner = HostControlScanner()
            let first = scanner.scan(stream.prefix(cut), order: order)
            let second = scanner.scan(stream.dropFirst(cut), order: order)
            for read in [first, second] {
                if case .input = read {
                    #expect(boundaries.contains(cut), "cut at \(cut)")
                } else {
                    #expect(!boundaries.contains(cut) && read != .unordered, "cut at \(cut)")
                }
            }
            #expect(scanner.scan(bytes(key(3)), order: order) == .input([key(3)]), "cut at \(cut)")
        }
        // A long message's middle, all body: still ordered, however its bytes read.
        let paste = bytes(.clipboard(format: 0, data: Array(bytes(key(1), key(2)))))
        var scanner = HostControlScanner()
        #expect(scanner.scan(paste.prefix(4), order: order) == .ordered)
        #expect(scanner.scan(paste.dropFirst(4), order: order) == .ordered)
        #expect(scanner.scan(bytes(key(3)), order: order) == .input([key(3)]))
    }

    /// Bytes the engine fails the session at never go past it, nor does anything behind them.
    @Test func malformedBytesAreTheEngines() {
        #expect(scan(Data([0x0E, 2, 0, 0])) == .ordered, "an INPUT too short")
        var scanner = HostControlScanner()
        #expect(scanner.scan(Data([0x0E, 0x80, 0x80, 0x80, 0x80]), order: order) == .ordered)
        #expect(scanner.scan(bytes(key(1)), order: order) == .ordered)
    }
}

/// `HostInputRouter`: input past a busy engine queue, and never past what it came behind.
@Suite struct HostInputRouterTests {
    /// A Host's queues and its engine, past its handshake. `events`: what ran, in order; an input
    /// that went past the engine queue is `fast`.
    private final class Rig: @unchecked Sendable {
        let engineQueue = DispatchQueue(label: "test.engine"), inputQueue = DispatchQueue(label: "test.input")
        let mainQueue = DispatchQueue(label: "test.main")
        let router: HostInputRouter
        let engine = HostEngine(width: 128, height: 128, transport: CaptureTransport())
        private var scanner = HostControlScanner()
        private let log = OSAllocatedUnfairLock<[String]>(initialState: [])
        /// Work an ordered message queues on main, as CLIPBOARD's.
        var onMain: (@Sendable () -> Void)?

        init(fastPath: Bool = true) {
            router = HostInputRouter(engineQueue: engineQueue, inputQueue: fastPath ? inputQueue : nil,
                                     mainQueue: mainQueue)
            engine.inputExtensionOrder = order
            engine.onDarkoExtensionAt = { [unowned self] sub, _, arrivedUS in
                note(sub == stampSub ? "stamp@\(arrivedUS)" : sub == resyncSub ? "resync" : "ext \(sub)")
            }
            engine.onFilterInputAt = { _, x, _, _, _, _ in x != 99 }
            engine.onInput = { [unowned self] _, x, _, _, _ in router.perform { note("key \(x)") } }
            engine.onClipboard = { [unowned self] _, _ in
                note("clipboard")
                if let onMain { mainQueue.async(execute: onMain) }
            }
            engineQueue.sync { engine.start(nowUS: 0) }
            send(.helloOK(ver: WireVersion.current, caps: 0, geoMode: 0, geoWidth: 0, geoHeight: 0, geoScale: 0))
            settle()
        }

        func note(_ event: String) { log.withLock { $0.append(event) } }
        var events: [String] { log.withLock { $0 } }

        func send(_ messages: ControlMessage..., at arrivedUS: UInt64 = 1_000) {
            let data = Data(messages.flatMap { $0.encoded() })
            router.route(data, stream: self, scanner: &scanner, arrivedUS: arrivedUS,
                         inject: { [self] _, x, _, _, _ in note("fast \(x)") },
                         handle: { [self] in
                             engine.handleControl(data, nowUS: arrivedUS)
                             router.follow(engine, stream: self)
                         })
        }

        /// Everything queued so far has run, an ordered message's hops included.
        func settle() {
            for _ in 0 ..< 2 {
                engineQueue.sync {}
                mainQueue.sync {}
            }
            engineQueue.sync {}
            inputQueue.sync {}
        }

        /// `body` while the engine queue is held up, as by an encode tick.
        func whileEngineIsBusy(_ body: () -> Void) {
            engineQueue.suspend()
            body()
            inputQueue.sync {}
            engineQueue.resume()
        }
    }

    @Test func inputPassesABusyEngineQueue() {
        let rig = Rig()
        rig.whileEngineIsBusy {
            rig.send(ack)
            rig.send(echo)
            rig.send(stamp, key(1), at: 2_000)
            rig.send(stamp, key(99)) // the filter's
            rig.send(key(2))
            rig.inputQueue.sync {}
            #expect(rig.events == ["stamp@2000", "fast 1", "stamp@1000", "fast 2"])
        }
    }

    /// What `handleControl` measures from an INPUT, the engine still hears, from its arrival.
    @Test func theEngineHearsOfFastInput() {
        let rig = Rig()
        rig.send(.input(kind: 1, x: 100, y: 70, a: 0, b: 0))
        rig.settle()
        #expect(rig.events == ["fast 100"])
        #expect(rig.engineQueue.sync { rig.engine.focusPointerTile } == 3)
        rig.send(key(1), at: 5_000)
        rig.settle()
        #expect(rig.engineQueue.sync { rig.engine.inputPendingSinceUS } == 5_000)
    }

    /// ⌘V behind CLIPBOARD, a click behind a resync: they take the engine queue behind it.
    @Test(arguments: [(clipboard, "clipboard"), (resync, "resync")])
    func inputNeverOvertakesWhatItFollows(_ barrier: ControlMessage, _ name: String) {
        let rig = Rig()
        rig.whileEngineIsBusy {
            rig.send(barrier)
            rig.send(key(1))
            rig.send(ack, key(2))
            rig.send(key(3))
            rig.inputQueue.sync {}
            #expect(rig.events.isEmpty)
        }
        rig.settle()
        #expect(rig.events == [name, "key 1", "key 2", "key 3"])
        rig.send(key(4))
        rig.settle()
        #expect(rig.events.last == "fast 4", "and the fast path is open again")
    }

    /// An input held up with other messages holds the input behind it: a button's up never passes its down.
    @Test func inputNeverOvertakesSlowInput() {
        let rig = Rig()
        rig.whileEngineIsBusy {
            rig.send(ack, key(1))
            rig.send(key(2))
        }
        rig.settle()
        #expect(rig.events == ["key 1", "key 2"])
    }

    /// Input already let past is finished before what came behind it.
    @Test func whatFollowsInputWaitsForIt() {
        let rig = Rig()
        rig.inputQueue.suspend()
        rig.send(key(1))
        rig.send(clipboard)
        Thread.sleep(forTimeInterval: 0.05)
        #expect(rig.events.isEmpty)
        rig.inputQueue.resume()
        rig.settle()
        #expect(rig.events == ["fast 1", "clipboard"])
    }

    /// A message whose work hops to main and back to the engine queue (composed text) holds input
    /// until that has run.
    @Test func inputWaitsForAMessagesHopsThroughMain() {
        let rig = Rig()
        rig.onMain = { [unowned rig] in rig.engineQueue.async { rig.note("typed") } }
        rig.mainQueue.suspend()
        rig.send(clipboard)
        rig.engineQueue.sync {}
        rig.whileEngineIsBusy {
            rig.mainQueue.resume()
            rig.mainQueue.sync {} // the text is on the engine queue, behind the tick
            rig.send(key(1))
        }
        rig.settle()
        #expect(rig.events == ["clipboard", "typed", "key 1"])
    }

    /// Before an engine goes, the input let past it is finished; what comes later is the next one's.
    @Test func closingFinishesInputAndHoldsTheRest() {
        let rig = Rig()
        rig.inputQueue.suspend()
        rig.send(key(1))
        rig.engineQueue.async {
            rig.router.close()
            rig.note("closed")
        }
        rig.inputQueue.resume()
        rig.settle()
        rig.send(key(2))
        rig.settle()
        #expect(rig.events == ["fast 1", "closed", "key 2"])
    }

    /// Another connection's input, as after a takeover, is the engine queue's to fence.
    @Test func anotherConnectionsInputTakesTheEngineQueue() {
        let rig = Rig()
        var scanner = HostControlScanner()
        rig.router.route(bytes(key(1)), stream: NSObject(), scanner: &scanner, arrivedUS: 0,
                         inject: { _, _, _, _, _ in rig.note("fast") }, handle: { rig.note("fenced") })
        rig.settle()
        #expect(rig.events == ["fenced"])
    }

    @Test func offEverythingTakesTheEngineQueue() {
        let rig = Rig(fastPath: false)
        rig.whileEngineIsBusy {
            rig.send(stamp, key(1))
            #expect(rig.events.isEmpty)
        }
        rig.settle()
        #expect(rig.events == ["stamp@1000", "key 1"])
    }
}
