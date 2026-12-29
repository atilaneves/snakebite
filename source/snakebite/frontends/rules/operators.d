module snakebite.frontends.rules.operators;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.concatenations: concatenated;
import snakebite.frontends.rules.conversions: conversionsOf;
import snakebite.frontends.rules.expressions:
    AllowsNoreturn, anyOperand, castInPlace, castRange, castTo, lastNumber,
    valueOperand;
import snakebite.frontends.rules.floating: areFloating, floatingArithmetic,
    floatingComparison, floatingUnary, unifiedNumbers;
import snakebite.frontends.rules.ranges: Range, rangeOf;
import snakebite.frontends.rules.reading: unplaced;
import snakebite.frontends.rules.types:
    commonType, factsOf, normalised, promoted;
import snakebite.frontends.rules.commontypes: withMerged;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Assignment, Conversions, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, isFloating, LeftChain, Node, OperandParts, Operator;
import std.typecons: nullable, Nullable;


// The text that D passes to the template of an overloaded operator.
package string spelling(in Operator operator) @safe @nogc nothrow pure {
    final switch (operator) with (Operator) {
        case none: return "=";
        case add, plus: return "+";
        case subtract, negate: return "-";
        case multiply: return "*";
        case divide: return "/";
        case modulo: return "%";
        case bitAnd: return "&";
        case bitOr: return "|";
        case bitXor: return "^";
        case shiftLeft: return "<<";
        case shiftRight: return ">>";
        case unsignedShiftRight: return ">>>";
        case lessThan: return "<";
        case lessOrEqual: return "<=";
        case greaterThan: return ">";
        case greaterOrEqual: return ">=";
        case equal: return "==";
        case notEqual: return "!=";
        case identical: return "is";
        case notIdentical: return "!is";
        case concatenate, complement: return "~";
    }
}


// The two operands of an operator.
package struct Operands {
    package Value left;
    package Value right;

    // The type of both, after the conversion to one type.
    package BasicType type() const @safe @nogc nothrow pure
    in (left.basic == right.basic)
    {
        return left.basic;
    }

    package bool areConstant() const @safe @nogc nothrow pure {
        return left.isConstant && right.isConstant;
    }

    package bool areIntegers() const @safe @nogc nothrow pure {
        return left.isInteger && right.isInteger;
    }

    package bool isUnreachable() const @safe @nogc nothrow pure {
        return left.isUnreachable || right.isUnreachable;
    }
}


// What an operator does with two operands of the type `bool`.
package enum BoolOperands {
    promoted,
    // The bits and the comparisons have a result for them.
    kept,
}


// Reads the operands of the operator at `node`.
package Operands operandsOf(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.order: isOrderSeen;

    const parts = reading.parts!OperandParts(node);
    const isEquality = reading.node(node).operator.isEquality;
    const isSeen = isEquality
        && (isOrderSeen(reading, parts.left, parts.right)
            || isOrderSeen(reading, parts.right, parts.left));
    const start = isSeen ? reading.mark : Reading.Mark.init;
    Operands operands;
    operands.left =
        operandOf(reading, reading.node(node).operator, parts.left);
    if (isEquality && isComparedInMemory(reading, operands.left, node))
        operands =
            operandsInMemory(reading, operands.left, node, isSeen, start);
    else
        readRight(reading, operands, node);
    return operands;
}


// Reads the operand at `node` of `operator`.
private Value operandOf(Reading)(
    ref Reading reading,
    in Operator operator,
    in NodeIndex node,
) {
    const refusesTypes = operator == Operator.equal
        || operator == Operator.notEqual || operator.isShift;
    // Two results, and no `?:`, which makes one more copy of the value.
    if (refusesTypes)
        return valueOperand(reading, node, AllowsNoreturn.yes);
    return anyOperand(reading, node, AllowsNoreturn.yes);
}


// Reads the right operand of the operator at `node` into `operands`, which have
// the left one. The left one then gets a place that stays.
private void readRight(Reading)(
    ref Reading reading,
    ref Operands operands,
    in NodeIndex node,
) {
    // Each expression with an operator comes here.
    pragma(inline, true);

    import snakebite.frontends.rules.order: Division, hold;

    const right = reading.parts!OperandParts(node).right;
    const canSwap = reading.node(node).operator.permitsSwap;
    const division = canSwap ? Division.first : Division.inOrder;
    hold(reading, operands.left, right, division);
    operands.right =
        operandOf(reading, reading.node(node).operator, right);
    reading.settle(operands.right);
}


// As above, for arrays and structs that compiled code compares where they are,
// after both operands ran. The code of the left operand starts at `start` when
// `isSeen` says that the order of the operands can count.
pragma(inline, false)
private Operands operandsInMemory(Reading)(
    ref Reading reading,
    in Value left,
    in NodeIndex node,
    in bool isSeen,
    in Reading.Mark start,
) {
    import snakebite.frontends.rules.equality: needsParts;
    import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
    import snakebite.frontends.rules.order:
        hold, placedBefore, Taken, takenInTurn;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const parts = reading.parts!OperandParts(node);
    const operator = reading.node(node).operator;
    const kind = elaboration.kindOf(left.type);
    const isRightFirst = kind.isAggregate
        && (operator.isIdentity
            || !needsParts(*elaboration, left.type));
    // `is` compares where two static arrays are, from left to right.
    const isOfAddresses = kind == TypeTable.Kind.staticArray
        && reading.node(node).operator.isIdentity;
    const isLeftLate = isSeen && !isOfAddresses
        && (isRightFirst || !reading.runsOnceSince(start));
    Operands operands;
    operands.left = reading.settled(left);
    if (isSeen && !isLeftLate) {
        if (kind == TypeTable.Kind.dynamicArray)
            hold(reading, operands.left, parts.right);
        else
            operands.left = placedBefore(reading, operands.left, parts.right);
    }
    // `auto`: the code of the right operand can move, and what counts is if
    // one of the two has an effect.
    auto turn = reading.turn;
    operands.right =
        reading.settled(operandOf(reading, operator, parts.right));
    // While dmd compiles, the value of an assignment of a struct is the one on
    // its right, and not the variable that gets it.
    const isAssigned =
        left.assignment != Assignment.none && kind.isAggregate;
    if (Reading.hasCode && isAssigned && reading.canChangeSince(turn))
        stopNext(reading, parts.left, StoppedOperation.assignedStruct);
    // `auto`: the code can move.
    auto leftStart = reading.position;
    if (isLeftLate && !reading.isInvalid) {
        operands.right = placedBefore(reading, operands.right, parts.left);
        const middle = turn.place;
        turn = start.turn;
        leftStart = reading.exchange(turn.place, middle);
    }
    operands.left = kind == TypeTable.Kind.dynamicArray
        ? takenInTurn!(Taken.value)(reading, operands.left, turn, leftStart)
        : takenInTurn!(Taken.place)(reading, operands.left, turn, leftStart);
    return operands;
}


// Whether compiled code reads the left operand `left` of the operator at `node`
// where it is, after the right operand ran.
private bool isComparedInMemory(Reading)(
    ref Reading reading,
    auto ref in Value left,
    in NodeIndex node,
) {
    if (left.type.isBasic)
        return false;
    const kind = reading.elaboration.kindOf(left.type);
    return (kind == TypeTable.Kind.dynamicArray
            && !reading.node(node).operator.isIdentity)
        || kind == TypeTable.Kind.staticArray || kind.isAggregate;
}


// The operands of an operator on integers, converted to one type.
package Operands unified(Reading)(
    ref Reading reading,
    Operands operands,
    in BoolOperands bools,
) {
    if (reading.isInvalid)
        return Operands.init;
    const areBool = operands.left.basic == BasicType.bool_
        && operands.right.basic == BasicType.bool_;
    if (!areBool || bools != BoolOperands.kept) {
        const left = operands.left.basic;
        const right = operands.right.basic;
        const leftType = left == BasicType.noreturn_ ? right : left;
        const rightType = right == BasicType.noreturn_ ? left : right;
        const type = commonType(leftType, rightType);
        convert(reading, operands.left, type);
        convert(reading, operands.right, type);
    }
    return operands;
}


private void convert(Reading)(
    ref Reading reading,
    ref Value operand,
    in BasicType type,
) {
    castInPlace(reading, operand, type);
    reading.settle(operand);
}


// The value of the operator at `node`.
package Value binaryValue(Reading)(ref Reading reading, in NodeIndex node) {
    // `auto`: a loop goes over it.
    auto chain = reading.leftChain(node);
    return isConcatenation(reading, chain.front)
        ? valueFromConcatenation(reading, chain, Nullable!Value.init)
        : valueOfChain(reading, chain, operandsOf(reading, chain.front));
}


// The value of the operators of `chain`. The first one is no `~` and has the
// operands `operands`.
pragma(inline, true)
private Value valueOfChain(Reading)(
    ref Reading reading,
    ref LeftChain chain,
    Operands operands,
) {
    while (true) {
        operands.left = resultOfAll(reading, chain.front, operands);
        chain.popFront;
        if (reading.isInvalid || chain.empty)
            return operands.left;
        if (isConcatenation(reading, chain.front))
            return valueFromConcatenation(
                reading,
                chain,
                Nullable!Value(operands.left),
            );
        readRight(reading, operands, chain.front);
    }
}


// As above, where the first operator is a `~`. `left` is as for `concatenated`.
// Few chains have one.
pragma(inline, false)
private Value valueFromConcatenation(Reading)(
    ref Reading reading,
    ref LeftChain chain,
    in Nullable!Value left,
) {
    Operands operands;
    operands.left = concatenated(reading, chain, left);
    if (reading.isInvalid || chain.empty)
        return operands.left;
    readRight(reading, operands, chain.front);
    return valueOfChain(reading, chain, operands);
}


private bool isConcatenation(Reading)(
    ref const Reading reading,
    in NodeIndex node,
) {
    return reading.node(node).operator == Operator.concatenate;
}


// The value of the operator at `node` on `operands`.
package Value resultOfAll(Reading)(
    ref Reading reading,
    in NodeIndex node,
    auto ref in Operands operands,
) {
    if (reading.isInvalid)
        return Value.init;
    if (operands.left.type != operands.right.type
            && !areComparable(reading, node, operands))
        return reading.invalid;
    if (operands.left.type.isAny(BasicType.noreturn_)
            || operands.right.type.isAny(BasicType.noreturn_))
        return resultWithNoreturn(reading, node, operands);
    if (!operands.areIntegers && !operands.areFloating)
        return resultOfOthers(reading, node, operands);
    return resultOfNumbers(reading, node, operands);
}


// With a value of type `noreturn`, D uses the promoted type of a numeric peer.
private Value resultWithNoreturn(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in ref Operands operands,
) {
    const operator = reading.node(node).operator;
    const left = operands.left.type;
    const right = operands.right.type;
    const leftNeverReturns = left.isAny(BasicType.noreturn_);
    const rightNeverReturns = right.isAny(BasicType.noreturn_);
    if (leftNeverReturns && rightNeverReturns)
        return operator.isComparison
            ? Value.unreachable(Type(BasicType.bool_)) : reading.invalid;
    const peer = leftNeverReturns ? right : left;
    if (!peer.isNumber || operator.isShift)
        return reading.invalid;
    const stopped = leftNeverReturns ? operands.left : operands.right;
    const promotedOperand = castTo(reading, stopped, peer.basicOfValues.promoted);
    const typed = leftNeverReturns
        ? Operands(promotedOperand, operands.right)
        : Operands(operands.left, promotedOperand);
    return resultOfNumbers(reading, node, typed);
}


// As `resultOfAll`, for operands that are both integers or both floating point
// numbers.
private Value resultOfNumbers(Reading)(
    ref Reading reading,
    in NodeIndex node,
    auto ref in Operands operands,
) {
    const operator = reading.node(node).operator;
    // `auto`: it gets the qualifiers.
    const areIntegers = !operands.left.basic.isFloating
        && !operands.right.basic.isFloating;
    auto value = areIntegers
        ? resultOf(reading, operator, operands)
        : floatingResult(reading, node, operands);
    qualify(value, operator, operands);
    return value;
}


// Whether the operator at `node` can compare `operands`: D refuses `==` for
// values of two enums. The other operators are always right.
private bool areComparable(Reading)(
    ref Reading reading,
    in NodeIndex node,
    auto ref in Operands operands,
) {
    const left = operands.left.type.unqualified;
    const right = operands.right.type.unqualified;
    if (left.isBasic || right.isBasic || left == right)
        return true;
    const operator = reading.node(node).operator;
    if (operator != Operator.equal && operator != Operator.notEqual)
        return true;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    return elaboration.kindOf(left) != TypeTable.Kind.enum_
        || elaboration.kindOf(right) != TypeTable.Kind.enum_;
}


// Gives `value`, the result of `operator` on `operands`, the type that D gives
// it: a result has the qualifiers of its operands when both have one type and
// D promotes neither.
private void qualify(
    ref Value value,
    in Operator operator,
    in ref Operands operands,
) @safe @nogc nothrow pure {
    const left = operands.left.type;
    const right = operands.right.type;
    if (operator.isComparison || value.basic != operands.left.basic)
        return;
    // D converts no operand of `&`, `|` or `^` on two values of `bool`.
    const areBool = operator.isBitwise && value.basic == BasicType.bool_;
    if (operator.isShift || right == left || areBool)
        value.type = left;
    else if (left.unqualified == right.unqualified && !left.isBasic)
        value.type = withMerged(left, right);
    else if (left.plain == right.plain)
        // The value of an enum and another type is no enum.
        value.type = left.plain;
}


// Writes the code of `operator` on `operands`, which are not converted yet.
package Value resultOf(Reading)(
    ref Reading reading,
    in Operator operator,
    auto ref in Operands operands,
) {
    // Each expression with an operator comes here.
    pragma(inline, true);

    import snakebite.failure.report: internalFailure;

    final switch (operator.familyOf) with (Family) {
        case Family.arithmetic:
            return .arithmetic(
                reading,
                operator,
                unified(reading, operands, BoolOperands.promoted),
            );
        case Family.bitwise:
            return .bitwise(reading, operator, operands);
        case Family.shift:
            return .shift(reading, operator, operands);
        case Family.comparison:
            return .comparison(
                reading,
                operator,
                unified(reading, operands, BoolOperands.kept),
            );
        case Family.concatenation, other:
            internalFailure("this operator has rules of its own");
    }
}


// As `resultOf`, for numbers of which one is a floating point one.
private Value floatingResult(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Operands operands,
) {
    const operator = reading.node(node).operator;
    reading.unrounded = node;
    if (!operator.isArithmeticOperator && !operator.isComparison)
        return reading.invalid;
    if (!operator.isOrder && areEnumAndItsNumber(operands))
        reading.notImplemented(
            node,
            "an operator on a value of an enum of floating point numbers and"
                ~ " one of another type",
        );
    const numbers = unifiedNumbers(reading, operands);
    return operator.isComparison
        ? floatingComparison(reading, operator, numbers)
        : floatingArithmetic(reading, operator, numbers);
}


// Whether one of `operands` is of an enum, and the other one is of another type
// with the same floating point numbers. D converts neither of them. dmd then
// compares them for equality as complex numbers, and it does not round a
// constant for that.
private bool areEnumAndItsNumber(in Operands operands)
    @safe @nogc nothrow pure
{
    const left = operands.left.type.unqualified;
    const right = operands.right.type.unqualified;
    return left != right && left.basic == right.basic
        && (!left.isBasic || !right.isBasic);
}


// A value of `type` of which only the type counts, because nothing runs it.
package Value typedOnly(Reading)(ref Reading reading, in Type type)
if (!Reading.hasCode) {
    return Value.ofPlace(reading.temporary(type), type);
}


// The value of the operator at `node` on `operands`, one of which is not a
// number.
private Value resultOfOthers(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Operands operands,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.equality: comparisonOfOthers;
    import snakebite.frontends.rules.pointers: pointerArithmetic;

    const operator = reading.node(node).operator;
    if (hasEnum(reading, operands)) {
        const plain = Operands(
            reading.withoutEnum(operands.left),
            reading.withoutEnum(operands.right),
        );
        return resultOfOthers(reading, node, plain);
    }
    final switch (operator.familyOf) with (Family) {
        case Family.arithmetic:
            return pointerArithmetic(reading, node, operands);
        case Family.comparison: {
            const words = wordsOf(reading, node, operands);
            if (reading.isInvalid)
                return Value.init;
            return words.isNull
                ? comparisonOfOthers(reading, node, operands)
                : .comparison(reading, operator, words.get);
        }
        case Family.bitwise, Family.shift:
            reading.notImplemented(node, operatorOnOther);
        case Family.concatenation, other:
            internalFailure("this operator has rules of its own");
            return Value.init;
    }
}


package enum operatorOnOther = "an operator on a value that is not a number";


// Whether an operand is of an enum whose values are no integers.
private bool hasEnum(Reading)(ref Reading reading, in Operands operands) {
    bool isOfEnum(in Value value) {
        return !value.isInteger && reading.elaboration.kindOf(value.type)
            == TypeTable.Kind.enum_;
    }
    return isOfEnum(operands.left) || isOfEnum(operands.right);
}


// The addresses that `operands` are, as integers, for the comparison at `node`,
// or null when they are no addresses or when D refuses the comparison.
package Nullable!Operands wordsOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Operands operands,
) {
    import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
    import snakebite.frontends.rules.pointers:
        asWord, canPointToText, isAddress, isPointerOrNull;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const operator = reading.node(node).operator;
    const arePointers = isPointerOrNull(reading, operands.left)
        && isPointerOrNull(reading, operands.right);
    if (!arePointers) {
        const areAddresses = isAddress(reading, operands.left)
            && isAddress(reading, operands.right);
        if (!areAddresses)
            return Nullable!Operands.init;
        const areEqual = operator == Operator.equal
            || operator == Operator.notEqual;
        const hasNull = operands.left.type.isAny(BasicType.null_)
            || operands.right.type.isAny(BasicType.null_);
        // Such a comparison of two objects calls a function of theirs.
        if (!operator.isIdentity) {
            if (areEqual && hasNull)
                reading.invalid;
            else
                reading.notImplemented(node, "a comparison of two objects");
            return Nullable!Operands.init;
        }
    }
    const left = operands.left.type;
    const right = operands.right.type;
    if (conversionOf(*elaboration, left, right) == Match.none
            && conversionOf(*elaboration, right, left) == Match.none)
        reading.notImplemented(node, "a comparison of these pointers");
    if (!arePointers)
        return objectWords(reading, node, operands).nullable;
    if (operands.isUnreachable)
        return Operands(operands.left.asWord, operands.right.asWord).nullable;
    if (!operands.left.isConstant && !operands.right.isConstant)
        reading.addComparison(
            node,
            canPointToText(*elaboration, left)
                || canPointToText(*elaboration, right),
        );
    // Two addresses have an order at compile time only in one array.
    if (operator.isOrder)
        stopNext(reading, node, StoppedOperation.pointerOrder);
    // dmd says that a struct and its first field have two addresses. Only
    // `void*` lets a program compare them.
    bool isUntyped(in Value operand) {
        return !operand.isConstant
            && elaboration.nextOf(operand.type).isAny(BasicType.void_);
    }
    const areUntyped = !operands.left.isConstant && !operands.right.isConstant
        && (isUntyped(operands.left) || isUntyped(operands.right));
    if (areUntyped)
        stopNext(reading, node, StoppedOperation.untypedAddress);
    if (areUntyped || operands.left.isConstant || operands.right.isConstant)
        return Operands(operands.left.asWord, operands.right.asWord).nullable;
    const first = reading.settled(operands.left);
    const second = reading.settled(operands.right);
    guardPointers(reading, first, second);
    return Operands(first.asWord, second.asWord).nullable;
}


// As `wordsOf`, for two operands of which one is an object. D converts the one
// of a derived class to the class of the other one.
private Operands objectWords(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Operands operands,
) {
    import snakebite.frontends.rules.classes: isSameOrBase;
    import snakebite.frontends.rules.downcasts: asObjectOf;
    import snakebite.frontends.rules.pointers: asWord;
    import snakebite.frontends.rules.typetable: isClassOrInterface;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    Value wordOf(in Value value, in Type other) {
        const isOfDerived = elaboration.kindOf(value.type).isClassOrInterface
            && elaboration.kindOf(other).isClassOrInterface
            && isSameOrBase(*elaboration, other, value.type);
        const object = isOfDerived
            ? asObjectOf(reading, value, other, node)
            : value;
        return reading.settled(object).asWord;
    }
    return Operands(
        wordOf(operands.left, operands.right.type),
        wordOf(operands.right, operands.left.type),
    );
}


// Whether `operator` is `<`, `<=`, `>` or `>=`.
package bool isOrder(in Operator operator) @safe @nogc nothrow pure {
    return operator.isComparison && !operator.isIdentity
        && operator != Operator.equal && operator != Operator.notEqual;
}


// Looks at the next instruction for a run while the program compiles. It
// compares the pointers `left` and `right`.
private void guardPointers(Reading)(
    ref Reading reading,
    in Value left,
    in Value right,
) {
    static if (Reading.hasCode) {
        import snakebite.frontends.rules.typeconversions: isArithmetic;
        import snakebite.frontends.syntax.representation: isFloating;

        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        const pointee = elaboration.nextOf(left.type);
        const kind = elaboration.kindOf(pointee);
        if (kind.isAggregate) {
            reading.guardObjects(left.place, right.place);
            return;
        }
        // It has an identity of its own in dmd.
        if (kind == TypeTable.Kind.staticArray)
            return;
        const isInteger = pointee.isBasic
            && pointee.basic.isArithmetic && !pointee.basic.isFloating;
        reading.guardPointers(
            left.place,
            right.place,
            isInteger ? reading.factsOf(pointee).size : 0,
        );
    }
}


private Value arithmetic(Reading)(
    ref Reading reading,
    in Operator operator,
    auto ref in Operands operands,
) {
    const type = operands.type;
    if (operands.areConstant)
        return foldedOperands(reading, operator, operands);
    const range =
        rangeOf(operator, operands.left.range, operands.right.range, type);
    if (operands.isUnreachable)
        return Value.unreachable(Type(type), range);
    writeArithmetic(reading, operator, operands, unplaced);
    return reading.lastResult(type, range);
}


// As above, for `&`, `|` and `^` on `written`, which are not converted yet.
private Value bitwise(Reading)(
    ref Reading reading,
    in Operator operator,
    auto ref in Operands written,
) {
    import snakebite.frontends.rules.conversions:
        enumTargetOfBoth, enumTargetOfOperand, isKeptBeside;
    import snakebite.frontends.rules.value: EnumTarget;

    const operands = unified(reading, written, BoolOperands.kept);
    // `auto`: it gets the conversions.
    auto result = arithmetic(reading, operator, operands);
    // D converts the result to each type that it converts both operands to.
    if (result.isConstant || reading.isInvalid)
        return result;
    // D converts no operand when both are of the type `bool`.
    const areBool = result.basic == BasicType.bool_;
    EnumTarget enumOf(in Value own, in Value other) {
        const isKept = areBool || isKeptBeside(own.type, other.type);
        // dmd folds both operands before it looks at them, and a constant that
        // it has converted is then of no enum.
        return own.isConstant && !isKept
            ? EnumTarget.init
            : enumTargetOfOperand(own, result.basic, isKept);
    }
    const targets = conversionsOf(operands.left).folded
        & conversionsOf(operands.right).folded;
    const enum_ = enumTargetOfBoth(
        enumOf(written.left, written.right),
        enumOf(written.right, written.left),
    );
    result.conversions = Conversions(targets, targets, targets, enum_);
    return result;
}


package Value foldedOperands(Reading)(
    ref Reading reading,
    in Operator operator,
    auto ref in Operands operands,
) {
    import snakebite.frontends.rules.constants: folded;

    const bits = folded(operator, operands.left, operands.right);
    if (bits.isNull)
        return reading.unfoldable(operands.type);
    const type = operator.isComparison ? BasicType.bool_ : operands.type;
    return Value.ofConstant(bits.get, type);
}


package void writeArithmetic(Reading)(
    ref Reading reading,
    in Operator operator,
    in Operands operands,
    in CodeWriter.Destination destination,
) {
    import snakebite.backends.bytecode.writer: arithmeticHandler;

    const isUnsigned = operands.type.factsOf.isUnsigned;
    // `auto`: a handler is a pointer to a function that changes the frame.
    auto handler = arithmeticHandler(arithmeticOf(operator), isUnsigned);
    writeCombination(reading, handler, operands, destination);
}


// Writes the instruction of the two-address handler `handler` in its form with
// a destination of its own.
package void writeCombination(Reading, Handler)(
    ref Reading reading,
    Handler handler,
    Operands operands,
    in CodeWriter.Destination destination,
) {
    import snakebite.backends.bytecode.writer: swappedForm, threeAddress;
    import std.algorithm.mutation: swap;

    const width = operands.type.factsOf.size;
    // `auto`: as `handler`.
    auto combining = threeAddress(handler);
    if (operands.left.isConstant)
        // Only the right operand can be a constant in an instruction.
        if (auto swapped = swappedForm(combining)) {
            combining = swapped;
            swap(operands.left, operands.right);
        }
    const left = reading.placeOf(operands.left);
    if (operands.right.isConstant)
        reading.combine(
            combining,
            destination,
            left,
            reading.constantOf(operands.right),
            width,
        );
    else
        reading.combine(
            combining,
            destination,
            left,
            operands.right.place,
            width,
        );
}


package imported!"snakebite.backends.bytecode.writer".Arithmetic arithmeticOf(
    in Operator operator,
) @safe @nogc nothrow pure {
    import snakebite.backends.bytecode.writer: Arithmetic;
    import snakebite.failure.report: internalFailure;

    final switch (operator) with (Operator) {
        case add: return Arithmetic.add;
        case subtract: return Arithmetic.subtract;
        case multiply: return Arithmetic.multiply;
        case divide: return Arithmetic.divide;
        case modulo: return Arithmetic.modulo;
        case bitAnd: return Arithmetic.bitAnd;
        case bitOr: return Arithmetic.bitOr;
        case bitXor: return Arithmetic.bitXor;
        case none, shiftLeft, shiftRight, unsignedShiftRight, lessThan,
                lessOrEqual, greaterThan, greaterOrEqual, equal, notEqual,
                identical, notIdentical, negate, plus, complement, concatenate:
            internalFailure("this operator is not an arithmetic one");
    }
}


// What an operator does, as far as its operands and its result depend on it.
private enum Family {
    arithmetic,
    bitwise,
    shift,
    comparison,
    concatenation,
    // It does not have two operands.
    other,
}


private Family familyOf(in Operator operator) @safe @nogc nothrow pure {
    final switch (operator) with (Operator) {
        case add, subtract, multiply, divide, modulo:
            return Family.arithmetic;
        case bitAnd, bitOr, bitXor:
            return Family.bitwise;
        case shiftLeft, shiftRight, unsignedShiftRight:
            return Family.shift;
        case lessThan, lessOrEqual, greaterThan, greaterOrEqual, equal,
                notEqual, identical, notIdentical:
            return Family.comparison;
        case concatenate:
            return Family.concatenation;
        case none, negate, plus, complement:
            return Family.other;
    }
}


// Whether the operator is `is` or `!is`.
package bool isIdentity(in Operator operator) @safe @nogc nothrow pure {
    return operator == Operator.identical || operator == Operator.notIdentical;
}


package bool isArithmeticOperator(in Operator operator)
    @safe @nogc nothrow pure
{
    return operator.familyOf == Family.arithmetic;
}


package bool isBitwise(in Operator operator) @safe @nogc nothrow pure {
    return operator.familyOf == Family.bitwise;
}


package bool isShift(in Operator operator) @safe @nogc nothrow pure {
    return operator.familyOf == Family.shift;
}


private bool isEquality(in Operator operator) @safe @nogc nothrow pure {
    return operator.isIdentity || operator == Operator.equal
        || operator == Operator.notEqual;
}


// Whether dmd can change the sides of the operator (`OTcommut`). It mirrors a
// comparison.
private bool permitsSwap(in Operator operator) @safe @nogc nothrow pure {
    return operator.isComparison || operator == Operator.add
        || operator == Operator.multiply || operator.isBitwise;
}


package bool isComparison(in Operator operator) @safe @nogc nothrow pure {
    return operator.familyOf == Family.comparison;
}


private Value shift(Reading)(
    ref Reading reading,
    in Operator operator,
    auto ref in Operands operands,
) {
    import snakebite.backends.bytecode.writer: shiftHandler;
    import snakebite.language.operators.integral: ShiftPlan;

    // The type of the result is the one of the left operand alone.
    const type = operands.left.basic.promoted;
    if (!isCount(operands.right, type))
        return reading.unfoldable(type);
    Operands converted;
    converted.left = reading.settled(castTo(reading, operands.left, type));
    converted.right = reading.settled(countAs(reading, operands.right, type));
    if (converted.areConstant)
        return foldedOperands(reading, operator, converted);

    // dmd converts each count to `int`.
    const countRange = castRange(operands.right, BasicType.int_);
    const range = rangeOf(operator, converted.left.range, countRange, type);
    if (operands.isUnreachable)
        return Value.unreachable(Type(type), range);
    const plan = ShiftPlan.plain(shiftOf(operator), type.factsOf);
    writeCombination(reading, shiftHandler(plan), converted, unplaced);
    return reading.lastResult(type, range);
}


// The count `count` of a shift as a value of `type`, the type of the operation.
// dmd converts each count to `int` first. A shift reads only the low bits of
// its count, so that matters for a constant alone.
package Value countAs(Reading)(
    ref Reading reading,
    in Value count,
    in BasicType type,
) {
    const converted = count.isConstant
        ? castTo(reading, count, BasicType.int_)
        : count;
    return castTo(reading, converted, type);
}


// Whether `count` can be the count of a shift of a value of `type`: dmd
// converts it to `int`, and refuses a constant that is negative or not less
// than the number of bits.
package bool isCount(in Value count, in BasicType type)
    @safe @nogc nothrow pure
{
    import core.stdc.limits: CHAR_BIT;

    // A negative count is a great number here.
    if (!count.isConstant)
        return true;
    const known = count.constant.normalised(BasicType.int_);
    return known < CHAR_BIT * type.factsOf.size;
}


package imported!"snakebite.language.operators.integral".ShiftPlan.Operator
shiftOf(in Operator operator) @safe @nogc nothrow pure {
    import snakebite.failure.report: internalFailure;
    import snakebite.language.operators.integral: ShiftPlan;

    final switch (operator) with (Operator) {
        case shiftLeft: return ShiftPlan.Operator.left;
        case shiftRight: return ShiftPlan.Operator.right;
        case unsignedShiftRight: return ShiftPlan.Operator.unsignedRight;
        case none, add, subtract, multiply, divide, modulo, bitAnd, bitOr,
                bitXor, lessThan, lessOrEqual, greaterThan, greaterOrEqual,
                equal, notEqual, identical, notIdentical, negate, plus,
                complement, concatenate:
            internalFailure("this operator is not a shift");
    }
}


private Value comparison(Reading)(
    ref Reading reading,
    in Operator operator,
    auto ref in Operands operands,
) {
    import snakebite.backends.bytecode.writer: comparisonHandler;

    if (operands.isUnreachable)
        return Value.unreachable(Type(BasicType.bool_));
    if (operands.areConstant)
        return foldedOperands(reading, operator, operands);
    const isUnsigned = operands.type.factsOf.isUnsigned;
    // `auto`: a handler is a pointer to a function that changes the frame.
    auto handler = comparisonHandler(comparisonOf(operator), isUnsigned);
    writeCombination(reading, handler, operands, unplaced);
    return reading.lastResult(BasicType.bool_, Range.of(BasicType.bool_));
}


package imported!"snakebite.backends.bytecode.vm".Comparison comparisonOf(
    in Operator operator,
) @safe @nogc nothrow pure {
    import snakebite.backends.bytecode.vm: Comparison;
    import snakebite.failure.report: internalFailure;

    final switch (operator) with (Operator) {
        case lessThan: return Comparison.lessThan;
        case lessOrEqual: return Comparison.lessOrEqual;
        case greaterThan: return Comparison.greaterThan;
        case greaterOrEqual: return Comparison.greaterOrEqual;
        case equal, identical: return Comparison.equal;
        case notEqual, notIdentical: return Comparison.notEqual;
        case none, add, subtract, multiply, divide, modulo, bitAnd, bitOr,
                bitXor, shiftLeft, shiftRight, unsignedShiftRight, negate,
                plus, complement, concatenate:
            internalFailure("this operator is not a comparison");
    }
}


package Value unaryValue(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.constants: folded;

    const operator = reading.node(node).operator;
    const operand = lastNumber(reading, reading.firstChild(node));
    if (reading.isInvalid)
        return Value.init;
    if (operand.basic.isFloating)
        return floatingUnary(reading, operator, operand);
    const type = operand.basic.promoted;
    // D puts the operand in the place of `+a`, after it converts it.
    if (operator == Operator.plus && operand.basic == type
            && !operand.isConstant)
        return operand;
    // `auto`: the operator changes it.
    auto value = castTo(reading, operand, type);
    // As for an operator with two operands.
    const resultType = operand.basic == type ? operand.type : Type(type);
    if (value.isConstant) {
        // `auto`: it gets the type.
        auto constant = folded(operator, value);
        constant.type = resultType;
        // `+a` is `a` after its conversion.
        if (operator == Operator.plus)
            constant.conversions.enum_ = value.conversions.enum_;
        return constant;
    }
    if (operator == Operator.plus) {
        value.type = resultType;
        value.dropAddress;
        return value;
    }

    const range = rangeOf(operator, value.range, type);
    if (value.isUnreachable)
        return Value.unreachable(resultType, range);
    const place = reading.owned(value).place;
    const width = type.factsOf.size;
    if (operator == Operator.negate)
        reading.negate(place, width);
    else
        reading.complement(place, width);
    // `auto`: it gets the range.
    auto result = Value.ofPlace(place, type);
    result.range = range;
    result.type = resultType;
    return result;
}
