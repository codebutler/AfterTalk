// AppleScriptParser.swift
// AppleScriptEngine
//
// Recursive-descent parser for Classic Mac OS English-dialect AppleScript.
//
// Authoritative references:
// - *AppleScript Language Guide: English Dialect* (Apple Computer, 1993/1999),
//   Ch. 4–8 (Expressions, Object Specifiers, Control Statements, Handlers).
// - *Inside Macintosh: Interapplication Communication* (1993), Ch. 6 (Object Specifiers).

/// Recursive-descent parser translating ``AppleScriptToken`` streams into an ``AppleScriptProgram`` AST.
public struct AppleScriptParser: Sendable {
    private let tokens: [AppleScriptToken]
    private var cursor: Int = 0
    /// Combined cost of the constructs open around the cursor, limited by ``maxNestingCost``.
    private var nestingCost = 0
    /// Operators read so far in the innermost open expression.
    private var operatorCount = 0
    /// Tallest chain of operators in any finished subexpression of the innermost open expression.
    private var nestedOperatorHeight = 0
    /// How many `repeat` loops of the current handler surround the statement being parsed. `exit repeat`
    /// is only valid inside one (*AppleScript Language Guide*, "exit").
    private var loopDepth = 0
    /// Whether `in` at this place names a parameter of the command being parsed, as in
    /// `save document 1 in file "Copy"`. Everywhere else `in` is another word for `of`.
    private var inNamesParameter = false
    /// Whether a limit on nesting or operators ended the parsing. Knowing the program's commands can't change that.
    private var hasHitLimit = false

    /// The names and commands that the script can use.
    ///
    /// They are boxed to take only one word here: an unoptimized build copies the parser into its stack frames many
    /// times, so each word more lowers the nesting that fits on a small stack.
    private var names: NamesBox

    private struct Names: Sendable {
        /// Lowercase names of the handlers that the script defines.
        let handlers: Set<String>
        /// Lowercase names of the variables that the script sets and, inside a handler, of its parameters, without the
        /// ones that are also properties.
        var variables: Set<String>
        /// The commands of the program that the `tell` block being parsed is for, once they are known.
        var commands: AppleScriptProgramCommands?
        /// The parameter names of the program's command being parsed.
        var parameterNames: [AppleScriptProgramCommands.Parameter] = []
        /// A command that was parsed already and is the first operand of the expression to parse.
        var firstOperand: AppleScriptExpr?
        /// Whether the parser is in a `tell application` block.
        var isInProgram = false
        /// The `tell application` blocks parsed so far.
        var tells: [AppleScriptTellBlock] = []
    }

    private indirect enum NamesBox: Sendable {
        case names(Names)

        var value: Names {
            get { switch self { case .names(let names): names } }
            set { self = .names(newValue) }
        }
    }

    private var handlerNames: Set<String> { names.value.handlers }

    private var variableNames: Set<String> {
        get { names.value.variables }
        set { names.value.variables = newValue }
    }

    private var programCommands: AppleScriptProgramCommands? {
        get { names.value.commands }
        set { names.value.commands = newValue }
    }

    private var parameterNames: [AppleScriptProgramCommands.Parameter] {
        get { names.value.parameterNames }
        set { names.value.parameterNames = newValue }
    }

    private var tells: [AppleScriptTellBlock] {
        get { names.value.tells }
        set { names.value.tells = newValue }
    }

    /// Limit on constructs that enclose one another.
    ///
    /// The parser calls itself for each of them, so without a limit a script of a few hundred `(` can
    /// overflow the stack and end the process. A block, or a repeated prefix such as `not not` or
    /// `name of file of folder of`, costs 1. A whole expression in parentheses, a list, a record, or
    /// handler arguments costs ``expressionCost``, because it uses about four times as much stack. That
    /// allows about 60 nested blocks or 14 nested brackets.
    ///
    /// This is an engineering limit, not a documented AppleScript one. It keeps the deepest accepted
    /// script within 80 % of the 512 KB stack of a secondary thread in an unoptimized build (measured on
    /// x86-64: 6.6 KB per block, 23 KB per bracket), and hand-written scripts stay far below it.
    static let maxNestingCost = 64
    private static let expressionCost = 4

    /// Most binary operators and possessive `'s` steps that may be stacked in one expression.
    ///
    /// `a & b & c` is read in a loop but produces a tree one level taller per operator, and releasing or
    /// comparing that tree calls itself once per level. 500 is far more than a readable statement holds;
    /// items of a list are counted separately, so long lists of short expressions are not affected.
    static let maxOperatorHeight = 500

    /// Parse `source` directly into an ``AppleScriptProgram``.
    public static func parse(_ source: String) throws -> AppleScriptProgram {
        let tokens = try AppleScriptLexer.tokenize(source)
        var parser = AppleScriptParser(tokens: tokens)
        return try parser.parseProgram()
    }

    /// Check syntax of `source`, returning either the parsed program or a structured ``AppleScriptError``
    /// with line and column coordinates (used by the Script Editor's **Check Syntax** button).
    public static func checkSyntax(_ source: String) -> Result<AppleScriptProgram, AppleScriptError> {
        do {
            return .success(try parse(source))
        } catch let error as AppleScriptError {
            return .failure(error)
        } catch {
            return .failure(.runtimeError(message: String(describing: error)))
        }
    }

    private init(tokens: [AppleScriptToken]) {
        self.tokens = tokens
        self.names = .names(Names(
            handlers: Self.definedHandlers(in: tokens), variables: Self.assignedVariables(in: tokens)
        ))
    }

    /// Finds the variables of `set <name> to`, `repeat with <name>` and `copy … to <name>`.
    private static func assignedVariables(in tokens: [AppleScriptToken]) -> Set<String> {
        var names: Set<String> = []
        func word(_ index: Int) -> String? { tokens.indices.contains(index) ? tokens[index].lowercasedWord : nil }
        for index in tokens.indices {
            guard let name = word(index), index > tokens.startIndex else { continue }
            let isSet = word(index - 1) == "set" && word(index + 1) == "to"
            let isLoop = word(index - 1) == "with" && word(index - 2) == "repeat"
            let endsStatement = index + 1 == tokens.endIndex || [.newline, .eof].contains(tokens[index + 1].kind)
            let isCopy = word(index - 1) == "to" && endsStatement
            if isSet || isLoop || isCopy { names.insert(name) }
        }
        return usableAsVariables(names)
    }

    /// `names` without those that mean something else in an expression.
    private static func usableAsVariables(_ names: Set<String>) -> Set<String> {
        let resolver = AppleScriptTermResolver()
        // `length of` and `count of` are expressions, whatever variables there are.
        return names.subtracting(["length", "count"]).filter { resolver.resolvePropertyCode(named: $0) == nil }
    }

    /// Finds every `on <name>` at the start of a statement, because a handler may be called above its
    /// declaration.
    private static func definedHandlers(in tokens: [AppleScriptToken]) -> Set<String> {
        var names: Set<String> = []
        for index in tokens.indices.dropLast() where tokens[index].lowercasedWord == "on" {
            guard index == tokens.startIndex || tokens[index - 1].kind == .newline,
                  let name = tokens[index + 1].lowercasedWord, name != "error" else { continue }
            names.insert(name)
        }
        return names
    }

    // MARK: - Token Cursor Helpers

    /// Runs `body` one nesting level deeper, or throws a parse error past ``maxNestingCost``.
    private mutating func nested<Node>(cost: Int = 1, _ body: (inout AppleScriptParser) throws -> Node) throws -> Node {
        guard nestingCost + cost <= Self.maxNestingCost else {
            hasHitLimit = true
            throw AppleScriptError.parseError(
                message: "Script is nested too deeply",
                location: current.location
            )
        }
        nestingCost += cost
        defer { nestingCost -= cost }
        return try body(&self)
    }

    /// Counts one operator of the innermost open expression, or throws past ``maxOperatorHeight``.
    private mutating func countOperator() throws {
        operatorCount += 1
        try checkOperatorHeight()
    }

    private mutating func checkOperatorHeight() throws {
        guard operatorCount + nestedOperatorHeight <= Self.maxOperatorHeight else {
            hasHitLimit = true
            throw AppleScriptError.parseError(
                message: "Expression has too many operators (more than \(Self.maxOperatorHeight))",
                location: current.location
            )
        }
    }

    private var current: AppleScriptToken {
        cursor < tokens.count ? tokens[cursor] : tokens[tokens.count - 1]
    }

    private func peek(offset: Int = 1) -> AppleScriptToken {
        let idx = cursor + offset
        return idx < tokens.count ? tokens[idx] : tokens[tokens.count - 1]
    }

    @discardableResult
    private mutating func advance() -> AppleScriptToken {
        let tok = current
        if cursor < tokens.count - 1 {
            cursor += 1
        }
        return tok
    }

    private func isAtEnd() -> Bool {
        current.kind == .eof
    }

    private func isStatementTerminator() -> Bool {
        current.kind == .newline || current.kind == .eof
    }

    private mutating func skipNewlines() {
        while current.kind == .newline {
            advance()
        }
    }

    private func checkWord(_ word: String, offset: Int = 0) -> Bool {
        peek(offset: offset).lowercasedWord == word
    }

    @discardableResult
    private mutating func matchWord(_ word: String) -> Bool {
        if checkWord(word) {
            advance()
            return true
        }
        return false
    }

    private mutating func matchWords(_ words: [String]) -> Bool {
        for (i, w) in words.enumerated() {
            if !checkWord(w, offset: i) { return false }
        }
        for _ in words { advance() }
        return true
    }

    private mutating func expectWord(_ word: String, context: String) throws {
        guard matchWord(word) else {
            throw AppleScriptError.parseError(
                message: "Expected '\(word)' \(context)",
                location: current.location
            )
        }
    }

    private mutating func expectStatementEnd() throws {
        if current.kind == .newline {
            skipNewlines()
        } else if current.kind != .eof {
            throw AppleScriptError.parseError(
                message: "Unexpected token after statement",
                location: current.location
            )
        }
    }

    // MARK: - Program & Block Parsing

    private mutating func parseProgram() throws -> AppleScriptProgram {
        skipNewlines()
        var statements: [AppleScriptStatement] = []
        while !isAtEnd() {
            statements.append(try parseStatement())
            skipNewlines()
        }
        return AppleScriptProgram(statements: statements, tells: tells)
    }

    /// Parse statements until one of the terminating block keywords (`end`, `else`, `on error`).
    private mutating func parseBlock(stopWords: Set<String>) throws -> [AppleScriptStatement] {
        skipNewlines()
        var statements: [AppleScriptStatement] = []
        while !isAtEnd() {
            if let w = current.lowercasedWord, stopWords.contains(w) {
                break
            }
            statements.append(try parseStatement())
            skipNewlines()
        }
        return statements
    }

    // MARK: - Statements

    private mutating func parseStatement() throws -> AppleScriptStatement {
        operatorCount = 0
        nestedOperatorHeight = 0
        return try nested { try $0.parseStatementBody() }
    }

    private mutating func parseStatementBody() throws -> AppleScriptStatement {
        let loc = current.location

        if checkWord("tell") {
            return try parseTellStatement()
        }
        if checkWord("set") {
            return try parseSetStatement()
        }
        if checkWord("copy") {
            return try parseCopyStatement()
        }
        if checkWord("if") {
            return try parseIfStatement()
        }
        if checkWord("repeat") {
            return try parseRepeatStatement()
        }
        if checkWord("exit") && checkWord("repeat", offset: 1) {
            guard loopDepth > 0 else {
                throw AppleScriptError.parseError(message: "'exit repeat' used outside of a repeat loop.", location: loc)
            }
            advance(); advance()
            try expectStatementEnd()
            return .exitRepeat(location: loc)
        }
        if checkWord("try") {
            return try parseTryStatement()
        }
        if checkWord("on") {
            return try parseHandlerDecl()
        }
        if checkWord("return") {
            advance()
            if isStatementTerminator() {
                skipNewlines()
                return .returnStatement(value: nil, location: loc)
            }
            let val = try parseExpression()
            try expectStatementEnd()
            return .returnStatement(value: val, location: loc)
        }
        if checkWord("delay") {
            advance()
            let secs = try parseExpression()
            try expectStatementEnd()
            return .delay(seconds: secs, location: loc)
        }
        if checkWord("log") {
            advance()
            let val = try parseExpression()
            try expectStatementEnd()
            return .log(value: val, location: loc)
        }
        if checkWord("error") {
            return try parseErrorStatement()
        }

        if checkWord("global") || checkWord("local") {
            let isGlobal = checkWord("global")
            advance()
            let names = try parseDeclaredNames()
            try expectStatementEnd()
            return isGlobal
                ? .globalDeclaration(names: names, location: loc)
                : .localDeclaration(names: names, location: loc)
        }

        // Expression or command invocation statement
        let expr = try parseStatementExpression()
        try checkLoneWord(expr)
        try expectStatementEnd()
        return .expression(expr, location: loc)
    }

    /// Refuses a statement of one word that means nothing, such as the misspelled command `disconect`.
    ///
    /// It would be read as a variable and fail only when the script gets there, after the commands before it. Without
    /// the program's dictionary the word may be one of its commands, and the error makes the block wait for that.
    private func checkLoneWord(_ expr: AppleScriptExpr) throws {
        guard case .identifier(let word, let location) = expr, names.value.isInProgram else { return }
        let name = word.lowercased()
        let builtin = Self.builtinTerms
        guard !name.hasPrefix("|"), !Self.languageConstants.contains(name),
              !variableNames.contains(name), !variableNames.contains("|\(name)|"), programCommands?.hasTerm(name) != true,
              builtin.resolvePropertyCode(named: name) == nil, builtin.resolveClassCode(named: name) == nil,
              builtin.resolveEnumeratorCode(named: name) == nil, builtin.resolveVerb(named: name) == nil else { return }
        // A variable can also come from a declaration, a list, a handler or an `on error`. So any use that is not a
        // statement of its own counts.
        func endsLine(_ index: Int) -> Bool {
            !tokens.indices.contains(index) || tokens[index].kind == .newline || tokens[index].kind == .eof
        }
        let isUsed = tokens.indices.contains { index in
            tokens[index].lowercasedWord == name && !(endsLine(index - 1) && endsLine(index + 1)) && index != cursor - 1
        }
        guard !isUsed else { return }
        throw AppleScriptError.parseError(message: "'\(word)' is not a command or a variable", location: location)
    }

    private static let builtinTerms = AppleScriptTermResolver()

    /// Words that ``AppleScriptInterpreter`` knows without a program.
    private static let languageConstants: Set<String> = ["linefeed", "tab", "space", "quote", "result", "it", "return"]

    /// Parses the comma-separated variable names of a `global` or `local` declaration.
    private mutating func parseDeclaredNames() throws -> [String] {
        var names: [String] = []
        while true {
            guard case .word(let name) = current.kind else {
                throw AppleScriptError.parseError(
                    message: "Expected variable name in declaration",
                    location: current.location
                )
            }
            names.append(AppleScriptToken.bareName(name))
            advance()
            guard current.kind == .comma else { return names }
            advance()
        }
    }

    // MARK: - `tell` Statement

    private mutating func parseTellStatement() throws -> AppleScriptStatement {
        let loc = current.location
        advance() // 'tell'
        let target = try parseTellTarget()
        // Single-line form: `tell application "Finder" to empty trash`
        let isSingleLine = matchWord("to")
        if !isSingleLine { try expectStatementEnd() }
        guard case .application = target else {
            return .tell(target: target, body: try parseTellBody(isSingleLine: isSingleLine), location: loc)
        }
        return .tell(
            target: target, body: try parseProgramTellBody(target, at: loc, isSingleLine: isSingleLine), location: loc
        )
    }

    /// Parses `application "<name>" [of machine "<host>" [of zone "<zone>"]]`, or an object.
    private mutating func parseTellTarget() throws -> TellTargetExpr {
        if matchWord("application") || matchWord("app") {
            let appExpr = try parsePrimary()
            var machineExpr: AppleScriptExpr?
            var zoneExpr: AppleScriptExpr?

            // Parse optional `of machine "<host>" [of zone "<zone>"]`
            if (checkWord("of") || checkWord("on")) && checkWord("machine", offset: 1) {
                advance(); advance()
                machineExpr = try parsePrimary()
                if (checkWord("of") || checkWord("in")) && checkWord("zone", offset: 1) {
                    advance(); advance()
                    zoneExpr = try parsePrimary()
                }
            }
            return .application(name: appExpr, machine: machineExpr, zone: zoneExpr)
        }
        return .object(try parseExpression(stopAtTo: true))
    }

    // Blocks inside each other repeat the stack frames of the functions between here and `parseTellBody`, so these
    // leave other work to functions of their own.

    /// Parses the body of a `tell application` block, or skips it if it has unknown words, and notes the block.
    private mutating func parseProgramTellBody(
        _ target: TellTargetExpr, at loc: AppleScriptSourceLocation, isSingleLine: Bool
    ) throws -> [AppleScriptStatement] {
        let start = AppleScriptParserState(self)
        programCommands = nil
        names.value.isInProgram = true
        defer {
            programCommands = start.parser.programCommands
            names.value.isInProgram = start.parser.names.value.isInProgram
        }
        do {
            let body = try parseTellBody(isSingleLine: isSingleLine)
            addTell(target, at: loc, isSingleLine: isSingleLine, start: start, failure: nil)
            return body
        } catch let error as AppleScriptError where !hasHitLimit {
            try addTell(target, at: loc, isSingleLine: isSingleLine, start: start, skippingAfter: error)
            return []
        }
    }

    private mutating func addTell(
        _ target: TellTargetExpr, at location: AppleScriptSourceLocation, isSingleLine: Bool,
        start: AppleScriptParserState, failure: AppleScriptError?
    ) {
        tells.append(AppleScriptTellBlock(
            target: target, location: location, failure: failure, isSingleLine: isSingleLine, start: start
        ))
    }

    /// Goes back to the start of a block that could not be parsed, and skips it. The block may use commands of the
    /// program, which are only known from its dictionary.
    private mutating func addTell(
        _ target: TellTargetExpr, at location: AppleScriptSourceLocation, isSingleLine: Bool,
        start: AppleScriptParserState, skippingAfter error: AppleScriptError
    ) throws {
        // Without the blocks inside it, which are found again when it is parsed.
        tells.removeLast(tells.count - start.tellCount)
        cursor = start.parser.cursor
        loopDepth = start.parser.loopDepth
        nestingCost = start.parser.nestingCost
        variableNames = start.parser.variableNames
        parameterNames = start.parser.parameterNames
        inNamesParameter = start.parser.inNamesParameter
        names.value.firstOperand = nil
        guard try skipTellBody(isSingleLine: isSingleLine) else { throw error }
        addTell(target, at: location, isSingleLine: isSingleLine, start: start, failure: error)
    }

    /// This parser as a block keeps it, without the blocks found so far, or each would hold on to all before it.
    fileprivate func withoutTells() -> (parser: AppleScriptParser, tellCount: Int) {
        var copy = self
        copy.tells = []
        return (copy, tells.count)
    }

    /// Parses what follows `tell <target> to`, or the lines up to `end tell`.
    private mutating func parseTellBody(isSingleLine: Bool) throws -> [AppleScriptStatement] {
        if isSingleLine { return [try parseStatement()] }
        let body = try parseBlock(stopWords: ["end"])
        try expectWord("end", context: "to close 'tell' block")
        _ = matchWord("tell")
        try expectStatementEnd()
        return body
    }

    /// Moves behind the body of a `tell`, going only by the words that open and close blocks.
    /// Returns whether there is an end. An `end` with the word of another block is a mistake that no dictionary
    /// can explain, so it is reported.
    private mutating func skipTellBody(isSingleLine: Bool) throws -> Bool {
        var open = isSingleLine ? [] : ["tell"]
        skipNewlines()
        while !isAtEnd() {
            if checkWord("end"), let block = open.popLast() {
                advance()
                // The word is optional, and after a handler the parser takes any name.
                if block == "on", case .word = current.kind { advance() } else { matchWord(block) }
                guard isStatementTerminator() else {
                    throw AppleScriptError.parseError(
                        message: block == "on" ? "Expected a new line after the end of the handler"
                            : "Expected 'end \(block)' to close '\(block)' block",
                        location: current.location
                    )
                }
            } else if let block = blockOpenedByLine() {
                open.append(block)
            }
            while !isStatementTerminator() { advance() }
            skipNewlines()
            if open.isEmpty { return true }
        }
        return false
    }

    /// The first word of the block that the line at the cursor starts and that an `end` closes, if it does.
    private func blockOpenedByLine() -> String? {
        var start = cursor
        while true {
            let line = tokens[start...].prefix { $0.kind != .newline && $0.kind != .eof }
            switch tokens[start].lowercasedWord {
            case "repeat": return "repeat"
            case "try": return "try"
            case "on": return line.dropFirst().first?.lowercasedWord == "error" ? nil : "on"
            case "if":
                // `if … then <statement>`, where the statement can open a block itself.
                guard let then = line.firstIndex(where: { $0.lowercasedWord == "then" }) else { return nil }
                guard then + 1 < line.endIndex else { return "if" }
                start = then + 1
            case "tell":
                // `tell … to <statement>`, where the statement can open a block itself.
                guard let to = line.firstIndex(where: { $0.lowercasedWord == "to" }), to + 1 < line.endIndex else { return "tell" }
                start = to + 1
            default: return nil
            }
        }
    }

    /// Parses the body of a `tell application` block again, now with the commands of that program.
    mutating func parseTellBody(
        isSingleLine: Bool, commands: AppleScriptProgramCommands
    ) throws -> (body: [AppleScriptStatement], tells: [AppleScriptTellBlock]) {
        programCommands = commands
        names.value.isInProgram = true
        tells = []
        return (try parseTellBody(isSingleLine: isSingleLine), tells)
    }

    // MARK: - `set` / `copy` Statements

    private mutating func parseSetStatement() throws -> AppleScriptStatement {
        let loc = current.location
        advance() // 'set'

        // Parse LValue up to `to`
        let lvalue = try parseLValue(stopAtTo: true)
        try expectWord("to", context: "in 'set' statement")
        let value = try parseStatementExpression()
        try expectStatementEnd()
        return .set(target: lvalue, value: value, location: loc)
    }

    private mutating func parseCopyStatement() throws -> AppleScriptStatement {
        let loc = current.location
        advance() // 'copy'
        let value = try parseExpression(stopAtTo: true)
        try expectWord("to", context: "in 'copy' statement")
        let lvalue = try parseLValue(stopAtTo: false)
        try expectStatementEnd()
        return .copy(value: value, target: lvalue, location: loc)
    }

    private mutating func parseLValue(stopAtTo: Bool) throws -> AppleScriptLValue {
        // Check `item <index> of <listVar>`
        if checkWord("item") {
            let saved = cursor
            // A bare variable first: as a longer expression, `i of myList` is the property `i`.
            let forms: [(inout Self) throws -> AppleScriptExpr] = [
                { try $0.parseSimpleIndex() },
                { try $0.parseAsCoercion(stopAtTo: false, stopAtPrepositions: false) },
            ]
            for parsesIndex in forms {
                advance() // item
                if let idxExpr = try? parsesIndex(&self), matchWord("of"), case .word(let varName) = current.kind,
                   (stopAtTo ? checkWord("to", offset: 1) : (peek(offset: 1).kind == .newline || peek(offset: 1).kind == .eof)) {
                    advance()
                    return .listElement(listVar: varName, index: idxExpr)
                }
                cursor = saved
            }
        }

        let expr = try parseExpression(stopAtTo: stopAtTo)
        switch expr {
        case .identifier(let name, _):
            return .variable(name)
        case .objectRef(let ref, _):
            return .objectReference(ref)
        default:
            throw AppleScriptError.parseError(
                message: "Invalid assignment target in 'set'/'copy'",
                location: current.location
            )
        }
    }

    /// A literal, variable or parenthesized expression, optionally negated, without a following `of`.
    private mutating func parseSimpleIndex() throws -> AppleScriptExpr {
        let loc = current.location
        guard current.kind == .minus else { return try parsePrimary() }
        advance()
        return .unary(op: .negate, operand: try parsePrimary(), location: loc)
    }

    // MARK: - `if` Statement

    private mutating func parseIfStatement() throws -> AppleScriptStatement {
        let loc = current.location
        advance() // 'if'
        let condition = try parseExpression()
        try expectWord("then", context: "after 'if' condition")

        // Single-line form: `if x > 0 then return x`
        if !isStatementTerminator() {
            let singleStmt = try parseStatement()
            return .ifStatement(
                branches: [IfBranch(condition: condition, body: [singleStmt])],
                elseBody: nil,
                location: loc
            )
        }

        // Multi-line form
        skipNewlines()
        var branches: [IfBranch] = []
        let firstBody = try parseBlock(stopWords: ["else", "end"])
        branches.append(IfBranch(condition: condition, body: firstBody))

        var elseBody: [AppleScriptStatement]?
        while matchWord("else") {
            if matchWord("if") {
                let elifCond = try parseExpression()
                try expectWord("then", context: "after 'else if' condition")
                try expectStatementEnd()
                let elifBody = try parseBlock(stopWords: ["else", "end"])
                branches.append(IfBranch(condition: elifCond, body: elifBody))
            } else {
                try expectStatementEnd()
                elseBody = try parseBlock(stopWords: ["end"])
                break
            }
        }

        try expectWord("end", context: "to close 'if' block")
        _ = matchWord("if")
        try expectStatementEnd()
        return .ifStatement(branches: branches, elseBody: elseBody, location: loc)
    }

    // MARK: - `repeat` Statement

    private mutating func parseRepeatStatement() throws -> AppleScriptStatement {
        let loc = current.location
        advance() // 'repeat'

        let kind: RepeatKind
        if isStatementTerminator() {
            kind = .forever
        } else if matchWord("while") {
            kind = .whileCondition(try parseExpression())
        } else if matchWord("until") {
            kind = .untilCondition(try parseExpression())
        } else if matchWord("with") {
            guard case .word(let varName) = current.kind else {
                throw AppleScriptError.parseError(
                    message: "Expected loop variable name after 'repeat with'",
                    location: current.location
                )
            }
            advance()
            if matchWord("from") {
                let fromExpr = try parseExpression(stopAtTo: true)
                try expectWord("to", context: "in 'repeat with ... from ... to'")
                let toExpr = try parseExpression()
                var byExpr: AppleScriptExpr?
                if matchWord("by") {
                    byExpr = try parseExpression()
                }
                kind = .withRange(variable: varName, from: fromExpr, to: toExpr, by: byExpr)
            } else if matchWord("in") {
                let listExpr = try parseExpression()
                kind = .withIn(variable: varName, list: listExpr)
            } else {
                throw AppleScriptError.parseError(
                    message: "Expected 'from' or 'in' after 'repeat with \(varName)'",
                    location: current.location
                )
            }
        } else {
            let countExpr = try parseExpression()
            try expectWord("times", context: "after 'repeat <count>'")
            kind = .times(countExpr)
        }

        try expectStatementEnd()
        loopDepth += 1
        let body = try parseBlock(stopWords: ["end"])
        loopDepth -= 1
        try expectWord("end", context: "to close 'repeat' block")
        _ = matchWord("repeat")
        try expectStatementEnd()
        return .repeatLoop(kind: kind, body: body, location: loc)
    }

    // MARK: - `try` / `on error` & `error` Statements

    private mutating func parseTryStatement() throws -> AppleScriptStatement {
        let loc = current.location
        advance() // 'try'
        try expectStatementEnd()

        let body = try parseBlock(stopWords: ["on", "end"])

        var errMsgVar: String?
        var errNumVar: String?
        var handlerBody: [AppleScriptStatement]?

        if checkWord("on") && checkWord("error", offset: 1) {
            advance(); advance() // 'on error'
            if !isStatementTerminator() && !checkWord("number") {
                if case .word(let msgName) = current.kind {
                    errMsgVar = msgName
                    advance()
                }
            }
            if matchWord("number") {
                if case .word(let numName) = current.kind {
                    errNumVar = numName
                    advance()
                }
            }
            try expectStatementEnd()
            handlerBody = try parseBlock(stopWords: ["end"])
        }

        try expectWord("end", context: "to close 'try' block")
        _ = matchWord("try")
        try expectStatementEnd()
        return .tryStatement(
            body: body,
            errorMessageVar: errMsgVar,
            errorNumberVar: errNumVar,
            handlerBody: handlerBody,
            location: loc
        )
    }

    private mutating func parseErrorStatement() throws -> AppleScriptStatement {
        let loc = current.location
        advance() // 'error'
        var msgExpr: AppleScriptExpr?
        var numExpr: AppleScriptExpr?

        if !isStatementTerminator() && !checkWord("number") {
            msgExpr = try parseExpression()
        }
        if matchWord("number") {
            numExpr = try parseExpression()
        }
        try expectStatementEnd()
        return .errorStatement(message: msgExpr, number: numExpr, location: loc)
    }

    // MARK: - Handler Declarations (`on foo(a, b) ... end foo`)

    private mutating func parseHandlerDecl() throws -> AppleScriptStatement {
        let loc = current.location
        advance() // 'on'
        guard case .word(let name) = current.kind else {
            throw AppleScriptError.parseError(
                message: "Expected handler name after 'on'",
                location: current.location
            )
        }
        advance()

        var params: [String] = []
        if current.kind == .lparen {
            advance()
            if current.kind != .rparen {
                while true {
                    guard case .word(let paramName) = current.kind else {
                        throw AppleScriptError.parseError(
                            message: "Expected parameter name in handler '\(name)'",
                            location: current.location
                        )
                    }
                    params.append(AppleScriptToken.bareName(paramName))
                    advance()
                    if current.kind == .comma {
                        advance()
                        continue
                    }
                    break
                }
            }
            guard current.kind == .rparen else {
                throw AppleScriptError.parseError(
                    message: "Expected ')' after parameters of handler '\(name)'",
                    location: current.location
                )
            }
            advance()
        } else if name.lowercased() == "run", case .word(let arguments) = current.kind {
            // `on run argv`: the arguments are one list, and the parentheses are left out.
            params.append(AppleScriptToken.bareName(arguments))
            advance()
        }

        try expectStatementEnd()
        // `exit repeat` in a handler cannot leave a loop around the call or the declaration.
        let outerLoopDepth = loopDepth
        loopDepth = 0
        let outerVariableNames = variableNames
        variableNames.formUnion(Self.usableAsVariables(Set(params.map { $0.lowercased() })))
        let body = try parseBlock(stopWords: ["end"])
        loopDepth = outerLoopDepth
        variableNames = outerVariableNames
        try expectWord("end", context: "to close handler '\(name)'")
        if case .word = current.kind {
            advance() // optional handler name after 'end'
        }
        try expectStatementEnd()
        return .handlerDecl(name: AppleScriptToken.bareName(name), parameters: params, body: body, location: loc)
    }

    // MARK: - Expressions & Verb Commands

    /// Parse either an AppleScript command invocation (e.g. `shut down`, `empty trash`,
    /// `open file "ReadMe"`, `quit saving no`, `activate`) or a regular expression.
    private mutating func parseStatementExpression() throws -> AppleScriptExpr {
        let loc = current.location

        // Explicit `get <expr>`
        if matchWord("get") {
            let inner = try parseExpression()
            return .getExpr(inner, location: loc)
        }

        // Check multi-word well-known commands first (`shut down`, `empty trash`, `display dialog`)
        if matchWords(["shut", "down"]) {
            return .command(verb: "shut down", directObject: nil, parameters: [], location: loc)
        }
        if matchWords(["empty", "trash"]) {
            return .command(verb: "empty", directObject: .objectRef(.property(name: "trash", of: .root), location: loc), parameters: [], location: loc)
        }
        if matchWords(["display", "dialog"]) {
            let msg = try parseExpression()
            let params = try parseCommandParameters()
            return .command(verb: "display dialog", directObject: msg, parameters: params, location: loc)
        }

        if let command = try parseProgramCommand(allowsSingleWord: true) {
            guard isBehindCommand() else { return command }
            // `set x to list people as string`, `list people & "!"`
            names.value.firstOperand = command
            return try parseExpression()
        }

        // A raw event, `«event fndrfupd» file 1 given «class insh»:desktop`
        if case .rawChevron(let code) = current.kind, case .event? = AppleScriptRawCode(code) {
            advance()
            return try parseCommandArguments(verb: "«\(code)»", location: loc)
        }

        // Built-in / standard single-word verbs that take optional direct objects + labeled parameters
        if let verbWord = current.lowercasedWord, Self.knownCommandVerbs.contains(verbWord),
           peek().kind != .lparen || !handlerNames.contains(verbWord),
           !checkWord("of", offset: 1),
           peek().kind != .equal,
           peek().kind != .plus,
           peek().kind != .minus,
           peek().kind != .ampersand {
            advance()
            return try parseCommandArguments(verb: verbWord, location: loc)
        }

        return try parseExpression()
    }

    // MARK: - Commands from the program's dictionary

    /// Moves behind the name of a command of the program, such as `list people`, and returns the command.
    /// The longest name wins.
    ///
    /// - Parameter allowsSingleWord: Whether a name of one word counts. Inside an expression it could as well be a
    ///   property or a variable.
    private mutating func matchProgramCommand(allowsSingleWord: Bool) -> AppleScriptProgramCommands.Command? {
        guard let programCommands, let first = current.lowercasedWord else { return nil }
        for command in programCommands.commands(startingWith: first) where isAt(command.words) {
            if command.words.count == 1 {
                // The words of the language, and what reads as a part of an expression.
                guard allowsSingleWord, !Self.knownCommandVerbs.contains(first), !Self.expressionVerbs.contains(first),
                      !variableNames.contains(first), !handlerNames.contains(first),
                      !checkWord("of", offset: 1), !checkWord("is", offset: 1),
                      ![.equal, .notEqual, .plus, .minus, .ampersand, .possessive].contains(peek().kind) else { continue }
            }
            for _ in command.words { advance() }
            return command
        }
        return nil
    }

    /// Parses a command of the program with its parameters, if one starts here.
    /// - Parameter allowsSingleWord: See ``matchProgramCommand(allowsSingleWord:)``.
    private mutating func parseProgramCommand(allowsSingleWord: Bool) throws -> AppleScriptExpr? {
        let location = current.location
        guard let command = matchProgramCommand(allowsSingleWord: allowsSingleWord) else { return nil }
        return try nested(cost: Self.expressionCost) { try $0.parseProgramCommand(command, location: location) }
    }

    private func isAt(_ words: [String]) -> Bool {
        words.indices.allSatisfy { checkWord(words[$0], offset: $0) }
    }

    /// Parses the direct parameter and the named ones of a command whose name was read already:
    /// `send message "Hi" in room "Lobby"` (*AppleScript Language Guide*, "Using Commands").
    private mutating func parseProgramCommand(
        _ command: AppleScriptProgramCommands.Command, location: AppleScriptSourceLocation
    ) throws -> AppleScriptExpr {
        let enclosing = (names: parameterNames, inNamesParameter: inNamesParameter)
        (parameterNames, inNamesParameter) = (command.parameters, false)
        defer { (parameterNames, inNamesParameter) = enclosing }

        var direct: AppleScriptExpr?
        if !isStatementTerminator(), !isAtParameterName(), !isBehindCommand() {
            direct = try parseExpression(stopAtPrepositions: true)
        }
        var parameters: [CommandParameter] = []
        while !isStatementTerminator() {
            if let label = matchParameterName() {
                parameters.append(CommandParameter(label: label, value: try parseExpression(stopAtPrepositions: true)))
            } else if matchWord("given") {
                parameters += try parseGivenParameters()
            } else if checkWord("with") || checkWord("without") {
                let value = checkWord("with")
                advance()
                parameters += try parseFlagParameters(value: value)
            } else {
                break
            }
        }
        // A misspelled name after `given` or `with` must not show only when other commands have run already.
        if let unknown = parameters.first(where: { !command.hasParameter($0.label) }) {
            throw AppleScriptError.parseError(
                message: "Unknown parameter '\(unknown.label)' for command '\(command.name)'", location: location
            )
        }
        return .command(verb: command.name, directObject: direct, parameters: parameters, location: location)
    }

    /// Whether what comes next can't start the direct parameter of a command: it belongs to the statement or list
    /// around the command, as in `copy list people to p` or `{list people, list rooms}`, or names other parameters.
    private func isBehindCommand() -> Bool {
        switch current.kind {
        case .rparen, .rbrace, .comma, .colon, .possessive, .plus, .star, .slash, .caret, .ampersand,
             .equal, .notEqual, .less, .lessEqual, .greater, .greaterEqual: true
        case .word: current.lowercasedWord.map(Self.wordsBehindCommand.contains) ?? false
        default: false
        }
    }

    /// Reserved words that continue a statement or an expression and never start one
    /// (*AppleScript Language Guide*, Ch. 6, "Operators", and Ch. 7, "Control Statements").
    private static let wordsBehindCommand: Set<String> = [
        "given", "with", "without", "to", "then", "times", "by", "as", "and", "or", "div", "mod", "is", "equal", "equals",
        "contains", "contain", "starts", "begins", "ends", "comes", "does", "greater", "less", "exists",
    ]

    /// Whether a parameter of the program's command being parsed starts here.
    private func isAtParameterName() -> Bool {
        parameterNames.contains { isAt($0.words) }
    }

    /// Moves behind the name of a parameter of the program's command and returns it. A parameter comes only once, so
    /// behind its value the same word means something else: in `save x in file "A" in folder "B"` a container.
    private mutating func matchParameterName() -> String? {
        guard let index = parameterNames.firstIndex(where: { isAt($0.words) }) else { return nil }
        let name = parameterNames.remove(at: index)
        for _ in name.words { advance() }
        if name.label == "in" { inNamesParameter = false }
        return name.label
    }

    /// Whether `of` or `in` follows and leads to a container. `in` can also start a parameter of the command.
    private mutating func matchContainerWord() -> Bool {
        if isAtParameterName() { return false }
        return matchWord("of") || (!inNamesParameter && matchWord("in"))
    }

    /// Commands that are parsed as expressions.
    private static let expressionVerbs: Set<String> = ["get", "set", "count", "exists", "copy"]

    /// Standard verbs recognized directly in statement position without requiring parentheses.
    private static let knownCommandVerbs: Set<String> = [
        "activate", "launch", "run", "open", "close", "quit", "restart", "sleep",
        "empty", "select", "delete", "duplicate", "move", "save", "print",
        "make", "reveal", "eject", "update", "clean", "sort", "beep",
    ]

    /// Known parameter prepositions accepted on AppleScript verb commands.
    private static let commandPrepositions: Set<String> = [
        "saving", "to", "at", "in", "with", "without", "using", "from", "by", "as",
        "replacing", "buttons", "default", "giving", "given", "each", "for", "of",
    ]

    /// The second word of the labels `with properties`, `with data`, `with icon` and `with title`, which a value follows.
    /// Any other word after `with` is a parameter to switch on.
    private static let wordsAfterWith: Set<String> = ["properties", "data", "icon", "title"]

    private mutating func parseCommandArguments(
        verb: String,
        location: AppleScriptSourceLocation
    ) throws -> AppleScriptExpr {
        let enclosing = (parameterNames, inNamesParameter)
        inNamesParameter = Self.verbsWithInParameter.contains(verb)
        // Programs add parameters to the standard commands: the Finder's `move … positioned at {10, 20}`.
        parameterNames = programCommands?.commands(startingWith: verb).first { $0.words.count == 1 }?.parameters ?? []
        defer { (parameterNames, inNamesParameter) = enclosing }

        if verb == "make" {
            return try parseMakeArguments(location: location)
        }
        var directObj: AppleScriptExpr?
        if !isStatementTerminator(), !isCommandPrepositionStart(), !isAtParameterName() {
            directObj = try parseExpression(stopAtPrepositions: true)
        }
        let params = try parseCommandParameters()
        return .command(verb: verb, directObject: directObj, parameters: params, location: location)
    }

    /// Commands with a parameter called `in`: `save <document> in <file>` (Standard Suite).
    private static let verbsWithInParameter: Set<String> = ["save"]

    /// Parses `[new] <class> [at <place>] [with properties <record>]`, the arguments of `make`.
    ///
    /// The class is a parameter and not the direct object (`keyAEObjectClass` of the Create Element event,
    /// *Inside Macintosh: IAC*, Ch. 5; the event has no direct object). Its name can have several words, such as
    /// `alias file`.
    private mutating func parseMakeArguments(location: AppleScriptSourceLocation) throws -> AppleScriptExpr {
        var params: [CommandParameter] = []
        matchWord("new")
        let classLocation = current.location
        if case .rawChevron(let code) = current.kind {
            advance()
            params.append(CommandParameter(label: "new", value: .rawChevron(code, location: classLocation)))
        } else {
            guard let name = matchWordsBeforeParameter() else {
                throw AppleScriptError.parseError(message: "Expected the class to make after 'make'", location: classLocation)
            }
            params.append(CommandParameter(label: "new", value: .identifier(name, location: classLocation)))
        }
        params += try parseCommandParameters()
        return .command(verb: "make", directObject: nil, parameters: params, location: location)
    }

    /// Reads the words up to the next parameter label and returns them with single spaces, or `nil` if there are none.
    private mutating func matchWordsBeforeParameter() -> String? {
        var words: [String] = []
        while let word = current.lowercasedWord, !Self.commandPrepositions.contains(word),
              words.isEmpty || !isAtParameterName() {
            words.append(word)
            advance()
        }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    /// Parses the parameters switched on or off by `with <name>` or `without <name>`, such as `with replacing`.
    /// Several may follow each other: `with replacing, positioned and routing suppressed`
    /// (*AppleScript Language Guide*, "Commands", Boolean parameters).
    private mutating func parseFlagParameters(value: Bool) throws -> [CommandParameter] {
        var flags: [CommandParameter] = []
        repeat {
            guard let first = current.lowercasedWord else {
                throw AppleScriptError.parseError(
                    message: "Expected a parameter name after '\(value ? "with" : "without")'", location: current.location
                )
            }
            advance() // Also a word such as `replacing`, which starts a parameter elsewhere.
            var name = first
            while let next = current.lowercasedWord, next != "and", !Self.commandPrepositions.contains(next),
                  !isAtParameterName() {
                name += " " + next
                advance()
            }
            flags.append(CommandParameter(label: name, value: .boolean(value)))
        } while matchComma() || matchWord("and")
        return flags
    }

    private mutating func matchComma() -> Bool {
        guard current.kind == .comma else { return false }
        advance()
        matchWord("and")
        return true
    }

    private func isCommandPrepositionStart() -> Bool {
        guard let w = current.lowercasedWord else { return false }
        if w == "in" { return inNamesParameter }
        if w == "saving" || w == "at" || w == "to" || w == "with" || w == "without" || w == "using" || w == "replacing" || w == "buttons" || w == "giving" || w == "given" {
            return true
        }
        return false
    }

    /// Parses the labels and values after `given`, separated by commas: `given «class insh»:desktop, replacing:true`
    /// (*AppleScript Language Guide*, "Using Commands"). A raw code as a label keeps its « and ».
    private mutating func parseGivenParameters() throws -> [CommandParameter] {
        var params: [CommandParameter] = []
        repeat {
            let label: String
            if case .rawChevron(let code) = current.kind, case .type? = AppleScriptRawCode(code) {
                label = "«\(code)»"
                advance()
            } else {
                var words: [String] = []
                while let word = current.lowercasedWord {
                    words.append(word)
                    advance()
                }
                label = words.joined(separator: " ")
            }
            guard !label.isEmpty, current.kind == .colon else {
                throw AppleScriptError.parseError(
                    message: "Expected a parameter name and ':' after 'given'", location: current.location
                )
            }
            advance()
            params.append(CommandParameter(label: label, value: try parseExpression(stopAtPrepositions: true)))
        } while matchComma()
        return params
    }

    private mutating func parseCommandParameters() throws -> [CommandParameter] {
        var params: [CommandParameter] = []
        while !isStatementTerminator() {
            if matchWord("given") {
                params += try parseGivenParameters()
                continue
            }
            if let label = matchParameterName() {
                params.append(CommandParameter(label: label, value: try parseExpression(stopAtPrepositions: true)))
                continue
            }
            // Parameter labels of several words, like `with properties`, `default button`, `giving up after`
            if checkWord("with"), let word = peek().lowercasedWord, Self.wordsAfterWith.contains(word) {
                advance(); advance()
                let val = try parseExpression(stopAtPrepositions: true)
                params.append(CommandParameter(label: "with \(word)", value: val))
                continue
            }
            if matchWords(["saving", "in"]) {
                let val = try parseExpression(stopAtPrepositions: true)
                params.append(CommandParameter(label: "saving in", value: val))
                continue
            }
            if checkWord("with") || checkWord("without"), peek().lowercasedWord != nil {
                let value = checkWord("with")
                advance()
                params += try parseFlagParameters(value: value)
                continue
            }
            if matchWords(["default", "button"]) {
                let val = try parseExpression(stopAtPrepositions: true)
                params.append(CommandParameter(label: "default button", value: val))
                continue
            }
            if matchWords(["giving", "up", "after"]) {
                let val = try parseExpression(stopAtPrepositions: true)
                params.append(CommandParameter(label: "giving up after", value: val))
                continue
            }
            if let label = current.lowercasedWord, Self.commandPrepositions.contains(label) {
                advance()
                // The destination has been named: a further `in` is the folder that holds it.
                if label == "in" { inNamesParameter = false }
                let val = try parseExpression(stopAtPrepositions: true)
                params.append(CommandParameter(label: label, value: val))
                continue
            }
            break
        }
        return params
    }

    // MARK: - Expression Precedence Climbing

    private mutating func parseExpression(
        stopAtTo: Bool = false,
        stopAtPrepositions: Bool = false
    ) throws -> AppleScriptExpr {
        let enclosing = (count: operatorCount, height: nestedOperatorHeight)
        operatorCount = 0
        nestedOperatorHeight = 0
        // In parentheses, a list or a record, no parameter of the command can follow.
        let enclosingNames = (parameterNames, inNamesParameter)
        if !stopAtPrepositions { (parameterNames, inNamesParameter) = ([], false) }
        defer { (parameterNames, inNamesParameter) = enclosingNames }
        let expr = try nested(cost: Self.expressionCost) {
            try $0.parseLogicalOr(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
        }
        nestedOperatorHeight = max(enclosing.height, operatorCount + nestedOperatorHeight)
        operatorCount = enclosing.count
        try checkOperatorHeight()
        return expr
    }

    private mutating func parseLogicalOr(stopAtTo: Bool, stopAtPrepositions: Bool) throws -> AppleScriptExpr {
        var left = try parseLogicalAnd(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
        while checkWord("or") {
            let loc = current.location
            try countOperator()
            advance()
            let right = try parseLogicalAnd(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
            left = .binary(op: .logicalOr, left: left, right: right, location: loc)
        }
        return left
    }

    private mutating func parseLogicalAnd(stopAtTo: Bool, stopAtPrepositions: Bool) throws -> AppleScriptExpr {
        var left = try parseLogicalNot(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
        while checkWord("and") {
            let loc = current.location
            try countOperator()
            advance()
            let right = try parseLogicalNot(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
            left = .binary(op: .logicalAnd, left: left, right: right, location: loc)
        }
        return left
    }

    /// Parses `not <expr>`, which binds tighter than `and` / `or` but looser than every comparison:
    /// `not a = b` means `not (a = b)` (*AppleScript Language Guide*, Ch. 6, "Operator Precedence").
    private mutating func parseLogicalNot(stopAtTo: Bool, stopAtPrepositions: Bool) throws -> AppleScriptExpr {
        let loc = current.location
        guard matchWord("not") else {
            return try parseComparison(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
        }
        let operand = try nested {
            try $0.parseLogicalNot(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
        }
        return .unary(op: .logicalNot, operand: operand, location: loc)
    }

    private mutating func parseComparison(stopAtTo: Bool, stopAtPrepositions: Bool) throws -> AppleScriptExpr {
        var left = try parseAsCoercion(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)

        while true {
            // `<reference> exists` and `<reference> does not exist` mean the same as `exists <reference>`
            // (*AppleScript Language Guide*, "Exists").
            let existsLocation = current.location
            if matchWord("exists") {
                try countOperator()
                left = .existsExpr(left, location: existsLocation)
                continue
            }
            if matchWords(["does", "not", "exist"]) {
                try countOperator()
                left = .unary(op: .logicalNot, operand: .existsExpr(left, location: existsLocation), location: existsLocation)
                continue
            }
            guard let op = matchComparisonOperator() else { break }
            try countOperator()
            let loc = current.location
            let right = try parseAsCoercion(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
            left = .binary(op: op, left: left, right: right, location: loc)
        }
        return left
    }

    /// Parse `<expression> as <type>`.
    ///
    /// `as` binds less tightly than arithmetic and `&`, and more tightly than comparisons (*AppleScript
    /// Language Guide*, Ch. 6, "Operator Precedence"): `7 / 2 as integer` rounds the quotient. An operator
    /// after the type name applies to the converted value.
    private mutating func parseAsCoercion(stopAtTo: Bool, stopAtPrepositions: Bool) throws -> AppleScriptExpr {
        var left = try parseConcatenation(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
        while !stopAtPrepositions {
            let loc = current.location
            guard matchWord("as") else { break }
            guard case .word(var typeWord) = current.kind else { break }
            advance()
            // The one name of a type that has two words.
            if typeWord.lowercased() == "unicode", matchWord("text") { typeWord += " text" }
            try countOperator()
            left = .coerce(expr: left, typeName: typeWord.lowercased(), location: loc)
            left = try parseConcatenation(startingWith: left, stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
        }
        return left
    }

    private mutating func matchComparisonOperator() -> AppleScriptBinaryOp? {
        switch current.kind {
        case .equal:
            advance(); return .equal
        case .notEqual:
            advance(); return .notEqual
        case .less:
            advance(); return .less
        case .lessEqual:
            advance(); return .lessEqual
        case .greater:
            advance(); return .greater
        case .greaterEqual:
            advance(); return .greaterEqual
        default:
            break
        }

        // English-dialect comparison operators (*AppleScript Language Guide*, Ch. 4).
        // `is not in` must precede `is not`, which would otherwise consume its first two words.
        if matchWords(["is", "not", "in"]) {
            return .isNotIn
        }
        if matchWords(["is", "not", "equal", "to"]) || matchWords(["is", "not"]) || matchWords(["does", "not", "equal"]) {
            return .notEqual
        }
        if matchWords(["is", "equal", "to"]) || matchWords(["equals"]) || matchWords(["equal", "to"]) {
            return .equal
        }
        if matchWords(["is", "greater", "than", "or", "equal", "to"]) || matchWords(["greater", "than", "or", "equal", "to"]) {
            return .greaterEqual
        }
        if matchWords(["is", "less", "than", "or", "equal", "to"]) || matchWords(["less", "than", "or", "equal", "to"]) {
            return .lessEqual
        }
        if matchWords(["is", "greater", "than"]) || matchWords(["greater", "than"]) || matchWords(["comes", "after"]) {
            return .greater
        }
        if matchWords(["is", "less", "than"]) || matchWords(["less", "than"]) || matchWords(["comes", "before"]) {
            return .less
        }
        if matchWords(["does", "not", "contain"]) {
            return .doesNotContain
        }
        if matchWord("contains") || matchWord("contain") {
            return .contains
        }
        if matchWords(["starts", "with"]) || matchWords(["begins", "with"]) {
            return .startsWith
        }
        if matchWords(["ends", "with"]) {
            return .endsWith
        }
        if matchWords(["is", "in"]) {
            return .isIn
        }
        if matchWord("is") {
            return .equal
        }
        return nil
    }

    /// - Parameter first: An operand that was parsed already; the operators after it are parsed.
    private mutating func parseConcatenation(
        startingWith first: AppleScriptExpr? = nil, stopAtTo: Bool, stopAtPrepositions: Bool
    ) throws -> AppleScriptExpr {
        var left = try parseAdditive(startingWith: first, stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
        while current.kind == .ampersand {
            try countOperator()
            let loc = current.location
            advance()
            let right = try parseAdditive(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
            left = .binary(op: .concatenate, left: left, right: right, location: loc)
        }
        return left
    }

    private mutating func parseAdditive(
        startingWith first: AppleScriptExpr? = nil, stopAtTo: Bool = false, stopAtPrepositions: Bool = false
    ) throws -> AppleScriptExpr {
        var left = try parseMultiplicative(startingWith: first, stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
        while true {
            let loc = current.location
            if current.kind == .plus || current.kind == .minus { try countOperator() }
            if current.kind == .plus {
                advance()
                let right = try parseMultiplicative(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
                left = .binary(op: .add, left: left, right: right, location: loc)
            } else if current.kind == .minus {
                advance()
                let right = try parseMultiplicative(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
                left = .binary(op: .subtract, left: left, right: right, location: loc)
            } else {
                break
            }
        }
        return left
    }

    private mutating func parseMultiplicative(
        startingWith first: AppleScriptExpr? = nil, stopAtTo: Bool, stopAtPrepositions: Bool
    ) throws -> AppleScriptExpr {
        var left = try parsePower(startingWith: first, stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
        while true {
            let loc = current.location
            if current.kind == .star {
                advance()
                let right = try parsePower(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
                try countOperator()
                left = .binary(op: .multiply, left: left, right: right, location: loc)
            } else if current.kind == .slash {
                advance()
                let right = try parsePower(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
                try countOperator()
                left = .binary(op: .divide, left: left, right: right, location: loc)
            } else if matchWord("div") {
                let right = try parsePower(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
                try countOperator()
                left = .binary(op: .intDivide, left: left, right: right, location: loc)
            } else if matchWord("mod") {
                let right = try parsePower(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
                try countOperator()
                left = .binary(op: .modulo, left: left, right: right, location: loc)
            } else {
                break
            }
        }
        return left
    }

    private mutating func parsePower(
        startingWith first: AppleScriptExpr? = nil, stopAtTo: Bool, stopAtPrepositions: Bool
    ) throws -> AppleScriptExpr {
        let base = try first ?? parseUnary(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
        if current.kind == .caret {
            let loc = current.location
            advance()
            // Right-associative exponentiation
            let exponent = try nested {
                try $0.parsePower(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
            }
            return .binary(op: .power, left: base, right: exponent, location: loc)
        }
        return base
    }

    private mutating func parseUnary(stopAtTo: Bool, stopAtPrepositions: Bool) throws -> AppleScriptExpr {
        let loc = current.location
        if current.kind == .minus {
            advance()
            let operand = try nested {
                try $0.parseUnary(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
            }
            return .unary(op: .negate, operand: operand, location: loc)
        }
        if matchWord("not") {
            let operand = try nested {
                try $0.parseUnary(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
            }
            return .unary(op: .logicalNot, operand: operand, location: loc)
        }
        return try parseCoercion(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions)
    }

    private mutating func takeFirstOperand() -> AppleScriptExpr? {
        guard let first = names.value.firstOperand else { return nil }
        names.value.firstOperand = nil
        return first
    }

    /// - Parameter isContainer: See ``parseObjectSpecifierChain(stopAtTo:stopAtPrepositions:isContainer:)``.
    private mutating func parseCoercion(
        stopAtTo: Bool, stopAtPrepositions: Bool, isContainer: Bool = false
    ) throws -> AppleScriptExpr {
        if let first = takeFirstOperand() { return first }
        let loc = current.location

        // `get <expr>` inside expressions
        if matchWord("get") {
            let inner = try nested { try $0.parseCoercion(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions) }
            return .getExpr(inner, location: loc)
        }

        // `exists <expr>`
        if matchWord("exists") {
            let inner = try nested { try $0.parseCoercion(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions) }
            return .existsExpr(inner, location: loc)
        }

        // `count [of] <expr>` or `count <class> [of <container>]`
        if matchWord("count") {
            if matchWord("of") {
                let target = try nested { try $0.parseCoercion(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions) }
                return .countExpr(elementClass: nil, target: target, location: loc)
            }
            // Check `count disks` / `count files of folder "X"`
            // (`count file 1` and `count words 1 thru 3 of x` have a selector and count one reference.)
            if let (cls, words, _) = elementClass(offset: 0), !isSelectorStart(offset: words) {
                for _ in 0..<words { advance() }
                var container = AppleScriptExpr.objectRef(.root, location: loc)
                if matchWord("of") || matchWord("in") {
                    container = try nested {
                        try $0.parseCoercion(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions, isContainer: true)
                    }
                }
                // The filter is for the elements that are counted, not for their container.
                if checkWord("whose") || checkWord("where") {
                    let every = ObjectRefNode.elementOrdinal(className: cls, ordinal: .every, of: exprToContainerNode(container))
                    return .countExpr(elementClass: nil, target: .objectRef(try filtered(every), location: loc), location: loc)
                }
                return .countExpr(elementClass: cls, target: container, location: loc)
            }
            let target = try nested { try $0.parseCoercion(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions) }
            return .countExpr(elementClass: nil, target: target, location: loc)
        }

        // `length of <expr>`
        if checkWord("length") && checkWord("of", offset: 1) {
            advance(); advance()
            let target = try nested { try $0.parseCoercion(stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions) }
            return .countExpr(elementClass: nil, target: target, location: loc)
        }

        return try parseObjectSpecifierChain(
            stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions, isContainer: isContainer
        )
    }

    // MARK: - Object Specifiers (`'obj '` & `whose`)

    /// Parse an AppleScript object specifier chain, possessive `'s`, or primary expression.
    ///
    /// Supports both `of`-chains (`name of file "ReadMe" of folder "Documents" of startup disk`,
    /// `name of every disk`, `first window whose visible is true`) and possessive `'s`
    /// (`startup disk's name`, `myList's length`).
    ///
    /// A `whose` clause filters the outermost elements of the whole reference: in
    /// `every file of folder "Docs" whose name contains "tmp"` it tests the files and not the folder. To filter
    /// a container, put it in parentheses.
    ///
    /// - Parameter isContainer: This is the container of some elements, so a `whose` clause after it belongs to
    ///   those elements and is left for the caller.
    private mutating func parseObjectSpecifierChain(
        stopAtTo: Bool,
        stopAtPrepositions: Bool,
        isContainer: Bool = false
    ) throws -> AppleScriptExpr {
        let loc = current.location

        // Optional leading article `the`
        let hadLeadingThe = matchWord("the")

        // Try parsing an object-specifier head (ordinal/class/multi-word property)
        var baseExpr: AppleScriptExpr
        if let headNode = try tryParseObjectSpecifierHead() {
            var node = headNode
            // `every file whose name contains "Read" of folder "Docs"`: the filter comes before the container.
            if !isContainer, node.isElementCollection, checkWord("whose") || checkWord("where") {
                node = try filtered(node)
            }

            // Parse `of <container>` chain (right-associative: `A of B of C` -> `A(of: B(of: C))`).
            // `in` means the same (*AppleScript Language Guide*, Ch. 5, "References").
            if matchContainerWord() {
                let holdsElements = isContainer || node.isElementCollection
                let containerExpr = try nested {
                    try $0.parseObjectSpecifierChain(
                        stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions, isContainer: holdsElements
                    )
                }
                node = attachContainer(exprToContainerNode(containerExpr), to: node)
            }
            baseExpr = .objectRef(node, location: loc)
        } else {
            // `<word> of <container>` for any property name of the dictionary, such as `version of application`
            // or `label index of file 1`, also with a leading `the`.
            var propertyName: String?
            if hadLeadingThe, let word = current.lowercasedWord, !word.hasPrefix("|") {
                advance()
                propertyName = word
                baseExpr = .objectRef(.property(name: word, of: .root), location: loc)
            } else {
                baseExpr = try parsePrimary()
                switch baseExpr {
                case .identifier(let word, _): propertyName = AppleScriptToken.bareName(word)
                // `«class pnam» of file 1`, as AppleScript shows a property that is in no dictionary.
                case .rawChevron(let code, _): propertyName = "«\(code)»"
                default: break
                }
            }
            if let propertyName, matchContainerWord() {
                let containerExpr = try nested {
                    try $0.parseObjectSpecifierChain(
                        stopAtTo: stopAtTo, stopAtPrepositions: stopAtPrepositions, isContainer: isContainer
                    )
                }
                baseExpr = .objectRef(.property(name: propertyName, of: exprToContainerNode(containerExpr)), location: loc)
            }
        }

        // Handle postfix possessive `'s <property>` chains (e.g. `disk 1's name`, `myList's length`)
        while current.kind == .possessive {
            try countOperator()
            advance()
            let propName = try parsePropertyNamePhrase()
            let containerNode = exprToContainerNode(baseExpr)
            baseExpr = .objectRef(.property(name: propName, of: containerNode), location: loc)
        }

        // Trailing `whose` on an element objectRef (never steal `whose` onto a property like `startup disk`)
        if !isContainer, case .objectRef(let refNode, let refLoc) = baseExpr,
           refNode.isElementCollection, checkWord("whose") || checkWord("where") {
            baseExpr = .objectRef(try filtered(refNode), location: refLoc)
        }

        return baseExpr
    }

    /// Parses the `whose` clause at the cursor and puts it on `elements`.
    private mutating func filtered(_ elements: ObjectRefNode) throws -> ObjectRefNode {
        advance() // `whose` or `where`
        return .filtered(base: elements, predicate: try parseWhosePredicate())
    }

    /// Whether the token starts the selector of an element, such as `1` in `file 1` or `"A"` in `file "A"`.
    private func isSelectorStart(offset: Int) -> Bool {
        switch peek(offset: offset).kind {
        case .integer, .string, .lparen: return true
        case .minus where isSubtraction(offset: offset): return false
        case .minus: if case .integer = peek(offset: offset + 1).kind { return true } else { return false }
        default: return checkWord("id", offset: offset) || checkWord("named", offset: offset)
        }
    }

    /// Whether the minus at `offset` subtracts from a variable that has the name of a class, as in `line - 1` after
    /// `set line to 5`. The space after the minus tells it from the negative index in `line -1`.
    private func isSubtraction(offset: Int) -> Bool {
        let (minus, next) = (peek(offset: offset), peek(offset: offset + 1))
        guard minus.kind == .minus, minus.utf8Range.upperBound < next.utf8Range.lowerBound,
              let word = peek(offset: offset - 1).lowercasedWord else { return false }
        return names.value.variables.contains(word)
    }

    /// Reads one end of a range. A negative number counts from the end: `items 2 thru -1`.
    private mutating func parseRangeBound() throws -> AppleScriptExpr {
        if current.kind == .minus, case .integer(let number) = peek().kind {
            advance(); advance()
            return .integer(-number)
        }
        return try parsePrimary()
    }

    /// Try to parse an object specifier head such as:
    /// - `every disk`, `first window`, `last file`, `middle item`, `some folder`, `all disks`
    /// - `file "ReadMe"`, `folder named "Documents"`, `disk 1`, `window id 42`, `items 1 thru 3`
    /// - Multi-word Finder properties: `startup disk`, `free space`, `creator type`, `file type`, `local volume`
    private mutating func tryParseObjectSpecifierHead() throws -> ObjectRefNode? {
        // 1. Multi-word well-known properties (`startup disk`, `free space`, `creator type`, etc.)
        for phrase in Self.multiWordProperties {
            if matchWords(phrase) {
                return .property(name: phrase.joined(separator: " "), of: .root)
            }
        }

        // 2. Ordinal + class (`first disk`, `last window`, `middle file`, `some item`, `every disk`, `all folders`, `front window`)
        if let word = current.lowercasedWord, let ordinal = Self.knownOrdinals[word] {
            if case .word(let nextClass) = peek().kind, !Self.nonClassFollowingOrdinal.contains(nextClass.lowercased()) {
                let found = elementClass(offset: 1)
                for _ in 0...(found?.words ?? 1) { advance() } // ordinal and class name
                return .elementOrdinal(className: found?.name ?? nextClass.lowercased(), ordinal: ordinal, of: .root)
            }
        }

        // 3. Class + selector: `disk 1`, `file "ReadMe"`, `file named "ReadMe"`, `window id 5`, `items 1 thru 3`, `disks` (plural)
        if let (cls, words, isPlural) = elementClass(offset: 0), !isSubtraction(offset: words) {
            let saved = cursor
            for _ in 0..<words { advance() }

            // `file named "ReadMe"`
            if matchWord("named") {
                let nameExpr = try parsePrimary()
                return .elementName(className: cls, name: nameExpr, of: .root)
            }
            // `window id 42`
            if matchWord("id") {
                let idExpr = try parsePrimary()
                return .elementID(className: cls, id: idExpr, of: .root)
            }
            // `file "ReadMe"`
            if case .string = current.kind {
                let nameExpr = try parsePrimary()
                return .elementName(className: cls, name: nameExpr, of: .root)
            }
            // `items 1 thru 3`, `disk 1`, `item -1`, `item (i + 1)`
            if isSelectorStart(offset: 0) {
                let startExpr = try parseRangeBound()
                if matchWord("thru") || matchWord("through") {
                    return .elementRange(className: cls, from: startExpr, to: try parseRangeBound(), of: .root)
                }
                return .elementIndex(className: cls, index: startExpr, of: .root)
            }
            // `item idx of myList` or `file fileName of folder "Docs"`
            if case .word(let selWord) = current.kind,
               !Self.clauseStopWords.contains(selWord.lowercased()), !isAtParameterName() {
                let selExpr = try parsePrimary()
                if matchWord("thru") || matchWord("through") {
                    let endExpr = try parseRangeBound()
                    return .elementRange(className: cls, from: selExpr, to: endExpr, of: .root)
                }
                // If selector is an identifier (e.g. `item i of myList` or `file targetName of desktop`),
                // evaluator checks whether it evaluates to integer (index) or string (name)!
                return .elementIndex(className: cls, index: selExpr, of: .root)
            }
            // Plural class (`disks`, `files of startup disk`, `windows`) -> `.elementOrdinal(..., .every)`
            if isPlural {
                return .elementOrdinal(className: cls, ordinal: .every, of: .root)
            }
            cursor = saved
        }

        // `text 1 thru 3 of "abc"`. Without a number `text` is a type or part of a name (`text returned`).
        if checkWord("text"), peek().kind != .lparen, isSelectorStart(offset: 1) {
            advance()
            let startExpr = try parseRangeBound()
            guard matchWord("thru") || matchWord("through") else {
                throw AppleScriptError.parseError(message: "Expected 'thru' after 'text <number>'", location: current.location)
            }
            return .elementRange(className: "text", from: startExpr, to: try parseRangeBound(), of: .root)
        }

        // 4. Bare well-known single-word Finder/application properties when followed by `of` or standalone (`trash`, `desktop`)
        if let word = current.lowercasedWord, (word == "trash" || word == "desktop") {
            advance()
            return .property(name: word, of: .root)
        }

        return nil
    }

    /// The class of elements whose name is at `offset`, and the number of its words. The longest name wins.
    private func elementClass(offset: Int) -> (name: String, words: Int, isPlural: Bool)? {
        guard let first = peek(offset: offset).lowercasedWord else { return nil }
        func isHere(_ words: [String]) -> Bool { words.indices.allSatisfy { checkWord(words[$0], offset: offset + $0) } }
        if let programCommands, !variableNames.contains(first),
           // `list people` is a command, also if there is a class `list`.
           !programCommands.commands(startingWith: first).contains(where: { $0.words.count > 1 && isHere($0.words) }),
           let found = programCommands.classes(startingWith: first).first(where: { isHere($0.words) }),
           found.words.count > 1 || !Self.fileKinds.contains(first) || !isFileWord(offset + 1) {
            return (found.name, found.words.count, found.isPlural)
        }
        if Self.fileKinds.contains(first), isFileWord(offset + 1), let second = peek(offset: offset + 1).lowercasedWord {
            return ("\(first) \(second)", 2, second == "files")
        }
        guard Self.knownElementClasses.contains(first) else { return nil }
        return (first, 1, Self.pluralElementClasses.contains(first))
    }

    private func isFileWord(_ offset: Int) -> Bool { checkWord("file", offset: offset) || checkWord("files", offset: offset) }

    /// The Finder's classes `document file`, `application file` and `alias file`.
    private static let fileKinds: Set<String> = ["document", "application", "alias"]

    private mutating func parsePropertyNamePhrase() throws -> String {
        for phrase in Self.multiWordProperties {
            if matchWords(phrase) {
                return phrase.joined(separator: " ")
            }
        }
        guard case .word(let name) = current.kind else {
            throw AppleScriptError.parseError(
                message: "Expected property name after possessive `'s`",
                location: current.location
            )
        }
        advance()
        return AppleScriptToken.bareName(name).lowercased()
    }

    private func exprToContainerNode(_ expr: AppleScriptExpr) -> ObjectRefNode {
        if case .objectRef(let node, _) = expr {
            return node
        }
        if case .identifier(let name, _) = expr, name.lowercased() == "it" || name.lowercased() == "application" {
            return .root
        }
        return .containerExpr(expr)
    }

    /// Recursively replaces the innermost `.root` container of `node` with `container`.
    private func attachContainer(_ container: ObjectRefNode, to node: ObjectRefNode) -> ObjectRefNode {
        switch node {
        case .root:
            return container
        case .containerExpr:
            return node
        case .property(let name, let inner):
            return .property(name: name, of: attachContainer(container, to: inner))
        case .elementIndex(let cls, let idx, let inner):
            return .elementIndex(className: cls, index: idx, of: attachContainer(container, to: inner))
        case .elementOrdinal(let cls, let ord, let inner):
            return .elementOrdinal(className: cls, ordinal: ord, of: attachContainer(container, to: inner))
        case .elementName(let cls, let name, let inner):
            return .elementName(className: cls, name: name, of: attachContainer(container, to: inner))
        case .elementID(let cls, let id, let inner):
            return .elementID(className: cls, id: id, of: attachContainer(container, to: inner))
        case .elementRange(let cls, let from, let to, let inner):
            return .elementRange(className: cls, from: from, to: to, of: attachContainer(container, to: inner))
        case .filtered(let base, let pred):
            return .filtered(base: attachContainer(container, to: base), predicate: pred)
        }
    }

    // MARK: - `whose` Predicate Parser

    private mutating func parseWhosePredicate() throws -> WhosePredicate {
        try parseWhoseOr()
    }

    private mutating func parseWhoseOr() throws -> WhosePredicate {
        var left = try parseWhoseAnd()
        while matchWord("or") {
            try countOperator()
            let right = try parseWhoseAnd()
            left = .logicalOr(left, right)
        }
        return left
    }

    private mutating func parseWhoseAnd() throws -> WhosePredicate {
        var left = try parseWhoseUnary()
        while matchWord("and") {
            try countOperator()
            let right = try parseWhoseUnary()
            left = .logicalAnd(left, right)
        }
        return left
    }

    private mutating func parseWhoseUnary() throws -> WhosePredicate {
        if matchWord("not") {
            return .logicalNot(try nested { try $0.parseWhoseUnary() })
        }
        if current.kind == .lparen {
            advance()
            let inner = try nested { try $0.parseWhosePredicate() }
            guard current.kind == .rparen else {
                throw AppleScriptError.parseError(
                    message: "Expected ')' to close parenthesized 'whose' predicate",
                    location: current.location
                )
            }
            advance()
            return inner
        }
        let left = try parseAsCoercion(stopAtTo: false, stopAtPrepositions: false)
        guard let op = matchComparisonOperator() else {
            throw AppleScriptError.parseError(
                message: "Expected comparison operator inside 'whose' clause",
                location: current.location
            )
        }
        // In `every file whose name is target in folder "Docs"` the folder belongs to the files, because a
        // variable has no container.
        let right: AppleScriptExpr
        if let word = current.lowercasedWord, word.hasPrefix("|") || variableNames.contains(word),
           checkWord("of", offset: 1) || checkWord("in", offset: 1) {
            right = try parsePrimary()
        } else {
            right = try parseAsCoercion(stopAtTo: false, stopAtPrepositions: false)
        }
        if op == .notEqual {
            return .logicalNot(.comparison(left: left, op: .equal, right: right))
        }
        if op == .doesNotContain {
            return .logicalNot(.comparison(left: left, op: .contains, right: right))
        }
        return .comparison(left: left, op: op, right: right)
    }

    // MARK: - Primary Expressions

    private mutating func parsePrimary() throws -> AppleScriptExpr {
        let loc = current.location

        switch current.kind {
        case .integer(let v):
            advance()
            return .integer(v)
        case .real(let v):
            advance()
            return .real(v)
        case .string(let s):
            advance()
            return .string(s)
        case .rawChevron(let inner):
            switch AppleScriptRawCode(inner) {
            case nil:
                throw AppleScriptError.parseError(message: "Unknown raw code '«\(inner)»'", location: loc)
            case .event:
                throw AppleScriptError.parseError(
                    message: "The command '«\(inner)»' must be a statement or the value of 'set'", location: loc
                )
            case .type, .constant, .data:
                advance()
                return .rawChevron(inner, location: loc)
            }
        case .lparen:
            advance()
            let inner: AppleScriptExpr
            if let command = try parseProgramCommand(allowsSingleWord: true) {
                inner = command
            } else {
                inner = try parseExpression()
            }
            guard current.kind == .rparen else {
                throw AppleScriptError.parseError(
                    message: "Expected ')' to close grouped expression",
                    location: current.location
                )
            }
            advance()
            return inner
        case .lbrace:
            return try parseListOrRecord()
        case .word(let w):
            // `return list people`
            if let command = try parseProgramCommand(allowsSingleWord: false) { return command }
            let lower = w.lowercased()
            if lower == "true" {
                advance(); return .boolean(true)
            }
            if lower == "false" {
                advance(); return .boolean(false)
            }
            if lower == "null" {
                advance(); return .null
            }
            if lower == "missing" && checkWord("value", offset: 1) {
                advance(); advance()
                return .missingValue
            }
            // Optional `my handlerName(...)` self-call
            if lower == "my", case .word(let targetName) = peek().kind, peek(offset: 2).kind == .lparen {
                advance()
                return try parseHandlerCall(name: targetName, location: loc)
            }
            // Handler call `foo(...)`
            if peek().kind == .lparen {
                return try parseHandlerCall(name: w, location: loc)
            }
            // Multi-word property used as expression (e.g. `startup disk`, `local volume`)
            for phrase in Self.multiWordProperties {
                if matchWords(phrase) {
                    return .objectRef(.property(name: phrase.joined(separator: " "), of: .root), location: loc)
                }
            }
            advance()
            return .identifier(w, location: loc)
        default:
            throw AppleScriptError.parseError(
                message: "Expected expression",
                location: loc
            )
        }
    }

    private mutating func parseHandlerCall(name: String, location: AppleScriptSourceLocation) throws -> AppleScriptExpr {
        advance() // name
        advance() // (
        var args: [AppleScriptExpr] = []
        if current.kind != .rparen {
            while true {
                args.append(try parseExpression())
                if current.kind == .comma {
                    advance()
                    continue
                }
                break
            }
        }
        guard current.kind == .rparen else {
            throw AppleScriptError.parseError(
                message: "Expected ')' after arguments to '\(name)'",
                location: current.location
            )
        }
        advance()
        return .handlerCall(name: AppleScriptToken.bareName(name), arguments: args, location: location)
    }

    private mutating func parseListOrRecord() throws -> AppleScriptExpr {
        advance() // {
        if current.kind == .rbrace {
            advance()
            return .list([])
        }

        // Peek for record syntax `{key: value, ...}`
        let isRecord: Bool = {
            if case .word = current.kind, peek().kind == .colon { return true }
            if case .string = current.kind, peek().kind == .colon { return true }
            if case .rawChevron = current.kind, peek().kind == .colon { return true }
            return false
        }()

        if isRecord {
            var pairs: [(key: String, value: AppleScriptExpr)] = []
            while true {
                let keyName: String
                switch current.kind {
                case .word(let w): keyName = AppleScriptToken.bareName(w); advance()
                case .string(let s): keyName = s; advance()
                case .rawChevron(let code): keyName = "«\(code)»"; advance()
                default:
                    throw AppleScriptError.parseError(
                        message: "Expected record key name before ':'",
                        location: current.location
                    )
                }
                guard current.kind == .colon else {
                    throw AppleScriptError.parseError(
                        message: "Expected ':' after record key '\(keyName)'",
                        location: current.location
                    )
                }
                advance()
                let value = try parseExpression()
                pairs.append((key: keyName, value: value))
                if current.kind == .comma {
                    advance()
                    continue
                }
                break
            }
            guard current.kind == .rbrace else {
                throw AppleScriptError.parseError(
                    message: "Expected '}' to close record literal",
                    location: current.location
                )
            }
            advance()
            return .record(pairs)
        }

        var elements: [AppleScriptExpr] = []
        while true {
            elements.append(try parseExpression())
            if current.kind == .comma {
                advance()
                continue
            }
            break
        }
        guard current.kind == .rbrace else {
            throw AppleScriptError.parseError(
                message: "Expected '}' to close list literal",
                location: current.location
            )
        }
        advance()
        return .list(elements)
    }

    // MARK: - Static Grammar Tables

    private static let knownOrdinals: [String: AppleScriptOrdinalForm] = [
        "first": .first,
        "front": .first,
        "second": .second,
        "third": .third,
        "fourth": .fourth,
        "fifth": .fifth,
        "sixth": .sixth,
        "seventh": .seventh,
        "eighth": .eighth,
        "ninth": .ninth,
        "tenth": .tenth,
        "last": .last,
        "back": .last,
        "middle": .middle,
        "some": .some,
        "every": .every,
        "all": .every,
    ]

    private static let nonClassFollowingOrdinal: Set<String> = [
        "of", "in", "to", "is", "and", "or", "then", "else", "end",
    ]

    private static let knownElementClasses: Set<String> = [
        "disk", "disks",
        "folder", "folders",
        "file", "files",
        "item", "items",
        "window", "windows",
        "document", "documents",
        "process", "processes",
        "container", "containers",
        "alias", "aliases",
        "character", "characters",
        "word", "words",
        "paragraph", "paragraphs",
        "line", "lines",
    ]

    private static let pluralElementClasses: Set<String> = [
        "disks", "folders", "files", "items", "windows", "documents",
        "processes", "containers", "aliases", "characters", "words", "paragraphs", "lines",
    ]

    private static let multiWordProperties: [[String]] = [
        ["startup", "disk"],
        ["free", "space"],
        ["creator", "type"],
        ["file", "type"],
        ["local", "volume"],
        ["creation", "date"],
        ["modification", "date"],
        ["entire", "contents"],
        ["system", "folder"],
        ["label", "index"],
    ]

    private static let clauseStopWords: Set<String> = [
        "of", "in", "to", "whose", "where", "then", "else", "end",
        "and", "or", "is", "equals", "equal", "contains", "contain",
        "starts", "begins", "ends", "comes", "as", "by", "from", "times",
        "saving", "at", "with", "without", "using", "replacing", "exists", "does",
    ]
}

/// A parser at the start of a `tell` block. An object, because a copy of the parser is too large for the stack frames
/// of nested blocks.
final class AppleScriptParserState: Sendable {
    let parser: AppleScriptParser
    /// How many `tell` blocks were found before this one.
    let tellCount: Int

    init(_ parser: borrowing AppleScriptParser) {
        (self.parser, tellCount) = parser.withoutTells()
    }
}
