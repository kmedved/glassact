import CoreVideo
import GlassActWire // Serial

/// Viewer video regions (§5): a small fixed set of region slots fed by the
/// dedicated video stream, each with its decoder. Video decodes into the
/// overlay layer (never the canvas, INV-8) and marks present-dirty but does
/// NOT touch tileSeq — a tile shows its video only while the frame's stamp
/// is newer than the canvas record, so after STOP the lossless repaint
/// (newer seqs) takes the tile back.
///
/// It owns decoder lifecycle (start / stop / stop-all), the per-frame
/// LWW-gated blit, and the undecodable streak (when to ask for a sync
/// frame, when to give up); the engine keeps the stream deframing, stats,
/// callbacks, the SYNC_REQUEST send and the decision to fail.
///
/// Queue confinement: stored inline in `ViewerEngine` and called only on
/// the engine's confining queue (the app's `applyQueue`); decoders deliver
/// pixels synchronously on it.
struct VideoRegionTable {
    static let slotCount = 4
    /// An undecodable frame asks the host for a sync frame (SYNC_REQUEST,
    /// §3.5) at once, and again at most this often while the region stays
    /// undecodable — encoders send sync frames only on demand, so without
    /// asking, a rebuilt decoder would wait for one until the deadline below.
    /// Matches the host's own minimum interval between answered requests.
    static let syncRequestIntervalUS: UInt64 = 500_000
    /// Last resort: a region still undecodable this long after its first
    /// failed frame fails the session — a reconnect's cold start beats a
    /// frozen region. 2 s leaves room for the answer to the first request
    /// (one RTT plus a sync frame, which on a thin link can take most of a
    /// second to arrive) and for one or two re-asks if that one fails too.
    static let undecodableLimitUS: UInt64 = 2_000_000

    private struct Slot {
        var active = false
        var generation: UInt32 = 0
        var x = 0, y = 0, w = 0, h = 0
        var codec: UInt8 = 0
        var decoder: (any VideoRegionDecoder)?
        var failingSinceUS: UInt64 = 0 // first undecodable frame of the current streak
        var syncRequestedUS: UInt64 = 0 // last SYNC_REQUEST of the current streak
        /// The video stream was replaced under the region (`awaitSyncAll`):
        /// frames until the next sync frame are undecodable.
        var awaitingSync = false
        /// The GPU composite's entry its native frames go to (`VideoGPUSources`, darko-display
        /// Wave 10C-2); 0: its decoder delivers BGRA into the overlay.
        var entry = 0
    }

    /// What one video FRAME did.
    struct FrameResult {
        /// No live region matches (region, generation): nothing decoded.
        var dropped = false
        /// Pixel deliveries that reached the overlay (the decoder's
        /// `onPixels` with a well-formed buffer) — 0 or 1 for the in-tree
        /// decoders.
        var blits = 0
        /// The decoder reported success.
        var decoded = true
        /// The region has now been undecodable for longer than
        /// `undecodableLimitUS`: the engine fails the session.
        var undecodableTooLong = false
        /// The frame didn't decode and no SYNC_REQUEST went out for this
        /// region within `syncRequestIntervalUS`: the engine sends one.
        var requestSync = false
    }

    /// A region's decoder for the codec its START names (nil: one this viewer doesn't decode).
    private let decoderFactory: ((UInt8) -> (any VideoRegionDecoder)?)?
    private var slots = [Slot](repeating: Slot(), count: slotCount)

    init(decoders: ((UInt8) -> (any VideoRegionDecoder)?)?) {
        decoderFactory = decoders
    }

    /// One decoder for every codec.
    init(decoderFactory: (() -> any VideoRegionDecoder)?) {
        self.init(decoders: decoderFactory.map { f in { _ in f() } })
    }

    /// Whether region video can be decoded at all (a decoder factory was
    /// supplied) — gates the video-codec caps the viewer advertises.
    var decodesRegions: Bool { decoderFactory != nil }

    /// Codec of the (first) active region, nil when none is live.
    var activeCodec: UInt8? {
        slots.first(where: { $0.active })?.codec
    }

    /// START: (re)builds the region's decoder. Returns false — region
    /// dropped — for an out-of-range slot or rect, no decoder factory or none
    /// for the codec, or a codec/config the decoder refuses (the host's
    /// dissolve repaint eventually restores the area losslessly).
    /// `nativeEntry` (the GPU composite, Wave 10C-2): the region's frames may go to this entry
    /// of `VideoGPUSources` as decoded — asked of the decoder, which may decline (0: BGRA).
    mutating func start(region: Int, generation: UInt32, x: Int, y: Int, w: Int, h: Int,
                        codec: UInt8, config: [UInt8], grid: TileGrid, nativeEntry: Int = 0) -> Bool {
        guard region < Self.slotCount,
              w >= 1, h >= 1, x + w <= grid.width, y + h <= grid.height,
              let factory = decoderFactory else {
            return false
        }
        slots[region].decoder?.stop()
        guard let decoder = factory(codec) else {
            slots[region] = Slot()
            return false
        }
        if nativeEntry != 0 { decoder.requestNativeFrames() }
        guard decoder.start(codec: codec, config: config, width: w, height: h) else {
            slots[region] = Slot()
            return false
        }
        slots[region] = Slot(active: true, generation: generation,
                             x: x, y: y, w: w, h: h, codec: codec, decoder: decoder,
                             entry: nativeEntry != 0 && decoder.deliversNativeFrames ? nativeEntry : 0)
        return true
    }

    /// The GPU composite's entry region `region`'s frames go to (0: none, or BGRA).
    func nativeEntry(region: Int) -> Int {
        region < Self.slotCount && slots[region].active ? slots[region].entry : 0
    }

    /// Whether a live region's frames go to GPU entry `e`.
    func usesEntry(_ e: Int) -> Bool {
        slots.contains { $0.active && $0.entry == e }
    }

    /// The engine gave its GPU composite up: every native region's decoder back to BGRA (Wave 10C-2).
    mutating func endNativeFrames() {
        for i in 0..<slots.count where slots[i].active && slots[i].entry != 0 {
            slots[i].decoder?.endNativeFrames()
            slots[i].entry = 0
        }
    }

    /// FRAME: decodes into the region's rect of the viewer's `overlay`
    /// layer, tile-wise, LWW-gated by the frame's `stamp` (not advancing
    /// tileSeq); `overlaySeq`/`overlayOn` record the stamp each claimed tile
    /// now shows. Tracks the region's undecodable streak and paces its
    /// sync requests.
    mutating func applyFrame(region: Int, generation: UInt32, stamp: UInt32,
                             sync: Bool, claims: VideoClaims = .all, data: [UInt8], nowUS: UInt64,
                             overlay: UnsafeMutableRawBufferPointer, grid: TileGrid,
                             tileSeq: ContiguousArray<UInt32>,
                             dirty: inout DirtyTiles,
                             overlaySeq: inout ContiguousArray<UInt32>,
                             overlayOn: inout ContiguousArray<Bool>) -> FrameResult {
        var noSources = ContiguousArray<UInt8>()
        return applyFrame(region: region, generation: generation, stamp: stamp, sync: sync, claims: claims,
                          data: data, nowUS: nowUS, overlay: { overlay }, grid: grid, tileSeq: tileSeq, dirty: &dirty,
                          overlaySeq: &overlaySeq, overlayOn: &overlayOn, gpu: nil, tileSource: &noSources)
    }

    /// `applyFrame`, with the GPU composite's sources (Wave 10C-2): a native frame (a region with
    /// an entry) goes to `gpu`'s entry, and each tile it wins records that entry in `tileSource`
    /// instead of taking pixels — the same gate, claims and dirty marks as a BGRA frame's blit,
    /// whose tiles record 0 (the CPU overlay). `tileSource` is touched only with `gpu`. `overlay`
    /// is asked for only by a BGRA frame, so a session whose video is all native never makes one.
    mutating func applyFrame(region: Int, generation: UInt32, stamp: UInt32,
                             sync: Bool, claims: VideoClaims = .all, data: [UInt8], nowUS: UInt64,
                             overlay: () -> UnsafeMutableRawBufferPointer, grid: TileGrid,
                             tileSeq: ContiguousArray<UInt32>,
                             dirty: inout DirtyTiles,
                             overlaySeq: inout ContiguousArray<UInt32>,
                             overlayOn: inout ContiguousArray<Bool>,
                             gpu: VideoGPUSources?,
                             tileSource: inout ContiguousArray<UInt8>) -> FrameResult {
        guard region < Self.slotCount,
              slots[region].active,
              slots[region].generation == generation,
              let decoder = slots[region].decoder else {
            return FrameResult(dropped: true)
        }
        let slot = slots[region]
        var blits = 0
        // After a stream reset, an inter frame may predict from frames lost
        // with the old stream, and a decoder can't tell (AV1's reference
        // slots, HEVC's DPB): only a sync frame is decodable then.
        let tracksSources = gpu != nil
        var nativeLost = false
        let decoded = !(slot.awaitingSync && !sync) && decoder.decode(data, sync: sync, onPixels: { pixels, rowBytes in
            guard rowBytes >= slot.w * 4, pixels.count >= (slot.h - 1) * rowBytes + slot.w * 4 else { return }
            let out = overlay()
            if tracksSources, let gpu {
                Self.materializeUncovered(slot: slot, stamp: stamp, overlay: out, grid: grid, tileSeq: tileSeq,
                                          gpu: gpu, tileSource: tileSource)
            }
            // Tile-wise blit, LWW-gated by the frame's stamp: a tile that a
            // NEWER record already wrote (dissolve repaint that crossed this
            // frame on the datagram path) is left alone; the video write does
            // NOT advance tileSeq — any newer record takes the tile back.
            let ts = TileGrid.tileSize
            let boxC0 = slot.x / ts, boxR0 = slot.y / ts
            let boxCols = (slot.x + slot.w - 1) / ts - boxC0 + 1
            // Claims are ascending runs over the same row-major order this
            // loop walks: one cursor, no per-frame allocation.
            var runIndex = 0
            for tr in boxR0...((slot.y + slot.h - 1) / ts) {
                for tc in boxC0...((slot.x + slot.w - 1) / ts) {
                    let idx = tr * grid.cols + tc
                    var claimed = true
                    if case let .runs(runs) = claims {
                        let rel = UInt32((tr - boxR0) * boxCols + (tc - boxC0))
                        while runIndex < runs.count,
                              UInt64(runs[runIndex].start) + UInt64(runs[runIndex].count) <= UInt64(rel) {
                            runIndex += 1
                        }
                        claimed = runIndex < runs.count && runs[runIndex].start <= rel
                    }
                    guard Serial.newer(stamp, than: tileSeq[idx]) else { continue }
                    let tx = tc * ts
                    let ty = tr * ts
                    let copyX = max(tx, slot.x)
                    let copyY = max(ty, slot.y)
                    let copyW = min(tx + ts, slot.x + slot.w) - copyX
                    let copyH = min(ty + ts, slot.y + slot.h) - copyY
                    guard copyW > 0, copyH > 0 else { continue }
                    for row in 0..<copyH {
                        out.baseAddress!
                            .advanced(by: ((copyY + row) * grid.width + copyX) * 4)
                            .copyMemory(from: pixels.baseAddress!
                                .advanced(by: (copyY - slot.y + row) * rowBytes + (copyX - slot.x) * 4),
                                        byteCount: copyW * 4)
                    }
                    // Remember which video this tile shows — only where the
                    // frame claims it. An unclaimed tile's overlay pixels
                    // still refresh (a re-sharpen shows on tiles still on
                    // video), but a tile showing its exact canvas copy stays
                    // on it.
                    if claimed {
                        overlaySeq[idx] = stamp
                        overlayOn[idx] = true
                    }
                    if tracksSources { tileSource[idx] = 0 }
                    dirty.mark(idx)
                }
            }
            blits += 1
        }, onNativeFrame: { image in
            // The GPU composite's (Wave 10C-2): the frame kept as decoded in the region's entry,
            // and the tile walk above without the copy — each tile the stamp gate lets it win
            // names the entry; claimed ones take the stamp. (A native region is tile-aligned.)
            // A frame that can't be kept is lost like an undecodable one (so a sync frame is asked for).
            guard slot.entry != 0, let gpu, gpu.store(image, in: slot.entry) else {
                nativeLost = true
                return
            }
            let ts = TileGrid.tileSize
            let boxC0 = slot.x / ts, boxR0 = slot.y / ts
            let boxCols = (slot.x + slot.w - 1) / ts - boxC0 + 1
            let entry = UInt8(truncatingIfNeeded: slot.entry)
            var runIndex = 0
            for tr in boxR0...((slot.y + slot.h - 1) / ts) {
                for tc in boxC0...((slot.x + slot.w - 1) / ts) {
                    let idx = tr * grid.cols + tc
                    var claimed = true
                    if case let .runs(runs) = claims {
                        let rel = UInt32((tr - boxR0) * boxCols + (tc - boxC0))
                        while runIndex < runs.count,
                              UInt64(runs[runIndex].start) + UInt64(runs[runIndex].count) <= UInt64(rel) {
                            runIndex += 1
                        }
                        claimed = runIndex < runs.count && runs[runIndex].start <= rel
                    }
                    guard Serial.newer(stamp, than: tileSeq[idx]) else { continue }
                    if claimed {
                        overlaySeq[idx] = stamp
                        overlayOn[idx] = true
                    }
                    tileSource[idx] = entry
                    dirty.mark(idx)
                }
            }
            blits += 1
        })
        if slot.entry != 0, !decoder.deliversNativeFrames {
            // Its decoder went back to BGRA (VideoToolbox handed over a frame the composite
            // can't read): the entry is free once nothing shows it.
            slots[region].entry = 0
        }
        var result = FrameResult(blits: blits, decoded: decoded && !nativeLost)
        if result.decoded {
            slots[region].awaitingSync = false
            slots[region].failingSinceUS = 0
            slots[region].syncRequestedUS = 0
            return result
        }
        if slots[region].failingSinceUS == 0 {
            slots[region].failingSinceUS = max(nowUS, 1)
        } else if nowUS &- slots[region].failingSinceUS > Self.undecodableLimitUS {
            result.undecodableTooLong = true
            return result
        }
        if slots[region].syncRequestedUS == 0
            || nowUS &- slots[region].syncRequestedUS >= Self.syncRequestIntervalUS {
            slots[region].syncRequestedUS = max(nowUS, 1)
            result.requestSync = true
        }
        return result
    }

    /// A BGRA frame of a region that isn't tile-aligned writes part of an edge tile; where that
    /// tile showed a native frame (a lingering one, say), the rest of it is in no buffer the CPU
    /// composite reads. That frame's pixels go into the overlay for those tiles first (each
    /// entry's once, vImage: rare, and it allocates), so the tile shows what it did around the
    /// new pixels, as on the CPU composite. Nothing for a tile-aligned region.
    private static func materializeUncovered(slot: Slot, stamp: UInt32, overlay: UnsafeMutableRawBufferPointer,
                                             grid: TileGrid, tileSeq: ContiguousArray<UInt32>,
                                             gpu: VideoGPUSources, tileSource: ContiguousArray<UInt8>) {
        let ts = TileGrid.tileSize
        let c0 = slot.x / ts, r0 = slot.y / ts
        let c1 = (slot.x + slot.w - 1) / ts, r1 = (slot.y + slot.h - 1) / ts
        // An edge tile of the box this frame wins and only partly covers, showing entry `e`'s frame.
        func uncovered(_ t: Int, _ e: UInt8) -> Bool {
            let (tr, tc) = (t / grid.cols, t % grid.cols)
            guard tr >= r0, tr <= r1, tc >= c0, tc <= c1, tileSource[t] == e, e != 0,
                  Serial.newer(stamp, than: tileSeq[t]) else { return false }
            let (tx, ty, tw, th) = grid.rect(of: t)
            return slot.x > tx || slot.y > ty || slot.x + slot.w < tx + tw || slot.y + slot.h < ty + th
        }
        var entries: UInt32 = 0
        for tr in r0...r1 {
            // Only the box's first and last rows and columns can be partly covered.
            let edgeRow = tr == r0 || tr == r1
            var tc = c0
            while tc <= c1 {
                let t = tr * grid.cols + tc
                if uncovered(t, tileSource[t]) { entries |= 1 << UInt32(tileSource[t]) }
                tc = edgeRow || tc == c1 ? tc + 1 : c1
            }
        }
        guard entries != 0 else { return }
        for e in 1..<VideoGPUSources.capacity where entries & (1 << UInt32(e)) != 0 {
            _ = gpu.materialize(e, into: overlay, grid: grid) { uncovered($0, UInt8(e)) }
        }
    }

    /// STOP: tears the region down. False (ignored) unless (region,
    /// generation) is live.
    /// The region's live generation is `generation` (REVEAL's guard).
    func isCurrent(region: Int, generation: UInt32) -> Bool {
        region < Self.slotCount && slots[region].active && slots[region].generation == generation
    }

    mutating func stop(region: Int, generation: UInt32) -> Bool {
        guard region < Self.slotCount,
              slots[region].active,
              slots[region].generation == generation else { return false }
        slots[region].decoder?.stop()
        slots[region] = Slot()
        return true
    }

    /// The video stream was replaced (§5): frames in flight on the old one are
    /// gone, so every live region's next decodable frame is a sync frame. A
    /// Host that saw the loss dissolves the region (its STOP and repaint, then
    /// a new START, follow on the new stream); one that didn't answers the
    /// region's SYNC_REQUEST, and it recovers in place.
    mutating func awaitSyncAll() {
        for i in 0..<slots.count where slots[i].active { slots[i].awaitingSync = true }
    }

    /// Stops every region's decoder and clears all slots (in-session
    /// geometry change: regions are old-canvas scoped). Stale frames are then
    /// dropped by the generation guard.
    mutating func stopAll() {
        for i in 0..<slots.count {
            slots[i].decoder?.stop()
            slots[i] = Slot()
        }
    }
}
