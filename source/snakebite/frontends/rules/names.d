module snakebite.frontends.rules.names;


private:


import snakebite.frontends.rules.elaboration:
    Elaboration, orderOfAnalysis, Scope;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning;
import snakebite.frontends.rules.modulepaths: ModulePath;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, IdentifierNumber, ModuleIndex, NameIndex, NodeIndex,
    TemplateIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Declaration, Node, SlotUse, Visibility;
import snakebite.language.call.druntimehook: ObjectMember;


// What the slot that the node `node` uses means.
package Meaning slotMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const use = scope_.node(node).slotUse;
    const meaning = elaboration.meaningOfUse(scope_, use);
    // The function around a struct is not there when a function of the struct
    // runs.
    if (meaning.isLocal && use.depth != 0
            && isInStruct(elaboration, scope_, use.depth))
        scope_.notImplemented(node, "a variable of a function in a struct");
    if (meaning.isValid)
        return meaning;
    if (meaning == Meaning.inProgress)
        scope_.notImplemented(node, orderOfAnalysis);
    return meaning == Meaning.unset
        ? laterMeaning(elaboration, scope_, use, node)
        : meaning;
}


// Whether one of the innermost `depth` instances around a use in `scope_` is
// the scope of the members of a struct.
private bool isInStruct(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in uint depth,
) {
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex instance = scope_.instance;
    foreach (_; 0 .. depth) {
        if (elaboration.templateOf(instance).hasMembers)
            return true;
        instance = elaboration.instance(instance).outer;
    }
    return false;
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
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex around = owner;
    while (!around.isNone) {
        const meaning = meaningAround(elaboration, around, identifier);
        if (meaning != Meaning.unset)
            return meaning;
        around = elaboration.instance(around).outer;
    }
    return outerMeaning(elaboration, scope_, name, node);
}


// What the last declaration of `identifier` that the instance has means, or
// `Meaning.unset` when it has none. An `is()` can declare the name of a
// parameter again: an instance for which it does not match has the parameter.
private Meaning meaningAround(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex index,
    in IdentifierNumber identifier,
) {
    import snakebite.frontends.rules.declarations: demandMember;
    import std.algorithm.iteration: filter;
    import std.range: retro;

    const scope_ = elaboration.scopeOf(index);
    const names = scope_.namesOf(elaboration.instance(index).template_);
    foreach (name; names.retro.filter!(a => a.isVisibleAs(identifier))) {
        const known = elaboration.meaningIn(scope_, name.slot);
        const meaning = known == Meaning.unset
            ? demandMember(elaboration, scope_, name.slot)
            : known;
        if (meaning != Meaning.unset)
            return meaning;
    }
    return Meaning.unset;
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
        : moduleMeaningAt(elaboration, scope_, name, scope_.positionOf(node));
}


// As `moduleMeaning`, for a name with no dot before it. In a function, the
// imports of the blocks around the name come after the declarations of the
// module and before the imports of the module.
package Meaning outerMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
    in NodeIndex node,
) {
    if (scope_.localImports.length != 0
            && scope_.declarationOf(name).isNone) {
        const meaning = localMeaning(elaboration, scope_, name, node);
        if (meaning != Meaning.unset)
            return meaning;
    }
    return moduleMeaning(elaboration, scope_, name, node);
}


// What the imports of the functions around `node` say of `name`, or
// `Meaning.unset`.
private Meaning localMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
    in NodeIndex node,
) {
    const identifier = scope_.identifierOf(name);
    const position = scope_.positionOf(node);
    // `auto`: an import gives it a value.
    auto result = Meaning.unset;
    foreach (local; scope_.localImports) {
        if (!local.isVisibleAt(position))
            continue;
        if (scope_.pathOf(local.import_)[0] == identifier)
            scope_.notImplemented(
                node,
                "the name of a module that a function imports",
            );
        const from = elaboration.importedModule(scope_.module_, local.import_);
        const meaning =
            publicMeaning(elaboration, scope_.module_, from, identifier);
        if (meaning == Meaning.unset || meaning == result)
            continue;
        if (result != Meaning.unset)
            scope_.notImplemented(node, "one name in two imported modules");
        result = meaning;
    }
    return result;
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


// Searches the module, then what it imports, then the module `object`, and then
// the package around the module.
private Meaning found(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
    in uint position,
) {
    const outermost = elaboration.scopeOf(scope_.module_);
    const own = declaredMeaning(elaboration, outermost, name);
    if (own != Meaning.unset)
        return own;
    if (scope_.hasHiddenNames)
        scope_.notImplementedAt(position, hiddenName);

    const identifier = scope_.identifierOf(name);
    const named = namedByImport(elaboration, outermost, identifier);
    if (named.isNamed)
        return moduleAs(elaboration, outermost, pathOf(elaboration, identifier));
    const imported =
        importedMeaning(elaboration, outermost, identifier, OnlyPublic.no);
    if (imported != Meaning.unset)
        return imported;
    const object = elaboration.objectModule;
    const meaning = object == scope_.module_
        ? Meaning.unset
        : publicMeaning(elaboration, scope_.module_, object, identifier);
    if (meaning != Meaning.unset)
        return meaning;
    if (elaboration.nameOf(scope_.module_)[0] == identifier)
        return moduleAs(elaboration, outermost, pathOf(elaboration, identifier));
    if (identifier == Identifiers.WellKnown.__ctfe_)
        return Meaning.ofRuntime(
            Type(BasicType.bool_),
            /*hasAddress*/ false,
        );
    if (elaboration.isReserved(identifier))
        scope_.notImplementedAt(
            position,
            "a name that the compiler can declare",
        );
    return Meaning.invalid;
}


// What the imports of a module say of a name that is the first part of the name
// of a module.
private struct NamedByImport {
    private bool _isNamed;
    private bool _isPublic;
    alias isNamed = _isNamed;
}


// `import a.b;` gives the module the name `a`, and each module imports
// `object`.
private NamedByImport namedByImport(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
) {
    NamedByImport result;
    result._isNamed = identifier == Identifiers.WellKnown.object_;
    foreach (index; scope_.importIndices) {
        const import_ = scope_.import_(index);
        const canName = import_.namesModule && !import_.isLocal
            && scope_.pathOf(index)[0] == identifier;
        if (!canName || !isActive(elaboration, scope_, import_.condition))
            continue;
        result._isNamed = true;
        result._isPublic = result._isPublic || import_.isPublic;
    }
    return result;
}


private ModulePath pathOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in IdentifierNumber identifier,
) {
    return elaboration.modulePaths.pathOf([identifier]);
}


// The module or the package `path` as the module of `scope_` sees it.
private Meaning moduleAs(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in ModulePath path,
) {
    const isImported =
        sees(elaboration, scope_, path, IsWhole.yes, OnlyPublic.no);
    return Meaning.ofModule(path, isImported);
}


// What `a.b` at `node` means, where `base` is the module or the package `a`.
package Meaning memberOfModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning base,
) {
    import snakebite.frontends.syntax.representation: DotParts;

    const nameNode = scope_.parts!DotParts(node).name;
    const identifier = scope_.identifierAt(nameNode);
    if (identifier == Identifiers.WellKnown.stringof_
            || identifier == Identifiers.WellKnown.mangleof_)
        scope_.notImplemented(node, "this property of a module");
    const path = base.modulePath;
    const part = elaboration.modulePaths.pathIn(path, identifier);
    const user = elaboration.scopeOf(scope_.module_);
    if (sees(elaboration, user, part, IsWhole.no, OnlyPublic.no))
        return moduleAs(elaboration, user, part);
    if (!base.isImported) {
        // dmd finds a `package.d` that another module imports.
        if (!elaboration.loadedModule(path).isNone)
            scope_.notImplemented(
                node,
                "a member of a package that another module imports",
            );
        return Meaning.invalid;
    }
    if (path == elaboration.pathOf(scope_.module_)) {
        const own = moduleMeaning(
            elaboration,
            scope_,
            scope_.node(nameNode).name,
            nameNode,
        );
        if (own.isModule)
            scope_.notImplemented(node, "a module as a member of a module");
        return own;
    }
    const from = elaboration.moduleAt(path);
    if (from.isNone)
        return Meaning.invalid;
    const meaning =
        publicMeaning(elaboration, scope_.module_, from, identifier);
    return meaning == Meaning.unset ? Meaning.invalid : meaning;
}


// What `member` of the module `object` means.
package Meaning objectMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ObjectMember member,
) {
    const known = elaboration.objectMembers[member];
    if (known != Meaning.unset)
        return known;
    const object = elaboration.objectModule;
    const meaning = publicMeaning(
        elaboration,
        object,
        object,
        Identifiers.identifierOf(member),
    );
    return elaboration.objectMembers[member] = meaning;
}


private enum IsWhole : bool {
    no,
    yes,
}


// Whether the imports of the module of `scope_` make the module or the package
// `path` visible there: an import of it, or of something in it when `isWhole`
// is `no`. The own name of a module counts too.
private bool sees(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in ModulePath path,
    in IsWhole isWhole,
    in OnlyPublic onlyPublic,
) {
    bool matches(in ModulePath found) {
        return isWhole
            ? found == path
            : elaboration.modulePaths.isIn(found, path);
    }
    const own = elaboration.pathOf(scope_.module_);
    // A `package.d` sees the packages around it, and not itself.
    const outer = elaboration.modulePaths.packageOf(own);
    const seesItself = !elaboration.isPackage(scope_.module_) || outer.isNone;
    const isOwn = !onlyPublic
        && ((seesItself && matches(own))
            || (!isWhole && !outer.isNone && matches(outer))
            || matches(elaboration.pathOf(elaboration.objectModule)));
    if (isOwn)
        return true;
    // Two modules can import each other.
    if (elaboration.setSearched(scope_.module_, /*isSearched*/ true))
        return false;
    scope(exit) elaboration.setSearched(scope_.module_, /*isSearched*/ false);
    foreach (index; scope_.importIndices) {
        const import_ = scope_.import_(index);
        const counts = import_.namesModule && !import_.isLocal
            && (!onlyPublic || import_.isPublic);
        if (counts && matches(elaboration.pathOf(scope_.module_, index))
                && isActive(elaboration, scope_, import_.condition))
            return true;
    }
    foreach (index; scope_.importIndices) {
        const import_ = scope_.import_(index);
        const counts = import_.isOpen && !import_.isLocal
            && (!onlyPublic || import_.isPublic);
        if (!counts || !isActive(elaboration, scope_, import_.condition))
            continue;
        const from = elaboration.importedModule(scope_.module_, index);
        if (sees(elaboration, elaboration.scopeOf(from), path, isWhole,
                OnlyPublic.yes))
            return true;
    }
    return false;
}


private enum hiddenName = "a name of a module that has a mixin of declarations";


// The meaning of the declarations of `name` in the module, or `Meaning.unset`
// when it does not have one.
private Meaning declaredMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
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
    auto index = scope_.declarationOf(name);
    for (; !index.isNone; index = scope_.declaration(index).next) {
        const declaration = scope_.declaration(index);
        if (!isActive(elaboration, scope_, declaration.condition))
            continue;
        const meaning = declaration.import_.isNone
            ? moduleDeclaration(elaboration, scope_, index)
            : boundMeaning(elaboration, scope_, declaration);
        // The parse of the declaration gave it a node.
        const isTemplate = declaration.import_.isNone
            && declaresTemplate(scope_, scope_.declaration(index));
        if (result == Meaning.unset) {
            result = meaning;
            isFirstTemplate = isTemplate;
            isFirstImported = !declaration.import_.isNone;
            if (isTemplate)
                lastTemplate = elaboration.symbolOf(meaning).template_;
            continue;
        }
        // Two imports can give the same thing to a name, but not each thing:
        // dmd refuses the same constant.
        const isSame = isFirstImported && !declaration.import_.isNone
            && result == meaning;
        if (isSame && !meaning.isValue)
            continue;
        if (!result.isValid || !meaning.isValid)
            return Meaning.invalid;
        if (!isFirstTemplate || !isTemplate)
            scope_.notImplementedAt(
                declaration.start,
                "two declarations of one name",
            );
        const next = elaboration.symbolOf(meaning).template_;
        elaboration.chainOverload(scope_.module_, lastTemplate, next);
        lastTemplate = next;
    }
    return result;
}


private bool declaresTemplate(in Scope scope_, in Declaration declaration)
    @safe @nogc nothrow pure
{
    return scope_.node(declaration.node).kind == Node.Kind.template_;
}


// Whether the module has what is in `condition`, which can be none.
package(snakebite.frontends) bool isActive(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in ConditionIndex condition,
) {
    import snakebite.frontends.rules.compiletime: staticCondition;

    if (condition.isNone)
        return true;
    if (!isActive(elaboration, scope_, scope_.condition(condition).outer))
        return false;
    elaboration.demandCondition(scope_.module_, condition);
    const item = scope_.condition(condition);
    const truth = staticCondition(elaboration, scope_, item.node);
    if (truth.isNull)
        scope_.notImplementedAt(
            item.start,
            "the condition of this `static if`",
        );
    return truth.get != item.isElse;
}


// The meaning of a name that an import binds.
package Meaning boundMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Declaration binding,
) {
    // `import a = b;` binds the module.
    if (binding.importedName.isNone)
        return Meaning.ofModule(
            elaboration.pathOf(scope_.module_, binding.import_),
            /*isImported*/ true,
        );
    const from = elaboration.importedModule(scope_.module_, binding.import_);
    const identifier = scope_.identifierOf(binding.importedName);
    const meaning =
        publicMeaning(elaboration, scope_.module_, from, identifier);
    if (meaning != Meaning.unset)
        return meaning;
    // dmd does not know the visibility of a declaration before its analysis.
    // So it accepts a hidden one when it analyses the import first.
    const declared = elaboration.scopeOf(from).declarationOf(identifier);
    bool[ModuleIndex] searched;
    if (!declared.isNone
            && imports(elaboration, from, scope_.module_, searched))
        scope_.notImplementedAt(
            binding.start,
            "an import of a hidden name, in modules that import each other",
        );
    return Meaning.invalid;
}


// Whether the module `from` imports the root module `wanted`, itself or through
// the root modules that it imports. `searched` has the modules that need no
// other search.
private bool imports(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex from,
    in ModuleIndex wanted,
    ref bool[ModuleIndex] searched,
) {
    if (!elaboration.isRoot(from) || from in searched)
        return false;
    searched[from] = true;
    const scope_ = elaboration.scopeOf(from);
    foreach (index; scope_.importIndices) {
        const path = elaboration.pathOf(from, index);
        const imported = elaboration.loadedModule(path);
        if (!imported.isNone && (imported == wanted
                || imports(elaboration, imported, wanted, searched)))
            return true;
    }
    return false;
}


// `binding` names something that the imported module does not have. Stops when
// the import has another name: dmd says nothing of the error when a test such
// as an `is()` was the first to use a name of the import.
package void checkMissingName(in Scope scope_, in Declaration binding) @safe {
    foreach (index; scope_.declarationIndices) {
        const other = scope_.declaration(index);
        if (other.import_ == binding.import_ && other.start != binding.start)
            scope_.notImplementedAt(
                binding.start,
                "a name that the imported module does not have",
            );
    }
}


private enum OnlyPublic : bool {
    no,
    yes,
}


// The meaning of the name that the open imports of the module give, or
// `Meaning.unset`.
private Meaning importedMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in OnlyPublic onlyPublic,
) {
    // `auto`: an import gives it a value.
    auto result = Meaning.unset;
    foreach (index; scope_.importIndices) {
        const import_ = scope_.import_(index);
        const canHave = import_.isOpen && !import_.isLocal
            && (!onlyPublic || import_.isPublic);
        if (!canHave || !isActive(elaboration, scope_, import_.condition))
            continue;
        const from = elaboration.importedModule(scope_.module_, index);
        const meaning =
            publicMeaning(elaboration, scope_.module_, from, identifier);
        if (meaning == Meaning.unset || meaning == result)
            continue;
        if (result != Meaning.unset)
            scope_.notImplementedAt(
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
    const scope_ = elaboration.scopeOf(from);
    bool isHidden;
    // `auto`: it goes to each declaration.
    auto index = scope_.declarationOf(identifier);
    for (; !index.isNone; index = scope_.declaration(index).next) {
        const declaration = scope_.declaration(index);
        if (!isActive(elaboration, scope_, declaration.condition))
            continue;
        if (isVisible(elaboration, user, scope_, declaration))
            return moduleMeaningAt(
                elaboration,
                scope_,
                declaration.name,
                declaration.start,
            );
        isHidden = true;
    }
    if (isHidden)
        return Meaning.unset;
    const named = namedByImport(elaboration, scope_, identifier);
    if (named.isNamed)
        return named._isPublic
            ? moduleAs(elaboration, scope_, pathOf(elaboration, identifier))
            : Meaning.unset;
    if (scope_.hasHiddenNames)
        scope_.notImplementedAt(/*position*/ 0, hiddenName);
    // Two modules can import each other.
    if (elaboration.setSearched(from, /*isSearched*/ true))
        return Meaning.unset;
    scope(exit) elaboration.setSearched(from, /*isSearched*/ false);
    return importedMeaning(elaboration, scope_, identifier, OnlyPublic.yes);
}


private bool isVisible(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in ModuleIndex user,
    in Scope from,
    in Declaration declaration,
) {
    // A module can import itself.
    if (user == from.module_)
        return true;
    final switch (declaration.visibility) with (Visibility) {
        case public_:
            return true;
        case private_:
            return false;
        case package_:
            return elaboration.isInPackageOf(user, from.module_);
        case namedPackage:
            from.notImplementedAt(
                declaration.start,
                "a declaration that is visible in a named package",
            );
    }
}
