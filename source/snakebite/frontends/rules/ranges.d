module snakebite.frontends.rules.ranges;


private:


import snakebite.frontends.rules.bound: Bound;
import snakebite.frontends.syntax.representation:
    BasicType, isIntegerOrVoid, Operator;


// The values that an integer expression can have, as dmd finds them. D
// converts an expression to a narrower type without a cast when each of them
// fits, so the bounds are a part of the language: a bound that is better than
// the one of dmd is as wrong as one that is worse. So each function here
// follows the steps of dmd.
package struct Range {
    // The two bounds. The signs are together, so that a range is small: the
    // rules copy one for each operand.
    private align(uint.alignof) ulong _leastLow;
    private align(uint.alignof) ulong _greatestLow;
    private bool _isLeastNegative;
    private bool _isGreatestNegative;
    // Whether these are the bounds that dmd finds. If not, no conversion can
    // depend on them.
    package bool isExact = true;

    package this(in Bound least, in Bound greatest, in bool isExact = true)
        @safe @nogc nothrow pure
    {
        _leastLow = least.low;
        _greatestLow = greatest.low;
        _isLeastNegative = least.isNegative;
        _isGreatestNegative = greatest.isNegative;
        this.isExact = isExact;
    }

    package Bound least() const @safe @nogc nothrow pure {
        return Bound(_leastLow, _isLeastNegative);
    }

    package Bound greatest() const @safe @nogc nothrow pure {
        return Bound(_greatestLow, _isGreatestNegative);
    }

    // The values of `type`. Each new value asks it.
    package static Range of(in BasicType type) @safe @nogc nothrow pure {
        return rangeOfEach[type];
    }

    private static Range computedOf(in BasicType type)
        @safe @nogc nothrow pure
    {
        const mask = maskOf(type);
        if (type == BasicType.dchar_)
            return Range(Bound.zero, Bound.notNegative(dchar.max));
        if (isUnsigned(type))
            return Range(Bound.zero, Bound.notNegative(mask));
        const greatest = mask >> 1;
        return Range(Bound.negative(~greatest), Bound.notNegative(greatest));
    }

    package static Range ofConstant(in ulong value, in BasicType type)
        @safe @nogc nothrow pure
    {
        const isNegative = !isUnsigned(type) && cast(long) value < 0;
        const bound = Bound(value, isNegative);
        return Range(bound, bound);
    }

    package bool fits(in BasicType type) const @safe @nogc nothrow pure {
        const all = of(type);
        return least >= all.least && greatest <= all.greatest;
    }

    // Whether no value is more than `most`.
    package bool isUpTo(in ulong most) const @safe @nogc nothrow pure {
        return greatest <= Bound.notNegative(most);
    }

    // The range after a cast to `type`.
    package Range castTo(in BasicType type) const @safe @nogc nothrow pure {
        // `auto`: it gets the bounds.
        auto result = isUnsigned(type)
            ? castToUnsigned(maskOf(type))
            : castToSigned(maskOf(type));
        if (type == BasicType.dchar_)
            result = result.limited(Bound.notNegative(dchar.max));
        result.isExact = isExact;
        return result;
    }

    // The range with no bound above `most`.
    private Range limited(in Bound most) const @safe @nogc nothrow pure {
        import std.algorithm.comparison: min;

        return Range(min(least, most), min(greatest, most));
    }

    // The type has the bits of `mask`. The cast keeps the order of the values
    // when all of them have the same bits above `mask`.
    private Range castToUnsigned(in ulong mask) const
        @safe @nogc nothrow pure
    {
        const isOneChunk = (least.low & ~mask) == (greatest.low & ~mask)
            && least.isNegative == greatest.isNegative;
        return isOneChunk
            ? Range(
                Bound.notNegative(least.low & mask),
                Bound.notNegative(greatest.low & mask),
            )
            : Range(Bound.zero, Bound.notNegative(mask));
    }

    // As above. For a signed type, the values from one minimum to the next one
    // belong together.
    private Range castToSigned(in ulong mask) const @safe @nogc nothrow pure {
        const halfMask = mask >> 1;
        const half = Bound.notNegative(halfMask + 1);

        // The number of the group that `bound` is in.
        Bound chunkOf(in Bound bound) {
            const moved = bound + half;
            return Bound(moved.low & ~mask, moved.isNegative);
        }
        // The value of the low bits of `bound`.
        Bound valueOf(in Bound bound) {
            const bits = bound.low & mask;
            const isNegative = (bits & ~halfMask) != 0;
            return Bound(isNegative ? bits | ~mask : bits, isNegative);
        }

        // Next to the greatest number, the sum above is not in 65 bits.
        const isLeastPast = !least.isNegative && least.low > ~half.low;
        const isGreatestPast = !greatest.isNegative && greatest.low > ~half.low;
        const isOneChunk = isLeastPast == isGreatestPast
            && (isLeastPast || chunkOf(least) == chunkOf(greatest));
        return isOneChunk
            ? Range(valueOf(least), valueOf(greatest))
            : Range(Bound.negative(~halfMask), Bound.notNegative(halfMask));
    }

    private Range opUnary(string op : "~")() const @safe @nogc nothrow pure {
        return Range(~greatest, ~least);
    }

    private bool hasNegative() const @safe @nogc nothrow pure {
        return least.isNegative;
    }

    // Whether the values are on the two sides of zero. The operator `~` of
    // `Bound` can also give two bounds in the wrong order, and dmd treats them
    // as this case.
    private bool isSplit() const @safe @nogc nothrow pure {
        return least.isNegative != greatest.isNegative;
    }

    // The part below zero of a split range.
    private Range negativePart() const @safe @nogc nothrow pure {
        return Range(least, Bound.minusOne);
    }

    // What dmd takes for the part below zero when only one operand of `&` or
    // `|` is split: its upper bound has the bits of -1 and no sign.
    private Range partFromLeast() const @safe @nogc nothrow pure {
        return Range(least, Bound.greatest);
    }

    // The part of a split range that is not below zero.
    private Range positivePart() const @safe @nogc nothrow pure {
        return Range(Bound.zero, greatest);
    }
}


package Range unionOf(in Range left, in Range right)
    @safe @nogc nothrow pure
{
    import std.algorithm.comparison: max, min;

    return Range(
        min(left.least, right.least),
        max(left.greatest, right.greatest),
        left.isExact && right.isExact,
    );
}


// The range of an operator with one operand, whose promoted type is `type`.
package Range rangeOf(
    in Operator operator,
    in Range operand,
    in BasicType type,
) @safe @nogc nothrow pure {
    import snakebite.failure.report: internalFailure;

    // `auto`: it gets `isExact`.
    auto result = () {
        final switch (operator) with (Operator) {
            case plus:
                return Range(operand.least, operand.greatest);
            case negate:
                return Range(-operand.greatest, -operand.least);
            case complement:
                return Range(
                    Bound.minusOne - operand.greatest,
                    Bound.minusOne - operand.least,
                );
            case none, add, subtract, multiply, divide, modulo, bitAnd,
                    bitOr, bitXor, shiftLeft, shiftRight, unsignedShiftRight,
                    lessThan, lessOrEqual, greaterThan, greaterOrEqual,
                    equal, notEqual, identical, notIdentical, concatenate:
                internalFailure("this operator does not have one operand");
        }
    }();
    result.isExact = operand.isExact;
    return result.castTo(type);
}


// The range of an operator that is not a comparison, with a left operand that
// was converted to `type`. So was the right one, unless it is the count of a
// shift.
package Range rangeOf(
    in Operator operator,
    in Range left,
    in Range right,
    in BasicType type,
) @safe @nogc nothrow pure {
    import snakebite.failure.report: internalFailure;

    // `auto`: it gets `isExact`.
    auto result = () {
        final switch (operator) with (Operator) {
            case add:
                return Range(
                    left.least + right.least,
                    left.greatest + right.greatest,
                );
            case subtract:
                return Range(
                    left.least - right.greatest,
                    left.greatest - right.least,
                );
            case multiply:
                return ofCorners!"*"(left, right);
            case divide:
                return quotient(left, right);
            case modulo:
                return remainder(left, right, type);
            case bitAnd:
                return intersection(left, right);
            case bitOr:
                return combination(left, right);
            case bitXor:
                return combination(
                    intersection(left, ~right),
                    intersection(~left, right),
                );
            case shiftLeft:
                return shiftedLeft(left, right);
            case shiftRight:
                return shiftedRight(left, right);
            case unsignedShiftRight:
                return shiftedRight(left.castToUnsigned(maskOf(type)), right);
            case none, negate, plus, complement, lessThan, lessOrEqual,
                    greaterThan, greaterOrEqual, equal, notEqual, identical,
                    notIdentical, concatenate:
                internalFailure("this operator does not have such a range");
        }
    }();
    result.isExact = left.isExact && right.isExact;
    return result.castTo(type);
}


// The bounds of an operation that is monotonic in each operand.
private Range ofCorners(string op)(in Range left, in Range right)
    @safe @nogc nothrow pure
{
    return rangeAround(
        left.least.opBinary!op(right.least),
        left.least.opBinary!op(right.greatest),
        left.greatest.opBinary!op(right.least),
        left.greatest.opBinary!op(right.greatest),
    );
}


private Range rangeAround(in Bound[4] bounds...) @safe @nogc nothrow pure {
    import std.algorithm.comparison: max, min;

    return Range(
        min(bounds[0], bounds[1], bounds[2], bounds[3]),
        max(bounds[0], bounds[1], bounds[2], bounds[3]),
    );
}


private Range quotient(in Range dividend, Range divisor)
    @safe @nogc nothrow pure
{
    if (divisor.least.low == 0 && divisor.greatest.low == 0)
        return Range(Bound.least, Bound.greatest);

    // A bound of the divisor that is zero moves by one, away from zero for the
    // lower one. dmd changes the low bits alone.
    const least = divisor.least;
    const greatest = divisor.greatest;
    if (greatest.low == 0)
        divisor = Range(least, Bound(greatest.low - 1, greatest.isNegative));
    else if (least.low == 0)
        divisor = Range(Bound(least.low + 1, least.isNegative), greatest);

    if (divisor.isSplit)
        // The divisors nearest to zero give the greatest quotients.
        return rangeAround(
            -dividend.least,
            dividend.least,
            -dividend.greatest,
            dividend.greatest,
        );
    if (!dividend.least.isNegative && !dividend.greatest.isNegative
            && !divisor.least.isNegative && !divisor.greatest.isNegative)
        return Range(
            dividend.least / divisor.greatest,
            dividend.greatest / divisor.least,
        );
    return ofCorners!"/"(dividend, divisor);
}


private Range remainder(
    in Range dividend,
    in Range divisor,
    in BasicType type,
) @safe @nogc nothrow pure {
    import std.algorithm.comparison: max, min;

    // The divisor with the greatest magnitude, as a negative number.
    const farthest = divisor.greatest.isNegative
        ? divisor.least
        : min(-divisor.greatest, divisor.least);
    // Only a divisor that is always zero is not less than zero here.
    if (!farthest.isNegative)
        return Range.of(type);

    // A remainder has the sign of the dividend, and is nearer to zero than
    // the divisor and not farther than the dividend.
    const least = farthest + Bound.notNegative(1);
    const greatest = -least;
    return Range(
        dividend.least.isNegative ? max(dividend.least, least) : Bound.zero,
        dividend.greatest.isNegative
            ? Bound.zero
            : min(dividend.greatest, greatest),
    );
}


private Range shiftedLeft(in Range value, in Range count)
    @safe @nogc nothrow pure
{
    const counts = countsOf(count);
    const forLeast = value.least.isNegative ? counts.greatest : counts.least;
    const forGreatest =
        value.greatest.isNegative ? counts.least : counts.greatest;
    return Range(value.least << forLeast, value.greatest << forGreatest);
}


private Range shiftedRight(in Range value, in Range count)
    @safe @nogc nothrow pure
{
    const counts = countsOf(count);
    const forLeast = value.least.isNegative ? counts.least : counts.greatest;
    const forGreatest =
        value.greatest.isNegative ? counts.greatest : counts.least;
    return Range(value.least >> forLeast, value.greatest >> forGreatest);
}


// The counts of a shift: each one when `count` can be negative.
private Range countsOf(in Range count) @safe @nogc nothrow pure {
    enum numBits = 8 * ulong.sizeof;
    return count.hasNegative
        ? Range(Bound.zero, Bound.notNegative(numBits))
        : count;
}


// The range of `&`.
private Range intersection(in Range left, in Range right)
    @safe @nogc nothrow pure
{
    if (!left.isSplit && !right.isSplit)
        return Range(leastOfAnd(left, right), greatestOfAnd(left, right));
    if (left.isSplit && right.isSplit)
        // The least result is of two negative numbers. The greatest is a
        // positive number and -1.
        return Range(
            leastOfAnd(left.negativePart, right.negativePart),
            left.greatest.low > right.greatest.low
                ? left.greatest
                : right.greatest,
        );
    if (left.isSplit)
        return intersection(right, left);
    const negative = right.partFromLeast;
    const positive = right.positivePart;
    return unionOf(
        Range(leastOfAnd(left, negative), greatestOfAnd(left, negative)),
        Range(leastOfAnd(left, positive), greatestOfAnd(left, positive)),
    );
}


// The range of `|`.
private Range combination(in Range left, in Range right)
    @safe @nogc nothrow pure
{
    if (!left.isSplit && !right.isSplit)
        return Range(leastOfOr(left, right), greatestOfOr(left, right));
    if (left.isSplit && right.isSplit)
        // The greatest result is of two positive numbers. The least is a
        // negative number and 0.
        return Range(
            left.least.low < right.least.low ? left.least : right.least,
            greatestOfOr(left.positivePart, right.positivePart),
        );
    if (left.isSplit)
        return combination(right, left);
    const negative = right.partFromLeast;
    const positive = right.positivePart;
    return unionOf(
        Range(leastOfOr(left, negative), greatestOfOr(left, negative)),
        Range(leastOfOr(left, positive), greatestOfOr(left, positive)),
    );
}


private Bound leastOfOr(in Range left, in Range right)
    @safe @nogc nothrow pure
{
    return ~greatestOfAnd(~left, ~right);
}


private Bound leastOfAnd(in Range left, in Range right)
    @safe @nogc nothrow pure
{
    return ~greatestOfOr(~left, ~right);
}


// The bit that the two functions below start at. They go over the bits from
// there, and set each one that a value of each range can give. When a bit of a
// result does not need the bits after it in one operand, that operand can have
// all of them.
private enum ulong highestBit = 1UL << 63;


private Bound greatestOfOr(in Range left, in Range right)
    @safe @nogc nothrow pure
{
    const differing = left.greatest.low ^ right.greatest.low;
    const common = left.greatest.low & right.greatest.low;
    // Not `auto`, which is `const` here: the search changes the bounds.
    ulong leftLeast = left.least.low;
    ulong rightLeast = right.least.low;
    bool isNegative;
    // The operator `~` of `Bound` can give a range whose bounds are in the
    // wrong order, so each combination of signs can be here.
    if (left.greatest.isNegative != right.greatest.isNegative) {
        isNegative = true;
        if (left.greatest.isNegative) {
            if (!left.least.isNegative)
                leftLeast = 0;
            if (!right.least.isNegative)
                rightLeast = 0;
        }
    } else if (left.least.isNegative && right.least.isNegative)
        isNegative = true;
    else if (left.greatest.isNegative)
        return Bound.greatest;

    ulong result;
    for (auto bit = highestBit; bit != 0; bit >>= 1) {
        if (differing & bit) {
            result |= bit;
            if (left.greatest.low & bit) {
                if ((leftLeast & bit) == 0)
                    leftLeast = 0;
            } else if ((rightLeast & bit) == 0)
                rightLeast = 0;
        } else if (leftLeast & rightLeast & bit)
            result |= bit;
        else if (common & bit) {
            // One operand can have the bit, and the other one all bits after
            // it.
            result |= bit | (bit - 1);
            break;
        }
    }
    return Bound(result, isNegative);
}


private Bound greatestOfAnd(in Range left, in Range right)
    @safe @nogc nothrow pure
{
    // Not `auto`, which is `const` here: the search changes the bounds.
    ulong leftLeast = left.least.low;
    ulong rightLeast = right.least.low;
    ulong leftGreatest = left.greatest.low;
    ulong rightGreatest = right.greatest.low;
    ulong result;
    for (auto bit = highestBit; bit != 0; bit >>= 1) {
        if (leftGreatest & rightGreatest & bit) {
            result |= bit;
            if ((leftLeast & bit) == 0)
                leftLeast = 0;
            if ((rightLeast & bit) == 0)
                rightLeast = 0;
        } else if ((leftLeast & bit) == 0 && (leftGreatest & bit) != 0)
            leftGreatest |= bit - 1;
        else if ((rightLeast & bit) == 0 && (rightGreatest & bit) != 0)
            rightGreatest |= bit - 1;
    }
    const isNegative = left.greatest.isNegative && right.greatest.isNegative;
    return Bound(result, isNegative);
}


private bool isUnsigned(in BasicType type) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.types: factsOf;

    return type.factsOf.isUnsigned;
}


// A type that is no integer type has the values of `long` here: no rule reads
// them.
private immutable Range[BasicType.max + 1] rangeOfEach = () {
    import std.traits: EnumMembers;

    Range[BasicType.max + 1] result;
    static foreach (type; EnumMembers!BasicType) {{
        const isInteger = type.isIntegerOrVoid && type != BasicType.void_;
        result[type] = Range.computedOf(isInteger ? type : BasicType.long_);
    }}
    return result;
}();


// The bits that a value of `type` can have.
private ulong maskOf(in BasicType type) @safe @nogc nothrow pure {
    import core.stdc.limits: CHAR_BIT;
    import snakebite.frontends.rules.types: factsOf;

    if (type == BasicType.bool_)
        return 1;
    const numUnusedBits = CHAR_BIT * (ulong.sizeof - type.factsOf.size);
    return ulong.max >> numUnusedBits;
}
