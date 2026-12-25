module snakebite.frontends.rules.constants;


private:


import snakebite.frontends.rules.types: factsOf, normalised;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.representation: BasicType, Operator;


// The value of an operator with one constant operand.
package Value folded(in Operator operator, in Value operand)
    @safe @nogc nothrow pure
{
    import snakebite.failure.report: internalFailure;

    const value = operand.constant;
    final switch (operator) with (Operator) {
        case negate: return Value.ofConstant(-value, operand.basic);
        case complement: return Value.ofConstant(~value, operand.basic);
        case plus: return operand;
        case none, add, subtract, multiply, divide, modulo, bitAnd, bitOr,
                bitXor, shiftLeft, shiftRight, unsignedShiftRight, lessThan,
                lessOrEqual, greaterThan, greaterOrEqual, equal, notEqual,
                concatenate:
            internalFailure("this operator does not have one operand");
    }
}


// The value of an operator with two constant operands of one type. It is null
// where dmd refuses the operation: a division by zero and a quotient that does
// not fit.
package imported!"std.typecons".Nullable!Value folded(
    in Operator operator,
    in Value left,
    in Value right,
) @safe @nogc nothrow pure
in (left.basic == right.basic)
{
    import snakebite.failure.report: internalFailure;
    import std.typecons: nullable, Nullable;

    const type = left.basic;
    const isUnsigned = type.factsOf.isUnsigned;
    const a = left.constant;
    const b = right.constant;

    Nullable!Value of(in ulong result) {
        return Value.ofConstant(result, type).nullable;
    }
    Nullable!Value truth(in bool result) {
        return Value.ofConstant(result, BasicType.bool_).nullable;
    }

    final switch (operator) with (Operator) {
        case none, negate, plus, complement, concatenate:
            internalFailure("this operator does not have two operands");
        case add: return of(a + b);
        case subtract: return of(a - b);
        case multiply: return of(a * b);
        case divide, modulo: {
            const isRemainder = operator == modulo;
            if (b == 0)
                return Nullable!Value.init;
            if (isUnsigned)
                return of(isRemainder ? a % b : a / b);
            if (cast(long) b == -1) {
                // The least value has no negation in its type.
                if (a != 0 && (-a).normalised(type) == a)
                    return Nullable!Value.init;
                return of(isRemainder ? 0 : -a);
            }
            const dividend = cast(long) a;
            const divisor = cast(long) b;
            return of(isRemainder ? dividend % divisor : dividend / divisor);
        }
        case bitAnd: return of(a & b);
        case bitOr: return of(a | b);
        case bitXor: return of(a ^ b);
        case shiftLeft: return of(a << b);
        case shiftRight:
            return of(isUnsigned ? a >> b : cast(long) a >> b);
        case unsignedShiftRight: {
            // The value of `int` is sign-extended: its own bits count.
            const bits = type == BasicType.int_ ? cast(uint) a : a;
            return of(bits >> b);
        }
        case equal: return truth(a == b);
        case notEqual: return truth(a != b);
        case lessThan:
            return truth(isUnsigned ? a < b : cast(long) a < cast(long) b);
        case lessOrEqual:
            return truth(isUnsigned ? a <= b : cast(long) a <= cast(long) b);
        case greaterThan:
            return truth(isUnsigned ? a > b : cast(long) a > cast(long) b);
        case greaterOrEqual:
            return truth(isUnsigned ? a >= b : cast(long) a >= cast(long) b);
    }
}
