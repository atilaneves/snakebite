module snakebite.frontends.rules.properties;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation: BasicType;


private alias WellKnown = Identifiers.WellKnown;


// What `a.b` at `node` means, where `base` is what `a` means.
package Meaning memberMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning base,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.compiletime: ofSize;
    import snakebite.frontends.syntax.representation: DotParts;

    const parts = scope_.parts!DotParts(node);
    const name = scope_.identifierAt(parts.name);
    const isOfType = name == WellKnown.sizeof_
        || name == WellKnown.alignof_ || name == WellKnown.init_;
    final switch (base.kind) with (Meaning.Kind) {
        case none:
            return Meaning.invalid;
        case type:
            return ofType(elaboration, scope_, node, base.type, name);
        case sequence:
            if (name == WellKnown.length_)
                return ofSize(elaboration, elaboration.itemsOf(base).length);
            // D gives a sequence no size, also when it has one item.
            if (name == WellKnown.sizeof_ || name == WellKnown.alignof_)
                return Meaning.invalid;
            scope_.notImplemented(node, "this property of a sequence");
        case value: {
            if (!isOfType)
                scope_.notImplemented(
                    node,
                    "a member of a value at compile time",
                );
            const type = elaboration.valueOf(base).type;
            return ofType(elaboration, scope_, node, type, name);
        }
        case symbol:
            scope_.notImplemented(node, "a member of a template");
        case function_, local, runtime, field:
            internalFailure("a value has no member at compile time");
            return Meaning.invalid;
    }
}


// Whether `a.b` at `node` is a member of an enum, and not a property.
package bool isEnumMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.enums: memberOf;
    import snakebite.frontends.syntax.representation: DotParts;

    const parts = scope_.parts!DotParts(node);
    const base = meaningOf(elaboration, scope_, parts.base);
    if (!base.isType || elaboration.kindOf(base.type) != TypeTable.Kind.enum_)
        return false;
    const name = scope_.identifierAt(parts.name);
    return memberOf(elaboration, base.type, name) != Meaning.unset;
}


package Meaning ofType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in IdentifierNumber name,
) {
    import snakebite.frontends.rules.compiletime: ofSize;
    import snakebite.frontends.rules.aggregates: demandFields, memberOf;
    static import snakebite.frontends.rules.enums;
    import snakebite.frontends.rules.layouts: layoutOf;
    import snakebite.frontends.rules.typeconversions: isFloating;

    const kind = elaboration.kindOf(type);
    if (kind == TypeTable.Kind.enum_) {
        const member = snakebite.frontends.rules.enums
            .memberOf(elaboration, type, name);
        if (member != Meaning.unset)
            return member;
    }
    if (kind.isAggregate) {
        const member = memberOf(elaboration, type, name, scope_, node);
        if (member != Meaning.unset)
            return member;
    }

    // The names of the source are not a closed set.
    switch (name.value) with (WellKnown) {
        case init_.value:
            return initialValue(elaboration, type);
        case sizeof_.value: {
            const layout = layoutOf(elaboration, scope_, node, type);
            return ofSize(elaboration, layout.size);
        }
        case alignof_.value: {
            const layout = layoutOf(elaboration, scope_, node, type);
            return ofSize(elaboration, layout.alignment);
        }
        case length_.value:
            return kind == TypeTable.Kind.staticArray
                ? ofSize(elaboration, elaboration.lengthOf(type))
                : Meaning.invalid;
        case min_.value, max_.value: {
            const hasLimits = type.isBasic && type.basic >= BasicType.bool_
                && type.basic <= BasicType.dchar_;
            if (!hasLimits)
                break;
            const limits = limitsOf(type.basic);
            return elaboration.ofValue(
                TypedValue(
                    type.unqualified,
                    name == max_ ? limits.greatest : limits.least,
                ),
            );
        }
        case min_normal_.value, nan_.value, infinity_.value, epsilon_.value,
                dig_.value, mant_dig_.value, max_10_exp_.value,
                max_exp_.value, min_10_exp_.value, min_exp_.value:
            if (type.isBasic && !type.basic.isFloating)
                return Meaning.invalid;
            break;
        case ptr_.value, dup_.value, idup_.value, keys_.value,
                values_.value:
            if (type.isBasic || kind == TypeTable.Kind.pointer)
                return Meaning.invalid;
            break;
        case tupleof_.value:
            if (!kind.isAggregate)
                break;
            // dmd has the context as a field here.
            if (!demandFields(elaboration, type).contextFunction.isNone)
                scope_.notImplemented(
                    node,
                    "`.tupleof` of a struct with a function in a function",
                );
            foreach (index; demandFields(elaboration, type).indices)
                elaboration.hold(Meaning(index));
            {
                const numFields = elaboration.aggregateOf(type).numFields;
                const first = elaboration.numHeld - numFields;
                scope(exit) elaboration.releaseFrom(first);
                return elaboration
                    .ofSequence(elaboration.heldFrom(first)[0 .. numFields]);
            }
        case mangleof_.value, stringof_.value,
                offsetof_.value, classinfo_.value:
            break;
        default:
            // No other name is a member of a type of the language.
            return Meaning.invalid;
    }
    scope_.notImplemented(node, "this property of a type");
}


// The value `type.init`.
package Meaning initialValue(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.enums: firstValueOf;

    // `void` has no values.
    if (type.isAny(BasicType.void_))
        return Meaning.invalid;
    return elaboration.kindOf(type) == TypeTable.Kind.enum_
        ? firstValueOf(elaboration, type)
        : elaboration.ofValue(TypedValue(type, initialBits(type)));
}


// The bits of the initial value of `type`. Those of a type that is not an
// integer are never read.
package ulong initialBits(in Type type) @safe @nogc nothrow pure {
    if (type.isAny(BasicType.char_))
        return char.init;
    if (type.isAny(BasicType.wchar_))
        return wchar.init;
    return type.isAny(BasicType.dchar_) ? dchar.init : 0;
}


// The bits of the least and the greatest value of a type.
private struct Limits {
    private ulong least;
    private ulong greatest;
}


private Limits limitsOf(in BasicType type) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.types: factsOf;

    enum bitsPerByte = 8;
    if (type == BasicType.bool_)
        return Limits(bool.min, bool.max);
    if (type == BasicType.dchar_)
        return Limits(dchar.min, dchar.max);
    const facts = type.factsOf;
    const numUnusedBits = bitsPerByte * (ulong.sizeof - facts.size);
    if (facts.isUnsigned)
        return Limits(ulong.min, ulong.max >> numUnusedBits);
    return Limits(long.min >> numUnusedBits, long.max >> numUnusedBits);
}
