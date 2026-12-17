import Foundation

extension Heap {
    func collectMinor() {
        minor(promote: false)
        if oldBytes >= majorThreshold || usedPages > maxPages * 9 / 10 {
            collectMajor()
        } else if verifyAfterCollection {
            verifyFailures += verifyHeap()
        }
    }

    /// Promotes everything young into old space, then marks and sweeps old space.
    func collectMajor() {
        minor(promote: true)
        markAndSweep()
        stats.majorCollections += 1
        if verifyAfterCollection { verifyFailures += verifyHeap() }
    }

    func forEachRoot(_ visit: (UInt64) -> Void) {
        for (_, p) in handleSlots { visit(UInt64(UInt(bitPattern: p))) }
        rootProvider?(visit)
    }

    /// Calls `f` with the address of each reference slot of `obj` that lies in [lo, hi).
    func forEachRefSlot(_ obj: UInt64, _ h: UInt64, _ lo: UInt64, _ hi: UInt64, _ f: (UInt64) -> Void) {
        switch types[Hdr.type(h)].kind {
        case .record(let mask):
            for i in 0..<mask.count where mask[i] {
                let s = obj + 8 + UInt64(i) * 8
                if s >= lo && s < hi { f(s) }
            }
        case .refArray:
            var s = max(lo, obj + 8)
            let end = min(hi, obj + UInt64(Hdr.words(h)) * 8)
            while s < end { f(s); s += 8 }
        default: break
        }
    }

    // MARK: minor collection (copying)

    private func minor(promote: Bool) {
        inGC = true
        promoteAll = promote
        let to = 1 - fromIndex
        toBase = survivorBase[to]; toTop = toBase
        toEnd = toBase + UInt64(config.survivorBytes)
        scanTop = toBase
        promotedQueue.removeAll(keepingCapacity: true)
        var promotedIndex = 0

        forEachRoot { evacuate($0) }
        scanDirtyCards()
        var progressed = true
        while progressed {
            progressed = false
            while scanTop < toTop {
                let h = ld(scanTop)
                scanObject(scanTop, h, markCards: false)
                scanTop += UInt64(Hdr.words(h)) * 8
                progressed = true
            }
            while promotedIndex < promotedQueue.count {
                let o = promotedQueue[promotedIndex]
                scanObject(o, ld(o), markCards: true)
                promotedIndex += 1
                progressed = true
            }
        }
        stats.bytesCopiedToSurvivor += Int(toTop - toBase)
        fromIndex = to
        fromTop = toTop
        edenTop = edenBase
        stats.minorCollections += 1
        inGC = false
    }

    @inline(__always) private func isFromSpace(_ a: UInt64) -> Bool {
        (a >= edenBase && a < edenEnd) || (a >= survivorBase[fromIndex] && a < fromTop)
    }

    private func evacuate(_ slot: UInt64) {
        let v = ld(slot)
        if v == 0 || !isFromSpace(v) { return }
        let h = ld(v)
        if h & Hdr.fwd != 0 { st(slot, h & ~1); return }
        let words = Hdr.words(h)
        let bytes = words * 8
        var dst: UInt64
        if !promoteAll && Hdr.age(h) < 1 && toTop + UInt64(bytes) <= toEnd {
            dst = toTop
            toTop += UInt64(bytes)
            memcpy(UnsafeMutableRawPointer(bitPattern: UInt(dst))!, UnsafeRawPointer(bitPattern: UInt(v))!, bytes)
            st(dst, Hdr.make(words: words, type: Hdr.type(h), age: Hdr.age(h) + 1, old: false))
        } else {
            guard let d = oldAllocate(words: words, reserve: true) else {
                fatalError("Forge heap: promotion reserve exhausted")
            }
            dst = d
            memcpy(UnsafeMutableRawPointer(bitPattern: UInt(dst))!, UnsafeRawPointer(bitPattern: UInt(v))!, bytes)
            st(dst, Hdr.make(words: words, type: Hdr.type(h), age: 0, old: true))
            promotedQueue.append(dst)
            stats.bytesPromoted += bytes
        }
        st(v, dst | Hdr.fwd)
        st(slot, dst)
    }

    private func scanObject(_ obj: UInt64, _ h: UInt64, markCards: Bool) {
        let hi = obj + UInt64(Hdr.words(h)) * 8
        forEachRefSlot(obj, h, obj + 8, hi) { slot in
            evacuate(slot)
            if markCards && isYoungRegion(ld(slot)) { markCard(slot) }
        }
    }

    /// Old objects written to since the last collection are roots for the young generation.
    /// A card stays dirty only if one of its slots still points into the young generation.
    private func scanDirtyCards() {
        let cb = UInt64(Heap.cardBytes)
        for ci in 0..<cardCount where cards[ci] != 0 {
            cards[ci] = 0
            let cs = oldBase + UInt64(ci) * cb
            let ce = cs + cb
            let page = Int((cs - oldBase) / UInt64(Heap.pageBytes))
            let c = pageClass[page]
            if c == 0 { continue }
            let scanBlock: (UInt64) -> Void = { obj in
                let h = ld(obj)
                if h == 0 { return }
                self.forEachRefSlot(obj, h, cs, ce) { slot in
                    self.evacuate(slot)
                    if self.isYoungRegion(ld(slot)) { self.markCard(slot) }
                }
            }
            if c > 0 {
                let bb = UInt64(c) * 8
                let pageStart = oldBase + UInt64(page * Heap.pageBytes)
                var b = pageStart + (cs - pageStart) / bb * bb
                while b < ce && b + bb <= pageStart + UInt64(Heap.pageBytes) { scanBlock(b); b += bb }
            } else {
                scanBlock(oldBase + UInt64(pageHead[page]) * UInt64(Heap.pageBytes))
            }
        }
    }

    // MARK: major collection (the young generation is empty when this runs)

    private func markAndSweep() {
        var work: [UInt64] = []
        func push(_ v: UInt64) {
            if v == 0 { return }
            let h = ld(v)
            if h & Hdr.mark != 0 { return }
            st(v, h | Hdr.mark)
            work.append(v)
        }
        forEachRoot { push(ld($0)) }
        while let o = work.popLast() {
            let h = ld(o)
            forEachRefSlot(o, h, o + 8, o + UInt64(Hdr.words(h)) * 8) { push(ld($0)) }
        }
        sweep()
        majorThreshold = max(config.minMajorThreshold, oldBytes * 2)
        cards.initialize(repeating: 0, count: cardCount)
    }

    private func sweep() {
        for i in 0..<freeLists.count { freeLists[i] = 0 }
        oldBytes = 0
        pageHint = 0
        var p = 0
        while p < totalPages {
            let c = Int(pageClass[p])
            if c == 0 { p += 1; continue }
            let start = oldBase + UInt64(p * Heap.pageBytes)
            if c < 0 {
                let run = Int(pageRun[p])
                let h = ld(start)
                if h & Hdr.mark != 0 {
                    st(start, h & ~Hdr.mark)
                    oldBytes += run * Heap.pageBytes
                } else {
                    for i in 0..<run { pageClass[p + i] = 0 }
                    usedPages -= run
                }
                p += run
                continue
            }
            let bb = UInt64(c) * 8
            let n = Heap.pageBytes / (c * 8)
            var live = 0
            for b in 0..<n {
                let a = start + UInt64(b) * bb
                let h = ld(a)
                if h & Hdr.mark != 0 { st(a, h & ~Hdr.mark); live += 1 } else { st(a, 0) }
            }
            if live == 0 {
                pageClass[p] = 0
                usedPages -= 1
            } else {
                let ci = classOfWords[c]
                for b in stride(from: n - 1, through: 0, by: -1) {
                    let a = start + UInt64(b) * bb
                    if ld(a) == 0 { st(a + 8, freeLists[ci]); freeLists[ci] = a }
                }
                oldBytes += live * Int(bb)
            }
            p += 1
        }
    }
}
