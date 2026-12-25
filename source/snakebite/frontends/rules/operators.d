module snakebite.frontends.rules.operators;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.conversions: conversionsOf;
import snakebite.frontends.rules.expressions:
    anyOperand, castRange, castTo, lastOperand, valueOperand;
import snakebite.frontends.rules.ranges: Range, rangeOf;
import snakebite.frontends.rules.reading: unplaced;
import snakebite.frontends.rules.types:
    commonType, factsOf, normalised, promoted;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Conversions, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Node, OperandParts, Operator;
import std.typecons: nullable, Nullable;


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
}


// What an operator does with two operands of the type `bool`.
package enum BoolOperands {
    promoted,
    // The bits and the comparisons have a result for them.
    kept,
}


// Reads the operands of the operator at `node`.
package Operands operandsOf(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.touches: nextTouch;

    const parts = reading.parts!OperandParts(node);
    const start = nextTouch(reading);
    const left =
        operandOf(reading, reading.node(node).operator, parts.left);
    return operandsAfter(reading, left, start, node);
}


// Reads the operand at `node` of `operator`.
private Value operandOf(Reading)(
    ref Reading reading,
    in Operator operator,
    in NodeIndex node,
) {
    const refusesTypes = operator == Operator.equal
        || operator == Operator.notEqual || operator.isShift
        || operator == Operator.concatenate;
    return refusesTypes
        ? valueOperand(reading, node)
        : anyOperand(reading, node);
}


// Reads the right operand of the operator at `node` after the left one, which
// is `left` and whose code starts at the touch `start`.
private Operands operandsAfter(Reading)(
    ref Reading reading,
    in Value left,
    in uint start,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.order: heldBefore, placedBefore;
    import snakebite.frontends.rules.touches:
        checkBothOrders, checkOrder, nextTouch, noteRead;

    const parts = reading.parts!OperandParts(node);
    const isUncertain = isReadLate(reading, left, node);
    if (isUncertain && left.isShared)
        noteRead(reading, left);
    const middle = nextTouch(reading);
    const isInMemory = isComparedInMemory(reading, left, node);
    Operands operands;
    operands.left = isInMemory
        ? placedBefore(reading, left, parts.right)
        : heldBefore(reading, left, parts.right);
    const operator = reading.node(node).operator;
    operands.right =
        reading.settled(operandOf(reading, operator, parts.right));
    if (reading.isInvalid)
        return operands;
    if (isInMemory && isStruct(reading, left))
        checkBothOrders(reading, start, middle, node);
    else if (isUncertain)
        checkOrder(reading, start, middle, node);
    return operands;
}


// Some compilers read the left one of two structs last.
private bool isStruct(Reading)(ref Reading reading, in Value value) {
    return reading.elaboration.kindOf(value.type).isAggregate;
}


// Whether some compilers read the left operand `left` of the operator at `node`
// after the right operand ran, and others before: a variable or a pointer that
// D compares, or a pointer in a difference. They agree on an array, but not on
// `a[]`.
private bool isReadLate(Reading)(
    ref Reading reading,
    in Value left,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.order: canAssign;
    import snakebite.frontends.rules.pointers: isPointer;

    const operator = reading.node(node).operator;
    if (!operator.isComparison && operator != Operator.subtract)
        return false;
    const parts = reading.parts!OperandParts(node);
    if (!canAssign(reading, parts.right))
        return false;
    const kind = reading.node(parts.left).kind;
    const isMoved = kind == Node.Kind.binary && isPointer(reading, left);
    if (!left.isShared && !isMoved && kind != Node.Kind.slice)
        return false;
    if (operator == Operator.subtract)
        return isPointer(reading, left);
    return kind == Node.Kind.slice || !isComparedInMemory(reading, left, node);
}


// Whether compiled code reads the left operand `left` of the operator at `node`
// only when it compares it, after the right operand ran, as it does with an
// array or a struct. The compilers do not agree on an `is` of slices.
private bool isComparedInMemory(Reading)(
    ref Reading reading,
    in Value left,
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
    in Operands operands,
    in BoolOperands bools,
) {
    if (reading.isInvalid)
        return Operands.init;
    const areBool = operands.left.basic == BasicType.bool_
        && operands.right.basic == BasicType.bool_;
    return areBool && bools == BoolOperands.kept
        ? operands
        : convertedTo(
            reading,
            operands,
            commonType(operands.left.basic, operands.right.basic),
        );
}


private Operands convertedTo(Reading)(
    ref Reading reading,
    in Operands operands,
    in BasicType type,
) {
    Operands result;
    result.left = reading.settled(castTo(reading, operands.left, type));
    result.right = reading.settled(castTo(reading, operands.right, type));
    return result;
}


// The value of the operator at `node`.
package Value binaryValue(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.touches: nextTouch;

    // `auto`: a loop goes over it.
    auto chain = reading.leftChain(node);
    const start = nextTouch(reading);
    // `auto`: each operator is the left operand of the next one.
    auto value =
        operandOf(reading, reading.node(chain.front).operator, chain.operand);
    foreach (each; chain) {
        const operands = operandsAfter(reading, value, start, each);
        if (reading.isInvalid)
            return Value.init;
        if (!operands.areIntegers) {
            value = resultOfOthers(reading, each, operands);
            continue;
        }
        const operator = reading.node(each).operator;
        value = resultOf(reading, operator, operands);
        value = value.withQualifiersOf(operator, operands);
    }
    return value;
}


// `value`, the result of `operator` on `operands`, with the type that D gives
// it: a result has the qualifiers of its operands when both have one type and
// D promotes neither.
private Value withQualifiersOf(
    in Value value,
    in Operator operator,
    in Operands operands,
) @safe @nogc nothrow pure {
    // Not `auto`, which is `const` here: it gets the type.
    Value result = value;
    const left = operands.left.type;
    if (operator.isComparison || value.basic != operands.left.basic)
        return result;
    if (operator.isShift || operands.right.type == left)
        result.type = left;
    return result;
}


// Writes the code of `operator` on `operands`, which are not converted yet.
private Value resultOf(Reading)(
    ref Reading reading,
    in Operator operator,
    in Operands operands,
) {
    import snakebite.failure.report: internalFailure;

    final switch (operator.familyOf) with (Family) {
        case Family.arithmetic:
            return .arithmetic(
                reading,
                operator,
                unified(reading, operands, BoolOperands.promoted),
            );
        case Family.bitwise:
            return .bitwise(
                reading,
                operator,
                unified(reading, operands, BoolOperands.kept),
            );
        case Family.shift:
            return .shift(reading, operator, operands);
        case Family.comparison:
            return .comparison(
                reading,
                operator,
                unified(reading, operands, BoolOperands.kept),
            );
        case Family.concatenation:
            // Neither operand of a function is an array.
            return reading.invalid;
        case other:
            internalFailure("this operator does not have two operands");
    }
}


// Whether both operands are numbers or characters and one of them is a
// floating point number.
private bool areFloating(in Operands operands) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.typeconversions:
        isArithmetic, isFloating;

    const left = operands.left.type;
    const right = operands.right.type;
    return left.isBasic && left.basic.isArithmetic && right.isBasic
        && right.basic.isArithmetic
        && (left.basic.isFloating || right.basic.isFloating);
}


// The result of `operator` on `operands`, one of which is a floating point
// number, where only its type counts.
private Value floatingResult(Reading)(
    ref Reading reading,
    in Operator operator,
    in Operands operands,
)
if (!Reading.hasCode) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.commontypes: ofNumbers;

    final switch (operator.familyOf) with (Family) {
        case Family.arithmetic: {
            const type = ofNumbers(
                reading.elaboration.types,
                operands.left.type,
                operands.right.type,
            );
            return typedOnly(reading, type.get);
        }
        case Family.comparison:
            return typedOnly(reading, Type(BasicType.bool_));
        case Family.bitwise, Family.shift, Family.concatenation:
            return reading.invalid;
        case other:
            internalFailure("this operator does not have two operands");
    }
}


// A value of `type` of which only the type counts, because nothing runs it.
package Value typedOnly(Reading)(ref Reading reading, in Type type)
if (!Reading.hasCode) {
    return Value.ofPlace(reading.temporary(type), type);
}


// The value of the operator at `node` on `operands`, one of which is not an
// integer.
private Value resultOfOthers(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Operands operands,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.equality: comparisonOfOthers;
    import snakebite.frontends.rules.pointers: pointerArithmetic;

    const operator = reading.node(node).operator;
    static if (!Reading.hasCode)
        if (areFloating(operands))
            return floatingResult(reading, operator, operands);
    final switch (operator.familyOf) with (Family) {
        case Family.arithmetic:
            return pointerArithmetic(reading, node, operands);
        case Family.comparison: {
            const words = wordsOf(reading, node, operands);
            return words.isNull
                ? comparisonOfOthers(reading, node, operands)
                : .comparison(reading, operator, words.get);
        }
        case Family.concatenation:
            if (operands.left.isText && operands.right.isText
                    && operands.left.type == operands.right.type)
                return Value.ofText(
                    reading.elaboration
                        .joined(operands.left.text, operands.right.text),
                    operands.left.type,
                );
            reading.notImplemented(node, "a `~` of arrays");
        case Family.bitwise, Family.shift:
            reading.notImplemented(
                node,
                "an operator on a value that is not an integer",
            );
        case other:
            internalFailure("this operator does not have two operands");
            return Value.init;
    }
}


// The addresses that `operands` are, as integers, for the comparison at `node`,
// or null when they are no pointers.
package Nullable!Operands wordsOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Operands operands,
) {
    import snakebite.frontends.rules.expressions: guardUnknown;
    import snakebite.frontends.rules.pointers: asWord, isPointerOrNull;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (!isPointerOrNull(reading, operands.left)
            || !isPointerOrNull(reading, operands.right))
        return Nullable!Operands.init;
    const left = operands.left.type;
    const right = operands.right.type;
    if (conversionOf(*elaboration, left, right) == Match.none
            && conversionOf(*elaboration, right, left) == Match.none)
        reading.notImplemented(node, "a comparison of these pointers");
    const operator = reading.node(node).operator;
    // Two addresses have an order at compile time only in one array.
    if (!operator.isIdentity && operator != Operator.equal
            && operator != Operator.notEqual)
        guardUnknown(reading, node);
    return Operands(operands.left.asWord, operands.right.asWord).nullable;
}


private Value arithmetic(Reading)(
    ref Reading reading,
    in Operator operator,
    in Operands operands,
) {
    if (operands.areConstant)
        return foldedOperands(reading, operator, operands);
    writeArithmetic(reading, operator, operands, unplaced);
    const type = operands.type;
    return reading.lastResult(
        type,
        rangeOf(operator, operands.left.range, operands.right.range, type),
    );
}


private Value bitwise(Reading)(
    ref Reading reading,
    in Operator operator,
    in Operands operands,
) {
    // `auto`: it gets the conversions.
    auto result = arithmetic(reading, operator, operands);
    // D converts the result to each type that it converts both operands to.
    if (!result.isConstant) {
        // dmd folds both operands before it looks at them.
        const targets = conversionsOf(operands.left).folded
            & conversionsOf(operands.right).folded;
        result.conversions = Conversions(targets, targets, targets);
    }
    return result;
}


package Value foldedOperands(Reading)(
    ref Reading reading,
    in Operator operator,
    in Operands operands,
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
    if (operator == Operator.divide || operator == Operator.modulo)
        reading.guardDivision(isUnsigned, operands.right.isConstant);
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


private imported!"snakebite.backends.bytecode.writer".Arithmetic arithmeticOf(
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


package bool isBitwise(in Operator operator) @safe @nogc nothrow pure {
    return operator.familyOf == Family.bitwise;
}


package bool isShift(in Operator operator) @safe @nogc nothrow pure {
    return operator.familyOf == Family.shift;
}


package bool isComparison(in Operator operator) @safe @nogc nothrow pure {
    return operator.familyOf == Family.comparison;
}


private Value shift(Reading)(
    ref Reading reading,
    in Operator operator,
    in Operands operands,
) {
    import snakebite.backends.bytecode.writer: shiftHandler;
    import snakebite.backends.bytecode.guarded: Guard;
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

    const plan = ShiftPlan.plain(shiftOf(operator), type.factsOf);
    writeCombination(reading, shiftHandler(plan), converted, unplaced);
    if (!converted.right.isConstant)
        reading.guardShift(Guard.Kind.shift);
    // dmd converts each count to `int`.
    const countRange = castRange(operands.right, BasicType.int_);
    return reading.lastResult(
        type,
        rangeOf(operator, converted.left.range, countRange, type),
    );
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
    in Operands operands,
) {
    import snakebite.backends.bytecode.writer: comparisonHandler;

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
    const operandNode = reading.firstChild(node);
    static if (!Reading.hasCode) {
        const any = anyOperand(reading, operandNode);
        if (reading.isInvalid)
            return Value.init;
        if (areFloating(Operands(any, any)))
            return operator == Operator.complement
                ? reading.invalid
                : typedOnly(reading, any.type);
        if (!any.isInteger)
            reading.notImplemented(
                operandNode,
                "an operator on a value that is not an integer",
            );
        const operand = reading.settled(any);
    } else
        const operand = lastOperand(reading, operandNode);
    if (reading.isInvalid)
        return Value.init;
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
        return constant;
    }
    if (operator == Operator.plus) {
        value.type = resultType;
        value.dropAddress;
        return value;
    }

    const range = rangeOf(operator, value.range, type);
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
