module snakebite.frontends.rules.enums;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Children, EnumMemberParts, EnumTypeParts, isFloating,
    isIntegerOrVoid, isRealFloating, Node, Qualifiers;
import snakebite.frontends.syntax.reals: RealBits;
import std.algorithm.iteration: map;
import std.algorithm.searching: all;
import std.typecons: nullable, Nullable;


// A member of an enum. The rules read its value one time.
package struct EnumMember {
    package enum State : ubyte {
        unread,
        inProgress,
        valid,
        invalid,
    }

    package IdentifierNumber name;
    package NodeIndex node;
    package State state;
    // Of the type of the member. A value in the source gives a member those of
    // the type of the values. A member with no value has the ones of the member
    // before it, and the first member has none.
    package Qualifiers qualifiers;
    // Those of the value: see `TypedValue`.
    package ulong bits;
}


// The type that the declaration of an enum at `node` makes.
package Meaning enumType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const base = baseOf(elaboration, scope_, node);
    if (base.isNull)
        return Meaning.invalid;
    // dmd refuses some of these.
    if (base.get.qualifiers & Qualifiers.shared_)
        scope_.notImplemented(node, "an enum of a `shared` type");
    const declaration = elaboration.addDeclaredType(scope_, node);
    const typeNode = scope_.parts!EnumTypeParts(node).type;
    const members = scope_.childrenAfter(node, typeNode);
    foreach (member; members.save)
        checkNamesInAttributes(elaboration, scope_, members, member);
    elaboration.addEnumMembers(declaration, members
        .map!(member => EnumMember(nameOfMember(scope_, member), member)));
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
    import snakebite.frontends.rules.compiletime: typeAt, valueMeaningOf;

    const typeNode = scope_.parts!EnumTypeParts(node).type;
    if (!scope_.isAbsent(typeNode)) {
        const type = typeAt(elaboration, scope_, typeNode);
        // dmd: "enum base type must not be `void`".
        return !type.isNull && type.get.isAny(BasicType.void_)
            ? Nullable!Type.init
            : type;
    }
    const members = scope_.childrenAfter(node, typeNode);
    if (members.empty)
        return Type(BasicType.int_).nullable;
    // The first member gives the type of all of them.
    const first = scope_.parts!EnumMemberParts(members.front);
    if (scope_.isAbsent(first.value))
        return Type(BasicType.int_).nullable;
    checkNames(elaboration, scope_, members, first.value);
    const value = valueMeaningOf(elaboration, scope_, first.value);
    return value.isValue
        ? elaboration.valueOf(value).type.nullable
        : Nullable!Type.init;
}


// Stops when a name in the value at `valueNode`, which gives the enum the type
// of its values, is the one of a member of the enum.
private void checkNames(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children members,
    in NodeIndex valueNode,
) {
    foreach (item; scope_.tree(valueNode)) {
        if (!item.isIdentifier)
            continue;
        const identifier = scope_.identifierOf(item.name);
        foreach (member; members.save) {
            if (nameOfMember(scope_, member) == identifier)
                scope_.notImplemented(
                    valueNode,
                    "an enum member in the value of another one",
                );
        }
    }
}


// Stops when an attribute of the member at `node` of an enum with `members`
// names one of them.
private void checkNamesInAttributes(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children members,
    in NodeIndex node,
) {
    const value = scope_.parts!EnumMemberParts(node).value;
    foreach (attribute; scope_.childrenAfter(node, value))
        checkNames(elaboration, scope_, members, attribute);
}


// The value of the member `identifier` of `enum_`, or `Meaning.unset` when
// there is none.
package Meaning memberOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
    in IdentifierNumber identifier,
) {
    foreach (index, ref member; elaboration.enumMembersOf(enum_))
        if (member.name == identifier)
            return valueOfMember(elaboration, enum_, cast(uint) index);
    return Meaning.unset;
}


// The value of the first member of `enum_`. An enum with no members has none:
// dmd says that it "is opaque and has no default initializer".
package Meaning firstValueOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
) {
    if (isOpaque(elaboration, enum_))
        return Meaning.invalid;
    return valueOfMember(elaboration, enum_, /*index*/ 0);
}


// Whether the enum `enum_` has no members, as after `enum E;`.
package bool isOpaque(Lookup)(
    in ref Elaboration!Lookup elaboration,
    in Type enum_,
) {
    return elaboration.numEnumMembersOf(enum_) == 0;
}


// `E.max` when `isGreatest`, and else `E.min`, for the enum `enum_` that has no
// member with that name.
package Meaning limitOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
    in bool isGreatest,
) {
    import snakebite.frontends.rules.types: factsOf;

    const basic = enum_.basicOfValues;
    // dmd: "has no `.max` property because base type is not an integral type".
    if (!basic.isIntegerOrVoid)
        return Meaning.invalid;
    bool isBefore(in ulong left, in ulong right) {
        return basic.factsOf.isUnsigned
            ? left < right
            : cast(long) left < cast(long) right;
    }
    if (isOpaque(elaboration, enum_)
            || !demandMembers(elaboration, enum_))
        return Meaning.invalid;
    const members = elaboration.enumMembersOf(enum_);
    // Not `auto`, which is `const` here: each member can change it.
    ulong limit = members[0].bits;
    foreach (ref member; members)
        if (isGreatest
                ? isBefore(limit, member.bits)
                : isBefore(member.bits, limit))
            limit = member.bits;
    return elaboration.ofValue(TypedValue(enum_, limit));
}


// Whether `has` says yes for the bits of the value of each member of `enum_`.
package bool hasOnly(Lookup, Has)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
    scope Has has,
) {
    return demandMembers(elaboration, enum_)
        && elaboration.enumMembersOf(enum_).all!(member => has(member.bits));
}


// Whether the members of `enum_` have names of their own and valid values.
package bool hasValidMembers(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
) {
    import snakebite.frontends.rules.attributes: hasValidAttributes;
    import snakebite.frontends.rules.properties: namesOfNoMember;
    import snakebite.frontends.syntax.numbertable: NumberTable;
    import std.algorithm.searching: canFind;

    const scope_ = elaboration.scopeOfDeclared(enum_);
    NumberTable!(IdentifierNumber, NodeIndex) memberOfName;
    foreach (ref member; elaboration.enumMembersOf(enum_)) {
        if (!memberOfName.find(member.name).isNone
                || namesOfNoMember[].canFind(member.name)
                || !hasValidAttributes(elaboration, scope_, member.node))
            return false;
        memberOfName.add(member.name, member.node);
    }
    return demandMembers(elaboration, enum_);
}


// The names of the members of `enum_`.
package auto namesOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
) {
    return elaboration.enumMembersOf(enum_).map!(member => member.name);
}


private IdentifierNumber nameOfMember(in Scope scope_, in NodeIndex member)
    @safe @nogc nothrow pure
{
    return scope_.identifierAt(scope_.parts!EnumMemberParts(member).name);
}


// Reads each member of `enum_`. False when one is not valid.
private bool demandMembers(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
) {
    foreach (uint index; 0 .. elaboration.numEnumMembersOf(enum_))
        if (!demandMember(elaboration, enum_, index))
            return false;
    return true;
}


private Meaning valueOfMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
    in uint index,
) {
    if (!demandMember(elaboration, enum_, index))
        return Meaning.invalid;
    const member = elaboration.enumMembersOf(enum_)[index];
    const type =
        elaboration.qualified(enum_.unqualified, member.qualifiers);
    return elaboration.ofValue(TypedValue(type, member.bits));
}


// Reads the value of the member `index` of `enum_`, and the ones before it that
// it follows from. False when it is not valid.
private bool demandMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
    uint index,
) {
    const scope_ = elaboration.scopeOfDeclared(enum_);
    bool isStart(in uint each) {
        const member = elaboration.enumMembersOf(enum_)[each];
        return each == 0 || member.state != EnumMember.State.unread
            || !scope_.isAbsent(
                scope_.parts!EnumMemberParts(member.node).value,
            );
    }
    const end = index + 1;
    // The first one to read.
    while (!isStart(index))
        --index;
    for (; index != end; ++index) {
        const state = elaboration.enumMembersOf(enum_)[index].state;
        // One in progress needs its own value.
        if (state == EnumMember.State.unread)
            readMember(elaboration, enum_, index, scope_);
        if (elaboration.enumMembersOf(enum_)[index].state
                != EnumMember.State.valid)
            return false;
    }
    return true;
}


private void readMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
    in uint index,
    in Scope scope_,
) {
    elaboration.enumMembersOf(enum_)[index].state = EnumMember.State.inProgress;
    const base = elaboration.nextOf(enum_);
    const node = elaboration.enumMembersOf(enum_)[index].node;
    const valueNode = scope_.parts!EnumMemberParts(node).value;
    // Not `auto`, which is `const` here: each case changes them.
    Nullable!ulong bits;
    Qualifiers qualifiers;
    if (!scope_.isAbsent(valueNode)) {
        bits = givenValue(elaboration, enum_, scope_, valueNode);
        qualifiers = base.qualifiers;
    } else if (index == 0)
        bits = startOf(elaboration, scope_, node, base);
    else {
        const before = elaboration.enumMembersOf(enum_)[index - 1];
        qualifiers = before.qualifiers;
        bits = following(elaboration, scope_, node, base, before.bits);
    }
    // `auto`: it gets the value.
    auto member = &elaboration.enumMembersOf(enum_)[index];
    member.state = bits.isNull
        ? EnumMember.State.invalid
        : EnumMember.State.valid;
    member.bits = bits.get(0);
    member.qualifiers = qualifiers;
}


// The bits of the value at `node` that the source gives a member of `enum_`, or
// null when it is not valid. The members see each other.
private Nullable!ulong givenValue(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.checking: convertedMeaning;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.elaboration: With;

    const inside = With(
        instance: scope_.instance,
        type: enum_,
        enumValue: With.Text(scope_.module_, node, scope_.after(node)).nullable,
    );
    const inBody = elaboration.startWith(inside);
    const base = elaboration.nextOf(enum_);
    const basic = base.basicOfValues;
    if (basic.isFloating && !basic.isRealFloating)
        scope_.notImplemented(node, "an enum with values of this type");
    const value = convertedMeaning(
        elaboration,
        scope_,
        meaningOf(elaboration, scope_, node),
        base,
        node,
    );
    return value.isValue
        ? elaboration.valueOf(value).bits.nullable
        : Nullable!ulong.init;
}


// The bits of the value of the first member of an enum with values of the type
// `base` when the source gives it none: zero. Null when dmd refuses such a
// member.
private Nullable!ulong startOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type base,
) {
    import snakebite.frontends.rules.typeconversions: isArithmetic;

    final switch (elaboration.kindOf(base)) with (TypeTable.Kind) {
        case basic:
            if (base.basic.isRealFloating)
                return elaboration.bitsOf(RealBits.of(0)).nullable;
            if (base.basic.isFloating)
                scope_.notImplemented(node, "an enum with values of this type");
            return base.basic.isArithmetic
                ? 0UL.nullable
                : Nullable!ulong.init;
        case enum_:
            return startOf(
                elaboration,
                scope_,
                node,
                elaboration.nextOf(base),
            );
        case pointer:
            return 0UL.nullable;
        case dynamicArray, staticArray, associativeArray, struct_, union_,
                class_, interface_, functionLiteral, function_, delegate_,
                parameter, placeholder:
            return Nullable!ulong.init;
    }
}


// The value of a member of an enum with no name that the source gives no value,
// for which the parser writes the `successor` at `node`.
package Meaning successorAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: oneMeaningOf, typeAt;
    import snakebite.frontends.syntax.representation: SuccessorParts;

    const parts = scope_.parts!SuccessorParts(node);
    if (!scope_.isAbsent(parts.base)) {
        const base = typeAt(elaboration, scope_, parts.base);
        // dmd: "base type is an enum; provide an explicit value".
        if (base.isNull
                || elaboration.kindOf(base.get) == TypeTable.Kind.enum_)
            return Meaning.invalid;
    }
    const before = oneMeaningOf(elaboration, scope_, parts.before);
    if (!before.isValue)
        return Meaning.invalid;
    const value = elaboration.valueOf(before);
    const type = value.type;
    const bits = elaboration.kindOf(type) == TypeTable.Kind.enum_
        ? followingInEnum(elaboration, scope_, node, type, value.bits)
        : following(elaboration, scope_, node, type, value.bits);
    return bits.isNull
        ? Meaning.invalid
        : elaboration.ofValue(TypedValue(type, bits.get));
}


// The value of the first member of an enum with no name whose values have the
// type `type`, when the source gives it none.
package Meaning firstOfType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    const bits = startOf(elaboration, scope_, node, type);
    return bits.isNull
        ? Meaning.invalid
        : elaboration.ofValue(TypedValue(type, bits.get));
}


// As `following`, for the type `enum_`.
private Nullable!ulong followingInEnum(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type enum_,
    in ulong bits,
) {
    import snakebite.frontends.syntax.identifiers: Identifiers;

    const max = memberOf(elaboration, enum_, Identifiers.WellKnown.max_);
    if (max != Meaning.unset)
        scope_.notImplemented(
            node,
            "an enum member after one of an enum that has a member `max`",
        );
    const limit = limitOf(elaboration, enum_, /*isGreatest*/ true);
    return !limit.isValue || elaboration.valueOf(limit).bits == bits
        ? Nullable!ulong.init
        : Nullable!ulong(bits + 1);
}


// The bits of the value after the one with `bits` for the member at `node`, or
// null when `type` has none: dmd refuses such a member.
private Nullable!ulong following(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in ulong bits,
) {
    import snakebite.frontends.rules.properties: limitsOf;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            break;
        case struct_, union_:
            scope_.notImplemented(
                node,
                "an enum member whose value follows from one of a struct",
            );
        // dmd: "base type is an enum; provide an explicit value". The other
        // types have no `max`.
        case enum_, pointer, dynamicArray, staticArray, associativeArray,
                class_, interface_, functionLiteral, function_, delegate_,
                parameter, placeholder:
            return Nullable!ulong.init;
    }
    if (type.basic.isRealFloating) {
        const value = elaboration.realOf(bits);
        // dmd: "has inexact value due to loss of precision".
        return value + 1 == value
            ? Nullable!ulong.init
            : elaboration.bitsOf(RealBits.of(value + 1)).nullable;
    }
    if (type.basic.isFloating)
        scope_.notImplemented(node, "an enum with values of this type");
    if (!type.basic.isIntegerOrVoid)
        return Nullable!ulong.init;
    return bits == limitsOf(type.basic).greatest
        ? Nullable!ulong.init
        : Nullable!ulong(bits + 1);
}
