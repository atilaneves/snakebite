module snakebite.frontends.rules.conversions;


private:


import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.types: promoted;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value:
    Conversions, EnumTarget, Targets, Value;
import snakebite.frontends.syntax.representation:
    BasicType, isIntegerOrVoid, Qualifiers;
import std.algorithm.comparison: min;


// Whether D converts `value` to `type` with no cast. `type` is not `void`.
package Targets.Answer implicitConversion(in ref Value value, in BasicType type)
    @safe @nogc nothrow pure
{
    // Most values have the type already.
    return value.basic == type && value.isTypedOperand
        ? Targets.Answer.permitted
        : conversionsOf(value).asWritten.answerFor(type);
}


// All that D converts `value` to with no cast.
package Conversions conversionsOf(in ref Value value) @safe @nogc nothrow pure {
    if (!value.isTypedOperand)
        return Conversions.init;
    // Not `auto`, which is `const` here: it gets the targets of the value
    // itself.
    Conversions result = value.conversions;
    result.enum_ = enumTargetOf(value);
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
package Value asResult(in ref Value value) @safe @nogc nothrow pure {
    const own = conversionsOf(value);
    const type = targetsOfType(value.basic);
    // `auto`: it gets the targets of the type.
    auto result = value.reinterpreted(value.type);
    result.conversions = Conversions(
        type | own.asWritten,
        type | own.operandFolded,
        type | own.folded,
        own.enum_,
    );
    result.isChoice = false;
    result.rounded = Value.init.rounded;
    return result;
}


// `value` after dmd folds its expression: a cast of a constant is then a
// constant.
package Value folded(in ref Value value) @safe @nogc nothrow pure {
    // `auto`: it loses what the expression shows.
    auto result = value.reinterpreted(value.foldedType);
    if (value.isConstant)
        result.isChoice = false;
    result.conversions = value.isConstant
        ? Conversions.init
        : Conversions(
            value.conversions.folded,
            value.conversions.folded,
            value.conversions.folded,
            enumTargetOf(result),
        );
    return result;
}


// The enum that D converts `value` to: its own type is the first one.
package EnumTarget enumTargetOf(in ref Value value) @safe @nogc nothrow pure {
    return value.type.isEnumOfIntegers && !value.conversions.enum_.isFolded
        ? EnumTarget(value.type, EnumTarget.Match.exact)
        : value.conversions.enum_;
}


// Each type with integers that is not a basic one is an enum.
private bool isEnumOfIntegers(in Type type) @safe @nogc nothrow pure {
    return !type.isBasic && type.basicOfValues.isIntegerOrVoid;
}


// The enum that D converts the integer `value` to after a cast to `type`: see
// `castTo` in `dcast.d` of dmd.
package EnumTarget enumTargetAfterCast(in ref Value value, in Type type)
    @safe @nogc nothrow pure
{
    if (value.type == type)
        return value.conversions.enum_;
    const target = enumTargetOf(value);
    if (target.isNone)
        return target;
    with (EnumTarget.Match) {
        // D casts each arm of a `?:` alone. Only the arm that it always chooses
        // is known here.
        if (value.isChoice)
            return target.with_(
                target.isFolded && !isCopied(target.type, type)
                    ? converts
                    : undecided
            );
        if (isCopied(value.type, type))
            return value.conversions.enum_;
        // dmd replaces a cast of a constant that is itself a cast, and then the
        // enum is lost: that depends on what it has looked for before.
        const isInner = value.isConstant && value.type.isBasic;
        return target.with_(
            min(target.match, isInner ? undecided : converts),
        );
    }
}


// Whether dmd makes no cast of an integer of the type `from` to the type `to`,
// but changes the type of the expression.
private bool isCopied(in Type from, in Type to) @safe @nogc nothrow pure {
    return from.plain == to.plain
        || to == from.withQualifiers(
            cast(Qualifiers) (from.qualifiers | Qualifiers.const_),
        );
}


// As above, for the operand `value` of an operator that gives both operands the
// type `type`. `isKept` says whether dmd leaves this one as it is.
package EnumTarget enumTargetOfOperand(
    in ref Value value,
    in BasicType type,
    in bool isKept,
) @safe @nogc nothrow pure {
    return isKept
        ? enumTargetOf(value).withoutFolded
        : enumTargetAfterCast(value, Type(type)).withoutFolded;
}


// Whether dmd leaves an operand of the type `own` as it is when the other one
// has the type `other`: see `typeMerge` in `dcast.d`.
package bool isKeptBeside(in Type own, in Type other)
    @safe @nogc nothrow pure
{
    const basic = own.basicOfValues;
    if (basic != basic.promoted)
        return false;
    if (own.isEnumOfIntegers && own.unqualified == other.unqualified)
        return true;
    const promotedOther = other.basicOfValues.promoted;
    const qualifiers = promotedOther == other.basicOfValues
        ? other.qualifiers
        : Qualifiers.none;
    return promotedOther == basic && own.qualifiers == qualifiers;
}


// The enum that D converts `?:` with an unknown condition, `&`, `|` or `^` to:
// D converts both operands, whose targets are `left` and `right`.
package EnumTarget enumTargetOfBoth(in EnumTarget left, in EnumTarget right)
    @safe @nogc nothrow pure
{
    if (left.isNone || right.isNone)
        return EnumTarget.init;
    const both = min(left.match, right.match);
    // One of the enums can have the other one as its base.
    const isOne = left.type.unqualified == right.type.unqualified
        && (left.type == right.type || both != EnumTarget.Match.exact);
    return left.with_(isOne ? both : EnumTarget.Match.undecided);
}


// The same target for an expression that has `target` for a part of it.
private EnumTarget withoutFolded(in EnumTarget target)
    @safe @nogc nothrow pure
{
    return target.isFolded
        ? target.with_(EnumTarget.Match.exact)
        : target;
}


// What D converts `value` to after it casts it to another type. `result` is the
// value after the cast.
package Conversions conversionsAfterCast(
    in ref Value value,
    in ref Value result,
) @safe @nogc nothrow pure {
    const before = conversionsOf(value);
    const enum_ = enumTargetAfterCast(value, Type(result.basic));
    const type = targetsOfType(result.basic);
    if (!value.isChoice) {
        Conversions after;
        after.enum_ = enum_;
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
    return Conversions(targets, targets, targets, enum_);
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
private Targets targetsOfRange(in ref Value value) @safe @nogc nothrow pure {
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
