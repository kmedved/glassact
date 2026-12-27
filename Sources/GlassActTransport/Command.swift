import Foundation
import GlassActQUICC
public import GlassActWire
public import Security

/// A pinned command exchange (§3.9). Dials run together, but only the first
/// mutually authenticated connection gets a request.
public enum CommandClient {
    public enum Outcome: Equatable, Sendable {
        case answer(MacCommandStatus)
        case unreachable
        case unsupported
        case failed
    }

    public static func send(
        _ command: MacCommand, to addresses: [(host: String, port: UInt16)], pinnedFingerprint: String,
        identity: SecIdentity, completion: @escaping @Sendable (Outcome) -> Void
    ) {
        let pin = QUICIdentity.normalize(pinnedFingerprint)
        guard !addresses.isEmpty, pin.count == 64, QUICIdentity.hexBytesStrict(pin) != nil else {
            completion(.unreachable)
            return
        }
        Race(command: command, pin: pin, identity: identity, completion: completion).start(addresses)
    }

    /// Each socket and the winning stream are confined to this queue.
    private final class Race: @unchecked Sendable {
        private struct Dial {
            let socket: UDPSocket
            let connection: RustQUICConnection

            func close() {
                connection.closeAndFlush()
                connection.invalidate()
                socket.cancel()
            }
        }

        private let queue = DispatchQueue(label: "glassact.command.client")
        private let command: MacCommand
        private let pin: String
        private let identity: SecIdentity
        private let completion: @Sendable (Outcome) -> Void
        private var dials: [Int: Dial] = [:]
        private var remaining = 0
        private var winner: Int?
        private var responseStream: UInt64?
        private var received: [UInt8] = []
        private var unsupported = false
        private var finished = false

        init(command: MacCommand, pin: String, identity: SecIdentity, completion: @escaping @Sendable (Outcome) -> Void) {
            self.command = command
            self.pin = pin
            self.identity = identity
            self.completion = completion
        }

        func start(_ addresses: [(host: String, port: UInt16)]) {
            queue.asyncAfter(deadline: .now() + 5) { [self] in
                finish(winner == nil ? (unsupported ? .unsupported : .unreachable) : .failed)
            }
            queue.async { [self] in
                remaining = addresses.count
                for (index, address) in addresses.enumerated() {
                    let sni = UDPAddress.parseLiteral(host: address.host, port: 0) == nil ? address.host : nil
                    UDPAddress.resolve(host: address.host, port: address.port, queue: queue) { [weak self] resolved in
                        self?.dial(resolved, sni: sni, index: index)
                    }
                }
            }
        }

        private func dial(_ address: UDPAddress?, sni: String?, index: Int) {
            guard !finished, winner == nil else { return }
            guard let address, let socket = try? UDPSocket.dial(to: address, queue: queue) else { return lose(index) }
            guard let connection = RustQUICConnection.makeClient(
                alpns: [QUICTransport.commandALPN], identity: identity, serverName: sni,
                maxPacket: socket.maxPacket, path: socket, queue: queue,
                verifyPeer: { [pin] key, _, alpn in key == pin && alpn == QUICTransport.commandALPN }
            ) else {
                socket.cancel()
                return lose(index)
            }
            dials[index] = Dial(socket: socket, connection: connection)
            // Confirmation comes after both peers have accepted the other's identity.
            connection.onConfirmed = { [weak self] in self?.send(on: index) }
            connection.onClosed = { [weak self] info, _ in
                guard let self else { return }
                if winner == index { return finish(.failed) }
                // QUIC CRYPTO_ERROR + TLS no_application_protocol.
                if info.kind == GQ_CLOSE_PEER && !info.app && info.error == 0x178 { unsupported = true }
                lose(index)
            }
            socket.onPacket = { [weak connection] ptr, count, nowUS in
                connection?.receiveOnly(ptr, count: count, nowUS: nowUS)
            }
            socket.onDrainComplete = { [weak connection] nowUS in connection?.finishReceiveBatch(nowUS: nowUS) }
            socket.start()
            connection.flush()
        }

        private func send(on index: Int) {
            guard !finished, winner == nil, let dial = dials[index] else { return }
            winner = index
            for (other, loser) in dials where other != index { loser.close() }
            dials = [index: dial]
            let connection = dial.connection
            guard let stream = connection.openStream(bidi: true, controlPriority: true) else { return finish(.failed) }
            responseStream = stream
            connection.onStreamData = { [weak self] id, data in self?.receive(data, on: id) }
            connection.onStreamFinished = { [weak self] id, reset in
                guard let self, id == responseStream else { return }
                guard !reset, let status = MacCommandStatus.parse(received) else { return finish(.failed) }
                finish(.answer(status))
            }
            connection.writeStream(stream, data: Data(command.encoded()))
            connection.finishStream(stream)
            connection.flush()
        }

        private func receive(_ data: Data, on stream: UInt64) {
            guard stream == responseStream else { return }
            guard data.count <= MacCommandStatus.encodedBytes - received.count else { return finish(.failed) }
            received.append(contentsOf: data)
        }

        private func lose(_ index: Int) {
            dials.removeValue(forKey: index)?.close()
            remaining -= 1
            if remaining == 0 { finish(unsupported ? .unsupported : .unreachable) }
        }

        private func finish(_ outcome: Outcome) {
            guard !finished else { return }
            finished = true
            for dial in dials.values { dial.close() }
            dials.removeAll()
            completion(outcome)
        }
    }
}
