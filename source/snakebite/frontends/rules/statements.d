module snakebite.frontends.rules.statements;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.conditions: branchOn;
import snakebite.frontends.rules.discards: discarded, Use;
import snakebite.frontends.rules.expressions: converted;
import snakebite.frontends.rules.reading: Local, Loop, Reading;
import snakebite.frontends.rules.types: factsOf;
import snakebite.frontends.rules.value: Truth, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, DoParts, ForParts, IfParts, Node, VariableParts, WhileParts;


// Where control can go after a statement. A `return` adds nothing: control
// does not come back.
package struct Flow {
    package bool falls;
    package bool breaks;
    package bool continues;

    private void add(in Flow other) @safe @nogc nothrow pure {
        falls = falls || other.falls;
        breaks = breaks || other.breaks;
        continues = continues || other.continues;
    }
}


private enum Flow fallsThrough = { falls: true };


// Reads the statement at `node` and writes its code.
package Flow statement(Lookup)(ref Reading!Lookup reading, in NodeIndex node) {
    import snakebite.failure.report: internalFailure;

    if (reading.isInvalid)
        return Flow.init;
    const kind = reading.node(node).kind;
    final switch (kind) with (Node.Kind) {
        case compound:
            return compoundStatement(reading, node);
        case variable:
            declareVariable(reading, node);
            return fallsThrough;
        case uninitialized: {
            const type = reading.node(reading.firstChild(node)).type;
            if (type == BasicType.void_)
                reading.invalid;
            else
                addVariable(reading, type);
            return fallsThrough;
        }
        case Node.Kind.expression:
            if (discarded(reading, reading.firstChild(node)).use
                    == Use.useless)
                reading.invalid;
            return fallsThrough;
        case if_:
            return ifStatement(reading, node);
        case while_:
            return whileStatement(reading, node);
        case do_:
            return doStatement(reading, node);
        case for_:
            return forStatement(reading, node);
        case return_:
            returnStatement(reading, node);
            return Flow.init;
        case break_, continue_: {
            if (reading.loop.isNull)
                reading.invalid;
            else if (kind == break_)
                reading.addPending(reading.loop.get.breaks, reading.jump);
            else
                reading.addPending(reading.loop.get.continues, reading.jump);
            const Flow flow = {
                breaks: kind == break_,
                continues: kind == continue_,
            };
            return flow;
        }
        case basicType, name, parameter, block, integer, boolean, local,
                absent, function_, comma, assign, conditional, andAnd, orOr,
                binary, unary, not, prefixStep, postfixStep, cast_, call,
                slot, plainName, null_, text, dollar, obsoleteType,
                typeKeyword, templateRecord, importedName, functionLiteral,
                foreachForm, missing, addressOf, dereference, moduleScope,
                dot, instance, index, slice, arrayLiteral, qualified,
                pointer, typeof_, vector, is_, traits, alias_, enumConstant,
                enumType, enumMember, aggregate, field, template_,
                templateParameter, aliasAssign, staticIf, staticForeach,
                staticAssert:
            internalFailure("this node is not a statement");
    }
}


private Flow compoundStatement(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    // `auto`: the statements change it.
    auto result = fallsThrough;
    // `auto`: the loop takes the children from it.
    auto children = reading.children(node);
    for (; !children.empty && result.falls; children.popFront) {
        result.falls = false;
        result.add(statement(reading, children.front));
    }
    if (!children.empty)
        reading.readUnreachable({
            foreach (child; children)
                statement(reading, child);
        });
    return result;
}


// Storage for the next variable of the function; returns its offset.
private size_t addVariable(Lookup)(
    ref Reading!Lookup reading,
    in BasicType type,
) {
    const offset = reading.reserveVariable(type.factsOf);
    reading.locals.put(Local(type, offset));
    return offset;
}


private void declareVariable(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    const parts = reading.parts!VariableParts(node);
    const type = reading.node(parts.type).type;
    if (type == BasicType.void_) {
        reading.invalid;
        return;
    }
    const value = reading.isAbsent(parts.initializer)
        ? Value.ofConstant(/*constant*/ 0, type)
        : converted(reading, parts.initializer, type);
    if (!reading.isInvalid)
        reading.store(value, addVariable(reading, type));
}


private Flow ifStatement(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    const parts = reading.parts!IfParts(node);
    const hasElse = !reading.isAbsent(parts.else_);

    CodeWriter.PendingJumps toElse;
    const truth = branchOn(
        reading,
        parts.condition,
        /*jumpWhen*/ false,
        toElse,
    ).truth;

    Flow result;
    if (truth == Truth.alwaysFalse)
        reading.readUnreachable({ statement(reading, parts.body_); });
    else
        result = statement(reading, parts.body_);

    CodeWriter.PendingJumps toEnd;
    if (hasElse && result.falls && truth == Truth.unknown)
        reading.addPending(toEnd, reading.jump);
    reading.resolveHere(toElse);
    if (truth != Truth.alwaysTrue)
        result.add(hasElse ? statement(reading, parts.else_) : fallsThrough);
    else if (hasElse)
        reading.readUnreachable({ statement(reading, parts.else_); });
    reading.resolveHere(toEnd);
    return result;
}


// Reads the statement at `node`, the body of `loop`, which gets the jumps out
// of it.
private Flow loopBody(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
    ref Loop loop,
) {
    // `auto`: it goes back into the reading.
    auto outer = reading.loop;
    reading.loop = loop;
    const flow = statement(reading, node);
    loop = reading.loop.get;
    reading.loop = outer;
    return flow;
}


private Flow whileStatement(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    const parts = reading.parts!WhileParts(node);
    return loopWithTest(
        reading,
        parts.condition,
        /*increment*/ NodeIndex.init,
        parts.body_,
    );
}


private Flow forStatement(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    const parts = reading.parts!ForParts(node);
    if (!reading.isAbsent(parts.initializer)) {
        const flow = statement(reading, parts.initializer);
        if (!reading.isInvalid && !flow.falls)
            reading.notImplemented(
                parts.initializer,
                "a `for` whose first statement does not end",
            );
    }
    const increment = reading.isAbsent(parts.increment)
        ? NodeIndex.init
        : parts.increment;
    return loopWithTest(reading, parts.condition, increment, parts.body_);
}


// A loop that tests its condition before each iteration. The condition can be
// absent. `increment` is the expression that runs after each iteration, or
// none.
private Flow loopWithTest(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex condition,
    in NodeIndex increment,
    in NodeIndex body_,
) {
    Loop loop;
    const start = reading.numInstructions;
    const truth = reading.isAbsent(condition)
        ? Truth.alwaysTrue
        : branchOn(
            reading,
            condition,
            /*jumpWhen*/ false,
            loop.breaks,
        ).truth;

    bool breaks;
    void iterate() {
        const flow = loopBody(reading, body_, loop);
        const isRepeated = flow.falls || flow.continues;
        breaks = flow.breaks;
        reading.resolveHere(loop.continues);
        // D permits an increment that does nothing.
        if (!increment.isNone && isRepeated)
            discarded(reading, increment);
        else if (!increment.isNone)
            reading.readUnreachable({ discarded(reading, increment); });
        if (isRepeated)
            reading.jump(start);
    }
    if (truth == Truth.alwaysFalse)
        reading.readUnreachable(&iterate);
    else
        iterate;
    reading.resolveHere(loop.breaks);
    const Flow result = { falls: truth != Truth.alwaysTrue || breaks };
    return result;
}


private Flow doStatement(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    const parts = reading.parts!DoParts(node);

    Loop loop;
    const start = reading.numInstructions;
    const flow = loopBody(reading, parts.body_, loop);
    reading.resolveHere(loop.continues);

    if (!flow.falls && !flow.continues) {
        reading.readUnreachable({
            CodeWriter.PendingJumps unused;
            branchOn(reading, parts.condition, /*jumpWhen*/ true, unused);
        });
        reading.resolveHere(loop.breaks);
        const Flow left = { falls: flow.breaks };
        return left;
    }
    CodeWriter.PendingJumps again;
    const truth = branchOn(
        reading,
        parts.condition,
        /*jumpWhen*/ true,
        again,
    ).truth;
    if (truth == Truth.alwaysTrue)
        reading.jump(start);
    reading.resolve(again, start);
    reading.resolveHere(loop.breaks);
    const Flow result = { falls: truth != Truth.alwaysTrue || flow.breaks };
    return result;
}


private void returnStatement(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    const operand = reading.firstChild(node);
    const isAbsent = reading.isAbsent(operand);
    if (reading.returnType == BasicType.void_) {
        // A function that returns nothing can return a call that gives
        // nothing.
        if (!isAbsent
                && discarded(reading, operand).value.type
                    != BasicType.void_)
            reading.invalid;
        reading.returnVoid;
        return;
    }
    if (isAbsent) {
        reading.invalid;
        return;
    }
    const value = converted(reading, operand, reading.returnType);
    if (reading.isInvalid)
        return;
    const width = reading.returnType.factsOf.size;
    reading.returnValue(reading.placeOf(value), width);
}
