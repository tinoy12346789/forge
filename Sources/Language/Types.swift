import Foundation

extension Type: CustomStringConvertible {
    var description: String {
        switch self {
        case .int: return "Int"
        case .float: return "Float"
        case .bool: return "Bool"
        case .unit: return "Unit"
        case .string: return "String"
        case .never: return "Never"
        case .array(let e): return "[\(e)]"
        case .tuple(let es): return "(" + es.map { $0.description }.joined(separator: ", ") + ")"
        case .fn(let ps, let r): return "(" + ps.map { $0.description }.joined(separator: ", ") + ") -> \(r)"
        case .adt(let n, let a):
            return a.isEmpty ? n : n + "<" + a.map { $0.description }.joined(separator: ", ") + ">"
        case .param(let n): return n
        case .tv: return "_"
        }
    }

    /// Replaces generic parameters by the given types.
    func substituting(_ m: [String: Type]) -> Type {
        if m.isEmpty { return self }
        switch self {
        case .param(let n): return m[n] ?? self
        case .array(let e): return .array(e.substituting(m))
        case .tuple(let es): return .tuple(es.map { $0.substituting(m) })
        case .fn(let ps, let r): return .fn(ps.map { $0.substituting(m) }, r.substituting(m))
        case .adt(let n, let a): return .adt(n, a.map { $0.substituting(m) })
        default: return self
        }
    }

    var containsTypeVariable: Bool {
        switch self {
        case .tv: return true
        case .array(let e): return e.containsTypeVariable
        case .tuple(let es): return es.contains { $0.containsTypeVariable }
        case .fn(let ps, let r): return r.containsTypeVariable || ps.contains { $0.containsTypeVariable }
        case .adt(_, let a): return a.contains { $0.containsTypeVariable }
        default: return false
        }
    }
}

struct FieldInfo {
    var name: String
    var type: Type
    var mutable: Bool
}

final class StructInfo {
    let name: String
    var typeParams: [String]
    var fields: [FieldInfo] = []
    init(name: String, typeParams: [String]) { self.name = name; self.typeParams = typeParams }
    func fieldIndex(_ n: String) -> Int? { fields.firstIndex { $0.name == n } }
}

struct CaseInfo {
    var name: String
    var payload: [Type]
}

final class EnumInfo {
    let name: String
    var typeParams: [String]
    var cases: [CaseInfo] = []
    init(name: String, typeParams: [String]) { self.name = name; self.typeParams = typeParams }
    func caseIndex(_ n: String) -> Int? { cases.firstIndex { $0.name == n } }
}

final class FnInfo {
    let name: String
    var typeParams: [String]
    var paramNames: [String]
    var params: [Type]
    var ret: Type
    var decl: FnDecl?
    var isBuiltin: Bool
    /// For builtins: a restriction on the first type argument and a description of what is allowed.
    var constraint: ((Type) -> Bool)?
    var constraintNeeds: String = ""
    init(name: String, typeParams: [String], paramNames: [String], params: [Type], ret: Type,
         decl: FnDecl?, isBuiltin: Bool) {
        self.name = name; self.typeParams = typeParams; self.paramNames = paramNames
        self.params = params; self.ret = ret; self.decl = decl; self.isBuiltin = isBuiltin
    }
}

final class GlobalInfo {
    let name: String
    let mutable: Bool
    var type: Type
    init(name: String, mutable: Bool, type: Type) { self.name = name; self.mutable = mutable; self.type = type }
}

/// The result of type checking: the annotated syntax tree plus the declaration tables.
final class CheckedProgram {
    let module: Module
    var structs: [String: StructInfo] = [:]
    var enums: [String: EnumInfo] = [:]
    var fns: [String: FnInfo] = [:]
    var globals: [String: GlobalInfo] = [:]
    var diagnostics: [Diagnostic] = []
    init(module: Module) { self.module = module }
    var hasErrors: Bool { !diagnostics.isEmpty }
}
