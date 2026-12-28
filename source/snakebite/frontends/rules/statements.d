module snakebite.frontends.rules.statements;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.conditions:
    branchOn, checkWritten, ConditionOf;
import snakebite.frontends.rules.discards: discarded, Use;
import snakebite.frontends.rules.elaboration: Local, Scope;
import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
import snakebite.frontends.rules.expressions: expression;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.foreachloops: foreachStatement;
import snakebite.frontends.rules.jumps: statementInScope;
import snakebite.frontends.rules.lifetimes:
    begin, beginExpression, construct, destroy, endExpression, hasLifetime,
    isDestroyed, IsResult, Live, StoredValue;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.mixins: unmixed;
import snakebite.frontends.rules.reading: Wanted;
import snakebite.frontends.rules.returns:
    isReturnedInMemory, isReturnedVariable, returnStatement;
import snakebite.frontends.rules.switches: switchStatement;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.unwinding:
    dropLast, ElementNames, endProtection, goOn, IsEnding, OpenGuard,
    throwingOfWayOut, withNamesOf, writeCatch, writeCleanup;
import snakebite.frontends.rules.value: Truth, Value;
import snakebite.frontends.syntax.numbers: MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    AssertParts, BasicType, Children, DoParts, DotParts, ForeachParts,
    ForParts, IfParts, isFloating, Node, OperandParts, Operator, ParameterParts,
    Qualifiers, ScopeGuard, StaticForeachParts, StaticIfParts, TryFinallyParts,
    VariableParts, WhileParts;
import snakebite.language.call.druntimehook: DruntimeHook;
import snakebite.language.control.protection: Exits = StatementExits;
import std.typecons: Nullable;


// Where control goes after a statement.
package struct Flow {
    // The exits that a path of the code has.
    package Exits possible;
    // The exits that dmd finds. They decide if a program is valid, and some
    // of the possible ones can be missing: see `exitsOfDo`.
    package Exits assumed;

    package static Flow of(in Exits exits) @safe @nogc nothrow pure {
        return Flow(exits, exits);
    }

    package void add(in Flow other) @safe @nogc nothrow pure {
        possible.add(other.possible);
        assumed.add(other.assumed);
    }

    package void follow(in Flow next) @safe @nogc nothrow pure {
        possible.follow(next.possible);
        assumed.follow(next.assumed);
    }

    // These are the exits of the body of a loop over a sequence for one
    // element: a `continue` goes to the next one. `isContinued` says whether a
    // path of the program does so.
    private void endIteration(in bool isContinued) @safe @nogc nothrow pure {
        possible.falls = possible.falls || isContinued;
        assumed.falls = assumed.falls || assumed.continues;
        possible.continues = assumed.continues = false;
    }

    // These are the exits of the bodies of such a loop for all elements: a
    // `break` goes to the end of the loop. `isBroken` says whether a path of
    // the program does so. dmd finds that control does not get there when the
    // body for one element, whichever it is, always leaves the function:
    // `isAnyLast` says whether there is one.
    private void endLoop(in bool isBroken, in bool isAnyLast)
        @safe @nogc nothrow pure
    {
        possible.falls = possible.falls || isBroken;
        assumed.falls = !isAnyLast;
        possible.breaks = assumed.breaks = false;
    }

    // An expression of the statement can throw.
    package void addThrow() @safe @nogc nothrow pure {
        possible.throws = assumed.throws = true;
    }

    // The scope of the statement ends. Its first value to destroy has the
    // number `first`.
    package void endScope(Reading)(ref Reading reading, in uint first) {
        while (reading.numLives != first && !reading.isInvalid)
            endLast(reading);
    }

    // The function ends. Its first parameter that it destroys has the number
    // `first`.
    package void endParameters(Reading)(ref Reading reading, in uint first) {
        import snakebite.language.control.protection: isParameterProtected;

        while (reading.numLives != first && !reading.isInvalid)
            endValue(reading, isParameterProtected(assumed));
    }

    // Ends the last value or guard that the code has to end.
    private void endLast(Reading)(ref Reading reading) {
        import snakebite.frontends.rules.jumps:
            closeScopeOf, leaveValue, sendThroughEnd;

        const index = reading.numLives - 1;
        const live = reading.live(index);
        if (!live.guard.isNull) {
            closeScopeOf(reading, index);
            endGuarded(reading, live.guard.get);
        } else if (live.isResult)
            endResult(reading);
        else {
            endValue(reading, /*isProtected*/ true);
            if (!reading.isInvalid)
                sendThroughEnd(reading, index, live.value, possible.falls);
        }
        leaveValue(reading, index);
    }

    private void endGuarded(Reading)(ref Reading reading, in uint guard) {
        final switch (reading.guard(guard).kind) with (ScopeGuard) {
            case exit:
                return endFinally(reading, guard);
            case success:
                return endSuccess(reading, guard);
            case failure:
                return endFailure(reading, guard);
        }
    }

    // An exception from the scope destroys the value if `isProtected`.
    private void endValue(Reading)(ref Reading reading, in bool isProtected) {
        const index = reading.numLives - 1;
        const live = reading.live(index);
        const end = reading.numInstructions;
        void write() {
            destroy(reading, live.value);
        }
        const start = reading.mark;
        const throwing = throwingOfWayOut(reading, index);
        // D checks the destructor also when nothing gets to the end of the
        // scope.
        if (possible.falls)
            write;
        else if (throwing.isNull)
            reading.uncoded(&write);
        else if (throwing.get != Finding.kept)
            reading.addThrow(throwing.get);
        const canThrow = reading.hasThrowSince(start);
        if (isProtected) {
            const isEnding = possible.falls ? IsEnding.yes : IsEnding.no;
            endProtection(reading, index, end, isEnding);
            noteTrap(reading);
        } else
            dropLast(reading, index);
        endWithDestructor(canThrow);
    }

    // The destructor of a value runs at the end of the scope.
    private void endWithDestructor(in bool canThrow) @safe @nogc nothrow pure {
        const exits = Exits(falls: true, throws: canThrow);
        possible.endIn(exits);
        assumed.endIn(exits);
    }

    // Only an exception destroys the value.
    private void endResult(Reading)(ref Reading reading) {
        const index = reading.numLives - 1;
        const live = reading.live(index);
        const end = reading.numInstructions;
        const start = reading.mark;
        void write() {
            destroy(reading, live.value);
        }
        const isProtected = Reading.hasCode && live.firstProtected.get != end;
        if (isProtected)
            writeInCatch(reading, index, end, {
                write;
                return true;
            });
        else {
            dropLast(reading, index);
            reading.uncoded(&write);
        }
        endWithDestructor(reading.hasThrowSince(start));
    }

    // As `writeCatch`, for a scope whose end the normal path can get to.
    private void writeInCatch(Reading, Write)(
        ref Reading reading,
        in uint live,
        in size_t end,
        scope Write write,
    ) {
        reading.writeAside(
            possible.falls,
            { writeCatch(reading, live, end, write); },
        );
    }

    private void endFinally(Reading)(ref Reading reading, in uint guard) {
        const index = reading.numLives - 1;
        const end = reading.numInstructions;
        startGuard(reading, index, guard);
        Flow flow;
        writeCleanup(
            reading,
            index,
            end,
            { flow = cleanup(reading, guard); },
        );
        noteTrap(reading);
        endGuard(reading, guard, flow);
    }

    // The statements that these are the exits of are the body of a `finally`
    // for dmd. In a function with no unwind tables, dmd ends the program after
    // a body when it finds that control does not get there (`visitTryFinally`
    // in `s2ir.d`): see `exitsOfDo` for when it is wrong.
    private void noteTrap(Reading)(ref Reading reading) const {
        if (reading.hasUnwinding && possible.falls && !assumed.falls)
            reading.unwinding.hasTrap = true;
    }

    // The statement of a `scope(success)` runs on each way out of the scope but
    // an exception.
    private void endSuccess(Reading)(ref Reading reading, in uint guard) {
        import snakebite.backends.bytecode.vm: Comparison, CompareKind;
        import snakebite.frontends.rules.jumps: hasGotoOutOf;

        const index = reading.numLives - 1;
        const isReached = possible.falls || reading.guard(guard).hasTransfers
            || hasGotoOutOf(reading, index);
        const isThrown = reading.guard(guard).isThrown;
        const end = reading.numInstructions;
        const canThrow = Reading.hasCode
            && reading.live(index).firstProtected.get != end;
        if (!canThrow)
            dropLast(reading, index);
        else
            // dmd has a `catch` here that throws the exception again. It ends
            // the search for the one that takes the exception, and druntime
            // joins exceptions by the function where that search ends.
            writeInCatch(reading, index, end, {
                if (!isThrown.isNull)
                    reading.loadFlag(isThrown.get, true);
                return true;
            });
        Flow flow;
        void read() {
            if (isThrown.isNull) {
                flow = cleanup(reading, guard);
                return;
            }
            // A run at compile time can come here with a flag that nothing
            // wrote.
            stopNext(
                reading,
                reading.guard(guard).statement,
                StoppedOperation.uninitializedVariable,
            );
            CodeWriter.PendingJumps over;
            const thrown = Value.ofConstant(true, BasicType.bool_);
            // Memory that nothing wrote can have another value: dmd compares
            // the byte with `true`.
            reading.addPending(over, reading.branchOnComparison(
                Comparison.equal,
                CompareKind.unsigned,
                /*jumpWhen*/ true,
                isThrown.get,
                reading.constantOf(thrown),
                bool.sizeof,
            ));
            flow = cleanup(reading, guard);
            reading.resolveHere(over);
            flow.possible.falls = true;
        }
        if (isReached) {
            startGuard(reading, index, guard);
            read;
        } else if (assumed.areOnlyHalting)
            reading.readUnreachable(&read);
        else
            reading.uncoded(&read);
        // For dmd, a condition skips the statement.
        flow.assumed.falls = true;
        endGuard(reading, guard, flow);
    }

    // The statement of the guard `guard` comes: control gets there from the
    // end of the scope and from the jumps to it. `live` is its number in
    // `Elaboration.lives`.
    private void startGuard(Reading)(
        ref Reading reading,
        in uint live,
        in uint guard,
    ) {
        import snakebite.frontends.rules.jumps: hasGotoOutOf, sendThroughGuard;

        // `auto`: its jumps get their target.
        auto open = &reading.guard(guard);
        const hasGoto = hasGotoOutOf(reading, live);
        if (possible.falls && (open.hasTransfers || hasGoto))
            reading.loadWord(open.selector, OpenGuard.atEnd);
        if (possible.falls && hasGoto)
            reading.addPending(open.jumps, reading.jump);
        sendThroughGuard(reading, live, guard);
        reading.resolveHere(open.jumps);
    }

    // The statement of the guard `guard` ended and has the flow `flow`.
    private void endGuard(Reading)(
        ref Reading reading,
        in uint guard,
        in Flow flow,
    ) {
        if (reading.isInvalid)
            return;
        if (flow.possible.falls)
            goOn(reading, guard, possible.falls);
        possible.endIn(flow.possible);
        assumed.endIn(flow.assumed);
    }

    private void endFailure(Reading)(ref Reading reading, in uint guard) {
        import snakebite.frontends.rules.jumps: leaveValue;

        const index = reading.numLives - 1;
        // A `goto` out of the scope does not run the statement. The values that
        // the statement makes get the number that the guard had, so no such
        // `goto` can have it any more.
        leaveValue(reading, index);
        const live = reading.live(index);
        const end = reading.numInstructions;
        // `auto`: it changes.
        auto open = &reading.guard(guard);
        const hasRest = open.hasRest;
        // Nothing after this looks for a statement after the guard.
        open.hasRest = true;
        Flow flow;
        void read() {
            flow = guarded(reading, guard);
        }
        if (!hasRest) {
            // dmd drops the guard after it read the statement.
            dropLast(reading, index);
            reading.readSkipped(&read);
            return;
        }
        const isEmpty = Reading.hasCode && live.firstProtected.get == end;
        if (isEmpty) {
            // dmd counts what the statement throws, also when nothing in the
            // scope can.
            dropLast(reading, index);
            reading.uncoded(&read);
        } else
            writeInCatch(reading, index, end, {
                read;
                return flow.possible.falls && flow.assumed.falls;
            });
        // At the end of its statement, the guard throws the exception of the
        // scope again. dmd counts that one as one of the scope. When dmd finds
        // that control does not get to the end of the statement, it writes no
        // `throw`: if control gets there, the exception is gone and the code
        // after the scope runs.
        if (!flow.assumed.falls)
            assumed.throws = false;
        flow.possible.falls =
            !isEmpty && flow.possible.falls && !flow.assumed.falls;
        flow.assumed.falls = false;
        add(flow);
    }
}


// Reads the statement of the guard `guard`, one that runs at each end of its
// scope: D permits no jump out of it.
private Flow cleanup(Reading)(ref Reading reading, in uint guard) {
    import snakebite.frontends.rules.jumps: endJumps;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    const outerIsInCleanup = reading.unwinding.isInCleanup.setUntilEnd(true);
    // `auto`: a question to it can change it.
    auto elaboration = reading.elaboration;
    const outerTarget =
        reading.firstTarget.setUntilEnd(elaboration.targets.length);
    const outerSwitch =
        reading.firstSwitch.setUntilEnd(elaboration.switches.length);
    const outerLabel =
        reading.firstLabelOfGuard.setUntilEnd(elaboration.labels.length);
    const outerGoto =
        reading.firstGotoOfGuard.setUntilEnd(elaboration.gotos.length);
    const flow = guarded(reading, guard);
    endJumps(reading);
    return flow;
}


// Reads the statement of the guard `guard`.
private Flow guarded(Reading)(ref Reading reading, in uint guard) {
    import snakebite.frontends.rules.jumps: closeGuard;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    // `auto`: the names in it change places with those of now.
    auto open = reading.guard(guard);
    if (!open.section.isNull)
        return leaveSection(reading, open.section.get);
    const outerSource = reading.source.setUntilEnd(open.source);
    const atEnd = reading.fieldsSet;
    // dmd reads the statement of a scope guard where the guard is, and that of
    // a `finally` here.
    if (open.isRead)
        reading.fieldsSet = open.fieldsSet;
    const firstLabel = reading.elaboration.labels.length;
    const outerGoto = reading.firstGotoOfGuard
        .setUntilEnd(reading.elaboration.gotos.length);
    const flow = withNamesOf(
        reading,
        open,
        () => statementInScope(reading, open.statement),
    );
    closeGuard(reading, firstLabel);
    if (!open.isRead)
        return flow;
    // For dmd, the guard comes first, so the scope gives the field another
    // value.
    if (open.fieldsSet.sharesNewOf(reading.fieldsSet, atEnd))
        reading.notImplemented(
            open.statement,
            "a scope that gives a field a value after a guard gave it one",
        );
    reading.fieldsSet = atEnd.withFieldsOf(reading.fieldsSet);
    return flow;
}


private enum Exits falling = { falls: true };
// Those of a statement that ends the program.
package enum Exits ending = { halts: true };


// The flow of a statement that has only the expressions whose code came since
// `start`.
package Flow flowSince(Reading)(
    ref const Reading reading,
    in Reading.Mark start,
) {
    // `auto`: it gets the exceptions.
    auto flow = Flow.of(falling);
    if (reading.hasThrowSince(start))
        flow.addThrow;
    return flow;
}


// Reads the statement at `node` and writes its code.
package Flow statement(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.declarations: declareOne;
    import snakebite.frontends.rules.jumps:
        endBlock, gotoStatement, labelStatement, leaveTarget;
    import snakebite.frontends.rules.mixins: isSecondDeclaration;
    import snakebite.frontends.rules.switches: caseStatement, gotoInSwitch;
    import snakebite.frontends.rules.withs: withStatement;
    import std.conv: text;

    if (reading.isInvalid)
        return Flow.init;
    reading.startStatement(node);
    const start = reading.mark;
    const kind = reading.node(node).kind;
    final switch (kind) with (Node.Kind) {
        case compound: {
            const first = reading.numLives;
            const visible = reading.visible;
            reading.visible.areStatementsApart = false;
            // `auto`: the end of the variables can throw.
            auto flow = compoundStatement(reading, node);
            flow.endScope(reading, first);
            endBlock(reading, visible);
            return flow;
        }
        case variable, uninitialized:
            if (!isSecondDeclaration(
                *reading.elaboration,
                reading.source,
                node,
            ))
                return declareVariable(reading, node);
            reading.invalid;
            return Flow.init;
        case assert_:
            return assertStatement(reading, node);
        case staticIf:
            return staticIfStatement(reading, node);
        case staticForeach:
            return staticForeachStatement(reading, node);
        case fullImport: {
            const import_ =
                reading.source.import_(reading.node(node).import_);
            if (!import_.isInFunction)
                goto case;
            // D reads the module also when nothing uses a name of it.
            reading.elaboration.importedModule(
                reading.source.module_,
                reading.node(node).import_,
            );
            return Flow.of(falling);
        }
        case alias_, enumConstant, enumType, importedName, attribute, message,
                template_, aggregate, staticVariable, staticAssert,
                aliasAssign:
            // The block of a mixin of a template has an order in a function
            // too.
            if (reading.elaboration.isInnermost(reading.source.instance))
                reading.elaboration.reach(node);
            if (!declareOne(*reading.elaboration, reading.source, node))
                reading.invalid;
            if (kind == staticVariable || kind == enumConstant)
                reading.addOutsideVariable;
            return Flow.of(falling);
        case expansion:
            return mixedStatements(reading, node);
        case templateMixin:
            if (!isSecondDeclaration(
                *reading.elaboration,
                reading.source,
                node,
            ))
                return mixedStatements(reading, node);
            reading.invalid;
            return Flow.init;
        case missing:
            reading.elaboration.stopAt(reading.source, node);
        case Node.Kind.expression:
            return expressionStatement(reading, node);
        case with_:
            return withStatement(reading, node);
        case scopeGuard:
            return guardStatement(reading, node);
        case tryFinally:
            return tryStatement(reading, node);
        case synchronized_:
            return synchronizedStatement(reading, node);
        case if_:
            return ifStatement(reading, node);
        case while_:
            return whileStatement(reading, node);
        case do_:
            return doStatement(reading, node);
        case for_:
            return forStatement(reading, node);
        case switch_, finalSwitch:
            return switchStatement(reading, node);
        case foreach_:
            return foreachStatement(reading, node);
        case return_:
            if (!canReturn(reading)) {
                reading.invalid;
                return Flow.init;
            }
            returnStatement(reading, node);
            reading.fieldsSet.addReturn;
            reading.hasReturn = true;
            enum leaving = Exits(returns: true);
            // `auto`: what the statement returns can throw.
            auto flow = Flow.of(leaving);
            if (reading.hasThrowSince(start))
                flow.addThrow;
            return flow;
        case break_, continue_, breakTo, continueTo: {
            // `auto`: the end of the variables can throw.
            auto flow = leaveTarget(reading, node);
            if (reading.hasThrowSince(start))
                flow.addThrow;
            return flow;
        }
        case goto_:
            return gotoStatement(reading, node);
        case label:
            return labelStatement(reading, node);
        case case_, caseRange, default_:
            return caseStatement(reading, node);
        case gotoCase, gotoDefault:
            return gotoInSwitch(reading, node);
        case basicType, name, parameter, integer, boolean, absent, comma,
                assign, conditional, andAnd, orOr, binary, unary, not,
                prefixStep, postfixStep, cast_, call, slot, plainName, null_,
                floating_, string_, dollar, obsoleteType, typeKeyword,
                templateRecord, functionLiteral, foreachForm, variableRecord,
                addressOf, dereference, moduleScope, dot, instance, index,
                slice, arrayLiteral, qualified, pointer, functionType,
                parameterType, typeof_, vector, is_, traits, namedArgument,
                enumMember, bases, super_, new_, typeid_, successor, field,
                templateParameter, lateName, mixedPart, fileName, lineNumber:
            internalFailure(text(kind, notStatement));
    }
}


// D forbids a `return` from a contract. dmd prints a message for one in a
// guard for a failure, and goes on.
private bool canReturn(Reading)(ref Reading reading) {
    if (reading.isOfPrecondition)
        return false;
    if (!reading.hasUnwinding)
        return true;
    return !reading.unwinding.isInCleanup;
}


private Flow guardStatement(Reading)(ref Reading reading, in NodeIndex node) {
    // The statement runs when the scope ends, but its names mean what they mean
    // here.
    const kind = reading.node(node).guard;
    // `auto`: the function keeps it.
    auto guard = OpenGuard(
        reading.source,
        reading.firstChild(node),
        kind,
        isRead: true,
        fieldsSet: reading.fieldsSet,
        hasRest: kind != ScopeGuard.failure,
        isThrown: reading.successFlag,
    );
    reading.successFlag.nullify;
    const needsCatch = kind != ScopeGuard.exit;
    // D makes a `catch` for it, and a `finally` cannot have one.
    if (needsCatch && reading.unwinding.isInCleanup) {
        reading.invalid;
        return Flow.init;
    }
    if (kind == ScopeGuard.success)
        reading.unwinding.hasCatch = true;
    checkNoOuterNames(reading, guard.statement);
    addGuard(reading, guard);
    return Flow.of(falling);
}


// Stops when the statement at `node`, the one of a guard, is a mixin that
// declares a name: dmd gives it no scope of its own, so it adds the name to the
// scope around the guard.
private void checkNoOuterNames(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const source = reading.source;
    // The parser puts one node around a statement with no braces.
    const isBlock = source.node(node).kind == Node.Kind.compound
        && (source.children(node).empty || source.positionOf(node)
            != source.positionOf(source.firstChild(node)));
    if (isBlock)
        return;
    const statement = source.node(node).kind == Node.Kind.compound
        ? source.firstChild(node)
        : node;
    const kind = source.node(statement).kind;
    if (kind == Node.Kind.scopeGuard)
        return checkNoOuterNames(reading, source.firstChild(statement));
    if (kind == Node.Kind.tryFinally)
        return checkNoOuterNames(
            reading,
            source.parts!TryFinallyParts(statement).finally_,
        );
    if (kind == Node.Kind.expansion
            && declaresOutside(reading, source, statement))
        reading.notImplemented(
            statement,
            "a `mixin` that declares a name as the statement of a guard",
        );
}


// Whether the statement at `node` in `source` declares a name in the scope that
// is around it.
private bool declaresOutside(Reading)(
    ref Reading reading,
    in Scope source,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.mixins: mixedInstance;
    import std.algorithm.searching: any;

    // Of a part that D reads with no scope of its own.
    bool isDeclaredIn(in Scope from, in NodeIndex part) {
        if (from.isAbsent(part))
            return false;
        if (from.node(part).kind != Node.Kind.compound)
            return declaresOutside(reading, from, part);
        return from.children(part)
            .any!(child => declaresOutside(reading, from, child));
    }

    switch (source.node(node).kind) with (Node.Kind) {
        case variable, uninitialized, staticVariable, alias_, enumConstant,
                enumType, importedName, fullImport, template_, aggregate,
                templateMixin:
            return true;
        case staticIf: {
            const parts = source.parts!StaticIfParts(node);
            return isDeclaredIn(source, parts.body_)
                || isDeclaredIn(source, parts.else_);
        }
        case staticForeach:
            return isDeclaredIn(
                source,
                source.parts!StaticForeachParts(node).body_,
            );
        case expansion: {
            // `auto`: the rules change it.
            auto elaboration = reading.elaboration;
            const instance = mixedInstance(*elaboration, source, node);
            if (instance.isNone) {
                reading.invalid;
                return false;
            }
            const inner = elaboration.scopeOf(instance);
            const template_ = elaboration.instance(instance).template_;
            return isDeclaredIn(inner, inner.bodyOf(template_));
        }
        default:
            return false;
    }
}


private void addGuard(Reading)(ref Reading reading, OpenGuard guard) {
    if (guard.kind != ScopeGuard.failure)
        guard.selector = reading.temporary(BasicType.ulong_);
    const Live live = {
        guard: Nullable!uint(reading.unwinding.open(guard)),
        firstProtected: Nullable!size_t(reading.numInstructions),
    };
    reading.addLive(live);
}


private Flow tryStatement(Reading)(ref Reading reading, in NodeIndex node) {
    const parts = reading.parts!TryFinallyParts(node);
    if (reading.node(parts.finally_).kind == Node.Kind.missing)
        reading.elaboration.stopAt(reading.source, parts.finally_);
    const first = reading.numLives;
    // `auto`: the function keeps it.
    auto guard = OpenGuard(
        reading.source,
        parts.finally_,
        ScopeGuard.exit,
        isRead: false,
        hasRest: true,
    );
    checkNoOuterNames(reading, guard.statement);
    addGuard(reading, guard);
    // `auto`: the `finally` changes it.
    auto flow = statementInScope(reading, parts.body_);
    flow.endScope(reading, first);
    return flow;
}


// `synchronized` with no object. dmd reads it as this, with one section for
// each statement:
//   static shared void* section;
//   void* unused;
//   _d_criticalenter2(&section);
//   try { ... } finally { _d_criticalexit(section); }
// Its calls get no check, so they say nothing of the function.
private Flow synchronizedStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.native.value: TypeFacts;

    reading.findings.pure_ = Finding.broken;
    // `unused` is there for the jumps: D permits none that skips it.
    reading.addVariable(/*canCaseSkip*/ true);
    const section = reading.reserveTemporary(TypeFacts.pointer);
    static if (Reading.hasCode) {
        import snakebite.native.address: Address, Target;

        const own = reading.elaboration.staticData(TypeFacts.pointer);
        reading.loadFixedAddress(
            section,
            Address(Target.Kind.staticData, own.ptr, own.where),
        );
        callForSection(reading, DruntimeHook.criticalEnter, section);
    }
    const first = reading.numLives;
    addGuard(reading, OpenGuard(
        section: Nullable!size_t(section),
        kind: ScopeGuard.exit,
        hasRest: true,
    ));
    // `auto`: the end of the scope changes it.
    auto flow = statementInScope(reading, reading.firstChild(node));
    flow.endScope(reading, first);
    return flow;
}


// The body of a `synchronized` ends. The frame has the address of the section
// at `section`.
private Flow leaveSection(Reading)(ref Reading reading, in size_t section) {
    import snakebite.native.value: TypeFacts;

    static if (Reading.hasCode) {
        const own = reading.reserveTemporary(TypeFacts.pointer);
        reading.copyValue(
            own,
            CodeWriter.placeBehind(section),
            TypeFacts.pointer.size,
        );
        callForSection(reading, DruntimeHook.criticalExit, own);
    }
    return Flow.of(falling);
}


// Calls `hook` with the pointer at `argument`. dmd does not run it while it
// compiles.
private void callForSection(Reading)(
    ref Reading reading,
    in DruntimeHook hook,
    in size_t argument,
) {
    import snakebite.backends.bytecode.vm: Arg;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const start = reading.position;
    // `auto`: it gets its item.
    auto arguments = elaboration.arguments(/*numArguments*/ 1);
    arguments[0] = Arg(argument, /*offset*/ 0, size_t.sizeof);
    reading.callHook(elaboration.planOf(hook), arguments);
    reading.skipWhileCompiling(start);
}


// The statements of the mixin at `node`. They are in the block that
// the mixin is in.
private Flow mixedStatements(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.mixins: hasOwnNames, mixedInstance;
    import snakebite.frontends.rules.nesting: countedMixin;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const instance = mixedInstance(*elaboration, reading.source, node);
    if (instance.isNone || !hasOwnNames(*elaboration, instance)) {
        reading.invalid;
        return Flow.init;
    }
    const hasBlock = reading.node(node).kind == Node.Kind.templateMixin;
    const outer =
        reading.source.setUntilEnd(elaboration.scopeOf(instance).inCode);
    const template_ = elaboration.instance(instance).template_;
    const body_ = reading.source.bodyOf(template_);
    if (!hasBlock)
        return inSameScope(reading, body_);
    // The mixin of a template has a block of declarations in a function too.
    const outerCount = countedMixin(*elaboration, instance);
    const open = elaboration.openBlock(elaboration.scopeOf(instance));
    elaboration.reach(body_);
    return inSameScope(reading, body_);
}


// The statements in the block at `node`, in the scope that is around it.
private Flow compoundStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.jumps: endBlock, hasEntry;

    const visible = reading.visible;
    // `auto`: the statements change it.
    auto result = Flow.of(falling);
    // `auto`: each statement is the one before the next one.
    auto before = NodeIndex.init;
    // `auto`: the loop takes the children from it.
    auto children = reading.children(node);
    while (!children.empty) {
        const child = children.front;
        if (!before.isNone && result.assumed.falls)
            checkFallThrough(reading, before, child);
        const isEntered = (!result.possible.falls || !result.assumed.falls)
            && hasEntry(reading, child)
            && !isDropped(reading, children);
        if (isEntered) {
            result.possible.falls = true;
            result.assumed.falls = true;
        }
        if (result.possible.falls) {
            noteRest(reading);
            result.follow(statement(reading, child));
            before = child;
            children.popFront;
        } else
            // dmd can find that control gets here where it never does: see
            // `endSuccess`.
            result.assumed.follow(
                unreachedStatements(reading, children, before).assumed,
            );
        if (visible.areStatementsApart)
            endBlock(reading, visible);
    }
    return result;
}


// Whether the first one of `children` is a guard that dmd drops: one for a
// failure, with nothing after it. dmd then asks nothing about the labels in it.
private bool isDropped(Reading)(ref const Reading reading, Children children) {
    const node = reading.node(children.front);
    if (node.kind != Node.Kind.scopeGuard || node.guard != ScopeGuard.failure)
        return false;
    children.popFront;
    return children.empty;
}


// Reads the first ones of `children`, up to one that control can come into from
// another place. Nothing reaches them. `before` gets the last one.
private Flow unreachedStatements(Reading)(
    ref Reading reading,
    ref Children children,
    ref NodeIndex before,
) {
    import snakebite.frontends.rules.jumps: hasEntry;

    // `auto`: the statements change it.
    auto result = Flow.of(falling);
    reading.readUnreachable({
        const first = reading.numLives;
        do {
            noteRest(reading);
            before = children.front;
            result.follow(statement(reading, before));
            children.popFront;
        } while (!children.empty && !hasEntry(reading, children.front));
        if (!children.empty && reading.numLives != first)
            reading.notImplemented(
                children.front,
                "a label after a value to destroy that nothing reaches",
            );
        // D checks the statements of the guards in it too.
        result.endScope(reading, first);
    });
    return result;
}


// Another statement of the scope comes, an empty block too: a guard for a
// failure before it has something to guard.
private void noteRest(Reading)(ref Reading reading) {
    if (reading.hasUnwinding)
        reading.unwinding.noteRest;
}


// D refuses a path from a case with statements to the next one. `before` and
// `next` are statements in a block, and a path goes from the first one to the
// second one.
private void checkFallThrough(Reading)(
    ref Reading reading,
    NodeIndex before,
    in NodeIndex next,
) {
    if (reading.isInSkipped || !isCase(reading.node(next).kind))
        return;
    // The last statement in each block.
    while (reading.node(before).kind == Node.Kind.compound) {
        // `auto`: a loop goes over it.
        auto children = reading.children(before);
        if (children.empty)
            return;
        foreach (child; children)
            before = child;
    }
    if (!isCase(reading.node(before).kind))
        return;
    foreach (child; reading.children(before))
        if (reading.node(child).kind == Node.Kind.compound
                && hasCode(reading, child))
            reading.invalid;
}


private bool isCase(in Node.Kind kind) @safe @nogc nothrow pure {
    return kind == Node.Kind.case_ || kind == Node.Kind.caseRange
        || kind == Node.Kind.default_;
}


// Whether dmd says that the statement at `node` does something.
private bool hasCode(Reading)(ref Reading reading, in NodeIndex node) {
    import std.algorithm.searching: any;

    const kind = reading.node(node).kind;
    if (isCase(kind)) {
        // Its values do nothing.
        // Not `auto`, which is `const` here: the loop changes it.
        NodeIndex body_;
        foreach (child; reading.children(node))
            body_ = child;
        return hasCode(reading, body_);
    }
    const isBlock =
        kind == Node.Kind.compound || kind == Node.Kind.label;
    if (kind == Node.Kind.plainName)
        // The name of a label.
        return false;
    if (isBlock)
        return reading.children(node)
            .any!(child => hasCode(reading, child));
    if (kind == Node.Kind.scopeGuard || kind == Node.Kind.tryFinally
            || kind == Node.Kind.synchronized_)
        // dmd drops some of them.
        reading.notImplemented(
            node,
            "a case with a guard that control can leave to the next case",
        );
    with (Node.Kind)
        return kind != alias_ && kind != enumConstant && kind != enumType
            && kind != importedName && kind != template_ && kind != aggregate
            && kind != staticVariable;
}


// The statements of the branch that D takes. No rule reads the other one.
private Flow staticIfStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: staticCondition;

    const parts = reading.parts!StaticIfParts(node);
    const truth =
        staticCondition(*reading.elaboration, reading.source, parts.condition);
    if (truth.isNull) {
        reading.invalid;
        return Flow.init;
    }
    const chosen = truth.get ? parts.body_ : parts.else_;
    return reading.isAbsent(chosen)
        ? Flow.of(falling)
        : inSameScope(reading, chosen);
}


// Reads the statement at `node`. Its block is no scope: what comes after it
// uses its variables.
private Flow inSameScope(Reading)(ref Reading reading, in NodeIndex node) {
    return reading.node(node).kind == Node.Kind.compound
        ? compoundStatement(reading, node)
        : statement(reading, node);
}


// The statements of a `static foreach`, for each element.
private Flow staticForeachStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.jumps:
        endBlock, endTarget, startTarget, Target;
    import snakebite.frontends.rules.loops: eachOfStatic, variablesOfStatic;

    const source = reading.source;
    const body_ = reading.parts!StaticForeachParts(node).body_;
    const target = startTarget(reading, Target.Kind.staticLoop);
    const visible = reading.visible;
    reading.visible.areStatementsApart = true;
    // `auto`: the elements change it.
    auto result = Flow.of(falling);
    size_t numDone;
    const element = variablesOfStatic(source, node).element;
    const isValid = eachOfStatic(*reading.elaboration, source, node, {
        checkLifetime(
            reading,
            reading.elaboration.meaningIn(source, element),
            node,
        );
        if (numDone == 1) {
            checkVisibleNames(reading, body_);
            checkNames(reading, body_);
        }
        // The code after the loop can use the names of each of its mixins.
        bool isKept(in MemberSlot slot) {
            return reading.elaboration.meaningIn(source, slot).isContainer
                && isMixinOf(source, body_, slot);
        }
        if (numDone++ != 0)
            variablesOfStatic(source, node)
                .forgetBody(*reading.elaboration, source, &isKept);
        // The code after the loop is in the scope of its body.
        const firstLive = reading.numLives;
        result.follow(bodyOfElement!inSameScope(reading, body_, result));
        if (reading.numLives != firstLive)
            keepNames(reading, node, firstLive);
        return !reading.isInvalid;
    });
    endBlock(reading, visible);
    endTarget(reading, target);
    if (!isValid)
        reading.invalid;
    return reading.isInvalid ? Flow.init : result;
}


// Stops at `element`, one of a loop at `node` that the compiler runs, when it is
// a value whose copy or end runs code: dmd makes a variable for it.
private void checkLifetime(Reading)(
    ref Reading reading,
    in Meaning element,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.lifetimes: hasLifetime;

    const runsCode = element.isValue
        && hasLifetime(reading, reading.elaboration.valueOf(element).type);
    if (runsCode)
        reading.notImplemented(
            node,
            "an element of a loop whose copy or end runs code",
        );
}


// The body `body_` of a loop that the compiler runs, for one element, as `read`
// reads it. The bodies before it have the flow `before`.
private Flow bodyOfElement(alias read, Reading)(
    ref Reading reading,
    in NodeIndex body_,
    in Flow before,
) {
    Flow flow;
    if (before.possible.falls)
        flow = read(reading, body_);
    else {
        reading.readUnreachable({
            const first = reading.numLives;
            flow = read(reading, body_);
            flow.endScope(reading, first);
        });
        flow.possible = Exits.init;
    }
    return flow;
}


// `foreach (a; sequence)` or `foreach (index, a; sequence)`: the body for each
// element. The index is a constant.
package Flow overSequence(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in ForeachParts parts,
    in Meaning sequence,
) {
    import snakebite.frontends.rules.jumps:
        endBlock, endTarget, resolveContinues, startTarget, Target;
    import snakebite.frontends.rules.foreachloops: declareItem;
    import snakebite.frontends.rules.loops: CompiledVariables, eachItem;

    const source = reading.source;
    const form = reading.node(parts.form);
    const hasIndex = form.foreachUse.hasIndex;
    if (hasIndex)
        checkPlain(reading, parts.variable);
    const slot = reading.node(parts.variable).memberSlot;
    const element = hasIndex ? parts.second : parts.variable;
    const variables = CompiledVariables(
        element: reading.node(element).memberSlot,
        index: hasIndex ? slot : MemberSlot.init,
        isReverse: form.foreachUse.isReverse,
        slotsEnd: form.slotsEnd,
    );
    const target = startTarget(reading, Target.Kind.sequenceLoop);
    // `auto`: the elements change it.
    auto result = Flow.of(falling);
    size_t numDone;
    // Whether the body for one of them always leaves the function.
    bool isAnyLast;
    const isValid = eachItem(
        *reading.elaboration,
        source,
        parts.subject,
        sequence,
        variables,
        {
            if (numDone == 1)
                checkNames(reading, parts.body_);
            if (numDone++ != 0)
                variables.forgetBody(
                    *reading.elaboration,
                    source,
                    (in MemberSlot slot) => false,
                );
            const item =
                reading.elaboration.meaningIn(source, variables.element);
            checkLifetime(reading, item, element);
            Flow withVariable(ref Reading reading, in NodeIndex body_) {
                const firstLive = reading.numLives;
                const visible = reading.visible;
                const start = reading.mark;
                declareItem(reading, element, item);
                // `auto`: the statements and the end of the variable change it.
                auto flow = flowSince(reading, start);
                flow.follow(statement(reading, body_));
                if (!reading.isInvalid)
                    flow.endScope(reading, firstLive);
                endBlock(reading, visible);
                return flow;
            }
            // `auto`: the end of the iteration changes it.
            auto flow =
                bodyOfElement!withVariable(reading, parts.body_, result);
            if (reading.isInvalid)
                return false;
            const exits = flow.assumed;
            isAnyLast = isAnyLast
                || !(exits.falls || exits.breaks || exits.continues);
            flow.endIteration(resolveContinues(reading, target));
            result.follow(flow);
            return true;
        },
    );
    if (!isValid)
        reading.invalid;
    if (reading.isInvalid)
        return Flow.init;
    result.endLoop(endTarget(reading, target), isAnyLast);
    return result;
}


// The guards from the number `firstLive` on, which are in the body of the
// `static foreach` at `node`, keep the meaning of the names for this element.
private void keepNames(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in uint firstLive,
) {
    const parts = reading.parts!StaticForeachParts(node);
    foreach (i; firstLive .. reading.numLives) {
        const guard = reading.live(i).guard;
        if (guard.isNull)
            continue;
        reading.guard(guard.get).names ~= ElementNames.of(
            *reading.elaboration,
            reading.source,
            reading.node(node).memberSlot.value,
            reading.node(parts.form).slotsEnd,
        );
    }
}


// Whether `slot` is the one of a mixin whose names the code after `body_`, the
// body of a `static foreach`, can use.
private bool isMixinOf(
    in Scope source,
    in NodeIndex body_,
    in MemberSlot slot,
) @safe {
    import std.algorithm.searching: any;

    return source.children(body_).any!((child) {
        const item = source.node(child);
        if (item.kind == Node.Kind.expansion
                || item.kind == Node.Kind.templateMixin)
            return item.memberSlot == slot;
        if (item.kind == Node.Kind.staticForeach)
            return isMixinOf(
                source,
                source.parts!StaticForeachParts(child).body_,
                slot,
            );
        if (item.kind != Node.Kind.staticIf)
            return false;
        const parts = source.parts!StaticIfParts(child);
        return isMixinOf(source, parts.body_, slot)
            || (!source.isAbsent(parts.else_)
                && isMixinOf(source, parts.else_, slot));
    });
}


// Stops unless the index at `node` of a loop over a sequence is only a name in
// the text.
private void checkPlain(Reading)(ref Reading reading, in NodeIndex node) {
    const type = reading.parts!ParameterParts(node).type;
    if (!reading.isAbsent(type) || reading.node(node).passedAs.isRef)
        reading.notImplemented(
            node,
            "an index of a `foreach` over a sequence that is more than a "
                ~ "name",
        );
}


// Checks that the body `body_` of a loop that the compiler runs can declare its
// names again for another element.
private void checkNames(Reading)(ref Reading reading, in NodeIndex body_) {
    // The rules can ask for a part of such a declaration later, when the
    // names in it mean something else.
    foreach (item; reading.source.tree(body_))
        if (item.kind == Node.Kind.template_
                || item.kind == Node.Kind.aggregate
                || item.kind == Node.Kind.enumType)
            reading.notImplemented(
                body_,
                "a loop at compile time that declares a type or a template",
            );
        else if (item.kind == Node.Kind.staticVariable)
            reading.notImplemented(
                body_,
                "a loop at compile time with a static variable",
            );
}


// Marks the code as not valid when the statements in `body_`, for the element
// of a `static foreach` that was read last, declared a name that the code after
// the loop can use: the next element declares it too, and D permits only one.
private void checkVisibleNames(Reading)(
    ref Reading reading,
    in NodeIndex body_,
) {
    foreach (child; reading.children(body_)) {
        final switch (visibilityOf(reading.source, child)) with (Visible) {
            case no:
                break;
            case name:
                checkOverloadOfAlias(reading, child);
                reading.invalid;
                break;
            case ofSomeElements:
                reading.notImplemented(
                    child,
                    "a declaration for some elements of a `static foreach` in "
                        ~ "a function",
                );
            case template_:
                reading.notImplemented(
                    child,
                    "a function or a template in a `static foreach` in a "
                        ~ "function",
                );
        }
    }
}


// Stops at the alias at `node` of a function or a template in the block of a
// mixin: for D, it adds to the overloads of its name, and the one for the next
// element can do so too.
private void checkOverloadOfAlias(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const source = reading.source;
    const item = reading.node(node);
    if (item.kind != Node.Kind.alias_ || source.instance.isNone)
        return;
    const block = reading.elaboration.instance(source.instance).template_;
    const isOverload = !source.template_(block).isFunction
        && reading.elaboration.meaningIn(source, item.memberSlot).isSymbol;
    if (isOverload)
        reading.notImplemented(node, "overloads that a loop declares");
}


// Whether the statements after a statement in the same block can use a name
// that it declares.
private enum Visible {
    no,
    name,
    // Only some elements can have the declaration.
    ofSomeElements,
    // Another element can declare an overload.
    template_,
}


private enum notStatement = " is not a statement";


private Visible visibilityOf(in Scope source, in NodeIndex node) @safe {
    import snakebite.failure.report: internalFailure;
    import std.algorithm.searching: any;
    import std.conv: text;

    bool isAnyVisible(in NodeIndex block) {
        return source.children(block).any!(child =>
            visibilityOf(source, child) != Visible.no
        );
    }

    final switch (source.node(node).kind) with (Node.Kind) {
        case variable, uninitialized, staticVariable, alias_, enumConstant,
                aggregate, enumType:
            return Visible.name;
        case staticIf: {
            const parts = source.parts!StaticIfParts(node);
            const isAny = isAnyVisible(parts.body_)
                || (!source.isAbsent(parts.else_) && isAnyVisible(parts.else_));
            return isAny ? Visible.ofSomeElements : Visible.no;
        }
        case staticForeach: {
            const body_ = source.parts!StaticForeachParts(node).body_;
            return isAnyVisible(body_) ? Visible.ofSomeElements : Visible.no;
        }
        case template_:
            return Visible.template_;
        // The next element checks the names that its text declares.
        case expansion, templateMixin, compound, expression, if_, while_, do_,
                for_, foreach_, switch_, finalSwitch, case_, caseRange,
                default_, label, return_, break_, continue_, breakTo,
                continueTo, goto_, gotoCase, gotoDefault, assert_, staticAssert,
                importedName, attribute, fullImport, message, with_, missing,
                scopeGuard, tryFinally, synchronized_:
            return Visible.no;
        case basicType, name, parameter, integer, boolean, absent, comma,
                assign, conditional, andAnd, orOr, binary, unary, not,
                prefixStep, postfixStep, cast_, call, slot, plainName, null_,
                floating_, string_, dollar, obsoleteType, typeKeyword,
                templateRecord, functionLiteral, foreachForm, variableRecord,
                addressOf, dereference, moduleScope, dot, instance, index,
                slice, arrayLiteral, qualified, pointer, functionType,
                parameterType, typeof_, vector, is_, traits, enumMember, bases,
                super_, new_, typeid_, successor, field, templateParameter,
                aliasAssign, namedArgument, lateName, mixedPart, fileName,
                lineNumber:
            internalFailure(text(source.node(node).kind, notStatement));
    }
}


private Flow declareVariable(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.aggregates: checkInitial, hasDefault;
    import snakebite.frontends.rules.arrays:
        ArrayTarget, IsInitial, storeArray, valueFor;
    import snakebite.frontends.rules.contexts: giveContexts;
    import snakebite.frontends.rules.expressions: anyOperand;
    import snakebite.frontends.rules.functions: checkInout, checkType;
    import snakebite.frontends.rules.layouts: hasPointers, innermost;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;
    import snakebite.frontends.rules.variables: lengthOfLocal;

    const start = reading.mark;
    const startOfCode = reading.position;
    const parts = reading.parts!VariableParts(node);
    // D takes the type of the value when the text has no type.
    const qualifiers = qualifiersOfInferred(reading.source, parts.type);
    const isInferred = !qualifiers.isNull;
    // `auto`: a value gives it a type.
    auto type = isInferred
        ? Type(BasicType.void_)
        : typeOfVariable(reading, parts.type);
    if (reading.isInvalid)
        return Flow.init;
    const isInitial = reading.isAbsent(parts.initializer);
    const isBraced = reading.node(parts.initializer).kind == Node.Kind.call
        && reading.isAbsent(reading.firstChild(parts.initializer));
    const item = reading.node(node);
    const isReturned = (isInferred || isReturnedInMemory(reading, type))
        && isReturnedVariable(reading, item.memberSlot, node);
    beginExpression(reading);
    if (!isInitial)
        reading.wanted = isReturned
            ? Wanted(Wanted.Taker.returnedVariable)
            : Wanted(Wanted.Taker.variable);
    // `auto`: a type gives it a value.
    auto value = Value.init;
    if (isInferred) {
        if (isInitial) {
            reading.invalid;
            return Flow.init;
        }
        if (isBraced)
            reading.notImplemented(node, "`{ a: b }` with no type");
        value = anyOperand(reading, parts.initializer);
        type = reading.elaboration.qualified(value.type, qualifiers.get);
        checkQualified(reading, value, type, parts.initializer);
        value = value.isUsable ? value.reinterpreted(type) : value;
    } else if (isBraced)
        value = bracedValue(reading, parts.initializer, type);
    else if (!isInitial)
        value = valueFor(reading, parts.initializer, type, IsInitial.yes);
    reading.wanted = Wanted.init;
    if (reading.isInvalid)
        return Flow.init;
    checkType(*reading.elaboration, reading.source, node, type);
    checkInout(reading, type, node);
    if (reading.isInvalid)
        return Flow.init;
    // `@safe` code cannot read a pointer that has no value.
    if (item.kind == Node.Kind.uninitialized
            && hasPointers(
                *reading.elaboration,
                innermost(reading.elaboration.types, type),
            ))
        reading.findings.safe = Finding.broken;
    if (isInitial) {
        if (item.kind != Node.Kind.uninitialized
                && !hasDefault(*reading.elaboration, type)) {
            reading.invalid;
            return Flow.init;
        }
        checkInitial(*reading.elaboration, reading.source, node, type);
        value = initialOf(reading, type);
    }

    const isResult = isReturned && isResultType(reading, type, node);
    size_t place;
    if (isResult)
        place = reading.returnPlace;
    else if (value.isNew)
        place = value.place;
    else
        place = reading.reserveVariable(reading.factsOf(type));
    const variable = StoredValue(type, place, node);
    const isArray = !type.isBasic
        && reading.elaboration.kindOf(type) == TypeTable.Kind.staticArray;
    // dmd makes a new one each time that a run comes here.
    const isRenewed = (reading.isInLoop || reading.hasLabel)
        && (isArray || reading.elaboration.kindOf(type).isAggregate);
    if (item.kind == Node.Kind.uninitialized)
        // D refuses a read of it at compile time.
        stopNext(reading, node, StoppedOperation.uninitializedVariable);
    else if (isArray && !isInitial && !hasLifetime(reading, type))
        storeArray(
            reading,
            value,
            parts.initializer,
            ArrayTarget(place, NodeIndex.init, /*isInitial*/ true),
        );
    else
        construct(reading, value, place, node);
    if (isInitial && item.kind != Node.Kind.uninitialized)
        giveContexts(reading, variable);
    endExpression(reading, reading.firstTemporary, node);
    if (isResult)
        reading.returnedSlot = item.memberSlot;
    // dmd destroys the result of the function in a `catch` that it makes.
    if (isResult && isDestroyed(reading, type))
        reading.unwinding.hasCatch = true;
    begin(reading, variable, isResult ? IsResult.yes : IsResult.no);
    if (isRenewed)
        reading.guardRenewed(startOfCode, place, reading.factsOf(type).size);
    // `auto`: it can get a value.
    auto declared = Local(type, place);
    declared.declaration = CodeWriter.Part(startOfCode, reading.position);
    declared.node = node;
    if (type.isFixed && item.kind != Node.Kind.uninitialized) {
        if (value.isInteger)
            declared.range = value.range;
        if (value.isConstant)
            declared.constant = value.constant;
        else if (!isInitial) {
            declared.initializer = parts.initializer;
            declared.instance = reading.source.instance;
        }
    }
    if (value.isText && !isInitial && type.isFixed)
        declared.range = lengthOfLocal(reading, value);
    reading.elaboration.addLocal(reading.source, item.memberSlot, declared);
    const hasValue = item.kind != Node.Kind.uninitialized;
    reading.addVariable(/*canCaseSkip*/ !hasValue);
    return flowSince(reading, start);
}


// Stops when `value`, of the expression at `node`, does not convert to `type`,
// its own type with more qualifiers, by its type alone: D then finds out if
// something else refers to the same memory.
private void checkQualified(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    if (reading.isInvalid || !value.isUsable)
        return;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // Nothing else refers to the elements of a literal.
    const isLiteral = reading.node(node).kind == Node.Kind.arrayLiteral;
    const from = isLiteral ? elaboration.nextOf(value.type) : value.type;
    const to = isLiteral ? elaboration.nextOf(type) : type;
    if (conversionOf(*elaboration, from, to) == Match.none)
        reading.notImplemented(node, "this conversion of a value");
}


// Whether the function returns `type`, the one of the variable at `node` that
// each `return` returns, in storage that the caller gives.
private bool isResultType(Reading)(
    ref Reading reading,
    in Type type,
    in NodeIndex node,
) {
    if (!isReturnedInMemory(reading, type))
        return false;
    const returned = reading.findings.returnType;
    if (!returned.isNull && returned.get.unqualified != type.unqualified)
        reading.notImplemented(
            node,
            "a variable that a function returns as another type",
        );
    return true;
}


// The value `{ a: b }` at `node` for a variable of `type`.
private Value bracedValue(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: declares, demandFields;
    import snakebite.frontends.rules.layouts: innermost;
    import snakebite.frontends.rules.lifetimes: addUnowned;
    import snakebite.frontends.rules.literals: structLiteral;
    import snakebite.frontends.rules.typetable: isAggregate;
    import snakebite.frontends.syntax.identifiers: Identifiers;

    const isOfFields = reading.elaboration.kindOf(type).isAggregate
        && !declares(*reading.elaboration, type, Identifiers.WellKnown.__ctor_);
    if (!isOfFields)
        reading.notImplemented(node, "`{ a: b }` for no struct of only fields");
    checkArraysIn(reading, node, type);
    // dmd gives a value in the braces to a constructor of the field.
    foreach (index; demandFields(*reading.elaboration, type).declared) {
        const field = reading.elaboration.field(index).type;
        const inner = innermost(reading.elaboration.types, field);
        const hasConstructor = reading.elaboration.kindOf(inner).isAggregate
            && declares(
                *reading.elaboration,
                inner,
                Identifiers.WellKnown.__ctor_,
            );
        if (hasConstructor)
            reading.notImplemented(
                node,
                "`{ a: b }` for a struct whose field has a constructor",
            );
    }
    const literal = structLiteral(
        reading,
        node,
        reading.firstChild(node),
        type,
        reading.takeWanted,
    );
    addUnowned(reading, literal, node);
    return literal;
}


// Stops when the value `{ a: b }` at `node`, of `type`, can have an array
// literal with a copy of a value that has a postblit. dmd does not run the
// postblit there: it gives the literal its type before it looks for copies
// (`visitArray` in `initsem.d`).
private void checkArraysIn(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.lifetimes: isCopied;
    import snakebite.frontends.syntax.representation: NamedArgumentParts;

    if (!isCopied(reading, type))
        return;
    const none = reading.firstChild(node);
    foreach (argument; reading.source.childrenAfter(node, none)) {
        const isNamed =
            reading.node(argument).kind == Node.Kind.namedArgument;
        const value = isNamed
            ? reading.parts!NamedArgumentParts(argument).value
            : argument;
        if (reading.node(unmixed(reading, value)).kind
                == Node.Kind.arrayLiteral)
            reading.notImplemented(
                value,
                "an array literal in `{ a: b }` of values with a postblit",
            );
    }
}


// The qualifiers at `node` of a variable that has no type in the text, or null
// when it has one.
package Nullable!Qualifiers qualifiersOfInferred(
    in Scope scope_,
    in NodeIndex node,
) @safe {
    import std.typecons: nullable;

    const item = scope_.node(node);
    if (item.kind == Node.Kind.absent)
        return Qualifiers.none.nullable;
    if (item.kind != Node.Kind.qualified)
        return Nullable!Qualifiers.init;
    const inner = qualifiersOfInferred(scope_, scope_.firstChild(node));
    if (inner.isNull)
        return inner;
    if (inner.get != Qualifiers.none)
        scope_.notImplemented(node, "a variable with two qualifiers");
    return item.qualifiers.nullable;
}


private Type typeOfVariable(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: typeAt;

    const type = typeAt(*reading.elaboration, reading.source, node);
    if (type.isNull || type.get.isAny(BasicType.void_)) {
        reading.invalid;
        return Type(BasicType.void_);
    }
    return type.get;
}


// The value of a variable of `type` that the text gives none, and the first one
// of an `out` parameter.
package Value initialOf(Reading)(ref Reading reading, in Type type) {
    import snakebite.frontends.rules.checking: valueOfTyped;
    import snakebite.frontends.rules.properties: initialBits, initialValue;

    if (reading.elaboration.kindOf(type) == TypeTable.Kind.enum_) {
        const first = initialValue(*reading.elaboration, type);
        return first.isValue
            ? valueOfTyped(reading.elaboration.valueOf(first))
            : reading.invalid;
    }
    // `auto`: it gets the qualifiers.
    auto value = type.isBasic && !type.basic.isFloating
        ? Value.ofConstant(type.initialBits, type.basic)
        : Value.ofInitial(type);
    value.type = type;
    return value;
}


private Flow expressionStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const start = reading.mark;
    const expression = reading.firstChild(node);
    reading.leavingCall = expression;
    beginExpression(reading);
    const result = discarded(reading, expression);
    if (result.use == Use.useless)
        reading.invalid;
    endExpression(reading, reading.firstTemporary, node);
    if (!result.value.type.isAny(BasicType.noreturn_))
        return flowSince(reading, start);
    reading.fieldsSet.addHalt;
    // `auto`: the call can throw.
    auto flow = Flow.of(ending);
    if (reading.hasThrowSince(start))
        flow.addThrow;
    return flow;
}


private Flow assertStatement(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.failure.assertion: messageOf;
    import snakebite.frontends.rules.expressions: anyOperand;
    import snakebite.frontends.rules.pointers: makeCondition;
    import snakebite.frontends.rules.typetable: isClassOrInterface;
    import snakebite.frontends.rules.value: isSeen;
    import snakebite.language.call.druntimehook: defaultAssertMessage;

    const parts = reading.parts!AssertParts(node);
    const start = reading.mark;
    beginExpression(reading);
    // `auto`: it becomes a condition.
    auto value = anyOperand(reading, parts.condition);
    // D also checks the invariant of an object.
    if (reading.elaboration.kindOf(value.type).isClassOrInterface)
        reading.notImplemented(node, "an `assert` of an object");
    makeCondition(reading, value, parts.condition);
    reading.settle(value);
    if (reading.isInvalid)
        return Flow.init;
    if (value.assignment.isSeen)
        reading.notImplemented(node, "an `assert` of an assignment");
    const message = reading.isAbsent(parts.message)
        ? defaultAssertMessage(isInUnittest(reading))
        : messageAt(reading, parts.message).messageOf;
    if (reading.isInvalid)
        return Flow.init;
    static if (Reading.hasCode)
        if (value.truth != Truth.alwaysTrue) {
            const settled = reading.settled(value);
            reading.checkAssertion(
                reading.placeOf(settled),
                reading.factsOf(settled.type).size,
                message,
                reading.elaboration.fileNameOf(reading.source, node),
                reading.elaboration.lineOf(reading.source, node),
            );
        }
    endExpression(reading, reading.firstTemporary, node);
    if (value.truth != Truth.alwaysFalse)
        return flowSince(reading, start);
    reading.fieldsSet.addHalt;
    // One that always fails ends the program.
    return Flow.of(ending);
}


// Whether the source of the reading is directly in a `unittest` block.
private bool isInUnittest(Reading)(ref Reading reading) {
    import snakebite.start.data: StartRole;

    const instance = reading.source.instance;
    if (instance.isNone)
        return false;
    const role = reading.elaboration.templateOf(instance).startRole;
    return !role.isNull && role.get == StartRole.unitTest;
}


// The text that the message at `node` of an `assert` is when the program
// compiles.
private string messageAt(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.typenames: nameOf;
    import snakebite.frontends.syntax.identifiers: Identifiers;

    const item = reading.node(node);
    if (item.kind == Node.Kind.binary
            && item.operator == Operator.concatenate) {
        const parts = reading.parts!OperandParts(node);
        const left = messageAt(reading, parts.left);
        return left ~ messageAt(reading, parts.right);
    }
    if (item.kind == Node.Kind.string_)
        return reading.source.stringOf(item).idup;
    if (item.kind == Node.Kind.dot) {
        const parts = reading.parts!DotParts(node);
        if (reading.source.identifierAt(parts.name)
                == Identifiers.WellKnown.stringof_) {
            const type =
                typeAt(*reading.elaboration, reading.source, parts.base);
            if (!type.isNull)
                return nameOf(
                    *reading.elaboration,
                    reading.source,
                    node,
                    type.get,
                );
        }
    }
    return stopAtMessage(reading, node);
}


private string stopAtMessage(Reading)(ref Reading reading, in NodeIndex node) {
    reading.notImplemented(node, "this message of an `assert`");
}


private Flow ifStatement(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.constructors: joinPaths;
    import snakebite.frontends.rules.jumps: endBlock;

    scope branches = reading.startBranches;
    const visible = reading.visible;
    const parts = reading.parts!IfParts(node);
    const hasElse = !reading.isAbsent(parts.else_);

    const start = reading.mark;
    CodeWriter.PendingJumps toElse;
    beginExpression(reading);
    checkWritten(reading, parts.condition);
    const truth = branchOn(
        reading,
        parts.condition,
        /*jumpWhen*/ false,
        toElse,
    ).truth;
    // The branches come after the end of the values of the condition, so only
    // values that a call took can be left.
    endExpression(reading, reading.firstTemporary, parts.condition);
    const canThrow = reading.hasThrowSince(start);

    const beforeBranches = reading.fieldsSet;
    Flow result;
    if (truth == Truth.alwaysFalse)
        reading.readSkipped({ statementInScope(reading, parts.body_); });
    else
        result = statementInScope(reading, parts.body_);
    // dmd ends the scope of the condition before the other branch.
    endBlock(reading, visible);

    CodeWriter.PendingJumps toEnd;
    if (hasElse && result.possible.falls && truth == Truth.unknown)
        reading.addPending(toEnd, reading.jump);
    reading.resolveHere(toElse);
    const setInBody = reading.fieldsSet;
    reading.fieldsSet = beforeBranches;
    if (truth != Truth.alwaysTrue)
        result.add(
            hasElse
                ? statementInScope(reading, parts.else_)
                : Flow.of(falling),
        );
    else if (hasElse)
        reading.readSkipped({ statementInScope(reading, parts.else_); });
    joinPaths(reading, setInBody);
    reading.resolveHere(toEnd);
    if (canThrow)
        result.addThrow;
    return result;
}


// The exits of a loop that tests its condition first, whose truth is `truth`.
// Its body has the exits `body_`.
package Exits exitsOfLoop(in Exits body_, in Truth truth)
    @safe @nogc nothrow pure
{
    return Exits(
        // dmd does not look where a jump goes.
        falls: truth != Truth.alwaysTrue || body_.breaks || body_.jumps,
        returns: body_.returns,
        halts: body_.halts,
        throws: body_.throws,
        jumps: body_.jumps,
    );
}


private Flow whileStatement(Reading)(ref Reading reading, in NodeIndex node) {
    scope branches = reading.startBranches;
    const parts = reading.parts!WhileParts(node);
    return loopWithTest(
        reading,
        parts.condition,
        /*increment*/ NodeIndex.init,
        parts.body_,
    );
}


private Flow forStatement(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.jumps: endBlock;

    scope branches = reading.startBranches;
    const parts = reading.parts!ForParts(node);
    const firstLive = reading.numLives;
    const visible = reading.visible;
    const label = reading.takeLabel;
    // `auto`: the loop comes after it.
    auto result = Flow.of(falling);
    if (!reading.isAbsent(parts.initializer)) {
        result = inSameScope(reading, parts.initializer);
        if (!reading.isInvalid && !result.possible.falls)
            reading.notImplemented(
                parts.initializer,
                "a `for` whose first statement does not end",
            );
    }
    reading.label = label;
    const increment = reading.isAbsent(parts.increment)
        ? NodeIndex.init
        : parts.increment;
    result.follow(
        loopWithTest(reading, parts.condition, increment, parts.body_),
    );
    result.endScope(reading, firstLive);
    endBlock(reading, visible);
    return result;
}


// A loop that tests its condition before each iteration. The condition can be
// absent. `increment` is the expression that runs after each iteration, or
// none.
private Flow loopWithTest(Reading)(
    ref Reading reading,
    in NodeIndex condition,
    in NodeIndex increment,
    in NodeIndex body_,
) {
    import snakebite.frontends.rules.checking: stopAtTemplate;
    import snakebite.frontends.rules.jumps: endBlock, endIncrement, endTarget,
        resolveContinues, startTarget, Target;

    scope inLoop = reading.startLoop;
    const outer = reading.visible;
    const firstLabel = reading.elaboration.labels.length;
    const firstGoto = reading.elaboration.gotos.length;
    const target = startTarget(reading, Target.Kind.loop);
    const start = reading.numInstructions;
    const beforeCondition = reading.mark;
    CodeWriter.PendingJumps toEnd;
    beginExpression(reading);
    if (!reading.isAbsent(condition))
        checkWritten(reading, condition);
    const truth = reading.isAbsent(condition)
        ? Truth.alwaysTrue
        : branchOn(
            reading,
            condition,
            /*jumpWhen*/ false,
            toEnd,
            ConditionOf.loop,
        ).truth;
    endExpression(reading, reading.firstTemporary, condition);
    // `auto`: the parts of the loop add to it.
    auto result = flowSince(reading, beforeCondition);

    Flow flow;
    // Reads the increment; dmd counts what it throws also when no path
    // reaches it.
    void readIncrement() {
        const beforeIncrement = reading.mark;
        const visible = reading.visible;
        beginExpression(reading);
        discarded(reading, increment);
        stopAtTemplate(reading, increment);
        endExpression(reading, reading.firstTemporary, increment);
        endIncrement(reading, visible, firstLabel, firstGoto);
        if (reading.hasThrowSince(beforeIncrement))
            flow.addThrow;
    }
    void iterate() {
        flow = statementInScope(reading, body_);
        const isContinued = resolveContinues(reading, target);
        const isRepeated = flow.possible.falls || isContinued;
        // D permits an increment that does nothing.
        if (!increment.isNone && isRepeated)
            readIncrement;
        else if (!increment.isNone)
            reading.uncoded(&readIncrement);
        if (isRepeated)
            reading.jump(start);
    }
    if (truth == Truth.alwaysFalse)
        reading.readSkipped(&iterate);
    else
        iterate;
    endBlock(reading, outer);
    reading.resolveHere(toEnd);
    flow.possible.breaks = endTarget(reading, target);
    if (truth == Truth.alwaysFalse)
        return result;
    const loopFlow = Flow(
        exitsOfLoop(flow.possible, truth),
        exitsOfLoop(flow.assumed, truth),
    );
    result.follow(loopFlow);
    return result;
}


private Flow doStatement(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.jumps:
        endTarget, resolveContinues, startTarget, Target;

    scope branches = reading.startBranches;
    const parts = reading.parts!DoParts(node);

    const target = startTarget(reading, Target.Kind.loop);
    const start = reading.numInstructions;
    // Whether the body can throw decides if the program is valid: see
    // `exitsOfDo`.
    const outerNeeds = reading.needsAttributes;
    reading.needsAttributes = true;
    const flow = bodyOfDo(reading, parts.body_);
    reading.needsAttributes = outerNeeds;
    const isContinued = resolveContinues(reading, target);

    CodeWriter.PendingJumps again;
    Truth truth;
    bool canThrow;
    void readCondition() {
        const beforeCondition = reading.mark;
        beginExpression(reading);
        checkWritten(reading, parts.condition);
        truth = branchOn(
            reading,
            parts.condition,
            /*jumpWhen*/ true,
            again,
            ConditionOf.loop,
        ).truth;
        endExpression(reading, reading.firstTemporary, parts.condition);
        canThrow = reading.hasThrowSince(beforeCondition);
    }
    const isTested = flow.possible.falls || isContinued;
    if (isTested)
        readCondition;
    else {
        reading.readUnreachable(&readCondition);
        again = CodeWriter.PendingJumps.init;
    }
    if (isTested && truth == Truth.alwaysTrue)
        reading.jump(start);
    reading.resolve(again, start);
    const isBroken = endTarget(reading, target);
    const possible = Exits(
        falls: isBroken || (isTested && truth != Truth.alwaysTrue),
        returns: flow.possible.returns,
        halts: flow.possible.halts,
        throws: flow.possible.throws || (isTested && canThrow),
    );
    return Flow(possible, exitsOfDo(flow.assumed, truth, canThrow));
}


// For D, the condition of a `do` is not in the loop.
private Flow bodyOfDo(Reading)(ref Reading reading, in NodeIndex node) {
    scope inLoop = reading.startLoop;
    return statementInScope(reading, node);
}


// The exits that dmd finds for a `do` whose body has the exits `body_`.
// `truth` is of the condition, and `canThrow` says whether that can throw.
//
// dmd forgets the `break` of a body that can also leave the function and that
// never gets to the condition, as in `do { f(); break; } while (true);`. It
// then accepts a function with no `return` after the loop, and does not count
// a statement after the loop.
private Exits exitsOfDo(in Exits body_, in Truth truth, in bool canThrow)
    @safe @nogc nothrow pure
{
    enum onlyBreaking = Exits(breaks: true);

    if (body_ == onlyBreaking)
        return falling;
    const isTested = body_.falls || body_.continues;
    return Exits(
        falls: isTested && (truth != Truth.alwaysTrue || body_.breaks),
        returns: body_.returns,
        halts: body_.halts,
        throws: body_.throws || (isTested && canThrow),
        jumps: body_.jumps,
    );
}
