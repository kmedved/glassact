import Foundation
import Testing

/// CI lint (darko-display Wave 11): no lock keeps a closure as its state — `OSAllocatedUnfairLock<…>`, `Mutex<…>` or
/// `Atomic<…>` whose generic argument is (or holds) a function type, or one made with a closure
/// literal as its initial state. Postmortem, darko-display edb0254 (live R7, Studio ↔ Air,
/// 2026-12-07): the Viewer's lease clock was `OSAllocatedUnfairLock<@Sendable () -> UInt64>`; every
/// `withLock` re-abstracted the stored closure through its `inout` writeback, wrapping it in one more
/// thunk, so each read went one call deeper, and after ~100 s of leases a read overflowed the
/// controller queue's 512 KB stack. Box the closure in a struct (`LeaseClock { var read }`) instead.
@Suite struct ClosureInLockLintTests {

    /// The repository's root (this file is `Tests/TransportTests/…`).
    static let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    static let scanned = ["Sources", "Apps", "Tests"]

    /// The lock types whose state must never be a closure.
    static let lockTypes = ["OSAllocatedUnfairLock", "Mutex", "Atomic"]

    /// Every violation in `text`: a lock whose generic argument is (or holds) a function type, or one
    /// made with a closure literal as its initial state. Comment lines are skipped.
    static func violations(in text: String) -> [String] {
        var found: [String] = []
        for (number, rawLine) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("//") { continue }
            let chars = Array(line)
            for type in lockTypes {
                var search = line.startIndex
                while let range = line.range(of: type, range: search..<line.endIndex) {
                    search = range.upperBound
                    // A whole identifier only (not `MyMutex`, `MutexBox`).
                    if range.lowerBound > line.startIndex {
                        let before = line[line.index(before: range.lowerBound)]
                        if before.isLetter || before.isNumber || before == "_" { continue }
                    }
                    var i = line.distance(from: line.startIndex, to: range.upperBound)
                    if i < chars.count, chars[i].isLetter || chars[i].isNumber || chars[i] == "_" { continue }
                    while i < chars.count, chars[i] == " " { i += 1 }
                    if i < chars.count, chars[i] == "<" {
                        // The generic argument, balanced; `->` is an arrow, not a bracket.
                        var depth = 0, j = i, argument = ""
                        while j < chars.count {
                            let c = chars[j]
                            if c == "-", j + 1 < chars.count, chars[j + 1] == ">" {
                                argument += "->"
                                j += 2
                                continue
                            }
                            if c == "<" { depth += 1 } else if c == ">" { depth -= 1 }
                            argument.append(c)
                            j += 1
                            if depth == 0 { break }
                        }
                        if argument.contains("->") { found.append("\(number + 1): \(line)") }
                        while j < chars.count, chars[j] == " " { j += 1 }
                        i = j
                    }
                    // `Lock(initialState: { … })`, `Mutex({ … })`: a closure literal as the state.
                    if i < chars.count, chars[i] == "(" {
                        var k = i + 1
                        while k < chars.count, chars[k] == " " { k += 1 }
                        let rest = String(chars[k...])
                        for label in ["initialState:", "uncheckedState:", ""] where rest.hasPrefix(label) {
                            let after = rest.dropFirst(label.count).drop { $0 == " " }
                            if after.hasPrefix("{") { found.append("\(number + 1): \(line)"); break }
                        }
                    }
                }
            }
        }
        return found
    }

    @Test func theLintCatchesEveryForm() {
        #expect(!Self.violations(in: "let c = OSAllocatedUnfairLock<@Sendable () -> UInt64>(initialState: { 0 })").isEmpty)
        #expect(!Self.violations(in: "let p = Mutex<((Bool) -> Void)?>(nil)").isEmpty)
        #expect(!Self.violations(in: "let c = OSAllocatedUnfairLock(initialState: { MonotonicClock.nowUS })").isEmpty)
        #expect(!Self.violations(in: "let m = Mutex({ 1 })").isEmpty)
        #expect(Self.violations(in: "let m = Mutex<[String: Int]>([:])").isEmpty)
        #expect(Self.violations(in: "let m = OSAllocatedUnfairLock(initialState: LeaseClock(read: { 0 }))").isEmpty,
                "a closure inside a struct is the fix")
        #expect(Self.violations(in: "let m = Mutex<(count: Int, frame: Frame?)>((0, nil))").isEmpty)
        #expect(Self.violations(in: "let m = MyMutex<() -> Void>({})").isEmpty, "another type")
        #expect(Self.violations(in: "// OSAllocatedUnfairLock<() -> Int>").isEmpty, "a comment")
    }

    @Test func noLockKeepsAClosureAsItsState() {
        let fm = FileManager.default
        let skipped: Set<String> = [".build", ".git", ".claude", "DerivedData", "ThirdParty", "node_modules"]
        var files = 0
        var violations: [String] = []
        for dir in Self.scanned {
            let url = Self.repoRoot.appendingPathComponent(dir)
            guard let walk = fm.enumerator(at: url, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in walk {
                if skipped.contains(file.lastPathComponent) || file.lastPathComponent.hasPrefix(".build") {
                    walk.skipDescendants()
                    continue
                }
                guard file.pathExtension == "swift", file.lastPathComponent != "ClosureInLockLintTests.swift",
                      let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                files += 1
                let path = file.path.replacingOccurrences(of: Self.repoRoot.path + "/", with: "")
                violations += Self.violations(in: text).map { "\(path):\($0)" }
            }
        }
        #expect(files > 100, "setup: the sources were found (\(files) files under \(Self.repoRoot.path))")
        #expect(violations.isEmpty, """
            A lock keeps a closure as its state: box it in a struct (see this suite's comment, the \
            edb0254 lease-clock stack overflow):
            \(violations.joined(separator: "\n"))
            """)
    }
}
