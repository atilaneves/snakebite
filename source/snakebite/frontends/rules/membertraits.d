module snakebite.frontends.rules.membertraits;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, textOfBits;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation: BasicType;
import std.typecons: nullable, Nullable;


// The answer of `__traits(hasMember, a, b)` at `node`, where `base` is `a` and
// `name` is `b`.
package Meaning hasMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning base,
    in Meaning name,
) {
    const identifier = identifierOf(elaboration, scope_, node, name);
    if (identifier.isNull)
        return Meaning.invalid;
    if (!base.isType)
        scope_.notImplemented(node, "whether this has a member");
    const has =
        hasMember(elaboration, scope_, node, base.type, identifier.get);
    return Meaning.ofBool(has);
}


// Whether a value of `type` has the member `name`.
private bool hasMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in IdentifierNumber name,
) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.enums: memberOfEnum = memberOf;
    import snakebite.frontends.rules.layouts: aggregateIn;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic, dynamicArray, staticArray, associativeArray:
            break;
        case pointer: {
            // D looks through one pointer.
            const next = elaboration.nextOf(type);
            if (elaboration.kindOf(next).isAggregate)
                return hasMember(elaboration, scope_, node, next, name);
            break;
        }
        case enum_: {
            const values = elaboration.valuesOf(type);
            return memberOfEnum(elaboration, type, name) != Meaning.unset
                || hasMember(elaboration, scope_, node, values, name);
        }
        case struct_, union_:
            // dmd gives a struct with a postblit this name for the one that
            // also copies the fields.
            if (elaboration.spellingOf(name) == "__xpostblit")
                return aggregateIn(elaboration, type).hasPostblit;
            if (memberOf(elaboration, type, name, scope_, node)
                    != Meaning.unset)
                return true;
            break;
        case class_, functionLiteral, function_, parameter, placeholder:
            scope_.notImplemented(node, "whether this has a member");
    }
    checkPlainName(elaboration, scope_, node, name);
    return false;
}


// The identifier that the string `name` is, or null when it is not one that D
// takes for the name of a member.
private Nullable!IdentifierNumber identifierOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning name,
) {
    if (!name.isValue)
        return Nullable!IdentifierNumber.init;
    const value = elaboration.valueOf(name);
    const type = elaboration.valuesOf(value.type);
    if (elaboration.kindOf(type) != TypeTable.Kind.dynamicArray || !value.bits)
        return Nullable!IdentifierNumber.init;
    if (!elaboration.nextOf(type).isAny(BasicType.char_))
        scope_.notImplemented(node, "a name in characters of this type");
    const spelling = elaboration.textAt(textOfBits(value.bits));
    return spelling.length == 0
        ? Nullable!IdentifierNumber.init
        : elaboration.numberOf(spelling).nullable;
}


// Stops at a name that D can give a type with no declaration of it.
private void checkPlainName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in IdentifierNumber name,
) {
    // `__xpostblit` is a name of a struct only.
    const isPlain = !Identifiers.isWellKnown(name)
        && (!elaboration.isReserved(name)
            || elaboration.spellingOf(name) == "__xpostblit");
    if (!isPlain)
        scope_.notImplemented(node, "whether a type has such a member");
}
