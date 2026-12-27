// D reads the declarations of a struct before the struct is complete, and
// refuses a question for the size of something that needs the complete struct
// there: in `struct T { S s; } struct S { enum x = T.sizeof; }`, `T` needs `S`,
// and `x` is a part of `S`. dmd accepts it when the text has `S` first. This
// frontend stops in both cases.
module snakebite.frontends.rules.completeness;


private:


import snakebite.frontends.rules.aggregates: Aggregate, readFields;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.syntax.numbers: NodeIndex;


private alias Need = Aggregate.Need;


// For as long as it lives, the rules read a declaration of a struct, or, after
// `pause`, a part that dmd reads when the struct is complete.
package struct DeclarationCount(Lookup) {
    private Elaboration!Lookup* _elaboration;
    private InstanceIndex _members;
    private int _change;

    @disable this(this);

    package ~this() {
        add(-_change);
    }

    // Most declarations are not of a struct, so the test is in line and needs
    // no call.
    pragma(inline, true)
    private void add(in int change) {
        if (isOfStruct(_members))
            addToEach(change);
    }

    pragma(inline, true)
    private bool isOfStruct(in InstanceIndex members) {
        return !members.isNone && _elaboration.templateOf(members).hasMembers;
    }

    private void addToEach(in int change) {
        // `auto`: it goes to the structs around the first one.
        auto members = _members;
        while (isOfStruct(members)) {
            const type = _elaboration.instance(members).result.type;
            _elaboration.aggregateOf(type).numDeclaring += change;
            members = _elaboration.instance(members).outer;
        }
    }
}


// The rules read a declaration in the scope `members`, which can be the one of
// the members of a struct, until the result goes.
package DeclarationCount!Lookup startDeclaration(Lookup)(
    return ref Elaboration!Lookup elaboration,
    in InstanceIndex members,
) {
    return counted(elaboration, members, 1);
}


// The rules read something that dmd reads after the declarations of the struct
// with the scope `members`, such as a `static assert`, until the result goes.
package DeclarationCount!Lookup pauseDeclaration(Lookup)(
    return ref Elaboration!Lookup elaboration,
    in InstanceIndex members,
) {
    const isDeclaring = !members.isNone
        && elaboration.templateOf(members).hasMembers
        && elaboration.aggregateOf(elaboration.instance(members).result.type)
            .numDeclaring != 0;
    return counted(elaboration, members, isDeclaring ? -1 : 0);
}


private DeclarationCount!Lookup counted(Lookup)(
    return ref Elaboration!Lookup elaboration,
    in InstanceIndex members,
    in int change,
) @trusted {
    // `auto`: the caller gets it.
    auto result =
        DeclarationCount!Lookup(&elaboration, members, change);
    result.add(change);
    return result;
}


// The node `node` asks for something that needs the complete `type`: its size,
// its fields or its initial value. Stops when the rules are reading a
// declaration of a struct that `type` has a value of. Reads the declarations of
// these structs, as dmd does: one of them can ask for `type`.
package void demandComplete(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    if (type.isBasic)
        return;
    demandParts(elaboration, scope_, node, type, Need.declarations);
}


// The node `node` asks for a member of `type`, or for something else that dmd
// reads the declaration of `type` for. It then needs the fields of the structs
// that `type` has values of. Stops when the rules are reading these fields.
package void demandDeclared(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    demandParts(elaboration, scope_, node, type, Need.fields);
}


private void demandParts(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in Need need,
) {
    const holder = holderIn(elaboration, type);
    if (!elaboration.kindOf(holder).isAggregate)
        return;
    const isDone = stateOf(elaboration, holder, need) == Aggregate.State.known;
    if (isDone || readFields(elaboration, holder) != Aggregate.State.known)
        return;
    if (hasOpenPart(elaboration, holder, need, elaboration.newWalk))
        scope_.notImplemented(
            node,
            "a question for a struct that needs the declaration it is in",
        );
    readParts(elaboration, holder, need);
}


private ref Aggregate.State stateOf(Lookup)(
    return ref Elaboration!Lookup elaboration,
    in Type type,
    in Need need,
) {
    return elaboration.aggregateOf(type).partStates[need];
}


// The type whose values are in a value of `type`: the elements of a static
// array and the values of an enum have it.
private Type holderIn(Lookup)(
    ref Elaboration!Lookup elaboration,
    Type type,
) {
    while (elaboration.kindOf(type) == TypeTable.Kind.staticArray
            || elaboration.kindOf(type) == TypeTable.Kind.enum_)
        type = elaboration.nextOf(type);
    return type;
}


// Whether the rules are reading something that `need` says, of a part of
// `type`. `walk` is the number of this search, which goes to each struct one
// time.
private bool hasOpenPart(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in Need need,
    in uint walk,
) {
    elaboration.aggregateOf(type).lastWalk = walk;
    foreach (index; elaboration.aggregateOf(type).indices) {
        const field = elaboration.field(index).type;
        if (isReadingEnum(elaboration, field))
            return true;
        const part = holderIn(elaboration, field);
        const isNew = elaboration.kindOf(part).isAggregate
            && elaboration.aggregateOf(part).lastWalk != walk;
        if (!isNew)
            continue;
        const isReading = elaboration.isBeingRead(part)
            || (need == Need.declarations
                && elaboration.aggregateOf(part).numDeclaring != 0);
        if (isReading)
            return true;
        const canBeOpen =
            stateOf(elaboration, part, need) != Aggregate.State.known
            && readFields(elaboration, part) == Aggregate.State.known;
        if (canBeOpen && hasOpenPart(elaboration, part, need, walk))
            return true;
    }
    return false;
}


// Whether the rules are reading a value of an enum that `type` is, or that the
// elements of `type` are.
private bool isReadingEnum(Lookup)(
    ref Elaboration!Lookup elaboration,
    Type type,
) {
    import snakebite.frontends.rules.enums: EnumMember;
    import std.algorithm.searching: any;

    while (true) {
        const kind = elaboration.kindOf(type);
        const isReading = kind == TypeTable.Kind.enum_
            && elaboration.enumMembersOf(type)
                .any!(member => member.state == EnumMember.State.inProgress);
        if (isReading)
            return true;
        if (kind != TypeTable.Kind.enum_ && kind != TypeTable.Kind.staticArray)
            return false;
        type = elaboration.nextOf(type);
    }
}


private void readParts(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in Need need,
) {
    if (stateOf(elaboration, type, need) != Aggregate.State.unread)
        return;
    stateOf(elaboration, type, need) = Aggregate.State.inProgress;
    // `auto`: each part can change it.
    auto areKnown = true;
    foreach (index; elaboration.aggregateOf(type).indices) {
        const field = elaboration.field(index).type;
        readEnums(elaboration, field);
        const part = holderIn(elaboration, field);
        if (!elaboration.kindOf(part).isAggregate)
            continue;
        if (readFields(elaboration, part) != Aggregate.State.known) {
            areKnown = false;
            continue;
        }
        readParts(elaboration, part, need);
        const isRead = need == Need.fields
            || areDeclarationsRead(elaboration, part);
        areKnown = areKnown && isRead
            && stateOf(elaboration, part, need) == Aggregate.State.known;
    }
    stateOf(elaboration, type, need) = areKnown
        ? Aggregate.State.known
        : Aggregate.State.unread;
}


// Reads the values of the enums that `type`, or the elements of it, are.
private void readEnums(Lookup)(
    ref Elaboration!Lookup elaboration,
    Type type,
) {
    import snakebite.frontends.rules.enums: hasValidMembers;

    while (elaboration.kindOf(type) == TypeTable.Kind.staticArray)
        type = elaboration.nextOf(type);
    // Only the questions in them count here, as in `areDeclarationsRead`.
    if (elaboration.kindOf(type) == TypeTable.Kind.enum_)
        hasValidMembers(elaboration, type);
}


// Reads the declarations of the aggregate `type`, whose fields are known. False
// when something is reading them now. Only the questions in them count here:
// the check of the declaration of `type` refuses one that is not valid.
private bool areDeclarationsRead(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates:
        hasValidInitials, readDeclarations, readSignatures;

    hasValidInitials(elaboration, type);
    const state = readDeclarations(elaboration, type);
    if (state == Aggregate.State.known)
        readSignatures(elaboration, type);
    return state != Aggregate.State.inProgress;
}
