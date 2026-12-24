module snakebite.frontends.rules.lookup;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Names, Scope;
import snakebite.frontends.rules.instances: Instances;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.syntax.representation:
    Declaration, Node, Representation, SlotUse, Template, Visibility;


// What the slot that the node `node` uses means.
package Meaning slotMeaning(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    const use = SlotUse(scope_.node(node));
    const meaning = elaboration.instances.slots[
        elaboration.slotAt(scope_, use)];
    if (meaning.isValid)
        return meaning;
    if (meaning == Meaning.inProgress)
        scope_.syntax.notImplemented(node,
            "a compile-time test that depends on the order of analysis");
    return meaning == Meaning.unset
        ? laterMeaning(elaboration, scope_, use, node) : meaning;
}


// What a name means that no declaration before the use at `node` gave a
// meaning: the declaration is after it, or this instance does not have it.
private Meaning laterMeaning(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in SlotUse use,
    in uint node,
) {
    import snakebite.frontends.rules.declarations: demandMember;

    const owner = elaboration.scopeOf(
        elaboration.instanceAt(scope_, use.depth));
    const member = demandMember(elaboration, owner, use.slot);
    if (member != Meaning.unset)
        return member;

    const name = scope_.node(node).operand;
    const identifier = scope_.syntax.names[name];
    uint outer = elaboration.instances.items[owner.instance].outer;
    while (outer != Instances.none) {
        // `auto`: the lookup can go on in it.
        auto around = elaboration.scopeOf(outer);
        const template_ = elaboration.instances.items[outer].template_;
        const slot = around.syntax.slotOf(template_, identifier);
        if (slot != Template.none) {
            const known = elaboration.meaningIn(around, slot);
            if (known != Meaning.unset)
                return known;
            const demanded = demandMember(elaboration, around, slot);
            if (demanded != Meaning.unset)
                return demanded;
        }
        outer = elaboration.instances.items[outer].outer;
    }
    return moduleMeaning(elaboration, scope_, name, node);
}


// What the name with the index `name` means at the level of the module of
// `scope_`. The answer is kept: it is the same for each use.
package Meaning moduleMeaning(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint name,
    in uint node,
) {
    auto known = &namesOf(elaboration, scope_.module_).meanings;
    while (known.length <= name)
        known.put(Meaning.unset);
    if ((*known)[name] == Meaning.unset) {
        (*known)[name] = Meaning.inProgress;
        const meaning = lookup(elaboration, scope_, name, node);
        (*known)[name] = meaning;
        return meaning;
    }
    if ((*known)[name] == Meaning.inProgress)
        scope_.syntax.notImplemented(node,
            "a compile-time test that depends on the order of analysis");
    return (*known)[name];
}


private Names* namesOf(Host)(
    ref Elaboration!Host elaboration, in uint module_,
) {
    while (elaboration.names.length <= module_)
        elaboration.names.put(new Names);
    return elaboration.names[module_];
}


private Meaning lookup(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint name,
    in uint node,
) {
    const first = scope_.syntax.members.find(name);
    // `auto`: it is a scope of its own, that of the module.
    auto module_ = Scope(elaboration.host.syntaxOf(scope_.module_),
        scope_.module_);
    const own = declaredMeaning(elaboration, module_, first);
    if (own != Meaning.unset)
        return own;
    if (scope_.syntax.hasHiddenNames)
        scope_.syntax.notImplemented(node,
            "a name of a module that has a mixin of declarations");

    const identifier = scope_.syntax.names[name];
    const imported = importedMeaning(
        elaboration, module_, identifier, OnlyPublic.no);
    if (imported != Meaning.unset)
        return imported;
    const object = elaboration.host.objectModule;
    const meaning = object == scope_.module_
        ? Meaning.unset
        : publicMeaning(elaboration, scope_.module_, object, identifier);
    return meaning == Meaning.unset ? Meaning.invalid : meaning;
}


// The meaning of the declarations from `first` on, which have one name, or
// `Meaning.unset` when the module does not have them.
private Meaning declaredMeaning(Host)(
    ref Elaboration!Host elaboration, Scope module_, in uint first,
) {
    import snakebite.frontends.rules.declarations: moduleDeclaration;

    Meaning result = Meaning.unset;
    uint lastTemplate = Template.none;
    for (uint index = first; index != Declaration.none;
            index = module_.syntax.declarations[index].next) {
        const declaration = module_.syntax.declarations[index];
        if (!isActive(elaboration, module_, declaration.condition))
            continue;
        const meaning = declaration.import_ == Declaration.none
            ? moduleDeclaration(elaboration, module_, index)
            : boundMeaning(elaboration, module_, declaration);
        if (result == Meaning.unset || result == meaning) {
            result = meaning;
            if (meaning.isSymbol)
                lastTemplate =
                    elaboration.meanings.symbolOf(meaning).template_;
            continue;
        }
        if (!result.isValid || !meaning.isValid)
            return Meaning.invalid;
        if (!result.isSymbol || !meaning.isSymbol
                || declaration.import_ != Declaration.none
                || elaboration.meanings.symbolOf(result).module_
                    != module_.module_)
            module_.syntax.source.notImplemented(
                declaration.start, "two declarations of one name");
        const template_ = elaboration.meanings.symbolOf(meaning).template_;
        elaboration.host.syntaxOf(module_.module_)
            .templates[lastTemplate].nextOverload = template_;
        lastTemplate = template_;
    }
    return result;
}


// Whether the module has what is in the condition with the index `condition`.
package bool isActive(Host)(
    ref Elaboration!Host elaboration, Scope module_, in uint condition,
) {
    import snakebite.frontends.rules.compiletime: truthOf;

    if (condition == Declaration.none)
        return true;
    if (!isActive(
            elaboration, module_, module_.syntax.conditions[condition].outer))
        return false;
    elaboration.host.demandCondition(module_.module_, condition);
    const item = module_.syntax.conditions[condition];
    const truth = truthOf(elaboration, module_, item.node);
    if (truth.isNull)
        module_.syntax.source.notImplemented(
            item.start, "the condition of this `static if`");
    return truth.get != item.isElse;
}


// The meaning of a name that a selective import binds.
package Meaning boundMeaning(Host)(
    ref Elaboration!Host elaboration, Scope module_, in Declaration binding,
) {
    const from = elaboration.host.importedModule(
        module_.module_, binding.import_);
    const meaning = publicMeaning(elaboration, module_.module_, from,
        module_.syntax.names[binding.importedName]);
    return meaning == Meaning.unset ? Meaning.invalid : meaning;
}


private enum OnlyPublic : bool { no, yes }


// The meaning of the name that the open imports of the module give, or
// `Meaning.unset`.
private Meaning importedMeaning(Host)(
    ref Elaboration!Host elaboration, Scope module_, in uint identifier,
    in OnlyPublic onlyPublic,
) {
    auto result = Meaning.unset;
    foreach (index; 0 .. module_.syntax.imports.length) {
        const item = module_.syntax.imports[index];
        if (!item.isOpen || (onlyPublic && !item.isPublic)
                || !isActive(elaboration, module_, item.condition))
            continue;
        const from = elaboration.host.importedModule(module_.module_, index);
        const meaning = publicMeaning(
            elaboration, module_.module_, from, identifier);
        if (meaning == Meaning.unset || meaning == result)
            continue;
        if (result != Meaning.unset)
            module_.syntax.source.notImplemented(
                item.start, "one name in two imported modules");
        result = meaning;
    }
    return result;
}


// What `identifier` means in the module `from` for the module `user`, which
// imports it. `Meaning.unset` when `user` does not see such a name.
private Meaning publicMeaning(Host)(
    ref Elaboration!Host elaboration, in uint user, in uint from,
    in uint identifier,
) {
    // `auto`: a lookup can add names to the module.
    auto module_ = Scope(elaboration.host.syntaxOf(from), from);
    auto syntax = module_.syntax;
    bool isHidden;
    for (uint index = syntax.declarationOf(identifier);
            index != Declaration.none;
            index = syntax.declarations[index].next) {
        const declaration = syntax.declarations[index];
        if (!isActive(elaboration, module_, declaration.condition))
            continue;
        if (isVisible(elaboration, user, module_, declaration))
            return moduleMeaning(elaboration, module_, declaration.name,
                /*node*/ 0);
        isHidden = true;
    }
    if (isHidden)
        return Meaning.unset;
    if (syntax.hasHiddenNames)
        syntax.source.notImplemented(
            0, "a name of a module that has a mixin of declarations");
    // Two modules can import each other.
    if (namesOf(elaboration, from).isSearched)
        return Meaning.unset;
    namesOf(elaboration, from).isSearched = true;
    scope(exit) namesOf(elaboration, from).isSearched = false;
    return importedMeaning(elaboration, module_, identifier, OnlyPublic.yes);
}


private bool isVisible(Host)(
    ref Elaboration!Host elaboration, in uint user, in Scope from,
    in Declaration declaration,
) {
    final switch (declaration.visibility) with (Visibility) {
        case public_:
            return true;
        case private_:
            return false;
        case package_:
            return elaboration.host.areInOnePackage(user, from.module_);
        case namedPackage:
            from.syntax.source.notImplemented(declaration.start,
                "a declaration that is visible in a named package");
    }
}
