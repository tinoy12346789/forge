import Foundation

/// Deterministic random numbers for model-based tests.
struct TestRNG {
    var s: UInt64
    init(_ seed: UInt64) { s = seed &* 2862933555777941757 &+ 3037000493 }
    mutating func next() -> UInt64 {
        s = s &* 6364136223846793005 &+ 1442695040888963407
        return s >> 33
    }
    mutating func below(_ n: Int) -> Int { n <= 0 ? 0 : Int(next() % UInt64(n)) }
}

/// A line-by-line model of a text: offsets of line starts computed the slow way.
private func modelLineStarts(_ m: [UInt8]) -> [Int] {
    var r = [0]
    for (i, c) in m.enumerated() where c == 10 { r.append(i + 1) }
    return r
}

private func randomChunk(_ rng: inout TestRNG, maxLen: Int) -> [UInt8] {
    let n = rng.below(maxLen + 1)
    let alphabet = Array("ab cd\n\nxyz{}();é".utf8)
    return (0..<n).map { _ in alphabet[rng.below(alphabet.count)] }
}

private func checkBufferMatches(_ t: TestRunner, _ b: TextBuffer, _ model: [UInt8], _ rng: inout TestRNG, full: Bool, _ what: String) {
    var problems: [String] = []
    func ok(_ c: Bool, _ m: @autoclosure () -> String = "") { if !c { problems.append(m()) } }
    defer { t.check(problems.isEmpty, problems.first ?? "") }
    ok(b.length == model.count, "\(what): length \(b.length) vs \(model.count)")
    let ls = modelLineStarts(model)
    ok(b.lineCount == ls.count, "\(what): lineCount \(b.lineCount) vs \(ls.count)")
    if b.length != model.count || b.lineCount != ls.count { return }
    if full {
        ok(b.bytes(in: 0..<b.length) == model, "\(what): contents differ")
        for (i, s) in ls.enumerated() { if b.lineStart(i) != s { ok(false, "\(what): lineStart(\(i)) = \(b.lineStart(i)) vs \(s)"); return } }
        ok(true)
        var bad = 0
        var line = 0
        for off in 0...model.count {
            while line + 1 < ls.count && ls[line + 1] <= off { line += 1 }
            // an offset exactly at a newline byte belongs to the line it ends, which is `line` as well
            if b.line(of: off) != line { bad += 1 }
        }
        ok(bad == 0, "\(what): line(of:) wrong for \(bad) offsets")
    } else {
        for _ in 0..<20 {
            let off = rng.below(model.count + 1)
            var line = 0
            var lo = 0, hi = ls.count - 1
            while lo < hi { let mid = (lo + hi + 1) / 2; if ls[mid] <= off { lo = mid } else { hi = mid - 1 } }
            line = lo
            ok(b.line(of: off) == line, "\(what): line(of: \(off))")
            ok(b.lineStart(line) == ls[line], "\(what): lineStart(\(line))")
            if off < model.count { ok(b.byte(at: off) == model[off], "\(what): byte(at: \(off))") }
        }
    }
}

func editorTests(_ t: TestRunner) {
    t.test("buffer.basics") {
        let b = TextBuffer("hello\nworld\n\nend")
        t.check(b.length == 16)
        t.check(b.lineCount == 4)
        t.check(b.lineText(0) == "hello" && b.lineText(1) == "world" && b.lineText(2) == "" && b.lineText(3) == "end")
        t.check(b.lineStart(1) == 6 && b.lineStart(3) == 13)
        t.check(b.lineEnd(0) == 5 && b.lineEnd(3) == 16)
        t.check(b.line(of: 5) == 0 && b.line(of: 6) == 1 && b.line(of: 16) == 3)
        t.check(b.position(of: 8) == (1, 2))
        t.check(b.offset(line: 1, column: 3) == 9)
        t.check(b.offset(line: 1, column: 99) == 11)   // clamped to the end of the line
        t.check(b.offset(line: 99, column: 0) == 13)   // clamped to the last line
        t.check(b.byte(at: 0) == 104 && b.byte(at: 5) == 10)
    }
    t.test("buffer.empty") {
        let b = TextBuffer("")
        t.check(b.length == 0 && b.lineCount == 1 && b.lineText(0) == "")
        t.check(b.lineStart(0) == 0 && b.lineEnd(0) == 0 && b.line(of: 0) == 0)
        b.insert(Array("a\nb".utf8), at: 0)
        t.check(b.string() == "a\nb" && b.lineCount == 2)
        b.delete(0..<3)
        t.check(b.string() == "" && b.lineCount == 1 && b.pieceCount == 0)
    }
    t.test("buffer.insertDelete") {
        let b = TextBuffer("0123456789")
        b.insert(Array("AB".utf8), at: 5)
        t.check(b.string() == "01234AB56789")
        b.insert(Array("\n".utf8), at: 0)
        b.insert(Array("\n".utf8), at: b.length)
        t.check(b.string() == "\n01234AB56789\n" && b.lineCount == 3)
        let removed = b.delete(3..<8)
        t.check(String(decoding: removed, as: UTF8.self) == "234AB")
        t.check(b.string() == "\n015" + "6789\n")
        let r = b.replace(1..<3, with: Array("xyz\nw".utf8))
        t.check(String(decoding: r, as: UTF8.self) == "01")
        t.check(b.string() == "\nxyz\nw56789\n" && b.lineCount == 4)
        t.check(b.lineText(1) == "xyz" && b.lineText(2) == "w56789")
    }
    t.test("buffer.typingMergesPieces") {
        // Typing character by character at the end, and in the middle, must not create a piece per character.
        let b = TextBuffer("start")
        for i in 0..<1000 { b.insert([UInt8(97 + i % 26)], at: b.length) }
        t.check(b.pieceCount <= 2, "append typing made \(b.pieceCount) pieces")
        let mid = TextBuffer("headtail")
        for i in 0..<500 { mid.insert([UInt8(97 + i % 26)], at: 4 + i) }
        t.check(mid.pieceCount <= 3, "mid typing made \(mid.pieceCount) pieces")
        t.check(mid.length == 508 && mid.string(in: 0..<4) == "head" && mid.string(in: 504..<508) == "tail")
    }
    t.test("buffer.unicode") {
        let b = TextBuffer("é\nü")
        t.check(b.length == 5 && b.lineCount == 2)
        t.check(b.lineText(0) == "é" && b.lineText(1) == "ü")
        t.check(b.lineStart(1) == 3)
    }
    t.test("buffer.random") {
        for seed in 1...40 {
            var rng = TestRNG(UInt64(seed))
            var model = randomChunk(&rng, maxLen: 200)
            let b = TextBuffer(bytes: model)
            for step in 0..<300 {
                let r = rng.below(10)
                if r < 5 {
                    let chunk = randomChunk(&rng, maxLen: r == 0 ? 80 : 6)
                    let at = rng.below(model.count + 1)
                    model.insert(contentsOf: chunk, at: at)
                    b.insert(chunk, at: at)
                } else if r < 8 && !model.isEmpty {
                    let s = rng.below(model.count), e = min(model.count, s + rng.below(30))
                    let removed = b.delete(s..<e)
                    t.check(removed == Array(model[s..<e]), "seed \(seed) step \(step): delete returned the wrong bytes")
                    model.removeSubrange(s..<e)
                } else if !model.isEmpty {
                    let s = rng.below(model.count), e = min(model.count, s + rng.below(10))
                    let chunk = randomChunk(&rng, maxLen: 12)
                    b.replace(s..<e, with: chunk)
                    model.replaceSubrange(s..<e, with: chunk)
                }
                checkBufferMatches(t, b, model, &rng, full: step % 50 == 49, "seed \(seed) step \(step)")
            }
            checkBufferMatches(t, b, model, &rng, full: true, "seed \(seed) end")
            // reading arbitrary sub-ranges
            for _ in 0..<20 {
                let s = rng.below(model.count + 1), e = s + rng.below(model.count - s + 1)
                t.check(b.bytes(in: s..<e) == Array(model[s..<e]), "seed \(seed): bytes(in: \(s)..<\(e))")
            }
        }
    }
}
