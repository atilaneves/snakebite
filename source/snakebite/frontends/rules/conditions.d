module snakebite.frontends.rules.conditions;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.failure.report: internalFailure;
import snakebite.frontends.rules.checking: stopAtTemplateIn;
import snakebite.frontends.rules.conversions:
    conversionsAfterCast, conversionsOf, enumTargetOfBoth, enumTargetOfOperand,
    isKeptBeside;
import snakebite.frontends.rules.commontypes:
    armOf, CommonType, commonTypeOfNumbers, commonTypeWithArms;
import snakebite.frontends.rules.elaboration: Reads;
import snakebite.frontends.rules.expressions:
    AllowsNoreturn, anyOperand, castRange, castTo, expression,
    implicitlyConverted;
import snakebite.frontends.rules.equality: comparisonOfOthers;
import snakebite.frontends.rules.floating:
    areFloating, checkZeroComparison, computedIn, floatingComparison,
    hasExcessAs, roundedArms, unifiedNumbers;
import snakebite.frontends.rules.operators:
    BoolOperands, comparisonOf, foldedOperands, isComparison, isIdentity,
    Operands, operandsOf, resultOfAll, unified, wordsOf;
import snakebite.frontends.rules.pointers: makeCondition;
import snakebite.frontends.rules.ranges: unionOf;
import snakebite.frontends.rules.reading: Wanted;
import snakebite.frontends.rules.types: commonType, factsOf;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value:
    Addressable, Assignment, assignmentOfBoth, assignmentWithDropped,
    Conversions, doubted, EnumTarget, hasKnownAddress, isSeen, Owner, Truth,
    truthOf, Value;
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
    // The type of a condition that never produces a value.
    package Nullable!Type unreachableType;

    package static Condition of(in Value value) @safe @nogc nothrow pure {
        const type = value.isUnreachable
            ? Nullable!Type(value.type)
            : Nullable!Type.init;
        return Condition(value.truth, value.isConstant, type);
    }
}


// D checks the right operand but preserves a left operand of type `noreturn`.
package Value unreachableLogical(Reading)(
    ref Reading reading,
    in Condition left,
    in NodeIndex rightNode,
) {
    bool rightIsVoid;
    reading.readDropped({
        // `auto`: D converts the operand to a condition unless it has no value.
        auto right = expression(reading, rightNode);
        rightIsVoid = right.type.isAny(BasicType.void_);
        if (!rightIsVoid) {
            right = right.withoutStorage;
            makeCondition(reading, right, rightNode);
            checkCondition(reading, right, rightNode, ConditionOf.right);
        }
    });
    if (left.unreachableType.get.isAny(BasicType.noreturn_))
        return Value.unreachable;
    const type = rightIsVoid ? BasicType.void_ : BasicType.bool_;
    return Value.unreachable(Type(type));
}


// The value of the condition at `node` as an integer, whose place stays when
// more code is written.
package Value conditionAt(Reading)(ref Reading reading, in NodeIndex node) {
    // `auto`: it can get another value and another place.
    auto value = anyOperand(reading, node, AllowsNoreturn.yes);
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
    if (value.isUnreachable)
        return Value.unreachable(Type(BasicType.bool_));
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
        scope conditional = reading.startConditional;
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

    // `auto`: the end of the full expression can change it.
    auto value = conditionAt(reading, node);
    if (!value.isUnreachable && reading.hasTemporaries && !reading.isConditional)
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
    if (!value.isUnreachable && condition.truth == Truth.unknown) {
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
    if (!operand.unreachableType.isNull)
        return Condition.of(Value.unreachable(Type(BasicType.bool_)));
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
    if (!left.unreachableType.isNull)
        return Condition.of(unreachableLogical(reading, left, rightNode));
    const isRead = left.truth != truthOf(deciding);
    const before = reading.fieldsSet;
    Condition right;
    if (!isRead)
        reading.readDropped({
            CodeWriter.PendingJumps unused;
            branchOn(
                reading,
                rightNode,
                jumpWhen,
                unused,
                ConditionOf.right,
            );
        });
    else
        right = branchOn(
            reading,
            rightNode,
            jumpWhen,
            jumps,
            ConditionOf.right,
        );
    joinRight(reading, before, isRead);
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
    if (left.isConstant) {
        if (!right.unreachableType.isNull)
            return Condition.of(Value.unreachable(Type(BasicType.bool_)));
        return right;
    }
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
    if (operands.isUnreachable)
        return Condition.of(resultOfAll(reading, node, operands));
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
    if (!left.unreachableType.isNull)
        return unreachableLogical(reading, left, rightNode);
    // Reads the right operand, and converts it.
    Value rightValue() {
        // `auto`: it becomes a condition.
        auto value = expression(reading, rightNode);
        // One that gives nothing makes the whole expression give nothing.
        if (!reading.isInvalid && !value.isUsable && !value.isUnreachable)
            reading.notImplemented(
                rightNode,
                "an operand of `&&` or `||` that has no value",
            );
        makeCondition(reading, value, rightNode);
        checkCondition(reading, value, rightNode, ConditionOf.right);
        if (value.isUnreachable)
            return implicitlyConverted(
                reading, value, Type(BasicType.bool_), rightNode,
            );
        // `auto`: D gives the result no qualifiers.
        auto result = castTo(reading, value, BasicType.bool_);
        result.type = Type(BasicType.bool_);
        return result;
    }
    const isRead = left.truth != truthOf(deciding);
    const before = reading.fieldsSet;
    Value right;
    if (!isRead)
        reading.readDropped({ rightValue; });
    else
        right = rightValue;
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
    import snakebite.frontends.rules.constructors: joinPaths;
    import snakebite.frontends.rules.downcasts: IsDowncast;
    import snakebite.frontends.rules.lifetimes: hasLifetime;
    import snakebite.frontends.rules.returns: IsConstructed, placeForNew;
    import snakebite.frontends.rules.value: joinOwners = joined;

    scope conditional = reading.startConditional;
    const parts = reading.parts!ConditionalParts(node);

    const start = reading.mark;
    CodeWriter.PendingJumps toSecond;
    const condition =
        branchOn(reading, parts.condition, /*jumpWhen*/ false, toSecond);
    if (condition.truth != Truth.unknown) {
        // dmd drops the condition, also when it has effects.
        reading.discardSince(start);
        return chosenArm(reading, node, condition.truth, parts, wanted);
    }

    const takesAddress = node == reading.addressed;
    reading.addStackStore;
    const beforeArms = reading.fieldsSet;
    reading.wanted = wantedOfArm(wanted);
    // `auto`: the result of the first arm can get a place.
    auto first = conditionalArm(reading, parts.first, takesAddress);
    const hasFirstLifetime = first.isUsable && hasLifetime(reading, first.type);
    const isInPlace = !takesAddress && !hasFirstLifetime
        && wantedOfArm(wanted) != Wanted.init && first.isUsable
        && reading.elaboration.kindOf(first.type).isAggregate;
    size_t place;
    if (isInPlace) {
        place = first.isNew
            ? first.place
            : placeForNew(reading, wanted, first.type, IsConstructed.no);
        storeBuilt(reading, first, place);
    } else
        reading.settle(first);
    CodeWriter.PendingJumps afterFirst;
    if (!first.isUnreachable)
        reading.addPending(afterFirst, reading.jump);
    reading.resolveHere(toSecond);
    const setInFirst = reading.fieldsSet;
    reading.fieldsSet = beforeArms;
    reading.wanted = isInPlace
        ? Wanted(Wanted.Taker.field, place)
        : wantedOfArm(wanted);
    const second = conditionalArm(reading, parts.second, takesAddress);
    joinPaths(reading, setInFirst);
    if (reading.isInvalid)
        return Value.init;

    const storage = storageOfArms(reading, node, first, second, takesAddress);
    const keepsPlace = !storage.isNull && storage.get._addressable.hasKnownAddress;
    if (keepsPlace && !isInPlace) {
        // `auto`: both arms give facts about the selected place.
        auto result = placeOfArms(
            reading,
            first,
            second,
            storage.get._common.type,
            afterFirst,
        );
        result.addressable = storage.get._addressable;
        result.points = joinOwners(first.points, second.points);
        if (!takesAddress)
            result.assignment = assignmentOfChoice(
                reading,
                first,
                second,
                storage.get._common,
                Truth.unknown,
            );
        if (first.isInteger && second.isInteger)
            readNumberOfArms(reading, result, first, second, node);
        return result;
    }
    if (takesAddress)
        return reading.invalid;
    if (first.isUnreachable || second.isUnreachable) {
        reading.resolveHere(afterFirst);
        const firstValue = isInPlace ? Value.ofNew(place, first.type) : first;
        const selected = first.isUnreachable ? second : firstValue;
        const other = first.isUnreachable ? first : second;
        // `auto`: the arm that cannot finish still contributes its range.
        auto result = valueOfSelectedArm(
            reading,
            selected,
            other,
            node,
            storage,
            Truth.unknown,
        );
        if (!reading.isInvalid && first.isInteger && second.isInteger)
            readNumberOfArms(reading, result, first, second, node);
        return result;
    }
    if (!first.isUsable || !second.isUsable) {
        reading.drop(second);
        reading.resolveHere(afterFirst);
        return Value.init;
    }
    if (hasFirstLifetime || hasLifetime(reading, second.type))
        reading.notImplemented(node, conditionalOfLives);

    if (storage.isNull)
        stopAtAssignmentOfTwoTypes(reading, first, second, node);
    if (first.type != second.type && Operands(first, second).areFloating) {
        const common = commonType(first.basic, second.basic);
        const both = storedArms(
            reading,
            first,
            second,
            common,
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
        const isMemoryValue = !isInPlace && isMemory(reading, first);
        const hasNull = first.type.isAny(BasicType.null_)
            || second.type.isAny(BasicType.null_);
        const converts = hasNull || (!storage.isNull && !keepsPlace);
        // `auto`: an arm can need the type of the result for its conversion.
        auto type = Nullable!Type(first.type);
        if (hasNull)
            type = typeOfConditionalArms(reading, first, second, node);
        else if (converts)
            type = storage.get._common.type;
        if (type.isNull)
            return reading.invalid;
        if (type.get.isAny(BasicType.null_)) {
            reading.resolveHere(afterFirst);
            return Value.ofInitial(type.get);
        }
        // `auto`: each kind of place has its own value.
        auto arm = Value.init;
        if (isInPlace) {
            storeBuilt(reading, second, place);
            reading.resolveHere(afterFirst);
            arm = Value.ofNew(place, type.get);
        } else if (isMemoryValue)
            arm = placeOfArms(reading, first, second, type.get, afterFirst);
        else {
            place = reading.temporary(type.get);
            const right = converts
                ? implicitlyConverted(reading, second, type.get, parts.second)
                : second;
            reading.store(right, place);
            finishFirst(reading, afterFirst, {
                const left = converts
                    ? implicitlyConverted(reading, first, type.get, parts.first)
                    : first;
                reading.store(left, place);
            });
            arm = Value.ofPlace(place, type.get);
        }
        // `auto`: it gets what the rules know of the address.
        auto value = converts
            ? arm
            : asChoice(reading, arm, first, second, node);
        if (converts) {
            value.addressable = Addressable.no;
            value.points = joinOwners(first.points, second.points);
        } else
            value.addressable = addressableOfBoth(first, second).doubted;
        const isDowncast = first.isDowncast != IsDowncast.no
            || second.isDowncast != IsDowncast.no;
        value.isDowncast = isDowncast ? IsDowncast.inArm : IsDowncast.no;
        value.assignment = storage.isNull
            ? first.assignment.assignmentOfBoth(second.assignment)
            : assignmentOfChoice(
                reading,
                first,
                second,
                storage.get._common,
                Truth.unknown,
            );
        value.rounded =
            roundedArms(reading, first, second, first.basic, node);
        value.hasExcess = first.hasExcess || second.hasExcess;
        value.computed = first.computed > second.computed
            ? first.computed
            : second.computed;
        return value;
    }

    const resultType = commonTypeOfNumbers(first.type, second.type);
    if (resultType.isNull)
        return reading.invalid;
    const type = resultType.get.basicOfValues;
    const placeOfResult = storedArms(reading, first, second, type, afterFirst);
    // `auto`: it gets what D knows of the arms.
    auto result = Value.ofPlace(placeOfResult, resultType.get);
    result.assignment = assignmentOf(first, second, type);
    readNumberOfArms(reading, result, first, second, node);
    return result;
}


// Gives the selected place or value the numeric facts from both arms.
private void readNumberOfArms(Reading)(
    ref Reading reading,
    ref Value result,
    in ref Value first,
    in ref Value second,
    in NodeIndex node,
) {
    const type = result.basic;
    result.isChoice = true;
    result.rounded = roundedArms(reading, first, second, type, node);
    result.range = unionOf(castRange(first, type), castRange(second, type));
    const firstArm = armConversions(first, type);
    const secondArm = armConversions(second, type);
    result.conversions = Conversions(
        firstArm.asWritten & secondArm.asWritten,
        firstArm.folded & secondArm.folded,
        firstArm.folded & secondArm.folded,
        result.type.isBasic
            ? enumTargetOfBoth(
                enumOfArm(first, second, type),
                enumOfArm(second, first, type),
            )
            : enumTargetOfBoth(
                first.conversions.enum_,
                second.conversions.enum_,
            ),
    );
}


// Writes the value on each path after the common type is known.
private size_t storedArms(Reading)(
    ref Reading reading,
    in Value first,
    in Value second,
    in BasicType type,
    ref CodeWriter.PendingJumps afterFirst,
) {
    const place = reading.temporary(type);
    reading.store(castTo(reading, second, type), place);
    finishFirst(reading, afterFirst, {
        reading.store(castTo(reading, first, type), place);
    });
    return place;
}


// Writes what only the first path needs once both arms are known.
private void finishFirst(Reading, Finish)(
    ref Reading reading,
    ref CodeWriter.PendingJumps afterFirst,
    scope Finish finish,
) {
    CodeWriter.PendingJumps end;
    reading.addPending(end, reading.jump);
    reading.resolveHere(afterFirst);
    finish();
    reading.resolveHere(end);
}


// Reads an arm as an operand of `&` when D takes the address of the choice.
private Value conditionalArm(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in bool takesAddress,
) {
    import snakebite.frontends.rules.entities: checkAddress;
    import snakebite.frontends.rules.mixins: unmixed;

    if (!takesAddress)
        return expression(reading, node);
    const previous = reading.addressed;
    const arm = unmixed(reading, node);
    reading.addressed = arm;
    scope(exit) reading.addressed = previous;
    const value = expression(reading, node);
    if (!reading.isInvalid && value.hasAddress)
        checkAddress(reading, arm, value, previous);
    return value;
}


// The place selected by an unfolded `?:`. Only paths that finish set a
// shared address. Static checks still use both arms.
private Value placeOfArms(Reading)(
    ref Reading reading,
    in Value first,
    in Value second,
    in Type type,
    ref CodeWriter.PendingJumps afterFirst,
) {
    Value result;
    if (first.isUnreachable || second.isUnreachable) {
        result = first.isUnreachable ? second : first;
        reading.resolveHere(afterFirst);
    } else {
        const address = reading.reserveTemporary(TypeFacts.pointer);
        reading.storeAddress(second, address);
        finishFirst(reading, afterFirst, { reading.storeAddress(first, address); });
        const place = CodeWriter.placeBehind(address);
        result = Value.ofStorage(place, type).withFixedAddress(place);
    }
    if (first.owner == Owner.function_ || second.owner == Owner.function_)
        result.owner = Owner.function_;
    else
        result.owner = first.owner == second.owner ? first.owner : Owner.unknown;
    result.type = type;
    return result.withoutName;
}


// The common type of arms with compatible storage, and whether each arm
// keeps its place through its conversion to that type.
private struct ArmStorage {
    private CommonType _common;
    private Addressable _addressable;
}


private Nullable!ArmStorage storageOfArms(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value first,
    in Value second,
    in bool takesAddress,
) {
    import snakebite.frontends.rules.entities: checkAddress;
    import snakebite.frontends.rules.typeconversions: withNoQualifiers;

    const addressable = addressableOfBoth(first, second);
    if (!addressable.hasKnownAddress) {
        if (takesAddress && addressable == Addressable.unknown) {
            const unknown = first.isAddressUnknown ? first : second;
            checkAddress(reading, node, unknown, node);
        }
        return Nullable!ArmStorage.init;
    }
    const firstType = withNoQualifiers(*reading.elaboration, first.type);
    const secondType = withNoQualifiers(*reading.elaboration, second.type);
    const sameShape = firstType == secondType;
    if (!sameShape && (!takesAddress
            || reading.elaboration.kindOf(firstType) != TypeTable.Kind.pointer
            || reading.elaboration.kindOf(secondType) != TypeTable.Kind.pointer))
        return Nullable!ArmStorage.init;
    const common = commonOfConditionalArms(reading, first, second, node);
    if (common.isNull)
        return Nullable!ArmStorage.init;
    const type = common.get.type;
    const join = common.get.pointerJoin;
    if (takesAddress && join == CommonType.PointerJoin.voidReferent)
        return Nullable!ArmStorage(ArmStorage(common.get, addressable));
    if (!sameShape
            || firstType != withNoQualifiers(*reading.elaboration, type))
        return Nullable!ArmStorage.init;
    const keeps = join == CommonType.PointerJoin.qualifiers
        || (keepsArmPlace(reading, first.type, type)
            && keepsArmPlace(reading, second.type, type));
    const result = keeps ? addressable : Addressable.no;
    return Nullable!ArmStorage(ArmStorage(common.get, result));
}


// DMD keeps a cast as an lvalue when it changes only the outer qualifiers.
// It also leaves an lvalue intact when it paints the whole type with const.
private bool keepsArmPlace(Reading)(
    ref Reading reading,
    in Type from,
    in Type to,
) {
    if (from.unqualified == to.unqualified)
        return true;
    const kind = reading.elaboration.kindOf(from);
    if (kind != TypeTable.Kind.pointer && kind != TypeTable.Kind.dynamicArray)
        // The caller has checked the shape of the storage. DMD also keeps
        // casts between static array places.
        return true;
    return paintsConst(reading, from, to);
}


private bool paintsConst(Reading)(ref Reading reading, in Type from, in Type to) {
    import snakebite.frontends.rules.typeconversions:
        conversionOf, isConstForm, Match;

    // `auto`: the qualifier and conversion rules change the type table.
    auto elaboration = reading.elaboration;
    return isConstForm(*elaboration, from, to)
        && conversionOf(*elaboration, from, to) == Match.qualifies;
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


// What D sees through the conversions to the common type. For a folded
// choice the selected arm is first, and the other arm is only checked.
package imported!"snakebite.frontends.rules.value".Assignment
assignmentOfChoice(Reading)(
    ref Reading reading,
    in ref imported!"snakebite.frontends.rules.value".Value first,
    in ref imported!"snakebite.frontends.rules.value".Value second,
    in imported!"snakebite.frontends.rules.commontypes".CommonType common,
    in imported!"snakebite.frontends.rules.value".Truth truth,
) {
    import snakebite.frontends.rules.expressions: assignmentAfterCast;

    if (first.assignment == Assignment.none
            && second.assignment == Assignment.none)
        return Assignment.none;
    const isFolded = truth != Truth.unknown;
    if (first.isNumber && second.isNumber) {
        const type = common.type.basicOfValues;
        return isFolded
            ? assignmentOfChosen(first, second, type)
            : assignmentOf(first, second, type);
    }
    const castsArms = common.pointerJoin == CommonType.PointerJoin.ordinary;
    const left = castsArms
        ? assignmentAfterCast(reading, first, common.type)
        : first.assignment;
    const right = castsArms
        ? assignmentAfterCast(reading, second, common.type)
        : second.assignment;
    return isFolded
        ? left.assignmentWithDropped(right)
        : left.assignmentOfBoth(right);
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

    const takesFirst = truth == Truth.alwaysTrue;
    const beforeArms = reading.fieldsSet;
    // The arm takes the place of the expression in a `return`.
    const isReturned = wanted.taker == Wanted.Taker.caller;
    reading.wanted = isReturned ? wanted : wantedOfArm(wanted);
    const takesAddress = node == reading.addressed;
    const chosenNode = takesFirst ? parts.first : parts.second;
    // `auto`: it can get a place that stays.
    auto chosen = conditionalArm(reading, chosenNode, takesAddress);
    reading.settle(chosen);
    const setInChosen = reading.fieldsSet;
    // `auto`: the expression can be the same slice.
    auto slice = reading.fixedSlice;
    reading.fieldsSet = beforeArms;
    Value other;
    const isOtherRefused = reading.readDropped({
        const otherNode = takesFirst ? parts.second : parts.first;
        other = conditionalArm(reading, otherNode, takesAddress);
    });
    joinPaths(reading, setInChosen);
    if (slice.node == chosenNode) {
        slice.node = node;
        reading.fixedSlice = slice;
    }
    const storage = takesFirst
        ? storageOfArms(reading, node, chosen, other, takesAddress)
        : storageOfArms(reading, node, other, chosen, takesAddress);
    if (!storage.isNull && storage.get._addressable.hasKnownAddress) {
        const type = storage.get._common.type;
        if (chosen.isConstant && chosen.isNumber && chosen.type != type
                && !paintsConst(reading, chosen.type, type))
            chosen.addressable = Addressable.untilFolded;
        if (!takesAddress)
            chosen.assignment = assignmentOfChoice(
                reading,
                chosen,
                other,
                storage.get._common,
                truth,
            );
        chosen.type = type;
        return chosen.withoutName;
    }
    if (takesAddress)
        return reading.invalid;
    if (!storage.isNull || chosen.isUnreachable || other.isUnreachable)
        return valueOfSelectedArm(reading, chosen, other, node, storage, truth);
    if (!chosen.isUsable || !other.isUsable)
        return Value.init;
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


// The result of a conditional with one selected arm. An arm that cannot
// produce a value still takes part in type selection.
private Value valueOfSelectedArm(Reading)(
    ref Reading reading,
    in Value selected,
    in Value other,
    in NodeIndex node,
    in Nullable!ArmStorage storage,
    in Truth truth,
) {
    const common = storage.isNull
        ? commonOfConditionalArms(reading, selected, other, node)
        : Nullable!CommonType(storage.get._common);
    if (common.isNull)
        return reading.invalid;
    const type = common.get.type;
    if (type.isAny(BasicType.void_)) {
        if (selected.isUnreachable)
            return Value.unreachable(type);
        reading.drop(selected);
        return Value.init;
    }
    // `auto`: the result cannot be used as an lvalue.
    auto value = implicitlyConverted(reading, selected, type, node);
    value.addressable = Addressable.no;
    value.assignment = assignmentOfChoice(
        reading,
        selected,
        other,
        common.get,
        truth,
    );
    return value.withoutName;
}


// The common type of two arms, with or without a result in a frame.
package Nullable!Type typeOfConditionalArms(Reading)(
    ref Reading reading,
    auto ref in Value first,
    auto ref in Value second,
    in NodeIndex node,
) {
    const common = commonOfConditionalArms(reading, first, second, node);
    return common.isNull ? Nullable!Type.init : Nullable!Type(common.get.type);
}


// The type of a choice and which pointer arms reach it without a cast.
package imported!"std.typecons".Nullable!(
    imported!"snakebite.frontends.rules.commontypes".CommonType,
) commonOfConditionalArms(Reading)(
    ref Reading reading,
    auto ref in imported!"snakebite.frontends.rules.value".Value first,
    auto ref in imported!"snakebite.frontends.rules.value".Value second,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
) {
    return commonTypeWithArms(
        *reading.elaboration,
        reading.source,
        node,
        armOf(*reading.elaboration, first),
        armOf(*reading.elaboration, second),
    );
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

    return min(first.addressable, second.addressable);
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
    const type = typeOfConditionalArms(reading, first, second, node);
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
