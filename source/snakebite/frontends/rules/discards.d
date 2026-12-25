module snakebite.frontends.rules.discards;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.assignments: Kept, step;
import snakebite.frontends.rules.conditions:
    assignmentOf, assignmentOfChosen, branchOn, branchOnLeft, checkCondition,
    Condition, decidingValueOf, joined, logicalStart;
import snakebite.frontends.rules.expressions: castTo, expression;
import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.rules.types: commonType, promoted;
import snakebite.frontends.rules.value: Truth, truthOf, Value;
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
    // Only the value of a constant can be used.
    package Value value;
    package Use use;
}


// Reads the expression at `node`, whose value nothing uses.
package Discarded discarded(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    import snakebite.failure.report: internalFailure;
    import std.conv: text;

    // Reads the expression as one whose value something uses.
    Discarded dropped(in Use use) {
        const value = expression(reading, node);
        reading.drop(value);
        return Discarded(value.withNoUse, use);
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
                step(reading, node, Kept.newValue).withNoUse,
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
                ? Discarded(Value.init, Use.accepted)
                : discardedCast(reading, operand, type);
        }
        case unary: {
            if (item.operator != Operator.plus)
                return dropped(Use.useless);
            const operand = discarded(reading, reading.firstChild(node));
            const type = operand.value.type.promoted;
            return discardedCast(reading, operand, type);
        }
        case integer, boolean, local, name, binary, not:
        case slot, null_, otherLiteral, dollar, functionLiteral, missing,
                addressOf, dereference, moduleScope, dot, instance, index,
                slice, arrayLiteral, is_, traits, basicType, obsoleteType,
                qualified, pointer, typeof_, vector:
            return dropped(Use.useless);
        case parameter, block, absent, break_, continue_, function_,
                variable, uninitialized, compound, if_, while_, do_, for_,
                return_, plainName, typeKeyword, templateRecord,
                importedName, foreachForm, alias_, enumConstant, enumType,
                enumMember, aggregate, field, template_, templateParameter,
                aliasAssign, staticIf, staticForeach, staticAssert:
        case Node.Kind.expression:
            internalFailure(text(item.kind, " is not an expression"));
    }
}


// The result of `operand` after a cast to `type`, which is not `void`.
private Discarded discardedCast(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in Discarded operand,
    in BasicType type,
) {
    if (operand.value.type == BasicType.void_)
        reading.invalid;
    // A cast to the type that the value has is no operation.
    if (operand.value.type == type)
        return operand;
    const value = operand.value.isConstant
        ? castTo(reading, operand.value, type)
        : Value.unused(type);
    return Discarded(value, Use.useless);
}


private Discarded discardedComma(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    const start = reading.mark;
    // `auto`: a loop goes over it.
    auto chain = reading.leftChain(node);
    // `auto`: each operand takes the place of the one before it.
    auto last = discarded(reading, chain.operand);
    foreach (each; chain) {
        if (last.use == Use.useless)
            reading.invalid;
        // dmd drops a left operand with no side effect, and then the right
        // one is all of the expression. If not, a right operand with no side
        // effect gets no code. A division is no side effect, also when it
        // fails.
        const hasLeft = reading.hasEffectSince(start);
        if (!hasLeft)
            reading.discardSince(start);
        const rightStart = reading.mark;
        last = discarded(reading, reading.parts!OperandParts(each).right);
        if (hasLeft && !reading.hasEffectSince(rightStart))
            reading.discardSince(rightStart);
    }
    const use = last.use == Use.useless ? Use.useless : Use.accepted;
    return Discarded(last.value, use);
}


private Discarded discardedLogical(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    const deciding = decidingValueOf(reading.node(node).kind);
    const rightNode = reading.parts!OperandParts(node).right;

    const start = logicalStart(reading);
    CodeWriter.PendingJumps end;
    const left = branchOnLeft(reading, node, end);
    Discarded right;
    if (left.truth == truthOf(deciding))
        reading.readDropped({ right = discarded(reading, rightNode); });
    else
        right = discarded(reading, rightNode);
    checkCondition(reading, right.value);
    if (reading.isInvalid)
        return Discarded.init;
    const use = right.use == Use.effect ? Use.accepted : right.use;
    if (right.value.type == BasicType.void_) {
        reading.resolveHere(end);
        return Discarded(Value.init, use);
    }

    const condition = joined(
        reading,
        start,
        left,
        Condition.of(right.value),
        deciding,
        end,
    );
    reading.resolveHere(end);
    const value = condition.isConstant
        ? Value.ofConstant(condition.truth == Truth.alwaysTrue, BasicType.bool_)
        : Value.unused(BasicType.bool_).withTruth(condition.truth);
    return Discarded(value, use);
}


private Discarded discardedConditional(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    const parts = reading.parts!ConditionalParts(node);

    const start = reading.mark;
    CodeWriter.PendingJumps toSecond;
    const truth = branchOn(
        reading,
        parts.condition,
        /*jumpWhen*/ false,
        toSecond,
    ).truth;
    // Reads the arm at `arm`, which D chooses when the condition is `chosen`.
    Discarded readArm(in NodeIndex arm, in Truth chosen) {
        Discarded result;
        if (truth == Truth.unknown || truth == chosen)
            result = discarded(reading, arm);
        else
            reading.readDropped({ result = discarded(reading, arm); });
        return result;
    }
    if (truth != Truth.unknown) {
        // dmd drops the condition, also when it has effects.
        reading.discardSince(start);
        toSecond = CodeWriter.PendingJumps.init;
    }
    const first = readArm(parts.first, Truth.alwaysTrue);
    CodeWriter.PendingJumps end;
    if (truth == Truth.unknown)
        reading.addPending(end, reading.jump);
    reading.resolveHere(toSecond);
    const second = readArm(parts.second, Truth.alwaysFalse);
    reading.resolveHere(end);

    const firstType = first.value.type;
    const secondType = second.value.type;
    // D casts both arms to `void` when one of them is.
    if (firstType == BasicType.void_ || secondType == BasicType.void_)
        return Discarded(Value.init, Use.accepted);
    const type = firstType == secondType
        ? firstType
        : commonType(firstType, secondType);
    const firstArm = discardedCast(reading, first, type);
    const secondArm = discardedCast(reading, second, type);
    // One arm with an effect is enough, unless a cast to the common type
    // hides the effect.
    const isUseful = firstArm.use == Use.effect || secondArm.use == Use.effect
        || (firstArm.use == Use.accepted && secondArm.use == Use.accepted);
    const use = isUseful ? Use.accepted : Use.useless;
    if (truth == Truth.unknown) {
        // `auto`: it gets what D knows of the arms.
        auto value = Value.unused(type);
        value.assignment = assignmentOf(firstArm.value, secondArm.value, type);
        return Discarded(value, use);
    }
    const takesFirst = truth == Truth.alwaysTrue;
    const chosen = takesFirst ? firstArm.value : secondArm.value;
    const other = takesFirst ? secondArm.value : firstArm.value;
    // Not `auto`, which is `const` here: as above.
    Value value = chosen;
    value.assignment = assignmentOfChosen(chosen, other, type);
    return Discarded(value, use);
}
