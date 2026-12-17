import Foundation

/// A problem found in the document, anchored to byte offsets of the current text.
struct EditorDiagnostic: Equatable {
    var range: Range<Int>
    var message: String
    var hint: String?
}

/// A coloured underline on one line (byte columns from the line start).
struct Squiggle: Equatable {
    var start: Int
    var end: Int
    var message: String
}

/// Runs the parser and type checker on the document and keeps the diagnostics. Analysis is explicit:
/// call `refresh()` when typing pauses. Until then the existing diagnostics are moved along with the text,
/// so underlines stay on the right words while you type.
final class Analyzer {
    let doc: Document
    private(set) var program: CheckedProgram?
    private(set) var analyzedVersion = -1
    private(set) var diagnostics: [EditorDiagnostic] = []
    /// How many times the checker has run.
    private(set) var runs = 0

    init(_ doc: Document) {
        self.doc = doc
        doc.observe { [unowned self] c in self.remap(c) }
    }

    /// True when the text has changed since the last analysis.
    var isStale: Bool { analyzedVersion != doc.version }

    /// Analyses the current text unless that has been done already. Returns true when it ran.
    @discardableResult
    func refresh() -> Bool {
        if !isStale { return false }
        let p = checkSource(doc.text)
        program = p
        analyzedVersion = doc.version
        runs += 1
        let len = doc.length
        diagnostics = p.diagnostics.map { d in
            var s = min(max(d.range.start, 0), len), e = min(max(d.range.end, s), len)
            // an empty range would be invisible: widen it to the neighbouring character
            if s == e { if e < len { e = doc.nextScalar(e) } else if s > 0 { s = doc.prevScalar(s) } }
            return EditorDiagnostic(range: s..<e, message: d.message, hint: d.hint)
        }
        return true
    }

    /// Moves diagnostics through an edit. A diagnostic whose text is completely deleted disappears.
    private func remap(_ c: TextChange) {
        if diagnostics.isEmpty { return }
        let cutEnd = c.offset + c.removed
        func pos(_ p: Int, isEnd: Bool) -> Int {
            if p >= cutEnd { return p + c.inserted - c.removed }
            if p > c.offset { return isEnd ? c.offset + c.inserted : c.offset }
            return p
        }
        diagnostics = diagnostics.compactMap { d in
            let s = pos(d.range.lowerBound, isEnd: false), e = pos(d.range.upperBound, isEnd: true)
            if e <= s { return nil }
            return EditorDiagnostic(range: s..<e, message: d.message, hint: d.hint)
        }
    }

    /// Underlines for one line, clipped to it.
    func squiggles(forLine line: Int) -> [Squiggle] {
        let ls = doc.buffer.lineStart(line), le = doc.buffer.lineEnd(line)
        var out: [Squiggle] = []
        for d in diagnostics where d.range.lowerBound <= le && d.range.upperBound > ls {
            let s = max(d.range.lowerBound, ls), e = min(d.range.upperBound, le)
            if e > s { out.append(Squiggle(start: s - ls, end: e - ls, message: d.message)) }
        }
        return out
    }

    /// The diagnostic under a position (for hover text), preferring the narrowest one.
    func diagnostic(at offset: Int) -> EditorDiagnostic? {
        diagnostics.filter { $0.range.contains(offset) }.min { $0.range.count < $1.range.count }
    }

    /// The first diagnostic after `offset`, wrapping around (F8 style navigation).
    func nextDiagnostic(after offset: Int) -> EditorDiagnostic? {
        diagnostics.first { $0.range.lowerBound > offset } ?? diagnostics.first
    }
}
