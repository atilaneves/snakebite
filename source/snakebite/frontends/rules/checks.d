module snakebite.frontends.rules.checks;


private:


import snakebite.frontends.rules.declarations: templateOf;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: FunctionIndex;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, DeclarationIndex, IdentifierNumber, ModuleIndex, NodeIndex,
    TemplateIndex;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation:
    Children, Condition, Declaration, Extent, Node, Representation,
    StaticIfParts, Template, TemplateParts, UserAttribute;


// The position after each byte of the text of a module.
private enum endOfText = uint.max;


// Checks the modules of the program: D checks each declaration of one, also when
// nothing uses it, and the syntax of each template. As dmd does, it goes over
// the declarations of a module after those of the modules that it imports, then
// over each `static assert`, and over the function bodies at the end.
package(snakebite.frontends) Validity checkModules(Lookup, Roots)(
    ref Elaboration!Lookup elaboration,
    Roots roots,
) {
    import snakebite.frontends.rules.analysisorder: AnalysisPlace;
    import snakebite.frontends.rules.symbols: checkSymbols;

    // This comes first for all modules, because the check of one can go through
    // the imports of another one.
    foreach (root; roots) {
        const scope_ = elaboration.scopeOf(root);
        const start = Extent.init;
        const isReadable = areTemplatesReadable(elaboration, scope_, start)
            && areImportsThere(
                elaboration,
                scope_,
                start.importsTo(scope_.end),
            );
        if (!isReadable)
            return Validity.invalid;
    }
    // `auto`: the check of each module changes it.
    auto isChecked = new bool[roots.length];
    foreach (root; roots)
        if (!areDeclarationsValid(elaboration, root, isChecked))
            return Validity.invalid;
    elaboration.analysisPlace = AnalysisPlace.init;
    foreach (root; roots) {
        const scope_ = elaboration.scopeOf(root);
        const nodes = scope_.topLevelNodes(Extent.init, scope_.end);
        if (!areTrue(elaboration, scope_, nodes)
                || !areAttributesValid(elaboration, scope_))
            return Validity.invalid;
    }
    foreach (root; roots)
        if (!checkFunctions(elaboration, elaboration.scopeOf(root)))
            return Validity.invalid;
    if (elaboration.hasErrorOutsideTests)
        return Validity.invalid;
    checkSymbols(elaboration);
    return Validity.valid;
}


// Whether the declarations of the module, and before them those of the modules
// of the program that it imports, are valid. `isChecked` says for which modules
// something asked.
private bool areDeclarationsValid(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex module_,
    bool[] isChecked,
) {
    import snakebite.frontends.rules.analysisorder: AnalysisPlace;

    if (isChecked[module_.value])
        return true;
    isChecked[module_.value] = true;
    const scope_ = elaboration.scopeOf(module_);
    foreach (index; scope_.importIndices) {
        const imported =
            elaboration.loadedModule(elaboration.pathOf(module_, index));
        if (!imported.isNone && elaboration.isRoot(imported)
                && !areDeclarationsValid(elaboration, imported, isChecked))
            return false;
    }
    // A mixin or a `static if` can declare the name of an import.
    const hasAll = !scope_.isWaiting;
    elaboration.analysisPlace = AnalysisPlace.init;
    if (hasConflict(elaboration, scope_)
            || !areValid(elaboration, scope_, Extent.init))
        return false;
    elaboration.analysisPlace = AnalysisPlace.init;
    return hasAll || !hasConflict(elaboration, scope_);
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


// Whether D accepts the attributes of the module that are in no template.
private bool areAttributesValid(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import snakebite.frontends.rules.attributes: isValidAttribute;

    foreach (attribute; scope_.userAttributes)
        if (isRead(elaboration, scope_, attribute)
                && !isValidAttribute(elaboration, scope_, attribute.node))
            return false;
    return true;
}


// Whether `attribute` is in the module, and in no template.
private bool isRead(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in UserAttribute attribute,
) {
    import snakebite.frontends.rules.names: isActive;

    return !attribute.node.isNone && attribute.template_.isNone
        && isActive(elaboration, scope_, attribute.condition);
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
        if (scope_.node(node).kind == Node.Kind.missing
                && !scope_.node(node).isSyntaxKnown)
            elaboration.stopAt(scope_, node);
    return true;
}


// Whether the modules that `imports`, which the module gets now, name are
// there. An import that the module does not have, or not yet, does not count.
private bool areImportsThere(Imports, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    Imports imports,
) {
    import snakebite.frontends.rules.names: isActive;

    foreach (index; imports) {
        const import_ = scope_.import_(index);
        if (import_.isLocal
                || !isActive(elaboration, scope_, import_.condition))
            continue;
        if (!elaboration.hasImported(scope_.module_, index))
            return false;
    }
    return true;
}


// As above, for the imports that a mixin or a `static if` gives the module
// after the check of the declarations started.
private bool areNewImportsThere(Imports, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    Imports imports,
) {
    import snakebite.frontends.rules.names: isActive;

    if (imports.empty)
        return true;
    // dmd analyses such a module at the import.
    foreach (index; imports.save) {
        const import_ = scope_.import_(index);
        const imported = elaboration
            .loadedModule(elaboration.pathOf(scope_.module_, index));
        const isWaiting = !imported.isNone
            && imported != scope_.module_
            && elaboration.scopeOf(imported).isWaiting;
        if (isWaiting && !import_.isLocal
                && isActive(elaboration, scope_, import_.condition))
            scope_.notImplementedAt(
                import_.start,
                "an import that a mixin or a `static if` gives, of a module "
                    ~ "that has one too",
            );
    }
    elaboration.forgetImports;
    return areImportsThere(elaboration, scope_, imports);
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
    auto unchecked = Unchecked!(typeof(start.declarationsTo(end)))(
        start.declarationsTo(end),
        start.attributesTo(end),
    );
    return areValid(
            elaboration,
            scope_,
            scope_.topLevelNodes(start, end),
            unchecked,
        )
        && areValidBefore(elaboration, scope_, endOfText, unchecked);
}


// The declarations of a part of a module, and the attributes of its source, that
// are not checked yet.
private struct Unchecked(Declarations) {
    import snakebite.frontends.syntax.representation: Extent;

    private Declarations _declarations;
    private typeof(Extent.init.attributesTo(Extent.init)) _attributes;
}


// As above, for `nodes`, the ones of the module or of a branch of a `static
// if`. `unchecked` starts with the first declaration that is not checked, and
// goes on up to the last mixin or `static if` of the nodes.
private bool areValid(Declarations, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    Children nodes,
    ref Unchecked!Declarations unchecked,
) {
    import snakebite.frontends.rules.analysisorder: AnalysisPlace;

    foreach (node; nodes) {
        if (!scope_.node(node).addsNames)
            continue;
        const position = scope_.positionOf(node);
        const place = scope_.source.placeInFile(position);
        elaboration.analysisPlace = AnalysisPlace(scope_.module_, place);
        if (!areValidBefore(elaboration, scope_, position, unchecked))
            return false;
        const isValid = scope_.node(node).kind == Node.Kind.staticIf
            ? isValidStaticIf(elaboration, scope_, node, unchecked)
            : isValidMixin(elaboration, scope_, node);
        if (!isValid)
            return false;
    }
    return true;
}


// Checks the declarations of the module that are before the byte `position`
// and that `unchecked` still has, and takes them out.
private bool areValidBefore(Declarations, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in uint position,
    ref Unchecked!Declarations unchecked,
) {
    import snakebite.frontends.rules.analysisorder: AnalysisPlace;
    import snakebite.frontends.rules.names: isActive;

    for (; !unchecked._declarations.empty; unchecked._declarations.popFront) {
        const declaration = scope_.declaration(unchecked._declarations.front);
        if (declaration.start >= position)
            break;
        if (!unchecked._attributes.empty && !areAttributesKnown(
                elaboration, scope_, declaration.start, unchecked))
            return false;
        const place = scope_.source.placeInFile(declaration.start);
        elaboration.analysisPlace = AnalysisPlace(scope_.module_, place);
        // D checks a local one with the template or the function.
        if (!declaration.isLocal
                && isActive(elaboration, scope_, declaration.condition)
                && !isValid(elaboration, scope_, declaration))
            return false;
    }
    return unchecked._attributes.empty
        || areAttributesKnown(elaboration, scope_, position, unchecked);
}


// As above, for the names in the attributes that are in no template.
private bool areAttributesKnown(Declarations, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in uint position,
    ref Unchecked!Declarations unchecked,
) {
    import snakebite.frontends.rules.analysisorder: AnalysisPlace;
    import snakebite.frontends.rules.attributes: isAttributeKnown;

    for (; !unchecked._attributes.empty; unchecked._attributes.popFront) {
        const attribute = scope_.attribute(unchecked._attributes.front);
        if (!isRead(elaboration, scope_, attribute))
            continue;
        const start = scope_.positionOf(attribute.node);
        if (start >= position)
            break;
        elaboration.analysisPlace = AnalysisPlace(
            scope_.module_,
            scope_.source.placeInFile(start),
        );
        if (!isAttributeKnown(elaboration, scope_, attribute.node))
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
        && areNewImportsThere(elaboration, scope_, start.get.importsTo(end))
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
    ref Unchecked!Declarations unchecked,
) {
    import snakebite.frontends.rules.compiletime: staticCondition;
    import snakebite.frontends.rules.mixins: waitingPartAt;
    import std.algorithm.iteration: filter;
    import std.typecons: nullable;

    const parts = scope_.parts!StaticIfParts(node);
    const first = scope_.conditionAt(node);
    const state = scope_.condition(first).state;
    const wasRead = state == Condition.State.taken
        || state == Condition.State.left;
    const truth = wasRead
        ? nullable(state == Condition.State.taken)
        : staticCondition(elaboration, scope_, parts.condition);
    if (truth.isNull)
        return false;
    const taken = truth.get ? first : ConditionIndex(first.value + 1);
    elaboration.decide(scope_.module_, first, truth.get);
    elaboration.endWaiting(
        scope_.module_,
        Representation.Waiting.staticIf,
    );
    const branch = truth.get ? parts.body_ : parts.else_;
    if (scope_.isAbsent(branch))
        return true;
    foreach (inner; scope_.children(branch))
        if (scope_.node(inner).addsNames)
            elaboration.startWaiting(
                scope_.module_,
                waitingPartAt(scope_, inner),
            );
    // `auto`: a range.
    auto imports = scope_.importIndices
        .filter!(index => scope_.import_(index).condition == taken);
    return areNewImportsThere(elaboration, scope_, imports)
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
            unchecked,
        );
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
    return checkFunctions(
            elaboration,
            scope_,
            scope_.topLevelNodes(Extent.init, scope_.end),
        )
        && checkAsked(elaboration, scope_);
}


// As above, for the functions that are among `nodes`, a part of the module.
private bool checkFunctions(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    Children nodes,
) {
    foreach (node; nodes) {
        const kind = scope_.node(node).kind;
        if (kind == Node.Kind.staticIf) {
            const branch = takenBranch(scope_, node);
            if (!scope_.isAbsent(branch) && !checkFunctions(
                elaboration,
                scope_,
                scope_.children(branch),
            ))
                return false;
        }
        if (kind != Node.Kind.template_)
            continue;
        const template_ = templateOf(scope_, node);
        if (scope_.template_(template_).form != Template.Form.function_)
            continue;
        // dmd reads what the body asks for before the next function: what asks
        // for an instance first counts for the limit of `Nesting`.
        if (!checkFunction(elaboration, scope_, template_)
                || !checkAsked(elaboration, scope_))
            return false;
    }
    return true;
}


// Checks `template_`, a function of the module that is no template.
private bool checkFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TemplateIndex template_,
) {
    import snakebite.frontends.rules.functions: readNow;
    import snakebite.frontends.rules.names: moduleMeaning;
    import snakebite.frontends.rules.requests: demandPlain;

    const record = scope_.template_(template_);
    if (!record.startRole.isNull)
        return checkStart(elaboration, scope_, template_);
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
    return addCrtFunction(elaboration, scope_, template_, function_.function_);
}


// Checks `template_`, a function that the start of the program calls and that
// has no name in the source.
private bool checkStart(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TemplateIndex template_,
) {
    import snakebite.frontends.rules.attributes: checkAttributes;
    import snakebite.frontends.rules.functions: readNow;
    import snakebite.frontends.rules.meanings: Symbol;
    import snakebite.frontends.rules.requests: plainFunction;

    const record = scope_.template_(template_);
    const meaning = plainFunction(
        elaboration,
        scope_,
        record.calledWith,
        Symbol(scope_.module_, template_, scope_.instance),
        template_,
    );
    if (!meaning.isValid || !readNow(elaboration, meaning.function_))
        return false;
    // Such as `@standalone`.
    checkAttributes(elaboration, scope_, record);
    elaboration.addStart(
        scope_.module_,
        record.startRole.get,
        meaning.function_,
        scope_.positionOf(record.calledWith),
        /*isInStruct*/ false,
    );
    return true;
}


// Adds `function_`, the one of `template_`, to what the C runtime calls if a
// `pragma` says so. False when it is not a function for that.
private bool addCrtFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TemplateIndex template_,
    in FunctionIndex function_,
) {
    import snakebite.frontends.syntax.representation: BasicType;
    import snakebite.start.data: StartRole;

    const record = scope_.template_(template_);
    const attributes = record.attributes;
    if (!attributes.isCrtConstructor && !attributes.isCrtDestructor)
        return true;
    const isVoid = elaboration
        .functionAt(function_).returnType.isAny(BasicType.void_);
    if (!isVoid || record.numCalledWith != 0)
        return false;
    if (record.block.isNone)
        scope_.notImplemented(
            record.calledWith,
            "a function of the C runtime with no body",
        );
    void add(in StartRole role) {
        elaboration.addStart(
            scope_.module_,
            role,
            function_,
            scope_.positionOf(record.calledWith),
            /*isInStruct*/ false,
        );
    }
    if (attributes.isCrtConstructor)
        add(StartRole.crtConstructor);
    if (attributes.isCrtDestructor)
        add(StartRole.crtDestructor);
    return true;
}


// Checks each body that something asked for. The result says whether all are
// valid.
private bool checkAsked(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import snakebite.frontends.rules.functions: isInferred, readNow;
    import snakebite.frontends.rules.requests: isInInstance;

    // dmd reads such a function in the order of the text.
    bool hasOwnTurn(in FunctionIndex index) {
        const instance = elaboration.functionAt(index).instance;
        return elaboration.isRoot(elaboration.instance(instance).module_)
            && elaboration.instance(instance).outer.isNone
            && elaboration.templateOf(instance).form == Template.Form.function_
            && !isInferred(elaboration, index);
    }

    while (true) {
        const next = elaboration.dequeue;
        if (next.isNone)
            return true;
        if (hasOwnTurn(next) || readNow(elaboration, next))
            continue;
        // dmd reads the bodies in an instance of a struct only for some
        // instances (`templateInstanceSemantic3` in `templatesem.d`).
        const instance = elaboration.functionAt(next).instance;
        if (isInInstance(elaboration, elaboration.instance(instance).outer))
            elaboration.scopeOf(instance).notImplemented(
                elaboration.templateOf(instance).calledWith,
                "a struct of a template with a function that is not valid",
            );
        return false;
    }
}


// Whether the name of an import in the module is the one of something else.
// Each module has the name `object`, and `import a.b;` gives it the name `a`.
private bool hasConflict(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import snakebite.frontends.rules.analysisorder: NameUse;
    import snakebite.frontends.rules.importedmodules: OnlyPublic;
    import snakebite.frontends.rules.names: isActive, startsImport;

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
        const isOfImport = startsImport(
            elaboration,
            scope_,
            identifier,
            OnlyPublic.no,
            NameUse(scope_.module_, declaration.start),
        );
        if (isSecond || isObject || isOfImport)
            return true;
    }
    return false;
}


// Whether `declaration` is the `a` of `import a = b;`.
private bool namesModule(in Declaration declaration)
    @safe @nogc nothrow pure
{
    return !declaration.import_.isNone && declaration.importedName.isNone;
}


// Whether an import in a template binds the name: the instances of the template
// have it, and not the module.
private bool isInTemplate(in Scope scope_, in Declaration declaration)
    @safe @nogc nothrow pure
{
    return !declaration.import_.isNone
        && scope_.import_(declaration.import_).isLocal;
}


// Whether `declaration` is valid. An error is no error of the program for dmd
// when a test found it before, for example the test
// `__traits(compiles, later)`.
private bool isValid(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Declaration declaration,
) {
    import snakebite.frontends.rules.declarations: canHaveTest, errorBefore;
    import snakebite.frontends.rules.meanings: Meaning;
    import std.algorithm.searching: any;

    const before = elaboration.meaningOfName(scope_.module_, declaration.name);
    if (isValidNow(elaboration, scope_, declaration))
        return true;
    // A test can hide the error of another declaration that this one uses.
    bool isOtherWrong(in DeclarationIndex index) {
        const name = scope_.declaration(index).name;
        return name != declaration.name && elaboration
            .meaningOfName(scope_.module_, name) == Meaning.invalid;
    }
    const isHidden = before != Meaning.unset
        || (canHaveTest(elaboration, scope_)
            && scope_.declarationIndices.any!isOtherWrong);
    if (isHidden)
        scope_.notImplementedAt(declaration.start, errorBefore);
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
    import snakebite.frontends.rules.names:
        checkMissingName, moduleMeaningAt, NameRead;
    import snakebite.frontends.rules.variables: isValidVariable;
    import std.conv: text;

    // Nothing reads the name of an import until a use of it.
    if (isInTemplate(scope_, declaration) || namesModule(declaration))
        return true;
    const kind = declaration.import_.isNone
        ? scope_.node(declaration.node).kind
        : Node.Kind.importedName;
    const isAlias = kind == Node.Kind.alias_ || kind == Node.Kind.importedName;
    const read = isAlias ? NameRead.checkAlias : NameRead.resolve;
    const meaning = moduleMeaningAt(
        elaboration,
        scope_,
        declaration.name,
        declaration.start,
        read,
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
                label, foreach_, return_, throw_, comma, assign, conditional,
                andAnd,
                orOr, binary, unary, not, prefixStep, postfixStep, cast_, call,
                addressOf, dereference, moduleScope, dot, instance, index,
                slice, arrayLiteral, qualified, pointer, functionType,
                parameterType, typeof_, vector, is_, traits, enumMember, bases,
                super_, new_, typeid_, successor, field, templateParameter,
                aliasAssign, staticIf, staticForeach, staticAssert, assert_,
                attribute, fullImport, message, lateName, mixedPart, expansion,
                fileName, lineNumber, scopeGuard, tryFinally:
            internalFailure(text(kind, " is not a declaration of a module"));
    }
}


// Whether the types of the function that the node `node` declares, which can be
// a template, are valid. D reads them when it comes to the function, and the
// body of a function after all of the declarations. A template has no types
// before a use of it.
private bool isValidFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.meanings: Symbol;
    import snakebite.frontends.rules.requests: plainFunction;

    const template_ = templateOf(scope_, node);
    if (scope_.template_(template_).form != Template.Form.function_)
        return true;
    const set = Symbol(scope_.module_, template_, scope_.instance);
    return plainFunction(elaboration, scope_, node, set, template_).isValid;
}


// Whether `parameter` can be the one of `main`: a `string[]`.
package(snakebite.frontends) bool isMainParameter(Lookup, Parameter)(
    ref Elaboration!Lookup elaboration,
    in Parameter parameter,
) {
    import snakebite.frontends.rules.typetable: TypeTable;
    import snakebite.frontends.syntax.representation: BasicType;

    alias Kind = TypeTable.Kind;

    if (parameter.isRef || elaboration.kindOf(parameter.type)
            != Kind.dynamicArray)
        return false;
    const item = elaboration.nextOf(parameter.type);
    return elaboration.kindOf(item) == Kind.dynamicArray
        && elaboration.nextOf(item).isAny(BasicType.char_);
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
    const set = elaboration.symbolOf(symbol);
    const user = elaboration.scopeOf(set.module_);
    const template_ = user.template_(set.template_);
    if (!template_.nextOverload.isNone)
        user.notImplementedAt(
            user.positionOf(template_.parameters),
            "two declarations with the name `main`",
        );
    // `int main()() {}` is a template and no entry point.
    if (template_.form != Template.Form.function_)
        return FunctionIndex.init;
    const meaning = plainFunction(
        elaboration,
        user,
        template_.calledWith,
        set,
        set.template_,
    );
    return meaning.isFunction ? meaning.function_ : FunctionIndex.init;
}
