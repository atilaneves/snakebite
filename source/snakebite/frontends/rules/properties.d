module snakebite.frontends.rules.properties;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation: BasicType;


private alias WellKnown = Identifiers.WellKnown;


// What `a.b` at `node` means.
package Meaning memberMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf, ofSize;
    import snakebite.frontends.syntax.representation: DotParts;

    const parts = scope_.parts!DotParts(node);
    const name = scope_.identifierAt(parts.name);
    const base = meaningOf(elaboration, scope_, parts.base);
    if (base.isSequence && name == WellKnown.length_)
        return ofSize(elaboration, elaboration.itemsOf(base).length);
    const one = elaboration.ofOne(base);
    final switch (one.kind) with (Meaning.Kind) {
        case none, sequence:
            return Meaning.invalid;
        case type:
            return ofType(elaboration, scope_, node, one.type, name);
        case value: {
            const isOfType = name == WellKnown.sizeof_
                || name == WellKnown.alignof_ || name == WellKnown.init_;
            if (!isOfType)
                scope_.notImplemented(
                    node,
                    "a member of a value at compile time",
                );
            const type = elaboration.valueOf(one).type;
            return ofType(elaboration, scope_, node, type, name);
        }
        case symbol:
            scope_.notImplemented(node, "a member of a template");
    }
}


private Meaning ofType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in IdentifierNumber name,
) {
    import snakebite.frontends.rules.aggregates: hasMember;
    import snakebite.frontends.rules.compiletime: ofSize;
    import snakebite.frontends.rules.enums: firstValueOf, memberOf;
    import snakebite.frontends.rules.typeconversions: isFloating;

    const kind = elaboration.kindOf(type);
    if (kind == TypeTable.Kind.enum_) {
        const member = memberOf(elaboration, type, name);
        if (member != Meaning.unset)
            return member;
    }
    const isAggregate =
        kind == TypeTable.Kind.struct_ || kind == TypeTable.Kind.union_;
    if (isAggregate && hasMember(elaboration, type, name))
        scope_.notImplemented(node, "a member of a struct");

    // The names of the source are not a closed set.
    switch (name.value) with (WellKnown) {
        case init_.value:
            return kind == TypeTable.Kind.enum_
                ? firstValueOf(elaboration, type)
                : elaboration.ofValue(TypedValue(type, initialBits(type)));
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
        case mangleof_.value, stringof_.value, tupleof_.value,
                offsetof_.value, classinfo_.value:
            break;
        default:
            // No other name is a member of a type of the language.
            return Meaning.invalid;
    }
    scope_.notImplemented(node, "this property of a type");
}


// The bits of the initial value of `type`. Those of a type that is not an
// integer are never read.
private ulong initialBits(in Type type) @safe @nogc nothrow pure {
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


private struct Layout {
    private ulong size;
    private ulong alignment;

    private static Layout of(T)() {
        return Layout(T.sizeof, T.alignof);
    }
}


private Layout layoutOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return layoutOf(type.basic);
        case pointer:
            return Layout.of!(void*);
        case dynamicArray:
            return Layout.of!(void[]);
        case associativeArray:
            return Layout.of!(int[int]);
        case enum_:
            return layoutOf(
                elaboration,
                scope_,
                node,
                elaboration.nextOf(type),
            );
        case staticArray: {
            const element = layoutOf(
                elaboration,
                scope_,
                node,
                elaboration.nextOf(type),
            );
            return Layout(
                element.size * elaboration.lengthOf(type),
                element.alignment,
            );
        }
        case struct_, union_, functionLiteral:
            scope_.notImplemented(node, "the layout of this type");
    }
}


private Layout layoutOf(in BasicType type) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.types: factsOf;

    final switch (type) with (BasicType) {
        case void_:
            return Layout.of!void;
        case null_:
            return Layout.of!(typeof(null));
        case noreturn_:
            return Layout.of!noreturn;
        case bool_, byte_, ubyte_, short_, ushort_, int_, uint_, long_,
                ulong_, char_, wchar_, dchar_, float_, double_, real_: {
            const facts = type.factsOf;
            return Layout(facts.size, facts.alignment);
        }
    }
}
