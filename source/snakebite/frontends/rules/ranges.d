module snakebite.frontends.rules.ranges;


private:


import snakebite.frontends.syntax.representation: BasicType, Operator;
import std.array: staticArray;
import std.int128: Int128;


// The values that an integer expression can have. D converts an expression to
// a narrower type without a cast when each of them fits.
package struct Range {
    package Int128 min;
    package Int128 max;
    // Whether these are the bounds that dmd finds. If not, they are wider: a
    // range that fits is an answer, and one that does not fit is none.
    package bool isExact = true;

    package static Range of(in BasicType type) @safe @nogc nothrow pure {
        if (type == BasicType.bool_)
            return Range(wide(0), wide(1));
        const width = bitsOf(type);
        if (isUnsigned(type))
            return Range(wide(0), (wide(1) << width) - wide(1));
        const half = wide(1) << (width - 1);
        return Range(-half, half - wide(1));
    }

    package static Range ofConstant(in ulong value, in BasicType type)
        @safe @nogc nothrow pure
    {
        const number = isUnsigned(type)
            ? Int128(value) : Int128(cast(long) value);
        return Range(number, number);
    }

    package bool fits(in BasicType type) const @safe @nogc nothrow pure {
        const all = of(type);
        return min >= all.min && max <= all.max;
    }

    private bool isAllOf(in BasicType type) const @safe @nogc nothrow pure {
        const all = of(type);
        return min == all.min && max == all.max;
    }

    // The range after a cast to `type`. The cast keeps the order of the values
    // when all of them have the same bits above `type`.
    package Range castTo(in BasicType type) const @safe @nogc nothrow pure {
        const all = of(type);
        if (fits(type) || type == BasicType.bool_)
            return type == BasicType.bool_ ? all : this;
        const width = bitsOf(type);
        // For a signed type a chunk of values starts at its minimum.
        const offset = all.min;
        const chunk = (min - offset) >> width;
        if (chunk != (max - offset) >> width)
            return Range(all.min, all.max, isExact);
        const base = chunk << width;
        return Range(min - base, max - base, isExact);
    }
}


package Range unionOf(in Range left, in Range right)
    @safe @nogc nothrow pure
{
    return Range(
        least(left.min, right.min),
        greatest(left.max, right.max),
        left.isExact && right.isExact,
    );
}


// The range of an operator with one operand, whose promoted type is `type`.
package Range rangeOf(
    in Operator operator, in Range operand, in BasicType type,
) @safe @nogc nothrow pure {
    const minusOne = wide(-1);
    const result = operator == Operator.negate
        ? Range(-operand.max, -operand.min, operand.isExact)
        : operator == Operator.complement
        ? Range(minusOne - operand.max, minusOne - operand.min,
            operand.isExact)
        : operand;
    return result.castTo(type);
}


// The range of an operator that is not a comparison, with two operands that
// were converted to `type`.
package Range rangeOf(
    in Operator operator, in Range left, in Range right, in BasicType type,
) @safe @nogc nothrow pure {
    auto result = Range.of(type);
    result.isExact = false;
    switch (operator) with (Operator) {
        case add:
            result = Range(left.min + right.min, left.max + right.max);
            break;
        case subtract:
            result = Range(left.min - right.max, left.max - right.min);
            break;
        case multiply:
            result = ofCorners!product(left, right);
            break;
        case divide:
            result = quotient(left, right, type);
            break;
        case modulo:
            result = remainder(left, right, type);
            break;
        case bitAnd:
            result = intersection(left, right, type);
            break;
        case bitOr, bitXor:
            result = combination(operator, left, right, type);
            break;
        case shiftLeft, shiftRight, unsignedShiftRight:
            result = shifted(operator, left, right, type);
            break;
        default:
    }
    result.isExact = result.isExact && left.isExact && right.isExact;
    return result.castTo(type);
}


// The bounds of an operation that is monotonic in each operand.
private Range ofCorners(alias operation)(in Range left, in Range right) {
    const first = operation(left.min, right.min);
    auto result = Range(first, first);
    foreach (corner; [
        operation(left.min, right.max),
        operation(left.max, right.min),
        operation(left.max, right.max),
    ].staticArray) {
        result.min = least(result.min, corner);
        result.max = greatest(result.max, corner);
    }
    return result;
}


// The product, or the nearest bound when it does not fit in 65 bits: a cast of
// a range that wide to a type of 64 bits gives all of the type.
private Int128 product(in Int128 left, in Int128 right)
    @safe @nogc nothrow pure
{
    const zero = wide(0);
    if (left == zero || right == zero)
        return zero;
    const limit = wide(1) << 65;
    const isNegative = (left < zero) != (right < zero);
    const size = magnitude(left) > limit / magnitude(right)
        ? limit : magnitude(left) * magnitude(right);
    return isNegative ? -size : size;
}


private Range quotient(in Range left, in Range right, in BasicType type)
    @safe @nogc nothrow pure
{
    const zero = wide(0);
    const one = wide(1);
    if (right.min == zero && right.max == zero)
        return Range.of(type);

    static Int128 divided(in Int128 a, in Int128 b) {
        return a / b;
    }
    // Zero is no divisor, so the ones nearest to it are -1 and 1.
    if (right.min >= zero || right.max <= zero) {
        const divisors = Range(
            right.min == zero ? one : right.min,
            right.max == zero ? -one : right.max,
        );
        return ofCorners!divided(left, divisors);
    }
    return unionOf(
        ofCorners!divided(left, Range(right.min, -one)),
        ofCorners!divided(left, Range(one, right.max)),
    );
}


private Range remainder(in Range left, in Range right, in BasicType type)
    @safe @nogc nothrow pure
{
    const zero = wide(0);
    if (right.min == zero && right.max == zero)
        return Range.of(type);
    // The remainder has the sign of the left operand.
    const largest =
        greatest(magnitude(right.min), magnitude(right.max)) - wide(1);
    return Range(
        left.min < zero ? greatest(left.min, -largest) : zero,
        left.max > zero ? least(left.max, largest) : zero,
    );
}


// The range of `&`.
private Range intersection(in Range left, in Range right, in BasicType type)
    @safe @nogc nothrow pure
{
    const zero = wide(0);
    if (left.min < zero && right.min < zero) {
        auto result = bitsOfBoth(left, right);
        // With -1 on the other side, the result is each value of the type.
        const minusOne = wide(-1);
        result.isExact = (left.isAllOf(type) && right.max >= minusOne)
            || (right.isAllOf(type) && left.max >= minusOne);
        return result;
    }
    const max = left.min < zero ? right.max
        : right.min < zero ? left.max
        : least(left.max, right.max);
    return Range(zero, max, left.isAllOf(type) || right.isAllOf(type));
}


// The range of `|` and `^`.
private Range combination(
    in Operator operator, in Range left, in Range right, in BasicType type,
) @safe @nogc nothrow pure {
    const zero = wide(0);
    auto result = bitsOfBoth(left, right);
    // With an operand that can be each value of the type, the result can be
    // almost each one, so it fits in no narrower type. A `|` with an operand
    // that is always negative is the exception.
    result.isExact = (left.isAllOf(type) || right.isAllOf(type))
        && (operator == Operator.bitXor
            || (left.max >= zero && right.max >= zero));
    return result;
}


// The values that have no more significant bits than those of both ranges.
private Range bitsOfBoth(in Range left, in Range right)
    @safe @nogc nothrow pure
{
    const zero = wide(0);
    const min = least(left.min, right.min);
    const max = greatest(left.max, right.max);
    auto limit = wide(1);
    while (limit <= max || -limit > min)
        limit = limit << 1;
    return Range(min < zero ? -limit : zero, limit - wide(1));
}


private Range shifted(
    in Operator operator, in Range left, in Range count, in BasicType type,
) @safe @nogc nothrow pure {
    const last = wide(bitsOf(type) - 1);
    const isInRange = count.min >= wide(0) && count.max <= last;
    const counts = isInRange ? count : Range(wide(0), last);

    static Int128 up(in Int128 value, in Int128 count) {
        return product(value, wide(1) << cast(uint) count.data.lo);
    }
    static Int128 down(in Int128 value, in Int128 count) {
        return value >> cast(uint) count.data.lo;
    }
    if (operator == Operator.shiftLeft)
        return ofCorners!up(left, counts);
    const value = operator == Operator.unsignedShiftRight
        ? left.castTo(unsignedOf(type)) : left;
    return ofCorners!down(value, counts);
}


private BasicType unsignedOf(in BasicType type) @safe @nogc nothrow pure {
    return type == BasicType.int_ ? BasicType.uint_
        : type == BasicType.long_ ? BasicType.ulong_ : type;
}


private uint bitsOf(in BasicType type) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.types: factsOf;

    enum bitsPerByte = 8;
    return cast(uint) type.factsOf.size * bitsPerByte;
}


private bool isUnsigned(in BasicType type) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.types: factsOf;

    return type.factsOf.isUnsigned;
}


private Int128 least(in Int128 a, in Int128 b) @safe @nogc nothrow pure {
    return b < a ? b : a;
}


private Int128 greatest(in Int128 a, in Int128 b) @safe @nogc nothrow pure {
    return a < b ? b : a;
}


private Int128 magnitude(in Int128 value) @safe @nogc nothrow pure {
    return value < wide(0) ? -value : value;
}


// A bound of 128 bits: `long` and `ulong` values and their sums fit.
private Int128 wide(in long value) @safe @nogc nothrow pure {
    return Int128(value);
}
