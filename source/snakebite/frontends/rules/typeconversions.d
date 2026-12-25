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
package Match conversionOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type from,
    in Type to,
) {
    if (from == to)
        return Match.exact;
    final switch (elaboration.kindOf(from)) with (TypeTable.Kind) {
        case basic:
            return ofBasic(elaboration, from, to);
        case enum_: {
            if (from.unqualified == to.unqualified)
                return Match.qualifies;
            const base = elaboration.nextOf(from);
            return conversionOf(elaboration, base, to) == Match.none
                ? Match.none
                : Match.converts;
        }
        case pointer, dynamicArray:
            return ofSlice(elaboration, from, to);
        case staticArray:
            return ofStaticArray(elaboration, from, to);
        case associativeArray:
            return constantConversion(elaboration, from, to);
        case struct_, union_:
            return ofAggregate(elaboration, from, to);
        case functionLiteral:
            return from.unqualified == to.unqualified
                ? Match.qualifies
                : Match.none;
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
            ? Match.converts
            : Match.qualifies;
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
    const fits = from.basic.factsOf.size <= to.basic.factsOf.size;
    return fits ? Match.converts : Match.none;
}


private Match ofNull(ref TypeTable types, in Type to) @safe nothrow pure {
    final switch (types.kindOf(to)) with (TypeTable.Kind) {
        case pointer, dynamicArray, associativeArray:
            return Match.qualifies;
        case enum_:
            return ofNull(types, types.nextOf(to));
        case basic:
            return to.isAny(BasicType.null_) ? Match.qualifies : Match.none;
        case staticArray, struct_, union_, functionLiteral:
            return Match.none;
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
    if (target.isAny(BasicType.void_))
        return next.isAny(BasicType.void_) ? Match.qualifies : Match.converts;
    return constantConversion(types, next, target) == Match.none
        ? Match.none
        : Match.qualifies;
}


private Match ofStaticArray(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type from,
    in Type to,
) {
    const next = elaboration.nextOf(from);
    const kind = elaboration.kindOf(to);
    if (kind == TypeTable.Kind.staticArray) {
        if (elaboration.lengthOf(from) != elaboration.lengthOf(to))
            return Match.none;
        const target = elaboration.nextOf(to);
        return conversionOf(elaboration, next, target) >= Match.qualifies
            ? Match.qualifies
            : Match.none;
    }
    if (kind != TypeTable.Kind.dynamicArray)
        return Match.none;
    const target = elaboration.nextOf(to);
    if (!canQualify(next.qualifiers, target.qualifiers))
        return Match.none;
    const converts = target.isAny(BasicType.void_)
        || constantConversion(elaboration, next, target) != Match.none;
    return converts ? Match.converts : Match.none;
}


// A struct with other qualifiers is a copy, so each of its fields has to
// convert.
private Match ofAggregate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type from,
    in Type to,
) {
    import snakebite.frontends.rules.aggregates: fieldTypes;

    if (from.unqualified != to.unqualified)
        return Match.none;
    if (canQualify(from.qualifiers, to.qualifiers))
        return Match.qualifies;
    foreach (field; fieldTypes(elaboration, from)) {
        const source = elaboration.qualified(field, from.qualifiers);
        const target = elaboration.qualified(field, to.qualifiers);
        if (conversionOf(elaboration, source, target) == Match.none)
            return Match.none;
    }
    return Match.qualifies;
}


// The conversion of what is behind a pointer: only qualifiers can change, and
// they can change at one more level only when the level above is `const`.
private Match constantConversion(
    ref TypeTable types,
    in Type from,
    in Type to,
) @safe nothrow pure {
    if (from == to)
        return Match.exact;
    if (types.kindOf(from) != types.kindOf(to)
            || !canQualify(from.qualifiers, to.qualifiers))
        return Match.none;
    final switch (types.kindOf(from)) with (TypeTable.Kind) {
        case basic, enum_, struct_, union_, functionLiteral:
            return from.unqualified == to.unqualified
                ? Match.qualifies
                : Match.none;
        case associativeArray: {
            const values = constantConversion(
                types,
                types.nextOf(from),
                types.nextOf(to),
            );
            const keys =
                constantConversion(types, types.keyOf(from), types.keyOf(to));
            return values == Match.none || keys == Match.none
                ? Match.none
                : Match.qualifies;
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
