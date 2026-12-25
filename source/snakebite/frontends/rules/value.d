module snakebite.frontends.rules.value;


private:


import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.syntax.numbers: LocalIndex;
import snakebite.frontends.syntax.representation:
    BasicType, isOfFunctions;


private struct TypeSet {
    // A bit for each type of the rules for functions. The rules copy the sets
    // of a value for each operand, so they are small.
    private ushort _bits;

    private bool has(in BasicType type) const @safe @nogc nothrow pure {
        return (_bits & 1U << type) != 0;
    }

    private void add(in BasicType type) @safe @nogc nothrow pure
    in (type.isOfFunctions)
    {
        _bits |= cast(ushort) (1U << type);
    }

    // `&` gives the types that both sets have, and `|` the types that one of
    // them has.
    private TypeSet opBinary(string op)(in TypeSet other) const
        @safe @nogc nothrow pure
    if (op == "&" || op == "|")
    {
        const bits = mixin("_bits " ~ op ~ " other._bits");
        return TypeSet(cast(ushort) bits);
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


// Whether a value is true whatever the program does. The expression that gives
// it can still have effects.
package enum Truth {
    unknown,
    alwaysFalse,
    alwaysTrue,
}


package Truth truthOf(in bool value) @safe @nogc nothrow pure {
    return value ? Truth.alwaysTrue : Truth.alwaysFalse;
}


// Whether D sees an expression as `a = b`, which it refuses as a condition: it
// is usually a `==` with a fault.
package enum Assignment {
    none,
    // It is the arm of a `?:` that D does not choose. D refuses this too, but
    // for the condition of a loop.
    inDroppedArm,
    itself,
}


// What the rules know of an expression after they read it: its type, and
// where its value is. No tree of the expression is kept.
package(snakebite.frontends) struct Value {
    @safe @nogc nothrow pure:

    private enum Location : ubyte {
        // No code gives the value: the expression has the type `void`, it is
        // not valid D, or nothing uses it.
        nowhere,
        constant,
        // In the frame.
        stored,
        // The last instruction makes the value, and its destination is not
        // set yet.
        result,
    }

    // The bits of a constant, as `normalised` gives them, or the place in the
    // frame of a stored value. The rules copy a value for each operand, so this is
    // no `SumType`: such a field makes D assign the whole value field by field
    // and not as one block.
    private ulong _payload;
    // The variable whose storage has a stored value, or none. Such a value
    // changes when the variable does, and no instruction may use its storage.
    private LocalIndex _variable;
    private Location _location;
    package BasicType type;
    package Range range;
    // The conversions that the type and the range do not show.
    package Conversions conversions;
    // Whether this is the value of a `?:`. D casts each arm of it alone.
    package bool isChoice;
    package Assignment assignment;
    // What D knows of the truth of a value that is no constant.
    private Truth _truth;

    package static Value ofConstant(in ulong constant, in BasicType type) {
        import snakebite.frontends.rules.types: normalised;

        const bits = constant.normalised(type);
        Value value;
        value._payload = bits;
        value._location = Location.constant;
        value.type = type;
        value.range = Range.ofConstant(bits, type);
        return value;
    }

    package static Value ofPlace(in size_t place, in BasicType type) {
        return ofVariable(LocalIndex.init, place, type);
    }

    // The value of `variable`, whose storage is at `place`.
    package static Value ofVariable(
        in LocalIndex variable,
        in size_t place,
        in BasicType type,
    ) {
        Value value;
        value._payload = place;
        value._variable = variable;
        value._location = Location.stored;
        value.type = type;
        value.range = Range.of(type);
        return value;
    }

    package static Value ofResult(in BasicType type, in Range range) {
        Value value;
        value._location = Location.result;
        value.type = type;
        value.range = range;
        return value;
    }

    // A value of `type` that nothing uses and that is no constant.
    package static Value unused(in BasicType type) {
        Value value;
        value.type = type;
        return value;
    }

    // The same value at `place`, which is not the storage of a variable.
    package Value movedTo(in size_t place) const {
        // Not `auto`, which is `const` here: it gets the place.
        Value value = this;
        value._payload = place;
        value._variable = LocalIndex.init;
        value._location = Location.stored;
        return value;
    }

    // The same value when its code is there but nothing uses it.
    package Value withNoUse() const {
        if (isConstant)
            return this;
        // Not `auto`, which is `const` here.
        Value value = this;
        value._payload = 0;
        value._variable = LocalIndex.init;
        value._location = Location.nowhere;
        return value;
    }

    // The same value, of which D knows the truth `truth`.
    package Value withTruth(in Truth truth) const
    in (!isConstant)
    {
        // Not `auto`, which is `const` here.
        Value value = this;
        value._truth = truth;
        return value;
    }

    package bool isConstant() const {
        return _location == Location.constant;
    }

    // Whether the last instruction makes the value and has no destination.
    package bool isResult() const {
        return _location == Location.result;
    }

    // Whether the expression has a value that an operator can use.
    package bool isUsable() const {
        return _location != Location.nowhere;
    }

    // The variable whose storage has the value, or none.
    package LocalIndex variable() const {
        return _variable;
    }

    // The bits of a constant, as `normalised` gives them.
    package ulong constant() const {
        import snakebite.failure.report: internalFailure;

        if (!isConstant)
            internalFailure("this value is not a constant");
        return _payload;
    }

    // Where the frame has the value.
    package size_t place() const {
        import snakebite.failure.report: internalFailure;

        if (_location != Location.stored)
            internalFailure("this value is not in the frame");
        return _payload;
    }

    package Truth truth() const {
        return isConstant ? truthOf(constant != 0) : _truth;
    }
}
