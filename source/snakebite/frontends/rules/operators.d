module snakebite.frontends.rules.operators;


private:


import snakebite.frontends.rules.conversions: conversionsOf;
import snakebite.frontends.rules.expressions:
    castTo, lastOperand, operandBefore, unplaced;
import snakebite.frontends.rules.ranges: Range, rangeOf;
import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.rules.types: commonType, factsOf, promoted;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.representation: BasicType, Operator;


// The two operands of an operator, converted to one type.
package struct Operands {
    package Value left;
    package Value right;

    package BasicType type() const @safe @nogc nothrow pure {
        return left.type;
    }
}


// Reads the operands of the operator at `node`. Two operands of `bool` stay
// `bool` with `keepsBool`.
package Operands operandsOf(Host)(
    ref Reading!Host reading, in uint node, in bool keepsBool,
) {
    const leftNode = node + 1;
    const rightNode = reading.syntax.after(leftNode);
    Operands operands;
    operands.left = operandBefore(reading, leftNode, rightNode);
    if (reading.isInvalid)
        return operands;
    operands.right = lastOperand(reading, rightNode);
    if (reading.isInvalid)
        return operands;

    const isBool = operands.left.type == BasicType.bool_
        && operands.right.type == BasicType.bool_;
    const type = keepsBool && isBool
        ? BasicType.bool_
        : commonType(operands.left.type, operands.right.type);
    operands.left = reading.settled(castTo(reading, operands.left, type));
    operands.right = reading.settled(castTo(reading, operands.right, type));
    return operands;
}


package Value binaryValue(Host)(ref Reading!Host reading, in uint node) {
    const operator = reading.node(node).operator;
    if (operator.isShift)
        return shift(reading, node);
    if (operator.isComparison)
        return comparison(reading, node);

    const operands = operandsOf(reading, node, operator.isBitwise);
    // D has no `~` for two integers.
    if (reading.isInvalid || operator == Operator.concatenate)
        return reading.invalid;
    if (operands.left.isConstant && operands.right.isConstant)
        return foldedOperands(reading, operator, operands);

    writeArithmetic(reading, operator, operands, unplaced);
    auto result = Value.ofResult(operands.type, rangeOf(
        operator, operands.left.range, operands.right.range, operands.type));
    // D converts the result to each type that it converts both operands to.
    if (operator.isBitwise)
        result.convertsTo = conversionsOf(operands.left)
            & conversionsOf(operands.right);
    return result;
}


package Value foldedOperands(Host)(
    ref Reading!Host reading, in Operator operator, in Operands operands,
) {
    import snakebite.frontends.rules.constants: folded;

    const value = folded(operator, operands.left, operands.right);
    return value.isConstant ? value : reading.invalid;
}


package void writeArithmetic(Host)(
    ref Reading!Host reading, in Operator operator, in Operands operands,
    in size_t destination,
) {
    import snakebite.backends.bytecode.writer: arithmeticHandler;

    writeCombination(
        reading,
        arithmeticHandler(
            arithmeticOf(operator), operands.type.factsOf.isUnsigned),
        operands,
        destination,
    );
}


// Writes the instruction of the two-address handler `handler` in its form with
// a destination of its own.
package void writeCombination(Host, Handler)(
    ref Reading!Host reading, Handler handler, Operands operands,
    in size_t destination,
) {
    import snakebite.backends.bytecode.writer: swappedForm, threeAddress;
    import std.algorithm.mutation: swap;

    const facts = operands.type.factsOf;
    auto combining = threeAddress(handler);
    if (operands.left.isConstant)
        // Only the right operand can be a constant in an instruction.
        if (auto swapped = swappedForm(combining)) {
            combining = swapped;
            swap(operands.left, operands.right);
        }
    const left = reading.placeOf(operands.left);
    if (operands.right.isConstant)
        reading.code.combine(combining, destination, left,
            reading.host.constant(operands.right.constant, facts), facts.size);
    else
        reading.code.combine(
            combining, destination, left, operands.right.place, facts.size);
}


private imported!"snakebite.backends.bytecode.writer".Arithmetic arithmeticOf(
    in Operator operator,
) @safe @nogc nothrow pure {
    import snakebite.backends.bytecode.writer: Arithmetic;
    import snakebite.failure.report: internalFailure;

    switch (operator) with (Operator) {
        case add: return Arithmetic.add;
        case subtract: return Arithmetic.subtract;
        case multiply: return Arithmetic.multiply;
        case divide: return Arithmetic.divide;
        case modulo: return Arithmetic.modulo;
        case bitAnd: return Arithmetic.bitAnd;
        case bitOr: return Arithmetic.bitOr;
        case bitXor: return Arithmetic.bitXor;
        default: internalFailure("this operator is not an arithmetic one");
    }
}


package bool isBitwise(in Operator operator) @safe @nogc nothrow pure {
    return operator >= Operator.bitAnd && operator <= Operator.bitXor;
}


package bool isShift(in Operator operator) @safe @nogc nothrow pure {
    return operator >= Operator.shiftLeft
        && operator <= Operator.unsignedShiftRight;
}


package bool isComparison(in Operator operator) @safe @nogc nothrow pure {
    return operator >= Operator.lessThan && operator <= Operator.notEqual;
}


private Value shift(Host)(ref Reading!Host reading, in uint node) {
    import snakebite.backends.bytecode.writer: shiftHandler;
    import snakebite.frontends.rules.constants: folded;
    import snakebite.language.operators.integral: ShiftPlan;

    const operator = reading.node(node).operator;
    const leftNode = node + 1;
    const countNode = reading.syntax.after(leftNode);
    Operands operands;
    operands.left = operandBefore(reading, leftNode, countNode);
    if (reading.isInvalid)
        return Value.init;
    operands.right = lastOperand(reading, countNode);
    if (reading.isInvalid)
        return Value.init;

    // The type of the result is the one of the left operand alone.
    const type = operands.left.type.promoted;
    if (!isCount(operands.right, type))
        return reading.invalid;
    operands.left = reading.settled(castTo(reading, operands.left, type));
    const countRange = operands.right.range;
    operands.right = reading.settled(castTo(reading, operands.right, type));
    if (operands.left.isConstant && operands.right.isConstant)
        return folded(operator, operands.left, operands.right);

    const plan = ShiftPlan.plain(shiftOf(operator), type.factsOf);
    writeCombination(reading, shiftHandler(plan), operands, unplaced);
    return Value.ofResult(type,
        rangeOf(operator, operands.left.range, countRange, type));
}


// Whether `count` can be the count of a shift of a value of `type`: D refuses
// a constant that is not less than the number of bits.
package bool isCount(in Value count, in BasicType type)
    @safe @nogc nothrow pure
{
    enum bitsPerByte = 8;
    return !count.isConstant
        || count.constant < bitsPerByte * type.factsOf.size;
}


package imported!"snakebite.language.operators.integral".ShiftPlan.Operator
shiftOf(in Operator operator) @safe @nogc nothrow pure {
    import snakebite.language.operators.integral: ShiftPlan;

    return operator == Operator.shiftLeft ? ShiftPlan.Operator.left
        : operator == Operator.shiftRight ? ShiftPlan.Operator.right
        : ShiftPlan.Operator.unsignedRight;
}


package Value comparison(Host)(ref Reading!Host reading, in uint node) {
    import snakebite.backends.bytecode.writer: comparisonHandler;

    const operator = reading.node(node).operator;
    const operands = operandsOf(reading, node, /*keepsBool*/ true);
    if (reading.isInvalid)
        return Value.init;
    if (operands.left.isConstant && operands.right.isConstant)
        return foldedOperands(reading, operator, operands);

    const handler = comparisonHandler(
        comparisonOf(operator), operands.type.factsOf.isUnsigned);
    writeCombination(reading, handler, operands, unplaced);
    return Value.ofResult(BasicType.bool_, Range.of(BasicType.bool_));
}


package imported!"snakebite.backends.bytecode.vm".Comparison comparisonOf(
    in Operator operator,
) @safe @nogc nothrow pure {
    import snakebite.backends.bytecode.vm: Comparison;
    import snakebite.failure.report: internalFailure;

    switch (operator) with (Operator) {
        case lessThan: return Comparison.lessThan;
        case lessOrEqual: return Comparison.lessOrEqual;
        case greaterThan: return Comparison.greaterThan;
        case greaterOrEqual: return Comparison.greaterOrEqual;
        case equal: return Comparison.equal;
        case notEqual: return Comparison.notEqual;
        default: internalFailure("this operator is not a comparison");
    }
}


package Value unaryValue(Host)(ref Reading!Host reading, in uint node) {
    import snakebite.frontends.rules.constants: folded;

    const operator = reading.node(node).operator;
    auto value = lastOperand(reading, node + 1);
    if (reading.isInvalid)
        return value;
    const type = value.type.promoted;
    value = castTo(reading, value, type);
    if (value.isConstant)
        return folded(operator, value);
    if (operator == Operator.plus)
        return value;

    const range = rangeOf(operator, value.range, type);
    const place = reading.owned(value).place;
    const width = type.factsOf.size;
    if (operator == Operator.negate)
        reading.code.negate(place, width);
    else
        reading.code.complement(place, width);
    auto result = Value.ofPlace(place, type);
    result.range = range;
    return result;
}
