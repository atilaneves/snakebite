module snakebite.frontends.rules.statements;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.conditions: branchOn, ConditionOf;
import snakebite.frontends.rules.discards: discarded, Use;
import snakebite.frontends.rules.elaboration: Local, Scope;
import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
import snakebite.frontends.rules.expressions: converted, expression;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.lifetimes:
    begin, beginExpression, construct, endExpression, hasLifetime, isDestroyed,
    Live, StoredValue;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.mixins: unmixed;
import snakebite.frontends.rules.reading: Loop, Wanted;
import snakebite.frontends.rules.returns:
    isReturnedInMemory, isReturnedVariable, returnStatement;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.unwinding: Exit, leaveLoop, OpenGuard;
import snakebite.frontends.rules.value: Owner, Truth, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    AssertParts, BasicType, DoParts, DotParts, ForParts, IfParts, Node,
    OperandParts, Operator, Qualifiers, ForeachParts, ScopeGuard, StaticIfParts,
    TryFinallyParts, VariableParts, WhileParts;
import snakebite.language.control.protection: StatementExits;
import std.typecons: Nullable;


// The ways that control can take out of a statement.
package struct Exits {
    // To the statement after it.
    package bool falls;
    package bool breaks;
    package bool continues;
    package bool returns;
    // Out of the program.
    package bool halts;
    package bool throws;

    private void add(in Exits other) @safe @nogc nothrow pure {
        foreach (i, ref way; this.tupleof)
            way |= other.tupleof[i];
    }

    // These are the exits of the body of a `finally` that has the exits
    // `finally_` (`visitTryFinally` in `blockexit.d` of dmd).
    private void endIn(Exits finally_) @safe @nogc nothrow pure {
        enum onlyHalting = Exits(halts: true);

        if (this == onlyHalting)
            return;
        if (finally_ == onlyHalting)
            this = Exits.init;
        falls = falls && finally_.falls;
        finally_.falls = false;
        add(finally_);
    }

    // What the shared rules for cleanups ask.
    package StatementExits ofBody() const @safe @nogc nothrow pure {
        return StatementExits(
            falls: falls,
            throws: throws,
            halts: halts,
            jumps: breaks || continues || returns,
        );
    }

    // These are the exits of the statements up to now. Another one, with the
    // exits `next`, comes after them.
    private void follow(in Exits next) @safe @nogc nothrow pure {
        if (!falls)
            return;
        falls = false;
        add(next);
    }

    // The exits of a loop that tests its condition first, whose truth is
    // `truth`. These are the exits of its body.
    private Exits ofLoop(in Truth truth) const @safe @nogc nothrow pure {
        return Exits(
            falls: truth != Truth.alwaysTrue || breaks,
            returns: returns,
            halts: halts,
            throws: throws,
        );
    }
}


// Where control goes after a statement.
package struct Flow {
    // The exits that a path of the code has.
    package Exits possible;
    // The exits that dmd finds. They decide if a program is valid, and some
    // of the possible ones can be missing: see `exitsOfDo`.
    package Exits assumed;

    private static Flow of(in Exits exits) @safe @nogc nothrow pure {
        return Flow(exits, exits);
    }

    private void add(in Flow other) @safe @nogc nothrow pure {
        possible.add(other.possible);
        assumed.add(other.assumed);
    }

    package void follow(in Flow next) @safe @nogc nothrow pure {
        possible.follow(next.possible);
        assumed.follow(next.assumed);
    }

    // These are the exits of the body of a loop over a sequence for one
    // element: a `continue` goes to the next one.
    private void endIteration() @safe @nogc nothrow pure {
        foreach (exits; [&possible, &assumed]) {
            exits.falls = exits.falls || exits.continues;
            exits.continues = false;
        }
    }

    // These are the exits of the bodies of such a loop for all elements: a
    // `break` goes to the end of the loop. dmd finds that control does not get
    // there when the body for one element, whichever it is, always leaves the
    // function: `isAnyLast` says whether there is one.
    private void endLoop(in bool isAnyLast) @safe @nogc nothrow pure {
        foreach (exits; [&possible, &assumed]) {
            exits.falls = exits.falls || exits.breaks;
            exits.breaks = false;
        }
        assumed.falls = !isAnyLast;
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
            endValue(reading, isParameterProtected(assumed.ofBody));
    }

    // Ends the last value or guard that the code has to end.
    private void endLast(Reading)(ref Reading reading) {
        final switch (reading.live(reading.numLives - 1).kind)
                with (Live.Kind) {
            case value:
                return endValue(reading, /*isProtected*/ true);
            case result:
                return endResult(reading);
            case finally_:
                return endFinally(reading);
            case success:
                return endSuccess(reading);
            case failure:
                return endFailure(reading);
        }
    }

    // An exception from the scope destroys the value if `isProtected`.
    private void endValue(Reading)(ref Reading reading, in bool isProtected) {
        import snakebite.frontends.rules.lifetimes: destroy;
        import snakebite.frontends.rules.unwinding: dropLast, endProtection;

        const index = reading.numLives - 1;
        const live = reading.live(index);
        const end = reading.numInstructions;
        if (possible.falls)
            destroy(reading, live.value);
        if (isProtected)
            endProtection(reading, index, end);
        else
            dropLast(reading, index);
        endWithDestructor(reading, live);
    }

    // The destructor of `live` runs at the end of the scope.
    private void endWithDestructor(Reading)(
        ref Reading reading,
        in Live live,
    ) {
        const canThrow = live.throwing != Finding.kept;
        if (canThrow)
            reading.addThrow(live.throwing);
        const exits = Exits(falls: true, throws: canThrow);
        possible.endIn(exits);
        assumed.endIn(exits);
    }

    // Only an exception destroys the value.
    private void endResult(Reading)(ref Reading reading) {
        import snakebite.frontends.rules.lifetimes: destroy;
        import snakebite.frontends.rules.unwinding: dropLast;

        const index = reading.numLives - 1;
        const live = reading.live(index);
        const end = reading.numInstructions;
        if (Reading.hasCode && live.firstProtected != end)
            writeInCatch(reading, index, end, {
                destroy(reading, live.value);
                return true;
            });
        else
            dropLast(reading, index);
        endWithDestructor(reading, live);
    }

    // As `writeCatch`, for a scope whose end the normal path can get to.
    private void writeInCatch(Reading, Write)(
        ref Reading reading,
        in uint live,
        in size_t end,
        scope Write write,
    ) {
        import snakebite.frontends.rules.unwinding: writeCatch;

        CodeWriter.PendingJumps over;
        if (possible.falls)
            reading.addPending(over, reading.jump);
        writeCatch(reading, live, end, write);
        reading.resolveHere(over);
    }

    private void endFinally(Reading)(ref Reading reading) {
        import snakebite.frontends.rules.unwinding: writeCleanup;

        const index = reading.numLives - 1;
        const guard = reading.live(index).guard;
        const end = reading.numInstructions;
        startGuard(reading, guard);
        Flow flow;
        writeCleanup(
            reading,
            index,
            end,
            { flow = cleanup(reading, guard); },
        );
        endGuard(reading, guard, flow);
    }

    // The statement of a `scope(success)` runs on each way out of the scope but
    // an exception.
    private void endSuccess(Reading)(ref Reading reading) {
        import snakebite.frontends.rules.unwinding: dropLast;

        const index = reading.numLives - 1;
        const guard = reading.live(index).guard;
        const isReached =
            possible.falls || reading.unwinding.guards[guard].hasExits;
        dropLast(reading, index);
        Flow flow;
        if (isReached) {
            startGuard(reading, guard);
            flow = cleanup(reading, guard);
        } else
            reading.readUnreachable({ flow = cleanup(reading, guard); });
        // For dmd, a condition skips the statement.
        flow.assumed.falls = true;
        endGuard(reading, guard, flow);
    }

    // The statement of the guard `guard` comes: control gets there from the
    // end of the scope and from the jumps to it.
    private void startGuard(Reading)(ref Reading reading, in uint guard) {
        // `auto`: its jumps get their target.
        auto open = &reading.unwinding.guards[guard];
        if (possible.falls && open.hasExits)
            reading.loadWord(open.selector, Exit.none);
        reading.resolveHere(open.jumps);
    }

    // The statement of the guard `guard` ended and has the flow `flow`.
    private void endGuard(Reading)(
        ref Reading reading,
        in uint guard,
        in Flow flow,
    ) {
        import snakebite.frontends.rules.unwinding: goOn;

        if (reading.isInvalid)
            return;
        if (flow.possible.falls)
            goOn(reading, guard, possible.falls);
        possible.endIn(flow.possible);
        assumed.endIn(flow.assumed);
    }

    private void endFailure(Reading)(ref Reading reading) {
        import snakebite.frontends.rules.unwinding: dropLast;

        const index = reading.numLives - 1;
        const live = reading.live(index);
        const end = reading.numInstructions;
        const hasRest = reading.unwinding.guards[live.guard].hasRest;
        // Nothing after this looks for a statement after the guard.
        reading.unwinding.guards[live.guard].hasRest = true;
        Flow flow;
        void read() {
            flow = failure(reading, live.guard);
        }
        const isEmpty = Reading.hasCode && live.firstProtected == end;
        if (isEmpty) {
            dropLast(reading, index);
            reading.readUnreachable(&read);
        } else
            writeInCatch(reading, index, end, {
                read;
                return flow.possible.falls;
            });
        if (!hasRest)
            return;
        // At the end of its statement, the guard throws the exception of the
        // scope again. dmd counts that one as one of the scope.
        if (!flow.assumed.falls)
            assumed.throws = false;
        flow.possible.falls = flow.assumed.falls = false;
        add(flow);
    }
}


// Reads the statement of the guard `guard`, one that runs at each end of its
// scope: D permits no jump out of it.
private Flow cleanup(Reading)(ref Reading reading, in uint guard) {
    import snakebite.frontends.syntax.restored: setUntilEnd;

    const outerIsInCleanup =
        reading.unwinding.isInCleanup.setUntilEnd(true);
    // `auto`: it goes back into the reading.
    auto outer = reading.loop;
    reading.loop = Nullable!Loop.init;
    const flow = guarded(reading, guard);
    reading.loop = outer;
    return flow;
}


// Reads the statement of the guard `guard`, one for a failure.
private Flow failure(Reading)(ref Reading reading, in uint guard) {
    import snakebite.frontends.syntax.restored: setUntilEnd;

    const outerIsInFailure =
        reading.unwinding.isInFailure.setUntilEnd(true);
    return guarded(reading, guard);
}


private Flow guarded(Reading)(ref Reading reading, in uint guard) {
    import snakebite.frontends.rules.unwinding: withNamesOf;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    // `auto`: the names in it change places with those of now.
    auto open = reading.unwinding.guards[guard];
    const outerSource = reading.source.setUntilEnd(open.source);
    const before = reading.fieldsSet;
    const flow = withNamesOf(
        reading,
        open,
        () => statement(reading, open.statement),
    );
    // dmd reads the statement of a scope guard where the guard is, and that of
    // a `finally` here.
    const isFirstValue = open.isRead && reading.isOfConstructor
        && reading.fieldsSet != before;
    if (isFirstValue)
        reading.notImplemented(
            open.statement,
            "a scope guard that gives a field its first value",
        );
    return flow;
}


private enum Exits falling = { falls: true };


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
    import snakebite.frontends.rules.mixins: isSecondDeclaration;
    import snakebite.frontends.rules.withs: withStatement;
    import std.conv: text;

    if (reading.isInvalid)
        return Flow.init;
    const start = reading.mark;
    const kind = reading.node(node).kind;
    final switch (kind) with (Node.Kind) {
        case compound: {
            const first = reading.numLives;
            // `auto`: the end of the variables can throw.
            auto flow = compoundStatement(reading, node);
            flow.endScope(reading, first);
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
            return foreachStatement(reading, node);
        case alias_, enumConstant, enumType, importedName, fullImport, message,
                template_, aggregate, staticAssert, aliasAssign:
            // The block of a mixin of a template has an order in a function
            // too.
            if (reading.elaboration.isInnermost(reading.source.instance))
                reading.elaboration.reach(node);
            if (!declareOne(*reading.elaboration, reading.source, node))
                reading.invalid;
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
            beginExpression(reading);
            if (discarded(reading, reading.firstChild(node)).use == Use.useless)
                reading.invalid;
            endExpression(reading, reading.firstTemporary, node);
            return flowSince(reading, start);
        case with_:
            return withStatement(reading, node);
        case scopeGuard:
            return guardStatement(reading, node);
        case tryFinally:
            return tryStatement(reading, node);
        case if_:
            return ifStatement(reading, node);
        case while_:
            return whileStatement(reading, node);
        case do_:
            return doStatement(reading, node);
        case for_:
            return forStatement(reading, node);
        case return_:
            if (!canReturn(reading)) {
                reading.invalid;
                return Flow.init;
            }
            returnStatement(reading, node);
            reading.fieldsSet.addReturn;
            enum leaving = Exits(returns: true);
            // `auto`: what the statement returns can throw.
            auto flow = Flow.of(leaving);
            if (reading.hasThrowSince(start))
                flow.addThrow;
            return flow;
        case break_, continue_: {
            if (reading.loop.isNull)
                reading.invalid;
            else
                leaveLoop(
                    reading,
                    kind == break_ ? Exit.break_ : Exit.continue_,
                );
            const exits = Exits(
                breaks: kind == break_,
                continues: kind == continue_,
            );
            // `auto`: the end of the variables can throw.
            auto flow = Flow.of(exits);
            if (reading.hasThrowSince(start))
                flow.addThrow;
            return flow;
        }
        case basicType, name, parameter, integer, boolean, absent, comma,
                assign, conditional, andAnd, orOr, binary, unary, not,
                prefixStep, postfixStep, cast_, call, slot, plainName, null_,
                otherLiteral, string_, dollar, obsoleteType, typeKeyword,
                templateRecord, functionLiteral, foreachForm, addressOf,
                dereference, moduleScope, dot, instance, index, slice,
                arrayLiteral, qualified, pointer, typeof_, vector, is_, traits,
                namedArgument, enumMember, field, templateParameter, lateName,
                mixedPart:
            internalFailure(text(kind, notStatement));
    }
}


// Whether D permits a `return` here. dmd prints a message for one in a guard for
// a failure, and goes on.
private bool canReturn(Reading)(ref Reading reading) {
    if (!reading.hasUnwinding)
        return true;
    return !reading.unwinding.isInCleanup;
}


private Flow guardStatement(Reading)(ref Reading reading, in NodeIndex node) {
    // The statement runs when the scope ends, but its names mean what they mean
    // here.
    // `auto`: the kind decides more of it.
    auto guard = OpenGuard(
        reading.source,
        reading.firstChild(node),
        isRead: true,
        hasRest: true,
    );
    Live.Kind kind;
    final switch (reading.node(node).guard) with (ScopeGuard) {
        case exit:
            kind = Live.Kind.finally_;
            break;
        case success:
            kind = Live.Kind.success;
            break;
        case failure:
            kind = Live.Kind.failure;
            guard.hasRest = false;
            break;
    }
    const needsCatch = kind != Live.Kind.finally_;
    // D makes a `catch` for it, and a `finally` cannot have one.
    if (needsCatch && reading.unwinding.isInCleanup) {
        reading.invalid;
        return Flow.init;
    }
    if (kind == Live.Kind.success)
        reading.unwinding.hasCatch = true;
    checkNoOuterNames(reading, guard.statement);
    addGuard(reading, guard, kind);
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
        case variable, uninitialized, alias_, enumConstant, enumType,
                importedName, fullImport, template_, aggregate, templateMixin:
            return true;
        case staticIf: {
            const parts = source.parts!StaticIfParts(node);
            return isDeclaredIn(source, parts.body_)
                || isDeclaredIn(source, parts.else_);
        }
        case staticForeach:
            return isDeclaredIn(source, source.parts!ForeachParts(node).body_);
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


private void addGuard(Reading)(
    ref Reading reading,
    OpenGuard guard,
    in Live.Kind kind,
) {
    if (kind != Live.Kind.failure)
        guard.selector = reading.temporary(BasicType.ulong_);
    reading.unwinding.guards ~= guard;
    const Live live = {
        kind: kind,
        guard: cast(uint) reading.unwinding.guards.length - 1,
        firstProtected: reading.numInstructions,
    };
    reading.addLive(live);
}


private Flow tryStatement(Reading)(ref Reading reading, in NodeIndex node) {
    const parts = reading.parts!TryFinallyParts(node);
    if (reading.node(parts.finally_).kind == Node.Kind.missing)
        reading.elaboration.stopAt(reading.source, parts.finally_);
    const first = reading.numLives;
    // `auto`: a guard can get names.
    auto guard = OpenGuard(
        reading.source,
        parts.finally_,
        isRead: false,
        hasRest: true,
    );
    checkNoOuterNames(reading, guard.statement);
    addGuard(reading, guard, Live.Kind.finally_);
    // `auto`: the `finally` changes it.
    auto flow = statement(reading, parts.body_);
    flow.endScope(reading, first);
    return flow;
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
    // `auto`: the statements change it.
    auto result = Flow.of(falling);
    // `auto`: the loop takes the children from it.
    auto children = reading.children(node);
    for (; !children.empty && result.possible.falls; children.popFront) {
        noteRest(reading, children.front);
        result.follow(statement(reading, children.front));
    }
    if (!children.empty)
        reading.readUnreachable({
            const first = reading.numLives;
            // `auto`: the statements change it.
            auto rest = Flow.of(falling);
            foreach (child; children) {
                noteRest(reading, child);
                rest.follow(statement(reading, child));
            }
            // D checks the statements of the guards in it too.
            rest.endScope(reading, first);
            // dmd can find that control gets here where it never does: see
            // `endSuccess`.
            result.assumed.follow(rest.assumed);
        });
    return result;
}


// The statement at `node` comes: a guard for a failure before it in the scope
// has something to guard, unless the statement is an empty block.
private void noteRest(Reading)(ref Reading reading, in NodeIndex node) {
    if (reading.hasUnwinding && !isEmptyBlock(reading.source, node))
        reading.unwinding.noteRest;
}


private bool isEmptyBlock(in Scope source, in NodeIndex node)
    @safe @nogc nothrow pure
{
    import std.algorithm.searching: all;

    return source.node(node).kind == Node.Kind.compound
        && source.children(node).all!(child => isEmptyBlock(source, child));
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


// The statements of a loop that the compiler runs, for each element.
private Flow foreachStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.loops: eachElement, firstSlotOfBody;
    import snakebite.frontends.syntax.numbers: MemberSlot;

    const source = reading.source;
    const parts = reading.parts!ForeachParts(node);
    const form = reading.node(parts.form);
    const isStatic = form.foreachUse.isStatic;
    const firstSlot = firstSlotOfBody(reading.node(node), form.foreachUse);
    // `auto`: it goes back into the reading.
    auto outer = reading.loop;
    CodeWriter.PendingJumps breaks;
    // `auto`: the elements change it.
    auto result = Flow.of(falling);
    size_t numDone;
    // Whether the body for one of them always leaves the function.
    bool isAnyLast;
    bool readElement() {
        if (numDone == 1)
            checkNames(reading, node, isStatic);
        if (numDone++ != 0)
            foreach (value; firstSlot .. form.slotsEnd) {
                const slot = MemberSlot(value);
                // The code after a `static foreach` can use the names of each
                // of its mixins.
                const isKept = isStatic
                    && reading.elaboration.meaningIn(source, slot).isContainer
                    && isMixinOf(source, parts.body_, slot);
                if (!isKept)
                    reading.elaboration.bind(source, slot, Meaning.unset);
            }
        // A `break` in a `static foreach` needs a label.
        reading.loop = isStatic
            ? Nullable!Loop.init
            : Nullable!Loop(Loop(breaks, firstLive: reading.numLives));
        // The code after a `static foreach` is in the scope of its body.
        const firstLive = reading.numLives;
        Flow read() {
            return isStatic
                ? inSameScope(reading, parts.body_)
                : statement(reading, parts.body_);
        }
        Flow flow;
        if (result.possible.falls)
            flow = read;
        else
            reading.readUnreachable({
                const first = reading.numLives;
                flow = read;
                flow.endScope(reading, first);
            });
        if (!isStatic && !reading.isInvalid) {
            const exits = flow.assumed;
            isAnyLast = isAnyLast
                || !(exits.falls || exits.breaks || exits.continues);
            // `auto`: its jumps get their targets.
            auto jumps = reading.loop.get;
            reading.resolveHere(jumps.continues);
            breaks = jumps.breaks;
            flow.endIteration;
        }
        result.follow(flow);
        if (isStatic && reading.numLives != firstLive)
            keepNames(reading, node, firstLive);
        return !reading.isInvalid;
    }
    const isValid = eachElement(
        *reading.elaboration,
        source,
        node,
        &readElement,
    );
    reading.loop = outer;
    if (!isValid)
        reading.invalid;
    if (reading.isInvalid)
        return Flow.init;
    reading.resolveHere(breaks);
    if (!isStatic)
        result.endLoop(isAnyLast);
    return result;
}


// The guards from the number `firstLive` on, which are in the body of the
// `static foreach` at `node`, keep the meaning of the names for this element.
private void keepNames(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in uint firstLive,
) {
    import snakebite.frontends.rules.unwinding: ElementNames;

    const parts = reading.parts!ForeachParts(node);
    foreach (i; firstLive .. reading.numLives) {
        const live = reading.live(i);
        if (!live.isGuard)
            continue;
        reading.unwinding.guards[live.guard].names ~= ElementNames.of(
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
    in imported!"snakebite.frontends.syntax.numbers".MemberSlot slot,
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
                source.parts!ForeachParts(child).body_,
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


// Checks that the body of the loop at `node` can declare its names again for
// another element. The statements after a `static foreach` can use them, so D
// permits only one element to declare such a name.
private void checkNames(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in bool isStatic,
) {
    const body_ = reading.parts!ForeachParts(node).body_;
    if (isStatic)
        checkVisibleNames(reading, body_);
    // The rules can ask for a part of such a declaration later, when the
    // names in it mean something else.
    foreach (item; reading.source.tree(body_))
        if (item.kind == Node.Kind.template_
                || item.kind == Node.Kind.aggregate
                || item.kind == Node.Kind.enumType)
            reading.notImplemented(
                node,
                "a loop at compile time that declares a type or a template",
            );
}


// Marks the code as not valid when the statements in `body_`, for the element
// of a `static foreach` that was read last, declared a name that the code after
// the loop can use: the next element declares it too.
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
        case variable, uninitialized, alias_, enumConstant, aggregate,
                enumType:
            return Visible.name;
        case staticIf: {
            const parts = source.parts!StaticIfParts(node);
            const isAny = isAnyVisible(parts.body_)
                || (!source.isAbsent(parts.else_) && isAnyVisible(parts.else_));
            return isAny ? Visible.ofSomeElements : Visible.no;
        }
        case staticForeach: {
            const body_ = source.parts!ForeachParts(node).body_;
            return isAnyVisible(body_) ? Visible.ofSomeElements : Visible.no;
        }
        case template_:
            return Visible.template_;
        // The next element checks the names that its text declares.
        case expansion, templateMixin, compound, expression, if_, while_,
                do_, for_, return_, break_, continue_, assert_, staticAssert,
                importedName, fullImport, message, with_, missing, scopeGuard,
                tryFinally:
            return Visible.no;
        case basicType, name, parameter, integer, boolean, absent, comma,
                assign, conditional, andAnd, orOr, binary, unary, not,
                prefixStep, postfixStep, cast_, call, slot, plainName, null_,
                otherLiteral, string_, dollar, obsoleteType, typeKeyword,
                templateRecord, functionLiteral, foreachForm, addressOf,
                dereference, moduleScope, dot, instance, index, slice,
                arrayLiteral, qualified, pointer, typeof_, vector, is_, traits,
                enumMember, field, templateParameter, aliasAssign,
                namedArgument, lateName, mixedPart:
            internalFailure(text(source.node(node).kind, notStatement));
    }
}


private Flow declareVariable(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.aggregates: checkInitial, hasDefault;
    import snakebite.frontends.rules.arrays:
        ArrayTarget, IsInitial, storeArray, valueFor;
    import snakebite.frontends.rules.contexts: giveContexts;
    import snakebite.frontends.rules.expressions: anyOperand;
    import snakebite.frontends.rules.functions: checkType, hasInoutParameter;
    import snakebite.frontends.rules.layouts: hasPointers, innermost;

    const start = reading.mark;
    const startOfCode = reading.position;
    const parts = reading.parts!VariableParts(node);
    // D takes the type of the value when the text has no type.
    const qualifiers = qualifiersOfInferred(reading, parts.type);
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
        value = value.isUsable ? value.reinterpreted(type) : value;
    } else if (isBraced)
        value = bracedValue(reading, parts.initializer, type);
    else if (!isInitial)
        value = valueFor(reading, parts.initializer, type, IsInitial.yes);
    reading.wanted = Wanted.init;
    if (reading.isInvalid)
        return Flow.init;
    checkType(*reading.elaboration, reading.source, node, type);
    if (reading.elaboration.hasInout(type)) {
        if (reading.function_.isNone)
            reading.notImplemented(node, "an `inout` variable");
        if (!hasInoutParameter(*reading.elaboration, reading.function_)) {
            reading.invalid;
            return Flow.init;
        }
    }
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
    const isRenewed = !reading.loop.isNull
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
    begin(reading, variable, isResult ? Live.Kind.result : Live.Kind.value);
    if (isRenewed)
        reading.guardRenewed(startOfCode, place, reading.factsOf(type).size);
    // `auto`: it can get a value.
    auto declared = Local(type, place, /*isRef*/ false);
    declared.declaration = CodeWriter.Part(startOfCode, reading.position);
    enum fixed = Qualifiers.const_ | Qualifiers.immutable_;
    if (value.isInteger && (type.qualifiers & fixed)
            && item.kind != Node.Kind.uninitialized) {
        declared.range = value.range;
        if (value.isConstant)
            declared.constant = value.constant;
        else {
            declared.initializer = parts.initializer;
            declared.instance = reading.source.instance;
        }
    }
    reading.elaboration.addLocal(reading.source, item.memberSlot, declared);
    return flowSince(reading, start);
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
    foreach (index; demandFields(*reading.elaboration, type).indices) {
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
private Nullable!Qualifiers qualifiersOfInferred(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import std.typecons: nullable;

    const item = reading.node(node);
    if (item.kind == Node.Kind.absent)
        return Qualifiers.none.nullable;
    if (item.kind != Node.Kind.qualified)
        return Nullable!Qualifiers.init;
    const inner = qualifiersOfInferred(reading, reading.firstChild(node));
    if (inner.isNull)
        return inner;
    if (inner.get != Qualifiers.none)
        reading.notImplemented(node, "a variable with two qualifiers");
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


// The value of a variable of `type` that the text gives none.
private Value initialOf(Reading)(ref Reading reading, in Type type) {
    import snakebite.frontends.rules.properties: initialBits;

    // `auto`: it gets the qualifiers.
    auto value = type.isBasic
        ? Value.ofConstant(type.initialBits, type.basic)
        : Value.ofInitial(type);
    value.type = type;
    return value;
}


private Flow assertStatement(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.conditions: conditionAt;
    import snakebite.frontends.rules.value: Assignment;

    const parts = reading.parts!AssertParts(node);
    const start = reading.mark;
    beginExpression(reading);
    const value = conditionAt(reading, parts.condition);
    if (reading.isInvalid)
        return Flow.init;
    if (value.assignment != Assignment.none)
        reading.notImplemented(node, "an `assert` of an assignment");
    const message = reading.isAbsent(parts.message)
        ? "Assertion failure"
        : messageAt(reading, parts.message);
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
    // One that always fails ends the program.
    enum leaving = Exits(halts: true);
    if (value.truth != Truth.alwaysFalse)
        return flowSince(reading, start);
    reading.fieldsSet.addHalt;
    return Flow.of(leaving);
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

    scope branches = reading.startBranches;
    const parts = reading.parts!IfParts(node);
    const hasElse = !reading.isAbsent(parts.else_);

    const start = reading.mark;
    CodeWriter.PendingJumps toElse;
    beginExpression(reading);
    const truth = branchOn(
        reading,
        parts.condition,
        /*jumpWhen*/ false,
        toElse,
    ).truth;
    endCondition(reading, parts.condition);
    const canThrow = reading.hasThrowSince(start);

    const beforeBranches = reading.fieldsSet;
    Flow result;
    if (truth == Truth.alwaysFalse)
        reading.readUnreachable({ statement(reading, parts.body_); });
    else
        result = statement(reading, parts.body_);

    CodeWriter.PendingJumps toEnd;
    if (hasElse && result.possible.falls && truth == Truth.unknown)
        reading.addPending(toEnd, reading.jump);
    reading.resolveHere(toElse);
    const setInBody = reading.fieldsSet;
    reading.fieldsSet = beforeBranches;
    if (truth != Truth.alwaysTrue)
        result.add(
            hasElse ? statement(reading, parts.else_) : Flow.of(falling),
        );
    else if (hasElse)
        reading.readUnreachable({ statement(reading, parts.else_); });
    joinPaths(reading, setInBody);
    reading.resolveHere(toEnd);
    if (canThrow)
        result.addThrow;
    return result;
}


// Ends the full expression at `node`, a condition whose branches are written.
// The branches come after the end of its values, so only values that a call took
// can be left.
private void endCondition(Reading)(ref Reading reading, in NodeIndex node) {
    endExpression(reading, reading.firstTemporary, node);
}


// Reads the statement at `node`, the body of `loop`, which gets the jumps out
// of it.
private Flow loopBody(Reading)(
    ref Reading reading,
    in NodeIndex node,
    ref Loop loop,
) {
    // `auto`: it goes back into the reading.
    auto outer = reading.loop;
    scope inLoop = reading.startLoop;
    loop.firstLive = reading.numLives;
    reading.loop = loop;
    const flow = statement(reading, node);
    loop = reading.loop.get;
    reading.loop = outer;
    return flow;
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
    scope branches = reading.startBranches;
    const parts = reading.parts!ForParts(node);
    const firstLive = reading.numLives;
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
    const increment = reading.isAbsent(parts.increment)
        ? NodeIndex.init
        : parts.increment;
    result.follow(
        loopWithTest(reading, parts.condition, increment, parts.body_),
    );
    result.endScope(reading, firstLive);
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

    scope inLoop = reading.startLoop;
    Loop loop;
    const start = reading.numInstructions;
    const beforeCondition = reading.mark;
    beginExpression(reading);
    const truth = reading.isAbsent(condition)
        ? Truth.alwaysTrue
        : branchOn(
            reading,
            condition,
            /*jumpWhen*/ false,
            loop.breaks,
            ConditionOf.loop,
        ).truth;
    endCondition(reading, condition);
    // `auto`: the parts of the loop add to it.
    auto result = flowSince(reading, beforeCondition);

    Flow flow;
    // Reads the increment; dmd counts what it throws also when no path
    // reaches it.
    void readIncrement() {
        const beforeIncrement = reading.mark;
        beginExpression(reading);
        discarded(reading, increment);
        stopAtTemplate(reading, increment);
        endExpression(reading, reading.firstTemporary, increment);
        if (reading.hasThrowSince(beforeIncrement))
            flow.addThrow;
    }
    void iterate() {
        flow = loopBody(reading, body_, loop);
        const isRepeated = flow.possible.falls || flow.possible.continues;
        reading.resolveHere(loop.continues);
        // D permits an increment that does nothing.
        if (!increment.isNone && isRepeated)
            readIncrement;
        else if (!increment.isNone)
            reading.readUnreachable(&readIncrement);
        if (isRepeated)
            reading.jump(start);
    }
    if (truth == Truth.alwaysFalse)
        reading.readUnreachable(&iterate);
    else
        iterate;
    reading.resolveHere(loop.breaks);
    if (truth == Truth.alwaysFalse)
        return result;
    const loopFlow = Flow(
        flow.possible.ofLoop(truth),
        flow.assumed.ofLoop(truth),
    );
    result.follow(loopFlow);
    return result;
}


private Flow doStatement(Reading)(ref Reading reading, in NodeIndex node) {
    scope branches = reading.startBranches;
    const parts = reading.parts!DoParts(node);

    Loop loop;
    const start = reading.numInstructions;
    // Whether the body can throw decides if the program is valid: see
    // `exitsOfDo`.
    const outerNeeds = reading.needsAttributes;
    reading.needsAttributes = true;
    const flow = loopBody(reading, parts.body_, loop);
    reading.needsAttributes = outerNeeds;
    reading.resolveHere(loop.continues);

    CodeWriter.PendingJumps again;
    Truth truth;
    bool canThrow;
    void readCondition() {
        const beforeCondition = reading.mark;
        beginExpression(reading);
        truth = branchOn(
            reading,
            parts.condition,
            /*jumpWhen*/ true,
            again,
            ConditionOf.loop,
        ).truth;
        endCondition(reading, parts.condition);
        canThrow = reading.hasThrowSince(beforeCondition);
    }
    const isTested = flow.possible.falls || flow.possible.continues;
    if (isTested)
        readCondition;
    else {
        reading.readUnreachable(&readCondition);
        again = CodeWriter.PendingJumps.init;
    }
    if (isTested && truth == Truth.alwaysTrue)
        reading.jump(start);
    reading.resolve(again, start);
    reading.resolveHere(loop.breaks);
    const possible = Exits(
        falls: flow.possible.breaks || (isTested && truth != Truth.alwaysTrue),
        returns: flow.possible.returns,
        halts: flow.possible.halts,
        throws: flow.possible.throws || (isTested && canThrow),
    );
    return Flow(possible, exitsOfDo(flow.assumed, truth, canThrow));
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
    );
}
