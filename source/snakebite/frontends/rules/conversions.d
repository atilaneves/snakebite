module snakebite.frontends.rules.conversions;


private:


import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.value: Conversions, Targets, Value;
import snakebite.frontends.syntax.representation:
    BasicType, isIntegerOrVoid;


// Whether D converts `value` to `type` with no cast. `type` is not `void`.
package Targets.Answer implicitConversion(in Value value, in BasicType type)
    @safe @nogc nothrow pure
{
    // Most values have the type already.
    return value.basic == type && value.isUsable
        ? Targets.Answer.permitted
        : conversionsOf(value).asWritten.answerFor(type);
}


// All that D converts `value` to with no cast.
package Conversions conversionsOf(in Value value) @safe @nogc nothrow pure {
    if (!value.isUsable)
        return Conversions.init;
    // Not `auto`, which is `const` here: it gets the targets of the value
    // itself.
    Conversions result = value.conversions;
    // The arms say what a `?:` converts to, and not its type or its range.
    if (value.isChoice)
        return result;
    const own = value.isConstant
        ? targetsOfConstant(value.basic, value.range)
        : targetsOfType(value.basic) | targetsOfRange(value);
    result.asWritten = result.asWritten | own;
    result.operandFolded = result.operandFolded | own;
    result.folded = result.folded | own;
    return result;
}


// `value` when its type is enough for a conversion, as after a cast to that
// type.
package Value asResult(in Value value) @safe @nogc nothrow pure {
    const own = conversionsOf(value);
    const type = targetsOfType(value.basic);
    // `auto`: it gets the targets of the type.
    auto result = value.reinterpreted(value.type);
    result.conversions = Conversions(
        type | own.asWritten,
        type | own.operandFolded,
        type | own.folded,
    );
    result.isChoice = false;
    result.rounded = Value.init.rounded;
    return result;
}


// `value` after dmd folds its expression: a cast of a constant is then a
// constant.
package Value folded(in Value value) @safe @nogc nothrow pure {
    // `auto`: it loses what the expression shows.
    auto result = value.reinterpreted(value.type);
    if (value.isConstant)
        result.isChoice = false;
    result.conversions = value.isConstant
        ? Conversions.init
        : Conversions(
            value.conversions.folded,
            value.conversions.folded,
            value.conversions.folded,
        );
    return result;
}


// What D converts `value` to after it casts it to another type. `result` is the
// value after the cast.
package Conversions conversionsAfterCast(in Value value, in Value result)
    @safe @nogc nothrow pure
{
    const before = conversionsOf(value);
    const type = targetsOfType(result.basic);
    if (!value.isChoice) {
        Conversions after;
        after.asWritten = type | before.asWritten;
        after.operandFolded = type | before.folded;
        // Only its value counts for a constant.
        if (!result.isConstant)
            after.folded = before.folded;
        return after;
    }

    // D casts each arm of a `?:` alone, and no rule here knows the arms any
    // more. Nothing is certain but what the result itself shows, unless the
    // cast keeps the values of the arms.
    const isKept = value.range.isExact && value.range.fits(result.basic);
    const possible = isKept
        ? before.asWritten.doubted
        : targetsWhere!(to => Targets.Answer.undecided);
    // The type of a folded constant does not always count, so a type that
    // only the type gives is not certain.
    const targets = targetsOfConstant(result.basic, Range.of(result.basic))
        | targetsOfRange(result) | type.doubted | possible;
    return Conversions(targets, targets, targets);
}


// D converts a value of an integer type to each integer type that is not
// narrower. `bool` is narrower than each other type.
private Targets targetsOfType(in BasicType from) @safe @nogc nothrow pure {
    return targetsOfTypes[from];
}


// The rules ask for them at each operand and at each cast.
private immutable targetsOfTypes = () {
    import std.traits: EnumMembers;

    Targets[EnumMembers!BasicType.length] result;
    foreach (from; EnumMembers!BasicType)
        if (from.isIntegerOrVoid)
            result[from] = wideTargetsOf(from);
    return result;
}();


private Targets wideTargetsOf(in BasicType from) @safe @nogc nothrow pure {
    return targetsWhere!(
        to => to == from || (to != BasicType.bool_
            && (from == BasicType.bool_ || to.sizeOf >= from.sizeOf))
            ? Targets.Answer.permitted
            : Targets.Answer.refused
    );
}


// D also converts a value to a type that has each value of its range.
private Targets targetsOfRange(in Value value) @safe @nogc nothrow pure {
    if (!value.range.isExact)
        return targetsWhere!(to => Targets.Answer.undecided);
    if (value.range.isSmall)
        return targetsOfSmall(value.range);
    return targetsWhere!(
        to => value.range.fits(to)
            ? Targets.Answer.permitted
            : Targets.Answer.refused
    );
}


// Whether each value is one that all types but `bool` have, as most values are.
// The answers are then known with no look at each type.
private bool isSmall(in Range range) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.bound: Bound;

    return range.least >= Bound.zero && range.isUpTo(maxAscii);
}


private Targets targetsOfSmall(in Range range) @safe @nogc nothrow pure
in (range.isSmall)
{
    enum all = targetsWhere!(to => Targets.Answer.permitted);
    enum allButBool = targetsWhere!(
        to => to == BasicType.bool_
            ? Targets.Answer.refused
            : Targets.Answer.permitted
    );
    return range.fits(BasicType.bool_) ? all : allButBool;
}


// D converts a constant of the type `from` that is in `range` to a type that
// has its value. The sign has no effect for a type with 32 bits or more that
// is not narrower.
private Targets targetsOfConstant(in BasicType from, in Range range)
    @safe @nogc nothrow pure
{
    if (range.isSmall)
        return targetsOfSmall(range);
    return targetsWhere!(
        to => isTargetOfConstant(from, range, to)
            ? Targets.Answer.permitted
            : Targets.Answer.refused
    );
}


private bool isTargetOfConstant(
    in BasicType from,
    in Range range,
    in BasicType to,
) @safe @nogc nothrow pure {
    if (to == from)
        return true;
    if (to == BasicType.dchar_)
        return range.fits(to);
    // The code units of two encodings are the same only for ASCII, and for
    // UTF-16 below the surrogates.
    const isWide = from == BasicType.wchar_ || from == BasicType.dchar_;
    if (to == BasicType.char_ && isWide)
        return range.isUpTo(maxAscii);
    if (to == BasicType.wchar_ && from == BasicType.dchar_
            && !range.isUpTo(maxBeforeSurrogates) && range.isUpTo(maxSurrogate))
        return false;
    return range.fits(to)
        || (to.sizeOf >= int.sizeof && to.sizeOf >= from.sizeOf);
}


private enum ulong maxAscii = 0x7F;
private enum ulong maxBeforeSurrogates = 0xD7FF;
private enum ulong maxSurrogate = 0xDFFF;


private Targets targetsWhere(alias answerFor)() @safe @nogc nothrow pure {
    import std.traits: EnumMembers;

    Targets result;
    foreach (type; EnumMembers!BasicType)
        if (type != BasicType.void_ && type.isIntegerOrVoid)
            result.add(type, answerFor(type));
    return result;
}


private size_t sizeOf(in BasicType type) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.types: factsOf;

    return type.factsOf.size;
}
