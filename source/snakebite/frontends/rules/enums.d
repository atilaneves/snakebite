module snakebite.frontends.rules.enums;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Children, EnumMemberParts, EnumTypeParts, Node;
import std.typecons: nullable, Nullable;


// The type that the declaration of an enum at `node` makes.
package Meaning enumType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const base = baseOf(elaboration, scope_, node);
    if (base.isNull)
        return Meaning.invalid;
    const declaration = elaboration.addDeclaredType(scope_, node);
    return Meaning(
        elaboration.declared(TypeTable.Kind.enum_, declaration, base.get),
    );
}


// The type of the values of the enum that is declared at `node`, or null when
// it is not valid.
private Nullable!Type baseOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf, typeAt;

    const typeNode = scope_.parts!EnumTypeParts(node).type;
    const members = scope_.childrenAfter(node, typeNode);
    if (members.empty)
        scope_.notImplemented(node, "an enum with no members");
    if (!scope_.isAbsent(typeNode)) {
        const type = typeAt(elaboration, scope_, typeNode);
        // dmd: "enum base type must not be `void`".
        return !type.isNull && type.get.isAny(BasicType.void_)
            ? Nullable!Type.init
            : type;
    }
    // The first member gives the type of all of them.
    const first = scope_.parts!EnumMemberParts(members.front);
    if (scope_.isAbsent(first.value))
        return Type(BasicType.int_).nullable;
    checkNames(elaboration, scope_, members, first.value);
    const value = meaningOf(elaboration, scope_, first.value);
    return value.isValue
        ? elaboration.valueOf(value).type.nullable
        : Nullable!Type.init;
}


// Stops when a name in the value at `valueNode` is the one of a member of the
// enum: the members see each other.
private void checkNames(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children members,
    in NodeIndex valueNode,
) {
    foreach (item; scope_.tree(valueNode)) {
        if (item.kind != Node.Kind.name && item.kind != Node.Kind.slot)
            continue;
        const identifier = scope_.identifierOf(item.name);
        foreach (member; members.save) {
            const name = scope_.parts!EnumMemberParts(member).name;
            if (scope_.identifierAt(name) == identifier)
                scope_.notImplemented(
                    valueNode,
                    "an enum member in the value of another one",
                );
        }
    }
}


// The members of an enum, whose names mean what they mean in the scope
// `scope_`.
private struct Members {
    private Scope scope_;
    private Children nodes;

    private IdentifierNumber identifierOf(in NodeIndex member) const
        @safe @nogc nothrow pure
    {
        return scope_.identifierAt(scope_.parts!EnumMemberParts(member).name);
    }
}


private Members membersOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
) {
    const declaration = elaboration.declaredType(enum_);
    const scope_ = elaboration.scopeOf(declaration.module_);
    const typeNode = scope_.parts!EnumTypeParts(declaration.node).type;
    return Members(
        scope_,
        scope_.childrenAfter(declaration.node, typeNode),
    );
}


// The value of the member `identifier` of `enum_`, or `Meaning.unset` when
// there is none.
package Meaning memberOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
    in IdentifierNumber identifier,
) {
    return valueWhere(
        elaboration,
        enum_,
        (in IdentifierNumber name) => name == identifier,
    );
}


package Meaning firstValueOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
) {
    return valueWhere(elaboration, enum_, (in IdentifierNumber name) => true);
}


// Whether the members of `enum_` have names of their own and valid values.
package bool hasValidMembers(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
) {
    import snakebite.frontends.syntax.numbertable: NumberTable;

    // `auto`: a loop goes over the nodes.
    auto members = membersOf(elaboration, enum_);
    NumberTable!(IdentifierNumber, NodeIndex) memberOfName;
    foreach (member; members.nodes) {
        const name = members.identifierOf(member);
        if (!memberOfName.find(name).isNone)
            return false;
        memberOfName.add(name, member);
    }
    // The walk reads each member before it says that none is wanted.
    const none = valueWhere(
        elaboration,
        enum_,
        (in IdentifierNumber name) => false,
    );
    return none != Meaning.invalid;
}


// The value of the first member whose name `isWanted` says yes to.
private Meaning valueWhere(Lookup, IsWanted)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
    scope IsWanted isWanted,
) {
    import snakebite.frontends.rules.checking: convertedMeaning;
    import snakebite.frontends.rules.compiletime: meaningOf;

    // `auto`: a loop goes over the nodes.
    auto members = membersOf(elaboration, enum_);
    const scope_ = members.scope_;
    const base = elaboration.nextOf(enum_);

    // The value of a member that the source gives none: the one after the
    // member before it. Null when the type has no such value.
    // `auto`: each member changes it.
    auto next = startsAtZero(elaboration, base)
        ? nullable(0UL)
        : Nullable!ulong.init;
    foreach (member; members.nodes) {
        const valueNode = scope_.parts!EnumMemberParts(member).value;
        if (!scope_.isAbsent(valueNode)) {
            checkNames(elaboration, scope_, members.nodes, valueNode);
            const value = convertedMeaning(
                elaboration,
                scope_,
                meaningOf(elaboration, scope_, valueNode),
                base,
                valueNode,
            );
            if (!value.isValue)
                return Meaning.invalid;
            next = elaboration.valueOf(value).bits;
        } else if (next.isNull)
            scope_.notImplemented(
                member,
                "an enum member whose value does not follow from another one",
            );
        if (isWanted(members.identifierOf(member)))
            return elaboration.ofValue(TypedValue(enum_, next.get));
        next = following(base, next.get);
    }
    return Meaning.unset;
}


// Whether the first member of an enum with values of the type `base` has the
// value zero when the source gives it none. dmd refuses such a member of the
// other types.
private bool startsAtZero(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type base,
) {
    import snakebite.frontends.rules.typeconversions: isArithmetic;

    final switch (elaboration.kindOf(base)) with (TypeTable.Kind) {
        case basic:
            return base.basic.isArithmetic;
        case enum_:
            return startsAtZero(elaboration, elaboration.nextOf(base));
        case pointer:
            return true;
        case dynamicArray, staticArray, associativeArray, struct_, union_,
                functionLiteral, placeholder:
            return false;
    }
}


// The bits of the value after the one with `bits`, or null when `type` has
// none.
private Nullable!ulong following(in Type type, in ulong bits)
    @safe @nogc nothrow pure
{
    import snakebite.frontends.rules.types: normalised;
    import snakebite.frontends.syntax.representation: isOfFunctions;

    if (!type.isBasic || !type.basic.isOfFunctions)
        return Nullable!ulong.init;
    const next = (bits + 1).normalised(type.basic);
    return next == bits + 1 ? Nullable!ulong(next) : Nullable!ulong.init;
}
