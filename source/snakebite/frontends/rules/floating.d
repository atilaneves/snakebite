module snakebite.frontends.rules.floating;


// The rules for floating point values. dmd computes with constants of each of
// the types as with a `real`, and only code that uses one gives it the
// precision of its type.
private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.operators: Operands;
import snakebite.frontends.rules.reading: unplaced;
import snakebite.frontends.rules.types: factsOf;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: Conversions, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, isFloating, Operator;


// The constant `value` of `type`.
package Value floatingConstant(Lookup)(
    ref Elaboration!Lookup elaboration,
    in real value,
    in Type type,
) {
    import snakebite.frontends.syntax.reals: RealBits;

    return Value.ofFloating(elaboration.bitsOf(RealBits.of(value)), type);
}


// The value of the constant `value`, which is a number.
package real realOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Value value,
) {
    if (value.basic.isFloating)
        return elaboration.realOf(value.constant);
    // Not one `?:`: its two arms would both be a `ulong`.
    if (value.basic.factsOf.isUnsigned)
        return value.constant;
    return cast(long) value.constant;
}


// Whether the constant `value` is zero in its type and not before it is rounded
// to that. While dmd compiles, it does not round a constant.
package bool isZeroInType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Value value,
) {
    if (!value.basic.isFloating)
        return false;
    const number = realOf(elaboration, value);
    return withFloating!(
        zero => number != 0 && cast(typeof(zero)) number == 0
    )(value.basic);
}


// Whether dmd can have an integer for the constant of `type` with the bits
// `bits`, so that it converts to an integer type. It has one for the first
// member of an enum when the source gives that member no value, also when the
// values are floating point numbers.
package bool canBeInteger(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in ulong bits,
) {
    import snakebite.frontends.rules.meanings: isZeroOfBits;
    import snakebite.frontends.rules.typetable: TypeTable;

    return elaboration.kindOf(type) == TypeTable.Kind.enum_
        && type.basicOfValues.isFloating && isZeroOfBits(bits);
}


// The number `value` as one of `type`, where one of the two types is a floating
// point one and the types are not the same.
package Value floatingCast(Reading)(
    ref Reading reading,
    in Value value,
    in BasicType type,
) {
    import snakebite.frontends.rules.value: Truth;
    import snakebite.language.operators.floating: keepsExcess, numberCast;

    if (type != BasicType.bool_
            && keepsExcess(/*isRemainder*/ false, type.factsOf))
        checkStackValue(reading, value);
    if (value.rounded.isKnown && !value.isConstant && losesArm(value, type))
        reading.notImplemented(
            reading.roundedChoice,
            "a cast of a `?:` that has a rounded constant",
        );
    if (value.isUnreachable)
        return Value.unreachable(Type(type));
    if (type == BasicType.bool_) {
        if (value.isConstant)
            return Value.ofConstant(value.truth == Truth.alwaysTrue, type);
        checkZeroTest(reading, value, Value.Computed.widened);
        const truth = reading.owned(value);
        reading.reduceFloatingToBool(truth.place, value.basic.factsOf.size);
        return Value.ofPlace(truth.place, type);
    }
    if (value.isConstant) {
        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        const number = realOf(*elaboration, value);
        if (!type.isFloating)
            return Value.ofConstant(integerOf(number, type), type);
        // `auto`: it gets what D knows of `value`.
        auto constant =
            floatingConstant(*elaboration, number, Type(type));
        constant.conversions = conversionsOfOperand(value);
        return constant;
    }
    stopNext(reading, reading.unrounded, StoppedOperation.floating);
    const from = value.basic.factsOf;
    const to = type.factsOf;
    const source = reading.settled(value).place;
    // It has a branch for a number above `long.max`.
    if (value.basic == BasicType.ulong_)
        reading.addStackStore;
    reading.convertNumber(numberCast(from, to), unplaced, source, to, from);
    // `auto`: it gets what the rules know of the arms.
    auto result = reading.lastResult(Type(type));
    result.rounded = value.rounded;
    if (type.isFloating) {
        result.conversions = conversionsOfOperand(value);
        result.hasExcess = hasExcessAs(value, type);
        result.computed = computedAs(value, type);
    }
    return result;
}


// Stops when dmd tests `value` for zero in its own manner: see
// `Value.Computed`. `least` is the smallest one that has the fault here.
private void checkZeroTest(Reading)(
    ref Reading reading,
    in Value value,
    in Value.Computed least,
) {
    if (value.computed >= least)
        reading.notImplemented(
            reading.unrounded,
            "a test for zero of a computed `float` or `double`",
        );
}


// How native code has `value`, a number, after a conversion to the floating
// point type `type`.
package Value.Computed computedAs(in Value value, in BasicType type)
    @safe @nogc nothrow pure
{
    import std.algorithm.comparison: max;

    with (Value.Computed) {
        if (value.isConstant || !value.isFloating || type == BasicType.real_)
            return no;
        if (value.basic == type)
            return value.computed;
        return isNarrower(type, value.basic) ? yes : max(value.computed, widened);
    }
}


// Stops at `value`, which native code puts on the x87 stack, when no rule gives
// what it is there. dmd does not round some values: see `keepsExcess`. And its
// code can use a variable from a register that has the value of before an
// assignment, in the rest of the function, when the operand of a conversion to
// that stack has the assignment.
private void checkStackValue(Reading)(ref Reading reading, in Value value) {
    if (value.isConstant || value.basic == BasicType.real_)
        return;
    if (value.hasExcess)
        reading.notImplemented(
            reading.unrounded,
            "a `float` or a `double` with more bits than its type",
        );
    if (reading.hasAssignment)
        reading.notImplemented(
            reading.unrounded,
            "a conversion to `real` after an assignment in one statement",
        );
}


// Whether native code can have more bits of `value`, a number, after a cast to
// the floating point type `type` than that has.
package bool hasExcessAs(in Value value, in BasicType type)
    @safe @nogc nothrow pure
{
    return !value.isConstant && type != BasicType.real_
        && (value.hasExcess || isNarrower(type, value.basic));
}


// Whether the floating point type `type` does not have each value of `from`.
private bool isNarrower(in BasicType type, in BasicType from)
    @safe @nogc nothrow pure
{
    const size = type.factsOf.size;
    const fromSize = from.factsOf.size;
    // An integer needs a type with twice its bytes.
    return from.isFloating ? size < fromSize : size < 2 * fromSize;
}


// What D converts `value` to when it looks for it in a cast to a floating point
// type: it does so for an integer.
private Conversions conversionsOfOperand(in Value value)
    @safe @nogc nothrow pure
{
    import snakebite.frontends.rules.conversions: conversionsOf;

    if (!value.isInteger)
        return Conversions.init;
    const inner = conversionsOf(value);
    // A constant is no cast any more after dmd folds it.
    return Conversions(
        inner.asWritten,
        inner.folded,
        value.isConstant ? Value.init.conversions.folded : inner.folded,
        inner.enum_,
    );
}


// Whether the code of a cast to `type` can give another value than D: D casts
// each arm of a `?:` alone, and a constant keeps the precision of a `real`
// there. The code casts the value that the arms have stored.
private bool losesArm(in Value value, in BasicType type)
    @safe @nogc nothrow pure
{
    const rounded = value.rounded;
    if (value.isInteger)
        return rounded.isCast;
    if (type.factsOf.size > value.basic.factsOf.size || !type.isFloating)
        return rounded.isInexactIn(value.basic);
    return rounded.isTwiceRounded;
}


// What the constant arms of the `?:` at `node`, a value of `type`, lose when code
// stores them.
package Value.Rounded roundedArms(Reading)(
    ref Reading reading,
    in Value first,
    in Value second,
    in BasicType type,
    in NodeIndex node,
) {
    import std.algorithm.comparison: max;

    Value.Rounded result;
    void add(in Value arm) {
        // See `Value.isOfCast`. dmd also casts an arm to the type of the `?:`.
        if (!type.isFloating && (arm.basic != type || arm.isOfCast))
            return;
        const rounded = arm.isConstant
            ? roundedConstant(*reading.elaboration, arm)
            : arm.rounded;
        result.needed = max(result.needed, rounded.needed);
        result.isTwiceRounded =
            result.isTwiceRounded || rounded.isTwiceRounded;
        result.isCast = result.isCast || rounded.isCast;
    }
    add(first);
    add(second);
    if (result.isKnown)
        reading.roundedChoice = node;
    return result;
}


private Value.Rounded roundedConstant(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Value constant,
) {
    Value.Rounded result;
    // Each integer up to this one is a `float`, and most constants are small.
    enum maxExact = 1UL << float.mant_dig;
    if (constant.isInteger && constant.constant + maxExact <= 2 * maxExact)
        return result;
    if (constant.isInteger) {
        if (!isLossless(constant, BasicType.float_))
            result.needed = neededFor(isLossless(constant, BasicType.double_));
        return result;
    }
    if (!constant.isFloating)
        return result;
    const value = realOf(elaboration, constant);
    const single = cast(float) value;
    const double_ = cast(double) value;
    // A NaN has the same bits in each type.
    if (single == value || value != value)
        return result;
    result.needed = neededFor(double_ == value);
    result.isTwiceRounded = cast(float) double_ != single;
    return result;
}


// What dmd makes of the constant `value` in a cast to the integer type `type`.
private ulong integerOf(in real value, in BasicType type)
    @safe @nogc nothrow pure
{
    import snakebite.failure.report: internalFailure;

    final switch (type) with (BasicType) {
        case byte_, short_, long_:
            return cast(long) value;
        case ubyte_, char_, ushort_, wchar_, ulong_:
            return cast(ulong) value;
        case int_:
            return cast(int) value;
        case uint_, dchar_:
            return cast(uint) value;
        case void_, bool_, float_, double_, real_, null_, noreturn_:
            internalFailure("a cast of a number to a type that is no integer");
    }
}


private Value.Rounded.Needed neededFor(in bool isDouble)
    @safe @nogc nothrow pure
{
    with (Value.Rounded.Needed)
        return isDouble ? double_ : real_;
}


// Whether a constant with the value of the integer constant `value` is in the
// floating point type `type`: D converts it with no cast only then.
package bool isLossless(in Value value, in BasicType type)
    @safe @nogc nothrow pure
{
    const isUnsigned = value.basic.factsOf.isUnsigned;
    bool isIn(T)() {
        if (isUnsigned)
            return cast(ulong) cast(T) value.constant == value.constant;
        const number = cast(long) value.constant;
        return cast(long) cast(T) number == number;
    }
    if (type == BasicType.float_)
        return isIn!float;
    return type == BasicType.double_ ? isIn!double : isIn!real;
}


// Whether `operands` are numbers, and one of them is a floating point one.
package bool areFloating(in Operands operands) @safe @nogc nothrow pure {
    return operands.left.isNumber && operands.right.isNumber
        && (operands.left.isFloating || operands.right.isFloating);
}


// `operands`, two numbers, converted to the type that D gives both.
package Operands unifiedNumbers(Reading)(
    ref Reading reading,
    in Operands operands,
) {
    import snakebite.frontends.rules.expressions: castTo;
    import snakebite.frontends.rules.types: commonType;

    const type = commonType(operands.left.basic, operands.right.basic);
    return Operands(
        reading.settled(castTo(reading, operands.left, type)),
        reading.settled(castTo(reading, operands.right, type)),
    );
}


// The value of the arithmetic operator `operator` on `operands`, two values of
// one floating point type. The code can write it to `wanted`.
package Value floatingArithmetic(Reading)(
    ref Reading reading,
    in Operator operator,
    in Operands operands,
    in CodeWriter.Destination wanted = unplaced,
) {
    import snakebite.language.operators.floating: keepsExcess;

    const type = operands.type;
    if (operands.isUnreachable)
        return Value.unreachable(Type(type));
    if (operands.areConstant) {
        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        const value = folded(
            operator,
            realOf(*elaboration, operands.left),
            realOf(*elaboration, operands.right),
        );
        return floatingConstant(*elaboration, value, Type(type));
    }
    // While dmd compiles, it computes with a `real`.
    stopNext(reading, reading.unrounded, StoppedOperation.floating);
    if (operator == Operator.modulo) {
        if (keepsExcess(/*isRemainder*/ true, type.factsOf)) {
            checkStackValue(reading, operands.left);
            checkStackValue(reading, operands.right);
        }
        // The instruction has no form with a destination of its own.
        const left = reading.owned(operands.left).place;
        const right = reading.placeOf(operands.right);
        reading.floatingRemainder(left, right, type.factsOf.size);
        // `auto`: the rules say how native code has it.
        auto remainder = Value.ofPlace(left, type);
        remainder.computed = computedIn(type);
        return remainder;
    }
    // `auto`: the rules say what is left of the bits.
    auto result = operator == Operator.multiply && hasMinusOne(reading, operands)
        ? negatedOther(reading, operands, wanted)
        : combined(reading, operator, operands, wanted);
    result.hasExcess = type != BasicType.real_;
    result.computed = computedIn(type);
    return result;
}


// Whether one of `operands` is the constant -1. Native code changes the sign of
// the other one then, also that of a NaN, which a multiplication keeps.
private bool hasMinusOne(Reading)(ref Reading reading, in Operands operands) {
    import std.algorithm.searching: any;
    import std.range: only;

    return only(operands.left, operands.right).any!(operand =>
        operand.isConstant && realOf(*reading.elaboration, operand) == -1
    );
}


// The operand that is no constant, with the other sign. It goes to `wanted`
// when that has a place.
private Value negatedOther(Reading)(
    ref Reading reading,
    in Operands operands,
    in CodeWriter.Destination wanted,
) {
    const operand = operands.left.isConstant ? operands.right : operands.left;
    if (!wanted.isNull)
        reading.store(operand, wanted.get);
    const place = wanted.isNull ? reading.owned(operand).place : wanted.get;
    reading.negateFloating(place, operand.basic.factsOf.size);
    return Value.ofPlace(place, operand.type);
}


// The result of the instruction for `operator`. It goes to `wanted` when that
// has a place.
private Value combined(Reading)(
    ref Reading reading,
    in Operator operator,
    in Operands operands,
    in CodeWriter.Destination wanted,
) {
    import snakebite.backends.bytecode.writer: floatingHandler;
    import snakebite.frontends.rules.operators:
        arithmeticOf, writeCombination;

    // `auto`: a handler is a pointer to a function that changes the frame.
    auto handler = floatingHandler(arithmeticOf(operator));
    writeCombination(reading, handler, operands, wanted);
    return wanted.isNull
        ? reading.lastResult(Type(operands.type))
        : Value.ofPlace(wanted.get, operands.type);
}


// How native code has the result of an operation on the floating point type
// `type`.
package Value.Computed computedIn(in BasicType type) @safe @nogc nothrow pure {
    return type == BasicType.real_ ? Value.Computed.no : Value.Computed.yes;
}


// `run(zero)`, where `zero` has the floating point type that `type` is.
package auto withFloating(alias run)(in BasicType type) {
    import snakebite.failure.report: internalFailure;

    final switch (type) with (BasicType) {
        case float_:
            return run(float(0));
        case double_:
            return run(double(0));
        case real_:
            return run(real(0));
        case void_, bool_, byte_, ubyte_, short_, ushort_, int_, uint_, long_,
                ulong_, char_, wchar_, dchar_, null_, noreturn_:
            internalFailure("this type is no floating point type");
    }
}


private real folded(in Operator operator, in real left, in real right)
    @safe @nogc nothrow pure
{
    import snakebite.backends.bytecode.writer: Arithmetic;
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.operators: arithmeticOf;

    final switch (operator.arithmeticOf) with (Arithmetic) {
        case add: return left + right;
        // dmd writes it this way, and the sign of a NaN shows it.
        case subtract: return left + negated(right);
        case multiply: return left * right;
        case divide: return left / right;
        case modulo: return left % right;
        case bitAnd, bitOr, bitXor:
            internalFailure("this operator has no floating point operands");
    }
}


// A compiler can replace `a + -b` with `a - b`, which gives a NaN another sign.
// It cannot do that when it does not see the `-`.
pragma(inline, false)
private real negated(in real value) @safe @nogc nothrow pure {
    return -value;
}


// The value of the comparison `operator` of `operands`, two values of one
// floating point type.
package Value floatingComparison(Reading)(
    ref Reading reading,
    in Operator operator,
    in Operands operands,
) {
    import snakebite.backends.bytecode.writer: floatingComparisonHandler;
    import snakebite.frontends.rules.operators:
        comparisonOf, isIdentity, writeCombination;

    if (operands.isUnreachable)
        return Value.unreachable(Type(BasicType.bool_));
    if (operands.areConstant)
        return Value.ofConstant(
            foldedComparison(reading, operator, operands),
            BasicType.bool_,
        );
    if (operator.isIdentity)
        return identity(reading, operator, operands);
    checkZeroComparison(reading, operator, operands);
    // `auto`: a handler is a pointer to a function that changes the frame.
    auto handler = floatingComparisonHandler(comparisonOf(operator));
    writeCombination(reading, handler, operands, unplaced);
    return reading.lastResult(Type(BasicType.bool_));
}


// Stops when `operator` compares one of `operands`, two values of one floating
// point type, with zero and dmd does that in its own manner.
package void checkZeroComparison(Reading)(
    ref Reading reading,
    in Operator operator,
    in Operands operands,
) {
    import snakebite.frontends.rules.operators: isIdentity, isOrder;
    import snakebite.frontends.rules.value: Truth;

    if (operator.isOrder || operator.isIdentity)
        return;
    if (operands.right.truth == Truth.alwaysFalse)
        checkZeroTest(reading, operands.left, Value.Computed.yes);
    if (operands.left.truth == Truth.alwaysFalse)
        checkZeroTest(reading, operands.right, Value.Computed.yes);
}


package bool foldedComparison(Reading)(
    ref Reading reading,
    in Operator operator,
    in Operands operands,
) {
    import snakebite.backends.bytecode.vm: Comparison;
    import snakebite.frontends.rules.operators: comparisonOf, isIdentity;
    import snakebite.frontends.syntax.reals: RealBits;

    const left = realOf(*reading.elaboration, operands.left);
    const right = realOf(*reading.elaboration, operands.right);
    if (operator.isIdentity) {
        const isSame = RealBits.of(left) == RealBits.of(right);
        return isSame == (operator == Operator.identical);
    }
    final switch (comparisonOf(operator)) with (Comparison) {
        case lessThan: return left < right;
        case lessOrEqual: return left <= right;
        case greaterThan: return left > right;
        case greaterOrEqual: return left >= right;
        case equal: return left == right;
        case notEqual: return left != right;
    }
}


// `is` or `!is`: whether the two values have the same bytes.
private Value identity(Reading)(
    ref Reading reading,
    in Operator operator,
    in Operands operands,
) {
    import snakebite.language.operators.equality: EqualityPlan;

    const left = reading.owned(operands.left).place;
    reading.compareValues(
        EqualityPlan.ofFloating(operands.type.factsOf.size),
        left,
        reading.placeOf(operands.right),
        /*isNegated*/ operator == Operator.notIdentical,
    );
    return Value.ofPlace(left, BasicType.bool_);
}


// `-a` or `+a` for the floating point value `operand`.
package Value floatingUnary(Reading)(
    ref Reading reading,
    in Operator operator,
    in Value operand,
) {
    if (operator == Operator.complement)
        return reading.invalid;
    // D puts the operand in the place of `+a`.
    if (operator == Operator.plus)
        return operand;
    if (operand.isConstant) {
        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        const value = -realOf(*elaboration, operand);
        return floatingConstant(*elaboration, value, operand.type);
    }
    if (operand.isUnreachable)
        return Value.unreachable(operand.type);
    const place = reading.owned(operand).place;
    reading.negateFloating(place, operand.basic.factsOf.size);
    // `auto`: it keeps the bits of the operand.
    auto result = Value.ofPlace(place, operand.type);
    result.hasExcess = operand.hasExcess;
    result.computed = computedIn(operand.basic);
    return result;
}


// The value of a compound assignment to the number `target`, whose operation
// has a floating point type. `before` has the value of `target` from before the
// code of `step` ran. `isStored` says whether that code has an operation of
// `Reading.addStackStore`.
package Value floatingAssignment(Reading)(
    ref Reading reading,
    in Operator operator,
    in Value target,
    in Value before,
    in Value step,
    in bool isStored,
) {
    import snakebite.frontends.rules.assignments: destinationOf;
    import snakebite.frontends.rules.expressions: castTo;
    import snakebite.frontends.rules.operators: isArithmeticOperator;
    import snakebite.frontends.rules.types: commonType;
    import snakebite.language.operators.floating:
        losesLowestBit, operationSizeFor, readsPromotedFirst;

    if (!operator.isArithmeticOperator)
        return reading.invalid;
    if (target.isUnreachable)
        return target;
    const operationType = commonType(target.basic, step.basic);
    const targetSize = target.basic.factsOf.size;
    const operationSize = operationType.factsOf.size;
    const crossesKind = !target.isFloating;
    const isUlong = target.basic == BasicType.ulong_;
    const type = crossesKind
        ? floatingTypeOf(operationSizeFor(isUlong, operationSize))
        : operationType;
    const isReadFirst =
        readsPromotedFirst(crossesKind, targetSize, operationSize);
    const old = isReadFirst ? before : target;
    const isDouble = losesLowestBit(isUlong, operationSize);
    // Native code has it as a `double` on the x87 stack, or stores it.
    const number = !isDouble
        ? old
        : isStored
            ? castTo(reading, old, BasicType.double_)
            : withoutLowestBit(reading, old);
    // `auto`: it is no value that an expression gives.
    auto left = reading.settled(number);
    left.hasExcess = false;
    const operands = Operands(
        reading.settled(castTo(reading, left, type)),
        // The step first gets the type of the operation, and then the one that
        // the code uses.
        reading.settled(castTo(
            reading,
            asStep(reading, step, operationType, type),
            type,
        )),
    );
    const isInPlace = type == target.basic;
    // `auto`: native code rounds it before the cast to the type of the target.
    auto result = floatingArithmetic(
        reading,
        operator,
        operands,
        isInPlace ? destinationOf(target) : unplaced,
    );
    result.hasExcess = false;
    const isWritten = isInPlace && operator != Operator.modulo;
    if (!isWritten)
        reading.store(castTo(reading, result, target.basic), target.place);
    return target;
}


// `step`, the right side of a compound assignment, as one of `type`, the type of
// the operation. A constant is rounded to it when code computes with one of
// `other`.
private Value asStep(Reading)(
    ref Reading reading,
    in Value step,
    in BasicType type,
    in BasicType other,
) {
    import snakebite.frontends.rules.expressions: castTo;

    const converted = castTo(reading, step, type);
    if (!converted.isConstant || type == other)
        return converted;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const value = realOf(*elaboration, converted);
    return floatingConstant(
        *elaboration,
        type.withFloating!(zero => real(cast(typeof(zero)) value)),
        Type(type),
    );
}


// The `ulong` `number`, or for one above `long.max` two times its half, where a
// half that is not whole becomes odd.
private Value withoutLowestBit(Reading)(
    ref Reading reading,
    in Value number,
) {
    import snakebite.backends.bytecode.vm: CompareKind, Comparison;
    import snakebite.frontends.rules.operators: resultOf;

    const one = Value.ofConstant(1, BasicType.ulong_);
    const result = reading.owned(number);
    CodeWriter.PendingJumps small;
    reading.addPending(small, reading.branchOnComparison(
        Comparison.lessOrEqual,
        CompareKind.unsigned,
        /*jumpWhen*/ true,
        result.place,
        reading.constantOf(Value.ofConstant(long.max, BasicType.ulong_)),
        ulong.sizeof,
    ));
    Value apply(in Operator operator, in Value left, in Value right) {
        return reading.settled(
            resultOf(reading, operator, Operands(left, right)),
        );
    }
    const half = apply(Operator.unsignedShiftRight, result, one);
    const last = apply(Operator.bitAnd, result, one);
    const odd = apply(Operator.bitOr, half, last);
    reading.store(apply(Operator.shiftLeft, odd, one), result.place);
    reading.resolveHere(small);
    return result;
}


// The floating point type with `size` bytes.
private BasicType floatingTypeOf(in size_t size) @safe @nogc nothrow pure {
    if (size == float.sizeof)
        return BasicType.float_;
    return size == double.sizeof ? BasicType.double_ : BasicType.real_;
}
