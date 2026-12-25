module snakebite.frontends.syntax.reals;


// Floating point values in the text. dmd computes with each of them, also with
// one of `float`, as with a `real`, so this does it too.
private:


import snakebite.frontends.syntax.representation: BasicType;


// The bits of a `real`. Two of them are equal when they are the same value:
// `-0.0` is not `0.0`, and a NaN is equal to itself.
package(snakebite.frontends) struct RealBits {
    package(snakebite.frontends) ulong fraction;
    package(snakebite.frontends) ushort signAndExponent;

    private static union Both {
        private real value;
        private RealBits bits;
    }

    package(snakebite.frontends) static RealBits of(in real value)
        @trusted @nogc nothrow pure
    {
        Both both;
        both.value = value;
        return both.bits;
    }

    package(snakebite.frontends) real value() const
        @trusted @nogc nothrow pure
    {
        Both both;
        both.bits = this;
        return both.value;
    }
}


// The value of the literal `text` of `type`, or null when it is too large or
// too small for the type. dmd reads a literal with these functions of C, and
// the ones of Phobos can give another last bit.
package imported!"std.typecons".Nullable!RealBits realOf(
    in char[] text,
    in BasicType type,
) @safe nothrow {
    import core.stdc.errno: errno, ERANGE;
    import core.stdc.stdlib: strtod, strtof, strtold;
    import std.array: array;
    import std.algorithm.iteration: filter;
    import std.range: chain, only;
    import std.typecons: nullable, Nullable;
    import std.utf: byCodeUnit;

    const digits = text.byCodeUnit
        .filter!(c => c != '_')
        .chain("\0".byCodeUnit)
        .array;

    // C stops at the suffix.
    auto parsed(alias parse)(out bool isOutOfRange) @trusted {
        errno = 0;
        const value = parse(&digits[0], null);
        isOutOfRange = errno == ERANGE;
        return value;
    }
    // For these two types, D permits a value that has lost some of its bits.
    bool isLost(alias parse)() {
        bool isOutOfRange;
        const value = parsed!parse(isOutOfRange);
        return isOutOfRange && (value == 0 || value == value.infinity);
    }
    bool isRealOut;
    const value = parsed!strtold(isRealOut);
    // dmd does not refuse a `real` for this.
    const isRefused = type != BasicType.real_
        && (isRealOut || (type == BasicType.float_
            ? isLost!strtof
            : isLost!strtod));
    return isRefused
        ? Nullable!RealBits.init
        : RealBits.of(value).nullable;
}
