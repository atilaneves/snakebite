module snakebite.frontends.rules.checks;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, ModuleIndex, TemplateIndex;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation: Declaration, Node;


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
    foreach (index; scope_.declarationIndices)
        if (!isValid(elaboration, scope_, scope_.declaration(index)))
            return Validity.invalid;
    foreach (node; scope_.topLevelNodes) {
        if (scope_.node(node).kind != Node.Kind.staticAssert)
            continue;
        const condition = scope_.firstChild(node);
        const truth = staticCondition(elaboration, scope_, condition);
        if (truth.isNull || !truth.get)
            return Validity.invalid;
    }
    return Validity.valid;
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
    import snakebite.frontends.rules.aggregates: hasValidFields, isInItself;
    import snakebite.frontends.rules.declarations: hasValidParameters;
    import snakebite.frontends.rules.enums: hasValidMembers;
    import snakebite.frontends.rules.names: checkMissingName, moduleMeaningAt;
    import std.conv: text;

    // Nothing reads the name of an import until a use of it.
    if (isInTemplate(scope_, declaration) || namesModule(declaration))
        return true;
    const kind = declaration.import_.isNone
        ? scope_.node(declaration.node).kind
        : Node.Kind.importedName;
    // The reading of its body checks a function. The rules for functions
    // cannot say yet if two with one name have the same parameters, which is an
    // error.
    if (kind == Node.Kind.function_) {
        if (!declaration.next.isNone)
            scope_.notImplementedAt(
                declaration.start,
                "two functions with one name",
            );
        return true;
    }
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
            return hasValidFields(elaboration, meaning.type)
                && !isInItself(elaboration, meaning.type);
        case alias_, enumConstant, importedName:
            return true;
        case basicType, name, parameter, block, integer, boolean, local,
                absent, break_, continue_, slot, plainName, null_,
                otherLiteral, dollar, obsoleteType, typeKeyword,
                templateRecord, functionLiteral, foreachForm, missing,
                function_, variable, uninitialized, compound, expression, if_,
                while_, do_, for_, return_, comma, assign, conditional, andAnd,
                orOr, binary, unary, not, prefixStep, postfixStep, cast_, call,
                addressOf, dereference, moduleScope, dot, instance, index,
                slice, arrayLiteral, qualified, pointer, typeof_, vector, is_,
                traits, enumMember, field, templateParameter, aliasAssign,
                staticIf, staticForeach, staticAssert:
            internalFailure(text(kind, " is not a declaration of a module"));
    }
}
