module snakebite.frontends.rules.checks;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.syntax.numbers:
    ModuleIndex, TemplateIndex;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation: Declaration, Node;


// Checks a module of the program: D checks each declaration of one, also when
// nothing uses it, and the syntax of each template.
package(snakebite.frontends) Validity checkModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex module_,
) {
    import snakebite.frontends.rules.compiletime: truthOf;

    const scope_ = elaboration.scopeOf(module_);
    // The body of a template can have templates, which are added at the end.
    for (uint i = 0; i != scope_.numTemplates; ++i)
        if (elaboration.readBody(module_, TemplateIndex(i)) == Validity.invalid)
            return Validity.invalid;
    foreach (node; scope_.nodeIndices)
        if (scope_.node(node).kind == Node.Kind.missing)
            elaboration.stopAt(scope_, node);

    foreach (index; scope_.importIndices)
        if (!scope_.import_(index).isLocal
                && !elaboration.hasImported(module_, index))
            return Validity.invalid;
    foreach (index; scope_.declarationIndices) {
        const declaration = scope_.declaration(index);
        // D checks a local one with the template or the function.
        if (!declaration.isLocal && !isValid(elaboration, scope_, declaration))
            return Validity.invalid;
    }
    foreach (node; scope_.topLevelNodes) {
        if (scope_.node(node).kind != Node.Kind.staticAssert)
            continue;
        const truth = truthOf(elaboration, scope_, scope_.firstChild(node));
        if (truth.isNull || !truth.get)
            return Validity.invalid;
    }
    return checkFunctions(elaboration, scope_)
        ? Validity.valid
        : Validity.invalid;
}


// Checks the body of each function of the module that is no template, and then
// each body that something asked for. The result says whether all are valid.
private bool checkFunctions(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import snakebite.frontends.rules.functions: readNow;
    import snakebite.frontends.rules.names: moduleMeaning;
    import snakebite.frontends.rules.requests: demandPlain;
    import snakebite.frontends.syntax.representation: Template;

    foreach (i; 0 .. scope_.numTemplates) {
        const template_ = TemplateIndex(i);
        const record = scope_.template_(template_);
        if (record.form != Template.Form.function_ || !record.outer.isNone)
            continue;
        const symbol = moduleMeaning(
            elaboration,
            scope_,
            record.name,
            record.nameNode,
        );
        if (!symbol.isValid)
            return false;
        // An alias of the same name can be the one that is chosen.
        if (!symbol.isSymbol)
            scope_.notImplemented(record.nameNode, "this declaration");
        if (!demandPlain(elaboration, scope_, symbol, template_))
            return false;
    }
    while (true) {
        const next = elaboration.dequeue;
        if (next.isNone)
            return true;
        if (!readNow(elaboration, next))
            return false;
    }
}


private bool isValid(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Declaration declaration,
) {
    import snakebite.frontends.rules.aggregates: isValidAggregate;
    import snakebite.frontends.rules.declarations: hasValidParameters;
    import snakebite.frontends.rules.enums: hasValidMembers;
    import snakebite.frontends.rules.names: moduleMeaningAt;

    const isBinding = !declaration.import_.isNone;
    // The instances of the template around it bind the name.
    if (isBinding && scope_.import_(declaration.import_).isLocal)
        return true;
    // The rest is a name before a `=` in an import, which nothing reads until
    // a use of it.
    if (declaration.node.isNone && !isBinding)
        return true;
    const kind = isBinding
        ? Node.Kind.importedName
        : scope_.node(declaration.node).kind;
    const meaning = moduleMeaningAt(
        elaboration,
        scope_,
        declaration.name,
        declaration.start,
    );
    if (!meaning.isValid)
        return false;
    if (kind == Node.Kind.template_)
        return hasValidParameters(elaboration, scope_, declaration.node);
    if (kind == Node.Kind.enumType)
        return hasValidMembers(elaboration, meaning.type);
    return kind != Node.Kind.aggregate
        || isValidAggregate(elaboration, meaning.type);
}


// The function `main` of the module, or none.
package(snakebite.frontends)
imported!"snakebite.frontends.rules.meanings".FunctionIndex mainOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex module_,
) {
    import snakebite.frontends.rules.meanings: FunctionIndex;
    import snakebite.frontends.rules.names: moduleMeaningAt;
    import snakebite.frontends.rules.requests: plainMeaning;
    import snakebite.frontends.syntax.identifiers: Identifiers;
    import snakebite.frontends.syntax.representation: Template;

    const scope_ = elaboration.scopeOf(module_);
    const index = scope_.declarationOf(Identifiers.WellKnown.main_);
    if (index.isNone)
        return FunctionIndex.init;
    const declaration = scope_.declaration(index);
    const symbol = moduleMeaningAt(
        elaboration,
        scope_,
        declaration.name,
        declaration.start,
    );
    if (!symbol.isSymbol)
        return FunctionIndex.init;
    // `int main()() {}` is a template and no entry point.
    const template_ = elaboration.symbolOf(symbol).template_;
    if (scope_.template_(template_).form != Template.Form.function_)
        return FunctionIndex.init;
    const meaning =
        plainMeaning(elaboration, scope_, declaration.node, symbol);
    return meaning.isFunction ? meaning.function_ : FunctionIndex.init;
}
