module snakebite.frontends.rules.discards;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.assignments: Kept, step;
import snakebite.frontends.rules.conditions:
    branchOn, branchOnLeft, decidingValueOf, isPlainAssignment, Truth, truthOf;
import snakebite.frontends.rules.expressions: expression;
import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.rules.types: commonType, promoted;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, CastParts, ConditionalParts, Node, OperandParts, Operator;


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
package Discarded discarded(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    import snakebite.failure.report: internalFailure;

    // Reads the expression as one whose value something uses.
    Discarded dropped(in Use use) {
        const value = expression(reading, node);
        reading.drop(value);
        return Discarded(value.type, use);
    }

    if (reading.isInvalid)
        return Discarded.init;
    const item = reading.node(node);
    final switch (item.kind) with (Node.Kind) {
        case assign, call, prefixStep:
            return dropped(Use.effect);
        case postfixStep:
            // Nothing uses the old value.
            return Discarded(
                step(reading, node, Kept.newValue).type,
                Use.effect,
            );
        case comma:
            return discardedComma(reading, node);
        case andAnd, orOr:
            return discardedLogical(reading, node);
        case conditional:
            return discardedConditional(reading, node);
        case cast_: {
            const parts = reading.parts!CastParts(node);
            const type = reading.node(parts.type).type;
            const operand = discarded(reading, parts.operand);
            return type == BasicType.void_
                ? Discarded(type, Use.accepted)
                : discardedCast(reading, operand, type);
        }
        case unary: {
            if (item.operator != Operator.plus)
                return dropped(Use.useless);
            const operand = discarded(reading, reading.firstChild(node));
            return discardedCast(reading, operand, operand.type.promoted);
        }
        case integer, boolean, local, name, binary, not:
        case slot, null_, text, dollar, functionLiteral, missing, addressOf,
                dereference, moduleScope, dot, instance, index, slice,
                arrayLiteral, is_, traits, basicType, obsoleteType,
                qualified, pointer, typeof_, vector:
            return dropped(Use.useless);
        case parameter, block, absent, break_, continue_, function_,
                variable, uninitialized, compound, if_, while_, do_, for_,
                return_, plainName, typeKeyword, templateRecord,
                importedName, foreachForm, alias_, enumConstant, enumType,
                enumMember, aggregate, field, template_, templateParameter,
                aliasAssign, staticIf, staticForeach, staticAssert:
        case Node.Kind.expression:
            internalFailure("this node is not an expression");
    }
}


// The result of `operand` after a cast to `type`, which is not `void`.
private Discarded discardedCast(Lookup)(
    ref Reading!Lookup reading,
    in Discarded operand,
    in BasicType type,
) {
    if (operand.type == BasicType.void_)
        reading.invalid;
    // A cast to the type that the value has is no operation.
    const use = type == operand.type ? operand.use : Use.useless;
    return Discarded(type, use);
}


private Discarded discardedComma(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    // `auto`: a loop goes over it.
    auto chain = reading.leftChain(node);
    // `auto`: each operand takes the place of the one before it.
    auto last = discarded(reading, chain.operand);
    foreach (each; chain) {
        if (last.use == Use.useless)
            reading.invalid;
        last = discarded(reading, reading.parts!OperandParts(each).right);
    }
    if (last.use == Use.useless)
        reading.invalid;
    return Discarded(last.type, Use.accepted);
}


private Discarded discardedLogical(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    const deciding = decidingValueOf(reading.node(node).kind);
    const right = reading.parts!OperandParts(node).right;

    CodeWriter.PendingJumps end;
    const truth = branchOnLeft(reading, node, end);
    if (isPlainAssignment(reading, right))
        reading.invalid;
    if (reading.isInvalid)
        return Discarded.init;
    Discarded result;
    if (truth == truthOf(deciding))
        reading.readUnreachable({ result = discarded(reading, right); });
    else
        result = discarded(reading, right);
    reading.resolveHere(end);
    const type = result.type == BasicType.void_
        ? BasicType.void_
        : BasicType.bool_;
    const use = result.use == Use.effect ? Use.accepted : result.use;
    return Discarded(type, use);
}


private Discarded discardedConditional(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    const parts = reading.parts!ConditionalParts(node);

    CodeWriter.PendingJumps toSecond;
    const truth =
        branchOn(reading, parts.condition, /*jumpWhen*/ false, toSecond);
    Discarded first, second;
    if (truth == Truth.alwaysFalse)
        reading.readUnreachable({ first = discarded(reading, parts.first); });
    else
        first = discarded(reading, parts.first);
    CodeWriter.PendingJumps end;
    if (truth == Truth.unknown)
        reading.addPending(end, reading.jump);
    reading.resolveHere(toSecond);
    if (truth == Truth.alwaysTrue)
        reading.readUnreachable({
            second = discarded(reading, parts.second);
        });
    else
        second = discarded(reading, parts.second);
    reading.resolveHere(end);

    // D casts both arms to `void` when one of them is.
    if (first.type == BasicType.void_ || second.type == BasicType.void_)
        return Discarded(BasicType.void_, Use.accepted);
    const type = first.type == second.type
        ? first.type
        : commonType(first.type, second.type);
    // One arm with an effect is enough.
    const isUseful = first.use == Use.effect || second.use == Use.effect
        || (first.use == Use.accepted && second.use == Use.accepted);
    return Discarded(type, isUseful ? Use.accepted : Use.useless);
}
