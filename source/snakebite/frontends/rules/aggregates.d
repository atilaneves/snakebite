module snakebite.frontends.rules.aggregates;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.members: membersOf;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation:
    AggregateParts, BasicType, FieldParts, Node, TypeKeyword;


// The type that the declaration of a struct or a union at `node` makes.
package Meaning aggregateType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const keyword = scope_.parts!AggregateParts(node).keyword;
    const kind = scope_.node(keyword).typeKeyword == TypeKeyword.union_
        ? TypeTable.Kind.union_
        : TypeTable.Kind.struct_;
    const declaration = elaboration.addDeclaredType(scope_, node);
    return Meaning(elaboration.declared(kind, declaration));
}


// Stops at a member of `aggregate` that this frontend does not have: each
// member but a field.
package void checkFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type aggregate,
) {
    fieldTypes(elaboration, aggregate);
}


// Whether the fields of `aggregate` have valid types, and names that D permits.
package bool hasValidFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type aggregate,
) {
    import snakebite.frontends.syntax.numbertable: NumberTable;
    import std.algorithm.searching: any;

    const areInvalid = fieldTypes(elaboration, aggregate).any!(
        type => type.isAny(BasicType.void_) || elaboration.hasInout(type),
    );
    if (areInvalid)
        return false;
    // `auto`: a loop goes over the nodes.
    auto members = membersOf!AggregateParts(elaboration, aggregate);
    const scope_ = members.scope_;
    NumberTable!(IdentifierNumber, NodeIndex) fieldOfName;
    foreach (member; members.nodes) {
        const node = scope_.parts!FieldParts(member).name;
        const name = scope_.identifierAt(node);
        with (Identifiers.WellKnown) {
            const isProperty =
                name == sizeof_ || name == alignof_ || name == mangleof_;
            if (isProperty || !fieldOfName.find(name).isNone)
                return false;
        }
        // Such as `__ctor`.
        if (elaboration.isReserved(name))
            scope_.notImplemented(node, "a field with a name that D reserves");
        fieldOfName.add(name, member);
    }
    return true;
}


// Whether a value of `aggregate` has a value of the same type in it, which D
// does not permit.
package bool isInItself(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type aggregate,
) {
    Type[] seen;
    return isIn(elaboration, aggregate, aggregate, seen);
}


// Whether a field of `outer`, or of an aggregate in it, has the type
// `aggregate`. `seen` has the aggregates that the search looked in.
private bool isIn(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type aggregate,
    in Type outer,
    ref Type[] seen,
) {
    import std.algorithm.searching: canFind;

    foreach (field; fieldTypes(elaboration, outer)) {
        // `auto`: a loop goes to the elements of an array.
        auto type = field;
        while (elaboration.kindOf(type) == TypeTable.Kind.staticArray)
            type = elaboration.nextOf(type);
        const inner = type.unqualified;
        if (!elaboration.kindOf(inner).isAggregate)
            continue;
        if (inner == aggregate.unqualified)
            return true;
        if (seen.canFind(inner))
            continue;
        seen ~= inner;
        if (isIn(elaboration, aggregate, inner, seen))
            return true;
    }
    return false;
}


// The types of the fields of `aggregate`.
package Type[] fieldTypes(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type aggregate,
) {
    import snakebite.frontends.rules.compiletime: typeAt;

    const outer = elaboration.setBeingRead(aggregate, /*isBeingRead*/ true);
    scope(exit) elaboration.setBeingRead(aggregate, outer);
    // `auto`: a loop goes over the nodes.
    auto members = membersOf!AggregateParts(elaboration, aggregate);
    const scope_ = members.scope_;
    Type[] types;
    foreach (member; members.nodes) {
        if (scope_.node(member).kind != Node.Kind.field)
            elaboration.stopAt(scope_, member);
        const typeNode = scope_.parts!FieldParts(member).type;
        const type = typeAt(elaboration, scope_, typeNode);
        if (type.isNull)
            scope_.notImplemented(member, "the type of this field");
        types ~= type.get;
    }
    return types;
}


package bool hasMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type aggregate,
    in IdentifierNumber identifier,
) {
    // `auto`: a loop goes over the nodes.
    auto members = membersOf!AggregateParts(elaboration, aggregate);
    const scope_ = members.scope_;
    foreach (member; members.nodes) {
        if (scope_.node(member).kind != Node.Kind.field)
            elaboration.stopAt(scope_, member);
        const name = scope_.parts!FieldParts(member).name;
        if (scope_.identifierAt(name) == identifier)
            return true;
    }
    return false;
}
