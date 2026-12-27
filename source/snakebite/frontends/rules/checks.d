module snakebite.frontends.rules.checks;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: FunctionIndex;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, ModuleIndex, TemplateIndex;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation:
    Declaration, Node, Template;


// Checks a module of the program: D checks each declaration of one, also when
// nothing uses it, and the syntax of each template.
package(snakebite.frontends) Validity checkModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex module_,
) {
    import snakebite.frontends.rules.compiletime: staticCondition;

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
    if (hasConflict(scope_))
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
        const condition = scope_.firstChild(node);
        const truth = staticCondition(elaboration, scope_, condition);
        if (truth.isNull || !truth.get)
            return Validity.invalid;
    }
    return checkFunctions(elaboration, scope_)
        ? Validity.valid
        : Validity.invalid;
}


// Checks the body of each function of the module that is no template, and each
// body that something asks for. The result says whether all are valid.
private bool checkFunctions(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import snakebite.frontends.rules.functions: readNow;
    import snakebite.frontends.rules.names: moduleMeaning;
    import snakebite.frontends.rules.requests: demandPlain;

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
            scope_.notImplemented(
                record.nameNode,
                "an alias and a function with one name",
            );
        const function_ = demandPlain(elaboration, scope_, symbol, template_);
        if (!function_.isValid)
            return false;
        if (!record.block.isNone && !readNow(elaboration, function_.function_))
            return false;
        // dmd reads what the body asks for before the next function: what asks
        // for an instance first counts for the limit of `Nesting`.
        if (!checkAsked(elaboration, scope_))
            return false;
    }
    return checkAsked(elaboration, scope_);
}


// Checks each body that something asked for. The result says whether all are
// valid.
private bool checkAsked(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import snakebite.frontends.rules.functions: isInferred, readNow;

    // dmd reads such a function in the order of the text.
    bool hasOwnTurn(in FunctionIndex index) {
        const instance = elaboration.functionAt(index).instance;
        return elaboration.instance(instance).module_ == scope_.module_
            && elaboration.instance(instance).outer.isNone
            && elaboration.templateOf(instance).form == Template.Form.function_
            && !isInferred(elaboration, index);
    }

    while (true) {
        const next = elaboration.dequeue;
        if (next.isNone)
            return true;
        if (!hasOwnTurn(next) && !readNow(elaboration, next))
            return false;
    }
}


// Whether the name of an import in the module is the one of something else.
// Each module has the name `object`, and `import a.b;` gives it the name `a`.
private bool hasConflict(in Scope scope_) @safe {
    foreach (index; scope_.declarationIndices) {
        const declaration = scope_.declaration(index);
        if (isInTemplate(scope_, declaration))
            continue;
        const isRenaming = namesModule(declaration);
        const next = declaration.next;
        const isSecond = !next.isNone
            && (isRenaming || namesModule(scope_.declaration(next)));
        const identifier = scope_.identifierOf(declaration.name);
        const isObject = !isRenaming
            && identifier == Identifiers.WellKnown.object_;
        if (isSecond || isObject || startsImport(scope_, identifier))
            return true;
    }
    return false;
}


// Whether `declaration` is the `a` of `import a = b;`.
private bool namesModule(in Declaration declaration)
    @safe @nogc nothrow pure
{
    return declaration.node.isNone && declaration.import_.isNone;
}


// Whether an import in a template binds the name: the instances of the template
// have it, and not the module.
private bool isInTemplate(in Scope scope_, in Declaration declaration)
    @safe @nogc nothrow pure
{
    return !declaration.import_.isNone
        && scope_.import_(declaration.import_).isLocal;
}


// Whether an import gives the module the name `identifier`, as the first part
// of the name of another module.
private bool startsImport(in Scope scope_, in IdentifierNumber identifier)
    @safe
{
    foreach (index; scope_.importIndices) {
        const import_ = scope_.import_(index);
        if (import_.isOpen && !import_.isLocal
                && scope_.pathOf(index)[0] == identifier)
            return true;
    }
    return false;
}


// Whether `declaration` is valid. An error is no error of the program for dmd
// when a test found it before, for example the test
// `__traits(compiles, later)`.
private bool isValid(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Declaration declaration,
) {
    import snakebite.frontends.rules.meanings: Meaning;

    const before = elaboration.meaningOfName(scope_.module_, declaration.name);
    if (isValidNow(elaboration, scope_, declaration))
        return true;
    if (before != Meaning.unset)
        scope_.notImplementedAt(
            declaration.start,
            "an error in a declaration that something used before it",
        );
    return false;
}


private bool isValidNow(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Declaration declaration,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.aggregates: isValidAggregate;
    import snakebite.frontends.rules.declarations: hasValidParameters;
    import snakebite.frontends.rules.enums: hasValidMembers;
    import snakebite.frontends.rules.names: checkMissingName, moduleMeaningAt;
    import snakebite.frontends.rules.variables: isValidVariable;
    import std.conv: text;

    // Nothing reads the name of an import until a use of it.
    if (isInTemplate(scope_, declaration) || namesModule(declaration))
        return true;
    const kind = declaration.import_.isNone
        ? scope_.node(declaration.node).kind
        : Node.Kind.importedName;
    const meaning = moduleMeaningAt(
        elaboration,
        scope_,
        declaration.name,
        declaration.start,
    );
    if (!meaning.isValid) {
        if (kind == Node.Kind.importedName)
            checkMissingName(scope_, declaration);
        return false;
    }
    final switch (kind) with (Node.Kind) {
        case template_:
            return hasValidParameters(elaboration, scope_, declaration.node);
        case enumType:
            return hasValidMembers(elaboration, meaning.type);
        case aggregate:
            return isValidAggregate(elaboration, meaning.type);
        case staticVariable:
            return isValidVariable(elaboration, meaning.variable);
        case alias_, enumConstant, importedName:
            return true;
        case basicType, name, parameter, integer, boolean, absent, break_,
                    continue_, breakTo, continueTo, goto_, gotoDefault, slot,
                    plainName, null_, floating_, string_, dollar, obsoleteType,
                    typeKeyword, templateRecord, functionLiteral, foreachForm,
                    variableRecord, namedArgument, with_, missing, variable,
                    uninitialized, compound, expression, if_, while_, do_, for_,
                    switch_, finalSwitch, case_, caseRange, default_, gotoCase,
                    label, foreach_, return_, comma, assign, conditional,
                    andAnd, orOr, binary, unary, not, prefixStep, postfixStep,
                    cast_, call, addressOf, dereference, moduleScope, dot,
                    instance, index, slice, arrayLiteral, qualified, pointer,
                    functionType, parameterType, typeof_, vector, is_, traits,
                    enumMember, successor, field, templateParameter,
                    aliasAssign, staticIf, staticForeach, staticAssert, assert_,
                    fullImport, message:
            internalFailure(text(kind, " is not a declaration of a module"));
    }
}


// The function `main` of the module, or none.
package(snakebite.frontends)
imported!"snakebite.frontends.rules.meanings".FunctionIndex mainOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex module_,
) {
    import snakebite.frontends.rules.meanings: FunctionIndex;
    import snakebite.frontends.rules.names: moduleMeaningAt;
    import snakebite.frontends.rules.requests: plainFunction;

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
    const set = elaboration.symbolOf(symbol);
    const template_ = scope_.template_(set.template_);
    if (template_.form != Template.Form.function_)
        return FunctionIndex.init;
    if (!template_.nextOverload.isNone)
        scope_.notImplemented(
            declaration.node,
            "two functions with the name `main`",
        );
    const meaning = plainFunction(
        elaboration,
        scope_,
        declaration.node,
        set,
        set.template_,
    );
    return meaning.isFunction ? meaning.function_ : FunctionIndex.init;
}
