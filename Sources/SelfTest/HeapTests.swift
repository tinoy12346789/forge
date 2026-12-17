import Foundation

private final class M {
    var value: Int64
    var a: M?
    var b: M?
    init(_ v: Int64, _ a: M?, _ b: M?) { value = v; self.a = a; self.b = b }
}

private let smallConfig = HeapConfig(edenBytes: 64 << 10, survivorBytes: 16 << 10,
                                     maxHeapBytes: 16 << 20, minMajorThreshold: 256 << 10)

/// Deep structural comparison of a model graph and a heap graph, including sharing.
private func compare(_ h: Heap, _ m: M?, _ a: UInt64,
                     _ map: inout [ObjectIdentifier: UInt64], _ rev: inout [UInt64: ObjectIdentifier]) -> Bool {
    var stack: [(M?, UInt64)] = [(m, a)]
    while let (mm, aa) = stack.popLast() {
        guard let mm = mm else { if aa != 0 { return false }; continue }
        if aa == 0 { return false }
        let id = ObjectIdentifier(mm)
        if let e = map[id] { if e != aa { return false }; continue }
        if rev[aa] != nil { return false }
        map[id] = aa; rev[aa] = id
        if Int64(bitPattern: h.get(aa, 0)) != mm.value { return false }
        stack.append((mm.a, h.get(aa, 1)))
        stack.append((mm.b, h.get(aa, 2)))
    }
    return true
}

private func stressRun(_ t: TestRunner, _ name: String, config: HeapConfig, mode: StressMode, ops: Int, seed: UInt64) {
    let h = Heap(config)
    h.verifyAfterCollection = true
    let node = h.registerRecord("node", mask: [false, true, true])
    h.stress = mode
    let n = 40
    let slots = (0..<n).map { _ in h.newHandle() }
    var model = [M?](repeating: nil, count: n)
    var state = seed
    func rnd(_ k: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 33) % UInt64(k))
    }
    var counter: Int64 = 0
    func compareAll() -> Bool {
        var map: [ObjectIdentifier: UInt64] = [:], rev: [UInt64: ObjectIdentifier] = [:]
        for i in 0..<n where !compare(h, model[i], slots[i].ref, &map, &rev) { return false }
        return true
    }
    var ok = true
    for op in 0..<ops {
        switch rnd(10) {
        case 0, 1, 2:
            let i = rnd(n), j = rnd(n), k = rnd(n)
            let a = try! h.allocRecord(node)
            counter += 1
            h.setWord(a, 0, UInt64(bitPattern: counter))
            h.setRef(a, 1, slots[j].ref)
            h.setRef(a, 2, slots[k].ref)
            slots[i].ref = a
            model[i] = M(counter, model[j], model[k])
        case 3, 4:
            let i = rnd(n), j = rnd(n), f = rnd(2)
            if let src = model[i] {
                h.setRef(slots[i].ref, 1 + f, slots[j].ref)
                if f == 0 { src.a = model[j] } else { src.b = model[j] }
            }
        case 5:
            let i = rnd(n), j = rnd(n)
            slots[i].ref = slots[j].ref; model[i] = model[j]
        case 6:
            let i = rnd(n)
            slots[i].ref = 0; model[i] = nil
        case 7, 8:
            let tmp = h.newHandle()
            for _ in 0..<5 {
                let a = try! h.allocRecord(node)
                h.setRef(a, 1, tmp.ref)
                tmp.ref = a
            }
        default:
            let i = rnd(n)
            if let m = model[i] {
                counter += 1
                h.setWord(slots[i].ref, 0, UInt64(bitPattern: counter))
                m.value = counter
            }
        }
        if op % 150 == 0 { ok = ok && compareAll() }
        if op % 1000 == 999 { h.collectMajor() }
    }
    ok = ok && compareAll()
    h.collectMajor()
    ok = ok && compareAll()
    t.check(ok, "\(name): heap graph differs from the model")
    t.check(h.verifyFailures.isEmpty, "\(name): \(h.verifyFailures.prefix(3))")
    t.check(h.stats.minorCollections > 5, "\(name): too few collections (\(h.stats.minorCollections))")
}

func heapTests(_ t: TestRunner) {
    t.test("heap.basic") {
        let h = Heap()
        let node = h.registerRecord("node", mask: [false, true, true])
        let a = try! h.allocRecord(node)
        h.setWord(a, 0, 42)
        t.check(h.get(a, 0) == 42 && h.get(a, 1) == 0 && h.typeOf(a) == node)
        t.check(h.sizeWords(a) == 4)
        let s = try! h.allocRaw(bytes: Array("h\u{e9}llo, world".utf8))
        t.check(String(decoding: h.rawBytes(s), as: UTF8.self) == "h\u{e9}llo, world")
        let e = try! h.allocRaw(bytes: [])
        t.check(h.rawBytes(e).isEmpty)
        t.check(h.verifyHeap().isEmpty)
    }
    t.test("heap.minor.moves") {
        let h = Heap()
        h.verifyAfterCollection = true
        let node = h.registerRecord("node", mask: [false, true, true])
        let root = h.newHandle(try! h.allocRecord(node))
        h.setWord(root.ref, 0, 7)
        let before = root.ref
        h.collectMinor()
        t.check(root.ref != before && h.isYoungRegion(root.ref) && h.get(root.ref, 0) == 7, "survivor copy")
        h.collectMinor()
        t.check(h.isOld(root.ref) && h.get(root.ref, 0) == 7, "promoted on second survival")
        t.check(h.verifyFailures.isEmpty, "\(h.verifyFailures)")
    }
    t.test("heap.list.survives") {
        let h = Heap(smallConfig)
        h.verifyAfterCollection = true
        let node = h.registerRecord("node", mask: [false, true, true])
        let head = h.newHandle()
        for i in 0..<20000 {
            let a = try! h.allocRecord(node)
            h.setWord(a, 0, UInt64(i))
            h.setRef(a, 1, head.ref)
            head.ref = a
            if i % 5 == 0 { for _ in 0..<3 { _ = try! h.allocRecord(node) } }   // garbage
        }
        h.collectMinor(); h.collectMajor()
        var sum: UInt64 = 0, count = 0, p = head.ref
        while p != 0 { sum += h.get(p, 0); count += 1; p = h.get(p, 1) }
        t.check(count == 20000 && sum == 19999 * 20000 / 2, "count \(count) sum \(sum)")
        t.check(h.stats.minorCollections > 10 && h.stats.bytesPromoted > 0)
        t.check(h.verifyFailures.isEmpty, "\(h.verifyFailures.prefix(3))")
        let live = h.oldBytes
        head.ref = 0
        h.collectMajor()
        t.check(h.oldBytes == 0 && h.usedPages == 0, "freed: \(live) -> \(h.oldBytes), pages \(h.usedPages)")
    }
    t.test("heap.write.barrier") {
        let h = Heap(smallConfig)
        h.verifyAfterCollection = true
        let node = h.registerRecord("node", mask: [false, true, true])
        let old = h.newHandle(try! h.allocRecord(node))
        h.collectMajor()
        t.check(h.isOld(old.ref))
        let young = try! h.allocRecord(node)
        h.setWord(young, 0, 99)
        h.setRef(old.ref, 1, young)          // only the old object refers to it
        h.collectMinor()
        let y1 = h.get(old.ref, 1)
        t.check(y1 != 0 && h.get(y1, 0) == 99, "young object kept alive through the card table")
        h.collectMinor()
        let y2 = h.get(old.ref, 1)
        t.check(h.isOld(y2) && h.get(y2, 0) == 99, "promoted")
        h.setRef(old.ref, 1, 0)
        h.collectMajor()
        t.check(h.oldBytes == 4 * 8 && h.verifyFailures.isEmpty, "\(h.oldBytes) \(h.verifyFailures)")
    }
    t.test("heap.cycles") {
        let h = Heap(smallConfig)
        let node = h.registerRecord("node", mask: [false, true, true])
        let a = h.newHandle(try! h.allocRecord(node))
        let b = h.newHandle(try! h.allocRecord(node))
        h.setRef(a.ref, 1, b.ref); h.setRef(b.ref, 1, a.ref); h.setRef(a.ref, 2, a.ref)
        h.setWord(a.ref, 0, 1); h.setWord(b.ref, 0, 2)
        h.collectMinor(); h.collectMajor()
        t.check(h.get(h.get(a.ref, 1), 0) == 2 && h.get(h.get(b.ref, 1), 0) == 1 && h.get(a.ref, 2) == a.ref)
        a.ref = 0; b.ref = 0
        h.collectMajor()
        t.check(h.oldBytes == 0, "unreachable cycle collected, \(h.oldBytes) bytes left")
    }
    t.test("heap.large.arrays") {
        let h = Heap(smallConfig)
        h.verifyAfterCollection = true
        let node = h.registerRecord("node", mask: [false, true, true])
        let arr = h.newHandle(try! h.allocArray(Heap.refArrayType, count: 5000))
        t.check(h.isOld(arr.ref), "large arrays go straight to old space")
        let words = h.newHandle(try! h.allocArray(Heap.wordArrayType, count: 100_000))
        for i in stride(from: 0, to: 5000, by: 7) {
            let a = try! h.allocRecord(node)
            h.setWord(a, 0, UInt64(i))
            h.setRef(arr.ref, i, a)
            h.setWord(words.ref, i, UInt64(i) &* 3)
        }
        h.collectMinor()
        var ok = true
        for i in stride(from: 0, to: 5000, by: 7) {
            let a = h.get(arr.ref, i)
            ok = ok && a != 0 && h.get(a, 0) == UInt64(i) && h.get(words.ref, i) == UInt64(i) &* 3
        }
        t.check(ok, "array contents survive minor collection")
        h.collectMinor(); h.collectMajor()
        var ok2 = true
        for i in stride(from: 0, to: 5000, by: 7) { ok2 = ok2 && h.get(h.get(arr.ref, i), 0) == UInt64(i) }
        t.check(ok2 && h.verifyFailures.isEmpty, "after promotion \(h.verifyFailures.prefix(3))")
        arr.ref = 0; words.ref = 0
        h.collectMajor()
        t.check(h.usedPages == 0 && h.oldBytes == 0, "large objects freed: pages \(h.usedPages)")
    }
    t.test("heap.size.classes") {
        let h = Heap(smallConfig)
        h.verifyAfterCollection = true
        let handles = (0..<200).map { i in h.newHandle(try! h.allocArray(Heap.wordArrayType, count: 1 + (i * 5) % 900)) }
        for (i, hd) in handles.enumerated() { h.setWord(hd.ref, 0, UInt64(i)) }
        h.collectMinor(); h.collectMinor(); h.collectMajor()
        var ok = true
        for (i, hd) in handles.enumerated() {
            ok = ok && h.get(hd.ref, 0) == UInt64(i) && h.sizeWords(hd.ref) == 2 + (i * 5) % 900 && h.isOld(hd.ref)
        }
        t.check(ok && h.verifyFailures.isEmpty, "\(h.verifyFailures.prefix(3))")
    }
    t.test("heap.out.of.memory") {
        var cfg = smallConfig
        cfg.maxHeapBytes = 1 << 20
        cfg.minMajorThreshold = 128 << 10
        let h = Heap(cfg)
        h.verifyAfterCollection = true
        let node = h.registerRecord("node", mask: [false, true, true])
        // Garbage alone never exhausts the heap.
        var garbageOK = true
        do { for _ in 0..<300_000 { _ = try h.allocRecord(node) } } catch { garbageOK = false }
        t.check(garbageOK, "garbage is reclaimed")
        // Retaining everything does.
        let head = h.newHandle()
        var trapped = false
        do {
            for _ in 0..<200_000 {
                let a = try h.allocRecord(node)
                h.setRef(a, 1, head.ref)
                head.ref = a
            }
        } catch let e as Trap { trapped = (e == .outOfMemory) } catch {}
        t.check(trapped, "retained data past the limit traps with OutOfMemory")
        head.ref = 0
        h.collectMajor()
        var huge = false
        do { _ = try h.allocArray(Heap.wordArrayType, count: 1 << 20) } catch { huge = true }
        t.check(huge, "an array bigger than the heap traps")
        let ok = try? h.allocRecord(node)
        t.check(ok != nil, "the heap is usable again after the data is dropped")
        t.check(h.verifyFailures.isEmpty, "\(h.verifyFailures.prefix(3))")
    }
    t.test("heap.stress.model.small") {
        stressRun(t, "small heap", config: smallConfig, mode: .none, ops: 20000, seed: 1)
    }
    t.test("heap.stress.model.random") {
        stressRun(t, "random collection", config: smallConfig, mode: .random(seed: 7, oneIn: 15), ops: 6000, seed: 2)
    }
    t.test("heap.stress.model.every") {
        stressRun(t, "collect at every allocation", config: smallConfig, mode: .everyAllocation, ops: 1200, seed: 3)
    }
}
