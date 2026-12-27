module snakebite.frontends.rules.checks;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: FunctionIndex;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, DeclarationIndex, IdentifierNumber, ModuleIndex, NodeIndex,
    TemplateIndex;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation:
    Children, Condition, Declaration, Extent, Node, StaticIfParts, Template,
    TemplateParts;


// The position after each byte of the text of a module.
private enum endOfText = uint.max;


// Checks a module of the program: D checks each declaration of one, also when
// nothing uses it, and the syntax of each template.
package(snakebite.frontends) Validity checkModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex module_,
) {
    const scope_ = elaboration.scopeOf(module_);
    const start = Extent.init;
    const isReadable = areTemplatesReadable(elaboration, scope_, start)
        && hasImported(elaboration, scope_, start.importsTo(scope_.end))
        && !hasConflict(elaboration, scope_);
    if (!isReadable)
        return Validity.invalid;
    // A mixin or a `static if` can declare the name of an import.
    const hasAll = !scope_.isWaiting;
    const isValid = areValid(elaboration, scope_, start)
        && areTrue(elaboration, scope_, scope_.topLevelNodes(start, scope_.end))
        && (hasAll || !hasConflict(elaboration, scope_))
        && checkFunctions(elaboration, scope_);
    return isValid ? Validity.valid : Validity.invalid;
}


// Whether the condition of each `static assert` of `nodes`, a part of the
// module, is true. D reads these after the declarations.
private bool areTrue(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    Children nodes,
) {
    import snakebite.frontends.rules.compiletime: staticCondition;

    foreach (node; nodes) {
        const kind = scope_.node(node).kind;
        if (kind == Node.Kind.staticIf) {
            const branch = takenBranch(scope_, node);
            if (!scope_.isAbsent(branch)
                    && !areTrue(elaboration, scope_, scope_.children(branch)))
                return false;
        }
        if (kind != Node.Kind.staticAssert)
            continue;
        const condition = scope_.firstChild(node);
        const truth = staticCondition(elaboration, scope_, condition);
        if (truth.isNull || !truth.get)
            return false;
    }
    return true;
}


// The branch that the module has of the `static if` at `node`, whose condition
// is known. It can be absent.
private NodeIndex takenBranch(in Scope scope_, in NodeIndex node) @safe {
    const parts = scope_.parts!StaticIfParts(node);
    const first = scope_.condition(scope_.conditionAt(node));
    return first.state == Condition.State.taken ? parts.body_ : parts.else_;
}


// Reads the templates from `start` on. The result says whether their syntax is
// valid.
private bool areTemplatesReadable(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Extent start,
) {
    // The body of a template can have templates, which are added at the end.
    // Not `auto`, which is `const` here: it goes to the end.
    Extent done = start;
    while (done != scope_.end) {
        const end = scope_.end;
        foreach (template_; done.templatesTo(end)) {
            const validity = elaboration.readBody(scope_.module_, template_);
            if (validity == Validity.invalid)
                return false;
        }
        done = end;
    }
    foreach (node; start.nodesTo(done))
        if (scope_.node(node).kind == Node.Kind.missing)
            elaboration.stopAt(scope_, node);
    return true;
}


// Whether the modules that `imports` name are there. An import that the module
// does not have, or not yet, does not count.
private bool hasImported(Imports, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    Imports imports,
) {
    import snakebite.frontends.rules.names: isActive;

    foreach (index; imports) {
        const import_ = scope_.import_(index);
        if (!import_.isLocal
                && isActive(elaboration, scope_, import_.condition)
                && !elaboration.hasImported(scope_.module_, index))
            return false;
    }
    return true;
}


// Checks the declarations of the module from `start` on. D comes to them in the
// order of the text: what is before a mixin or a `static if` does not have the
// names that this declares.
private bool areValid(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Extent start,
) {
    const inOrder = elaboration.openBlock(elaboration.scopeOf(scope_.module_));
    const end = scope_.end;
    // `auto`: it goes to the end.
    auto declarations = start.declarationsTo(end);
    return areValid(
            elaboration,
            scope_,
            scope_.topLevelNodes(start, end),
            declarations,
        )
        && areValidBefore(elaboration, scope_, endOfText, declarations);
}


// As above, for `nodes`, the ones of the module or of a branch of a `static
// if`. `declarations` starts with the first declaration that is not checked,
// and goes on up to the last mixin or `static if` of the nodes.
private bool areValid(Declarations, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    Children nodes,
    ref Declarations declarations,
) {
    foreach (node; nodes) {
        if (!scope_.node(node).addsNames)
            continue;
        const position = scope_.positionOf(node);
        if (!areValidBefore(elaboration, scope_, position, declarations))
            return false;
        const isValid = scope_.node(node).kind == Node.Kind.staticIf
            ? isValidStaticIf(elaboration, scope_, node, declarations)
            : isValidMixin(elaboration, scope_, node);
        if (!isValid)
            return false;
    }
    return true;
}


// Checks the declarations of the module that are before the byte `position`
// and that `declarations` still has, and takes them out.
private bool areValidBefore(Declarations, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in uint position,
    ref Declarations declarations,
) {
    import snakebite.frontends.rules.names: isActive;

    for (; !declarations.empty; declarations.popFront) {
        const declaration = scope_.declaration(declarations.front);
        if (declaration.start >= position)
            break;
        // D checks a local one with the template or the function.
        if (!declaration.isLocal
                && isActive(elaboration, scope_, declaration.condition)
                && !isValid(elaboration, scope_, declaration))
            return false;
    }
    return true;
}


// Whether the declarations of the mixin at `node` are those of an instance of
// a template, and not of the module.
private bool isOfTemplate(in Scope scope_, in NodeIndex node) @safe {
    import snakebite.frontends.rules.mixins: blockAt;

    return scope_.node(node).kind == Node.Kind.templateMixin
        || !blockAt(scope_, node).isNone;
}


// Adds the declarations of the mixin at `node`, or of a `static foreach`, to
// the module, and checks them.
private bool isValidMixin(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.mixins: declareInModule, declareTemplate;

    if (isOfTemplate(scope_, node))
        return declareTemplate(elaboration, scope_, node);
    const start = declareInModule(elaboration, scope_, node);
    if (start.isNull)
        return false;
    const end = scope_.end;
    return areTemplatesReadable(elaboration, scope_, start.get)
        && hasImported(elaboration, scope_, start.get.importsTo(end))
        && hasNewNames(
            elaboration,
            scope_,
            node,
            start.get.declarationsTo(end),
        )
        && areValid(elaboration, scope_, start.get);
}


// Adds the declarations of a branch of the `static if` at `node` to the module,
// and checks them.
private bool isValidStaticIf(Declarations, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    ref Declarations declarations,
) {
    import snakebite.frontends.rules.compiletime: staticCondition;
    import std.algorithm.iteration: filter;

    const parts = scope_.parts!StaticIfParts(node);
    const truth = staticCondition(elaboration, scope_, parts.condition);
    if (truth.isNull)
        return false;
    const first = scope_.conditionAt(node);
    const taken = truth.get ? first : ConditionIndex(first.value + 1);
    elaboration.decide(scope_.module_, first, truth.get);
    elaboration.endWaiting(scope_.module_, /*isMixin*/ false);
    const branch = truth.get ? parts.body_ : parts.else_;
    if (scope_.isAbsent(branch))
        return true;
    foreach (inner; scope_.children(branch))
        if (scope_.node(inner).addsNames)
            elaboration.startWaiting(scope_.module_, isMixin(scope_, inner));
    // `auto`: a range.
    auto imports = scope_.importIndices
        .filter!(index => scope_.import_(index).condition == taken);
    return hasImported(elaboration, scope_, imports)
        && hasNewNames(
            elaboration,
            scope_,
            node,
            scope_.ownDeclarations(taken),
        )
        && areValid(
            elaboration,
            scope_,
            scope_.children(branch),
            declarations,
        );
}


// Whether the node at `node`, which adds names to the module, is a mixin.
private bool isMixin(in Scope scope_, in NodeIndex node) @safe {
    return scope_.node(node).kind == Node.Kind.templateMixin
        || (scope_.node(node).kind == Node.Kind.expansion
            && !isOfTemplate(scope_, node));
}


// Whether D permits the names of `added`, the declarations that the mixin or
// the `static if` at `node` adds to the ones of the module. Stops when
// something used a name before: its meaning can be another one now.
private bool hasNewNames(Declarations, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    Declarations added,
) {
    import snakebite.frontends.rules.meanings: Meaning;
    import snakebite.frontends.rules.mixins: isAloneInModule;
    import snakebite.frontends.rules.names: isActive;

    foreach (index; added) {
        const declaration = scope_.declaration(index);
        if (declaration.isLocal || isInTemplate(scope_, declaration)
                || !isActive(elaboration, scope_, declaration.condition))
            continue;
        // `auto`: it goes to each declaration.
        auto other = scope_.declarationOf(declaration.name);
        for (; other != index; other = scope_.declaration(other).next) {
            const before = scope_.declaration(other);
            if (isActive(elaboration, scope_, before.condition)
                    && isConflict(scope_, before, declaration))
                return false;
        }
        if (!isAloneInModule(elaboration, scope_, node, declaration))
            return false;
        const known =
            elaboration.meaningOfName(scope_.module_, declaration.name);
        if (known == Meaning.unset)
            continue;
        // The checks of the functions before the mixin use only their names.
        const isUnused = known.isSymbol
            && elaboration.firstDeclaration(scope_, declaration.name) != index
            && !elaboration.isRequested(known);
        if (!isUnused)
            scope_.notImplemented(
                node,
                "a mixin that declares a name that something before it uses",
            );
        elaboration.bindName(scope_.module_, declaration.name, Meaning.unset);
    }
    return true;
}


// Whether the declarations `first` and `second` of one name are an error in
// each case.
private bool isConflict(
    in Scope scope_,
    in Declaration first,
    in Declaration second,
) @safe {
    import snakebite.frontends.rules.mixins: areInConflict;

    return !first.node.isNone && !second.node.isNone
        && areInConflict(
            scope_.node(first.node).kind,
            scope_.node(second.node).kind,
        );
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

    foreach (index; scope_.declarationIndices) {
        const template_ = functionAt(elaboration, scope_, index);
        if (template_.isNone)
            continue;
        const record = scope_.template_(template_);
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


// The function, which is no template, that `index` declares when the module has
// the declaration, or none.
private TemplateIndex functionAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in DeclarationIndex index,
) {
    import snakebite.frontends.rules.names: isActive;

    const declaration = scope_.declaration(index);
    const isFunction = !declaration.isLocal && !declaration.node.isNone
        && scope_.node(declaration.node).kind == Node.Kind.template_
        && isActive(elaboration, scope_, declaration.condition);
    if (!isFunction)
        return TemplateIndex.init;
    const record = scope_.parts!TemplateParts(declaration.node).record;
    const template_ = scope_.node(record).template_;
    return scope_.template_(template_).form == Template.Form.function_
        ? template_
        : TemplateIndex.init;
}


// Whether the name of an import in the module is the one of something else.
// Each module has the name `object`, and `import a.b;` gives it the name `a`.
private bool hasConflict(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import snakebite.frontends.rules.names: isActive;

    foreach (index; scope_.declarationIndices) {
        const declaration = scope_.declaration(index);
        if (isInTemplate(scope_, declaration)
                || !isActive(elaboration, scope_, declaration.condition))
            continue;
        const isRenaming = namesModule(declaration);
        const next = elaboration.activeFrom(scope_, declaration.next);
        const isSecond = !next.isNone
            && (isRenaming || namesModule(scope_.declaration(next)));
        const identifier = scope_.identifierOf(declaration.name);
        const isObject = !isRenaming
            && identifier == Identifiers.WellKnown.object_;
        if (isSecond || isObject
                || startsImport(elaboration, scope_, identifier))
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
private bool startsImport(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
) {
    import snakebite.frontends.rules.names: isActive;

    foreach (index; scope_.importIndices) {
        const import_ = scope_.import_(index);
        if (import_.isOpen && !import_.isLocal
                && scope_.pathOf(index)[0] == identifier
                && isActive(elaboration, scope_, import_.condition))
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
    import snakebite.frontends.rules.declarations: errorBefore;
    import snakebite.frontends.rules.meanings: Meaning;

    const before = elaboration.meaningOfName(scope_.module_, declaration.name);
    if (isValidNow(elaboration, scope_, declaration))
        return true;
    if (before != Meaning.unset)
        scope_.notImplementedAt(
            declaration.start,
            errorBefore,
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
            return hasValidParameters(elaboration, scope_, declaration.node)
                && isValidFunction(elaboration, scope_, declaration.node);
        case enumType:
            return hasValidMembers(elaboration, meaning.type);
        case aggregate:
            return isValidAggregate(elaboration, meaning.type);
        case staticVariable:
            return isValidVariable(elaboration, meaning.variable);
        case alias_, enumConstant, importedName, templateMixin:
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
                    fullImport, message, lateName, mixedPart, expansion,
                    scopeGuard, tryFinally:
            internalFailure(text(kind, " is not a declaration of a module"));
    }
}


// Whether the types of the function that the node `node` declares, which can be
// a template, are valid. D reads them when it comes to the function. That
// matters only when a mixin or a `static if` after it can declare a name.
private bool isValidFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.meanings: Symbol;
    import snakebite.frontends.rules.requests: plainFunction;

    if (!scope_.isWaiting)
        return true;
    const record = scope_.parts!TemplateParts(node).record;
    const template_ = scope_.node(record).template_;
    if (scope_.template_(template_).form != Template.Form.function_)
        return true;
    const set = Symbol(scope_.module_, template_, scope_.instance);
    return plainFunction(elaboration, scope_, node, set, template_).isValid;
}


// The function `main` of the module, or none.
package(snakebite.frontends)
imported!"snakebite.frontends.rules.meanings".FunctionIndex mainOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex module_,
) {
    import snakebite.frontends.rules.meanings: FunctionIndex, Meaning;
    import snakebite.frontends.rules.mixins: mixedInModule;
    import snakebite.frontends.rules.names: moduleMeaningAt;
    import snakebite.frontends.rules.requests: plainFunction;

    enum identifier = Identifiers.WellKnown.main_;
    const scope_ = elaboration.scopeOf(module_);
    const index = elaboration.firstDeclaration(
        scope_,
        elaboration.nameIn(module_, identifier),
    );
    const symbol = index.isNone
        ? mixedInModule(elaboration, scope_, identifier)
        : moduleMeaningAt(
            elaboration,
            scope_,
            scope_.declaration(index).name,
            scope_.declaration(index).start,
        );
    const isSecond = !index.isNone
        && mixedInModule(elaboration, scope_, identifier) != Meaning.unset;
    if (isSecond)
        scope_.notImplemented(
            scope_.declaration(index).node,
            "two functions with the name `main`",
        );
    if (!symbol.isSymbol)
        return FunctionIndex.init;
    // `int main()() {}` is a template and no entry point.
    const set = elaboration.symbolOf(symbol);
    const user = elaboration.scopeOf(set.module_);
    const template_ = user.template_(set.template_);
    if (template_.form != Template.Form.function_)
        return FunctionIndex.init;
    if (!template_.nextOverload.isNone)
        user.notImplemented(
            template_.calledWith,
            "two functions with the name `main`",
        );
    const meaning = plainFunction(
        elaboration,
        user,
        template_.calledWith,
        set,
        set.template_,
    );
    return meaning.isFunction ? meaning.function_ : FunctionIndex.init;
}
