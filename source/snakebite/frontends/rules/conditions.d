module snakebite.frontends.rules.conditions;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.failure.report: internalFailure;
import snakebite.frontends.rules.checking: stopAtTemplateIn;
import snakebite.frontends.rules.conversions:
    conversionsAfterCast, conversionsOf, enumTargetOfBoth, enumTargetOfOperand,
    isKeptBeside;
import snakebite.frontends.rules.commontypes:
    armOf, commonTypeOf, commonTypeOfNumbers;
import snakebite.frontends.rules.elaboration: Reads;
import snakebite.frontends.rules.expressions:
    anyOperand, castRange, castTo, expression;
import snakebite.frontends.rules.equality: comparisonOfOthers;
import snakebite.frontends.rules.floating:
    areFloating, checkZeroComparison, computedIn, floatingComparison,
    hasExcessAs, roundedArms, unifiedNumbers;
import snakebite.frontends.rules.lvalues: LastRead, lvalueOf;
import snakebite.frontends.rules.operators:
    BoolOperands, comparisonOf, foldedOperands, isComparison, isIdentity,
    Operands, operandsOf, unified, wordsOf;
import snakebite.frontends.rules.pointers: makeCondition;
import snakebite.frontends.rules.ranges: unionOf;
import snakebite.frontends.rules.reading: Wanted;
import snakebite.frontends.rules.types: commonType, factsOf;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value:
    Addressable, Assignment, assignmentOfBoth, assignmentWithDropped,
    Conversions, doubted, EnumTarget, isSeen, Owner, Truth, truthOf, Value;
import snakebite.frontends.rules.lifetimes: resultAtEnd;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, ConditionalParts, isFloating, Node, OperandParts;
import snakebite.language.traversal.expressionend: FullExpressionEnd;
import snakebite.native.value: TypeFacts;
import std.typecons: Nullable;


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
    // `auto`: it can get another value and another place.
    auto value = anyOperand(reading, node);
    makeCondition(reading, value, node);
    reading.settle(value);
    return value;
}


package Value negation(Reading)(ref Reading reading, in NodeIndex node) {
    const operand = reading.firstChild(node);
    const value = conditionAt(reading, operand);
    checkCondition(reading, value, operand);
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
    // It is the operand of a `!`, whose result is the condition.
    negation,
    // It is the right operand of a `&&` or a `||`. dmd looks for an assignment
    // in it at once, and again when the `&&` is the condition of a loop.
    right,
}


// Checks that `node`, the condition of a statement, is no assignment in the
// text. D refuses each one there, also one that it does not see as such later.
package void checkWritten(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.syntax.representation: Operator;

    const item = reading.node(node);
    if (item.kind == Node.Kind.comma)
        checkWritten(reading, reading.parts!OperandParts(node).right);
    else if (item.kind == Node.Kind.assign && item.operator == Operator.none)
        reading.invalid;
}


// Checks that D takes `value` as a condition.
package void checkCondition(Reading)(
    ref Reading reading,
    auto ref in Value value,
    in NodeIndex node,
    in ConditionOf place = ConditionOf.other,
) {
    const isOfLoop = place == ConditionOf.loop;
    final switch (value.assignment) with (Assignment) {
        case none:
            break;
        case inDroppedArm:
            if (!isOfLoop)
                reading.invalid;
            break;
        case belowCast, belowCastAndDropped:
            if (isOfLoop || place == ConditionOf.right)
                reading.notImplemented(
                    node,
                    "a cast of an assignment as a condition here",
                );
            if (value.assignment.isSeen)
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
        const result = reading.isConditional
            ? branchOnLogical(reading, node, jumpWhen, jumps)
            : branchOnFullExpression(reading, node, jumpWhen, jumps);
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

    // `auto`: the end of the full expression can change it.
    auto value = conditionAt(reading, node);
    if (reading.hasTemporaries && !reading.isConditional)
        value = place == ConditionOf.negation
            ? beforeBranch(reading, value, node)
            : resultAtEnd(
                reading,
                value,
                FullExpressionEnd.Position.condition,
                node,
            );
    checkCondition(reading, value, node, place);
    if (reading.isInvalid)
        return Condition.init;
    const condition = Condition.of(value);
    if (condition.truth == Truth.unknown) {
        const width = value.basic.factsOf.size;
        reading.addPending(jumps, reading.branch(jumpWhen, value.place, width));
    }
    return condition;
}


// `value` for a branch after a full expression that has values to destroy. They
// end before the branch, so they cannot change it.
private Value beforeBranch(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.lifetimes: endExpression;

    if (reading.isInvalid)
        return value;
    const result = value.isConstant ? value : reading.owned(value);
    endExpression(reading, reading.firstTemporary, node);
    return result;
}


private Condition branchOnNegation(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in bool jumpWhen,
    ref CodeWriter.PendingJumps jumps,
) {
    const operand = branchOn(
        reading,
        reading.firstChild(node),
        !jumpWhen,
        jumps,
        ConditionOf.negation,
    );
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
// truth, for a caller that does not use that truth.
package void jumpWhenKnown(Reading)(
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


// As `branchOnLogical`, for a full expression: the values that the left operand
// made end before the branch.
private Condition branchOnFullExpression(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in bool jumpWhen,
    ref CodeWriter.PendingJumps jumps,
) {
    import snakebite.frontends.rules.lifetimes: endExpression;

    scope conditional = reading.startConditional;
    CodeWriter.PendingJumps own;
    const result = branchOnLogical(reading, node, jumpWhen, own);
    if (reading.isInvalid)
        return Condition.init;
    if (!reading.hasTemporaries) {
        reading.addPending(jumps, own);
        return result;
    }
    if (result.truth != Truth.unknown) {
        reading.resolveHere(own);
        endExpression(reading, reading.firstTemporary, node);
        return result;
    }
    const place = reading.temporary(BasicType.bool_);
    reading.store(Value.ofConstant(!jumpWhen, BasicType.bool_), place);
    reading.writeAside(/*isReached*/ true, {
        reading.resolveHere(own);
        reading.store(Value.ofConstant(jumpWhen, BasicType.bool_), place);
    });
    endExpression(reading, reading.firstTemporary, node);
    reading.addPending(jumps, reading.branch(jumpWhen, place, bool.sizeof));
    return result;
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
        checkCondition(reading, value, operandNode);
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
    import snakebite.frontends.rules.constructors: joinRight;

    const deciding = decidingValueOf(reading.node(node).kind);
    const rightNode = reading.parts!OperandParts(node).right;
    const isRead = left.truth != truthOf(deciding);
    const before = reading.fieldsSet;
    Condition right;
    readRight(reading, left, deciding, {
        CodeWriter.PendingJumps unused;
        const read = branchOn(
            reading,
            rightNode,
            jumpWhen,
            isRead ? jumps : unused,
            ConditionOf.right,
        );
        if (isRead)
            right = read;
    });
    joinRight(reading, before, isRead);
    const result = joined(reading, start, left, right, deciding, leftJumps);
    if (result.truth == Truth.unknown)
        jumpWhenKnown(reading, right, jumpWhen, jumps);
    return result;
}


// Whether dmd ends what the right operand of a `&&` or a `||` makes at the end
// of the operand. `left` is the left one. When that is a constant that does not
// decide, the right one takes the place of the whole expression.
package bool isEndOfRight(in Condition left) @safe @nogc nothrow pure {
    return !left.isConstant;
}


// Reads, with `read`, the right operand of a `&&` or a `||` whose left operand
// is `left`. An operand that is `deciding` decides the value: the right one is
// then dropped.
package void readRight(Reading, Read)(
    ref Reading reading,
    in Condition left,
    in bool deciding,
    scope Read read,
) {
    if (left.truth == truthOf(deciding))
        reading.readDropped({ reading.readRightOperand(read); });
    else if (isEndOfRight(left))
        reading.readRightOperand(read);
    else
        read();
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
    const areFloating = operands.areFloating;
    if (!words.isNull)
        operands = words.get;
    else if (areFloating) {
        operands = unifiedNumbers(reading, operands);
        reading.unrounded = node;
        checkZeroComparison(reading, operator, operands);
    } else if (!operands.areIntegers)
        return branchOnOthers(
            reading,
            comparisonOfOthers(reading, node, operands),
            node,
            jumpWhen,
            jumps,
        );
    else
        operands = unified(reading, operands, BoolOperands.kept);
    if (areFloating && (operands.areConstant || operator.isIdentity))
        return branchOnOthers(
            reading,
            reading.settled(floatingComparison(reading, operator, operands)),
            node,
            jumpWhen,
            jumps,
        );
    if (operands.areConstant)
        return Condition.of(foldedOperands(reading, operator, operands));

    // `auto`: as `operands`.
    auto comparison = comparisonOf(operator);
    if (operands.left.isConstant) {
        comparison = mirrored(comparison);
        swap(operands.left, operands.right);
    }
    if (reading.hasTemporaries && !reading.isConditional) {
        // The values to destroy end after the second operand is kept.
        if (!operands.left.isConstant)
            operands.left = reading.owned(operands.left);
        operands.right = beforeBranch(reading, operands.right, node);
        if (reading.isInvalid)
            return Condition.init;
    }
    const facts = operands.type.factsOf;
    const integerKind =
        facts.isUnsigned ? CompareKind.unsigned : CompareKind.signed;
    const kind = areFloating ? CompareKind.floating : integerKind;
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


// As `branchOn`, for a comparison at `node` whose `value` no branch gives.
private Condition branchOnOthers(Reading)(
    ref Reading reading,
    Value value,
    in NodeIndex node,
    in bool jumpWhen,
    ref CodeWriter.PendingJumps jumps,
) {
    if (reading.hasTemporaries && !reading.isConditional)
        value = beforeBranch(reading, value, node);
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
    import snakebite.frontends.rules.constructors: joinRight;

    if (reading.source.reads == Reads.whatDecides)
        return decided(reading, node);
    scope conditional = reading.startConditional;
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
        // `auto`: it becomes a condition.
        auto value = expression(reading, rightNode);
        // One that gives nothing makes the whole expression give nothing.
        if (!reading.isInvalid && !value.isUsable)
            reading.notImplemented(
                rightNode,
                "an operand of `&&` or `||` that has no value",
            );
        makeCondition(reading, value, rightNode);
        if (isEndOfRight(left))
            value = resultAtEnd(
                reading,
                value,
                FullExpressionEnd.Position.logicalOperand,
                rightNode,
            );
        checkCondition(reading, value, rightNode, ConditionOf.right);
        // `auto`: D gives the result no qualifiers.
        auto result = castTo(reading, value, BasicType.bool_);
        result.type = Type(BasicType.bool_);
        return result;
    }
    const isRead = left.truth != truthOf(deciding);
    const before = reading.fieldsSet;
    Value right;
    readRight(reading, left, deciding, {
        const read = rightValue;
        if (isRead)
            right = read;
    });
    joinRight(reading, before, isRead);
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
    reading.addStackStore;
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


// `wanted` says where a new value of a struct goes.
package Value conditionalValue(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Wanted wanted,
) {
    import snakebite.frontends.rules.lifetimes: Arms;

    scope conditional = reading.startConditional;
    const parts = reading.parts!ConditionalParts(node);

    const start = reading.mark;
    const startOfCode = reading.position;
    CodeWriter.PendingJumps toSecond;
    const condition =
        branchOn(reading, parts.condition, /*jumpWhen*/ false, toSecond);
    if (!isKept(reading, parts, condition)) {
        // dmd drops the condition, also when it has effects.
        reading.discardSince(start);
        return chosenArm(reading, node, condition.truth, parts, wanted);
    }

    jumpWhenKnown(reading, condition, /*jumpWhen*/ false, toSecond);
    // `auto`: the arms change it.
    auto arms = Arms.at(reading, startOfCode);
    const value = valueOfArms(reading, node, parts, wanted, toSecond, arms);
    arms.end(reading);
    return value;
}


// Whether the `?:` with the parts `parts`, whose condition is `condition`, asks
// for the condition when the program runs.
package bool isKept(Reading)(
    ref Reading reading,
    in ConditionalParts parts,
    in Condition condition,
) {
    import snakebite.frontends.rules.lifetimes: isValueInArm;
    import snakebite.language.control.protection:
        ConditionFacts, isConditionKept;

    if (condition.truth == Truth.unknown)
        return true;
    return isConditionKept(ConditionFacts(
        isConstant: condition.isConstant,
        hasValueToEnd: !condition.isConstant && isValueInArm(reading, parts),
    ));
}


// The value of the `?:` at `node`, with the parts `parts`, whose condition is
// read. `toSecond` has the jumps to the second arm. `wanted` is as for
// `conditionalValue`.
private Value valueOfArms(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in ConditionalParts parts,
    in Wanted wanted,
    ref CodeWriter.PendingJumps toSecond,
    ref imported!"snakebite.frontends.rules.lifetimes".Arms arms,
) {
    import snakebite.frontends.rules.constructors: joinPaths;
    import snakebite.frontends.rules.downcasts: IsDowncast;
    import snakebite.frontends.rules.lifetimes: hasLifetime;
    import snakebite.frontends.rules.lvalues: canBeLvalue;
    import snakebite.frontends.rules.returns: IsConstructed, placeForNew;

    reading.addStackStore;
    const beforeArms = reading.fieldsSet;
    reading.wanted = wantedOfArm(wanted);
    const first = expression(reading, parts.first);
    const canFirstBeLvalue = canBeLvalue(reading, first, parts.first);
    const lastOfFirst = reading.lastRead;
    const isNull = first.type.isAny(BasicType.null_);
    // An arm with no value has no place. Nor has `null`, whose type here
    // depends on the other arm.
    size_t place;
    if (hasLifetime(reading, first.type))
        reading.notImplemented(node, conditionalOfLives);
    const isInPlace = wantedOfArm(wanted) != Wanted.init && first.isUsable
        && reading.elaboration.kindOf(first.type).isAggregate;
    const isInMemory =
        !isInPlace && first.isUsable && isMemory(reading, first);
    if (isInPlace) {
        place = first.isNew
            ? first.place
            : placeForNew(reading, wanted, first.type, IsConstructed.no);
        storeBuilt(reading, first, place);
    } else if (isInMemory) {
        place = reading.reserveTemporary(TypeFacts.pointer);
        reading.storeAddress(first, place);
    } else if (first.isUsable && !isNull) {
        place = reading.temporary(first.type);
        reading.store(first, place);
    }
    CodeWriter.PendingJumps afterFirst;
    reading.addPending(afterFirst, reading.jump);
    reading.resolveHere(toSecond);
    arms.startSecond(reading);
    const setInFirst = reading.fieldsSet;
    reading.fieldsSet = beforeArms;
    if (isInPlace)
        reading.wanted = Wanted(Wanted.Taker.field, place);
    // `auto`: a result can get a place.
    auto second = expression(reading, parts.second);
    joinPaths(reading, setInFirst);
    if (reading.isInvalid)
        return Value.init;
    reading.settle(second);
    arms.endSecond(reading);
    const canBothBeLvalues =
        canFirstBeLvalue && canBeLvalue(reading, second, parts.second);
    // Only an expression with values to destroy asks for the place.
    const isPlaceNeeded = canBothBeLvalues && reading.hasTemporaries;
    if (isPlaceNeeded)
        noteChoice(
            reading,
            node,
            lvalueOf(reading, first, parts.first, lastOfFirst),
            lvalueOf(reading, second, parts.second, reading.lastRead),
            afterFirst,
        );
    else if (canBothBeLvalues)
        reading.lastRead.unknownChoice = node;
    if (!first.isUsable || !second.isUsable) {
        reading.drop(second);
        reading.resolveHere(afterFirst);
        return Value.init;
    }

    stopAtAssignmentOfTwoTypes(reading, first, second, node);
    if (first.type != second.type && Operands(first, second).areFloating) {
        const common = commonType(first.basic, second.basic);
        const both = storedArms(
            reading,
            first,
            second,
            common,
            place,
            afterFirst,
        );
        // `auto`: it gets what the rules know of the arms.
        auto value = Value.ofPlace(both, common);
        value.rounded = roundedArms(reading, first, second, common, node);
        value.assignment = assignmentOf(first, second, common);
        value.hasExcess = hasExcessAs(first, common)
            || hasExcessAs(second, common);
        value.computed = computedIn(common);
        return value;
    }
    if (!first.isInteger || !second.isInteger) {
        if (Reading.hasCode && isNull)
            reading.notImplemented(node, "a `?:` with `null` arms");
        // `auto`: each kind of place has its own value.
        auto arm = Value.ofPlace(place, first.type);
        if (isInPlace)
            arm = Value.ofNew(place, first.type);
        else if (isInMemory) {
            const inMemory = CodeWriter.placeBehind(place);
            arm = Value
                .ofStorage(inMemory, first.type)
                .withFixedAddress(inMemory);
        }
        // `auto`: it gets what the rules know of the address.
        auto value = asChoice(reading, arm, first, second, node);
        value.addressable = addressableOfBoth(first, second);
        const isDowncast = first.isDowncast != IsDowncast.no
            || second.isDowncast != IsDowncast.no;
        value.isDowncast = isDowncast ? IsDowncast.inArm : IsDowncast.no;
        value.assignment = first.assignment.assignmentOfBoth(second.assignment);
        value.rounded =
            roundedArms(reading, first, second, first.basic, node);
        value.hasExcess = first.hasExcess || second.hasExcess;
        value.computed = first.computed > second.computed
            ? first.computed
            : second.computed;
        if (isInPlace)
            storeBuilt(reading, second, place);
        else if (isInMemory)
            reading.storeAddress(second, place);
        else
            reading.store(second, place);
        reading.resolveHere(afterFirst);
        if (isInMemory && reading.lastRead.choiceOfPlaces == node)
            reading.placeOfChoice = value;
        return value;
    }

    const resultType = commonTypeOfNumbers(first.type, second.type);
    if (resultType.isNull)
        return reading.invalid;
    const type = resultType.get.basicOfValues;
    const resultPlace = storedArms(
        reading,
        first,
        second,
        type,
        place,
        afterFirst,
    );
    // `auto`: it gets what D knows of the arms.
    auto result = Value.ofPlace(resultPlace, type);
    result.isChoice = true;
    result.type = resultType.get;
    // Two arms of two types give a new value.
    if (first.type == second.type)
        result.addressable = addressableOfBoth(first, second);
    result.rounded = roundedArms(reading, first, second, type, node);
    result.assignment = assignmentOf(first, second, type);
    result.range = unionOf(castRange(first, type), castRange(second, type));
    const firstArm = armConversions(first, type);
    const secondArm = armConversions(second, type);
    result.conversions = Conversions(
        firstArm.asWritten & secondArm.asWritten,
        firstArm.folded & secondArm.folded,
        firstArm.folded & secondArm.folded,
        resultType.get.isBasic
            ? enumTargetOfBoth(
                enumOfArm(first, second, type),
                enumOfArm(second, first, type),
            )
            : enumTargetOfBoth(
                first.conversions.enum_,
                second.conversions.enum_,
            ),
    );
    return result;
}


// Notes the place of the `?:` at `node` if both arms have one: `first` and
// `second`, or null for an arm that is no place. The jumps `afterFirst` come
// from the first arm, and the code of the second one is the last one.
private void noteChoice(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Nullable!Value first,
    in Nullable!Value second,
    ref CodeWriter.PendingJumps afterFirst,
) {
    if (first.isNull || second.isNull)
        return;
    const isKnown = first.get.isUsable && second.get.isUsable
        && first.get.isInteger && first.get.type == second.get.type;
    reading.lastRead.choiceOfPlaces = node;
    reading.placeOfChoice = isKnown
        ? placeOfArms(reading, first.get, second.get, afterFirst)
        : Value.init;
}


// The place of the arm of a `?:` that the program takes. The arms `first` and
// `second` have one type, the code of the second one is the last one, and the
// jumps `afterFirst` come from the first one.
private Value placeOfArms(Reading)(
    ref Reading reading,
    in Value first,
    in Value second,
    ref CodeWriter.PendingJumps afterFirst,
) {
    const address = reading.reserveTemporary(TypeFacts.pointer);
    reading.storeAddress(second, address);
    reading.writeAside(/*isReached*/ true, {
        reading.resolveHere(afterFirst);
        reading.storeAddress(first, address);
        reading.addPending(afterFirst, reading.jump);
    });
    const place = CodeWriter.placeBehind(address);
    return Value.ofStorage(place, first.type).withFixedAddress(place);
}


// Stores the arm `second` of a `?:`, whose code is the last one, as a value of
// `type`. The arm `first` is at `place`, and the jumps `afterFirst` come from
// it. The result is the place of the value of both.
private size_t storedArms(Reading)(
    ref Reading reading,
    in Value first,
    in Value second,
    in BasicType type,
    in size_t place,
    ref CodeWriter.PendingJumps afterFirst,
) {
    const isFirstInPlace = type.factsOf.size == first.basic.factsOf.size
        && type.isFloating == first.basic.isFloating;
    // The type of the first arm is known only after the second one, so the
    // conversion of the first one comes after both.
    const resultPlace = isFirstInPlace ? place : reading.temporary(type);
    reading.store(castTo(reading, second, type), resultPlace);
    if (isFirstInPlace) {
        reading.resolveHere(afterFirst);
        return resultPlace;
    }

    CodeWriter.PendingJumps end;
    reading.addPending(end, reading.jump);
    reading.resolveHere(afterFirst);
    // D does not round a constant to the type of the arm first.
    // `auto`: it keeps what the rules know of its bits.
    auto storedFirst = first.isConstant
        ? first.reinterpreted(first.type)
        : Value.ofPlace(place, first.basic);
    storedFirst.hasExcess = first.hasExcess;
    reading.store(castTo(reading, storedFirst, type), resultPlace);
    reading.resolveHere(end);
    return resultPlace;
}


// Whether a `?:` with the arm `first` gives the place of the arm, and not a
// copy of the value (`addressElem` of `e2ir.d`): what runs after it can change
// the value.
private bool isMemory(Reading)(ref Reading reading, in Value first) {
    const kind = reading.elaboration.kindOf(first.type);
    return kind.isAggregate || kind == TypeTable.Kind.staticArray;
}


// Builds `value`, an arm of a `?:`, at `place` if it is not there.
private void storeBuilt(Reading)(
    ref Reading reading,
    in Value value,
    in size_t place,
) {
    import snakebite.frontends.rules.returns: builtAt;

    const made = builtAt(reading, value, place);
    if (!made.isAt(place))
        reading.store(made, place);
}


// Where the value of an arm of a `?:` goes whose own value goes where `wanted`
// says. dmd gives the arms the place only when a variable or a field gets its
// first value.
private Wanted wantedOfArm(in Wanted wanted) @safe @nogc nothrow pure {
    final switch (wanted.taker) with (Wanted.Taker) {
        case field, variable, returnedVariable:
            return wanted;
        case unknown, part, caller, allocated:
            return Wanted.init;
    }
}


// Whether D sees `?:` with the arms `first` and `second` and the type `type` as
// an assignment.
package Assignment assignmentOf(
    in ref Value first,
    in ref Value second,
    in BasicType type,
) @safe @nogc nothrow pure {
    return assignmentOfArm(first, type)
        .assignmentOfBoth(assignmentOfArm(second, type));
}


// As above, when D always chooses the arm `chosen`.
package Assignment assignmentOfChosen(
    in ref Value chosen,
    in ref Value other,
    in BasicType type,
) @safe @nogc nothrow pure {
    return assignmentOfArm(chosen, type)
        .assignmentWithDropped(assignmentOfArm(other, type));
}


// A cast to another type hides the assignment.
private Assignment assignmentOfArm(in ref Value arm, in BasicType type)
    @safe @nogc nothrow pure
{
    return arm.basic == type ? arm.assignment : Assignment.none;
}


// Stops at a `?:` whose arms have two types when one is an assignment and D
// possibly casts it, so that D does not see the assignment. That is the case
// for an arm with qualifiers or of an enum, and for one beside such an arm.
package void stopAtAssignmentOfTwoTypes(Reading)(
    ref Reading reading,
    in ref Value first,
    in ref Value second,
    in NodeIndex node,
) {
    if (first.type == second.type)
        return;
    const isPlain = first.basic != second.basic
        && first.type == Type(first.basic)
        && second.type == Type(second.basic);
    const isAssignment = first.assignment != Assignment.none
        || second.assignment != Assignment.none;
    if (isAssignment && !isPlain)
        reading.notImplemented(
            node,
            "a `?:` with an assignment and arms of two types",
        );
}


private enum conditionalOfLives =
    "a `?:` of values that have a destructor or a postblit";


// The value of the `?:` at `node` when its condition has always the value
// `truth`.
private Value chosenArm(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Truth truth,
    in ConditionalParts parts,
    in Wanted wanted,
) {
    import snakebite.frontends.rules.constructors: joinPaths;
    import snakebite.frontends.rules.lifetimes: hasLifetime;
    import snakebite.frontends.rules.lvalues: canBeLvalue;

    const takesFirst = truth == Truth.alwaysTrue;
    const beforeArms = reading.fieldsSet;
    // The arm takes the place of the expression in a `return`.
    const isReturned = wanted.taker == Wanted.Taker.caller;
    reading.wanted = isReturned ? wanted : wantedOfArm(wanted);
    const chosenNode = takesFirst ? parts.first : parts.second;
    // `auto`: it can get a place that stays.
    auto chosen = expression(reading, chosenNode);
    reading.settle(chosen);
    const lastOfChosen = reading.lastRead;
    const setInChosen = reading.fieldsSet;
    // `auto`: the expression can be the same slice.
    auto slice = reading.fixedSlice;
    reading.fieldsSet = beforeArms;
    Value other;
    const isOtherRefused = reading.readDropped({
        other = expression(reading, takesFirst ? parts.second : parts.first);
    });
    joinPaths(reading, setInChosen);
    if (slice.node == chosenNode) {
        slice.node = node;
        reading.fixedSlice = slice;
    }
    if (!chosen.isUsable || !other.isUsable)
        return Value.init;
    if (reading.hasTemporaries)
        noteChosen(reading, node, chosen, chosenNode, other, lastOfChosen);
    else if (Reading.hasCode && canBeLvalue(reading, chosen, chosenNode))
        reading.lastRead.unknownChoice = node;
    stopAtAssignmentOfTwoTypes(reading, chosen, other, parts.first);
    const isUnified =
        chosen.type != other.type && Operands(chosen, other).areFloating;
    if (isUnified && isOtherRefused)
        reading.notImplemented(
            parts.first,
            "a dropped arm that dmd can refuse when it converts it",
        );
    if (isUnified) {
        const common = commonType(chosen.basic, other.basic);
        // The folded expression has the type of the arm, as in `enumOfChosen`.
        if (!chosen.type.isBasic && chosen.basic == common)
            reading.notImplemented(
                parts.first,
                "a `?:` of an enum with values that are no integers",
            );
        // A `const double` becomes a `double` and keeps its assignment status.
        auto value = castTo(reading, chosen, common).reinterpreted(Type(common));
        value.assignment = assignmentOfChosen(chosen, other, common);
        return value;
    }
    if (!chosen.isInteger || !other.isInteger) {
        if (hasLifetime(reading, chosen.type)
                || hasLifetime(reading, other.type))
            reading.notImplemented(parts.first, conditionalOfLives);
        // dmd still knows the value of the arm after the conversion.
        if (chosen.isConstant && chosen.type != other.type)
            reading.notImplemented(
                chosenNode,
                "a constant arm of a `?:` with arms of two types",
            );
        const arm = chosen.reinterpreted(chosen.type);
        // `auto`: it gets what the rules know of the address.
        auto value = takesFirst
            ? asChoice(reading, arm, chosen, other, parts.first)
            : asChoice(reading, arm, other, chosen, parts.first);
        value.addressable = chosen.addressable.doubted;
        value.assignment =
            chosen.assignment.assignmentWithDropped(other.assignment);
        return value;
    }
    const type = commonTypeOfNumbers(chosen.type, other.type);
    if (type.isNull)
        return reading.invalid;
    // `auto`: it gets what D knows of the arms.
    auto result = castTo(reading, chosen, type.get.basicOfValues);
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
    result.conversions.enum_ = enumOfChosen(chosen, other, result);
    return result;
}


// As `noteChoice`, when D always chooses the arm `chosen`, at `chosenNode`. The
// arm is then all of the expression for dmd. `last` is as for `lvalueOf`.
private void noteChosen(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in ref Value chosen,
    in NodeIndex chosenNode,
    in ref Value other,
    in LastRead last,
) {
    const lvalue = lvalueOf(reading, chosen, chosenNode, last);
    if (lvalue.isNull)
        return;
    reading.lastRead.choiceOfPlaces = node;
    reading.placeOfChoice =
        chosen.type == other.type ? lvalue.get : Value.init;
}


// The enum that D converts the `?:` with the value `result` to, when it always
// chooses the arm `chosen`.
private EnumTarget enumOfChosen(
    in ref Value chosen,
    in ref Value other,
    in ref Value result,
) @safe @nogc nothrow pure {
    const folded = chosen.foldedType;
    if (folded == result.type)
        return chosen.conversions.enum_;
    if (!folded.isBasic && isArmKept(chosen, other, result.basic))
        return EnumTarget(folded, EnumTarget.Match.folded);
    const own = enumOfArm(chosen, other, result.basic);
    if (!chosen.isConstant)
        return own;
    // dmd folds the arm to a number, and then looks at the arms themselves.
    return enumTargetOfBoth(
        own.with_(EnumTarget.Match.undecided),
        enumOfArm(other, chosen, result.basic),
    );
}


// The enum that D converts the arm `arm` of a `?:` of the type `type` to, when
// `other` is the other arm.
private EnumTarget enumOfArm(
    in ref Value arm,
    in ref Value other,
    in BasicType type,
) @safe @nogc nothrow pure {
    return enumTargetOfOperand(arm, type, isArmKept(arm, other, type));
}


// Whether dmd leaves the arm `arm` of a `?:` of the type `type` as it is, when
// `other` is the other arm. It promotes no arm when both have one basic type.
package bool isArmKept(in ref Value arm, in ref Value other, in BasicType type)
    @safe @nogc nothrow pure
{
    if (arm.basic != type)
        return false;
    if (arm.basic != other.basic)
        return isKeptBeside(arm.type, other.type);
    return arm.type.qualifiers == other.type.qualifiers
        || arm.type.unqualified == other.type.unqualified;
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
    auto ref in Value value,
    auto ref in Value first,
    auto ref in Value second,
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
// It is seldom needed, so its code stays out of its caller.
pragma(inline, false)
private Value choiceOfTwoTypes(Reading)(
    ref Reading reading,
    in Value first,
    in Value second,
    in NodeIndex node,
) {
    const isAssignment = first.assignment != Assignment.none
        || second.assignment != Assignment.none;
    if (Reading.hasCode || isAssignment)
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
private Conversions armConversions(in ref Value arm, in BasicType type)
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
