module snakebite.frontends.rules.checks;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.syntax.numbers:
    ModuleIndex, NodeIndex, TemplateIndex;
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
        if (elaboration.readBody(module_, TemplateIndex(i))
                == Validity.invalid)
            return Validity.invalid;
    foreach (node; scope_.nodeIndices)
        if (scope_.node(node).kind == Node.Kind.missing)
            elaboration.stopAt(scope_, node);

    foreach (index; scope_.importIndices)
        if (!elaboration.hasImported(module_, index))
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
    foreach (i; 0 .. scope_.numTemplates)
        if (!hasValidParameters(elaboration, scope_, TemplateIndex(i)))
            return Validity.invalid;
    return checkFunctions(elaboration, scope_)
        ? Validity.valid
        : Validity.invalid;
}


// Whether the types in the parameters of the template are types. D checks
// those that do not depend on an argument, also when nothing uses the
// template.
private bool hasValidParameters(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TemplateIndex template_,
) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.deduction: Parameters;
    import snakebite.frontends.syntax.representation:
        ParameterUse, TemplateParameterParts;

    // An instance of the template around it checks the others.
    if (!scope_.template_(template_).outer.isNone)
        return true;
    const parameters = Parameters(scope_, scope_.parametersOf(template_));
    foreach (node; parameters.nodes.save) {
        const use = scope_.node(node).parameterUse;
        const parts = scope_.parts!TemplateParameterParts(node);
        const isValue = use.kind == ParameterUse.Kind.value;
        const type = isValue ? parts.type : parts.specialisation;
        const isType = isValue || use.kind == ParameterUse.Kind.type;
        if (!isType || scope_.isAbsent(type))
            continue;
        if (isValue && parameters.isIn(use.slot, type))
            scope_.notImplemented(
                type,
                "a parameter of a template in its own type",
            );
        if (!parameters.areIn(type)) {
            if (typeAt(elaboration, scope_, type).isNull)
                return false;
        } else if (hasMember(scope_, type))
            scope_.notImplemented(
                type,
                "a member of a parameter in the parameters of a template",
            );
    }
    return true;
}


private bool hasMember(in Scope scope_, in NodeIndex node)
    @safe @nogc nothrow pure
{
    foreach (item; scope_.tree(node))
        if (item.kind == Node.Kind.dot)
            return true;
    return false;
}


// Checks the body of each function of the module that is no template, and then
// each body that something asked for. The result says whether all are valid.
private bool checkFunctions(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import snakebite.frontends.rules.functions: demandBody, readNow;
    import snakebite.frontends.rules.meanings: Symbol;
    import snakebite.frontends.rules.requests: plainMeaning;
    import snakebite.frontends.syntax.representation: Template;

    foreach (i; 0 .. scope_.numTemplates) {
        const template_ = TemplateIndex(i);
        const record = scope_.template_(template_);
        if (record.form != Template.Form.function_ || !record.outer.isNone)
            continue;
        const symbol = elaboration.ofSymbol(
            Symbol(scope_.module_, template_, scope_.instance),
        );
        const meaning = plainMeaning(
            elaboration,
            scope_,
            record.calledWith,
            symbol,
        );
        if (!meaning.isValid || !demandBody(elaboration, meaning.function_))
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
    import snakebite.frontends.rules.aggregates: isInItself;
    import snakebite.frontends.rules.enums: hasValidMembers;
    import snakebite.frontends.rules.names: moduleMeaningAt;

    const isBinding = !declaration.import_.isNone;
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
    if (kind == Node.Kind.enumType)
        return hasValidMembers(elaboration, meaning.type);
    return kind != Node.Kind.aggregate
        || !isInItself(elaboration, meaning.type);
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
