module snakebite.frontends.rules.checks;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation:
    Declaration, Node, Template;


// Checks the module of `scope_`, a module of the program: D checks each
// declaration of one, also when nothing uses it, and the syntax of each
// template.
package(snakebite.frontends) Validity checkModule(Host)(
    ref Elaboration!Host elaboration, in Scope scope_,
) {
    import snakebite.frontends.rules.compiletime: stopAt, truthOf;

    // The body of a template can have templates, which are added at the end.
    for (uint index = 0; index != scope_.syntax.templates.length; ++index)
        if (scope_.syntax.templates[index].block != Template.none
                && elaboration.host.readBody(scope_.module_, index)
                    == Validity.invalid)
            return Validity.invalid;
    foreach (node; 0 .. scope_.syntax.nodes.length)
        if (scope_.node(node).kind == Node.Kind.missing)
            stopAt(elaboration, scope_, node);

    foreach (index; 0 .. scope_.syntax.imports.length)
        if (!elaboration.host.hasImported(scope_.module_, index))
            return Validity.invalid;
    foreach (index; 0 .. scope_.syntax.declarations.length)
        if (!isValid(elaboration, scope_, index))
            return Validity.invalid;
    const end = scope_.syntax.nodes.length;
    for (uint node = 0; node < end; node = scope_.after(node)) {
        if (scope_.node(node).kind != Node.Kind.staticAssert)
            continue;
        const truth = truthOf(elaboration, scope_, node + 1);
        if (truth.isNull || !truth.get)
            return Validity.invalid;
    }
    return Validity.valid;
}


private bool isValid(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint index,
) {
    import snakebite.frontends.rules.aggregates: fieldTypes;
    import snakebite.frontends.rules.lookup: moduleMeaning;
    import snakebite.frontends.rules.typetable: TypeTable;

    const declaration = scope_.syntax.declarations[index];
    if (declaration.node == Declaration.none) {
        // A name that a selective import binds.
        return declaration.import_ == Declaration.none
            || moduleMeaning(elaboration, scope_, declaration.name, /*node*/ 0)
                != Meaning.invalid;
    }
    if (scope_.node(declaration.node).kind == Node.Kind.function_)
        return true;
    const meaning = moduleMeaning(
        elaboration, scope_, declaration.name, declaration.node);
    if (!meaning.isValid)
        return false;
    with (Node.Kind) switch (scope_.node(declaration.node).kind) {
        case enumType:
            import snakebite.frontends.rules.enums: hasValidMembers;

            return hasValidMembers(elaboration, meaning.type);
        case aggregate:
            fieldTypes(elaboration, meaning.type);
            return true;
        default:
            return true;
    }
}
