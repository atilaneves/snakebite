module snakebite.frontends.rules.conditions;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.conversions:
    conversionsAfterCast, conversionsOf;
import snakebite.frontends.rules.expressions:
    castRange, castTo, expression, lastOperand, operand;
import snakebite.frontends.rules.operators:
    BoolOperands, comparisonOf, foldedOperands, isComparison, operandsOf;
import snakebite.frontends.rules.ranges: unionOf;
import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.rules.types: commonType, factsOf;
import snakebite.frontends.rules.value: Conversions, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, ConditionalParts, Node, OperandParts, Operator;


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


package Value negation(Lookup)(ref Reading!Lookup reading, in NodeIndex node) {
    const operand = reading.firstChild(node);
    if (isPlainAssignment(reading, operand))
        return reading.invalid;
    const value = lastOperand(reading, operand);
    if (reading.isInvalid)
        return Value.init;
    if (value.isConstant)
        return Value.ofConstant(value.constant == 0, BasicType.bool_);
    const place = reading.owned(value).place;
    reading.reduceToNot(place, value.type.factsOf.size);
    return Value.ofPlace(place, BasicType.bool_);
}


// D refuses `a = b` as a condition: it is usually a `==` with a fault.
package bool isPlainAssignment(Lookup)(
    ref const Reading!Lookup reading,
    in NodeIndex node,
) {
    const item = reading.node(node);
    return item.kind == Node.Kind.assign && item.operator == Operator.none;
}


// Reads the condition at `node`. The code goes to `jumps` when the condition
// is `jumpWhen`, and to the next instruction when it is not. When the
// condition has always the same value, the code can go to the next instruction
// for both: the caller knows which part cannot be reached.
package Truth branchOn(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
    in bool jumpWhen,
    ref CodeWriter.PendingJumps jumps,
) {
    if (isPlainAssignment(reading, node))
        reading.invalid;
    if (reading.isInvalid)
        return Truth.unknown;
    const item = reading.node(node);
    if (item.kind == Node.Kind.andAnd || item.kind == Node.Kind.orOr)
        return branchOnLogical(reading, node, jumpWhen, jumps);
    if (item.kind == Node.Kind.not) {
        const truth =
            branchOn(reading, reading.firstChild(node), !jumpWhen, jumps);
        return truth == Truth.unknown
            ? truth
            : truthOf(truth == Truth.alwaysFalse);
    }
    if (item.kind == Node.Kind.binary && item.operator.isComparison)
        return branchOnComparison(reading, node, jumpWhen, jumps);

    const value = lastOperand(reading, node);
    if (reading.isInvalid)
        return Truth.unknown;
    if (value.isConstant)
        return truthOf(value.constant != 0);
    const width = value.type.factsOf.size;
    reading.addPending(jumps, reading.branch(jumpWhen, value.place, width));
    return Truth.unknown;
}


// Whether an operand of `kind`, which is `andAnd` or `orOr`, decides the value
// alone when it is true. If not, it does so when it is false.
package bool decidingValueOf(in Node.Kind kind) @safe @nogc nothrow pure
in (kind == Node.Kind.andAnd || kind == Node.Kind.orOr)
{
    return kind == Node.Kind.orOr;
}


private Truth branchOnLogical(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
    in bool jumpWhen,
    ref CodeWriter.PendingJumps jumps,
) {
    const deciding = decidingValueOf(reading.node(node).kind);
    const right = reading.parts!OperandParts(node).right;

    CodeWriter.PendingJumps skips;
    const leftTruth = jumpWhen == deciding
        ? branchOnLeft(reading, node, jumps)
        : branchOnLeft(reading, node, skips);
    Truth rightTruth;
    if (leftTruth == truthOf(deciding))
        readUnreachableCondition(reading, right);
    else
        rightTruth = branchOn(reading, right, jumpWhen, jumps);
    // The right operand is always `jumpWhen`, and only the left one decides.
    if (leftTruth == Truth.unknown && jumpWhen != deciding
            && rightTruth == truthOf(jumpWhen))
        reading.addPending(jumps, reading.jump);
    reading.resolveHere(skips);

    return combinedTruth(leftTruth, rightTruth, deciding);
}


// Reads the left operand of the `&&` or `||` at `node`. The code goes to
// `jumps` when that operand decides the value.
//
// The operands of a chain, as in `a && b && c`, all do the same, so this
// function goes over them and does not call itself for each.
package Truth branchOnLeft(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
    ref CodeWriter.PendingJumps jumps,
) {
    const deciding = decidingValueOf(reading.node(node).kind);
    // `auto`: a loop goes over it.
    auto chain = reading.leftChain(node);
    // `auto`: each operand can change it.
    auto truth = branchOn(reading, chain.operand, deciding, jumps);
    foreach (each; chain) {
        if (each == node)
            break;
        const right = reading.parts!OperandParts(each).right;
        if (truth == truthOf(deciding))
            readUnreachableCondition(reading, right);
        else
            truth = combinedTruth(
                truth,
                branchOn(reading, right, deciding, jumps),
                deciding,
            );
    }
    return truth;
}


private void readUnreachableCondition(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    reading.readUnreachable({
        CodeWriter.PendingJumps unused;
        branchOn(reading, node, /*jumpWhen*/ true, unused);
    });
}


// The truth of `&&` or `||` with operands of the truths `left` and `right`.
private Truth combinedTruth(
    in Truth left,
    in Truth right,
    in bool deciding,
) @safe @nogc nothrow pure {
    if (left == truthOf(deciding) || right == truthOf(deciding))
        return truthOf(deciding);
    return left == Truth.unknown ? left : right;
}


private Truth branchOnComparison(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
    in bool jumpWhen,
    ref CodeWriter.PendingJumps jumps,
) {
    import snakebite.backends.bytecode.vm: CompareKind;
    import snakebite.backends.bytecode.writer: mirrored;
    import std.algorithm.mutation: swap;

    const operator = reading.node(node).operator;
    // `auto`: a constant on the left goes to the right.
    auto operands = operandsOf(reading, node, BoolOperands.kept);
    if (reading.isInvalid)
        return Truth.unknown;
    if (operands.areConstant) {
        const value = foldedOperands(reading, operator, operands);
        return truthOf(value.constant != 0);
    }

    // `auto`: as `operands`.
    auto comparison = comparisonOf(operator);
    if (operands.left.isConstant) {
        comparison = mirrored(comparison);
        swap(operands.left, operands.right);
    }
    const facts = operands.type.factsOf;
    const kind = facts.isUnsigned ? CompareKind.unsigned : CompareKind.signed;
    const left = operands.left.place;
    const branch = operands.right.isConstant
        ? reading.branchOnComparison(
            comparison,
            kind,
            jumpWhen,
            left,
            reading.constantOf(operands.right),
            facts.size,
        )
        : reading.branchOnComparison(
            comparison,
            kind,
            jumpWhen,
            left,
            operands.right.place,
            facts.size,
        );
    reading.addPending(jumps, branch);
    return Truth.unknown;
}


// The value of `a && b` or `a || b`.
package Value logical(Lookup)(ref Reading!Lookup reading, in NodeIndex node) {
    const deciding = decidingValueOf(reading.node(node).kind);
    const right = reading.parts!OperandParts(node).right;
    const decided = Value.ofConstant(deciding, BasicType.bool_);

    // Its place has the value that the left operand decides, until the right
    // operand gives another one.
    const place = reading.temporary(BasicType.bool_);
    reading.store(decided, place);
    // `auto`: it can get a range.
    auto result = Value.ofPlace(place, BasicType.bool_);

    CodeWriter.PendingJumps end;
    const numInstructions = reading.numInstructions;
    const leftTruth = branchOnLeft(reading, node, end);
    if (reading.isInvalid || isPlainAssignment(reading, right))
        return reading.invalid;
    // Not each left operand with one truth is a constant: `a() || true` has
    // an effect.
    const isLeftConstant = leftTruth != Truth.unknown
        && reading.numInstructions == numInstructions;

    if (leftTruth == truthOf(deciding)) {
        reading.readUnreachable({ operand(reading, right); });
        reading.resolveHere(end);
        result.range = decided.range;
        return isLeftConstant ? decided : result;
    }

    const value =
        castTo(reading, operand(reading, right), BasicType.bool_);
    if (isLeftConstant)
        return value;
    reading.store(value, place);
    reading.resolveHere(end);
    if (value.isConstant && (value.constant != 0) == deciding)
        result.range = decided.range;
    else if (value.isConstant)
        // dmd takes the range of the left operand.
        result.range.isExact = false;
    return result;
}


package Value conditionalValue(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    const parts = reading.parts!ConditionalParts(node);

    CodeWriter.PendingJumps toSecond;
    const truth =
        branchOn(reading, parts.condition, /*jumpWhen*/ false, toSecond);
    if (truth != Truth.unknown)
        return chosenArm(reading, truth, parts, toSecond);

    const first = expression(reading, parts.first);
    // An arm with no value has no place.
    size_t place;
    if (first.isUsable) {
        place = reading.temporary(first.type);
        reading.store(first, place);
    }
    CodeWriter.PendingJumps afterFirst;
    reading.addPending(afterFirst, reading.jump);
    reading.resolveHere(toSecond);
    const second = expression(reading, parts.second);
    if (reading.isInvalid)
        return Value.init;
    if (!first.isUsable || !second.isUsable) {
        reading.drop(second);
        reading.resolveHere(afterFirst);
        return Value.init;
    }

    const type = armType(first, second);
    // `auto`: it gets what D knows of the arms.
    auto result = Value.ofPlace(place, type);
    result.isChoice = true;
    result.range = unionOf(castRange(first, type), castRange(second, type));
    const firstArm = armConversions(first, type);
    const secondArm = armConversions(second, type);
    result.conversions = Conversions(
        firstArm.asWritten & secondArm.asWritten,
        firstArm.folded & secondArm.folded,
        firstArm.folded & secondArm.folded,
    );
    const convertedSecond = castTo(reading, second, type);
    if (type.factsOf.size == first.type.factsOf.size) {
        reading.store(convertedSecond, place);
        reading.resolveHere(afterFirst);
        return result;
    }

    // The type of the first arm is known only after the second one, so the
    // conversion of the first one comes after both.
    result.place = reading.temporary(type);
    reading.store(convertedSecond, result.place);
    CodeWriter.PendingJumps end;
    reading.addPending(end, reading.jump);
    reading.resolveHere(afterFirst);
    const storedFirst = Value.ofPlace(place, first.type);
    reading.store(castTo(reading, storedFirst, type), result.place);
    reading.resolveHere(end);
    return result;
}


// The value of `?:` when its condition has always the value `truth`.
private Value chosenArm(Lookup)(
    ref Reading!Lookup reading,
    in Truth truth,
    in ConditionalParts parts,
    ref CodeWriter.PendingJumps toSecond,
) {
    const takesFirst = truth == Truth.alwaysTrue;
    Value other;
    if (!takesFirst) {
        reading.readUnreachable({
            other = expression(reading, parts.first);
        });
        reading.resolveHere(toSecond);
    }
    const chosenNode = takesFirst ? parts.first : parts.second;
    const chosen = reading.settled(expression(reading, chosenNode));
    if (takesFirst)
        reading.readUnreachable({
            other = expression(reading, parts.second);
        });
    if (!chosen.isUsable || !other.isUsable)
        return Value.init;
    // `auto`: it gets what D knows of the arms.
    auto result = castTo(reading, chosen, armType(chosen, other));
    const chosenArm = conversionsOf(result);
    const otherArm = armConversions(other, result.type);
    // D converts the expression as the chosen arm, and also to the types that
    // it converts both arms to.
    const targets = chosenArm.folded
        | (chosenArm.operandFolded & otherArm.asWritten);
    result.isChoice = true;
    result.conversions = Conversions(targets, targets, chosenArm.folded);
    return result;
}


// What D converts `arm` to when the `?:` has the type `type`.
private Conversions armConversions(in Value arm, in BasicType type)
    @safe @nogc nothrow pure
{
    if (arm.type == type)
        return conversionsOf(arm);
    // `auto`: it gets what D knows of `arm`.
    auto result = arm.isConstant
        ? Value.ofConstant(arm.constant, type)
        : Value.ofResult(type, castRange(arm, type));
    result.isChoice = arm.isChoice;
    result.conversions = conversionsAfterCast(arm, result);
    return conversionsOf(result);
}


private BasicType armType(in Value first, in Value second)
    @safe @nogc nothrow pure
{
    return first.type == second.type
        ? first.type
        : commonType(first.type, second.type);
}
