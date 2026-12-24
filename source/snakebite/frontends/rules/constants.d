module snakebite.frontends.rules.constants;


private:


import snakebite.frontends.rules.types: factsOf, normalised;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.representation: BasicType, Operator;


// The value of an operator with one constant operand.
package Value folded(in Operator operator, in Value operand)
    @safe @nogc nothrow pure
{
    const value = operand.constant;
    const result = operator == Operator.negate ? -value
        : operator == Operator.complement ? ~value : value;
    return Value.ofConstant(result, operand.type);
}


// The value of an operator with two constant operands of one type. It is
// invalid where dmd refuses the operation: a division by zero and a quotient
// that does not fit.
package Value folded(in Operator operator, in Value left, in Value right)
    @safe @nogc nothrow pure
in (left.type == right.type)
{
    const type = left.type;
    const isUnsigned = type.factsOf.isUnsigned;
    const a = left.constant;
    const b = right.constant;

    Value of(in ulong result) {
        return Value.ofConstant(result, type);
    }
    Value truth(in bool result) {
        return Value.ofConstant(result, BasicType.bool_);
    }

    final switch (operator) with (Operator) {
        // D has no `~` for two integers.
        case none, negate, plus, complement, concatenate:
            return Value.init;
        case add: return of(a + b);
        case subtract: return of(a - b);
        case multiply: return of(a * b);
        case divide, modulo: {
            const isRemainder = operator == modulo;
            if (b == 0)
                return Value.init;
            if (isUnsigned)
                return of(isRemainder ? a % b : a / b);
            if (b == ulong.max) {
                // The least value has no negation in its type.
                if (a != 0 && (-a).normalised(type) == a)
                    return Value.init;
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
