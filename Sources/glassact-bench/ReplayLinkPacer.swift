// QUICTransport's datagram pacer as this tree's QUICTransport has it, for `QUICSenderLink`
// (--quic-sender) to mirror. The one file of the rig that follows the transport's API: the
// baseline rig build (the Wave 1 branch point) has a fixed 256 KB burst, a 1 MB/s floor and no
// sub-byte credit; this tree, DatagramPacing's pace-scaled burst (32–256 KB), its floor and
// QUICTransport's carried credit.
import GlassActTransport

enum TransportPacer {
    /// The lowest pace QUICTransport accepts (bytes/s).
    static let minRate = DatagramPacing.minBytesPerSecond

    /// The instant burst at `rate`.
    static func burst(rate: Int) -> Int { DatagramPacing.burstBytes(bytesPerSecond: rate) }

    /// The bucket after `elapsedUS` at `rate` (QUICTransport.pumpDatagrams), carrying sub-byte credit.
    static func refill(tokens: inout Int, credit: inout Int, elapsedUS: UInt64, rate: Int) {
        let c = credit + Int(min(elapsedUS, 1_000_000)) * rate
        credit = c % 1_000_000
        let cap = burst(rate: rate)
        tokens = min(tokens + c / 1_000_000, cap)
        if tokens == cap { credit = 0 }
    }
}
