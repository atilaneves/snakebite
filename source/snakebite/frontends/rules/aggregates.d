module snakebite.frontends.rules.aggregates;


private:


import snakebite.frontends.rules.elaboration:
    DeclaredType, Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.representation:
    BasicType, Node, TypeKeyword;


// The type that the declaration of a struct or a union at `node` makes.
package Meaning aggregateType(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    // The keyword is after the name.
    const isUnion = scope_.node(node + 2).small == TypeKeyword.union_;
    const number = elaboration.declaredTypes.put(
        DeclaredType(scope_.module_, node));
    return Meaning(elaboration.meanings.types.declared(
        isUnion ? TypeTable.Kind.union_ : TypeTable.Kind.struct_, number));
}


// The types of the fields of `aggregate`.
package Type[] fieldTypes(Host)(
    ref Elaboration!Host elaboration, in Type aggregate,
) {
    import snakebite.frontends.rules.compiletime: stopAt, typeAt;

    const declaration = elaboration.declaredTypes[
        elaboration.meanings.types.symbolOf(aggregate)];
    const scope_ = Scope(elaboration.host.syntaxOf(declaration.module_),
        declaration.module_);
    Type[] result;
    const end = scope_.after(declaration.node);
    for (uint member = declaration.node + 3; member != end;
            member = scope_.after(member)) {
        if (scope_.node(member).kind != Node.Kind.field)
            stopAt(elaboration, scope_, member);
        const type = typeAt(elaboration, scope_, member + 1);
        if (type.isNull)
            scope_.syntax.notImplemented(member, "the type of this field");
        result ~= type.get;
    }
    return result;
}


// Whether `aggregate` has a member with the name whose number is
// `identifier`.
package bool hasMember(Host)(
    ref Elaboration!Host elaboration, in Type aggregate, in uint identifier,
) {
    import snakebite.frontends.rules.compiletime: stopAt;

    const declaration = elaboration.declaredTypes[
        elaboration.meanings.types.symbolOf(aggregate)];
    const scope_ = Scope(elaboration.host.syntaxOf(declaration.module_),
        declaration.module_);
    const end = scope_.after(declaration.node);
    for (uint member = declaration.node + 3; member != end;
            member = scope_.after(member)) {
        if (scope_.node(member).kind != Node.Kind.field)
            stopAt(elaboration, scope_, member);
        // The name of a field is after its type.
        if (scope_.identifierAt(scope_.after(member + 1)) == identifier)
            return true;
    }
    return false;
}
