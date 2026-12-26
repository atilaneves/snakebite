module snakebite.frontends.rules.checks;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    DeclarationIndex, IdentifierNumber, ModuleIndex, NodeIndex,
    TemplateIndex;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation: Declaration, Node;


// Whether there is a module for each import of a module of the program. This
// comes before the other checks of all modules, because the check of one can go
// through the imports of another one.
private Validity checkImports(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex module_,
) {
    const scope_ = elaboration.scopeOf(module_);
    foreach (index; scope_.importIndices) {
        const import_ = scope_.import_(index);
        // `checkDeclarations` checks one in a `static if`, whose condition is
        // to be read in order.
        const counts = !import_.isLocal && import_.condition.isNone;
        if (counts && !elaboration.hasImported(module_, index))
            return Validity.invalid;
    }
    return Validity.valid;
}


// Checks the modules of the program. As dmd does, it goes over the declarations
// of a module after those of the modules that it imports, and over all function
// bodies at the end.
package(snakebite.frontends) Validity checkModules(Lookup, Roots)(
    ref Elaboration!Lookup elaboration,
    Roots roots,
) {
    import snakebite.frontends.rules.analysisorder: AnalysisPlace;

    foreach (root; roots)
        if (checkImports(elaboration, root) == Validity.invalid)
            return Validity.invalid;
    // `auto`: the check of each module changes it.
    auto isChecked = new bool[roots.length];
    foreach (root; roots)
        if (checkWithImports(elaboration, root, isChecked) == Validity.invalid)
            return Validity.invalid;
    elaboration.analysisPlace = AnalysisPlace.init;
    foreach (root; roots)
        if (checkModule(elaboration, root) == Validity.invalid)
            return Validity.invalid;
    return Validity.valid;
}


private Validity checkWithImports(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex module_,
    bool[] isChecked,
) {
    if (isChecked[module_.value])
        return Validity.valid;
    isChecked[module_.value] = true;
    const scope_ = elaboration.scopeOf(module_);
    foreach (index; scope_.importIndices) {
        const imported =
            elaboration.loadedModule(elaboration.pathOf(module_, index));
        if (imported.isNone || !elaboration.isRoot(imported))
            continue;
        const validity = checkWithImports(elaboration, imported, isChecked);
        if (validity == Validity.invalid)
            return validity;
    }
    return checkDeclarations(elaboration, module_);
}


// Checks the declarations of a module and the conditions of its `static if`, in
// the order of the text.
private Validity checkDeclarations(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex module_,
) {
    import snakebite.frontends.rules.analysisorder: AnalysisPlace;
    import snakebite.frontends.rules.names: isActive;

    const scope_ = elaboration.scopeOf(module_);
    // The body of a template can have templates, which are added at the end.
    for (uint i = 0; i != scope_.numTemplates; ++i)
        if (elaboration.readBody(module_, TemplateIndex(i)) == Validity.invalid)
            return Validity.invalid;
    foreach (index; scope_.nodeIndices) {
        const node = scope_.node(index);
        if (node.kind == Node.Kind.missing && !node.isSyntaxKnown)
            elaboration.stopAt(scope_, index);
    }

    // `auto`: it loses each condition that is checked.
    auto conditions = scope_.conditionIndices;
    // D evaluates each condition, also one with nothing in its branches.
    void checkConditions(in uint end) {
        for (; !conditions.empty; conditions.popFront) {
            const start = scope_.condition(conditions.front).start;
            if (start >= end)
                return;
            elaboration.analysisPlace = AnalysisPlace(module_, start);
            isActive(elaboration, scope_, conditions.front);
        }
    }
    foreach (index; scope_.declarationIndices) {
        const start = scope_.declaration(index).start;
        checkConditions(start);
        elaboration.analysisPlace = AnalysisPlace(module_, start);
        const declaration = scope_.declaration(index);
        // D checks a local one with the template or the function.
        const counts = !declaration.isLocal
            && isActive(elaboration, scope_, declaration.condition);
        if (counts && !isValid(elaboration, scope_, declaration))
            return Validity.invalid;
    }
    checkConditions(/*end*/ uint.max);
    foreach (index; scope_.importIndices) {
        const import_ = scope_.import_(index);
        const counts = !import_.isLocal && !import_.condition.isNone
            && isActive(elaboration, scope_, import_.condition);
        if (counts && !elaboration.hasImported(module_, index))
            return Validity.invalid;
    }
    return Validity.valid;
}


// Checks what dmd analyses after the declarations of all modules: the rest of a
// module of the program, with its function bodies.
private Validity checkModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex module_,
) {
    import snakebite.frontends.rules.compiletime: staticCondition;
    import snakebite.frontends.rules.names: isActive;

    const scope_ = elaboration.scopeOf(module_);
    if (hasConflict(elaboration, scope_))
        return Validity.invalid;
    foreach (assert_; scope_.staticAsserts) {
        if (!isActive(elaboration, scope_, assert_.condition))
            continue;
        const condition = scope_.firstChild(assert_.node);
        const truth = staticCondition(elaboration, scope_, condition);
        if (truth.isNull || !truth.get)
            return Validity.invalid;
    }
    foreach (attribute; scope_.sourceAttributes)
        if (isActive(elaboration, scope_, attribute.condition)
                && !isAttribute(elaboration, scope_, attribute.node))
            return Validity.invalid;
    return checkFunctions(elaboration, scope_)
        ? Validity.valid
        : Validity.invalid;
}


// Whether the expression at `node` can be an attribute: D wants its value at
// compile time when it has one.
private bool isAttribute(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.checking: stopAtRuntime;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.variables: ofVariable;

    const meaning = meaningOf(elaboration, scope_, node);
    if (meaning.isRuntime)
        stopAtRuntime(scope_, node);
    return meaning.isVariable
        ? ofVariable(elaboration, scope_, meaning.variable, node).isValid
        : meaning.isValid;
}


// Checks the body of each function of the module that is no template, and then
// each body that something asked for. The result says whether all are valid.
private bool checkFunctions(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import snakebite.frontends.rules.functions: readNow;
    import snakebite.frontends.rules.names: isActive, moduleMeaning;
    import snakebite.frontends.rules.requests: demandPlain;
    import snakebite.frontends.syntax.representation: Template;

    foreach (i; 0 .. scope_.numTemplates) {
        const template_ = TemplateIndex(i);
        const record = scope_.template_(template_);
        const counts = record.form == Template.Form.function_
            && record.outer.isNone && !record.isDiscarded
            && isActive(elaboration, scope_, record.condition);
        if (!counts)
            continue;
        if (!record.startRole.isNull) {
            if (!demandStart(elaboration, scope_, template_))
                return false;
            continue;
        }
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
        if (!demandPlain(elaboration, scope_, symbol, template_)
                || !addCrtFunction(elaboration, scope_, symbol, template_))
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


// Adds `template_`, a function that `symbol` can mean and whose body is asked
// for, to what the C runtime calls if a `pragma` says so. False when it is not
// a function for that.
private bool addCrtFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in imported!"snakebite.frontends.rules.meanings".Meaning symbol,
    in TemplateIndex template_,
) {
    import snakebite.frontends.rules.requests: plainFunction;
    import snakebite.frontends.syntax.representation: BasicType;
    import snakebite.start.data: StartRole;

    const record = scope_.template_(template_);
    const attributes = record.attributes;
    if (!attributes.isCrtConstructor && !attributes.isCrtDestructor)
        return true;
    const set = elaboration.symbolOf(symbol);
    const node = record.calledWith;
    const function_ =
        plainFunction(elaboration, scope_, node, set, template_).function_;
    const isVoid = elaboration
        .functionAt(function_).returnType.isAny(BasicType.void_);
    if (!isVoid || record.numCalledWith != 0)
        return false;
    if (record.block.isNone)
        scope_.notImplemented(
            node,
            "a function of the C runtime with no body",
        );
    const position = scope_.positionOf(node);
    void add(in StartRole role) {
        elaboration.addStart(
            scope_.module_,
            role,
            function_,
            position,
            /*isInStruct*/ false,
        );
    }
    if (attributes.isCrtConstructor)
        add(StartRole.crtConstructor);
    if (attributes.isCrtDestructor)
        add(StartRole.crtDestructor);
    return true;
}


// Asks for the body of `template_`, a function that the start of the program
// calls and that has no name in the source. False when it is not valid.
private bool demandStart(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TemplateIndex template_,
) {
    import snakebite.frontends.rules.functions: demandBody;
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
    if (!meaning.isValid || !demandBody(elaboration, meaning.function_))
        return false;
    elaboration.addStart(
        scope_.module_,
        record.startRole.get,
        meaning.function_,
        scope_.positionOf(record.calledWith),
        /*isInStruct*/ false,
    );
    return true;
}


// Whether the name of an import in the module is the one of something else.
// Each module has the name `object`, and `import a.b;` gives it the name `a`.
private bool hasConflict(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import snakebite.frontends.rules.importedmodules: OnlyPublic;
    import snakebite.frontends.rules.names: isActive, startsImport;

    foreach (index; scope_.declarationIndices) {
        const declaration = scope_.declaration(index);
        if (isInTemplate(scope_, declaration)
                || !isActive(elaboration, scope_, declaration.condition))
            continue;
        const isRenaming = namesModule(declaration);
        // Not `auto`, which is `const` here: it goes to each declaration.
        DeclarationIndex next = declaration.next;
        while (!next.isNone) {
            const condition = scope_.declaration(next).condition;
            if (isActive(elaboration, scope_, condition))
                break;
            next = scope_.declaration(next).next;
        }
        const isSecond = !next.isNone
            && (isRenaming || namesModule(scope_.declaration(next)));
        const identifier = scope_.identifierOf(declaration.name);
        const isObject = !isRenaming
            && identifier == Identifiers.WellKnown.object_;
        const isOfImport =
            startsImport(elaboration, scope_, identifier, OnlyPublic.no);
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
    import snakebite.frontends.rules.declarations: hasTest;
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
        || (scope_.hasTest && scope_.declarationIndices.any!isOtherWrong);
    if (isHidden)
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
            return hasValidParameters(elaboration, scope_, declaration.node)
                && hasValidSignature(elaboration, scope_, meaning, declaration);
        case enumType:
            return hasValidMembers(elaboration, meaning.type);
        case aggregate:
            return isValidAggregate(elaboration, meaning.type);
        case staticVariable:
            return isValidVariable(elaboration, meaning.variable);
        case alias_, enumConstant, importedName, localImport:
            return true;
        case basicType, name, parameter, integer, boolean, absent, break_,
                continue_, breakTo, continueTo, goto_, gotoDefault, slot,
                plainName, null_, floating_, string_, dollar, obsoleteType,
                typeKeyword, templateRecord, functionLiteral, foreachForm,
                variableRecord, namedArgument, with_, missing, variable,
                uninitialized, compound, expression, if_, while_, do_, for_,
                switch_, finalSwitch, case_, caseRange, default_, gotoCase,
                label, foreach_, foreachReverse, return_, comma, assign,
                conditional, andAnd, orOr, binary, unary, not, prefixStep,
                postfixStep, cast_, call, addressOf, dereference, moduleScope,
                dot, instance, index, slice, arrayLiteral, qualified, pointer,
                functionType, parameterType, typeof_, vector, is_, traits,
                typeid_, fileName, lineNumber, new_, enumMember, successor,
                field, templateParameter, aliasAssign, staticIf, staticForeach,
                staticAssert, assert_:
            internalFailure(text(kind, " is not a declaration of a module"));
    }
}


// Whether the types of the function that `declaration` declares are valid. dmd
// reads them at the declaration, and the body of a function after all of the
// declarations. A template has no types before a use of it.
private bool hasValidSignature(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in imported!"snakebite.frontends.rules.meanings".Meaning symbol,
    in Declaration declaration,
) {
    import snakebite.frontends.rules.declarations: templateOf;
    import snakebite.frontends.rules.requests: plainFunction;
    import snakebite.frontends.syntax.representation: Template;

    const template_ = templateOf(scope_, declaration.node);
    const record = scope_.template_(template_);
    if (record.form != Template.Form.function_ || !symbol.isSymbol)
        return true;
    const node = record.calledWith;
    const set = elaboration.symbolOf(symbol);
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
    import snakebite.frontends.rules.meanings: FunctionIndex;
    import snakebite.frontends.rules.names: moduleMeaningAt;
    import snakebite.frontends.rules.requests: plainFunction;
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
