module snakebite.frontends.rules.types;


private:


import snakebite.frontends.syntax.representation: BasicType;
import snakebite.native.value: TypeFacts;


// The layout of a value of `type`. One of `void` has no bytes.
package(snakebite.frontends) TypeFacts factsOf(in BasicType type)
    @safe @nogc nothrow pure
{
    TypeFacts integral(T)() {
        TypeFacts facts = {
            size: T.sizeof,
            alignment: T.alignof,
            isIntegral: true,
            isUnsigned: __traits(isUnsigned, T),
            canHoldAddress: false,
        };
        return facts;
    }

    enum TypeFacts ofVoid = {
        size: 0,
        alignment: 1,
        canHoldAddress: false,
    };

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
    }
}


// The type of an operand of `type` after the integer promotions.
package BasicType promoted(in BasicType type) @safe @nogc nothrow pure {
    return type < BasicType.int_ ? BasicType.int_ : type;
}


// The type that two operands of an operator are converted to (the usual
// arithmetic conversions). `BasicType` has the types after promotion in the
// order that decides it.
package BasicType commonType(in BasicType left, in BasicType right)
    @safe @nogc nothrow pure
{
    import std.algorithm.comparison: max;

    return max(left.promoted, right.promoted);
}


// The bits of `value` as a value of `type`, extended to 64 bits.
package ulong normalised(in ulong value, in BasicType type)
    @safe @nogc nothrow pure
{
    final switch (type) with (BasicType) {
        case void_: return 0;
        case bool_: return value != 0;
        case byte_: return cast(byte) value;
        case ubyte_: return cast(ubyte) value;
        case short_: return cast(short) value;
        case ushort_: return cast(ushort) value;
        case int_: return cast(int) value;
        case uint_: return cast(uint) value;
        case long_, ulong_: return value;
    }
}
