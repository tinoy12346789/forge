import Foundation

// MARK: - Types (filled in by the type checker)

indirect enum Type: Hashable {
    case int, float, bool, unit, string, never
    case array(Type)
    case tuple([Type])
    case fn([Type], Type)
    case adt(String, [Type])   // struct or enum, with type arguments
    case param(String)         // generic parameter inside a generic declaration
    case tv(Int)               // inference variable
}

// MARK: - Type expressions (as written in source)

final class TypeExpr {
    enum Kind {
        case named(String, [TypeExpr])
        case array(TypeExpr)
        case tuple([TypeExpr])          // () is the unit type
        case fn([TypeExpr], TypeExpr)
    }
    let kind: Kind
    let range: SourceRange
    init(_ kind: Kind, _ range: SourceRange) { self.kind = kind; self.range = range }
}

// MARK: - Patterns

struct PatArg {
    var label: String?
    var pattern: Pattern
}

final class VarInfo {
    let id: Int
    let name: String
    let mutable: Bool
    var type: Type
    init(id: Int, name: String, mutable: Bool, type: Type) {
        self.id = id; self.name = name; self.mutable = mutable; self.type = type
    }
}

enum PatResolution {
    case binding(VarInfo)
    case enumCase(enumName: String, caseIndex: Int)
    case structPattern(name: String)
}

final class Pattern {
    indirect enum Kind {
        case wildcard
        case binding(String)
        case intLit(Int64)
        case floatLit(Double)
        case boolLit(Bool)
        case stringLit(String)
        case tuple([Pattern])
        case ctor(qualifier: String?, name: String, args: [PatArg])
        case or([Pattern])
    }
    var kind: Kind
    var range: SourceRange
    var ty: Type = .unit
    var resolution: PatResolution?
    init(_ kind: Kind, _ range: SourceRange) { self.kind = kind; self.range = range }
}

// MARK: - Expressions

enum UnaryOp { case neg, not }

enum BinaryOp: String {
    case add = "+", sub = "-", mul = "*", div = "/", rem = "%"
    case and = "&&", or = "||"
    case eq = "==", ne = "!=", lt = "<", le = "<=", gt = ">", ge = ">="
    case bitAnd = "&", bitOr = "|", bitXor = "^", shl = "<<", shr = ">>"
}

struct CallArg {
    var label: String?
    var value: Expr
}

struct MatchArm {
    var pattern: Pattern
    var guardExpr: Expr?
    var body: Expr
}

struct ClosureParam {
    var name: String
    var type: TypeExpr?
    var range: SourceRange
    var info: VarInfo?
}

enum Resolution {
    case local(VarInfo)
    case global(String)
    case function(String)
    case builtin(String)
    case enumCase(enumName: String, caseIndex: Int)
    case structCtor(String)
}

final class Expr {
    indirect enum Kind {
        case intLit(Int64)
        case floatLit(Double)
        case boolLit(Bool)
        case stringLit(String)
        case ident(String)
        case unary(UnaryOp, Expr)
        case binary(BinaryOp, Expr, Expr)
        case assign(target: Expr, op: BinaryOp?, value: Expr)
        case call(Expr, [CallArg])
        case index(Expr, Expr)
        case field(Expr, String)
        case tuple([Expr])               // () is the unit value
        case array([Expr])
        case cast(Expr, TypeExpr)
        case ifExpr(cond: Expr, then: Block, else: Expr?)
        case match(Expr, [MatchArm])
        case block(Block)
        case closure(params: [ClosureParam], ret: TypeExpr?, body: Block)
        case range(Expr, Expr)
        case whileLoop(cond: Expr, body: Block)
        case forLoop(name: String, lo: Expr, hi: Expr, body: Block, info: VarInfoBox)
        case returnExpr(Expr?)
        case breakExpr
        case continueExpr
        case error
    }
    private static var counter = 0
    let id: Int
    var kind: Kind
    var range: SourceRange
    var ty: Type = .unit
    var resolution: Resolution?
    var typeArgs: [Type] = []        // instantiation of generic function, struct or enum
    init(_ kind: Kind, _ range: SourceRange) {
        Expr.counter += 1
        self.id = Expr.counter
        self.kind = kind
        self.range = range
    }

    /// True for expressions that end a statement without a separator.
    var isBlockLike: Bool {
        switch kind {
        case .ifExpr, .match, .block, .whileLoop, .forLoop: return true
        default: return false
        }
    }
}

/// Mutable holder so the checker can attach the loop variable.
final class VarInfoBox { var info: VarInfo? }

// MARK: - Statements and items

enum Stmt {
    case letStmt(name: String, mutable: Bool, type: TypeExpr?, value: Expr, range: SourceRange, box: VarInfoBox)
    case expr(Expr)
}

final class Block {
    var stmts: [Stmt]
    var tail: Expr?
    var range: SourceRange
    init(stmts: [Stmt], tail: Expr?, range: SourceRange) {
        self.stmts = stmts; self.tail = tail; self.range = range
    }
}

struct Param {
    var name: String
    var type: TypeExpr
    var range: SourceRange
}

final class FnDecl {
    var name: String
    var typeParams: [String]
    var params: [Param]
    var ret: TypeExpr?
    var body: Block
    var range: SourceRange
    var nameRange: SourceRange
    var paramInfos: [VarInfo] = []
    init(name: String, typeParams: [String], params: [Param], ret: TypeExpr?, body: Block,
         range: SourceRange, nameRange: SourceRange) {
        self.name = name; self.typeParams = typeParams; self.params = params
        self.ret = ret; self.body = body; self.range = range; self.nameRange = nameRange
    }
}

struct FieldDecl {
    var name: String
    var mutable: Bool
    var type: TypeExpr
    var range: SourceRange
}

final class StructDecl {
    var name: String
    var typeParams: [String]
    var fields: [FieldDecl]
    var range: SourceRange
    var nameRange: SourceRange
    init(name: String, typeParams: [String], fields: [FieldDecl], range: SourceRange, nameRange: SourceRange) {
        self.name = name; self.typeParams = typeParams; self.fields = fields
        self.range = range; self.nameRange = nameRange
    }
}

struct CaseDecl {
    var name: String
    var payload: [TypeExpr]
    var range: SourceRange
}

final class EnumDecl {
    var name: String
    var typeParams: [String]
    var cases: [CaseDecl]
    var range: SourceRange
    var nameRange: SourceRange
    init(name: String, typeParams: [String], cases: [CaseDecl], range: SourceRange, nameRange: SourceRange) {
        self.name = name; self.typeParams = typeParams; self.cases = cases
        self.range = range; self.nameRange = nameRange
    }
}

final class GlobalDecl {
    var name: String
    var mutable: Bool
    var type: TypeExpr?
    var value: Expr
    var range: SourceRange
    var nameRange: SourceRange
    init(name: String, mutable: Bool, type: TypeExpr?, value: Expr, range: SourceRange, nameRange: SourceRange) {
        self.name = name; self.mutable = mutable; self.type = type; self.value = value
        self.range = range; self.nameRange = nameRange
    }
}

enum Item {
    case fn(FnDecl)
    case structDecl(StructDecl)
    case enumDecl(EnumDecl)
    case global(GlobalDecl)
}

final class Module {
    var items: [Item] = []
    var diagnostics: [Diagnostic] = []
}
