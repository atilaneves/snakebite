module snakebite.frontends.rules.aggregates;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation:
    AggregateParts, Children, FieldParts, Node, TypeKeyword;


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


// The members of the struct or the union `aggregate`, whose names mean what
// they mean in the scope `scope_`.
private struct Members {
    private Scope scope_;
    private Children nodes;
}


private Members membersOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type aggregate,
) {
    const declaration = elaboration.declaredType(aggregate);
    const scope_ = elaboration.scopeOf(declaration.module_);
    const parts = scope_.parts!AggregateParts(declaration.node);
    return Members(
        scope_,
        scope_.childrenAfter(declaration.node, parts.keyword),
    );
}


// Stops at a member of `aggregate` that this frontend does not have: each
// member but a field.
package void checkFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type aggregate,
) {
    fieldTypes(elaboration, aggregate);
}


// The types of the fields of `aggregate`.
package Type[] fieldTypes(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type aggregate,
) {
    import snakebite.frontends.rules.compiletime: typeAt;

    // `auto`: a loop goes over the nodes.
    auto members = membersOf(elaboration, aggregate);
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
    auto members = membersOf(elaboration, aggregate);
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
