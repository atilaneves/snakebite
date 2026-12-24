module snakebite.frontends.rules.value;


private:


import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.syntax.representation: BasicType;


package struct TypeSet {
    private uint _bits;

    package bool has(in BasicType type) const @safe @nogc nothrow pure {
        return (_bits & 1U << type) != 0;
    }

    package void add(in BasicType type) @safe @nogc nothrow pure {
        _bits |= 1U << type;
    }

    // The types that both sets have.
    package TypeSet opBinary(string op : "&")(in TypeSet other) const
        @safe @nogc nothrow pure
    {
        return TypeSet(_bits & other._bits);
    }
}


// What the rules know of an expression after they read it: its type, and
// where its value is. No tree of the expression is kept.
package(snakebite.frontends) struct Value {
    package enum Kind : ubyte {
        // The expression is not valid D.
        invalid,
        // The expression has the type `void`.
        none,
        constant,
        // In the frame, at `place`.
        stored,
        // The last instruction makes the value, and its destination is not
        // set yet.
        result,
    }

    // The value of `variable` for a value that is not the one of a variable.
    package enum uint noVariable = uint.max;

    package Kind kind;
    package BasicType type;
    // The slot of the variable whose storage is `place`. Such a value changes
    // when the variable does, and no instruction may use its storage.
    package uint variable = noVariable;
    // The value of a constant, as `normalised` gives it.
    package ulong constant;
    package size_t place;
    package Range range;
    // The types that the value converts to because of what it was made of: D
    // looks through a cast, and at each arm of `?:`.
    package TypeSet convertsTo;

    package static Value ofConstant(in ulong constant, in BasicType type)
        @safe @nogc nothrow pure
    {
        import snakebite.frontends.rules.types: normalised;

        Value value;
        value.kind = Kind.constant;
        value.type = type;
        value.constant = constant.normalised(type);
        value.range = Range.ofConstant(value.constant, type);
        return value;
    }

    package static Value ofPlace(in size_t place, in BasicType type)
        @safe @nogc nothrow pure
    {
        Value value;
        value.kind = Kind.stored;
        value.type = type;
        value.place = place;
        value.range = Range.of(type);
        return value;
    }

    package static Value ofResult(in BasicType type, in Range range)
        @safe @nogc nothrow pure
    {
        Value value;
        value.kind = Kind.result;
        value.type = type;
        value.range = range;
        return value;
    }

    package static Value none() @safe @nogc nothrow pure {
        Value value;
        value.kind = Kind.none;
        value.type = BasicType.void_;
        return value;
    }

    package bool isConstant() const @safe @nogc nothrow pure {
        return kind == Kind.constant;
    }

    // Whether the expression has a value that an operator can use.
    package bool isUsable() const @safe @nogc nothrow pure {
        return kind >= Kind.constant;
    }
}
