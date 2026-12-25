module snakebite.frontends.rules.statements;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.conditions: branchOn, ConditionOf;
import snakebite.frontends.rules.discards: discarded, Use;
import snakebite.frontends.rules.expressions: converted;
import snakebite.frontends.rules.reading: Local, Loop, Reading;
import snakebite.frontends.rules.types: factsOf;
import snakebite.frontends.rules.value: Truth, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, DoParts, ForParts, IfParts, Node, VariableParts, WhileParts;


// The ways that control can take out of a statement.
package struct Exits {
    // To the statement after it.
    package bool falls;
    package bool breaks;
    package bool continues;
    // Out of the function, with a `return` or an exception.
    package bool leaves;

    private void add(in Exits other) @safe @nogc nothrow pure {
        falls = falls || other.falls;
        breaks = breaks || other.breaks;
        continues = continues || other.continues;
        leaves = leaves || other.leaves;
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
            leaves: leaves,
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

    private void follow(in Flow next) @safe @nogc nothrow pure {
        possible.follow(next.possible);
        assumed.follow(next.assumed);
    }

    // An expression of the statement can throw.
    private void addThrow() @safe @nogc nothrow pure {
        possible.leaves = true;
        assumed.leaves = true;
    }
}


private enum Exits falling = { falls: true };


// The flow of a statement that has only the expressions whose code came since
// `start`.
private Flow flowSince(Lookup, Writer)(
    ref const Reading!(Lookup, Writer) reading,
    in Reading!(Lookup, Writer).Mark start,
) {
    // `auto`: it gets the exceptions.
    auto flow = Flow.of(falling);
    if (reading.canThrowSince(start))
        flow.addThrow;
    return flow;
}


// Reads the statement at `node` and writes its code.
package Flow statement(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    import snakebite.failure.report: internalFailure;
    import std.conv: text;

    if (reading.isInvalid)
        return Flow.init;
    const start = reading.mark;
    const kind = reading.node(node).kind;
    final switch (kind) with (Node.Kind) {
        case compound:
            return compoundStatement(reading, node);
        case variable:
            declareVariable(reading, node);
            return flowSince(reading, start);
        case uninitialized: {
            const type = reading.node(reading.firstChild(node)).type;
            if (type == BasicType.void_)
                reading.invalid;
            else
                addVariable(reading, type);
            return Flow.of(falling);
        }
        case Node.Kind.expression:
            if (discarded(reading, reading.firstChild(node)).use == Use.useless)
                reading.invalid;
            return flowSince(reading, start);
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
            enum leaving = Exits(leaves: true);
            return Flow.of(leaving);
        case break_, continue_: {
            if (reading.loop.isNull)
                reading.invalid;
            else if (kind == break_)
                reading.addPending(reading.loop.get.breaks, reading.jump);
            else
                reading.addPending(reading.loop.get.continues, reading.jump);
            const exits = Exits(
                breaks: kind == break_,
                continues: kind == continue_,
            );
            return Flow.of(exits);
        }
        case basicType, name, parameter, block, integer, boolean, local,
                absent, function_, comma, assign, conditional, andAnd, orOr,
                binary, unary, not, prefixStep, postfixStep, cast_, call,
                slot, plainName, null_, otherLiteral, dollar, obsoleteType,
                typeKeyword, templateRecord, importedName, functionLiteral,
                foreachForm, missing, addressOf, dereference, moduleScope,
                dot, instance, index, slice, arrayLiteral, qualified,
                pointer, typeof_, vector, is_, traits, alias_, enumConstant,
                enumType, enumMember, aggregate, field, template_,
                templateParameter, aliasAssign, staticIf, staticForeach,
                staticAssert:
            internalFailure(text(kind, " is not a statement"));
    }
}


private Flow compoundStatement(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    // `auto`: the statements change it.
    auto result = Flow.of(falling);
    // `auto`: the loop takes the children from it.
    auto children = reading.children(node);
    for (; !children.empty && result.possible.falls; children.popFront)
        result.follow(statement(reading, children.front));
    if (!children.empty)
        reading.readUnreachable({
            foreach (child; children)
                statement(reading, child);
        });
    return result;
}


// Storage for the next variable of the function; returns its offset.
private size_t addVariable(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in BasicType type,
) {
    const offset = reading.reserveVariable(type.factsOf);
    reading.addLocal(Local(type, offset));
    return offset;
}


private void declareVariable(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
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


private Flow ifStatement(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    const parts = reading.parts!IfParts(node);
    const hasElse = !reading.isAbsent(parts.else_);

    const start = reading.mark;
    CodeWriter.PendingJumps toElse;
    const truth = branchOn(
        reading,
        parts.condition,
        /*jumpWhen*/ false,
        toElse,
    ).truth;
    const canThrow = reading.canThrowSince(start);

    Flow result;
    if (truth == Truth.alwaysFalse)
        reading.readUnreachable({ statement(reading, parts.body_); });
    else
        result = statement(reading, parts.body_);

    CodeWriter.PendingJumps toEnd;
    if (hasElse && result.possible.falls && truth == Truth.unknown)
        reading.addPending(toEnd, reading.jump);
    reading.resolveHere(toElse);
    if (truth != Truth.alwaysTrue)
        result.add(
            hasElse ? statement(reading, parts.else_) : Flow.of(falling),
        );
    else if (hasElse)
        reading.readUnreachable({ statement(reading, parts.else_); });
    reading.resolveHere(toEnd);
    if (canThrow)
        result.addThrow;
    return result;
}


// Reads the statement at `node`, the body of `loop`, which gets the jumps out
// of it.
private Flow loopBody(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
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


private Flow whileStatement(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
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


private Flow forStatement(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    const parts = reading.parts!ForParts(node);
    // `auto`: the loop comes after it.
    auto result = Flow.of(falling);
    if (!reading.isAbsent(parts.initializer)) {
        result = statement(reading, parts.initializer);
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
    return result;
}


// A loop that tests its condition before each iteration. The condition can be
// absent. `increment` is the expression that runs after each iteration, or
// none.
private Flow loopWithTest(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex condition,
    in NodeIndex increment,
    in NodeIndex body_,
) {
    Loop loop;
    const start = reading.numInstructions;
    const beforeCondition = reading.mark;
    const truth = reading.isAbsent(condition)
        ? Truth.alwaysTrue
        : branchOn(
            reading,
            condition,
            /*jumpWhen*/ false,
            loop.breaks,
            ConditionOf.loop,
        ).truth;
    // `auto`: the parts of the loop add to it.
    auto result = flowSince(reading, beforeCondition);

    Flow flow;
    // Reads the increment; dmd counts what it throws also when no path
    // reaches it.
    void readIncrement() {
        const beforeIncrement = reading.mark;
        discarded(reading, increment);
        if (reading.canThrowSince(beforeIncrement))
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


private Flow doStatement(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    const parts = reading.parts!DoParts(node);

    Loop loop;
    const start = reading.numInstructions;
    const flow = loopBody(reading, parts.body_, loop);
    reading.resolveHere(loop.continues);

    CodeWriter.PendingJumps again;
    Truth truth;
    bool canThrow;
    void readCondition() {
        const beforeCondition = reading.mark;
        truth = branchOn(
            reading,
            parts.condition,
            /*jumpWhen*/ true,
            again,
            ConditionOf.loop,
        ).truth;
        canThrow = reading.canThrowSince(beforeCondition);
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
        leaves: flow.possible.leaves || (isTested && canThrow),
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
        leaves: body_.leaves || (isTested && canThrow),
    );
}


private void returnStatement(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    const operand = reading.firstChild(node);
    const isAbsent = reading.isAbsent(operand);
    const returnType = reading.function_.returnType;
    if (returnType == BasicType.void_) {
        // A function that returns nothing can return an expression that gives
        // nothing. The value of a comma expression is used here, and D does
        // not permit that.
        const isComma = reading.node(operand).kind == Node.Kind.comma;
        if (!isAbsent && (isComma || !givesNothing(reading, operand)))
            reading.invalid;
        reading.returnVoid;
        return;
    }
    if (isAbsent) {
        reading.invalid;
        return;
    }
    const value = converted(reading, operand, returnType);
    if (reading.isInvalid)
        return;
    const width = returnType.factsOf.size;
    reading.returnValue(reading.placeOf(value), width);
}


// Reads the expression at `node`, and says whether it has no value.
private bool givesNothing(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    return discarded(reading, node).value.type == BasicType.void_;
}
