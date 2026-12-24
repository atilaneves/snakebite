module snakebite.frontends.rules.conditions;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.conversions: conversionsOf;
import snakebite.frontends.rules.expressions: castTo, expression, lastOperand;
import snakebite.frontends.rules.operators:
    comparisonOf, foldedOperands, isComparison, operandsOf;
import snakebite.frontends.rules.ranges: unionOf;
import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.rules.types: commonType, factsOf;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.representation: BasicType, Node, Operator;


// Whether a condition has one value whatever the program does. The operands
// of such a condition can still have effects.
package enum Truth {
    unknown,
    alwaysFalse,
    alwaysTrue,
}


package Truth truthOf(in bool value) @safe @nogc nothrow pure {
    return value ? Truth.alwaysTrue : Truth.alwaysFalse;
}


package Value negation(Host)(ref Reading!Host reading, in uint node) {
    if (isPlainAssignment(reading, node + 1))
        return reading.invalid;
    const value = lastOperand(reading, node + 1);
    if (reading.isInvalid)
        return Value.init;
    if (value.isConstant)
        return Value.ofConstant(value.constant == 0, BasicType.bool_);
    const place = reading.owned(value).place;
    reading.code.reduceToNot(place, value.type.factsOf.size);
    return Value.ofPlace(place, BasicType.bool_);
}


// D refuses `a = b` as a condition: it is usually a `==` with a fault.
package bool isPlainAssignment(Host)(
    ref const Reading!Host reading, in uint node,
) {
    const item = reading.node(node);
    return item.kind == Node.Kind.assign && item.operator == Operator.none;
}


// Reads the condition at `node`. The code goes to `jumps` when the condition
// is `jumpWhen`, and to the next instruction when it is not. When the
// condition has always the same value, the code can go to the next instruction
// for both: the caller knows which part cannot be reached.
package Truth branchOn(Host)(
    ref Reading!Host reading, in uint node, in bool jumpWhen,
    ref CodeWriter.PendingJumps jumps,
) {
    if (isPlainAssignment(reading, node)) {
        reading.invalid;
        return Truth.unknown;
    }
    const item = reading.node(node);
    if (item.kind == Node.Kind.andAnd || item.kind == Node.Kind.orOr)
        return branchOnLogical(reading, node, jumpWhen, jumps);
    if (item.kind == Node.Kind.not) {
        const truth = branchOn(reading, node + 1, !jumpWhen, jumps);
        return truth == Truth.unknown
            ? truth : truthOf(truth == Truth.alwaysFalse);
    }
    if (item.kind == Node.Kind.binary && item.operator.isComparison)
        return branchOnComparison(reading, node, jumpWhen, jumps);

    const value = lastOperand(reading, node);
    if (reading.isInvalid)
        return Truth.unknown;
    if (value.isConstant)
        return truthOf(value.constant != 0);
    reading.code.addPending(jumps, reading.code.branch(
        jumpWhen, value.place, value.type.factsOf.size));
    return Truth.unknown;
}


private Truth branchOnLogical(Host)(
    ref Reading!Host reading, in uint node, in bool jumpWhen,
    ref CodeWriter.PendingJumps jumps,
) {
    // The left operand decides alone when it has this value.
    const deciding = reading.node(node).kind == Node.Kind.orOr;
    const left = node + 1;
    const right = reading.syntax.after(left);

    CodeWriter.PendingJumps skips;
    const leftTruth = jumpWhen == deciding
        ? branchOn(reading, left, deciding, jumps)
        : branchOn(reading, left, deciding, skips);
    if (reading.isInvalid)
        return Truth.unknown;
    Truth rightTruth;
    if (leftTruth == truthOf(deciding))
        reading.readUnreachable({
            CodeWriter.PendingJumps unused;
            branchOn(reading, right, jumpWhen, unused);
        });
    else
        rightTruth = branchOn(reading, right, jumpWhen, jumps);
    if (reading.isInvalid)
        return Truth.unknown;
    // The right operand is always `jumpWhen`, and only the left one decides.
    if (leftTruth == Truth.unknown && jumpWhen != deciding
            && rightTruth == truthOf(jumpWhen))
        reading.code.addPending(jumps, reading.code.jump);
    reading.code.resolve(skips, reading.code.numInstructions);

    if (leftTruth == truthOf(deciding) || rightTruth == truthOf(deciding))
        return truthOf(deciding);
    if (leftTruth != Truth.unknown)
        return rightTruth;
    return Truth.unknown;
}


private Truth branchOnComparison(Host)(
    ref Reading!Host reading, in uint node, in bool jumpWhen,
    ref CodeWriter.PendingJumps jumps,
) {
    import snakebite.backends.bytecode.vm: CompareKind;
    import snakebite.backends.bytecode.writer: mirrored;
    import std.algorithm.mutation: swap;

    const operator = reading.node(node).operator;
    // `auto`: a constant on the left goes to the right.
    auto operands = operandsOf(reading, node, /*keepsBool*/ true);
    if (reading.isInvalid)
        return Truth.unknown;
    if (operands.left.isConstant && operands.right.isConstant)
        return truthOf(
            foldedOperands(reading, operator, operands).constant != 0);

    auto comparison = comparisonOf(operator);
    if (operands.left.isConstant) {
        comparison = mirrored(comparison);
        swap(operands.left, operands.right);
    }
    const facts = operands.type.factsOf;
    const kind = facts.isUnsigned ? CompareKind.unsigned : CompareKind.signed;
    const left = operands.left.place;
    const branch = operands.right.isConstant
        ? reading.code.branchOnComparison(comparison, kind, jumpWhen, left,
            reading.host.constant(operands.right.constant, facts), facts.size)
        : reading.code.branchOnComparison(comparison, kind, jumpWhen, left,
            operands.right.place, facts.size);
    reading.code.addPending(jumps, branch);
    return Truth.unknown;
}


// The value of `a && b` or `a || b`.
package Value logical(Host)(ref Reading!Host reading, in uint node) {
    const deciding = reading.node(node).kind == Node.Kind.orOr;
    const left = node + 1;
    const right = reading.syntax.after(left);

    // Its place has the value that the left operand decides, until the right
    // operand gives another one.
    const place = reading.temporary(BasicType.bool_);
    reading.store(Value.ofConstant(deciding, BasicType.bool_), place);
    CodeWriter.PendingJumps end;
    const leftTruth = branchOn(reading, left, deciding, end);
    if (reading.isInvalid || isPlainAssignment(reading, right))
        return reading.invalid;
    if (leftTruth == truthOf(deciding)) {
        Value unused;
        reading.readUnreachable({ unused = expression(reading, right); });
        reading.code.resolve(end, reading.code.numInstructions);
        return unused.isUsable
            ? Value.ofConstant(deciding, BasicType.bool_) : reading.invalid;
    }

    auto value = expression(reading, right);
    if (!value.isUsable)
        return reading.invalid;
    value = castTo(reading, value, BasicType.bool_);
    if (!value.isConstant || leftTruth == Truth.unknown)
        reading.store(value, place);
    reading.code.resolve(end, reading.code.numInstructions);
    return value.isConstant && leftTruth != Truth.unknown
        ? value : Value.ofPlace(place, BasicType.bool_);
}


package Value conditionalValue(Host)(ref Reading!Host reading, in uint node) {
    const condition = node + 1;
    const first = reading.syntax.after(condition);
    const second = reading.syntax.after(first);

    CodeWriter.PendingJumps toSecond;
    const truth = branchOn(reading, condition, false, toSecond);
    if (reading.isInvalid)
        return Value.init;
    if (truth != Truth.unknown)
        return chosenArm(reading, truth, first, second, toSecond);

    auto firstValue = expression(reading, first);
    if (reading.isInvalid)
        return firstValue;
    size_t place;
    if (firstValue.isUsable) {
        place = reading.temporary(firstValue.type);
        reading.store(firstValue, place);
    }
    CodeWriter.PendingJumps afterFirst;
    reading.code.addPending(afterFirst, reading.code.jump);
    reading.code.resolve(toSecond, reading.code.numInstructions);
    auto secondValue = expression(reading, second);
    if (reading.isInvalid)
        return secondValue;
    if (!firstValue.isUsable || !secondValue.isUsable) {
        reading.code.resolve(afterFirst, reading.code.numInstructions);
        return Value.none;
    }

    const type = armType(firstValue, secondValue);
    auto result = Value.ofPlace(place, type);
    result.range = unionOf(
        firstValue.range.castTo(type), secondValue.range.castTo(type));
    result.convertsTo =
        conversionsOf(firstValue) & conversionsOf(secondValue);
    secondValue = castTo(reading, secondValue, type);
    if (type.factsOf.size == firstValue.type.factsOf.size) {
        reading.store(secondValue, place);
        reading.code.resolve(afterFirst, reading.code.numInstructions);
        return result;
    }

    // The type of the first arm is known only after the second one, so the
    // conversion of the first one comes after both.
    result.place = reading.temporary(type);
    reading.store(secondValue, result.place);
    CodeWriter.PendingJumps end;
    reading.code.addPending(end, reading.code.jump);
    reading.code.resolve(afterFirst, reading.code.numInstructions);
    reading.store(
        castTo(reading, Value.ofPlace(place, firstValue.type), type),
        result.place,
    );
    reading.code.resolve(end, reading.code.numInstructions);
    return result;
}


// The value of `?:` when its condition has always the value `truth`.
private Value chosenArm(Host)(
    ref Reading!Host reading, in Truth truth, in uint first, in uint second,
    ref CodeWriter.PendingJumps toSecond,
) {
    const takesFirst = truth == Truth.alwaysTrue;
    Value other;
    if (!takesFirst) {
        reading.readUnreachable({ other = expression(reading, first); });
        reading.code.resolve(toSecond, reading.code.numInstructions);
        if (reading.isInvalid)
            return Value.init;
    }
    auto chosen = expression(reading, takesFirst ? first : second);
    if (reading.isInvalid)
        return chosen;
    chosen = reading.settled(chosen);
    if (takesFirst) {
        reading.readUnreachable({ other = expression(reading, second); });
        if (reading.isInvalid)
            return Value.init;
    }
    return chosen.isUsable && other.isUsable
        ? castTo(reading, chosen, armType(chosen, other))
        : Value.none;
}


private BasicType armType(in Value first, in Value second)
    @safe @nogc nothrow pure
{
    return first.type == second.type
        ? first.type : commonType(first.type, second.type);
}
