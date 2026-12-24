module snakebite.frontends.rules.statements;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.conditions: branchOn, Truth;
import snakebite.frontends.rules.discards: discarded, Use;
import snakebite.frontends.rules.expressions: converted;
import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.rules.types: factsOf;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.representation: BasicType, Node;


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
package Flow statement(Host)(ref Reading!Host reading, in uint node) {
    import snakebite.failure.report: internalFailure;

    const item = reading.node(node);
    switch (item.kind) with (Node.Kind) {
        case compound:
            return compoundStatement(reading, node);
        case variable:
            declareVariable(reading, node);
            return fallsThrough;
        case uninitialized:
            if (reading.node(node + 1).type == BasicType.void_)
                reading.invalid;
            else
                addVariable(reading, reading.node(node + 1).type);
            return fallsThrough;
        case Node.Kind.expression:
            if (discarded(reading, node + 1).use == Use.useless)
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
        case break_: {
            if (reading.loop is null)
                reading.invalid;
            else
                reading.code.addPending(
                    reading.loop.breaks, reading.code.jump);
            enum Flow flow = { breaks: true };
            return flow;
        }
        case continue_: {
            if (reading.loop is null)
                reading.invalid;
            else
                reading.code.addPending(
                    reading.loop.continues, reading.code.jump);
            enum Flow flow = { continues: true };
            return flow;
        }
        default:
            internalFailure("this node is not a statement");
    }
}


private Flow compoundStatement(Host)(ref Reading!Host reading, in uint node) {
    const end = reading.syntax.after(node);
    auto result = fallsThrough;
    uint child = node + 1;
    while (child != end && result.falls && !reading.isInvalid) {
        const flow = statement(reading, child);
        result.falls = false;
        result.add(flow);
        child = reading.syntax.after(child);
    }
    if (child != end && !reading.isInvalid)
        reading.readUnreachable({
            for (; child != end; child = reading.syntax.after(child))
                statement(reading, child);
        });
    return result;
}


// Storage for the next variable of the function; returns its offset.
private size_t addVariable(Host)(ref Reading!Host reading, in BasicType type) {
    const offset = reading.code.reserveVariable(type.factsOf);
    reading.locals.put(Reading!Host.Local(type, offset));
    return offset;
}


private void declareVariable(Host)(ref Reading!Host reading, in uint node) {
    const type = reading.node(node + 1).type;
    if (type == BasicType.void_) {
        reading.invalid;
        return;
    }
    const initializer = node + 2;
    const value = reading.node(initializer).kind == Node.Kind.absent
        ? Value.ofConstant(0, type)
        : converted(reading, initializer, type);
    if (!reading.isInvalid)
        reading.store(value, addVariable(reading, type));
}


private Flow ifStatement(Host)(ref Reading!Host reading, in uint node) {
    const condition = node + 1;
    const body_ = reading.syntax.after(condition);
    const else_ = reading.syntax.after(body_);
    const hasElse = reading.node(else_).kind != Node.Kind.absent;

    CodeWriter.PendingJumps toElse;
    const truth = branchOn(reading, condition, false, toElse);
    if (reading.isInvalid)
        return Flow.init;

    Flow result;
    if (truth == Truth.alwaysFalse)
        reading.readUnreachable({ statement(reading, body_); });
    else
        result = statement(reading, body_);
    if (reading.isInvalid)
        return Flow.init;

    CodeWriter.PendingJumps toEnd;
    if (hasElse && result.falls && truth == Truth.unknown)
        reading.code.addPending(toEnd, reading.code.jump);
    reading.code.resolve(toElse, reading.code.numInstructions);
    if (truth == Truth.alwaysTrue) {
        if (hasElse)
            reading.readUnreachable({ statement(reading, else_); });
    } else
        result.add(hasElse ? statement(reading, else_) : fallsThrough);
    reading.code.resolve(toEnd, reading.code.numInstructions);
    return result;
}


// Reads the body of a loop at `node`; `loop` gets the jumps out of it.
private Flow loopBody(Host)(
    ref Reading!Host reading, in uint node, ref Reading!Host.Loop loop,
) {
    auto outer = reading.loop;
    // `loop` is a variable of the caller, and `reading` forgets it here.
    reading.loop = (() @trusted => &loop)();
    scope(exit) reading.loop = outer;
    return statement(reading, node);
}


private Flow whileStatement(Host)(ref Reading!Host reading, in uint node) {
    const condition = node + 1;
    return loopWithTest(
        reading, condition, /*increment*/ Node.noName,
        reading.syntax.after(condition));
}


private Flow forStatement(Host)(ref Reading!Host reading, in uint node) {
    const initializer = node + 1;
    const condition = reading.syntax.after(initializer);
    const increment = reading.syntax.after(condition);
    if (reading.node(initializer).kind != Node.Kind.absent) {
        const flow = statement(reading, initializer);
        if (reading.isInvalid)
            return Flow.init;
        if (!flow.falls)
            reading.syntax.notImplemented(
                initializer, "a `for` whose first statement does not end");
    }
    return loopWithTest(
        reading, condition, increment, reading.syntax.after(increment));
}


// A loop that tests its condition before each iteration. The condition can be
// absent. `increment` is what runs after each iteration: an expression, an
// absent one, or `Node.noName`.
private Flow loopWithTest(Host)(
    ref Reading!Host reading, in uint condition, in uint increment,
    in uint body_,
) {
    Reading!Host.Loop loop;
    const start = reading.code.numInstructions;
    const truth = reading.node(condition).kind == Node.Kind.absent
        ? Truth.alwaysTrue
        : branchOn(reading, condition, false, loop.breaks);
    if (reading.isInvalid)
        return Flow.init;

    const hasIncrement = increment != Node.noName
        && reading.node(increment).kind != Node.Kind.absent;
    bool breaks;
    void iterate() {
        const flow = loopBody(reading, body_, loop);
        if (reading.isInvalid)
            return;
        reading.code.resolve(loop.continues, reading.code.numInstructions);
        if (!hasIncrement) {
            if (flow.falls || flow.continues)
                reading.code.jump(start);
        } else if (flow.falls || flow.continues) {
            // D permits one that does nothing.
            discarded(reading, increment);
            reading.code.jump(start);
        } else
            reading.readUnreachable({ discarded(reading, increment); });
        breaks = flow.breaks;
    }
    if (truth == Truth.alwaysFalse)
        reading.readUnreachable(&iterate);
    else
        iterate;
    reading.code.resolve(loop.breaks, reading.code.numInstructions);
    const Flow result = { falls: truth != Truth.alwaysTrue || breaks };
    return result;
}


private Flow doStatement(Host)(ref Reading!Host reading, in uint node) {
    const body_ = node + 1;
    const condition = reading.syntax.after(body_);

    Reading!Host.Loop loop;
    const start = reading.code.numInstructions;
    const flow = loopBody(reading, body_, loop);
    if (reading.isInvalid)
        return Flow.init;
    reading.code.resolve(loop.continues, reading.code.numInstructions);

    CodeWriter.PendingJumps again;
    if (!flow.falls && !flow.continues) {
        reading.readUnreachable({
            branchOn(reading, condition, true, again);
        });
        again = CodeWriter.PendingJumps.init;
        reading.code.resolve(loop.breaks, reading.code.numInstructions);
        const Flow left = { falls: flow.breaks };
        return left;
    }
    const truth = branchOn(reading, condition, true, again);
    if (reading.isInvalid)
        return Flow.init;
    if (truth == Truth.alwaysTrue)
        reading.code.jump(start);
    reading.code.resolve(again, start);
    reading.code.resolve(loop.breaks, reading.code.numInstructions);
    const Flow result = { falls: truth != Truth.alwaysTrue || flow.breaks };
    return result;
}


private void returnStatement(Host)(ref Reading!Host reading, in uint node) {
    const operand = node + 1;
    const isAbsent = reading.node(operand).kind == Node.Kind.absent;
    if (reading.returnType == BasicType.void_) {
        // A function that returns nothing can return a call that gives
        // nothing.
        if (!isAbsent
                && discarded(reading, operand).type != BasicType.void_)
            reading.invalid;
        reading.code.returnVoid;
        return;
    }
    if (isAbsent) {
        reading.invalid;
        return;
    }
    const value = converted(reading, operand, reading.returnType);
    if (reading.isInvalid)
        return;
    reading.code.returnValue(
        reading.placeOf(value), reading.returnType.factsOf.size);
}
