// AppleScriptEvaluator.swift
// AppleScriptEngine
//
// Async, cooperative-thread-safe, WASI-compatible AppleScript interpreter executing
// parsed AST programs locally and dispatching target commands, properties, object
// specifiers (`'obj '`), and `whose` predicates (`'test'`) to remote Classic Macs via
// Program Linking (`AppleScriptSessionTransport`).
//
// Authoritative references:
// - *AppleScript Language Guide: English Dialect* (Apple Computer, 1993/1999),
//   Ch. 4–8 (Expressions, Object Specifiers, Control Flow, Handlers).
// - *Inside Macintosh: Interapplication Communication* (1993), Ch. 4–6 & Ch. 8.

import Foundation
import PPCToolbox

/// High-level pure-Swift AppleScript interpreter.
///
/// Execute scripts via ``run(_:transport:defaultTarget:)`` or evaluate a pre-parsed
/// ``AppleScriptProgram``. Supports full cooperative cancellation (`Task.checkCancellation()`)
/// so GUI **Stop** or CLI timeouts interrupt long loops and `delay` statements immediately.
public struct AppleScriptInterpreter: Sendable {
    /// Maximum recursion depth for user-defined handlers to prevent stack overflow.
    public static let maxCallDepth = 128

    /// Most levels of lists and records inside one another in a value, and of containers in a `tell` target.
    ///
    /// Same as `AEDescCodec.maxNestingDepth`, so every reply that can be decoded is allowed and anything
    /// deeper could not be sent. Printing, comparing, or releasing a value this deep fits on a 512 KB stack
    /// in an unoptimized build.
    public static let maxValueNesting = AEDescCodec.maxNestingDepth

    /// Parse and execute an AppleScript `source` string, automatically closing all
    /// transport sessions upon completion or error.
    public static func run(
        _ source: String,
        transport: (any AppleScriptSessionTransport)? = nil,
        defaultTarget: AppleScriptTargetSpec? = nil
    ) async throws -> AppleScriptExecutionResult {
        let program = try AppleScriptParser.parse(source)
        return try await evaluate(program, transport: transport, defaultTarget: defaultTarget)
    }

    /// Execute a pre-parsed ``AppleScriptProgram``.
    public static func evaluate(
        _ program: AppleScriptProgram,
        transport: (any AppleScriptSessionTransport)? = nil,
        defaultTarget: AppleScriptTargetSpec? = nil
    ) async throws -> AppleScriptExecutionResult {
        try await report(program, transport: transport, defaultTarget: defaultTarget).outcome.get()
    }

    /// Executes `program` like ``evaluate(_:transport:defaultTarget:)``, and also reports what a
    /// script did before it failed: the remote commands that ran are not undone by the error.
    public static func report(
        _ program: AppleScriptProgram,
        transport: (any AppleScriptSessionTransport)? = nil,
        defaultTarget: AppleScriptTargetSpec? = nil
    ) async -> AppleScriptRunReport {
        let runner = ExecutionContext(transport: transport, defaultTarget: defaultTarget)
        let outcome: Result<AppleScriptExecutionResult, any Error>
        do {
            outcome = .success(try await runner.execute(program))
        } catch {
            outcome = .failure(error)
        }
        if let transport {
            // Wait for it: `aft ppc run` ends right after this, and a session that was not closed stays open on
            // the Mac. In a task of its own, so that stopping the script does not also stop the closing.
            await Task { await transport.closeAll() }.value
        }
        return AppleScriptRunReport(outcome: outcome, logs: runner.logs, eventLog: runner.eventLog)
    }
}

/// The result of a script, with the logs that exist whether or not it succeeded.
public struct AppleScriptRunReport: Sendable {
    /// The result, or the error that ended the script.
    public let outcome: Result<AppleScriptExecutionResult, any Error>
    /// Messages of the `log` statements that ran.
    public let logs: [String]
    /// The Apple Events that were sent, ending with the error if there was one.
    public let eventLog: [AppleScriptEventLogEntry]
}

// MARK: - Execution Runtime

/// Runs one script, and holds its variables, handlers and the targets of its `tell` blocks.
private final class ExecutionContext {
    private enum ControlFlow: Error {
        case returnValue(AppleScriptValue)
        case exitRepeat
    }

    private struct ActiveTarget {
        let spec: AppleScriptTargetSpec
        let resolver: AppleScriptTermResolver
        /// Optional nested object specifier container when inside `tell folder "X" of startup disk`.
        let container: PPCToolbox.AEDesc
    }

    /// A user-defined handler and the names that refer to script-wide variables inside it.
    private struct Handler {
        let params: [String]
        let body: [AppleScriptStatement]
        let globals: Set<String>
        let location: AppleScriptSourceLocation
    }

    /// What one or more variables stand for. `set b to a` and a handler's parameter make another name for the same
    /// list or record, and only `copy` makes a second one (*AppleScript Language Guide*, Ch. 7, "Set").
    private final class Variable {
        private var ownValue: AppleScriptValue
        /// In `repeat with i in x`, the place in `x` that `i` stands for, which `set contents of i` changes.
        let origin: (list: Variable, index: Int)?
        /// How many lists are around that place. Each of them is a list in the next one, so values limit it too, but
        /// for lists that the script has since replaced.
        let depth: Int

        init(_ value: AppleScriptValue) {
            ownValue = value
            origin = nil
            depth = 0
        }

        /// The loop variable for the item at `index` of `list`.
        init(_ value: AppleScriptValue, at index: Int, of list: Variable) {
            ownValue = value
            origin = (list, index)
            depth = list.depth + 1
        }

        /// What the variable holds, or for a loop variable what is at its place in the list now.
        var value: AppleScriptValue {
            get {
                guard let origin, case .list(let items) = origin.list.value, items.indices.contains(origin.index) else {
                    return ownValue
                }
                return items[origin.index]
            }
            set { ownValue = newValue }
        }
    }

    /// Variables of one running handler call (*AppleScript Language Guide*, Ch. 8, "Scope of
    /// Script Variables and Properties"). Keys are lowercased names.
    private struct HandlerScope {
        var variables: [String: Variable]
        /// Names declared `local`, which are variables even before they have a value.
        var locals: Set<String> = []
        /// Names declared `global`, which bypass `variables`.
        var globals: Set<String>
    }

    private let transport: (any AppleScriptSessionTransport)?
    private let defaultTarget: AppleScriptTargetSpec?

    private var globalVars: [String: Variable] = [:]
    private var localScopes: [HandlerScope] = []
    private var handlers: [String: Handler] = [:]
    /// Names declared `global` at the top level so far. Handlers that follow the declaration see them.
    private var scriptGlobals: Set<String> = []
    /// Names declared `local` outside of handlers.
    private var scriptLocals: Set<String> = []
    private var targetStack: [ActiveTarget] = []
    private var lastResult: AppleScriptValue = .null
    private(set) var logs: [String] = []
    private(set) var eventLog: [AppleScriptEventLogEntry] = []
    private var loadedDictionaries: [AETEDictionary] = []
    /// One sentence for each program whose dictionary can't be read.
    private var dictionaryProblems: [String] = []
    /// The `tell application` blocks by their place in the script.
    private var tells: [AppleScriptSourceLocation: AppleScriptTellBlock] = [:]
    private var callDepth: Int = 0
    /// Whether the script's own statements have called its `run` handler.
    private var hasCalledRunHandler = false
    private var eventCounter: Int = 0
    private var lastPause = ContinuousClock.now

    init(transport: (any AppleScriptSessionTransport)?, defaultTarget: AppleScriptTargetSpec?) {
        self.transport = transport
        self.defaultTarget = defaultTarget
    }

    func execute(_ program: AppleScriptProgram) async throws -> AppleScriptExecutionResult {
        // First pass: hoist top-level `on handler(...)` declarations so handlers can be called before definition.
        // A top-level `global` declaration applies to the handlers after it, so collect both in order.
        for stmt in program.statements {
            switch stmt {
            case .globalDeclaration(let names, _):
                scriptGlobals.formUnion(names.map { $0.lowercased() })
            case .handlerDecl(let name, let params, let body, let location):
                handlers[name.lowercased()] = Handler(
                    params: params, body: body, globals: scriptGlobals, location: location
                )
            default:
                continue
            }
        }

        // If a default target was supplied, seed a base resolver (without eagerly opening network I/O).
        do {
            try await checkTells(program.tells)
            for stmt in program.statements {
                if case .handlerDecl = stmt { continue }
                try await executeStatement(stmt)
            }
            // Running a script sends it the `run` command, so its `on run` handler is the script's main part
            // (*AppleScript Language Guide*, "Run Handlers"). There are no arguments here: `on run argv` gets an
            // empty list.
            if let run = handlers["run"], !hasCalledRunHandler {
                lastResult = try await evalHandlerCall(
                    name: "run", argExprs: run.params.map { _ in .list([]) }, at: run.location
                )
            }
        } catch ControlFlow.returnValue(let val) {
            lastResult = val
        } catch ControlFlow.exitRepeat {
            throw AppleScriptError.runtimeError(message: "'exit repeat' used outside of a repeat loop.")
        } catch is CancellationError {
            recordEvent(kind: .error, target: currentTargetLabel, summary: "Cancelled", detail: "Execution stopped by user.")
            throw AppleScriptError.cancelled
        } catch let error as AppleScriptError {
            let err = dictionaryProblems.isEmpty ? error : error.unknownWord(adding: dictionaryProblems.joined(separator: " "))
            recordEvent(kind: .error, target: currentTargetLabel, summary: "Error (\(err.errorNumber))", detail: err.localizedDescription)
            throw err
        } catch {
            // Program Linking and network errors. They end the log and have a number like every other error.
            let failure = AppleScriptError(other: error)
            recordEvent(
                kind: .error, target: currentTargetLabel, summary: "Error (\(failure.errorNumber))",
                detail: failure.localizedDescription
            )
            throw failure
        }

        return AppleScriptExecutionResult(
            value: lastResult,
            logs: logs,
            eventLog: eventLog,
            dictionaries: loadedDictionaries
        )
    }

    // MARK: - Statement Execution

    private func executeStatements(_ statements: [AppleScriptStatement]) async throws {
        for stmt in statements {
            try checkNotCancelled()
            try await executeStatement(stmt)
        }
    }

    private func executeStatement(_ stmt: AppleScriptStatement) async throws {
        try checkNotCancelled()

        switch stmt {
        case .tell(let targetExpr, let body, let location):
            try await executeTell(targetExpr, body: body, at: location)

        case .set(let lvalue, let valueExpr, let loc):
            let val = try await evalExpression(valueExpr)
            if case .variable(let name) = lvalue, !isApplicationProperty(name), let variable = sharedVariable(valueExpr) {
                bind(name, to: variable)
            } else {
                try await assign(value: val, to: lvalue, at: loc)
            }
            lastResult = val

        case .copy(let valueExpr, let lvalue, let loc):
            // `copy` gives the variable a list or record of its own.
            let val = try await evalExpression(valueExpr)
            try await assign(value: val, to: lvalue, at: loc)
            lastResult = val

        case .ifStatement(let branches, let elseBody, let loc):
            var matched = false
            for branch in branches {
                let condVal = try await evalExpression(branch.condition)
                if try condVal.requireBoolean(at: loc) {
                    try await executeStatements(branch.body)
                    matched = true
                    break
                }
            }
            if !matched, let elseBody {
                try await executeStatements(elseBody)
            }

        case .repeatLoop(let kind, let body, let loc):
            try await executeRepeat(kind: kind, body: body, at: loc)

        case .exitRepeat:
            throw ControlFlow.exitRepeat

        case .tryStatement(let body, let msgVar, let numVar, let handlerBody, _):
            do {
                try await executeStatements(body)
            } catch let flow as ControlFlow {
                throw flow
            } catch is CancellationError {
                throw AppleScriptError.cancelled
            } catch {
                if let handlerBody {
                    let asErr = (error as? AppleScriptError) ?? AppleScriptError(other: error)
                    if let msgVar {
                        setVariable(msgVar, value: .string(asErr.message))
                    }
                    if let numVar {
                        setVariable(numVar, value: .integer(Int64(asErr.errorNumber)))
                    }
                    try await executeStatements(handlerBody)
                }
            }

        case .handlerDecl(let name, let params, let body, let location):
            handlers[name.lowercased()] = Handler(params: params, body: body, globals: scriptGlobals, location: location)

        case .globalDeclaration(let names, _):
            // Top-level declarations were collected before execution; variables there are global anyway.
            if !localScopes.isEmpty {
                localScopes[localScopes.count - 1].globals.formUnion(names.map { $0.lowercased() })
                localScopes[localScopes.count - 1].locals.subtract(names.map { $0.lowercased() })
            }

        case .localDeclaration(let names, _):
            if !localScopes.isEmpty {
                localScopes[localScopes.count - 1].globals.subtract(names.map { $0.lowercased() })
                localScopes[localScopes.count - 1].locals.formUnion(names.map { $0.lowercased() })
            } else {
                scriptLocals.formUnion(names.map { $0.lowercased() })
            }

        case .returnStatement(let expr, _):
            let val: AppleScriptValue
            if let expr {
                val = try await evalExpression(expr)
            } else {
                val = .null
            }
            throw ControlFlow.returnValue(val)

        case .delay(let secsExpr, let loc):
            let val = try await evalExpression(secsExpr)
            guard let seconds = val.asDouble, seconds >= 0 else {
                throw AppleScriptError.runtimeError(
                    message: "delay expects a non-negative number of seconds.",
                    number: -1700,
                    location: loc
                )
            }
            if seconds > 0 {
                let nanos = UInt64(min(seconds * 1_000_000_000.0, Double(UInt64.max / 2)))
                try await Task.sleep(nanoseconds: nanos)
            }

        case .log(let expr, _):
            let val = try await evalExpression(expr)
            let activeResolver = targetStack.last?.resolver ?? AppleScriptTermResolver()
            let formatted = switch val {
            // The text of a list has nothing between its items.
            case .list, .record: val.prettyAppleScriptDescription(resolver: activeResolver)
            default: val.stringValue
            }
            logs.append(formatted)
            switch val {
            case .string:
                recordEvent(kind: .log, target: currentTargetLabel, summary: "(* \(formatted) *)", detail: "")
            default:
                let pretty = val.prettyAppleScriptDescription(resolver: activeResolver)
                if pretty.contains("\n") {
                    recordEvent(kind: .log, target: currentTargetLabel, summary: "log", detail: pretty)
                } else {
                    recordEvent(kind: .log, target: currentTargetLabel, summary: "(* \(pretty) *)", detail: "")
                }
            }

        case .errorStatement(let msgExpr, let numExpr, _):
            let msg: String
            if let msgExpr {
                msg = (try await evalExpression(msgExpr)).stringValue
            } else {
                msg = "User error."
            }
            let num: Int32
            if let numExpr, let n = (try await evalExpression(numExpr)).asInteger {
                num = Int32(clamping: n)
            } else {
                num = -2700
            }
            throw AppleScriptError.scriptError(message: msg, number: num)

        case .expression(let expr, _):
            let val = try await evalExpression(expr)
            if val != .null {
                lastResult = val
            }
        }
    }

    // MARK: - `tell` Execution & Live `'aete'` Dictionary Loading

    private func targetSpec(application: AppleScriptExpr, machine: AppleScriptExpr?, zone: AppleScriptExpr?) async throws -> AppleScriptTargetSpec {
        let appName = (try await evalExpression(application)).stringValue
        let machineName: String? = if let machine {
            (try await evalExpression(machine)).stringValue
        } else {
            defaultTarget?.machine
        }
        let zoneName: String = if let zone {
            (try await evalExpression(zone)).stringValue
        } else {
            defaultTarget?.zone ?? "*"
        }
        return AppleScriptTargetSpec(
            application: appName,
            machine: machineName,
            zone: zoneName,
            // They belong to the default machine, not to one that the script names.
            auth: machine == nil && !appName.lowercased().hasPrefix("eppc://") ? defaultTarget?.auth : nil
        )
    }

    /// Parses the blocks with unknown words again, with the commands of their programs, before anything runs. A
    /// mistake in the last block must not show only after the first one has changed something on a Mac.
    ///
    /// A block whose program is named by a variable has to wait until it is reached.
    private func checkTells(_ blocks: [AppleScriptTellBlock]) async throws {
        for block in blocks { tells[block.location] = block }
        for block in blocks {
            guard let failure = block.failure, case .application(let name, let machine, let zone) = block.target else { continue }
            guard let transport else { throw failure }
            let isFixed = [name, machine, zone].allSatisfy { part in
                if case .string? = part { true } else { part == nil }
            }
            guard isFixed else { continue }
            let spec = try await targetSpec(application: name, machine: machine, zone: zone)
            let dictionaries = try await transport.fetchDictionaries(for: spec)
            await noteDictionaryProblem(of: spec)
            try await checkTells(try block.parse(with: dictionaries).tells)
        }
    }

    /// Says in the event log, once for each program, that its dictionary can't be read.
    private func noteDictionaryProblem(of spec: AppleScriptTargetSpec) async {
        guard let problem = await transport?.dictionaryProblem(for: spec) else { return }
        let note = "AfterTalk can't read the dictionary of \(EPPCURL.redactingPassword(in: spec.application)): \(problem)"
        guard !dictionaryProblems.contains(note) else { return }
        dictionaryProblems.append(note)
        recordEvent(kind: .error, target: spec.displayLabel, summary: "Can't read the dictionary", detail: note)
    }

    private func executeTell(
        _ targetExpr: TellTargetExpr, body: [AppleScriptStatement], at location: AppleScriptSourceLocation
    ) async throws {
        switch targetExpr {
        case .application(let nameExpr, let machineExpr, let zoneExpr):
            let spec = try await targetSpec(application: nameExpr, machine: machineExpr, zone: zoneExpr)
            let (appName, machineName) = (spec.application, spec.machine)
            recordEvent(
                kind: .tell,
                target: spec.displayLabel,
                summary: "tell application \"\(EPPCURL.redactingPassword(in: appName))\""
                    + (machineName.map { " of machine \"\(EPPCURL.redactingPassword(in: $0))\"" } ?? ""),
                detail: ""
            )

            // Fetch live 'aete' scripting dictionary for this target if transport is attached.
            var dictionaries: [AETEDictionary] = []
            if let transport {
                dictionaries = try await transport.fetchDictionaries(for: spec)
                await noteDictionaryProblem(of: spec)
                if !dictionaries.isEmpty {
                    for dict in dictionaries where !loadedDictionaries.contains(dict) {
                        loadedDictionaries.append(dict)
                    }
                    let suites = dictionaries.reduce(0) { $0 + $1.suites.count }
                    let events = dictionaries.reduce(0) { $0 + $1.totalEventCount }
                    recordEvent(
                        kind: .dictionaryLoaded,
                        target: spec.displayLabel,
                        summary: "Loaded live 'aete' dictionary (\(suites) suites, \(events) events)",
                        detail: dictionaries.flatMap(\.suites).map(\.name).joined(separator: ", ")
                    )
                }
            }

            // Read the block with the commands of this program.
            var statements = body
            if let block = tells[location], !dictionaries.isEmpty || block.failure != nil {
                let parsed = try block.parse(with: dictionaries)
                statements = parsed.body
                for inner in parsed.tells { tells[inner.location] = inner }
            }

            let resolver = AppleScriptTermResolver(dictionaries: dictionaries)
            targetStack.append(ActiveTarget(spec: spec, resolver: resolver, container: .null))
            defer { _ = targetStack.popLast() }
            try await executeStatements(statements)

        case .object(let objExpr):
            guard let parent = targetStack.last else {
                throw AppleScriptError.runtimeError(
                    message: "Cannot 'tell' an object outside of a `tell application` block."
                )
            }
            let containerDesc: PPCToolbox.AEDesc
            if case .objectRef(let refNode, let loc) = objExpr {
                containerDesc = try await buildContainerDesc(
                    try await evaluatingContainer(of: refNode),
                    resolver: parent.resolver, baseContainer: parent.container, at: loc
                )
            } else {
                let evaluated = try await evalExpression(objExpr)
                containerDesc = evaluated.toAEDesc(termResolver: parent.resolver)
            }
            // Each `tell` adds to the container of the one around it, and a handler that calls itself
            // can repeat that, so limit the chain as well. It could not be sent beyond this anyway.
            var levels = 0
            var outer = containerDesc
            while case .objectSpecifier(let spec) = outer {
                levels += 1
                outer = spec.container
            }
            guard levels <= AppleScriptInterpreter.maxValueNesting else {
                throw nestingError("'tell' targets are", at: nil)
            }
            targetStack.append(ActiveTarget(spec: parent.spec, resolver: parent.resolver, container: containerDesc))
            defer { _ = targetStack.popLast() }
            try await executeStatements(body)
        }
    }

    // MARK: - `repeat` Loops

    private func executeRepeat(
        kind: RepeatKind,
        body: [AppleScriptStatement],
        at loc: AppleScriptSourceLocation
    ) async throws {
        do {
            switch kind {
            case .forever:
                while true {
                    try await checkLoopCancelled()
                    try await executeStatements(body)
                }

            case .times(let countExpr):
                let countVal = try await evalExpression(countExpr)
                guard let count = countVal.asInteger else {
                    throw AppleScriptError.runtimeError(
                        message: "repeat <count> times requires an integer count.",
                        number: -1700,
                        location: loc
                    )
                }
                if count > 0 {
                    for _ in 0..<count {
                        try await checkLoopCancelled()
                        try await executeStatements(body)
                    }
                }

            case .whileCondition(let condExpr):
                while true {
                    try await checkLoopCancelled()
                    let cond = try await evalExpression(condExpr)
                    guard try cond.requireBoolean(at: loc) else { break }
                    try await executeStatements(body)
                }

            case .untilCondition(let condExpr):
                while true {
                    try await checkLoopCancelled()
                    let cond = try await evalExpression(condExpr)
                    if try cond.requireBoolean(at: loc) { break }
                    try await executeStatements(body)
                }

            case .withRange(let variable, let fromExpr, let toExpr, let byExpr):
                let fromVal = try await evalExpression(fromExpr)
                let toVal = try await evalExpression(toExpr)
                guard let start = fromVal.asInteger, let stop = toVal.asInteger else {
                    throw AppleScriptError.runtimeError(
                        message: "repeat with ... from ... to requires integer bounds.",
                        number: -1700,
                        location: loc
                    )
                }
                let step: Int64
                if let byExpr {
                    guard let s = (try await evalExpression(byExpr)).asInteger, s != 0 else {
                        throw AppleScriptError.runtimeError(
                            message: "repeat 'by' step must be a non-zero integer.",
                            number: -1700,
                            location: loc
                        )
                    }
                    step = s
                } else {
                    step = 1
                }
                var i = start
                while (step > 0 && i <= stop) || (step < 0 && i >= stop) {
                    try await checkLoopCancelled()
                    setVariable(variable, value: .integer(i))
                    try await executeStatements(body)
                    // Past the Int64 range there is no further value that could still be in bounds.
                    let (next, overflow) = i.addingReportingOverflow(step)
                    if overflow { break }
                    i = next
                }

            case .withIn(let variable, let listExpr):
                let seqVal = try await evalExpression(listExpr)
                let items: [AppleScriptValue]
                let list: Variable?
                switch seqVal {
                case .list(let arr): (items, list) = (arr.elements, sharedVariable(listExpr))
                default: (items, list) = ([seqVal], nil)
                }
                if let list, list.depth >= AppleScriptInterpreter.maxValueNesting {
                    throw nestingError("Loop variables are", at: nil)
                }
                for (index, item) in items.enumerated() {
                    try await checkLoopCancelled()
                    bind(variable, to: list.map { Variable(item, at: index, of: $0) } ?? Variable(item))
                    try await executeStatements(body)
                }
            }
        } catch ControlFlow.exitRepeat {
            // Normal loop exit
        }
    }

    // MARK: - Nesting Limit

    /// Returns a list or record that was just built or changed, or throws if it nests past
    /// ``AppleScriptInterpreter/maxValueNesting``. The depth is stored with the value, so this is cheap.
    private func checkedNesting(_ value: AppleScriptValue, at loc: AppleScriptSourceLocation?) throws -> AppleScriptValue {
        guard value.nesting <= AppleScriptInterpreter.maxValueNesting else {
            throw nestingError("Lists and records are", at: loc)
        }
        return value
    }

    /// -2706 is the stack overflow error, also used for handler recursion.
    private func nestingError(_ subject: String, at loc: AppleScriptSourceLocation?) -> AppleScriptError {
        .runtimeError(
            message: "\(subject) nested too deeply (more than \(AppleScriptInterpreter.maxValueNesting) levels).",
            number: -2706,
            location: loc
        )
    }

    // MARK: - Assignment (`set` / `copy`)

    private func assign(
        value: AppleScriptValue,
        to lvalue: AppleScriptLValue,
        at loc: AppleScriptSourceLocation
    ) async throws {
        switch lvalue {
        case .variable(let name):
            if isApplicationProperty(name) {
                try await assign(value: value, to: .objectReference(.property(name: name.lowercased(), of: .root)), at: loc)
                return
            }
            setVariable(name, value: value)

        case .listElement(let listVar, let indexExpr):
            if lookupVariable(listVar) == nil, !targetStack.isEmpty {
                // Not a variable of this script: a property of the application, such as `selection`.
                let container = ObjectRefNode.property(name: listVar, of: .root)
                try await assign(
                    value: value,
                    to: .objectReference(.elementIndex(className: "item", index: indexExpr, of: container)),
                    at: loc
                )
                return
            }
            guard case .list(var arr)? = lookupVariable(listVar) else {
                throw AppleScriptError.runtimeError(
                    message: "Variable '\(listVar)' is not a list.",
                    number: -1700,
                    location: loc
                )
            }
            guard let rawIdx = (try await evalExpression(indexExpr)).asInteger else {
                throw AppleScriptError.runtimeError(
                    message: "List index must be an integer.",
                    number: -1700,
                    location: loc
                )
            }
            let zeroIdx = try resolveAppleScriptIndex(rawIdx, count: arr.count, at: loc)
            arr.replace(at: zeroIdx, with: value)
            try updateVariable(listVar, value: checkedNesting(.list(arr), at: loc), at: loc)

        case .objectReference(let refNode):
            if try setContentsOfLoopItem(refNode, to: value, at: loc) { return }
            let refNode = try await evaluatingIndexesIntoVariable(refNode)
            if try setPartOfVariable(refNode, to: value, at: loc) { return }

            // Remote Apple Event `core`/`setd` (`Set Data`)
            guard let target = targetStack.last else {
                throw AppleScriptError.runtimeError(
                    message: "Cannot set object property outside of a `tell` block.",
                    number: -1708,
                    location: loc
                )
            }
            let objSpec = try await buildObjectSpecifier(
                try await evaluatingContainer(of: refNode),
                resolver: target.resolver, baseContainer: target.container, at: loc
            )
            let setEvent = PPCToolbox.AppleEvent(
                eventClass: AEConstants.classCore,
                eventID: AEConstants.eventSetData,
                parameters: [
                    AERecordField(keyword: AEConstants.keyDirectObject, value: .objectSpecifier(objSpec)),
                    AERecordField(keyword: AEConstants.keyAEData, value: value.toAEDesc(termResolver: target.resolver)),
                ]
            )
            _ = try await dispatchAppleEvent(setEvent, to: target, expectReply: true)
        }
    }

    /// `set contents of i to x` in `repeat with i in myList` changes the item of the list (*AppleScript Language Guide*,
    /// "repeat with (in list)"). Returns whether `reference` is that.
    private func setContentsOfLoopItem(
        _ reference: ObjectRefNode, to value: AppleScriptValue, at loc: AppleScriptSourceLocation
    ) throws -> Bool {
        guard case .property(let property, .containerExpr(.identifier(let name, _))) = reference,
              property.lowercased() == "contents", let item = variable(name), let (list, index) = item.origin,
              case .list(let items) = list.value, items.indices.contains(index) else { return false }
        try store(value, in: item, at: loc)
        return true
    }

    /// Changes what `variable` holds. If it stands for an item of a list, as in `repeat with row in table`, the list
    /// changes too, and so does the list that this one is an item of.
    private func store(_ value: AppleScriptValue, in variable: Variable, at loc: AppleScriptSourceLocation) throws {
        var changes = [(variable, value)]
        var origin = variable.origin
        var part = value
        while let (list, index) = origin, case .list(var items) = list.value, items.indices.contains(index) {
            items.replace(at: index, with: part)
            part = try checkedNesting(.list(items), at: loc)
            changes.append((list, part))
            origin = list.origin
        }
        // Nothing changes if the result is nested too deep.
        for (variable, value) in changes { variable.value = value }
    }

    /// The name of the variable that `reference` starts from, if it holds a list or record.
    private func variableHoldingParts(_ reference: ObjectRefNode) -> String? {
        switch reference {
        case .containerExpr(.identifier(let name, _)):
            switch lookupVariable(name) {
            case .list, .record: name
            default: nil
            }
        case .property(_, let inner), .elementIndex(_, _, let inner), .elementOrdinal(_, _, let inner),
             .elementName(_, _, let inner), .elementID(_, _, let inner), .elementRange(_, _, _, let inner),
             .filtered(let inner, _):
            variableHoldingParts(inner)
        default: nil
        }
    }

    /// `reference` with its index expressions replaced by their values, if it leads into a list or record of the script.
    /// They must run only once, also if the reference ends in an object of an application.
    private func evaluatingIndexesIntoVariable(_ reference: ObjectRefNode) async throws -> ObjectRefNode {
        guard variableHoldingParts(reference) != nil else { return reference }
        switch reference {
        case .property(let name, let inner):
            return .property(name: name, of: try await evaluatingIndexesIntoVariable(inner))
        case .elementOrdinal(let cls, let ordinal, let inner):
            return .elementOrdinal(className: cls, ordinal: ordinal, of: try await evaluatingIndexesIntoVariable(inner))
        case .elementIndex(let cls, let index, let inner):
            let value = try await evalExpression(index)
            return .elementIndex(className: cls, index: .evaluated(value), of: try await evaluatingIndexesIntoVariable(inner))
        default:
            return reference
        }
    }

    /// Changes a part of a list or record in a variable: `set item 1 of item 2 of x to 9`, `set b of a of r to 5`,
    /// `set end of x to 3`.
    ///
    /// Returns `false` if the variable isn't a list or record, or if an item on the way is an object of an application,
    /// as in `set name of item 1 of theFiles to "a"`. Then the application has to change it.
    private func setPartOfVariable(
        _ reference: ObjectRefNode, to value: AppleScriptValue, at loc: AppleScriptSourceLocation
    ) throws -> Bool {
        guard let name = variableHoldingParts(reference), let whole = lookupVariable(name) else { return false }
        // From the variable to the part that is set.
        var steps: [ObjectRefNode] = []
        var node = reference
        while true {
            switch node {
            case .property(_, let inner), .elementIndex(_, _, let inner), .elementOrdinal(_, _, let inner):
                steps.insert(node, at: 0)
                node = inner
                continue
            case .containerExpr:
                break
            default:
                return false
            }
            break
        }
        guard let changed = try replacing(steps[...], in: whole, with: value, at: loc) else { return false }
        try updateVariable(name, value: changed, at: loc)
        return true
    }

    /// `container` with the part that `steps` lead to replaced, or `nil` if they lead into an object of an application.
    private func replacing(
        _ steps: ArraySlice<ObjectRefNode>, in container: AppleScriptValue, with value: AppleScriptValue,
        at loc: AppleScriptSourceLocation
    ) throws -> AppleScriptValue? {
        guard let step = steps.first else { return value }
        let rest = steps.dropFirst()
        let notFound = AppleScriptError.runtimeError(
            message: "Can't set that part of a list or record.", number: -10006, location: loc
        )
        switch (container, step) {
        case (.objectSpecifier, _):
            return nil

        case (.record(let record), .property(let key, _)):
            var fields = record.fields
            if let index = fields.firstIndex(where: { AppleScriptRecord.isSameKey($0.key, key) }) {
                guard let part = try replacing(rest, in: fields[index].value, with: value, at: loc) else { return nil }
                fields[index].value = part
            } else if rest.isEmpty {
                fields.append((key: key, value: value))
            } else {
                throw AppleScriptError.runtimeError(message: "Can't get \(key) of record.", number: -1728, location: loc)
            }
            return try checkedNesting(.record(AppleScriptRecord(fields)), at: loc)

        case (.list(var items), .property(let place, _)):
            // These two add an item (*AppleScript Language Guide*, "List").
            guard rest.isEmpty, ["end", "beginning"].contains(place.lowercased()) else { throw notFound }
            items.insert(value, atEnd: place.lowercased() == "end")
            return try checkedNesting(.list(items), at: loc)

        case (.list(var items), .elementIndex(let cls, let expr, _)) where cls.lowercased() == "item":
            guard case .evaluated(let position) = expr, let position = position.asInteger else { throw notFound }
            let index = try resolveAppleScriptIndex(position, count: items.count, at: loc)
            guard let part = try replacing(rest, in: items[index], with: value, at: loc) else { return nil }
            items.replace(at: index, with: part)
            return try checkedNesting(.list(items), at: loc)

        case (.list(var items), .elementOrdinal(let cls, let ordinal, _)) where cls.lowercased() == "item" && ordinal != .every:
            // The place instead of the item itself.
            let places = AppleScriptList(items.indices.map { .integer(Int64($0)) })
            guard case .integer(let index) = try selectOrdinal(ordinal, from: places, at: loc),
                  let part = try replacing(rest, in: items[Int(index)], with: value, at: loc) else { return nil }
            items.replace(at: Int(index), with: part)
            return try checkedNesting(.list(items), at: loc)

        default:
            throw notFound
        }
    }

    // MARK: - Expression Evaluation

    private func evalExpression(_ expr: AppleScriptExpr, resolveRemoteObjects: Bool = true) async throws -> AppleScriptValue {
        try checkNotCancelled()

        switch expr {
        case .integer(let i): return .integer(i)
        case .real(let d): return .real(d)
        case .string(let s): return .string(s)
        case .boolean(let b): return .boolean(b)
        case .null: return .null
        case .missingValue: return .missingValue
        case .evaluated(let value): return value

        case .list(let items):
            var out: [AppleScriptValue] = []
            out.reserveCapacity(items.count)
            for item in items {
                out.append(try await evalExpression(item))
            }
            return try checkedNesting(.list(AppleScriptList(out)), at: nil)

        case .record(let pairs):
            var out: [(key: String, value: AppleScriptValue)] = []
            out.reserveCapacity(pairs.count)
            for pair in pairs {
                out.append((key: pair.key, value: try await evalExpression(pair.value)))
            }
            return try checkedNesting(.record(AppleScriptRecord(out)), at: nil)

        case .rawChevron(let inner, let loc):
            return try rawCodeValue(inner, at: loc)

        case .identifier(let name, let loc):
            return try await evalIdentifier(name, resolveRemoteObjects: resolveRemoteObjects, at: loc)

        case .unary(let op, let operand, let loc):
            let v = try await evalExpression(operand)
            switch op {
            case .negate:
                switch v {
                case .integer(let i):
                    let (negated, overflow) = Int64(0).subtractingReportingOverflow(i)
                    return overflow ? .real(-Double(i)) : .integer(negated)
                case .real(let d): return .real(-d)
                default:
                    throw AppleScriptError.runtimeError(
                        message: "Can't negate \(v.appleScriptDescription).",
                        number: -1700,
                        location: loc
                    )
                }
            case .logicalNot:
                return .boolean(!(try v.requireBoolean(at: loc)))
            }

        case .binary(let op, let leftExpr, let rightExpr, let loc):
            return try await evalBinary(op: op, leftExpr: leftExpr, rightExpr: rightExpr, at: loc)

        case .coerce(let inner, let typeName, let loc):
            let v = try await evalExpression(inner)
            // `as list` puts a record inside a new list.
            return try checkedNesting(v.coerced(to: typeName, at: loc), at: loc)

        case .handlerCall(let name, let argExprs, let loc):
            return try await evalHandlerCall(name: name, argExprs: argExprs, at: loc)

        case .objectRef(let refNode, let loc):
            return try await evalObjectRef(refNode, resolveRemoteObjects: resolveRemoteObjects, at: loc)

        case .getExpr(let inner, _):
            let val = try await evalExpression(inner, resolveRemoteObjects: false)
            if case .objectSpecifier(let spec) = val, let target = targetStack.last {
                return try await sendGetData(spec, to: target)
            }
            // Anything else was found locally. It must not be evaluated again: `f()` in `get item 1 of f()` runs once.
            return val

        case .countExpr(let elementClass, let targetExpr, let loc):
            return try await evalCount(elementClass: elementClass, targetExpr: targetExpr, at: loc)

        case .existsExpr(let targetExpr, let loc):
            return try await evalExists(targetExpr: targetExpr, at: loc)

        case .command(let verb, let directExpr, let params, let loc):
            return try await evalCommand(verb: verb, directExpr: directExpr, parameters: params, at: loc)
        }
    }

    private func evalIdentifier(
        _ name: String,
        resolveRemoteObjects: Bool,
        at loc: AppleScriptSourceLocation
    ) async throws -> AppleScriptValue {
        let lower = name.lowercased()

        // 1. Built-in AppleScript constants
        switch lower {
        case "return": return .string("\r")
        case "linefeed": return .string("\n")
        case "tab": return .string("\t")
        case "space": return .string(" ")
        case "quote": return .string("\"")
        case "result": return lastResult
        case "it":
            if let target = targetStack.last {
                if case .objectSpecifier(let spec) = target.container {
                    return .objectSpecifier(spec)
                }
            }
            return .null
        default:
            break
        }

        // 2. Local / global variables
        if let val = lookupVariable(name) {
            return val
        }

        // 3. Inside an active `tell` block: check live `'aete'` properties, enumerators, and parameterless verbs
        if let target = targetStack.last {
            if let propCode = target.resolver.resolvePropertyCode(named: lower) {
                let spec = AEObjectSpecifier.property(propCode, of: target.container)
                return resolveRemoteObjects ? (try await sendGetData(spec, to: target)) : .objectSpecifier(spec)
            }
            if let enumCode = target.resolver.resolveEnumeratorCode(named: lower) {
                return .enumerated(enumCode)
            }
            if let classCode = target.resolver.resolveClassCode(named: lower) {
                return .typeCode(classCode)
            }
            if let resolvedVerb = target.resolver.resolveVerb(named: lower) {
                let ev = PPCToolbox.AppleEvent(eventClass: resolvedVerb.eventClass, eventID: resolvedVerb.eventID)
                return try await dispatchAppleEvent(ev, to: target, expectReply: true)
            }
        }

        throw AppleScriptError.runtimeError(
            message: "The variable \(name) is not defined.",
            number: -2753,
            location: loc
        )
    }

    // MARK: - Binary Operators

    /// Operands of `div` and `mod`: exact integers, or reals as soon as one of them is a real.
    /// Rounding a real operand first would make `7.5 div 2` four instead of three.
    private enum DivisionOperands {
        case integers(Int64, Int64)
        case reals(Double, Double)

        init?(_ lhs: AppleScriptValue, _ rhs: AppleScriptValue) {
            func exact(_ value: AppleScriptValue) -> Int64? {
                if case .real = value { return nil }
                return value.asInteger
            }
            if let a = exact(lhs), let b = exact(rhs) {
                self = .integers(a, b)
            } else if let a = lhs.asDouble ?? lhs.asInteger.map(Double.init),
                      let b = rhs.asDouble ?? rhs.asInteger.map(Double.init) {
                self = .reals(a, b)
            } else {
                return nil
            }
        }

        var isDivisionByZero: Bool {
            switch self {
            case .integers(_, let b): return b == 0
            case .reals(_, let b): return b == 0
            }
        }
    }

    private func evalBinary(
        op: AppleScriptBinaryOp,
        leftExpr: AppleScriptExpr,
        rightExpr: AppleScriptExpr,
        at loc: AppleScriptSourceLocation
    ) async throws -> AppleScriptValue {
        // Short-circuit boolean operators
        if op == .logicalAnd {
            let l = try await evalExpression(leftExpr).requireBoolean(at: loc)
            if !l { return .boolean(false) }
            let r = try await evalExpression(rightExpr).requireBoolean(at: loc)
            return .boolean(r)
        }
        if op == .logicalOr {
            let l = try await evalExpression(leftExpr).requireBoolean(at: loc)
            if l { return .boolean(true) }
            let r = try await evalExpression(rightExpr).requireBoolean(at: loc)
            return .boolean(r)
        }

        let lhs = try await evalExpression(leftExpr)
        let rhs = try await evalExpression(rightExpr)

        switch op {
        case .add:
            return try numericBinary(lhs, rhs, intOp: { $0.addingReportingOverflow($1) }, doubleOp: +, at: loc)
        case .subtract:
            return try numericBinary(lhs, rhs, intOp: { $0.subtractingReportingOverflow($1) }, doubleOp: -, at: loc)
        case .multiply:
            return try numericBinary(lhs, rhs, intOp: { $0.multipliedReportingOverflow(by: $1) }, doubleOp: *, at: loc)
        case .divide:
            guard let a = lhs.asDouble, let b = rhs.asDouble else {
                throw AppleScriptError.runtimeError(message: "Cannot divide non-numeric values.", number: -1700, location: loc)
            }
            guard b != 0 else {
                throw AppleScriptError.runtimeError(message: "Can't divide by zero.", number: -2701, location: loc)
            }
            return .real(a / b)
        case .intDivide:
            guard let operands = DivisionOperands(lhs, rhs) else {
                throw AppleScriptError.runtimeError(message: "'div' requires numeric operands.", number: -1700, location: loc)
            }
            guard !operands.isDivisionByZero else {
                throw AppleScriptError.runtimeError(message: "Can't divide by zero.", number: -2701, location: loc)
            }
            guard case .integers(let a, let b) = operands else {
                guard case .reals(let a, let b) = operands else { return .null }
                let quotient = (a / b).rounded(.towardZero)
                return Int64(exactly: quotient).map { .integer($0) } ?? .real(quotient)
            }
            // Int64.min div -1 is the one quotient outside the Int64 range.
            let (quotient, overflow) = a.dividedReportingOverflow(by: b)
            return overflow ? .real(Double(a) / Double(b)) : .integer(quotient)
        case .modulo:
            guard let operands = DivisionOperands(lhs, rhs) else {
                throw AppleScriptError.runtimeError(message: "'mod' requires numeric operands.", number: -1700, location: loc)
            }
            guard !operands.isDivisionByZero else {
                throw AppleScriptError.runtimeError(message: "Can't divide by zero.", number: -2701, location: loc)
            }
            guard case .integers(let a, let b) = operands else {
                guard case .reals(let a, let b) = operands else { return .null }
                return .real(a.truncatingRemainder(dividingBy: b))
            }
            // Every remainder by -1 is 0, but `Int64.min % -1` traps because its quotient overflows.
            return .integer(b == -1 ? 0 : a % b)
        case .power:
            guard let a = lhs.asDouble, let b = rhs.asDouble else {
                throw AppleScriptError.runtimeError(message: "'^' requires numeric operands.", number: -1700, location: loc)
            }
            return .real(AppleScriptValue.power(a, b))

        case .concatenate:
            return try checkedNesting(concatenate(lhs, rhs), at: loc)

        case .equal:
            return .boolean(AppleScriptValue.appleScriptEquals(lhs, rhs))
        case .notEqual:
            return .boolean(!AppleScriptValue.appleScriptEquals(lhs, rhs))
        case .less:
            return .boolean(try AppleScriptValue.compareOrdered(lhs, rhs, at: loc) < 0)
        case .lessEqual:
            return .boolean(try AppleScriptValue.compareOrdered(lhs, rhs, at: loc) <= 0)
        case .greater:
            return .boolean(try AppleScriptValue.compareOrdered(lhs, rhs, at: loc) > 0)
        case .greaterEqual:
            return .boolean(try AppleScriptValue.compareOrdered(lhs, rhs, at: loc) >= 0)

        case .contains:
            return .boolean(evalContains(haystack: lhs, needle: rhs))
        case .doesNotContain:
            return .boolean(!evalContains(haystack: lhs, needle: rhs))
        case .isIn:
            return .boolean(evalContains(haystack: rhs, needle: lhs))
        case .isNotIn:
            return .boolean(!evalContains(haystack: rhs, needle: lhs))
        case .startsWith:
            if case .list(let items) = lhs {
                let start = Self.elements(of: rhs)
                return .boolean(Self.sublist(start, isAt: 0, of: items.elements))
            }
            return .boolean(lhs.stringValue.lowercased().hasPrefix(rhs.stringValue.lowercased()))
        case .endsWith:
            if case .list(let items) = lhs {
                let end = Self.elements(of: rhs)
                return .boolean(Self.sublist(end, isAt: items.count - end.count, of: items.elements))
            }
            return .boolean(lhs.stringValue.lowercased().hasSuffix(rhs.stringValue.lowercased()))

        case .logicalAnd, .logicalOr:
            return .boolean(false) // handled above
        }
    }

    /// The integer that a value is, or that its text says: `"3" + 4` is 7, not 7.0.
    private static func wholeNumber(_ value: AppleScriptValue) -> Int64? {
        switch value {
        case .integer, .string: value.asInteger
        default: nil
        }
    }

    /// Applies `+`, `-`, or `*`. Two integers give an integer while the result fits `Int64`;
    /// otherwise the result becomes a real, as AppleScript does when a number outgrows its integer
    /// class (*AppleScript Language Guide*, Ch. 3, "Integer").
    private func numericBinary(
        _ lhs: AppleScriptValue,
        _ rhs: AppleScriptValue,
        intOp: (Int64, Int64) -> (partialValue: Int64, overflow: Bool),
        doubleOp: (Double, Double) -> Double,
        at loc: AppleScriptSourceLocation
    ) throws -> AppleScriptValue {
        if let a = Self.wholeNumber(lhs), let b = Self.wholeNumber(rhs) {
            let result = intOp(a, b)
            return result.overflow ? .real(doubleOp(Double(a), Double(b))) : .integer(result.partialValue)
        }
        guard let a = lhs.asDouble, let b = rhs.asDouble else {
            throw AppleScriptError.runtimeError(
                message: "Can't perform arithmetic on \(lhs.appleScriptDescription) and \(rhs.appleScriptDescription).",
                number: -1700,
                location: loc
            )
        }
        return .real(doubleOp(a, b))
    }

    /// Applies `&` (*AppleScript Language Guide*, Ch. 6, "Concatenation"): the result is text only if the left
    /// operand is text; two records make a record; anything else makes a list.
    private func concatenate(_ lhs: AppleScriptValue, _ rhs: AppleScriptValue) -> AppleScriptValue {
        switch (lhs, rhs) {
        case (.list(let a), .list(let b)):
            var joined = a
            joined.append(contentsOf: b)
            return .list(joined)
        case (.list(let a), _):
            var joined = a
            joined.append(contentsOf: [rhs])
            return .list(joined)
        case (.record(let a), .record(let b)):
            var merged = a.fields
            for pair in b where !merged.contains(where: { AppleScriptRecord.isSameKey($0.key, pair.key) }) {
                merged.append(pair)
            }
            return .record(AppleScriptRecord(merged))
        case (.string, _), (.null, _), (.missingValue, .string):
            return .string(lhs.stringValue + rhs.stringValue)
        default:
            return .list(AppleScriptList([lhs] + Self.elements(of: rhs)))
        }
    }

    /// The items of a list, or a value as the only item of one.
    private static func elements(of value: AppleScriptValue) -> [AppleScriptValue] {
        if case .list(let items) = value { return items.elements }
        return [value]
    }

    /// Whether `part` is found in `items` from position `start` on.
    private static func sublist(_ part: [AppleScriptValue], isAt start: Int, of items: [AppleScriptValue]) -> Bool {
        guard start >= 0, part.count <= items.count - start else { return false }
        return part.indices.allSatisfy { AppleScriptValue.appleScriptEquals(items[start + $0], part[$0]) }
    }

    private func evalContains(haystack: AppleScriptValue, needle: AppleScriptValue) -> Bool {
        switch haystack {
        case .string(let s):
            return s.lowercased().contains(needle.stringValue.lowercased())
        case .list(let items):
            // A list contains another one if its items appear in it in a row (*AppleScript Language Guide*,
            // Ch. 6, "Contains, Is Contained By").
            let part = Self.elements(of: needle)
            guard part.count <= items.count else { return false }
            return (0...(items.count - part.count)).contains { Self.sublist(part, isAt: $0, of: items.elements) }
        case .record(let fields):
            guard case .record(let part) = needle else { return false }
            return AppleScriptValue.recordContains(fields, part)
        default:
            return false
        }
    }

    // MARK: - User Handlers (`on foo(...) ... end foo`)

    private func evalHandlerCall(
        name: String,
        argExprs: [AppleScriptExpr],
        at loc: AppleScriptSourceLocation
    ) async throws -> AppleScriptValue {
        guard let handler = handlers[name.lowercased()] else {
            throw AppleScriptError.runtimeError(
                message: "Handler '\(name)' is not defined.",
                number: -1708,
                location: loc
            )
        }
        guard callDepth < AppleScriptInterpreter.maxCallDepth else {
            throw AppleScriptError.runtimeError(
                message: "Maximum handler recursion depth (\(AppleScriptInterpreter.maxCallDepth)) exceeded.",
                number: -2706,
                location: loc
            )
        }

        if name.lowercased() == "run" { hasCalledRunHandler = true }
        var evaluatedArgs: [Variable] = []
        evaluatedArgs.reserveCapacity(argExprs.count)
        for arg in argExprs {
            let value = try await evalExpression(arg)
            evaluatedArgs.append(sharedVariable(arg) ?? Variable(value))
        }

        var frame: [String: Variable] = [:]
        for (idx, paramName) in handler.params.enumerated() {
            frame[paramName.lowercased()] = idx < evaluatedArgs.count ? evaluatedArgs[idx] : Variable(.null)
        }

        try await checkLoopCancelled()
        callDepth += 1
        // A parameter hides a script-wide variable of the same name.
        localScopes.append(HandlerScope(variables: frame, globals: handler.globals.subtracting(frame.keys)))
        let savedResult = lastResult
        lastResult = .null
        defer {
            _ = localScopes.popLast()
            callDepth -= 1
        }

        do {
            try await executeStatements(handler.body)
            let implicitRet = lastResult
            lastResult = savedResult
            return implicitRet
        } catch ControlFlow.returnValue(let val) {
            lastResult = savedResult
            return val
        } catch ControlFlow.exitRepeat {
            // The parser refuses this. A program built by hand must not end the caller's loop either.
            throw AppleScriptError.runtimeError(message: "'exit repeat' used outside of a repeat loop.", location: loc)
        }
    }

    // MARK: - Local & Remote Object Specifier Evaluation

    private func evalObjectRef(
        _ node: ObjectRefNode,
        resolveRemoteObjects: Bool,
        at loc: AppleScriptSourceLocation
    ) async throws -> AppleScriptValue {
        let node = try await evaluatingContainer(of: node)
        // 1. Check if this objectRef targets a local AppleScript value (list, string, record)
        if let localVal = try await tryEvalLocalObjectRef(node, at: loc) {
            return localVal
        }

        // 2. Otherwise build a Classic Mac OS `'obj '` Object Specifier against the active `tell` target
        guard let target = targetStack.last else {
            throw AppleScriptError.runtimeError(
                message: "Object specifier requires an active `tell application` block.",
                number: -1708,
                location: loc
            )
        }
        let spec = try await buildObjectSpecifier(node, resolver: target.resolver, baseContainer: target.container, at: loc)
        if resolveRemoteObjects {
            return try await sendGetData(spec, to: target)
        }
        return .objectSpecifier(spec)
    }

    /// Runs the expression that a reference starts from, such as `f()` in `item 1 of f()`, and returns the
    /// reference with the result in its place.
    ///
    /// The result decides whether the reference is resolved here or by the application, and either way the
    /// expression must run only once. Names stay as they are, because a name can be a property of the application.
    private func evaluatingContainer(of node: ObjectRefNode) async throws -> ObjectRefNode {
        switch node {
        case .root:
            return node
        case .containerExpr(let expr):
            switch expr {
            case .handlerCall, .command, .getExpr, .countExpr, .existsExpr, .unary, .binary, .coerce:
                return .containerExpr(.evaluated(try await evalExpression(expr)))
            default:
                return node
            }
        case .property(let name, let inner):
            return .property(name: name, of: try await evaluatingContainer(of: inner))
        case .elementIndex(let cls, let index, let inner):
            return .elementIndex(className: cls, index: index, of: try await evaluatingContainer(of: inner))
        case .elementOrdinal(let cls, let ordinal, let inner):
            return .elementOrdinal(className: cls, ordinal: ordinal, of: try await evaluatingContainer(of: inner))
        case .elementName(let cls, let name, let inner):
            return .elementName(className: cls, name: name, of: try await evaluatingContainer(of: inner))
        case .elementID(let cls, let id, let inner):
            return .elementID(className: cls, id: id, of: try await evaluatingContainer(of: inner))
        case .elementRange(let cls, let from, let to, let inner):
            return .elementRange(className: cls, from: from, to: to, of: try await evaluatingContainer(of: inner))
        case .filtered(let base, let predicate):
            return .filtered(base: try await evaluatingContainer(of: base), predicate: predicate)
        }
    }

    /// Evaluate local list/string/record accesses (`item 1 of myList`, `first item of myList`,
    /// `length of myList`, `character 2 of myStr`, `foo of myRecord`, `myList's length`).
    private func tryEvalLocalObjectRef(
        _ node: ObjectRefNode,
        at loc: AppleScriptSourceLocation
    ) async throws -> AppleScriptValue? {
        switch node {
        case .property(let propName, let container):
            guard let owner = try await tryEvalLocalContainer(container, at: loc) else { return nil }
            let lower = propName.lowercased()
            switch owner {
            case .list(let arr):
                if lower == "length" || lower == "count" { return .integer(Int64(arr.count)) }
                if lower == "rest" { return .list(AppleScriptList(Array(arr.dropFirst()))) }
                if lower == "reverse" { return .list(AppleScriptList(arr.reversed())) }
            case .string(let s):
                if lower == "length" || lower == "count" { return .integer(Int64(s.count)) }
            case .record(let fields):
                if let found = fields.first(where: { AppleScriptRecord.isSameKey($0.key, propName) }) {
                    return found.value
                }
                if lower == "length" || lower == "count" { return .integer(Int64(fields.count)) }
                throw AppleScriptError.runtimeError(
                    message: "Can't get \(propName) of record.",
                    number: -1728,
                    location: loc
                )
            default:
                return nil
            }
            return nil

        case .elementIndex(let cls, let idxExpr, let container):
            guard let owner = try await tryEvalLocalContainer(container, at: loc) else { return nil }
            let idxVal = try await evalExpression(idxExpr)
            guard let rawIdx = idxVal.asInteger else { return nil }
            switch owner {
            case .list(let arr):
                let z = try resolveAppleScriptIndex(rawIdx, count: arr.count, at: loc)
                return arr[z]
            case .string(let s):
                let c = cls.lowercased()
                if c == "character" || c == "characters" || c == "item" {
                    let chars = Array(s)
                    let z = try resolveAppleScriptIndex(rawIdx, count: chars.count, at: loc)
                    return .string(String(chars[z]))
                }
                if c == "word" || c == "words" {
                    let words = Self.words(of: s)
                    let z = try resolveAppleScriptIndex(rawIdx, count: words.count, at: loc)
                    return .string(words[z])
                }
                if c == "paragraph" || c == "paragraphs" || c == "line" || c == "lines" {
                    let paras = Self.paragraphs(of: s).map(String.init)
                    let z = try resolveAppleScriptIndex(rawIdx, count: paras.count, at: loc)
                    return .string(paras[z])
                }
            default:
                return nil
            }
            return nil

        case .elementOrdinal(let cls, let ordinal, let container):
            guard let owner = try await tryEvalLocalContainer(container, at: loc) else { return nil }
            switch owner {
            case .list(let arr):
                return try selectOrdinal(ordinal, from: arr, at: loc)
            case .string(let s):
                let c = cls.lowercased()
                let elements: [AppleScriptValue]
                if c == "word" || c == "words" {
                    elements = Self.words(of: s).map { .string($0) }
                } else if c == "paragraph" || c == "paragraphs" || c == "line" || c == "lines" {
                    elements = Self.paragraphs(of: s).map { .string(String($0)) }
                } else {
                    elements = s.map { .string(String($0)) }
                }
                return try selectOrdinal(ordinal, from: AppleScriptList(elements), at: loc)
            default:
                return nil
            }

        case .elementRange(let cls, let fromExpr, let toExpr, let container):
            guard let owner = try await tryEvalLocalContainer(container, at: loc) else { return nil }
            guard let startRaw = (try await evalExpression(fromExpr)).asInteger,
                  let endRaw = (try await evalExpression(toExpr)).asInteger else {
                return nil
            }
            switch owner {
            case .list(let arr):
                let sIdx = try resolveAppleScriptIndex(startRaw, count: arr.count, at: loc)
                let eIdx = try resolveAppleScriptIndex(endRaw, count: arr.count, at: loc)
                let lo = min(sIdx, eIdx)
                let hi = max(sIdx, eIdx)
                return .list(AppleScriptList(Array(arr[lo...hi])))
            case .string(let str):
                let c = cls.lowercased()
                if c == "text" {
                    let chars = Array(str)
                    let sIdx = try resolveAppleScriptIndex(startRaw, count: chars.count, at: loc)
                    let eIdx = try resolveAppleScriptIndex(endRaw, count: chars.count, at: loc)
                    let lo = min(sIdx, eIdx)
                    let hi = max(sIdx, eIdx)
                    return .string(String(chars[lo...hi]))
                }
                let parts: [String]
                switch c {
                case "item", "items", "character", "characters": parts = str.map { String($0) }
                case "word", "words": parts = Self.words(of: str)
                case "paragraph", "paragraphs", "line", "lines": parts = Self.paragraphs(of: str).map(String.init)
                default: return nil
                }
                let first = try resolveAppleScriptIndex(startRaw, count: parts.count, at: loc)
                let last = try resolveAppleScriptIndex(endRaw, count: parts.count, at: loc)
                return .list(AppleScriptList(parts[min(first, last)...max(first, last)].map { .string($0) }))
            default:
                return nil
            }

        default:
            return nil
        }
    }

    private func tryEvalLocalContainer(
        _ node: ObjectRefNode,
        at loc: AppleScriptSourceLocation
    ) async throws -> AppleScriptValue? {
        switch node {
        case .containerExpr(let expr):
            if case .identifier(let name, _) = expr {
                guard let val = lookupVariable(name) else { return nil }
                if case .objectSpecifier = val { return nil }
                return val
            }
            if case .evaluated(let val) = expr {
                if case .objectSpecifier = val { return nil }
                return val
            }
            if case .list = expr { return try await evalExpression(expr) }
            if case .record = expr { return try await evalExpression(expr) }
            if case .string = expr { return try await evalExpression(expr) }
            return nil
        default:
            return try await tryEvalLocalObjectRef(node, at: loc)
        }
    }

    private func selectOrdinal(
        _ ordinal: AppleScriptOrdinalForm,
        from items: AppleScriptList,
        at loc: AppleScriptSourceLocation
    ) throws -> AppleScriptValue {
        if ordinal == .every { return .list(items) }
        guard !items.isEmpty else {
            throw AppleScriptError.runtimeError(message: "Can't get \(ordinal.rawValue) item of empty list.", number: -1728, location: loc)
        }
        switch ordinal {
        case .first: return items[0]
        case .last: return items[items.count - 1]
        // Half the count, rounded up: item 2 of 4 (AppleScript Language Guide, "Reference Forms", Middle).
        case .middle: return items[(items.count - 1) / 2]
        case .some: return items[Int.random(in: 0..<items.count)]
        case .every: return .list(items)
        case .second: return items[try resolveAppleScriptIndex(2, count: items.count, at: loc)]
        case .third: return items[try resolveAppleScriptIndex(3, count: items.count, at: loc)]
        case .fourth: return items[try resolveAppleScriptIndex(4, count: items.count, at: loc)]
        case .fifth: return items[try resolveAppleScriptIndex(5, count: items.count, at: loc)]
        case .sixth: return items[try resolveAppleScriptIndex(6, count: items.count, at: loc)]
        case .seventh: return items[try resolveAppleScriptIndex(7, count: items.count, at: loc)]
        case .eighth: return items[try resolveAppleScriptIndex(8, count: items.count, at: loc)]
        case .ninth: return items[try resolveAppleScriptIndex(9, count: items.count, at: loc)]
        case .tenth: return items[try resolveAppleScriptIndex(10, count: items.count, at: loc)]
        }
    }

    private func resolveAppleScriptIndex(
        _ index: Int64,
        count: Int,
        at loc: AppleScriptSourceLocation
    ) throws -> Int {
        let resolved: Int
        if index > 0 {
            resolved = Int(clamping: index - 1)
        } else if index < 0 {
            resolved = count + Int(clamping: index)
        } else {
            throw AppleScriptError.runtimeError(
                message: "AppleScript indices are 1-based; index 0 is out of range.",
                number: -1728,
                location: loc
            )
        }
        guard resolved >= 0 && resolved < count else {
            throw AppleScriptError.runtimeError(
                message: "Index \(index) is out of range for collection of length \(count).",
                number: -1728,
                location: loc
            )
        }
        return resolved
    }

    // MARK: - Nested Object Specifier (`'obj '`) & `whose` (`'test'`) Construction

    /// The element with a number or a name. A real without a fraction is a number too: `file (4 / 2)` is file 2.
    private func elementSpecifier(
        _ classCode: AEFourCC, selector: AppleScriptValue, of container: PPCToolbox.AEDesc, at loc: AppleScriptSourceLocation?
    ) throws -> AEObjectSpecifier {
        switch selector {
        case .integer(let index):
            return .element(classCode, index: Int32(clamping: index), of: container)
        case .real(let number):
            if let index = Int64(exactly: number) { return .element(classCode, index: Int32(clamping: index), of: container) }
        case .string(let name):
            return .element(classCode, named: name, of: container)
        default:
            break
        }
        throw AppleScriptError.runtimeError(
            message: "Element selector must be an integer index or string name.", number: -1700, location: loc
        )
    }

    private func buildObjectSpecifier(
        _ node: ObjectRefNode,
        resolver: AppleScriptTermResolver,
        baseContainer: PPCToolbox.AEDesc,
        at loc: AppleScriptSourceLocation
    ) async throws -> AEObjectSpecifier {
        switch node {
        case .root:
            return AEObjectSpecifier.property("pnam", of: baseContainer)

        case .containerExpr(let expr):
            let val = try await evalExpression(expr, resolveRemoteObjects: false)
            if case .objectSpecifier(let spec) = val {
                return spec
            }
            throw AppleScriptError.runtimeError(
                message: "Expected an object specifier container, got \(val.appleScriptDescription).",
                number: -1700,
                location: loc
            )

        case .property(let name, let inner):
            let container = try await buildContainerDesc(inner, resolver: resolver, baseContainer: baseContainer, at: loc)
            guard let propCode = resolver.resolvePropertyCode(named: name) else {
                throw AppleScriptError.runtimeError(
                    message: "Unknown property '\(name)'.",
                    number: -1728,
                    location: loc
                )
            }
            return AEObjectSpecifier.property(propCode, of: container)

        case .elementIndex(let className, let indexExpr, let inner):
            let container = try await buildContainerDesc(inner, resolver: resolver, baseContainer: baseContainer, at: loc)
            guard let classCode = resolver.resolveClassCode(named: className) else {
                throw AppleScriptError.runtimeError(
                    message: "Unknown scripting class '\(className)'.",
                    number: -1728,
                    location: loc
                )
            }
            return try elementSpecifier(classCode, selector: try await evalExpression(indexExpr), of: container, at: loc)

        case .elementOrdinal(let className, let ordinal, let inner):
            let container = try await buildContainerDesc(inner, resolver: resolver, baseContainer: baseContainer, at: loc)
            return try resolver.makeOrdinalSpecifier(className: className, ordinal: ordinal, container: container)

        case .elementName(let className, let nameExpr, let inner):
            let container = try await buildContainerDesc(inner, resolver: resolver, baseContainer: baseContainer, at: loc)
            guard let classCode = resolver.resolveClassCode(named: className) else {
                throw AppleScriptError.runtimeError(
                    message: "Unknown scripting class '\(className)'.",
                    number: -1728,
                    location: loc
                )
            }
            let nameStr = (try await evalExpression(nameExpr)).stringValue
            return AEObjectSpecifier.element(classCode, named: nameStr, of: container)

        case .elementID(let className, let idExpr, let inner):
            let container = try await buildContainerDesc(inner, resolver: resolver, baseContainer: baseContainer, at: loc)
            guard let classCode = resolver.resolveClassCode(named: className) else {
                throw AppleScriptError.runtimeError(
                    message: "Unknown scripting class '\(className)'.",
                    number: -1728,
                    location: loc
                )
            }
            let idVal = try await evalExpression(idExpr)
            return AEObjectSpecifier(
                desiredClass: classCode,
                container: container,
                keyForm: AEConstants.formUniqueID,
                keyData: idVal.toAEDesc(termResolver: resolver)
            )

        case .elementRange(let className, let fromExpr, let toExpr, let inner):
            let container = try await buildContainerDesc(inner, resolver: resolver, baseContainer: baseContainer, at: loc)
            guard let classCode = resolver.resolveClassCode(named: className) else {
                throw AppleScriptError.runtimeError(
                    message: "Unknown scripting class '\(className)'.",
                    number: -1728,
                    location: loc
                )
            }
            let startVal = try await evalExpression(fromExpr)
            let stopVal = try await evalExpression(toExpr)
            // The ends of a range are in the container of the range, whatever that is (*Inside Macintosh: IAC*, Ch. 6,
            // "Key Data for a Range").
            let rangeContainer = PPCToolbox.AEDesc.raw(type: AEConstants.typeCurrentContainer, data: Data())
            let startSpec = try elementSpecifier(classCode, selector: startVal, of: rangeContainer, at: loc)
            let stopSpec = try elementSpecifier(classCode, selector: stopVal, of: rangeContainer, at: loc)
            return try resolver.makeRangeSpecifier(
                className: className,
                startBoundary: startSpec,
                stopBoundary: stopSpec,
                container: container
            )

        case .filtered(let base, let predicate):
            let baseSpec = try await buildObjectSpecifier(base, resolver: resolver, baseContainer: baseContainer, at: loc)
            let testDesc = try await buildWhoseDescriptor(predicate, resolver: resolver, at: loc)
            let matches = resolver.makeTestSpecifier(
                desiredClass: baseSpec.desiredClass,
                container: baseSpec.container,
                testDescriptor: testDesc
            )
            if case .elementOrdinal(_, .every, _) = base { return matches }
            // `first file whose ...` is the first of the files that match, not all of them: select from the
            // filter with the key of the base (*Inside Macintosh: IAC*, Ch. 6, "Specifying a Test").
            return AEObjectSpecifier(
                desiredClass: baseSpec.desiredClass,
                container: .objectSpecifier(matches),
                keyForm: baseSpec.keyForm,
                keyData: baseSpec.keyData
            )
        }
    }

    private func buildContainerDesc(
        _ node: ObjectRefNode,
        resolver: AppleScriptTermResolver,
        baseContainer: PPCToolbox.AEDesc,
        at loc: AppleScriptSourceLocation
    ) async throws -> PPCToolbox.AEDesc {
        if case .root = node {
            return baseContainer
        }
        if case .containerExpr(let expr) = node {
            let val = try await evalExpression(expr, resolveRemoteObjects: false)
            return val.toAEDesc(termResolver: resolver)
        }
        // An item of a list of this script: the application gets the item, not a reference into the list.
        if let item = try await tryEvalLocalObjectRef(node, at: loc) {
            return item.toAEDesc(termResolver: resolver)
        }
        let spec = try await buildObjectSpecifier(node, resolver: resolver, baseContainer: baseContainer, at: loc)
        return .objectSpecifier(spec)
    }

    /// Recursively build `'cmpd'` / `'logi'` descriptors rooted at `typeObjectBeingExamined` (`'exmn'`)
    /// per *Inside Macintosh: IAC*, Ch. 6 pp. 6-18–6-25.
    private func buildWhoseDescriptor(
        _ predicate: WhosePredicate,
        resolver: AppleScriptTermResolver,
        at loc: AppleScriptSourceLocation
    ) async throws -> PPCToolbox.AEDesc {
        switch predicate {
        case .comparison(let leftExpr, let op, let rightExpr):
            let exmnRoot = PPCToolbox.AEDesc.raw(type: AEConstants.typeObjectBeingExamined, data: Data())
            let obj1 = try await buildWhoseOperand(leftExpr, exmnRoot: exmnRoot, resolver: resolver, at: loc)
            let obj2 = try await buildWhoseOperand(rightExpr, exmnRoot: exmnRoot, resolver: resolver, at: loc)
            return try resolver.makeComparisonDescriptor(object1: obj1, operator: op, object2: obj2)

        case .logicalAnd(let lhs, let rhs):
            let l = try await buildWhoseDescriptor(lhs, resolver: resolver, at: loc)
            let r = try await buildWhoseDescriptor(rhs, resolver: resolver, at: loc)
            return try resolver.makeLogicalDescriptor(operator: AEConstants.logicalAND, terms: [l, r])

        case .logicalOr(let lhs, let rhs):
            let l = try await buildWhoseDescriptor(lhs, resolver: resolver, at: loc)
            let r = try await buildWhoseDescriptor(rhs, resolver: resolver, at: loc)
            return try resolver.makeLogicalDescriptor(operator: AEConstants.logicalOR, terms: [l, r])

        case .logicalNot(let inner):
            let sub = try await buildWhoseDescriptor(inner, resolver: resolver, at: loc)
            return try resolver.makeLogicalDescriptor(operator: AEConstants.logicalNOT, terms: [sub])
        }
    }

    private func buildWhoseOperand(
        _ expr: AppleScriptExpr,
        exmnRoot: PPCToolbox.AEDesc,
        resolver: AppleScriptTermResolver,
        at loc: AppleScriptSourceLocation
    ) async throws -> PPCToolbox.AEDesc {
        switch expr {
        case .identifier(let name, _):
            if let propCode = resolver.resolvePropertyCode(named: name) {
                return .objectSpecifier(AEObjectSpecifier.property(propCode, of: exmnRoot))
            }
            if let enumCode = resolver.resolveEnumeratorCode(named: name) {
                return .enumerated(enumCode)
            }
            let val = try await evalExpression(expr)
            return val.toAEDesc(termResolver: resolver)
        case .objectRef(let refNode, _):
            return try await buildContainerDesc(
                try await evaluatingContainer(of: refNode), resolver: resolver, baseContainer: exmnRoot, at: loc
            )
        default:
            let val = try await evalExpression(expr)
            return val.toAEDesc(termResolver: resolver)
        }
    }

    // MARK: - `count`, `exists`, and Live `'aete'` Verb Dispatch

    private func evalCount(
        elementClass: String?,
        targetExpr: AppleScriptExpr,
        at loc: AppleScriptSourceLocation
    ) async throws -> AppleScriptValue {
        // 1. Local collection count when `elementClass` is nil and target evaluates to local value
        if elementClass == nil {
            let localCandidate = try await evalExpression(targetExpr, resolveRemoteObjects: false)
            switch localCandidate {
            case .list(let items): return .integer(Int64(items.count))
            case .string(let s): return .integer(Int64(s.count))
            case .record(let fields): return .integer(Int64(fields.count))
            case .objectSpecifier(let spec):
                guard let target = targetStack.last else {
                    throw AppleScriptError.runtimeError(message: "count requires an active `tell` block.", location: loc)
                }
                // A filter or range selects some of the elements. The event has no place for that, only for a
                // container and a class, so get the elements and count them here.
                if spec.keyForm == AEConstants.formTest || spec.keyForm == AEConstants.formRange {
                    switch try await sendGetData(spec, to: target) {
                    case .list(let found): return .integer(Int64(found.count))
                    case .null, .missingValue: return .integer(0)
                    default: return .integer(1)
                    }
                }
                // `count of every disk` -> send `core`/`cnte` with `'----' = container`, `'kocl' = desiredClass`
                var params: [AERecordField] = [
                    AERecordField(keyword: AEConstants.keyDirectObject, value: spec.container),
                    AERecordField(keyword: AEConstants.keyAEObjectClass, value: .type(spec.desiredClass)),
                ]
                if spec.keyForm == AEConstants.formPropertyID {
                    params = [AERecordField(keyword: AEConstants.keyDirectObject, value: .objectSpecifier(spec))]
                } else if spec.keyForm != AEConstants.formAbsolutePosition
                            || spec.keyData != .raw(type: AEConstants.typeAbsoluteOrdinal, data: AEConstants.ordinalAll.data) {
                    // One object, such as `count of folder "Docs"`: count the items inside it.
                    params = [
                        AERecordField(keyword: AEConstants.keyDirectObject, value: .objectSpecifier(spec)),
                        AERecordField(keyword: AEConstants.keyAEObjectClass, value: .type(AEConstants.classItem)),
                    ]
                }
                let ev = PPCToolbox.AppleEvent(eventClass: AEConstants.classCore, eventID: AEConstants.eventCountElements, parameters: params)
                return try await dispatchAppleEvent(ev, to: target, expectReply: true)
            default:
                return .integer(1)
            }
        }

        // 2. `count items of myList`, `count words of f()`: a value of this script
        var targetExpr = targetExpr
        if case .objectRef(let node, let refLoc) = targetExpr {
            targetExpr = .objectRef(try await evaluatingContainer(of: node), location: refLoc)
        } else if case .containerExpr(let evaluated) = try await evaluatingContainer(of: .containerExpr(targetExpr)) {
            targetExpr = evaluated
        }
        let localTarget: AppleScriptValue? = if case .objectRef(let node, _) = targetExpr {
            try await tryEvalLocalObjectRef(node, at: loc)
        } else {
            try await tryEvalLocalContainer(.containerExpr(targetExpr), at: loc)
        }
        if let elementClass, let localTarget,
           let found = Self.countElements(elementClass.lowercased(), of: localTarget) {
            return .integer(Int64(found))
        }

        // 3. `count <class> of <container>` -> `core`/`cnte`
        guard let target = targetStack.last else {
            throw AppleScriptError.runtimeError(message: "count <class> requires an active `tell` block.", location: loc)
        }
        guard let clsName = elementClass, let classCode = target.resolver.resolveClassCode(named: clsName) else {
            throw AppleScriptError.runtimeError(message: "Unknown class '\(elementClass ?? "")' in count.", number: -1728, location: loc)
        }
        let containerDesc: PPCToolbox.AEDesc
        if case .objectRef(.root, _) = targetExpr {
            containerDesc = target.container
        } else if case .objectRef(let refNode, _) = targetExpr {
            containerDesc = try await buildContainerDesc(
                refNode, resolver: target.resolver, baseContainer: target.container, at: loc
            )
        } else {
            let v = try await evalExpression(targetExpr, resolveRemoteObjects: false)
            containerDesc = v.toAEDesc(termResolver: target.resolver)
        }
        let ev = PPCToolbox.AppleEvent(
            eventClass: AEConstants.classCore,
            eventID: AEConstants.eventCountElements,
            parameters: [
                AERecordField(keyword: AEConstants.keyDirectObject, value: containerDesc),
                AERecordField(keyword: AEConstants.keyAEObjectClass, value: .type(classCode)),
            ]
        )
        return try await dispatchAppleEvent(ev, to: target, expectReply: true)
    }

    /// The lines of `text`, which end with a return, a linefeed, or both (Swift reads the pair as one character).
    ///
    /// An empty line is a paragraph too, also the one after a return at the end (*AppleScript Language Guide*,
    /// "Paragraph").
    private static func paragraphs(of text: String) -> [Substring] {
        if text.isEmpty { return [] }
        return text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
    }

    /// The words of `text`, without the punctuation between them (*AppleScript Language Guide*, "Word").
    ///
    /// A word is a run of letters, digits, currency signs, percent signs and underscores. An apostrophe or a hyphen
    /// belongs to it between two of those, as in `don't`, and a comma or a period between two digits, as in
    /// `1,000.50`. Not compared with a Mac. The system's own word rules are not used, because
    /// they differ between macOS, Linux and the browser.
    static func words(of text: String) -> [String] {
        let characters = Array(text)
        func isWordCharacter(_ index: Int) -> Bool {
            guard characters.indices.contains(index) else { return false }
            let character = characters[index]
            return character.isLetter || character.isNumber || character.isCurrencySymbol
                || character == "%" || character == "_"
        }
        func isDigit(_ index: Int) -> Bool { characters.indices.contains(index) && characters[index].isNumber }

        var words: [String] = []
        var word = ""
        for index in characters.indices {
            let belongsToWord = switch characters[index] {
            case "'", "’", "-": isWordCharacter(index - 1) && isWordCharacter(index + 1)
            case ",", ".": isDigit(index - 1) && isDigit(index + 1)
            default: isWordCharacter(index)
            }
            if belongsToWord {
                word.append(characters[index])
            } else if !word.isEmpty {
                words.append(word)
                word = ""
            }
        }
        if !word.isEmpty { words.append(word) }
        return words
    }

    /// How many elements of a class a local value has, or `nil` if values of its kind have no such elements.
    private static func countElements(_ elementClass: String, of value: AppleScriptValue) -> Int? {
        switch (value, elementClass) {
        case (.list(let items), "item"), (.list(let items), "items"):
            return items.count
        case (.record(let fields), "item"), (.record(let fields), "items"):
            return fields.count
        case (.string(let text), "item"), (.string(let text), "items"),
             (.string(let text), "character"), (.string(let text), "characters"):
            return text.count
        case (.string(let text), "word"), (.string(let text), "words"):
            return words(of: text).count
        case (.string(let text), "paragraph"), (.string(let text), "paragraphs"),
             (.string(let text), "line"), (.string(let text), "lines"):
            return paragraphs(of: text).count
        default:
            return nil
        }
    }

    private func evalExists(
        targetExpr: AppleScriptExpr,
        at loc: AppleScriptSourceLocation
    ) async throws -> AppleScriptValue {
        guard let target = targetStack.last else {
            throw AppleScriptError.runtimeError(message: "'exists' requires an active `tell` block.", location: loc)
        }
        let val = try await evalExpression(targetExpr, resolveRemoteObjects: false)
        let ev = PPCToolbox.AppleEvent(
            eventClass: AEConstants.classCore,
            eventID: AEConstants.eventExists,
            parameters: [
                AERecordField(keyword: AEConstants.keyDirectObject, value: val.toAEDesc(termResolver: target.resolver))
            ]
        )
        return try await dispatchAppleEvent(ev, to: target, expectReply: true)
    }

    private func evalCommand(
        verb: String,
        directExpr: AppleScriptExpr?,
        parameters: [CommandParameter],
        at loc: AppleScriptSourceLocation
    ) async throws -> AppleScriptValue {
        // Check if this is a user-defined handler called without parentheses
        if targetStack.isEmpty, handlers[verb.lowercased()] != nil {
            let args = directExpr.map { [$0] } ?? []
            return try await evalHandlerCall(name: verb, argExprs: args, at: loc)
        }
        guard let target = targetStack.last else {
            throw AppleScriptError.runtimeError(
                message: "Command '\(verb)' requires an active `tell application` block.",
                number: -1708,
                location: loc
            )
        }
        guard let resolved = target.resolver.resolveVerb(named: verb) else {
            throw AppleScriptError.runtimeError(
                message: "Application '\(EPPCURL.redactingPassword(in: target.spec.application))' does not understand command '\(verb)'.",
                number: -1708,
                location: loc
            )
        }

        // Check the whole command first, because evaluating an argument can already send events.
        let keywords = try parameters.map { param in
            guard let keyword = target.resolver.resolveParameterKeyword(label: param.label, on: resolved) else {
                throw AppleScriptError.runtimeError(
                    message: "Unknown parameter '\(param.label)' for command '\(verb)'.",
                    number: -1701,
                    location: loc
                )
            }
            return keyword
        }

        var aeParams: [AERecordField] = []
        if let directExpr {
            // Keep object specifiers unresolved when passed as a command's direct object
            // (e.g. `open file "ReadMe" of startup disk`, `empty trash`, `select window 1`)
            let directVal = try await evalExpression(directExpr, resolveRemoteObjects: false)
            aeParams.append(AERecordField(
                keyword: AEConstants.keyDirectObject,
                value: directVal.toAEDesc(termResolver: target.resolver)
            ))
        }

        for (param, kw) in zip(parameters, keywords) {
            if param.label == "new", case .identifier(let className, let classLocation) = param.value {
                // The name after `make new` is always a class, even if a variable or property has the same name.
                guard let classCode = target.resolver.resolveClassCode(named: className) else {
                    throw AppleScriptError.runtimeError(
                        message: "Unknown scripting class '\(className)'.", number: -1728, location: classLocation
                    )
                }
                aeParams.append(AERecordField(keyword: kw, value: .type(classCode)))
                continue
            }
            let pVal = try await evalExpression(param.value, resolveRemoteObjects: false)
            aeParams.append(AERecordField(keyword: kw, value: pVal.toAEDesc(termResolver: target.resolver)))
        }

        let event = PPCToolbox.AppleEvent(
            eventClass: resolved.eventClass,
            eventID: resolved.eventID,
            parameters: aeParams
        )
        return try await dispatchAppleEvent(event, to: target, expectReply: true)
    }

    // MARK: - Apple Event Dispatch & Event Logging

    private func sendGetData(_ spec: AEObjectSpecifier, to target: ActiveTarget) async throws -> AppleScriptValue {
        let ev = PPCToolbox.AppleEvent.getData(of: spec)
        return try await dispatchAppleEvent(ev, to: target, expectReply: true)
    }

    private func dispatchAppleEvent(
        _ event: PPCToolbox.AppleEvent,
        to target: ActiveTarget,
        expectReply: Bool
    ) async throws -> AppleScriptValue {
        guard let transport else {
            throw AppleScriptError.transportError(
                message: "No Program Linking transport is attached to send \(event.eventClass.quotedDescription)/\(event.eventID.quotedDescription) to \(target.spec.displayLabel)."
            )
        }

        let paramsSummary = event.parameters
            .map { field -> String in
                let formattedParam = AppleScriptValue.fromAEDesc(field.value, termResolver: target.resolver)
                    .prettyAppleScriptDescription(resolver: target.resolver)
                let paramVal = formattedParam.isEmpty ? field.value.displayString : formattedParam
                return "\(field.keyword.quotedDescription): \(paramVal)"
            }
            .joined(separator: ", ")
        recordEvent(
            kind: .appleEventSent,
            target: target.spec.displayLabel,
            summary: "send \(event.eventClass.quotedDescription)/\(event.eventID.quotedDescription)",
            detail: paramsSummary
        )

        let reply: PPCToolbox.AppleEvent?
        do {
            reply = try await transport.sendAppleEvent(event, to: target.spec, expectReply: expectReply)
        } catch PPCError.timedOut {
            // errAETimeout, so that a script can tell it from other errors (*Inside Macintosh: IAC*, Ch. 4).
            throw AppleScriptError.appleEventError(
                code: -1712, message: "AppleEvent timed out.", target: target.spec.displayLabel
            )
        }
        guard let reply else {
            recordEvent(
                kind: .appleEventReply,
                target: target.spec.displayLabel,
                summary: "sent (no reply requested)",
                detail: ""
            )
            return .null
        }

        if let errn = reply.errorNumber, errn != 0 {
            let errMsg = reply.errorString
            recordEvent(
                kind: .error,
                target: target.spec.displayLabel,
                summary: "reply error \(errn)",
                detail: errMsg ?? ""
            )
            throw AppleScriptError.appleEventError(code: errn, message: errMsg, target: target.spec.displayLabel)
        }

        let decoded: AppleScriptValue
        if let direct = reply.directObject {
            decoded = try checkedNesting(AppleScriptValue.fromAEDesc(direct, termResolver: target.resolver), at: nil)
        } else {
            decoded = .null
        }
        let prettyReply = decoded.prettyAppleScriptDescription(resolver: target.resolver)
        if prettyReply.isEmpty {
            recordEvent(
                kind: .appleEventReply,
                target: target.spec.displayLabel,
                summary: "reply OK",
                detail: ""
            )
        } else if prettyReply.contains("\n") {
            recordEvent(
                kind: .appleEventReply,
                target: target.spec.displayLabel,
                summary: "reply",
                detail: prettyReply
            )
        } else {
            recordEvent(
                kind: .appleEventReply,
                target: target.spec.displayLabel,
                summary: "reply -> \(prettyReply)",
                detail: ""
            )
        }
        return decoded
    }

    // MARK: - Variable Scope & Utilities

    private func lookupVariable(_ name: String) -> AppleScriptValue? {
        variable(name)?.value
    }

    private func variable(_ name: String) -> Variable? {
        let key = AppleScriptToken.bareName(name).lowercased()
        if let scope = localScopes.last, !scope.globals.contains(key), let variable = scope.variables[key] {
            return variable
        }
        return globalVars[key]
    }

    /// The variable that `expr` names, if it holds a list or record, which another name then shares.
    private func sharedVariable(_ expr: AppleScriptExpr) -> Variable? {
        guard case .identifier(let name, _) = expr, let variable = variable(name) else { return nil }
        switch variable.value {
        case .list, .record: return variable
        default: return nil
        }
    }

    /// Whether `name` is the property of the application inside `tell`: it is in the dictionary, and the script
    /// doesn't use it as a variable. Reading it works the same way (``evalIdentifier``).
    private func isApplicationProperty(_ name: String) -> Bool {
        guard let target = targetStack.last, !isVariable(name) else { return false }
        return target.resolver.resolvePropertyCode(named: name.lowercased()) != nil
    }

    /// Whether the script itself uses `name`: it has a value or was declared.
    private func isVariable(_ name: String) -> Bool {
        let key = AppleScriptToken.bareName(name).lowercased()
        if lookupVariable(name) != nil || scriptGlobals.contains(key) { return true }
        guard let scope = localScopes.last else { return scriptLocals.contains(key) }
        return scope.globals.contains(key) || scope.locals.contains(key)
    }

    private func setVariable(_ name: String, value: AppleScriptValue) {
        bind(name, to: Variable(value))
    }

    /// Changes a part of the list or record in the variable `name`, which every name for it sees.
    private func updateVariable(_ name: String, value: AppleScriptValue, at loc: AppleScriptSourceLocation) throws {
        let key = AppleScriptToken.bareName(name).lowercased()
        if let scope = localScopes.last, !scope.globals.contains(key), scope.variables[key] == nil {
            // The script's own variable, which this handler has not declared `global`: it gets one of its own.
            setVariable(name, value: value)
        } else {
            if let variable = variable(name) { try store(value, in: variable, at: loc) }
        }
    }

    private func bind(_ name: String, to variable: Variable) {
        let key = AppleScriptToken.bareName(name).lowercased()
        if let scope = localScopes.last, !scope.globals.contains(key) {
            localScopes[localScopes.count - 1].variables[key] = variable
        } else {
            globalVars[key] = variable
        }
    }

    private func rawCodeValue(_ inner: String, at loc: AppleScriptSourceLocation) throws -> AppleScriptValue {
        switch AppleScriptRawCode(inner) {
        case .type(let code): return .typeCode(code)
        case .constant(let code): return .enumerated(code)
        case .data(let type, let bytes): return .raw(type: type, data: bytes)
        // The parser refuses these. A program built by hand must not run past them either.
        case .event, nil:
            throw AppleScriptError.runtimeError(message: "'«\(inner)»' is not a value.", number: -1700, location: loc)
        }
    }

    private var currentTargetLabel: String? {
        targetStack.last?.spec.displayLabel
    }

    private func recordEvent(
        kind: AppleScriptEventLogEntry.Kind,
        target: String?,
        summary: String,
        detail: String
    ) {
        eventCounter += 1
        let ts: String
        #if os(WASI)
        ts = String(format: "#%03d", eventCounter)
        #else
        let now = Date()
        let cal = Calendar.current
        let h = cal.component(.hour, from: now)
        let m = cal.component(.minute, from: now)
        let s = cal.component(.second, from: now)
        ts = "\(twoDigit(h)):\(twoDigit(m)):\(twoDigit(s))"
        #endif
        eventLog.append(AppleScriptEventLogEntry(
            timestamp: ts,
            kind: kind,
            target: target,
            summary: summary,
            detail: detail
        ))
    }

    private func twoDigit(_ n: Int) -> String {
        n < 10 ? "0\(n)" : "\(n)"
    }

    /// Called for every pass of a loop and every handler call: ends a stopped script, and lets other tasks run
    /// now and then.
    ///
    /// In the browser there is a single thread. A loop that never waits would freeze the page, and the click on
    /// Stop would never arrive. There the script sleeps, because the host runs all ready tasks before it goes
    /// back to the page, and a task that only yields is ready again at once.
    private func checkLoopCancelled() async throws {
        try checkNotCancelled()
        let now = ContinuousClock.now
        guard now - lastPause >= .milliseconds(20) else { return }
        #if os(WASI)
        try await Task.sleep(for: .milliseconds(1))
        #else
        await Task.yield()
        #endif
        lastPause = .now
        try checkNotCancelled()
    }

    private func checkNotCancelled() throws {
        if Task.isCancelled {
            throw CancellationError()
        }
    }
}
