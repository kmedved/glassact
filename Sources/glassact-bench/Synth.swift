// synth — write a deterministic synthetic .scap trace.
import Foundation
import GlassActCore

let synthCommand = Command(
    name: "synth",
    summary: "write a synthetic .scap trace (seeded, deterministic)",
    flags: [
        .string("out", "<file.scap>", required: true, "trace to write"),
        .int("width", "<px>", 32...16_384, "frame width (default 640)"),
        .int("height", "<px>", 32...16_384, "frame height (default 400)"),
        .int("frames", "<n>", 1...Int.max, "frame count (default 120)"),
        .int("seed", "<n>", 0...Int.max, "RNG seed (default 1)"),
        .choice("kind", ["mixed", "noise", "ui", "fullscan", "video", "panel", "spinner", "typing", "desk", "switch", "flick"],
                "content model (default mixed)"),
        .int("flick-pause-ms", "<ms>", 1...60_000,
             "flick: no typing; each 1.5 s scroll is followed by this long still (flick, pause, flick: 90 frames a flick)"),
    ],
    notes: """
      kinds:
        mixed     solid + noisy rects, dirty rects recorded
        noise     noisy rects only
        ui        solid rects only
        fullscan  mixed content, no dirty rects (replay full-scans every frame)
        video     a fixed centered region re-noised every frame (video-region workload)
        panel     a text-like page that is replaced once, then only a left-side panel
                  animates every frame — one busy panel on an otherwise still screen
                  (pinned video's worst case: minutes of soft static text)
        spinner   a text page scrolls for 1.5 s, then only a 3-tile spinner changes,
                  10 times a second (a terminal's status line after the output
                  stops): a live region with nothing but small changes left
        typing    a terminal session: keystrokes at 10 a second for 4.5 s (a glyph
                  cell and the caret each, wrapping at 80 columns), then a streamed
                  reply scrolls the page a line a frame for 1.5 s, and again; frames
                  only on change (~135 frames per 6 s)
        desk      a still desktop (sidebar, document, terminal) where something
                  changes once a second — a menu opens, then closes; the document's
                  tab switches; the sidebar's selection moves; a dialog opens, then
                  closes — and a caret blinks; a frame every 0.5 s
        switch    sparse typing, then a full-screen change: keystrokes 0.3 s apart (each
                  onto an idle path) for 3.6 s, then the screen switches to another app's
                  page of text and stays still for 3 s; and again (13 frames per 6.6 s).
                  The still periods' time to exact is the switch's
        flick     a flick scroll into typing: a still text page for 2 s, then a 1.5 s
                  momentum scroll (as spinner's, a frame every 16.7 ms, the page moving
                  up 64 px a frame slowing to 4 — at 2160 px high, scaled to the height —
                  about a screen in all, new lines coming in from below), still 0.5 s,
                  then typing on the scrolled page: a line opens mid-page and keystrokes
                  land 10 a second for 4.5 s (typing's glyph cell and caret each), then
                  2 s still; and again: after the first frame, 135 frames a flick (8.4 s),
                  so --frames 406 is three. Whether the short scroll's motion scale pays
                  off, and how soon the page is exact at full resolution into the typing.
                  With --flick-pause-ms: the scrolls only, each followed by that long still
    """,
    run: cmdSynth
)

func cmdSynth(_ opts: Options) throws {
    let out = opts.required("out")
    let width = opts.int("width", 640)
    let height = opts.int("height", 400)
    let frames = opts.int("frames", 120)
    let seed = UInt64(opts.int("seed", 1))
    let kind = opts.string("kind") ?? "mixed"
    let flickPauseUS = opts.has("flick-pause-ms") ? UInt64(opts.int("flick-pause-ms", 0)) * 1_000 : nil
    guard flickPauseUS == nil || kind == "flick" else { throw BenchError("--flick-pause-ms is for --kind flick") }
    // fullscan = mixed content but no dirty rects recorded: replay full-scans
    // every frame (diff-phase micro-benchmark).
    // video = a fixed centered region fully re-noised every frame — the
    // video-region workload shape (photographic churn, positionally stable) and the demo
    // case for VP8L routing memory.

    var rng = BenchRNG(seed: seed)
    var frame = [UInt8](repeating: 0, count: width * height * 4)
    for i in stride(from: 0, to: frame.count, by: 4) { // opaque dark background
        frame[i] = 0x20; frame[i + 1] = 0x20; frame[i + 2] = 0x20; frame[i + 3] = 0xFF
    }

    let writer: ScapWriter
    do {
        writer = try ScapWriter(url: URL(fileURLWithPath: out), width: width, height: height)
    } catch {
        throw BenchError("cannot create \(out)")
    }
    var ts: UInt64 = 0

    /// Text-like content: light page, dark word-strokes on 16 px lines —
    /// detailed but compressible, like a document or a terminal.
    func paintText(x: Int, y: Int, w: Int, h: Int) {
        for row in y..<(y + h) {
            for col in x..<(x + w) {
                let o = (row * width + col) * 4
                frame[o] = 0xF4; frame[o + 1] = 0xF2; frame[o + 2] = 0xF0; frame[o + 3] = 0xFF
            }
        }
        var line = y + 4
        while line + 10 <= y + h {
            var col = x + 8 + rng.int(0..<16)
            while col < x + w - 8 {
                let word = min(rng.int(12..<72), x + w - 8 - col)
                for gy in line..<(line + 10) where rng.int(0..<3) > 0 {
                    for gx in col..<(col + word) where rng.int(0..<4) > 0 {
                        let o = (gy * width + gx) * 4
                        frame[o] = 0x30; frame[o + 1] = 0x30; frame[o + 2] = 0x34
                    }
                }
                col += word + rng.int(6..<14)
            }
            line += 16
        }
    }

    // spinner: frames come only on change, as a capture delivers them.
    let spinnerScrollFrames = 90
    func mutate(_ i: Int) -> [DirtyRect] {
        if kind == "spinner" {
            if i < spinnerScrollFrames {
                // Scroll the page up one 16 px line; a new line at the bottom.
                let rowBytes = width * 4, shift = 16 * rowBytes
                frame.withUnsafeMutableBytes { raw in
                    let base = raw.baseAddress!
                    memmove(base, base + shift, raw.count - shift)
                }
                paintText(x: 0, y: height - 16, w: width, h: 16)
                return [DirtyRect(x: 0, y: 0, width: width, height: height)]
            }
            let w = 192, h = 64, x = 0, y = height - 2 * h
            paintText(x: x, y: y, w: w, h: h)
            return [DirtyRect(x: x, y: y, width: w, height: h)]
        }
        if kind == "panel" {
            // Frame 1: the whole page is replaced (the content arrives); then
            // only the panel moves.
            if ts == 16_667 {
                paintText(x: 0, y: 0, w: width, h: height)
                return [DirtyRect(x: 0, y: 0, width: width, height: height)]
            }
            let w = width * 24 / 100, h = height * 2 / 3, y = height / 6
            paintText(x: 0, y: y, w: w, h: h)
            return [DirtyRect(x: 0, y: y, width: w, height: h)]
        }
        if kind == "video" {
            let w = min(width / 2, width), h = min(height / 2, height)
            let x = (width - w) / 2, y = (height - h) / 2
            for row in y..<(y + h) {
                for col in x..<(x + w) {
                    let o = (row * width + col) * 4
                    let v = rng.next()
                    frame[o] = UInt8(truncatingIfNeeded: v)
                    frame[o + 1] = UInt8(truncatingIfNeeded: v >> 8)
                    frame[o + 2] = UInt8(truncatingIfNeeded: v >> 16)
                    frame[o + 3] = 0xFF
                }
            }
            return [DirtyRect(x: x, y: y, width: w, height: h)]
        }
        var rects: [DirtyRect] = []
        for _ in 0..<rng.int(1..<4) {
            let w = rng.int(16..<min(200, width))
            let h = rng.int(16..<min(200, height))
            let x = rng.int(0..<max(1, width - w))
            let y = rng.int(0..<max(1, height - h))
            let noisy = kind == "noise" || (kind == "mixed" && rng.int(0..<10) < 3)
            let solid = (b: UInt8(truncatingIfNeeded: rng.next()), g: UInt8(truncatingIfNeeded: rng.next() >> 8),
                         r: UInt8(truncatingIfNeeded: rng.next() >> 16))
            for row in y..<(y + h) {
                for col in x..<(x + w) {
                    let o = (row * width + col) * 4
                    if noisy {
                        let v = rng.next()
                        frame[o] = UInt8(truncatingIfNeeded: v)
                        frame[o + 1] = UInt8(truncatingIfNeeded: v >> 8)
                        frame[o + 2] = UInt8(truncatingIfNeeded: v >> 16)
                    } else {
                        frame[o] = solid.b; frame[o + 1] = solid.g; frame[o + 2] = solid.r
                    }
                    frame[o + 3] = 0xFF
                }
            }
            rects.append(DirtyRect(x: x, y: y, width: w, height: h))
        }
        return rects
    }

    if kind == "typing" || kind == "desk" || kind == "switch" || kind == "flick" {
        let scene = SynthScene(kind: kind, width: width, height: height, frame: frame, rng: rng,
                               flickPauseUS: flickPauseUS)
        let screenBytes = width * height * 4
        for i in 0..<frames {
            let (rects, stepUS) = scene.next(i)
            try scene.frame.withUnsafeBytes { raw in
                // (flick's frame has rows below the screen: only the screen goes in)
                try writer.appendFrame(timestampUS: ts, dirtyRects: rects,
                                       frame: UnsafeRawBufferPointer(rebasing: raw[0..<screenBytes]))
            }
            ts += stepUS
        }
        try writer.finish()
        print("synth: wrote \(frames) frames (\(width)x\(height), kind \(kind), seed \(seed)) to \(out)")
        return
    }
    if kind == "panel" || kind == "spinner" { paintText(x: 0, y: 0, w: width, h: height) }
    for i in 0..<frames {
        var rects = i == 0 ? [DirtyRect(x: 0, y: 0, width: width, height: height)] : mutate(i)
        if kind == "fullscan" { rects = [] }
        try frame.withUnsafeBytes { raw in
            try writer.appendFrame(timestampUS: ts, dirtyRects: rects, frame: raw)
        }
        ts += kind == "spinner" && i >= spinnerScrollFrames ? 100_000 : 16_667
    }
    try writer.finish()
    print("synth: wrote \(frames) frames (\(width)x\(height), kind \(kind), seed \(seed)) to \(out)")
}

/// The event-paced kinds (`typing`, `desk`, `switch`, `flick`): frames come only on change, as a capture
/// delivers them, each with its own gap to the next.
final class SynthScene {
    let kind: String
    let width: Int, height: Int
    var frame: [UInt8]
    var rng: BenchRNG
    // typing
    let cellW: Int, cellH: Int
    var caretX = 0, caretY = 0, column = 0
    static let keysPerCycle = 45, scrollFrames = 90
    static let keysPerSwitch = 12
    // desk
    var saved: [UInt8] = []
    var savedRect = DirtyRect(x: 0, y: 0, width: 0, height: 0)
    var selection = 0, caretOn = false
    // flick: the scroll's step a frame (px), the rows kept painted below the screen (the lines the
    // scroll brings in), and where the next of those lines starts (rows from the top); the keystrokes
    // after each scroll (none with --flick-pause-ms) and the still before them (or the next scroll)
    static let flickScrollFrames = 90
    let flickKeys: Int
    let flickPauseUS: UInt64
    let flickSteps: [Int]
    let flickBelow: Int
    var flickNextLine = 0

    init(kind: String, width: Int, height: Int, frame: [UInt8], rng: BenchRNG, flickPauseUS: UInt64? = nil) {
        self.kind = kind
        flickKeys = flickPauseUS == nil ? 45 : 0
        self.flickPauseUS = flickPauseUS ?? 500_000
        self.width = width
        self.height = height
        self.frame = frame
        self.rng = rng
        cellW = max(4, width / 240) // 16 x 32 px glyphs at 3840
        cellH = min(2 * cellW, height) // (a glyph never taller than the frame: 8192 x 64)
        // A momentum scroll: 64 px a frame at 2160 px high slowing to a sixteenth of that, as an
        // exponential decay over the scroll's frames (scaled to the height, at least 1 px).
        let fast = max(4, 64 * height / 2160)
        flickSteps = (0..<Self.flickScrollFrames).map { k in
            let decay = pow(1.0 / 16, Double(k) / Double(Self.flickScrollFrames - 1))
            return max(1, Int((Double(fast) * decay).rounded()))
        }
        flickBelow = kind == "flick" ? (2 * fast + 15) / 16 * 16 + 16 : 0
        if flickBelow > 0 { self.frame += [UInt8](repeating: 0, count: flickBelow * width * 4) }
    }

    func fill(_ r: DirtyRect, _ b: UInt8, _ g: UInt8, _ red: UInt8) {
        for row in r.y..<(r.y + r.height) {
            var o = (row * width + r.x) * 4
            for _ in 0..<r.width {
                frame[o] = b; frame[o + 1] = g; frame[o + 2] = red; frame[o + 3] = 0xFF
                o += 4
            }
        }
    }

    /// A light page with dark word-strokes on 16 px lines (as `synth`'s text).
    func text(_ r: DirtyRect) {
        fill(r, 0xF4, 0xF2, 0xF0)
        var line = r.y + 4
        while line + 10 <= r.y + r.height {
            var col = r.x + 8 + rng.int(0..<16)
            while col < r.x + r.width - 8 {
                let word = min(rng.int(12..<72), r.x + r.width - 8 - col)
                for gy in line..<(line + 10) where rng.int(0..<3) > 0 {
                    for gx in col..<(col + word) where rng.int(0..<4) > 0 {
                        let o = (gy * width + gx) * 4
                        frame[o] = 0x30; frame[o + 1] = 0x30; frame[o + 2] = 0x34
                    }
                }
                col += word + rng.int(6..<14)
            }
            line += 16
        }
    }

    func glyph(_ x: Int, _ y: Int) {
        fill(DirtyRect(x: x, y: y, width: cellW, height: cellH), 0xF4, 0xF2, 0xF0)
        for gy in (y + cellH / 4)..<(y + cellH * 3 / 4) where rng.int(0..<3) > 0 {
            for gx in (x + 2)..<(x + cellW - 2) where rng.int(0..<3) > 0 {
                let o = (gy * width + gx) * 4
                frame[o] = 0x30; frame[o + 1] = 0x30; frame[o + 2] = 0x34
            }
        }
    }

    func scrollUp(_ px: Int) {
        let shift = px * width * 4
        frame.withUnsafeMutableBytes { raw in
            let base = raw.baseAddress!
            memmove(base, base + shift, raw.count - shift)
        }
    }

    func save(_ r: DirtyRect) {
        savedRect = r
        saved = []
        saved.reserveCapacity(r.width * r.height * 4)
        for row in r.y..<(r.y + r.height) {
            let o = (row * width + r.x) * 4
            saved.append(contentsOf: frame[o..<(o + r.width * 4)])
        }
    }

    func restore() -> DirtyRect {
        let r = savedRect
        for (k, row) in (r.y..<(r.y + r.height)).enumerated() {
            let o = (row * width + r.x) * 4
            frame.replaceSubrange(o..<(o + r.width * 4), with: saved[(k * r.width * 4)..<((k + 1) * r.width * 4)])
        }
        return r
    }

    func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> DirtyRect {
        let rx = Int(Double(width) * x), ry = Int(Double(height) * y)
        return DirtyRect(x: rx, y: ry, width: min(Int(Double(width) * w), width - rx),
                         height: min(Int(Double(height) * h), height - ry))
    }

    /// Frame `i`'s dirty rects, and the gap to the next frame (µs).
    func next(_ i: Int) -> ([DirtyRect], UInt64) {
        switch kind {
        case "typing": typing(i)
        case "switch": switching(i)
        case "flick": flick(i)
        default: desk(i)
        }
    }

    /// A terminal's page and its prompt line, the caret at its start.
    private func page() {
        let full = DirtyRect(x: 0, y: 0, width: width, height: height)
        text(full)
        caretX = 8
        caretY = height - 3 * cellH
        column = 0
        fill(DirtyRect(x: caretX, y: caretY, width: cellW * 80 + cellW, height: cellH), 0xF4, 0xF2, 0xF0)
    }

    /// `flick`: a still page, a 1.5 s momentum scroll, typing on the scrolled page, still; again.
    private func flick(_ i: Int) -> ([DirtyRect], UInt64) {
        let full = DirtyRect(x: 0, y: 0, width: width, height: height)
        let rows = height + flickBelow
        if i == 0 {
            // the page, and its next lines below the screen
            text(DirtyRect(x: 0, y: 0, width: width, height: rows))
            flickNextLine = rows / 16 * 16
            return ([full], 2_000_000)
        }
        let k = (i - 1) % (Self.flickScrollFrames + flickKeys)
        if k < Self.flickScrollFrames {
            // The page moves up; the lines below the screen come into it, and more are painted
            // below (whole 16 px lines, so the text runs on unbroken).
            let step = flickSteps[k]
            scrollUp(step)
            flickNextLine -= step
            while flickNextLine + 16 <= rows {
                text(DirtyRect(x: 0, y: flickNextLine, width: width, height: 16))
                flickNextLine += 16
            }
            return ([full], k == Self.flickScrollFrames - 1 ? flickPauseUS : 16_667)
        }
        let key = k - Self.flickScrollFrames
        var rects: [DirtyRect] = []
        if key == 0 {
            // a line opens mid-page, the caret at its start
            caretX = 8
            caretY = min(height * 3 / 5 / 16 * 16, height - cellH)
            column = 0
            let line = DirtyRect(x: 0, y: caretY, width: min(width, caretX + cellW * 81), height: cellH)
            fill(line, 0xF4, 0xF2, 0xF0)
            rects.append(line)
        }
        // A keystroke: the glyph where the caret was, the caret one cell on (back to the line's
        // start on a screen too narrow for the 45).
        if caretX + 2 * cellW > width { caretX = 8 }
        glyph(caretX, caretY)
        caretX += cellW
        column += 1
        fill(DirtyRect(x: caretX, y: caretY, width: cellW, height: cellH), 0x30, 0x30, 0x34)
        if key > 0 { rects.append(DirtyRect(x: caretX - cellW, y: caretY, width: 2 * cellW, height: cellH)) }
        return (rects, key == flickKeys - 1 ? 2_000_000 : 100_000)
    }

    private func switching(_ i: Int) -> ([DirtyRect], UInt64) {
        let full = DirtyRect(x: 0, y: 0, width: width, height: height)
        let k = i == 0 ? Self.keysPerSwitch : (i - 1) % (Self.keysPerSwitch + 1)
        guard k < Self.keysPerSwitch else {
            // Another app comes forward: the whole screen, then still.
            page()
            return ([full], i == 0 ? 300_000 : 3_000_000)
        }
        // A keystroke: the glyph where the caret was, the caret one cell on.
        glyph(caretX, caretY)
        caretX += cellW
        column += 1
        fill(DirtyRect(x: caretX, y: caretY, width: cellW, height: cellH), 0x30, 0x30, 0x34)
        return ([DirtyRect(x: caretX - cellW, y: caretY, width: 2 * cellW, height: cellH)], 300_000)
    }

    private func typing(_ i: Int) -> ([DirtyRect], UInt64) {
        let full = DirtyRect(x: 0, y: 0, width: width, height: height)
        if i == 0 {
            text(full)
            caretX = 8
            caretY = height - 3 * cellH
            fill(DirtyRect(x: caretX, y: caretY, width: cellW * 80 + cellW, height: cellH), 0xF4, 0xF2, 0xF0)
            return ([full], 100_000)
        }
        let k = (i - 1) % (Self.keysPerCycle + Self.scrollFrames)
        if k < Self.keysPerCycle {
            // A keystroke: the glyph where the caret was, the caret one cell on.
            var rects: [DirtyRect] = []
            if column >= 80 || caretX + 2 * cellW > width {
                fill(DirtyRect(x: caretX, y: caretY, width: cellW, height: cellH), 0xF4, 0xF2, 0xF0)
                rects.append(DirtyRect(x: caretX, y: caretY, width: cellW, height: cellH))
                column = 0
                caretX = 8
                if caretY + 2 * cellH > height {
                    scrollUp(cellH)
                    fill(DirtyRect(x: 0, y: height - cellH, width: width, height: cellH), 0xF4, 0xF2, 0xF0)
                    rects = [full]
                } else {
                    caretY += cellH
                }
            }
            glyph(caretX, caretY)
            caretX += cellW
            column += 1
            fill(DirtyRect(x: caretX, y: caretY, width: cellW, height: cellH), 0x30, 0x30, 0x34)
            if rects.first?.width != width {
                rects.append(DirtyRect(x: caretX - cellW, y: caretY, width: 2 * cellW, height: cellH))
            }
            return (rects, k == Self.keysPerCycle - 1 ? 16_667 : 100_000)
        }
        // A streamed reply: the page scrolls a 16 px line a frame, a new line at the bottom.
        scrollUp(16)
        text(DirtyRect(x: 0, y: height - 16, width: width, height: 16))
        if k == Self.keysPerCycle + Self.scrollFrames - 1 {
            // the reply ends: a fresh prompt line, the caret at its start
            caretX = 8
            column = 0
            caretY = height - 2 * cellH
            fill(DirtyRect(x: 0, y: caretY, width: width, height: cellH), 0xF4, 0xF2, 0xF0)
            fill(DirtyRect(x: caretX, y: caretY, width: cellW, height: cellH), 0x30, 0x30, 0x34)
            return ([full], 100_000)
        }
        return ([full], 16_667)
    }

    private func desk(_ i: Int) -> ([DirtyRect], UInt64) {
        let full = DirtyRect(x: 0, y: 0, width: width, height: height)
        let sidebar = rect(0, 0.02, 0.15, 0.98)
        let document = rect(0.18, 0.08, 0.55, 0.80)
        let caret = DirtyRect(x: document.x + 24, y: document.y + 40, width: max(2, width / 1920), height: cellH)
        func item(_ n: Int) -> DirtyRect {
            DirtyRect(x: sidebar.x + 8, y: sidebar.y + 24 + n * 2 * cellH, width: sidebar.width - 16, height: cellH + 8)
        }
        if i == 0 {
            fill(full, 0x40, 0x30, 0x28) // the desktop
            fill(rect(0, 0, 1, 0.02), 0xEC, 0xEC, 0xEC) // the menu bar
            fill(sidebar, 0x34, 0x30, 0x2E)
            for n in 0..<12 { fill(item(n), 0x44, 0x40, 0x3C) }
            fill(item(0), 0xD0, 0x70, 0x20) // the selection
            text(document)
            text(rect(0.75, 0.30, 0.23, 0.50)) // a terminal
            return ([full], 500_000)
        }
        caretOn.toggle()
        if caretOn { fill(caret, 0x30, 0x30, 0x34) } else { fill(caret, 0xF4, 0xF2, 0xF0) }
        var rects = [caret]
        if i % 2 == 0 {
            switch (i / 2 - 1) % 6 {
            case 0: // a menu opens
                let menu = rect(0.20, 0.02, 0.14, 0.40)
                save(menu)
                text(menu)
                rects.append(menu)
            case 2: // the document's tab switches
                text(document)
                fill(caret, 0xF4, 0xF2, 0xF0)
                caretOn = false
                rects = [document]
            case 3: // the sidebar's selection moves
                fill(item(selection), 0x44, 0x40, 0x3C)
                rects.append(item(selection))
                selection = (selection + 1) % 12
                fill(item(selection), 0xD0, 0x70, 0x20)
                rects.append(item(selection))
            case 4: // a dialog opens
                let dialog = rect(0.35, 0.35, 0.30, 0.25)
                save(dialog)
                fill(dialog, 0xE0, 0xE0, 0xE0)
                text(DirtyRect(x: dialog.x + 16, y: dialog.y + 16, width: dialog.width - 32, height: dialog.height / 2))
                let button = min(280, dialog.width / 3), buttonH = min(48, dialog.height / 6)
                fill(DirtyRect(x: dialog.x + dialog.width - button - 16, y: dialog.y + dialog.height - buttonH - 16,
                               width: button, height: buttonH), 0xD0, 0x70, 0x20)
                rects.append(dialog)
            default: // (1, 5) the menu or the dialog closes
                rects.append(restore())
            }
        }
        return (rects, 500_000)
    }
}
