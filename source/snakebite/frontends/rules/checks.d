module snakebite.frontends.rules.checks;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, ModuleIndex, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation: Declaration, Extent, Node;
import std.typecons: Nullable;


// Checks a module of the program: D checks each declaration of one, also when
// nothing uses it, and the syntax of each template.
package(snakebite.frontends) Validity checkModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex module_,
) {
    import snakebite.frontends.rules.compiletime: staticCondition;

    const scope_ = elaboration.scopeOf(module_);
    const start = Extent.init;
    if (!isReadable(elaboration, scope_, start) || hasConflict(scope_))
        return Validity.invalid;
    const end = scope_.end;
    if (!areValid(elaboration, scope_, start))
        return Validity.invalid;
    // D reads these after the declarations.
    foreach (node; scope_.topLevelNodes(start, scope_.end)) {
        if (scope_.node(node).kind != Node.Kind.staticAssert)
            continue;
        const condition = scope_.firstChild(node);
        const truth = staticCondition(elaboration, scope_, condition);
        if (truth.isNull || !truth.get)
            return Validity.invalid;
    }
    // A mixin can declare the name of an import.
    const isValid = (scope_.end == end || !hasConflict(scope_))
        && checkFunctions(elaboration, scope_);
    return isValid ? Validity.valid : Validity.invalid;
}


// Reads the templates from `start` on. The result says whether their syntax is
// valid, and whether the modules that the imports name are there.
private bool isReadable(Lookup)(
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
    foreach (index; start.importsTo(done))
        if (!scope_.import_(index).isLocal
                && !elaboration.hasImported(scope_.module_, index))
            return false;
    return true;
}


// Checks the declarations of the module from `start` on. D reads the text of a
// mixin when it comes to it: what is before the mixin does not have the names
// that this declares.
private bool areValid(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Extent start,
) {
    import snakebite.frontends.rules.mixins: declareTemplate;

    const end = scope_.end;
    // `auto`: it goes to the end.
    auto declarations = start.declarationsTo(end);
    bool areValidBefore(in uint position) {
        for (; !declarations.empty; declarations.popFront) {
            const declaration = scope_.declaration(declarations.front);
            if (declaration.start >= position)
                break;
            // D checks a local one with the template or the function.
            if (!declaration.isLocal
                    && !isValid(elaboration, scope_, declaration))
                return false;
        }
        return true;
    }

    foreach (node; scope_.topLevelNodes(start, end)) {
        const kind = scope_.node(node).kind;
        const isStaticIf = kind == Node.Kind.staticIf;
        const addsNames = isStaticIf || kind == Node.Kind.templateMixin
            || kind == Node.Kind.mixinDeclaration;
        if (!addsNames)
            continue;
        if (!areValidBefore(scope_.positionOf(node)))
            return false;
        const isInstance = !isStaticIf && isOfTemplate(scope_, node);
        const isValid = isInstance
            ? declareTemplate(elaboration, scope_, node)
            : isValidMixin(elaboration, scope_, node);
        if (!isValid)
            return false;
    }
    return areValidBefore(uint.max);
}


// Whether the declarations of the mixin at `node` are those of an instance of
// a template, and not of the module.
private bool isOfTemplate(in Scope scope_, in NodeIndex node) @safe {
    import snakebite.frontends.rules.mixins: blockAt;

    return scope_.node(node).kind == Node.Kind.templateMixin
        || !blockAt(scope_, node).isNone;
}


// Adds the declarations of the text of the mixin at `node`, or of a
// `static if`, to the module, and checks them.
private bool isValidMixin(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.mixins: declareInModule;

    const start = scope_.node(node).kind == Node.Kind.staticIf
        ? declareBranch(elaboration, scope_, node)
        : declareInModule(elaboration, scope_, node);
    return !start.isNull
        && isReadable(elaboration, scope_, start.get)
        && hasNewNames(elaboration, scope_, node, start.get)
        && areValid(elaboration, scope_, start.get);
}


// Reads the branches of the `static if` at `node`. D adds the declarations of
// one of them to the module. Returns the place where they start, or null when
// the `static if` is not valid.
private Nullable!Extent declareBranch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: staticCondition;
    import snakebite.frontends.syntax.representation: StaticIfParts;
    import std.typecons: nullable;

    const parts = scope_.parts!StaticIfParts(node);
    const truth = staticCondition(elaboration, scope_, parts.condition);
    if (truth.isNull)
        return Nullable!Extent.init;
    elaboration.endWaiting(scope_.module_);
    const start = scope_.end;
    bool isValid(in NodeIndex branch, in bool isTaken) {
        return scope_.isAbsent(branch)
            || elaboration.readBranch(scope_.module_, branch, isTaken)
                == Validity.valid;
    }
    return isValid(parts.body_, truth.get) && isValid(parts.else_, !truth.get)
        ? nullable!Extent(start)
        : Nullable!Extent.init;
}


// Whether D permits the names that the mixin at `node`, whose declarations are
// the ones from `start` on, adds to the ones of the module. Stops when
// something used a name before: its meaning can be another one now.
private bool hasNewNames(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Extent start,
) {
    import snakebite.frontends.rules.meanings: Meaning;
    import snakebite.frontends.rules.mixins: isAloneInModule;

    foreach (index; start.declarationsTo(scope_.end)) {
        const declaration = scope_.declaration(index);
        if (declaration.isLocal || isInTemplate(scope_, declaration))
            continue;
        // `auto`: it goes to each declaration.
        auto other = scope_.declarationOf(declaration.name);
        for (; other != index; other = scope_.declaration(other).next)
            if (isConflict(scope_, scope_.declaration(other), declaration))
                return false;
        if (!isAloneInModule(elaboration, scope_, node, declaration))
            return false;
        const known =
            elaboration.meaningOfName(scope_.module_, declaration.name);
        if (known == Meaning.unset)
            continue;
        // The checks of the functions before the mixin use only their names.
        const isUnused = known.isSymbol
            && scope_.declarationOf(declaration.name) != index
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


// Checks the body of each function of the module that is no template, and then
// each body that something asked for. The result says whether all are valid.
private bool checkFunctions(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import snakebite.frontends.rules.functions: demandBody, readNow;
    import snakebite.frontends.rules.meanings: Symbol;
    import snakebite.frontends.rules.plainfunctions: isRepeated;
    import snakebite.frontends.rules.requests: plainFunction;
    import snakebite.frontends.syntax.representation: Template;

    foreach (i; 0 .. scope_.numTemplates) {
        const template_ = TemplateIndex(i);
        const record = scope_.template_(template_);
        if (record.form != Template.Form.function_ || !record.outer.isNone)
            continue;
        const set = Symbol(scope_.module_, template_, scope_.instance);
        const meaning = plainFunction(
            elaboration,
            scope_,
            record.calledWith,
            set,
            template_,
        );
        if (!meaning.isValid || !demandBody(elaboration, meaning.function_))
            return false;
        if (isRepeated(elaboration, scope_, set, meaning.function_))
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
        case alias_, enumConstant, importedName, templateMixin:
            return true;
        case basicType, name, parameter, integer, boolean, absent, break_,
                continue_, slot, plainName, null_, otherLiteral, string_,
                dollar, obsoleteType, typeKeyword, templateRecord,
                functionLiteral, foreachForm, missing, variable, uninitialized,
                compound, expression, if_, while_, do_, for_, return_, comma,
                assign, conditional, andAnd, orOr, binary, unary, not,
                prefixStep, postfixStep, cast_, call, addressOf, dereference,
                moduleScope, dot, instance, index, slice, arrayLiteral,
                qualified, pointer, typeof_, vector, is_, traits, enumMember,
                field, templateParameter, aliasAssign, staticIf, staticForeach,
                staticAssert, assert_, lateName, mixin_, mixinDeclaration:
            internalFailure(text(kind, " is not a declaration of a module"));
    }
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
    import snakebite.frontends.syntax.representation: Template;

    enum identifier = Identifiers.WellKnown.main_;
    const scope_ = elaboration.scopeOf(module_);
    const index = scope_.declarationOf(identifier);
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
