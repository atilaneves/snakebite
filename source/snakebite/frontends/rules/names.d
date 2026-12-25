module snakebite.frontends.rules.names;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, IdentifierNumber, ModuleIndex, NameIndex, NodeIndex,
    TemplateIndex;
import snakebite.frontends.syntax.representation:
    Declaration, Node, SlotUse, Visibility;


private enum orderOfAnalysis =
    "a compile-time test that depends on the order of analysis";


// What the slot that the node `node` uses means.
package Meaning slotMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const use = scope_.node(node).slotUse;
    const meaning = elaboration.meaningOfUse(scope_, use);
    if (meaning.isValid)
        return meaning;
    if (meaning == Meaning.inProgress)
        scope_.notImplemented(node, orderOfAnalysis);
    return meaning == Meaning.unset
        ? laterMeaning(elaboration, scope_, use, node)
        : meaning;
}


// What a name means that no declaration before the use at `node` gave a
// meaning: the declaration is after it, or this instance does not have it.
private Meaning laterMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in SlotUse use,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.declarations: demandMember;

    const owner = elaboration.ownerOf(scope_, use);
    const member =
        demandMember(elaboration, elaboration.scopeOf(owner), use.slot);
    if (member != Meaning.unset)
        return member;

    const name = scope_.node(node).name;
    const identifier = scope_.identifierOf(name);
    // `auto`: it goes out.
    auto outer = elaboration.instance(owner).outer;
    while (!outer.isNone) {
        const instance = elaboration.instance(outer);
        const around = elaboration.scopeOf(outer);
        const slot = around.slotOf(instance.template_, identifier);
        if (!slot.isNone) {
            const known = elaboration.meaningIn(around, slot);
            const meaning = known == Meaning.unset
                ? demandMember(elaboration, around, slot)
                : known;
            if (meaning != Meaning.unset)
                return meaning;
        }
        outer = instance.outer;
    }
    return moduleMeaning(elaboration, scope_, name, node);
}


// What `name`, which `node` uses, means at the level of the module of
// `scope_`.
package Meaning moduleMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
    in NodeIndex node,
) {
    const known = elaboration.meaningOfName(scope_.module_, name);
    return known.isValid
        ? known
        : moduleMeaningAt(
            elaboration,
            scope_,
            name,
            scope_.positionOf(node),
        );
}


// As `moduleMeaning`, for a use at the byte `position` of the text. The answer
// is kept: it is the same for each use.
package Meaning moduleMeaningAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
    in uint position,
) {
    const known = elaboration.meaningOfName(scope_.module_, name);
    if (known == Meaning.inProgress)
        scope_.notImplementedAt(position, orderOfAnalysis);
    if (known != Meaning.unset)
        return known;
    elaboration.bindName(scope_.module_, name, Meaning.inProgress);
    const meaning = found(elaboration, scope_, name, position);
    elaboration.bindName(scope_.module_, name, meaning);
    return meaning;
}


// Searches the module, then what it imports, and then the module `object`.
private Meaning found(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
    in uint position,
) {
    const module_ = elaboration.scopeOf(scope_.module_);
    const own = declaredMeaning(elaboration, module_, name);
    if (own != Meaning.unset)
        return own;
    if (scope_.hasHiddenNames)
        scope_.notImplementedAt(position, hiddenName);

    const identifier = scope_.identifierOf(name);
    if (elaboration.startsModuleName(identifier))
        scope_.notImplementedAt(position, "the name of a module or a package");
    const imported =
        importedMeaning(elaboration, module_, identifier, OnlyPublic.no);
    if (imported != Meaning.unset)
        return imported;
    const object = elaboration.objectModule;
    const meaning = object == scope_.module_
        ? Meaning.unset
        : publicMeaning(elaboration, scope_.module_, object, identifier);
    if (meaning != Meaning.unset)
        return meaning;
    if (elaboration.isReserved(identifier))
        scope_.notImplementedAt(
            position,
            "a name that the compiler can declare",
        );
    return Meaning.invalid;
}


private enum hiddenName =
    "a name of a module that has a mixin of declarations";


// The meaning of the declarations of `name` in the module, or `Meaning.unset`
// when it does not have one.
private Meaning declaredMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope module_,
    in NameIndex name,
) {
    import snakebite.frontends.rules.declarations: moduleDeclaration;

    // `auto`: a declaration gives it a value.
    auto result = Meaning.unset;
    // The first declaration, and the last template.
    bool isFirstTemplate;
    bool isFirstImported;
    TemplateIndex lastTemplate;
    // `auto`: it goes to each declaration.
    auto index = module_.declarationOf(name);
    for (; !index.isNone; index = module_.declaration(index).next) {
        const declaration = module_.declaration(index);
        if (!isActive(elaboration, module_, declaration.condition))
            continue;
        const meaning = declaration.import_.isNone
            ? moduleDeclaration(elaboration, module_, index)
            : boundMeaning(elaboration, module_, declaration);
        // The parse of the declaration gave it a node.
        const isTemplate = declaration.import_.isNone
            && declaresTemplate(module_, module_.declaration(index));
        if (result == Meaning.unset) {
            result = meaning;
            isFirstTemplate = isTemplate;
            isFirstImported = !declaration.import_.isNone;
            if (isTemplate)
                lastTemplate = elaboration.symbolOf(meaning).template_;
            continue;
        }
        // Two imports can give the same thing to a name.
        if (isFirstImported && !declaration.import_.isNone
                && result == meaning)
            continue;
        if (!result.isValid || !meaning.isValid)
            return Meaning.invalid;
        if (!isFirstTemplate || !isTemplate)
            module_.notImplementedAt(
                declaration.start,
                "two declarations of one name",
            );
        const next = elaboration.symbolOf(meaning).template_;
        elaboration.chainOverload(module_.module_, lastTemplate, next);
        lastTemplate = next;
    }
    return result;
}


private bool declaresTemplate(in Scope module_, in Declaration declaration)
    @safe @nogc nothrow pure
{
    return module_.node(declaration.node).kind == Node.Kind.template_;
}


// Whether the module has what is in `condition`, which can be none.
private bool isActive(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope module_,
    in ConditionIndex condition,
) {
    import snakebite.frontends.rules.compiletime: truthOf;

    if (condition.isNone)
        return true;
    if (!isActive(elaboration, module_, module_.condition(condition).outer))
        return false;
    elaboration.demandCondition(module_.module_, condition);
    const item = module_.condition(condition);
    const truth = truthOf(elaboration, module_, item.node);
    if (truth.isNull)
        module_.notImplementedAt(
            item.start,
            "the condition of this `static if`",
        );
    return truth.get != item.isElse;
}


// The meaning of a name that a selective import binds.
package Meaning boundMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Declaration binding,
) {
    const from =
        elaboration.importedModule(scope_.module_, binding.import_);
    const identifier = scope_.identifierOf(binding.importedName);
    const meaning =
        publicMeaning(elaboration, scope_.module_, from, identifier);
    return meaning == Meaning.unset ? Meaning.invalid : meaning;
}


private enum OnlyPublic : bool {
    no,
    yes,
}


// The meaning of the name that the open imports of the module give, or
// `Meaning.unset`.
private Meaning importedMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope module_,
    in IdentifierNumber identifier,
    in OnlyPublic onlyPublic,
) {
    // `auto`: an import gives it a value.
    auto result = Meaning.unset;
    foreach (index; module_.importIndices) {
        const import_ = module_.import_(index);
        if (!import_.isOpen || import_.isLocal || (onlyPublic && !import_.isPublic)
                || !isActive(elaboration, module_, import_.condition))
            continue;
        const from = elaboration.importedModule(module_.module_, index);
        const meaning =
            publicMeaning(elaboration, module_.module_, from, identifier);
        if (meaning == Meaning.unset || meaning == result)
            continue;
        if (result != Meaning.unset)
            module_.notImplementedAt(
                import_.start,
                "one name in two imported modules",
            );
        result = meaning;
    }
    return result;
}


// What `identifier` means in the module `from` for the module `user`, which
// imports it. `Meaning.unset` when `user` does not see such a name.
private Meaning publicMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex user,
    in ModuleIndex from,
    in IdentifierNumber identifier,
) {
    const module_ = elaboration.scopeOf(from);
    bool isHidden;
    // `auto`: it goes to each declaration.
    auto index = module_.declarationOf(identifier);
    for (; !index.isNone; index = module_.declaration(index).next) {
        const declaration = module_.declaration(index);
        if (!isActive(elaboration, module_, declaration.condition))
            continue;
        if (isVisible(elaboration, user, module_, declaration))
            return moduleMeaningAt(
                elaboration,
                module_,
                declaration.name,
                declaration.start,
            );
        isHidden = true;
    }
    if (isHidden)
        return Meaning.unset;
    if (module_.hasHiddenNames)
        module_.notImplementedAt(/*position*/ 0, hiddenName);
    // Two modules can import each other.
    if (elaboration.setSearched(from, /*isSearched*/ true))
        return Meaning.unset;
    scope(exit) elaboration.setSearched(from, /*isSearched*/ false);
    return importedMeaning(elaboration, module_, identifier, OnlyPublic.yes);
}


private bool isVisible(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in ModuleIndex user,
    in Scope from,
    in Declaration declaration,
) {
    final switch (declaration.visibility) with (Visibility) {
        case public_:
            return true;
        case private_:
            return false;
        case package_:
            return elaboration.areInOnePackage(user, from.module_);
        case namedPackage:
            from.notImplementedAt(
                declaration.start,
                "a declaration that is visible in a named package",
            );
    }
}
