import Foundation

// Forge runtime heap: object layout, spaces and allocation. Collection is in HeapGC.swift,
// consistency checks in HeapVerify.swift.
//
// Object layout (8-byte words): word 0 is the header, the rest are slots.
//   header bit 0 forwarded (rest of the word is the new address)   bit 1 mark
//   bit 2 old generation   bits 3-4 age   bits 8-39 size in words   bits 40-63 type id
// A reference is the address of an object's header; 0 is null. Objects are at least 2 words.
// Free blocks in old space have header 0 and a free-list link in word 1.

enum ObjKind {
    case record([Bool])   // fixed slots; the mask says which slots are references
    case refArray         // every slot is a reference (array storage)
    case wordArray        // no references (Int, Float and Bool storage)
    case raw              // word 1 is the byte length, bytes follow (strings)
}

struct TypeDesc {
    let name: String
    let kind: ObjKind
}

@inline(__always) func ld(_ a: UInt64) -> UInt64 {
    UnsafePointer<UInt64>(bitPattern: UInt(a)).unsafelyUnwrapped.pointee
}
@inline(__always) func st(_ a: UInt64, _ v: UInt64) {
    UnsafeMutablePointer<UInt64>(bitPattern: UInt(a)).unsafelyUnwrapped.pointee = v
}

enum Hdr {
    static let fwd: UInt64 = 1, mark: UInt64 = 2, old: UInt64 = 4
    static func make(words: Int, type: Int, age: Int, old: Bool) -> UInt64 {
        (UInt64(type) << 40) | (UInt64(words) << 8) | (UInt64(age) << 3) | (old ? Hdr.old : 0)
    }
    @inline(__always) static func words(_ h: UInt64) -> Int { Int((h >> 8) & 0xFFFF_FFFF) }
    @inline(__always) static func type(_ h: UInt64) -> Int { Int(h >> 40) }
    @inline(__always) static func age(_ h: UInt64) -> Int { Int((h >> 3) & 3) }
}

struct HeapConfig {
    var edenBytes = 4 << 20
    var survivorBytes = 1 << 20
    var maxHeapBytes = 256 << 20
    var minMajorThreshold = 8 << 20
}

enum StressMode {
    case none
    case everyAllocation        // minor collection at every allocation, a major one every 7th
    case random(seed: UInt64, oneIn: Int)
}

struct HeapStats {
    var minorCollections = 0, majorCollections = 0
    var bytesPromoted = 0, bytesCopiedToSurvivor = 0
}

/// A root that stays valid across collections. Released automatically when dropped.
final class Handle {
    let slot: UnsafeMutablePointer<UInt64>
    private unowned let heap: Heap
    private let id: Int
    fileprivate init(heap: Heap, id: Int, slot: UnsafeMutablePointer<UInt64>) {
        self.heap = heap; self.id = id; self.slot = slot
    }
    var ref: UInt64 {
        get { slot.pointee }
        set { slot.pointee = newValue }
    }
    deinit { heap.releaseHandle(id) }
}

final class Heap {
    static let pageBytes = 16384
    static let cardBytes = 512
    static let maxClassWords = 1024
    static let refArrayType = 0, wordArrayType = 1, rawType = 2

    let config: HeapConfig
    var types: [TypeDesc] = [
        TypeDesc(name: "refArray", kind: .refArray),
        TypeDesc(name: "wordArray", kind: .wordArray),
        TypeDesc(name: "raw", kind: .raw),
    ]

    // Young generation: one mapping holding eden and two survivor spaces.
    let nurseryBase: UInt64, nurseryEnd: UInt64
    let edenBase: UInt64, edenEnd: UInt64
    /// Allocation cell shared with generated code: word 0 is the eden top, word 1 the limit for inline
    /// allocation (0 while a stress mode is on, which sends every allocation through `alloc`).
    let allocCell = UnsafeMutablePointer<UInt64>.allocate(capacity: 2)
    var edenTop: UInt64 {
        get { allocCell[0] }
        set { allocCell[0] = newValue }
    }
    let survivorBase: [UInt64]
    var fromIndex = 0
    var fromTop: UInt64

    // Old generation: size-class pages plus page runs for large objects.
    let oldBase: UInt64, oldEnd: UInt64
    let totalPages: Int, maxPages: Int
    var pageClass: [Int32]     // block words (> 0), 0 free page, -1 head of a large run, -2 continuation
    var pageHead: [Int32]      // first page of the large run
    var pageRun: [Int32]       // run length, set on the head page
    var usedPages = 0
    var pageHint = 0
    let classWords: [Int]
    let classOfWords: [Int]    // index by object size in words
    var freeLists: [UInt64]
    let cards: UnsafeMutablePointer<UInt8>
    let cardCount: Int
    var oldBytes = 0
    var majorThreshold: Int

    var handleSlots: [Int: UnsafeMutablePointer<UInt64>] = [:]
    var nextHandleId = 0
    /// Extra roots, for compiled code (stack maps). Called with a visitor that is given slot addresses.
    var rootProvider: ((_ visit: (UInt64) -> Void) -> Void)?

    var stress: StressMode = .none {
        didSet { if case .none = stress { allocCell[1] = edenEnd } else { allocCell[1] = 0 } }
    }
    var verifyAfterCollection = false
    var verifyFailures: [String] = []
    var stats = HeapStats()
    var allocationCount = 0
    var rngState: UInt64 = 1
    var inGC = false

    // collector working state (used by HeapGC.swift)
    var toBase: UInt64 = 0, toTop: UInt64 = 0, toEnd: UInt64 = 0, scanTop: UInt64 = 0
    var promotedQueue: [UInt64] = []
    var promoteAll = false

    init(_ config: HeapConfig = HeapConfig()) {
        self.config = config
        let nurserySize = config.edenBytes + 2 * config.survivorBytes
        nurseryBase = Heap.map(nurserySize)
        nurseryEnd = nurseryBase + UInt64(nurserySize)
        edenBase = nurseryBase
        edenEnd = edenBase + UInt64(config.edenBytes)
        allocCell[1] = edenEnd
        allocCell[0] = edenBase
        survivorBase = [edenEnd, edenEnd + UInt64(config.survivorBytes)]
        fromTop = survivorBase[0]

        maxPages = config.maxHeapBytes / Heap.pageBytes
        // Reserve: enough pages for one minor collection to promote everything it holds.
        let reserve = (config.edenBytes + 2 * config.survivorBytes) / Heap.pageBytes + 128
        totalPages = maxPages + reserve
        oldBase = Heap.map(totalPages * Heap.pageBytes)
        oldEnd = oldBase + UInt64(totalPages * Heap.pageBytes)
        pageClass = [Int32](repeating: 0, count: totalPages)
        pageHead = [Int32](repeating: 0, count: totalPages)
        pageRun = [Int32](repeating: 0, count: totalPages)
        cardCount = totalPages * Heap.pageBytes / Heap.cardBytes
        cards = UnsafeMutablePointer<UInt8>.allocate(capacity: cardCount)
        cards.initialize(repeating: 0, count: cardCount)
        majorThreshold = config.minMajorThreshold

        var cw: [Int] = []
        var w = 2
        while w <= Heap.maxClassWords {
            cw.append(w)
            w = w < 16 ? w + 1 : min(Heap.maxClassWords, w + max(2, (w / 8) & ~1))
            if cw.last == Heap.maxClassWords { break }
        }
        classWords = cw
        var table = [Int](repeating: 0, count: Heap.maxClassWords + 1)
        var ci = 0
        for words in 0...Heap.maxClassWords {
            while ci < cw.count - 1 && cw[ci] < words { ci += 1 }
            table[words] = ci
        }
        classOfWords = table
        freeLists = [UInt64](repeating: 0, count: cw.count)
    }

    deinit {
        munmap(UnsafeMutableRawPointer(bitPattern: UInt(nurseryBase)), Int(nurseryEnd - nurseryBase))
        munmap(UnsafeMutableRawPointer(bitPattern: UInt(oldBase)), Int(oldEnd - oldBase))
        cards.deallocate()
        allocCell.deallocate()
        for (_, p) in handleSlots { p.deallocate() }
    }

    private static func map(_ bytes: Int) -> UInt64 {
        let p = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        precondition(p != MAP_FAILED, "could not reserve heap memory")
        return UInt64(UInt(bitPattern: p))
    }

    // MARK: types and handles

    func registerRecord(_ name: String, mask: [Bool]) -> Int {
        types.append(TypeDesc(name: name, kind: .record(mask)))
        return types.count - 1
    }

    func newHandle(_ ref: UInt64 = 0) -> Handle {
        let p = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
        p.pointee = ref
        nextHandleId += 1
        handleSlots[nextHandleId] = p
        return Handle(heap: self, id: nextHandleId, slot: p)
    }

    fileprivate func releaseHandle(_ id: Int) {
        if let p = handleSlots.removeValue(forKey: id) { p.deallocate() }
    }

    // MARK: address predicates

    @inline(__always) func isYoungRegion(_ a: UInt64) -> Bool { a >= nurseryBase && a < nurseryEnd }
    @inline(__always) func isOld(_ a: UInt64) -> Bool { a >= oldBase && a < oldEnd }

    // MARK: allocation (a collection may run; callers must keep live references in handles or roots)

    func allocRecord(_ type: Int) throws -> UInt64 {
        guard case .record(let mask) = types[type].kind else { preconditionFailure("not a record type") }
        return try alloc(type: type, words: max(2, 1 + mask.count))
    }

    /// Array storage with `count` slots. `type` is refArrayType or wordArrayType.
    func allocArray(_ type: Int, count: Int) throws -> UInt64 {
        if count < 0 || count > 0x4000_0000 { throw Trap.outOfMemory }
        return try alloc(type: type, words: max(2, 1 + count))
    }

    /// Byte string. Word 1 holds the length, bytes start at word 2.
    func allocRaw(bytes: [UInt8]) throws -> UInt64 {
        let a = try alloc(type: Heap.rawType, words: 2 + (bytes.count + 7) / 8)
        st(a + 8, UInt64(bytes.count))
        bytes.withUnsafeBytes { src in
            if src.count > 0 { memcpy(UnsafeMutableRawPointer(bitPattern: UInt(a + 16))!, src.baseAddress!, src.count) }
        }
        return a
    }

    func rawBytes(_ a: UInt64) -> [UInt8] {
        let n = Int(ld(a + 8))
        if n == 0 { return [] }
        return Array(UnsafeBufferPointer(start: UnsafePointer<UInt8>(bitPattern: UInt(a + 16)), count: n))
    }

    func alloc(type: Int, words w: Int) throws -> UInt64 {
        precondition(w >= 2 && type < types.count)
        allocationCount += 1
        try stressHook()
        if w > Heap.maxClassWords { return try allocLarge(type: type, words: w) }
        let bytes = UInt64(w * 8)
        if edenTop + bytes > edenEnd {
            collectMinor()
            if usedPages > maxPages { throw Trap.outOfMemory }
        }
        let a = edenTop
        edenTop += bytes
        memset(UnsafeMutableRawPointer(bitPattern: UInt(a))!, 0, Int(bytes))
        st(a, Hdr.make(words: w, type: type, age: 0, old: false))
        return a
    }

    private func allocLarge(type: Int, words w: Int) throws -> UInt64 {
        let pages = (w * 8 + Heap.pageBytes - 1) / Heap.pageBytes
        if oldBytes + pages * Heap.pageBytes > majorThreshold { collectMajor() }
        var a = oldAllocate(words: w, reserve: false)
        if a == nil { collectMajor(); a = oldAllocate(words: w, reserve: false) }
        guard let obj = a else { throw Trap.outOfMemory }
        st(obj, Hdr.make(words: w, type: type, age: 0, old: true))
        return obj
    }

    private func stressHook() throws {
        switch stress {
        case .none: return
        case .everyAllocation:
            if allocationCount % 7 == 0 { collectMajor() } else { collectMinor() }
        case .random(let seed, let oneIn):
            if rngState == 1 { rngState = seed | 1 }
            rngState = rngState &* 6364136223846793005 &+ 1442695040888963407
            let r = Int((rngState >> 33) % UInt64(max(1, oneIn)))
            if r == 0 { if (rngState >> 20) % 4 == 0 { collectMajor() } else { collectMinor() } }
        }
    }

    // MARK: old space

    /// Takes `n` contiguous free pages, or nil if that would pass the limit.
    func takePages(_ n: Int, reserve: Bool) -> Int? {
        let limit = reserve ? totalPages : maxPages
        if usedPages + n > limit { return nil }
        func find(_ from: Int) -> Int? {
            var s = from
            while s + n <= totalPages {
                var run = 0
                while run < n && pageClass[s + run] == 0 { run += 1 }
                if run == n { return s }
                s += run + 1
            }
            return nil
        }
        guard let start = find(pageHint) ?? find(0) else { return nil }
        usedPages += n
        pageHint = start + n
        return start
    }

    /// Allocates zeroed old-space memory for an object of `words` words. The caller writes the header.
    func oldAllocate(words: Int, reserve: Bool) -> UInt64? {
        if words <= Heap.maxClassWords {
            let c = classOfWords[words]
            if freeLists[c] == 0 {
                guard let page = takePages(1, reserve: reserve) else { return nil }
                let cw = classWords[c]
                pageClass[page] = Int32(cw)
                let start = oldBase + UInt64(page * Heap.pageBytes)
                let n = Heap.pageBytes / (cw * 8)
                for b in stride(from: n - 1, through: 0, by: -1) {
                    let addr = start + UInt64(b * cw * 8)
                    st(addr, 0)
                    st(addr + 8, freeLists[c])
                    freeLists[c] = addr
                }
            }
            let a = freeLists[c]
            freeLists[c] = ld(a + 8)
            let bytes = classWords[c] * 8
            memset(UnsafeMutableRawPointer(bitPattern: UInt(a))!, 0, bytes)
            oldBytes += bytes
            return a
        }
        let pages = (words * 8 + Heap.pageBytes - 1) / Heap.pageBytes
        guard let first = takePages(pages, reserve: reserve) else { return nil }
        for i in 0..<pages {
            pageClass[first + i] = i == 0 ? -1 : -2
            pageHead[first + i] = Int32(first)
        }
        pageRun[first] = Int32(pages)
        let a = oldBase + UInt64(first * Heap.pageBytes)
        memset(UnsafeMutableRawPointer(bitPattern: UInt(a))!, 0, pages * Heap.pageBytes)
        oldBytes += pages * Heap.pageBytes
        return a
    }

    // MARK: field access with the write barrier

    @inline(__always) func markCard(_ slot: UInt64) {
        cards[Int((slot - oldBase) / UInt64(Heap.cardBytes))] = 1
    }

    /// Reads word `i` of an object (slot 0 is the first word after the header).
    @inline(__always) func get(_ obj: UInt64, _ i: Int) -> UInt64 { ld(obj + 8 + UInt64(i) * 8) }

    /// Stores a non-reference word.
    @inline(__always) func setWord(_ obj: UInt64, _ i: Int, _ v: UInt64) { st(obj + 8 + UInt64(i) * 8, v) }

    /// Stores a reference. Every reference store into a heap object must use this.
    @inline(__always) func setRef(_ obj: UInt64, _ i: Int, _ v: UInt64) {
        let slot = obj + 8 + UInt64(i) * 8
        st(slot, v)
        if slot >= oldBase && slot < oldEnd { markCard(slot) }
    }

    func sizeWords(_ obj: UInt64) -> Int { Hdr.words(ld(obj)) }
    func typeOf(_ obj: UInt64) -> Int { Hdr.type(ld(obj)) }
}
