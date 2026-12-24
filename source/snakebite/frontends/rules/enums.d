module snakebite.frontends.rules.enums;


private:


import snakebite.frontends.rules.elaboration:
    DeclaredType, Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.representation: BasicType, Node;


// The type that the declaration of an enum at `node` makes.
package Meaning enumType(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf, typeAt;

    const typeNode = node + 2;
    const first = scope_.after(typeNode);
    if (first == scope_.after(node))
        scope_.syntax.notImplemented(node, "an enum with no members");
    auto base = Type(BasicType.int_);
    if (!scope_.isAbsent(typeNode)) {
        const type = typeAt(elaboration, scope_, typeNode);
        if (type.isNull)
            return Meaning.invalid;
        base = type.get;
    } else if (!scope_.isAbsent(first + 2)) {
        // The first member gives the type of all of them.
        const value = meaningOf(elaboration, scope_, first + 2);
        if (!value.isValue)
            return Meaning.invalid;
        base = elaboration.meanings.valueOf(value).type;
    }
    const number = elaboration.declaredTypes.put(
        DeclaredType(scope_.module_, node));
    return Meaning(elaboration.meanings.types.declared(
        TypeTable.Kind.enum_, number, base));
}


// The value of the member of `enum_` with the name whose number is
// `identifier`, or `Meaning.unset` when there is none.
package Meaning memberOf(Host)(
    ref Elaboration!Host elaboration, in Type enum_, in uint identifier,
) {
    return valueWhere(elaboration, enum_, (in uint name) {
        return name == identifier;
    });
}


package Meaning firstValueOf(Host)(
    ref Elaboration!Host elaboration, in Type enum_,
) {
    return valueWhere(elaboration, enum_, (in uint name) => true);
}


// Whether the members of `enum_` have names of their own and valid values.
package bool hasValidMembers(Host)(
    ref Elaboration!Host elaboration, in Type enum_,
) {
    import snakebite.frontends.syntax.numbertable: NumberTable;

    const declaration = elaboration.declaredTypes[
        elaboration.meanings.types.symbolOf(enum_)];
    const scope_ = Scope(elaboration.host.syntaxOf(declaration.module_),
        declaration.module_);
    const end = scope_.after(declaration.node);
    NumberTable names;
    for (uint member = scope_.after(declaration.node + 2); member != end;
            member = scope_.after(member)) {
        const name = scope_.identifierAt(member + 1);
        if (names.find(name) != NumberTable.none)
            return false;
        names.add(name, member);
    }
    // The walk reads each member before it says that none is wanted.
    return valueWhere(elaboration, enum_, (in uint name) => false)
        != Meaning.invalid;
}


// The value of the first member whose name `isWanted` says yes to.
private Meaning valueWhere(Host, IsWanted)(
    ref Elaboration!Host elaboration, in Type enum_,
    scope IsWanted isWanted,
) {
    import snakebite.frontends.rules.checking: convertedMeaning;
    import snakebite.frontends.rules.compiletime: meaningOf;

    const declaration = elaboration.declaredTypes[
        elaboration.meanings.types.symbolOf(enum_)];
    const scope_ = Scope(elaboration.host.syntaxOf(declaration.module_),
        declaration.module_);
    const base = elaboration.meanings.types.nextOf(enum_);

    // A member with no value has the one after the member before it.
    ulong bits;
    const end = scope_.after(declaration.node);
    for (uint member = scope_.after(declaration.node + 2); member != end;
            member = scope_.after(member)) {
        const valueNode = member + 2;
        if (!scope_.isAbsent(valueNode)) {
            const value = convertedMeaning(elaboration, scope_,
                meaningOf(elaboration, scope_, valueNode), base, valueNode);
            if (!value.isValue)
                return Meaning.invalid;
            bits = elaboration.meanings.valueOf(value).bits;
        }
        if (isWanted(scope_.identifierAt(member + 1)))
            return elaboration.meanings.ofValue(TypedValue(enum_, bits));
        const next = following(base, bits);
        if (next.isNull) {
            if (scope_.after(member) != end)
                scope_.syntax.notImplemented(member,
                    "an enum member after the greatest value of its type");
        } else
            bits = next.get;
    }
    return Meaning.unset;
}


// The bits of the value after the one with `bits`, or null when `type` has
// none.
private imported!"std.typecons".Nullable!ulong following(
    in Type type, in ulong bits,
) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.types: normalised;
    import std.typecons: Nullable;

    if (!type.isBasic || type.basic > BasicType.ulong_)
        return Nullable!ulong.init;
    const next = (bits + 1).normalised(type.basic);
    return next == bits + 1 ? Nullable!ulong(next) : Nullable!ulong.init;
}
