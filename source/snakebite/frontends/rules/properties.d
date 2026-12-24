module snakebite.frontends.rules.properties;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.rules.typeconversions: isFloating;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.representation: BasicType;


// What `a.b` at `node` means.
package Meaning memberMeaning(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf, ofOne, ofSize;

    const name = scope_.identifierAt(scope_.after(node + 1));
    const base = meaningOf(elaboration, scope_, node + 1);
    if (base.isSequence && name == Identifiers.WellKnown.length_)
        return ofSize(
            elaboration, elaboration.meanings.itemsOf(base).length);
    const one = base.ofOne(elaboration);
    final switch (one.kind) with (Meaning.Kind) {
        case none:
            return Meaning.invalid;
        case type:
            return ofType(elaboration, scope_, node, one.type, name);
        case value: {
            const type = elaboration.meanings.valueOf(one).type;
            with (Identifiers.WellKnown)
                if (name == sizeof_ || name == alignof_ || name == init_)
                    return ofType(elaboration, scope_, node, type, name);
            return scope_.syntax.notImplemented(
                node, "a member of a value at compile time");
        }
        case symbol:
            return scope_.syntax.notImplemented(
                node, "a member of a template");
        case sequence:
            return Meaning.invalid;
    }
}


private Meaning ofType(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
    in Type type, in uint name,
) {
    import snakebite.frontends.rules.aggregates: hasMember;
    import snakebite.frontends.rules.compiletime: ofSize;
    import snakebite.frontends.rules.enums: firstValueOf, memberOf;

    const kind = elaboration.meanings.types.kindOf(type);
    if (kind == TypeTable.Kind.enum_) {
        const member = memberOf(elaboration, type, name);
        if (member != Meaning.unset)
            return member;
    }
    const isAggregate = kind == TypeTable.Kind.struct_
        || kind == TypeTable.Kind.union_;
    if (isAggregate && hasMember(elaboration, type, name))
        return scope_.syntax.notImplemented(node, "a member of a struct");

    with (Identifiers.WellKnown) switch (name) {
        case init_:
            if (kind == TypeTable.Kind.enum_)
                return firstValueOf(elaboration, type);
            return elaboration.meanings.ofValue(
                TypedValue(type, initialBits(type)));
        case sizeof_:
            return ofSize(elaboration,
                layoutOf(elaboration, scope_, node, type).size);
        case alignof_:
            return ofSize(elaboration,
                layoutOf(elaboration, scope_, node, type).alignment);
        case length_:
            return kind == TypeTable.Kind.staticArray
                ? ofSize(elaboration,
                    elaboration.meanings.types.lengthOf(type))
                : Meaning.invalid;
        case min_, max_:
            if (type.isBasic && type.basic >= BasicType.bool_
                    && type.basic <= BasicType.dchar_)
                return elaboration.meanings.ofValue(TypedValue(
                    type.unqualified, limit(type.basic, name == max_)));
            break;
        case min_normal_, nan_, infinity_, epsilon_, dig_, mant_dig_,
            max_10_exp_, max_exp_, min_10_exp_, min_exp_:
            if (type.isBasic && !type.basic.isFloating)
                return Meaning.invalid;
            break;
        case ptr_, dup_, idup_, keys_, values_:
            if (type.isBasic || kind == TypeTable.Kind.pointer)
                return Meaning.invalid;
            break;
        case mangleof_, stringof_, tupleof_, offsetof_, classinfo_:
            break;
        default:
            // No other name is a member of a type of the language.
            return Meaning.invalid;
    }
    return scope_.syntax.notImplemented(node, "this property of a type");
}


// The bits of the initial value of `type`. Those of a type that is not an
// integer are never read.
private ulong initialBits(in Type type) @safe @nogc nothrow pure {
    if (!type.isBasic)
        return 0;
    switch (type.basic) with (BasicType) {
        case char_: return char.init;
        case wchar_: return wchar.init;
        case dchar_: return dchar.init;
        default: return 0;
    }
}


private ulong limit(in BasicType type, in bool isGreatest)
    @safe @nogc nothrow pure
{
    import snakebite.frontends.rules.types: factsOf;

    enum bitsPerByte = 8;
    if (type == BasicType.bool_)
        return isGreatest;
    if (type == BasicType.dchar_)
        return isGreatest ? dchar.max : 0;
    const facts = type.factsOf;
    const numBits = bitsPerByte * facts.size;
    if (facts.isUnsigned)
        return isGreatest ? ulong.max >> (bitsPerByte * ulong.sizeof - numBits)
            : 0;
    const least = -(1L << (numBits - 1));
    return isGreatest ? ~least : least;
}


private struct Layout {
    private ulong size;
    private ulong alignment;

    private static Layout of(T)() {
        return Layout(T.sizeof, T.alignof);
    }
}


private Layout layoutOf(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
    in Type type,
) {
    import snakebite.frontends.rules.types: factsOf;

    auto types = &elaboration.meanings.types;
    final switch (types.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            with (BasicType) final switch (type.basic) {
                case void_: return Layout.of!void;
                case null_: return Layout.of!(typeof(null));
                case noreturn_: return Layout.of!noreturn;
                case bool_, byte_, ubyte_, short_, ushort_, int_, uint_,
                    long_, ulong_, char_, wchar_, dchar_, float_, double_,
                    real_: {
                    const facts = type.basic.factsOf;
                    return Layout(facts.size, facts.alignment);
                }
            }
        case pointer: return Layout.of!(void*);
        case dynamicArray: return Layout.of!(void[]);
        case associativeArray: return Layout.of!(int[int]);
        case enum_:
            return layoutOf(elaboration, scope_, node, types.nextOf(type));
        case staticArray: {
            const element =
                layoutOf(elaboration, scope_, node, types.nextOf(type));
            return Layout(
                element.size * types.lengthOf(type), element.alignment);
        }
        case struct_, union_, functionLiteral:
            scope_.syntax.notImplemented(node, "the layout of this type");
    }
}
