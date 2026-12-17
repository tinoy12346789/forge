import Foundation

extension JITBackend {
    /// Visits the address of every reference slot in every live frame. Frames are contiguous on the value
    /// stack; slot 0 of each names its function, which says how long it is and which slots hold references.
    func visitFrames(_ visit: (UInt64) -> Void) {
        var p = UInt(bitPattern: stackBase)
        let top = frameTopValue
        while p < top {
            let fi = Int(UnsafePointer<UInt64>(bitPattern: p)!.pointee)
            for s in refSlots[fi] { visit(UInt64(p + UInt(8 * s))) }
            p += UInt(8 * frameWords[fi])
        }
    }
}
