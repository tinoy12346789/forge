import Foundation

extension IREvaluator {
    /// Renders a result word of the given Forge type the way `Value.show` does.
    /// Strings and arrays are added when lowering supports them.
    func render(_ w: UInt64, _ t: Type, _ prog: CheckedProgram, depth: Int = 0) -> String {
        if depth > 12 { return "..." }
        func word(_ obj: UInt64, _ i: Int) -> UInt64 { heap.get(obj, i) }
        func show(_ w: UInt64, _ t: Type) -> String { render(w, t, prog, depth: depth + 1) }
        switch t {
        case .int: return "\(Int64(bitPattern: w))"
        case .float: return formatFloat(Double(bitPattern: w))
        case .bool: return w != 0 ? "true" : "false"
        case .unit: return "()"
        case .string: return "\"" + String(decoding: heap.rawBytes(w), as: UTF8.self) + "\""
        case .array(let el):
            let n = Int(word(w, 0)), storage = word(w, 1)
            return "[" + (0..<n).map { show(heap.get(storage, $0), el) }.joined(separator: ", ") + "]"
        case .tuple(let ts):
            return "(" + ts.enumerated().map { show(word(w, $0.offset), $0.element) }.joined(separator: ", ") + ")"
        case .adt(let name, let targs):
            if let s = prog.structs[name] {
                var m: [String: Type] = [:]
                for (n, a) in zip(s.typeParams, targs) { m[n] = a }
                let parts = s.fields.enumerated().map { "\($0.element.name): " + show(word(w, $0.offset), $0.element.type.substituting(m)) }
                return name + "(" + parts.joined(separator: ", ") + ")"
            }
            if let en = prog.enums[name] {
                let idx = Int(word(w, 0))
                let c = en.cases[idx]
                if c.payload.isEmpty { return c.name }
                var m: [String: Type] = [:]
                for (n, a) in zip(en.typeParams, targs) { m[n] = a }
                let parts = c.payload.enumerated().map { show(word(w, $0.offset + 1), $0.element.substituting(m)) }
                return c.name + "(" + parts.joined(separator: ", ") + ")"
            }
            return "<\(name)>"
        default:
            return "<unrendered \(t)>"
        }
    }
}
