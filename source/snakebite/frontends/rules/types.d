module snakebite.frontends.rules.types;


private:


import snakebite.frontends.syntax.representation: BasicType;
import snakebite.native.value: TypeFacts;


// The layout of a value of `type`. One of `void` has no bytes. The rules ask it
// for each value that code moves.
pragma(inline, true)
package(snakebite.frontends) TypeFacts factsOf(in BasicType type)
    @safe @nogc nothrow pure
{
    return factsOfEach[type];
}


private immutable TypeFacts[BasicType.max + 1] factsOfEach = () {
    import std.traits: EnumMembers;

    TypeFacts[BasicType.max + 1] result;
    static foreach (type; EnumMembers!BasicType)
        result[type] = computedFacts(type);
    return result;
}();


private TypeFacts computedFacts(in BasicType type) @safe @nogc nothrow pure {
    TypeFacts integral(T)() {
        return TypeFacts(
            size: T.sizeof,
            alignment: T.alignof,
            isIntegral: true,
            isUnsigned: __traits(isUnsigned, T),
            canHoldAddress: false,
        );
    }

    TypeFacts floating(T)() {
        return TypeFacts(
            size: T.sizeof,
            alignment: T.alignof,
            canHoldAddress: false,
        );
    }

    TypeFacts complex(T)() {
        enum numComponents = 2;
        return TypeFacts(
            size: numComponents * T.sizeof,
            alignment: T.alignof,
            canHoldAddress: false,
        );
    }

    enum ofVoid = TypeFacts(size: 0, alignment: 1, canHoldAddress: false);

    final switch (type) with (BasicType) {
        case void_: return ofVoid;
        case bool_: return integral!bool;
        case byte_: return integral!byte;
        case ubyte_: return integral!ubyte;
        case short_: return integral!short;
        case ushort_: return integral!ushort;
        case int_: return integral!int;
        case uint_: return integral!uint;
        case long_: return integral!long;
        case ulong_: return integral!ulong;
        case char_: return integral!char;
        case wchar_: return integral!wchar;
        case dchar_: return integral!dchar;
        case float_, ifloat_: return floating!float;
        case double_, idouble_: return floating!double;
        case real_, ireal_: return floating!real;
        case cfloat_: return complex!float;
        case cdouble_: return complex!double;
        case creal_: return complex!real;
        // No expression with one of these types has a value in the frame.
        case null_, noreturn_: return TypeFacts.init;
    }
}


// The type of an operand of `type` after the integer promotions.
package BasicType promoted(in BasicType type) @safe @nogc nothrow pure {
    if (type == BasicType.dchar_)
        return BasicType.uint_;
    const isNarrow = type < BasicType.int_ || type == BasicType.char_
        || type == BasicType.wchar_;
    return isNarrow ? BasicType.int_ : type;
}


// The real floating point type with the same precision as `type`, which is a
// floating point type.
package BasicType realPartOf(in BasicType type) @safe @nogc nothrow pure {
    import snakebite.failure.report: internalFailure;

    final switch (type) with (BasicType) {
        case float_, ifloat_, cfloat_: return float_;
        case double_, idouble_, cdouble_: return double_;
        case real_, ireal_, creal_: return real_;
        case void_, bool_, byte_, ubyte_, short_, ushort_, int_, uint_, long_,
                ulong_, char_, wchar_, dchar_, null_, noreturn_:
            internalFailure("this type is no floating point type");
    }
}


// The type that two operands of an operator are converted to (the usual
// arithmetic conversions). `BasicType` has the integer and real floating point
// types after promotion in the order that decides it.
package BasicType commonType(in BasicType left, in BasicType right)
    @safe @nogc nothrow pure
{
    import snakebite.frontends.syntax.representation:
        isComplex, isFloating, isImaginary;
    import std.algorithm.comparison: max;

    if (!left.isImaginary && !left.isComplex && !right.isImaginary
            && !right.isComplex)
        return max(left.promoted, right.promoted);
    const leftPrecision = left.isFloating ? left.realPartOf : BasicType.float_;
    const rightPrecision =
        right.isFloating ? right.realPartOf : BasicType.float_;
    const precision = max(leftPrecision, rightPrecision);
    if (left.isComplex || right.isComplex)
        return complexOf(precision);
    if (left.isImaginary && right.isImaginary)
        return imaginaryOf(precision);
    return precision;
}


private BasicType imaginaryOf(in BasicType realType) @safe @nogc nothrow pure {
    import snakebite.failure.report: internalFailure;

    final switch (realType) with (BasicType) {
        case float_: return ifloat_;
        case double_: return idouble_;
        case real_: return ireal_;
        case void_, bool_, byte_, ubyte_, short_, ushort_, int_, uint_, long_,
                ulong_, char_, wchar_, dchar_, ifloat_, idouble_, ireal_,
                cfloat_, cdouble_, creal_, null_, noreturn_:
            internalFailure("this type is no real floating point type");
    }
}


private BasicType complexOf(in BasicType realType) @safe @nogc nothrow pure {
    import snakebite.failure.report: internalFailure;

    final switch (realType) with (BasicType) {
        case float_: return cfloat_;
        case double_: return cdouble_;
        case real_: return creal_;
        case void_, bool_, byte_, ubyte_, short_, ushort_, int_, uint_, long_,
                ulong_, char_, wchar_, dchar_, ifloat_, idouble_, ireal_,
                cfloat_, cdouble_, creal_, null_, noreturn_:
            internalFailure("this type is no real floating point type");
    }
}


// The type of a `?:` whose arms have two different types, `first` and
// `second`.
package BasicType commonTypeOfArms(in BasicType first, in BasicType second)
    @safe @nogc nothrow pure
in (first != second)
{
    return first.isCharacter && second.isCharacter
        ? BasicType.dchar_
        : commonType(first, second);
}


package bool isCharacter(in BasicType type) @safe @nogc nothrow pure {
    return type >= BasicType.char_ && type <= BasicType.dchar_;
}


// The bits of `value` as a value of `type`, extended to 64 bits.
package ulong normalised(in ulong value, in BasicType type)
    @safe @nogc nothrow pure
{
    import snakebite.failure.report: internalFailure;

    final switch (type) with (BasicType) {
        case bool_: return value != 0;
        case byte_: return cast(byte) value;
        case ubyte_: return cast(ubyte) value;
        case short_: return cast(short) value;
        case ushort_: return cast(ushort) value;
        case int_: return cast(int) value;
        case uint_: return cast(uint) value;
        case long_, ulong_: return value;
        case char_: return cast(char) value;
        case wchar_: return cast(wchar) value;
        case dchar_: return cast(dchar) value;
        case void_, float_, double_, real_, ifloat_, idouble_, ireal_, cfloat_,
                cdouble_, creal_, null_, noreturn_:
            internalFailure("the bits of a value that is not an integer");
    }
}
