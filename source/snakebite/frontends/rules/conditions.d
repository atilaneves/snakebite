module snakebite.frontends.rules.conditions;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.failure.report: internalFailure;
import snakebite.frontends.rules.checking: stopAtTemplateIn;
import snakebite.frontends.rules.conversions:
    conversionsAfterCast, conversionsOf;
import snakebite.frontends.rules.commontypes:
    armOf, commonTypeOf, commonTypeOfNumbers;
import snakebite.frontends.rules.elaboration: Reads;
import snakebite.frontends.rules.expressions:
    anyOperand, castRange, castTo, expression;
import snakebite.frontends.rules.equality: comparisonOfOthers;
import snakebite.frontends.rules.operators:
    BoolOperands, comparisonOf, foldedOperands, isComparison, Operands,
    operandsOf, unified, wordsOf;
import snakebite.frontends.rules.pointers: asCondition;
import snakebite.frontends.rules.ranges: unionOf;
import snakebite.frontends.rules.types: factsOf;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value:
    Addressable, Assignment, Conversions, doubted, Owner, Truth, truthOf,
    Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, ConditionalParts, Node, OperandParts, Qualifiers;
import snakebite.native.value: TypeFacts;


// What D knows of a condition after it folded the constants.
package struct Condition {
    package Truth truth;
    // Whether D replaces the condition with a constant. It then has no code.
    // A condition that is always true can also have effects: `f() || true`.
    package bool isConstant;

    package static Condition of(in Value value) @safe @nogc nothrow pure {
        return Condition(value.truth, value.isConstant);
    }
}


// The value of the condition at `node` as an integer, whose place stays when
// more code is written.
package Value conditionAt(Reading)(ref Reading reading, in NodeIndex node) {
    const value = anyOperand(reading, node);
    return reading.settled(asCondition(reading, value, node));
}


package Value negation(Reading)(ref Reading reading, in NodeIndex node) {
    const operand = reading.firstChild(node);
    const value = conditionAt(reading, operand);
    checkCondition(reading, value);
    if (reading.isInvalid)
        return Value.init;
    if (value.isConstant)
        return Value.ofConstant(value.constant == 0, BasicType.bool_);
    const place = reading.owned(value).place;
    reading.reduceToNot(place, value.basic.factsOf.size);
    return Value.ofPlace(place, BasicType.bool_);
}


// Where a condition is. dmd folds the condition of a loop before it looks for
// an assignment in it, so it does not see one in an arm that is not chosen. It
// folds each other condition after that.
package enum ConditionOf {
    loop,
    other,
}


// Checks that D takes `value` as a condition.
package void checkCondition(Reading)(
    ref Reading reading,
    in Value value,
    in ConditionOf place = ConditionOf.other,
) {
    final switch (value.assignment) with (Assignment) {
        case none:
            break;
        case inDroppedArm:
            if (place != ConditionOf.loop)
                reading.invalid;
            break;
        case itself:
            reading.invalid;
            break;
    }
}


// Reads the condition at `node`. The code goes to `jumps` when the condition
// is `jumpWhen`, and to the next instruction when it is not. When D knows the
// truth, the code can go to the next instruction for both: the caller knows
// which part cannot be reached.
package Condition branchOn(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in bool jumpWhen,
    ref CodeWriter.PendingJumps jumps,
    in ConditionOf place = ConditionOf.other,
) {
    import snakebite.frontends.rules.mixins: readPart;

    const item = reading.node(node);
    if (item.kind == Node.Kind.andAnd || item.kind == Node.Kind.orOr) {
        const result = branchOnLogical(reading, node, jumpWhen, jumps);
        stopAtTemplateIn(reading, node);
        return result;
    }
    if (item.kind == Node.Kind.not)
        return branchOnNegation(reading, node, jumpWhen, jumps);
    if (item.kind == Node.Kind.binary && item.operator.isComparison)
        return branchOnComparison(reading, node, jumpWhen, jumps);
    if (item.kind == Node.Kind.mixedPart)
        return readPart!branchOn(
            reading,
            node,
            Condition.init,
            jumpWhen,
            jumps,
            place,
        );

    const value = conditionAt(reading, node);
    checkCondition(reading, value, place);
    if (reading.isInvalid)
        return Condition.init;
    const condition = Condition.of(value);
    if (condition.truth == Truth.unknown) {
        const width = value.basic.factsOf.size;
        reading.addPending(jumps, reading.branch(jumpWhen, value.place, width));
    }
    return condition;
}


private Condition branchOnNegation(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in bool jumpWhen,
    ref CodeWriter.PendingJumps jumps,
) {
    const operand =
        branchOn(reading, reading.firstChild(node), !jumpWhen, jumps);
    if (operand.isConstant)
        return Condition(
            truthOf(operand.truth == Truth.alwaysFalse),
            /*isConstant*/ true,
        );
    // D does not see through a `!` that it cannot fold.
    jumpWhenKnown(reading, operand, !jumpWhen, jumps);
    return Condition.init;
}


// Adds the jump that the code of `condition` left out because D knows its
// truth. The caller tells no one that it is known.
private void jumpWhenKnown(Reading)(
    ref Reading reading,
    in Condition condition,
    in bool jumpWhen,
    ref CodeWriter.PendingJumps jumps,
) {
    if (condition.truth == truthOf(jumpWhen))
        reading.addPending(jumps, reading.jump);
}


// Whether an operand of `kind`, which is `andAnd` or `orOr`, decides the value
// alone when it is true. If not, it does so when it is false.
package bool decidingValueOf(in Node.Kind kind) @safe @nogc nothrow pure
in (kind == Node.Kind.andAnd || kind == Node.Kind.orOr)
{
    return kind == Node.Kind.orOr;
}


// The state before the operands of `&&` or `||`, to take back the left one.
package struct LogicalStart(Reading) {
    private Reading.Mark _code;
    // The jumps that the left operand adds to.
    private CodeWriter.PendingJumps _jumps;
}


package LogicalStart!Reading logicalStart(Reading)(
    ref Reading reading,
    in CodeWriter.PendingJumps jumps = CodeWriter.PendingJumps.init,
) {
    return LogicalStart!Reading(reading.mark, jumps);
}


private Condition branchOnLogical(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in bool jumpWhen,
    ref CodeWriter.PendingJumps jumps,
) {
    if (reading.source.reads == Reads.whatDecides)
        return Condition.of(decided(reading, node));
    if (jumpWhen == decidingValueOf(reading.node(node).kind)) {
        const start = logicalStart(reading, jumps);
        const left = branchOnLeft(reading, node, jumps);
        return branchOnRight(
            reading,
            node,
            start,
            left,
            jumpWhen,
            jumps,
            jumps,
        );
    }

    // The left operand jumps over the right one when it decides.
    CodeWriter.PendingJumps skips;
    const start = logicalStart(reading);
    const left = branchOnLeft(reading, node, skips);
    const result =
        branchOnRight(reading, node, start, left, jumpWhen, skips, jumps);
    reading.resolveHere(skips);
    return result;
}


// The value of the `&&` or `||` at `node`, of which D does not read the
// operands after the one that decides. It folds each of the others at once.
private Value decided(Reading)(ref Reading reading, in NodeIndex node) {
    Value truthAt(in NodeIndex operandNode) {
        const value = conditionAt(reading, operandNode);
        checkCondition(reading, value);
        return castTo(reading, value, BasicType.bool_);
    }
    const deciding = decidingValueOf(reading.node(node).kind);
    // `auto`: a loop goes over it.
    auto chain = reading.leftChain(node);
    const first = chain.operand;
    // `auto`: each operand can change it.
    auto value = reading.readFolded(first, () => truthAt(first));
    foreach (each; chain) {
        if (reading.isInvalid)
            return Value.init;
        if (!value.isConstant)
            reading.notImplemented(node, "this expression at compile time");
        if (value.constant == deciding)
            break;
        const right = reading.parts!OperandParts(each).right;
        value = each == node
            ? truthAt(right)
            : reading.readFolded(right, () => truthAt(right));
    }
    return value;
}


// Reads the left operand of the `&&` or `||` at `node`. The code goes to
// `jumps` when that operand decides the value.
//
// The operands of a chain, as in `a && b && c`, all do the same, so this
// function goes over them and does not call itself for each.
package Condition branchOnLeft(Reading)(
    ref Reading reading,
    in NodeIndex node,
    ref CodeWriter.PendingJumps jumps,
) {
    const deciding = decidingValueOf(reading.node(node).kind);
    const start = logicalStart(reading, jumps);
    // `auto`: a loop goes over it.
    auto chain = reading.leftChain(node);
    // `auto`: each operand can change it.
    auto left = branchOn(reading, chain.operand, deciding, jumps);
    foreach (each; chain) {
        if (each == node)
            break;
        left = branchOnRight(
            reading,
            each,
            start,
            left,
            deciding,
            jumps,
            jumps,
        );
    }
    return left;
}


// Reads the right operand of the `&&` or `||` at `node`, as `branchOn` does.
// `left` is the left operand, whose code came after `start` and adds to
// `leftJumps`. Returns what D knows of the `&&` or `||`.
private Condition branchOnRight(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in LogicalStart!Reading start,
    in Condition left,
    in bool jumpWhen,
    ref CodeWriter.PendingJumps leftJumps,
    ref CodeWriter.PendingJumps jumps,
) {
    const deciding = decidingValueOf(reading.node(node).kind);
    const rightNode = reading.parts!OperandParts(node).right;
    Condition right;
    if (left.truth == truthOf(deciding))
        reading.readDropped({
            CodeWriter.PendingJumps unused;
            branchOn(reading, rightNode, jumpWhen, unused);
        });
    else
        right = branchOn(reading, rightNode, jumpWhen, jumps);
    const result = joined(reading, start, left, right, deciding, leftJumps);
    if (result.truth == Truth.unknown)
        jumpWhenKnown(reading, right, jumpWhen, jumps);
    return result;
}


// What D knows of a `&&` or `||` with the operands `left` and `right`, whose
// code is there. An operand that is `deciding` decides the value. When D drops
// the left operand, this takes back its code: it does so when the right one is
// a constant that decides and the left one has no side effect. A division is
// none, also when it fails. `leftJumps` has the jumps of the left operand.
package Condition joined(Reading)(
    ref Reading reading,
    in LogicalStart!Reading start,
    in Condition left,
    in Condition right,
    in bool deciding,
    ref CodeWriter.PendingJumps leftJumps,
) {
    if (left.truth == truthOf(deciding))
        return left;
    if (left.isConstant)
        return right;
    if (!right.isConstant)
        // D does not look for the truth of the two operands together.
        return Condition.init;
    if (right.truth != truthOf(deciding))
        return left;
    if (reading.hasEffectSince(start._code))
        return Condition(right.truth, /*isConstant*/ false);
    reading.discardSince(start._code);
    leftJumps = start._jumps;
    return right;
}


private Condition branchOnComparison(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in bool jumpWhen,
    ref CodeWriter.PendingJumps jumps,
) {
    import snakebite.backends.bytecode.vm: CompareKind;
    import snakebite.backends.bytecode.writer: mirrored;
    import std.algorithm.mutation: swap;

    const operator = reading.node(node).operator;
    // `auto`: a constant on the left goes to the right.
    auto operands = operandsOf(reading, node);
    if (reading.isInvalid)
        return Condition.init;
    const words = wordsOf(reading, node, operands);
    if (!words.isNull)
        operands = words.get;
    else if (!operands.areIntegers)
        return branchOnOthers(reading, node, operands, jumpWhen, jumps);
    else
        operands = unified(reading, operands, BoolOperands.kept);
    if (operands.areConstant)
        return Condition.of(foldedOperands(reading, operator, operands));

    // `auto`: as `operands`.
    auto comparison = comparisonOf(operator);
    if (operands.left.isConstant) {
        comparison = mirrored(comparison);
        swap(operands.left, operands.right);
    }
    const facts = operands.type.factsOf;
    const kind = facts.isUnsigned ? CompareKind.unsigned : CompareKind.signed;
    const left = operands.left.place;
    size_t branchTo(Right)(in Right right) {
        return reading.branchOnComparison(
            comparison,
            kind,
            jumpWhen,
            left,
            right,
            facts.size,
        );
    }
    const branch = operands.right.isConstant
        ? branchTo(reading.constantOf(operands.right))
        : branchTo(operands.right.place);
    reading.addPending(jumps, branch);
    return Condition.init;
}


// As `branchOn`, for a comparison of `operands` that are arrays or structs.
private Condition branchOnOthers(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Operands operands,
    in bool jumpWhen,
    ref CodeWriter.PendingJumps jumps,
) {
    const value = comparisonOfOthers(reading, node, operands);
    if (reading.isInvalid)
        return Condition.init;
    if (value.isConstant)
        return Condition.of(value);
    reading.addPending(
        jumps,
        reading.branch(jumpWhen, value.place, bool.sizeof),
    );
    return Condition.init;
}


// The value of `a && b` or `a || b`.
package Value logical(Reading)(ref Reading reading, in NodeIndex node) {
    if (reading.source.reads == Reads.whatDecides)
        return decided(reading, node);
    const deciding = decidingValueOf(reading.node(node).kind);
    const rightNode = reading.parts!OperandParts(node).right;
    const decided = Value.ofConstant(deciding, BasicType.bool_);
    const start = logicalStart(reading);

    // Its place has the value that the left operand decides, until the right
    // operand gives another one.
    const place = reading.temporary(BasicType.bool_);
    reading.store(decided, place);

    CodeWriter.PendingJumps end;
    const left = branchOnLeft(reading, node, end);
    // Reads the right operand, and converts it.
    Value rightValue() {
        const read = expression(reading, rightNode);
        // One that gives nothing makes the whole expression give nothing.
        if (!reading.isInvalid && !read.isUsable)
            reading.notImplemented(
                rightNode,
                "an operand of `&&` or `||` that has no value",
            );
        const value = asCondition(reading, read, rightNode);
        checkCondition(reading, value);
        // `auto`: D gives the result no qualifiers.
        auto result = castTo(reading, value, BasicType.bool_);
        result.type = Type(BasicType.bool_);
        return result;
    }
    Value right;
    if (left.truth == truthOf(deciding))
        reading.readDropped({ rightValue; });
    else
        right = rightValue;
    if (reading.isInvalid)
        return Value.init;
    if (left.isConstant)
        return left.truth == truthOf(deciding) ? decided : right;

    reading.store(right, place);
    const condition = joined(
        reading,
        start,
        left,
        Condition.of(right),
        deciding,
        end,
    );
    if (condition.isConstant)
        return decided;
    reading.resolveHere(end);
    // `auto`: it can get a range.
    auto result = Value
        .ofPlace(place, BasicType.bool_)
        .withTruth(condition.truth);
    if (condition.truth == truthOf(deciding))
        result.range = decided.range;
    else if (right.isConstant)
        // dmd takes the range of the left operand.
        result.range.isExact = false;
    return result;
}


package Value conditionalValue(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const parts = reading.parts!ConditionalParts(node);

    const start = reading.mark;
    CodeWriter.PendingJumps toSecond;
    const condition =
        branchOn(reading, parts.condition, /*jumpWhen*/ false, toSecond);
    if (condition.truth != Truth.unknown) {
        // dmd drops the condition, also when it has effects.
        reading.discardSince(start);
        return chosenArm(reading, condition.truth, parts);
    }

    const first = expression(reading, parts.first);
    const isNull = first.type.isAny(BasicType.null_);
    // An arm with no value has no place. Nor has `null`, whose type here
    // depends on the other arm.
    size_t place;
    const isInMemory = first.isUsable && isMemory(reading, first);
    if (isInMemory) {
        place = reading.reserveTemporary(TypeFacts.pointer);
        reading.loadAddress(place, reading.placeOf(first));
    } else if (first.isUsable && !isNull) {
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

    if (!first.isInteger || !second.isInteger) {
        if (Reading.hasCode && isNull)
            reading.notImplemented(node, "a `?:` with `null` arms");
        const arm = isInMemory
            ? Value.ofStorage(CodeWriter.placeBehind(place), first.type)
                .withFixedAddress(CodeWriter.placeBehind(place))
            : Value.ofPlace(place, first.type);
        // `auto`: it gets what the rules know of the address.
        auto value = asChoice(reading, arm, first, second, node);
        value.addressable = addressableOfBoth(first, second);
        if (isInMemory)
            reading.loadAddress(place, reading.placeOf(second));
        else
            reading.store(second, place);
        reading.resolveHere(afterFirst);
        return value;
    }

    const resultType =
        commonTypeOfNumbers(*reading.elaboration, first.type, second.type);
    if (resultType.isNull)
        return reading.invalid;
    const type = resultType.get.basic;
    const isFirstInPlace = type.factsOf.size == first.basic.factsOf.size;
    // The type of the first arm is known only after the second one, so the
    // conversion of the first one comes after both.
    const resultPlace = isFirstInPlace ? place : reading.temporary(type);
    // `auto`: it gets what D knows of the arms.
    auto result = Value.ofPlace(resultPlace, type);
    result.isChoice = true;
    result.type = resultType.get;
    result.addressable = addressableOfBoth(first, second);
    result.assignment = assignmentOf(first, second, type);
    result.range = unionOf(castRange(first, type), castRange(second, type));
    const firstArm = armConversions(first, type);
    const secondArm = armConversions(second, type);
    result.conversions = Conversions(
        firstArm.asWritten & secondArm.asWritten,
        firstArm.folded & secondArm.folded,
        firstArm.folded & secondArm.folded,
    );
    reading.store(castTo(reading, second, type), resultPlace);
    if (isFirstInPlace) {
        reading.resolveHere(afterFirst);
        return result;
    }

    CodeWriter.PendingJumps end;
    reading.addPending(end, reading.jump);
    reading.resolveHere(afterFirst);
    const storedFirst = Value.ofPlace(place, first.basic);
    reading.store(castTo(reading, storedFirst, type), resultPlace);
    reading.resolveHere(end);
    return result;
}


// Whether a `?:` with the arm `first` gives the place of the arm, and not a
// copy of the value (`addressElem` of `e2ir.d`): what runs after it can change
// the value.
private bool isMemory(Reading)(ref Reading reading, in Value first) {
    const kind = reading.elaboration.kindOf(first.type);
    return kind.isAggregate || kind == TypeTable.Kind.staticArray;
}


// Whether D sees `?:` with the arms `first` and `second` and the type `type` as
// an assignment.
package Assignment assignmentOf(
    in Value first,
    in Value second,
    in BasicType type,
) @safe @nogc nothrow pure {
    import std.algorithm.comparison: max;

    return max(assignmentOfArm(first, type), assignmentOfArm(second, type));
}


// As above, when D always chooses the arm `chosen`.
package Assignment assignmentOfChosen(
    in Value chosen,
    in Value other,
    in BasicType type,
) @safe @nogc nothrow pure {
    const result = assignmentOfArm(chosen, type);
    return result == Assignment.none
            && assignmentOfArm(other, type) != Assignment.none
        ? Assignment.inDroppedArm
        : result;
}


// A cast to another type hides the assignment.
private Assignment assignmentOfArm(in Value arm, in BasicType type)
    @safe @nogc nothrow pure
{
    return arm.basic == type ? arm.assignment : Assignment.none;
}


// The value of `?:` when its condition has always the value `truth`.
private Value chosenArm(Reading)(
    ref Reading reading,
    in Truth truth,
    in ConditionalParts parts,
) {
    const takesFirst = truth == Truth.alwaysTrue;
    const chosen = reading.settled(
        expression(reading, takesFirst ? parts.first : parts.second),
    );
    Value other;
    const isOtherRefused = reading.readDropped({
        other = expression(reading, takesFirst ? parts.second : parts.first);
    });
    if (!chosen.isUsable || !other.isUsable)
        return Value.init;
    if (!chosen.isInteger || !other.isInteger) {
        const arm = chosen.reinterpreted(chosen.type);
        // `auto`: it gets what the rules know of the address.
        auto value = takesFirst
            ? asChoice(reading, arm, chosen, other, parts.first)
            : asChoice(reading, arm, other, chosen, parts.first);
        value.addressable = chosen.addressable.doubted;
        return value;
    }
    const type = commonTypeOfNumbers(
        *reading.elaboration,
        chosen.type,
        other.type,
    );
    if (type.isNull)
        return reading.invalid;
    // `auto`: it gets what D knows of the arms.
    auto result = castTo(reading, chosen, type.get.basic);
    const chosenConversions = conversionsOf(result);
    const otherConversions = armConversions(other, result.basic).asWritten;
    // D converts the expression as the chosen arm, and also to the types that
    // it converts both arms to. It folds the other arm to find these.
    const targets = chosenConversions.folded
        | (chosenConversions.operandFolded
            & (isOtherRefused ? otherConversions.doubted : otherConversions));
    result.isChoice = true;
    result.addressable = chosen.addressable.doubted;
    result.type = type.get;
    result.assignment = assignmentOfChosen(chosen, other, result.basic);
    result.conversions =
        Conversions(targets, targets, chosenConversions.folded);
    return result;
}


// Whether a `?:` with the arms `first` and `second` has an address.
private Addressable addressableOfBoth(in Value first, in Value second)
    @safe @nogc nothrow pure
{
    import std.algorithm.comparison: min;

    return min(first.addressable, second.addressable).doubted;
}


// `value` as the one of a `?:` at `node` with the arms `first` and `second`, of
// which at least one is not an integer.
private Value asChoice(Reading)(
    ref Reading reading,
    in Value value,
    in Value first,
    in Value second,
    in NodeIndex node,
) {
    if (first.type != second.type)
        return choiceOfTwoTypes(reading, first, second, node);
    // `auto`: it gets what the rules know of the elements.
    auto result = value.reinterpreted(first.type);
    if (first.points != Owner.other || second.points != Owner.other)
        result.points = Owner.unknown;
    return result;
}


// As `asChoice`, when the arms have two types.
private Value choiceOfTwoTypes(Reading)(
    ref Reading reading,
    in Value first,
    in Value second,
    in NodeIndex node,
) {
    if (Reading.hasCode)
        reading.notImplemented(
            node,
            "a `?:` with arms of two types that are not integers",
        );
    const type = commonTypeOf(
        *reading.elaboration,
        reading.source,
        node,
        armOf(*reading.elaboration, first),
        armOf(*reading.elaboration, second),
    );
    if (type.isNull)
        return reading.invalid;
    if (type.get.isAny(BasicType.void_))
        return Value.init;
    // `auto`: it gets what the rules do not know.
    auto result = Value.ofPlace(/*place*/ 0, type.get);
    // D looks at each arm when it converts the result to a narrower type.
    result.range.isExact = false;
    result.addressable = Addressable.unknown;
    result.points = Owner.unknown;
    return result;
}


// What D converts `arm` to when the `?:` has the type `type`.
private Conversions armConversions(in Value arm, in BasicType type)
    @safe @nogc nothrow pure
{
    if (arm.basic == type)
        return conversionsOf(arm);
    // `auto`: it gets what D knows of `arm`. No code reads it, so each place is
    // as good as another one.
    auto result = arm.isConstant
        ? Value.ofConstant(arm.constant, type)
        : Value.ofPlace(/*place*/ 0, type);
    if (!arm.isConstant)
        result.range = castRange(arm, type);
    result.isChoice = arm.isChoice;
    result.conversions = conversionsAfterCast(arm, result);
    return conversionsOf(result);
}
