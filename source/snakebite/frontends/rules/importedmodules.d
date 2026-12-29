module snakebite.frontends.rules.importedmodules;


private:


import snakebite.frontends.rules.analysisorder: NameUse;
import snakebite.frontends.rules.elaboration:
    Elaboration, orderOfAnalysis, Scope;
import snakebite.frontends.rules.modulepaths: ModulePath;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, ModuleIndex, Number;
import snakebite.frontends.syntax.numbertable: NumberTable;


package(snakebite.frontends) enum OnlyPublic : bool {
    no,
    yes,
}


// The modules in which a lookup searches for a name that a module does not
// declare: those that its open imports name, and those that the public open
// imports of these name. A lookup asks which modules have the name, and then
// if one of them is here, so it does not go over the imports.
package struct ImportedModules {
    private enum State : ubyte {
        unknown,
        inProgress,
        known,
    }

    private alias Place = Number!"imported module";

    private State _state;
    private Column!(ModuleIndex, Place) _modules;
    private NumberTable!(ModuleIndex, Place) _placeOf;
    // The modules before this place are there whatever the `static if` and the
    // mixins with other imports give.
    private Place _firstConditional;
    // The modules that have an import in a `static if` or in a mixin that
    // counts here.
    private Column!ModuleIndex _withConditionalImport;
    // Whether one of the modules can declare names that nothing here has.
    package bool haveHiddenNames;
    // Those that are modules of the program: a mixin can give them names.
    private Column!ModuleIndex _roots;

    // The names of the modules that the import declarations of the module
    // make visible, and of the packages around them. The value of each key is
    // the key.
    private NumberTable!(ModulePath, ModulePath) _modulePaths;
    private NumberTable!(ModulePath, ModulePath) _packagePaths;
    private bool _arePathsKnown;

    package const(ModuleIndex)[] roots() const @safe @nogc nothrow pure {
        return _roots.items;
    }

    private void add(in ModuleIndex module_) @safe nothrow pure {
        if (_placeOf.find(module_).isNone)
            _placeOf.add(module_, _modules.put(module_));
    }
}


// The modules in which a lookup for the module of `scope_` searches. Only the
// public imports count for a lookup from another module.
package ImportedModules* importedModulesOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in OnlyPublic onlyPublic,
) {
    // `auto`: it gets the modules.
    auto result = elaboration.importedModulesOf(scope_.module_, onlyPublic);
    final switch (result._state) with (ImportedModules.State) {
        case known:
            return result;
        // The condition of an import needs a name that an import can give.
        case inProgress:
            scope_.notImplementedAt(/*position*/ 0, orderOfAnalysis);
        case unknown:
            result._state = inProgress;
            break;
    }
    if (!onlyPublic && elaboration.objectModule != scope_.module_)
        result.add(elaboration.objectModule);
    // The lists get more modules while the loops go over them.
    alias Place = ImportedModules.Place;
    addImports(elaboration, scope_, onlyPublic, *result);
    for (uint i = 0; i != result._modules.length; ++i)
        addImports(
            elaboration,
            elaboration.scopeOf(result._modules[Place(i)]),
            OnlyPublic.yes,
            *result,
        );
    result._firstConditional = result._modules.next;
    for (uint i = 0; i != result._withConditionalImport.length; ++i) {
        const module_ = result._withConditionalImport[i];
        const isOwn = module_ == scope_.module_;
        addConditionalImports(
            elaboration,
            elaboration.scopeOf(module_),
            isOwn ? onlyPublic : OnlyPublic.yes,
            *result,
        );
    }
    foreach (module_; result._modules.items) {
        result.haveHiddenNames = result.haveHiddenNames
            || elaboration.scopeOf(module_).hasHiddenNames;
        if (elaboration.isRoot(module_))
            result._roots.put(module_);
    }
    result._state = ImportedModules.State.known;
    return result;
}


// Whether dmd has `import_` only when it comes to a `static if` or a mixin.
package bool isAdded(
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.representation".Import import_,
) @safe @nogc nothrow pure {
    return !import_.condition.isNone || scope_.source.isMixed(import_.start);
}


// Adds the modules that the open imports in no `static if` and in no mixin
// name.
private void addImports(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in OnlyPublic onlyPublic,
    ref ImportedModules modules,
) {
    // `auto`: an import can change it.
    auto hasConditional = false;
    foreach (index; scope_.importIndices) {
        const import_ = scope_.import_(index);
        if (import_.isLocal || (onlyPublic && !import_.isPublic))
            continue;
        if (isAdded(scope_, import_))
            hasConditional = true;
        else if (import_.isOpen)
            modules.add(elaboration.importedModule(scope_.module_, index));
    }
    if (hasConditional)
        modules._withConditionalImport.put(scope_.module_);
}


// Adds the modules that the other open imports name, and what the public
// imports of these give.
private void addConditionalImports(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in OnlyPublic onlyPublic,
    ref ImportedModules modules,
) {
    import snakebite.frontends.rules.names: isActive;

    const firstNew = modules._modules.length;
    foreach (index; scope_.importIndices) {
        const import_ = scope_.import_(index);
        const counts = isAdded(scope_, import_) && import_.isOpen
            && !import_.isLocal && (!onlyPublic || import_.isPublic);
        if (counts && isActive(elaboration, scope_, import_.condition))
            modules.add(elaboration.importedModule(scope_.module_, index));
    }
    // The list gets more modules while the loop goes over it.
    alias Place = ImportedModules.Place;
    for (uint i = cast(uint) firstNew; i != modules._modules.length; ++i)
        addImports(
            elaboration,
            elaboration.scopeOf(modules._modules[Place(i)]),
            OnlyPublic.yes,
            modules,
        );
}


// Stops when dmd can read `use`, that of an imported name for the module
// `user`, before it reads the imports in a `static if` or in a mixin.
package void checkConditionalImports(Lookup)(
    ref Elaboration!Lookup elaboration,
    ref const ImportedModules modules,
    in ModuleIndex user,
    in NameUse use,
) {
    import snakebite.frontends.rules.analysisorder:
        checkIsAdded, checkIsReached;
    import snakebite.frontends.rules.names: isActive;

    foreach (module_; modules._withConditionalImport.items) {
        const scope_ = elaboration.scopeOf(module_);
        foreach (index; scope_.importIndices) {
            const import_ = scope_.import_(index);
            checkIsAdded(
                elaboration,
                user,
                scope_,
                import_.condition,
                import_.start,
            );
            if (isActive(elaboration, scope_, import_.condition))
                checkIsReached(elaboration, scope_, use, import_.condition);
        }
    }
}


// What a search for `identifier` in `modules` finds: the one module that has
// the name, or more than one.
package struct Naming {
    // None when no module has the name.
    package ModuleIndex module_;
    package bool isMoreThanOne;
    // Whether an import in a `static if` or in a mixin gives one of them.
    package bool isConditional;
}


package Naming modulesNaming(Lookup)(
    ref Elaboration!Lookup elaboration,
    ref const ImportedModules modules,
    in IdentifierNumber identifier,
) {
    import std.range: walkLength;

    Naming result;
    void add(in ModuleIndex module_, in ImportedModules.Place place) {
        result.isMoreThanOne = !result.module_.isNone;
        result.module_ = module_;
        if (place.value >= modules._firstConditional.value)
            result.isConditional = true;
    }
    // To ask so many modules costs less than to know the names of all modules.
    enum maxAsked = 16;
    if (modules._modules.length > maxAsked) {
        // `auto`: the loop goes over it.
        auto naming = elaboration.modulesNaming(identifier);
        // The shorter of the two lists.
        if (naming.save.walkLength(modules._modules.length + 1)
                <= modules._modules.length) {
            foreach (module_; naming) {
                const place = modules._placeOf.find(module_);
                if (!place.isNone)
                    add(module_, place);
            }
            return result;
        }
    }
    foreach (place; modules._modules.indices) {
        const module_ = modules._modules[place];
        if (elaboration.syntaxOf(module_).names(identifier))
            add(module_, place);
    }
    return result;
}


// Whether an import declaration that counts for the module of `scope_` names
// the module `path`, or a module in the package `path` when `isPackage`.
package bool importsPath(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in ModulePath path,
    in bool isPackage,
    in NameUse use,
) {
    // `auto`: it gets the paths.
    auto modules = importedModulesOf(elaboration, scope_, OnlyPublic.no);
    if (!modules._arePathsKnown) {
        addPaths(elaboration, scope_, OnlyPublic.no, *modules);
        foreach (module_; modules._modules.items)
            addPaths(
                elaboration,
                elaboration.scopeOf(module_),
                OnlyPublic.yes,
                *modules,
            );
        modules._arePathsKnown = true;
    }
    const known = isPackage ? &modules._packagePaths : &modules._modulePaths;
    if (known.find(path).isNone)
        return false;
    // The name lookup has already selected a module or package. A plain
    // import of this path suffices even when another import can also name it.
    if (modules._withConditionalImport.length != 0)
        foreach (index; scope_.importIndices) {
            const import_ = scope_.import_(index);
            if (!import_.namesModule || import_.isLocal || isAdded(scope_, import_))
                continue;
            const imported = elaboration.pathOf(scope_.module_, index);
            if (imported == path
                    || (isPackage && elaboration.isIn(imported, path)))
                return true;
        }
    checkConditionalImports(elaboration, *modules, scope_.module_, use);
    return true;
}


private void addPaths(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in OnlyPublic onlyPublic,
    ref ImportedModules modules,
) {
    import snakebite.frontends.rules.names: isActive;

    foreach (index; scope_.importIndices) {
        const import_ = scope_.import_(index);
        const counts = import_.namesModule && !import_.isLocal
            && (!onlyPublic || import_.isPublic);
        if (!counts || !isActive(elaboration, scope_, import_.condition))
            continue;
        // Not `auto`, which is `const` here: it goes out.
        ModulePath path = elaboration.pathOf(scope_.module_, index);
        if (modules._modulePaths.find(path).isNone)
            modules._modulePaths.add(path, path);
        while (!path.isNone && modules._packagePaths.find(path).isNone) {
            modules._packagePaths.add(path, path);
            path = elaboration.packageOf(path);
        }
    }
}
