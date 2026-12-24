module snakebite.frontends.rules.typeconversions;


private:


import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.representation: BasicType, Qualifiers;


// How well a type or an argument goes where another one is asked for, from
// the worst to the best.
package enum Match : ubyte {
    none,
    // An implicit conversion.
    converts,
    // The same type but for its qualifiers.
    qualifies,
    exact,
}


// How well D converts a value of the type `from` to `to` with no cast, when
// nothing is known of the value.
package Match conversionOf(Host)(
    ref Elaboration!Host elaboration, in Type from, in Type to,
) {
    if (from == to)
        return Match.exact;
    auto types = &elaboration.meanings.types;
    final switch (types.kindOf(from)) with (TypeTable.Kind) {
        case basic:
            return ofBasic(*types, from, to);
        case enum_:
            if (from.unqualified == to.unqualified)
                return Match.qualifies;
            return conversionOf(elaboration, types.nextOf(from), to)
                    == Match.none
                ? Match.none : Match.converts;
        case pointer, dynamicArray:
            return ofSlice(*types, from, to);
        case staticArray:
            return ofStaticArray(elaboration, from, to);
        case associativeArray:
            return constantConversion(*types, from, to);
        case struct_, union_:
            return ofAggregate(elaboration, from, to);
        case functionLiteral:
            return from.unqualified == to.unqualified
                ? Match.qualifies : Match.none;
    }
}


private Match ofBasic(ref TypeTable types, in Type from, in Type to)
    @safe nothrow pure
{
    import snakebite.frontends.rules.types: factsOf;

    if (from.unqualified == to.unqualified) {
        const isSharedChanged =
            (from.qualifiers ^ to.qualifiers) & Qualifiers.shared_;
        return isSharedChanged && !canQualify(from.qualifiers, to.qualifiers)
            ? Match.converts : Match.qualifies;
    }
    if (from.basic == BasicType.noreturn_)
        return Match.converts;
    if (from.basic == BasicType.null_)
        return ofNull(types, to);
    if (!to.isBasic || !from.basic.isArithmetic || !to.basic.isArithmetic
            || to.basic == BasicType.bool_)
        return Match.none;
    if (to.basic.isFloating)
        return Match.converts;
    if (from.basic.isFloating)
        return Match.none;
    return from.basic.factsOf.size <= to.basic.factsOf.size
        ? Match.converts : Match.none;
}


private Match ofNull(ref TypeTable types, in Type to) @safe nothrow pure {
    with (TypeTable.Kind) switch (types.kindOf(to)) {
        case pointer, dynamicArray, associativeArray:
            return Match.qualifies;
        case enum_:
            return ofNull(types, types.nextOf(to));
        default:
            return to.unqualified == Type(BasicType.null_)
                ? Match.qualifies : Match.none;
    }
}


package bool isFloating(in BasicType type) @safe @nogc nothrow pure {
    return type >= BasicType.float_ && type <= BasicType.real_;
}


// Whether the type is `bool`, or the one of a character or a number.
package bool isArithmetic(in BasicType type) @safe @nogc nothrow pure {
    return type >= BasicType.bool_ && type <= BasicType.real_;
}


// The conversion of a pointer or of a slice.
private Match ofSlice(ref TypeTable types, in Type from, in Type to)
    @safe nothrow pure
{
    if (types.kindOf(from) != types.kindOf(to))
        return Match.none;
    const next = types.nextOf(from);
    const target = types.nextOf(to);
    if (!canQualify(next.qualifiers, target.qualifiers))
        return Match.none;
    if (target.isVoid)
        return next.isVoid ? Match.qualifies : Match.converts;
    return constantConversion(types, next, target) == Match.none
        ? Match.none : Match.qualifies;
}


private bool isVoid(in Type type) @safe @nogc nothrow pure {
    return type.unqualified == Type(BasicType.void_);
}


private Match ofStaticArray(Host)(
    ref Elaboration!Host elaboration, in Type from, in Type to,
) {
    auto types = &elaboration.meanings.types;
    const next = types.nextOf(from);
    if (types.kindOf(to) == TypeTable.Kind.staticArray) {
        const isSameLength = types.lengthOf(from) == types.lengthOf(to);
        return isSameLength
                && conversionOf(elaboration, next, types.nextOf(to))
                    >= Match.qualifies
            ? Match.qualifies : Match.none;
    }
    if (types.kindOf(to) != TypeTable.Kind.dynamicArray)
        return Match.none;
    const target = types.nextOf(to);
    if (!canQualify(next.qualifiers, target.qualifiers))
        return Match.none;
    return target.isVoid
            || constantConversion(*types, next, target) != Match.none
        ? Match.converts : Match.none;
}


// A struct with other qualifiers is a copy, so each of its fields has to
// convert.
private Match ofAggregate(Host)(
    ref Elaboration!Host elaboration, in Type from, in Type to,
) {
    import snakebite.frontends.rules.aggregates: fieldTypes;

    if (from.unqualified != to.unqualified)
        return Match.none;
    if (canQualify(from.qualifiers, to.qualifiers))
        return Match.qualifies;
    foreach (field; fieldTypes(elaboration, from)) {
        const source =
            elaboration.meanings.types.qualified(field, from.qualifiers);
        const target =
            elaboration.meanings.types.qualified(field, to.qualifiers);
        if (conversionOf(elaboration, source, target) == Match.none)
            return Match.none;
    }
    return Match.qualifies;
}


// The conversion of what is behind a pointer: only qualifiers can change, and
// they can change at one more level only when the level above is `const`.
private Match constantConversion(
    ref TypeTable types, in Type from, in Type to,
) @safe nothrow pure {
    if (from == to)
        return Match.exact;
    if (types.kindOf(from) != types.kindOf(to)
            || !canQualify(from.qualifiers, to.qualifiers))
        return Match.none;
    final switch (types.kindOf(from)) with (TypeTable.Kind) {
        case basic, enum_, struct_, union_, functionLiteral:
            return from.unqualified == to.unqualified
                ? Match.qualifies : Match.none;
        case associativeArray: {
            const values = constantConversion(
                types, types.nextOf(from), types.nextOf(to));
            const keys = constantConversion(
                types, types.keyOf(from), types.keyOf(to));
            return values == Match.none || keys == Match.none
                ? Match.none : Match.qualifies;
        }
        case staticArray:
            if (types.lengthOf(from) != types.lengthOf(to))
                return Match.none;
            goto case;
        case pointer, dynamicArray: {
            const next = types.nextOf(from);
            const target = types.nextOf(to);
            const converts = to.qualifiers & Qualifiers.const_
                ? constantConversion(types, next, target) != Match.none
                : next == target;
            return converts ? Match.qualifies : Match.none;
        }
    }
}


// Whether D converts a pointer to something with the qualifiers `from` to a
// pointer to something with `to`.
private bool canQualify(in Qualifiers from, in Qualifiers to)
    @safe @nogc nothrow pure
{
    with (Qualifiers) {
        if (from == to)
            return true;
        if (!(to & const_))
            return false;
        // What no code changes can be read as what other threads can change.
        if (from == immutable_)
            return true;
        const loses = from & inout_ ? false : (to & inout_) != 0;
        return (from & shared_) == (to & shared_) && !loses;
    }
}
