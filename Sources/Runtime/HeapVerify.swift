import Foundation

extension Heap {
    /// Checks the heap's invariants and returns a description of every violation found
    /// (at most 20). An empty result means the heap is consistent.
    ///  - every reachable reference points at a valid, unforwarded, unmarked object header;
    ///  - young objects lie below the allocation tops, old objects sit on block boundaries;
    ///  - every old slot that points into the young generation lies on a dirty card.
    func verifyHeap() -> [String] {
        var errors: [String] = []
        func fail(_ m: String) { if errors.count < 20 { errors.append(m) } }

        func validObject(_ a: UInt64) -> String? {
            if a & 7 != 0 { return "unaligned reference \(a)" }
            let h = ld(a)
            if h & (Hdr.fwd | Hdr.mark) != 0 { return "reference \(a) has a forwarding or mark bit set" }
            let words = Hdr.words(h)
            if words < 2 { return "reference \(a) points at a free or invalid block" }
            if Hdr.type(h) >= types.count { return "reference \(a) has an unknown type" }
            if a >= edenBase && a < edenEnd {
                if a >= edenTop || h & Hdr.old != 0 { return "eden reference \(a) is outside the used range" }
                if a + UInt64(words) * 8 > edenTop { return "eden object \(a) overruns the allocation top" }
            } else if a >= survivorBase[fromIndex] && a < fromTop {
                if h & Hdr.old != 0 { return "survivor object \(a) has the old bit" }
            } else if isOld(a) {
                if h & Hdr.old == 0 { return "old object \(a) lacks the old bit" }
                let page = Int((a - oldBase) / UInt64(Heap.pageBytes))
                let c = Int(pageClass[page])
                let pageStart = oldBase + UInt64(page * Heap.pageBytes)
                if c == 0 { return "old object \(a) is on a free page" }
                if c > 0 {
                    if (a - pageStart) % UInt64(c * 8) != 0 { return "old object \(a) is not on a block boundary" }
                    if words > c { return "old object \(a) is larger than its block" }
                } else if c == -1 {
                    if a != pageStart { return "large object \(a) is not at its page" }
                } else {
                    return "old object \(a) is inside a large run"
                }
            } else {
                return "reference \(a) is outside the heap"
            }
            return nil
        }

        var seen = Set<UInt64>()
        var work: [UInt64] = []
        forEachRoot { slot in
            let v = ld(slot)
            if v != 0 && seen.insert(v).inserted { work.append(v) }
        }
        while let o = work.popLast() {
            if let e = validObject(o) { fail(e); continue }
            let h = ld(o)
            forEachRefSlot(o, h, o + 8, o + UInt64(Hdr.words(h)) * 8) { s in
                let v = ld(s)
                if v != 0 && seen.insert(v).inserted { work.append(v) }
            }
        }

        // Card invariant over every allocated old object, reachable or not.
        var p = 0
        while p < totalPages {
            let c = Int(pageClass[p])
            if c == 0 { p += 1; continue }
            let start = oldBase + UInt64(p * Heap.pageBytes)
            var objs: [UInt64] = []
            if c > 0 {
                let n = Heap.pageBytes / (c * 8)
                for b in 0..<n { objs.append(start + UInt64(b * c * 8)) }
                p += 1
            } else {
                objs = [start]
                p += Int(pageRun[p])
            }
            for o in objs {
                let h = ld(o)
                if h == 0 { continue }
                forEachRefSlot(o, h, o + 8, o + UInt64(Hdr.words(h)) * 8) { s in
                    if isYoungRegion(ld(s)) && cards[Int((s - oldBase) / UInt64(Heap.cardBytes))] == 0 {
                        fail("old slot \(s) points into the young generation but its card is clean")
                    }
                }
            }
        }
        return errors
    }
}
