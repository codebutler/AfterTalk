// AppleScriptAST.swift
// AppleScriptEngine
//
// Abstract Syntax Tree (AST) representation for the pure-Swift AppleScript parser
// and interpreter.
//
// Authoritative references:
// - *AppleScript Language Guide: English Dialect* (Apple Computer, 1993/1999),
//   Ch. 4 ("Expressions"), Ch. 5 ("References"), Ch. 7 ("Control Statements"),
//   Ch. 8 ("Handlers").
// - *Inside Macintosh: Interapplication Communication* (1993), Ch. 6 ("Object Specifier Records").

/// A parsed AppleScript program containing top-level statements and handler declarations.
public struct AppleScriptProgram: Equatable, Sendable {
    /// Ordered top-level statements and handler declarations.
    public let statements: [AppleScriptStatement]
    /// The `tell application` blocks, apart from those inside a block that could not be parsed yet.
    let tells: [AppleScriptTellBlock]

    /// Create a parsed program.
    init(statements: [AppleScriptStatement], tells: [AppleScriptTellBlock]) {
        self.statements = statements
        self.tells = tells
    }

    /// Where the parser met words that it doesn't know, inside `tell application` blocks. They can be commands of the
    /// program or mistakes: that is checked with the program's dictionary before the script starts to run.
    public var uncheckedLocations: [AppleScriptSourceLocation] {
        tells.compactMap(\.failure?.location)
    }

    /// Says for a syntax check which lines could not be checked, or `nil` if all were.
    public var uncheckedNote: String? {
        let lines = Array(Set(uncheckedLocations.map(\.line))).sorted().map(String.init)
        guard !lines.isEmpty else { return nil }
        return "From line \(lines.joined(separator: ", ")) on, commands are checked with the program's dictionary when the script runs"
    }

    /// Two programs are equal if their statements are, and the places that are still open.
    public static func == (left: Self, right: Self) -> Bool {
        left.statements == right.statements && left.uncheckedLocations == right.uncheckedLocations
    }
}

/// Target specification inside a `tell` block or single-line `tell ... to ...` statement.
public indirect enum TellTargetExpr: Equatable, Sendable {
    /// `tell application "<app>" [of machine "<host>" [of zone "<zone>"]]`
    /// Also supports `tell application "eppc://[user:pass@]host[:port]/AppName"`.
    case application(
        name: AppleScriptExpr,
        machine: AppleScriptExpr?,
        zone: AppleScriptExpr?
    )
    /// `tell <objectSpecifierOrExpression>` (e.g. `tell folder "Documents" of startup disk`, `tell front window`).
    case object(AppleScriptExpr)
}

/// Assignable destination for `set <target> to <value>` and `copy <value> to <target>`.
public indirect enum AppleScriptLValue: Equatable, Sendable {
    /// Local or top-level variable identifier (`set x to 42`).
    case variable(String)
    /// Indexed element of a local list (`set item 2 of myList to "b"`).
    case listElement(listVar: String, index: AppleScriptExpr)
    /// Property of a local record or remote object specifier (`set name of window 1 to "Docs"`).
    case objectReference(ObjectRefNode)
}

/// Iteration modes for AppleScript `repeat` statements (*AppleScript Language Guide*, Ch. 7).
public enum RepeatKind: Equatable, Sendable {
    /// `repeat ... end repeat` (infinite until `exit repeat` or `return`).
    case forever
    /// `repeat <count> times ... end repeat`.
    case times(AppleScriptExpr)
    /// `repeat while <condition> ... end repeat`.
    case whileCondition(AppleScriptExpr)
    /// `repeat until <condition> ... end repeat`.
    case untilCondition(AppleScriptExpr)
    /// `repeat with <var> from <start> to <stop> [by <step>] ... end repeat`.
    case withRange(variable: String, from: AppleScriptExpr, to: AppleScriptExpr, by: AppleScriptExpr?)
    /// `repeat with <var> in <list> ... end repeat`.
    case withIn(variable: String, list: AppleScriptExpr)
}

/// Single branch in an `if ... then ... else if ...` chain.
public struct IfBranch: Equatable, Sendable {
    /// Boolean condition expression.
    public let condition: AppleScriptExpr
    /// Statements executed when `condition` evaluates to `true`.
    public let body: [AppleScriptStatement]

    public init(condition: AppleScriptExpr, body: [AppleScriptStatement]) {
        self.condition = condition
        self.body = body
    }
}

/// Top-level and block-scoped AppleScript statements.
public indirect enum AppleScriptStatement: Equatable, Sendable {
    /// `tell <target> ... end tell` or `tell <target> to <stmt>`.
    case tell(target: TellTargetExpr, body: [AppleScriptStatement], location: AppleScriptSourceLocation)
    /// `set <target> to <value>`.
    case set(target: AppleScriptLValue, value: AppleScriptExpr, location: AppleScriptSourceLocation)
    /// `copy <value> to <target>` (deep value copy in AppleScript semantics).
    case copy(value: AppleScriptExpr, target: AppleScriptLValue, location: AppleScriptSourceLocation)
    /// `if <cond> then ... [else if ...] [else ...] end if`.
    case ifStatement(branches: [IfBranch], elseBody: [AppleScriptStatement]?, location: AppleScriptSourceLocation)
    /// `repeat ... end repeat`.
    case repeatLoop(kind: RepeatKind, body: [AppleScriptStatement], location: AppleScriptSourceLocation)
    /// `exit repeat`.
    case exitRepeat(location: AppleScriptSourceLocation)
    /// `try ... [on error [errMsg] [number errNum] ...] end try`.
    case tryStatement(
        body: [AppleScriptStatement],
        errorMessageVar: String?,
        errorNumberVar: String?,
        handlerBody: [AppleScriptStatement]?,
        location: AppleScriptSourceLocation
    )
    /// User-defined handler declaration: `on <name>(<params...>) ... end [<name>]`.
    case handlerDecl(name: String, parameters: [String], body: [AppleScriptStatement], location: AppleScriptSourceLocation)
    /// `return [<expr>]`.
    case returnStatement(value: AppleScriptExpr?, location: AppleScriptSourceLocation)
    /// `delay <seconds>`.
    case delay(seconds: AppleScriptExpr, location: AppleScriptSourceLocation)
    /// `log <expr>`.
    case log(value: AppleScriptExpr, location: AppleScriptSourceLocation)
    /// `error [<message>] [number <num>]`.
    case errorStatement(message: AppleScriptExpr?, number: AppleScriptExpr?, location: AppleScriptSourceLocation)
    /// `global <name>[, <name>...]`: later assignments to these names use the script-wide variable
    /// (*AppleScript Language Guide*, Ch. 8, "Scope of Script Variables and Properties").
    case globalDeclaration(names: [String], location: AppleScriptSourceLocation)
    /// `local <name>[, <name>...]`: these names stay private to the enclosing handler (same section).
    case localDeclaration(names: [String], location: AppleScriptSourceLocation)
    /// Standalone expression or verb command (`empty trash`, `activate`, `open file "ReadMe"`).
    case expression(AppleScriptExpr, location: AppleScriptSourceLocation)
}

/// Unary prefix operators.
public enum AppleScriptUnaryOp: String, Equatable, Sendable {
    /// Numeric negation (`-x`).
    case negate = "-"
    /// Logical negation (`not x`).
    case logicalNot = "not"
}

/// Binary infix operators (*AppleScript Language Guide*, Ch. 4).
public enum AppleScriptBinaryOp: String, Equatable, Sendable {
    // Arithmetic
    case add = "+"
    case subtract = "-"
    case multiply = "*"
    case divide = "/"
    case intDivide = "div"
    case modulo = "mod"
    case power = "^"
    // String / List / Record concatenation
    case concatenate = "&"
    // Comparisons
    case equal = "="
    case notEqual = "≠"
    case less = "<"
    case lessEqual = "<="
    case greater = ">"
    case greaterEqual = ">="
    case contains = "contains"
    case doesNotContain = "does not contain"
    case startsWith = "starts with"
    case endsWith = "ends with"
    case isIn = "is in"
    case isNotIn = "is not in"
    // Logical
    case logicalAnd = "and"
    case logicalOr = "or"
}

/// Ordinal element selectors (`AEObjects.h` `typeAbsoluteOrdinal = 'abso'`).
public enum AppleScriptOrdinalForm: String, Equatable, Sendable {
    case first
    case second
    case third
    case fourth
    case fifth
    case sixth
    case seventh
    case eighth
    case ninth
    case tenth
    case last
    case middle
    case some
    case every
}

/// Predicate AST inside a `whose` / `where` filter clause (`formTest = 'test'`,
/// *Inside Macintosh: IAC*, Ch. 6 pp. 6-18–6-25).
public indirect enum WhosePredicate: Equatable, Sendable {
    /// Comparison test (`'cmpd'`): e.g. `name contains "Read"` or `local volume is true`.
    case comparison(left: AppleScriptExpr, op: AppleScriptBinaryOp, right: AppleScriptExpr)
    /// Logical conjunction (`'logi'` `'AND '`).
    case logicalAnd(WhosePredicate, WhosePredicate)
    /// Logical disjunction (`'logi'` `'OR  '`).
    case logicalOr(WhosePredicate, WhosePredicate)
    /// Logical negation (`'logi'` `'NOT '`).
    case logicalNot(WhosePredicate)
}

/// Nested Apple Event Object Specifier AST (`typeObjectSpecifier = 'obj '`).
///
/// Represents chains such as:
/// - `name of every disk` -> `.property("name", of: .elementOrdinal("disk", .every, of: .root))`
/// - `file "ReadMe" of folder "Documents" of startup disk`
/// - `first window whose visible is true`
public indirect enum ObjectRefNode: Equatable, Sendable {
    /// Implicit container root (`typeNull` -> current `tell` target).
    case root
    /// Explicit container expression (e.g. variable holding an `'obj '` specifier or list/record).
    case containerExpr(AppleScriptExpr)
    /// Named property of a container (`formPropertyID = 'prop'`).
    case property(name: String, of: ObjectRefNode)
    /// 1-based indexed element (`formAbsolutePosition = 'indx'`, `.int32(index)`).
    case elementIndex(className: String, index: AppleScriptExpr, of: ObjectRefNode)
    /// Ordinal element (`formAbsolutePosition = 'indx'`, `'abso'` or numeric 2..10).
    case elementOrdinal(className: String, ordinal: AppleScriptOrdinalForm, of: ObjectRefNode)
    /// Named element (`formName = 'name'`, `.text(name)`).
    case elementName(className: String, name: AppleScriptExpr, of: ObjectRefNode)
    /// Unique ID element (`formUniqueID = 'ID  '`).
    case elementID(className: String, id: AppleScriptExpr, of: ObjectRefNode)
    /// Range of elements (`formRange = 'rang'`, `items 1 thru 3 of ...`).
    case elementRange(className: String, from: AppleScriptExpr, to: AppleScriptExpr, of: ObjectRefNode)
    /// Filtered element specifier (`formTest = 'test'`, `whose <predicate>`).
    case filtered(base: ObjectRefNode, predicate: WhosePredicate)

    /// True when this node selects elements (not a singular property or root) and may therefore
    /// accept a `whose` / `where` filter clause (`formTest = 'test'`). A filtered node takes no second one.
    public var isElementCollection: Bool {
        switch self {
        case .elementOrdinal, .elementIndex, .elementName, .elementID, .elementRange:
            return true
        case .root, .containerExpr, .property, .filtered:
            return false
        }
    }
}

/// Labeled parameter pair on an AppleScript command invocation (e.g. `saving no`, `to folder "Backup"`).
public struct CommandParameter: Equatable, Sendable {
    /// Preposition or parameter label (e.g. `"saving"`, `"to"`, `"at"`, `"with properties"`).
    public let label: String
    /// Evaluated argument expression.
    public let value: AppleScriptExpr

    public init(label: String, value: AppleScriptExpr) {
        self.label = label
        self.value = value
    }
}

/// AppleScript expression AST.
public indirect enum AppleScriptExpr: Equatable, Sendable {
    case integer(Int64)
    case real(Double)
    case string(String)
    case boolean(Bool)
    case null
    case missingValue
    case list([AppleScriptExpr])
    case record([(key: String, value: AppleScriptExpr)])
    /// Variable reference or target-context bare property/enumerator (resolved dynamically against scope & active `'aete'`).
    case identifier(String, location: AppleScriptSourceLocation)
    /// Raw chevron code literal (`«class cdis»`).
    case rawChevron(String, location: AppleScriptSourceLocation)
    /// Unary prefix expression (`-x`, `not flag`).
    case unary(op: AppleScriptUnaryOp, operand: AppleScriptExpr, location: AppleScriptSourceLocation)
    /// Binary infix expression.
    case binary(op: AppleScriptBinaryOp, left: AppleScriptExpr, right: AppleScriptExpr, location: AppleScriptSourceLocation)
    /// Type coercion (`expr as string`, `expr as integer`, `expr as list`).
    case coerce(expr: AppleScriptExpr, typeName: String, location: AppleScriptSourceLocation)
    /// Handler / function call (`foo(a, b)` or `my foo(a, b)`).
    case handlerCall(name: String, arguments: [AppleScriptExpr], location: AppleScriptSourceLocation)
    /// Object specifier chain (`name of every disk`, `file "ReadMe" of folder "Documents" of startup disk`).
    case objectRef(ObjectRefNode, location: AppleScriptSourceLocation)
    /// Explicit `get <expr>` force-evaluation / `core/getd`.
    case getExpr(AppleScriptExpr, location: AppleScriptSourceLocation)
    /// `count [of] <expr>` or `count <class> [of <container>]` (`core/cnte` or local length).
    case countExpr(elementClass: String?, target: AppleScriptExpr, location: AppleScriptSourceLocation)
    /// `exists <expr>` (`core/doex`).
    case existsExpr(AppleScriptExpr, location: AppleScriptSourceLocation)
    /// Live `'aete'` verb command invocation (`restart`, `shut down`, `empty trash`, `open file "x"`, `quit saving no`, etc.).
    case command(
        verb: String,
        directObject: AppleScriptExpr?,
        parameters: [CommandParameter],
        location: AppleScriptSourceLocation
    )
    /// A value that already exists. The interpreter puts it in the place of an expression that must not run
    /// twice; the parser never makes one.
    case evaluated(AppleScriptValue)

    public static func == (lhs: AppleScriptExpr, rhs: AppleScriptExpr) -> Bool {
        switch (lhs, rhs) {
        case (.integer(let a), .integer(let b)): return a == b
        case (.real(let a), .real(let b)): return a == b
        case (.string(let a), .string(let b)): return a == b
        case (.boolean(let a), .boolean(let b)): return a == b
        case (.null, .null): return true
        case (.missingValue, .missingValue): return true
        case (.list(let a), .list(let b)): return a == b
        case (.record(let a), .record(let b)):
            guard a.count == b.count else { return false }
            return zip(a, b).allSatisfy { $0.key == $1.key && $0.value == $1.value }
        case (.identifier(let a, let la), .identifier(let b, let lb)): return a == b && la == lb
        case (.rawChevron(let a, let la), .rawChevron(let b, let lb)): return a == b && la == lb
        case (.unary(let oa, let xa, let la), .unary(let ob, let xb, let lb)): return oa == ob && xa == xb && la == lb
        case (.binary(let oa, let l1, let r1, let la), .binary(let ob, let l2, let r2, let lb)):
            return oa == ob && l1 == l2 && r1 == r2 && la == lb
        case (.coerce(let ea, let ta, let la), .coerce(let eb, let tb, let lb)):
            return ea == eb && ta == tb && la == lb
        case (.handlerCall(let na, let aa, let la), .handlerCall(let nb, let ab, let lb)):
            return na == nb && aa == ab && la == lb
        case (.objectRef(let ra, let la), .objectRef(let rb, let lb)): return ra == rb && la == lb
        case (.getExpr(let ea, let la), .getExpr(let eb, let lb)): return ea == eb && la == lb
        case (.countExpr(let ca, let ta, let la), .countExpr(let cb, let tb, let lb)):
            return ca == cb && ta == tb && la == lb
        case (.existsExpr(let ea, let la), .existsExpr(let eb, let lb)): return ea == eb && la == lb
        case (.command(let va, let da, let pa, let la), .command(let vb, let db, let pb, let lb)):
            return va == vb && da == db && pa == pb && la == lb
        case (.evaluated(let a), .evaluated(let b)): return a == b
        default:
            return false
        }
    }
}
