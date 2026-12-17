import Foundation

// Runtime functions for strings and arrays, as the reference evaluator implements them.
// A string is a raw heap object (length word, then bytes). An array is a record { length, storage }.

extension IREvaluator {
    static let maxArrayLength = 32 << 20

    static let dataRuntimeSigs: [String: IRSig] = {
        var s: [String: IRSig] = [
            "str_lit": IRSig(params: [.i64], ret: .ref),
            "str_len": IRSig(params: [.ref], ret: .i64),
            "str_concat": IRSig(params: [.ref, .ref], ret: .ref),
            "str_eq": IRSig(params: [.ref, .ref], ret: .bool),
            "print_str": IRSig(params: [.ref], ret: nil),
            "to_str_i64": IRSig(params: [.i64], ret: .ref),
            "to_str_f64": IRSig(params: [.f64], ret: .ref),
            "to_str_bool": IRSig(params: [.bool], ret: .ref),
        ]
        for (n, t) in [("i64", IRType.i64), ("f64", .f64), ("bool", .bool), ("ref", .ref)] {
            s["global_get_\(n)"] = IRSig(params: [.i64], ret: t)
            s["global_set_\(n)"] = IRSig(params: [.i64, t], ret: nil)
            s["array_push_\(n)"] = IRSig(params: [.ref, t], ret: nil)
            s["array_pop_\(n)"] = IRSig(params: [.ref], ret: t)
        }
        s["global_check"] = IRSig(params: [.i64], ret: nil)
        s["global_init"] = IRSig(params: [.i64], ret: nil)
        return s
    }()

    func installDataRuntime() {
        func str(_ bytes: [UInt8]) throws -> UInt64 { try heap.allocRaw(bytes: bytes) }
        runtime["global_check"] = { e, a in
            if !e.globalReady[Int(a[0])] { throw Trap.uninitializedGlobal }
            return nil
        }
        runtime["global_init"] = { e, a in e.globalReady[Int(a[0])] = true; return nil }
        runtime["str_lit"] = { e, a in try str(Array(e.module.strings[Int(a[0])].utf8)) }
        runtime["str_len"] = { e, a in e.heap.get(a[0], 0) }
        runtime["str_concat"] = { e, a in
            // Both operands are read before the allocation, which may move them.
            try str(e.heap.rawBytes(a[0]) + e.heap.rawBytes(a[1]))
        }
        runtime["str_eq"] = { e, a in e.heap.rawBytes(a[0]) == e.heap.rawBytes(a[1]) ? 1 : 0 }
        runtime["print_str"] = { e, a in
            e.output += String(decoding: e.heap.rawBytes(a[0]), as: UTF8.self) + "\n"
            return nil
        }
        runtime["to_str_i64"] = { _, a in try str(Array("\(Int64(bitPattern: a[0]))".utf8)) }
        runtime["to_str_f64"] = { _, a in try str(Array(formatFloat(Double(bitPattern: a[0])).utf8)) }
        runtime["to_str_bool"] = { _, a in try str(Array((a[0] != 0 ? "true" : "false").utf8)) }
        for (n, isRef) in [("i64", false), ("f64", false), ("bool", false), ("ref", true)] {
            runtime["global_get_\(n)"] = { e, a in
                let i = Int(a[0])
                if !e.globalReady[i] { throw Trap.uninitializedGlobal }
                return e.globalSlots[i]
            }
            runtime["global_set_\(n)"] = { e, a in e.globalSlots[Int(a[0])] = a[1]; return nil }
            runtime["array_push_\(n)"] = { e, a in try e.arrayPush(a[0], a[1], isRef: isRef) }
            runtime["array_pop_\(n)"] = { e, a in try e.arrayPop(a[0], isRef: isRef) }
        }
    }

    func arrayPush(_ array: UInt64, _ value: UInt64, isRef: Bool) throws -> UInt64? {
        // Fast path: spare capacity, nothing allocated, so nothing can move and no handles are needed.
        let len = Int(heap.get(array, 0))
        let store = heap.get(array, 1)
        if len < heap.sizeWords(store) - 1 && len < IREvaluator.maxArrayLength {
            if isRef { heap.setRef(store, len, value) } else { heap.setWord(store, len, value) }
            heap.setWord(array, 0, UInt64(len + 1))
            return nil
        }
        let hArr = heap.newHandle(array)
        let hVal = heap.newHandle(isRef ? value : 0)
        let n = Int(heap.get(hArr.ref, 0))
        if n >= IREvaluator.maxArrayLength { throw Trap.outOfMemory }
        var storage = heap.get(hArr.ref, 1)
        let cap = heap.sizeWords(storage) - 1
        if n >= cap {
            let kind = isRef ? Heap.refArrayType : Heap.wordArrayType
            let fresh = heap.newHandle(try heap.allocArray(kind, count: max(4, cap * 2)))
            let old = heap.get(hArr.ref, 1)
            for i in 0..<n {
                if isRef { heap.setRef(fresh.ref, i, heap.get(old, i)) } else { heap.setWord(fresh.ref, i, heap.get(old, i)) }
            }
            heap.setRef(hArr.ref, 1, fresh.ref)
            storage = fresh.ref
        }
        if isRef { heap.setRef(storage, n, hVal.ref) } else { heap.setWord(storage, n, value) }
        heap.setWord(hArr.ref, 0, UInt64(n + 1))
        return nil
    }

    func arrayPop(_ array: UInt64, isRef: Bool) throws -> UInt64? {
        let n = Int(heap.get(array, 0))
        if n == 0 { throw Trap.emptyArray }
        let storage = heap.get(array, 1)
        let v = heap.get(storage, n - 1)
        if isRef { heap.setRef(storage, n - 1, 0) }
        heap.setWord(array, 0, UInt64(n - 1))
        return v
    }
}
