module snakebite.frontends.rules.value;


private:


import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.syntax.numbers: Slot;
import snakebite.frontends.syntax.representation: BasicType;


private struct TypeSet {
    private uint _bits;

    private bool has(in BasicType type) const @safe @nogc nothrow pure {
        return (_bits & 1U << type) != 0;
    }

    private void add(in BasicType type) @safe @nogc nothrow pure {
        _bits |= 1U << type;
    }

    // `&` gives the types that both sets have, and `|` the types that one of
    // them has.
    private TypeSet opBinary(string op)(in TypeSet other) const
        @safe @nogc nothrow pure
    if (op == "&" || op == "|")
    {
        return TypeSet(mixin("_bits " ~ op ~ " other._bits"));
    }
}


// The types that D converts an expression to with no cast.
package struct Targets {
    package enum Answer {
        refused,
        permitted,
        // Only what dmd finds for the expression gives the answer, and this
        // frontend does not have it.
        undecided,
    }

    private TypeSet _permitted;
    // It can also have types that are permitted.
    private TypeSet _undecided;

    package Answer answerFor(in BasicType type) const
        @safe @nogc nothrow pure
    {
        if (_permitted.has(type))
            return Answer.permitted;
        return _undecided.has(type) ? Answer.undecided : Answer.refused;
    }

    package void add(in BasicType type, in Answer answer)
        @safe @nogc nothrow pure
    {
        final switch (answer) with (Answer) {
            case refused:
                break;
            case permitted:
                _permitted.add(type);
                break;
            case undecided:
                _undecided.add(type);
                break;
        }
    }

    // The same types, but none of them is certain.
    package Targets doubted() const @safe @nogc nothrow pure {
        return Targets(TypeSet.init, _permitted | _undecided);
    }

    // The targets of both, or of one of them.
    package Targets opBinary(string op)(in Targets other) const
        @safe @nogc nothrow pure
    if (op == "&" || op == "|")
    {
        const permitted =
            mixin("_permitted " ~ op ~ " other._permitted");
        const possible = mixin(
            "(_permitted | _undecided) " ~ op
                ~ " (other._permitted | other._undecided)",
        );
        return Targets(permitted, possible);
    }
}


// The targets of an expression because of what it was made of: D looks through
// a cast, and at each arm of `?:`. dmd folds the constants of the expression
// while it looks for an answer, and a folded constant has fewer targets: for
// example `cast(uint) -1` converts to `byte`, and 4294967295 does not. So the
// targets depend on what dmd has folded.
package struct Conversions {
    // With nothing folded.
    package Targets asWritten;
    // With the operand of the outermost cast folded.
    package Targets operandFolded;
    // With all folded.
    package Targets folded;
}


// What the rules know of an expression after they read it: its type, and
// where its value is. No tree of the expression is kept.
package(snakebite.frontends) struct Value {
    package enum Kind : ubyte {
        // The expression has the type `void`, or is not valid D.
        none,
        constant,
        // In the frame, at `place`.
        stored,
        // The last instruction makes the value, and its destination is not
        // set yet.
        result,
    }

    package Kind kind;
    package BasicType type;
    // The variable whose storage is `place`, or none. Such a value changes
    // when the variable does, and no instruction may use its storage.
    package Slot variable;
    // The value of a constant, as `normalised` gives it.
    package ulong constant;
    package size_t place;
    package Range range;
    // The conversions that the type and the range do not show.
    package Conversions conversions;
    // Whether this is the value of a `?:`. D casts each arm of it alone.
    package bool isChoice;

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

    package bool isConstant() const @safe @nogc nothrow pure {
        return kind == Kind.constant;
    }

    // Whether the expression has a value that an operator can use.
    package bool isUsable() const @safe @nogc nothrow pure {
        return kind >= Kind.constant;
    }
}
