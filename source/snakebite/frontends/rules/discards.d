module snakebite.frontends.rules.discards;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.assignments: Kept, step;
import snakebite.frontends.rules.conditions:
    branchOn, isPlainAssignment, Truth, truthOf;
import snakebite.frontends.rules.expressions: expression;
import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.rules.types: commonType, promoted;
import snakebite.frontends.syntax.representation: BasicType, Node, Operator;


// What D says of an expression whose value nothing uses.
package enum Use {
    // It changes something itself: an assignment or a call.
    effect,
    // It is permitted.
    accepted,
    // It does nothing, which is an error.
    useless,
}


// An expression whose value nothing uses.
package struct Discarded {
    package BasicType type;
    package Use use;
}


// Reads the expression at `node`, whose value nothing uses.
package Discarded discarded(Host)(ref Reading!Host reading, in uint node) {
    alias valueOf = expression;

    const item = reading.node(node);
    switch (item.kind) with (Node.Kind) {
        case assign, call, prefixStep:
            return Discarded(valueOf(reading, node).type, Use.effect);
        case postfixStep:
            return Discarded(
                step(reading, node, Kept.newValue).type, Use.effect);
        case comma: {
            const first = discarded(reading, node + 1);
            const second =
                discarded(reading, reading.syntax.after(node + 1));
            if (first.use == Use.useless || second.use == Use.useless)
                reading.invalid;
            return Discarded(second.type, Use.accepted);
        }
        case andAnd, orOr:
            return discardedLogical(reading, node);
        case conditional:
            return discardedConditional(reading, node);
        case cast_: {
            const type = reading.node(node + 1).type;
            const operand = discarded(reading, node + 2);
            if (type == BasicType.void_)
                return Discarded(type, Use.accepted);
            if (operand.type == BasicType.void_)
                reading.invalid;
            // A cast to the type that the value has is no operation.
            return Discarded(
                type, type == operand.type ? operand.use : Use.useless);
        }
        case unary: {
            if (item.operator != Operator.plus)
                break;
            const operand = discarded(reading, node + 1);
            if (operand.type == BasicType.void_)
                reading.invalid;
            const type = operand.type.promoted;
            return Discarded(
                type, type == operand.type ? operand.use : Use.useless);
        }
        default:
    }
    return Discarded(expression(reading, node).type, Use.useless);
}


private Discarded discardedLogical(Host)(
    ref Reading!Host reading, in uint node,
) {
    const deciding = reading.node(node).kind == Node.Kind.orOr;
    const left = node + 1;
    const right = reading.syntax.after(left);

    CodeWriter.PendingJumps end;
    const truth = branchOn(reading, left, deciding, end);
    if (reading.isInvalid)
        return Discarded.init;
    if (isPlainAssignment(reading, right)) {
        reading.invalid;
        return Discarded.init;
    }
    Discarded result;
    if (truth == truthOf(deciding))
        reading.readUnreachable({ result = discarded(reading, right); });
    else
        result = discarded(reading, right);
    reading.code.resolve(end, reading.code.numInstructions);
    const type = result.type == BasicType.void_
        ? BasicType.void_ : BasicType.bool_;
    return Discarded(
        type, result.use == Use.effect ? Use.accepted : result.use);
}


private Discarded discardedConditional(Host)(
    ref Reading!Host reading, in uint node,
) {
    const condition = node + 1;
    const first = reading.syntax.after(condition);
    const second = reading.syntax.after(first);

    CodeWriter.PendingJumps toSecond;
    const truth = branchOn(reading, condition, false, toSecond);
    if (reading.isInvalid)
        return Discarded.init;
    Discarded[2] arms;
    if (truth == Truth.alwaysFalse)
        reading.readUnreachable({ arms[0] = discarded(reading, first); });
    else
        arms[0] = discarded(reading, first);
    CodeWriter.PendingJumps end;
    if (truth == Truth.unknown)
        reading.code.addPending(end, reading.code.jump);
    reading.code.resolve(toSecond, reading.code.numInstructions);
    if (truth == Truth.alwaysTrue)
        reading.readUnreachable({ arms[1] = discarded(reading, second); });
    else
        arms[1] = discarded(reading, second);
    reading.code.resolve(end, reading.code.numInstructions);

    // D casts both arms to `void` when one of them is.
    if (arms[0].type == BasicType.void_ || arms[1].type == BasicType.void_)
        return Discarded(BasicType.void_, Use.accepted);
    const type = arms[0].type == arms[1].type
        ? arms[0].type : commonType(arms[0].type, arms[1].type);
    // One arm with an effect is enough.
    const isUseful = arms[0].use == Use.effect || arms[1].use == Use.effect
        || (arms[0].use == Use.accepted && arms[1].use == Use.accepted);
    return Discarded(type, isUseful ? Use.accepted : Use.useless);
}
