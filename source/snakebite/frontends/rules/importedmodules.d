module snakebite.frontends.rules.importedmodules;


private:


import snakebite.frontends.rules.elaboration:
    Elaboration, orderOfAnalysis, Scope;
import snakebite.frontends.rules.modulepaths: ModulePath;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers: IdentifierNumber, ModuleIndex;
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

    private State _state;
    // In the order of the first search.
    private Column!ModuleIndex _modules;
    // The value of each key is the key.
    private NumberTable!(ModuleIndex, ModuleIndex) _isHere;
    // Whether one of the modules can declare names that nothing here has.
    package bool haveHiddenNames;

    // The names of the modules that the import declarations of the module
    // make visible, and of the packages around them. The value of each key is
    // the key.
    private NumberTable!(ModulePath, ModulePath) _modulePaths;
    private NumberTable!(ModulePath, ModulePath) _packagePaths;
    private bool _arePathsKnown;

    private bool add(in ModuleIndex module_) @safe nothrow pure {
        if (has(module_))
            return false;
        _isHere.add(module_, module_);
        _modules.put(module_);
        return true;
    }

    private bool has(in ModuleIndex module_) const @safe @nogc nothrow pure {
        return !_isHere.find(module_).isNone;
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
    addImports(elaboration, scope_, onlyPublic, *result);
    // The list gets more modules while the loop goes over it.
    for (uint i = 0; i != result._modules.length; ++i) {
        const each = elaboration.scopeOf(result._modules[i]);
        result.haveHiddenNames = result.haveHiddenNames || each.hasHiddenNames;
        addImports(elaboration, each, OnlyPublic.yes, *result);
    }
    result._state = ImportedModules.State.known;
    return result;
}


private void addImports(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in OnlyPublic onlyPublic,
    ref ImportedModules modules,
) {
    import snakebite.frontends.rules.names: isActive;

    foreach (index; scope_.importIndices) {
        const import_ = scope_.import_(index);
        const counts = import_.isOpen && !import_.isLocal
            && (!onlyPublic || import_.isPublic);
        if (counts && isActive(elaboration, scope_, import_.condition))
            modules.add(elaboration.importedModule(scope_.module_, index));
    }
}


// What a search for `identifier` in `modules` finds: the one module that has
// the name, or more than one.
package struct Naming {
    // None when no module has the name.
    package ModuleIndex module_;
    package bool isMoreThanOne;

    private void add(in ModuleIndex module_) @safe @nogc nothrow pure {
        isMoreThanOne = !this.module_.isNone;
        this.module_ = module_;
    }
}


package Naming modulesNaming(Lookup)(
    ref Elaboration!Lookup elaboration,
    ref const ImportedModules modules,
    in IdentifierNumber identifier,
) {
    import std.range: walkLength;

    Naming result;
    // `auto`: the loop goes over it.
    auto naming = elaboration.modulesNaming(identifier);
    // The shorter of the two lists.
    if (naming.save.walkLength(modules._modules.length + 1)
            <= modules._modules.length) {
        foreach (module_; naming)
            if (modules.has(module_))
                result.add(module_);
        return result;
    }
    foreach (module_; modules._modules.items)
        if (elaboration.syntaxOf(module_).names(identifier))
            result.add(module_);
    return result;
}


// Whether an import declaration that counts for the module of `scope_` names
// the module `path`, or a module in the package `path` when `isPackage`.
package bool importsPath(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in ModulePath path,
    in bool isPackage,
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
    return !known.find(path).isNone;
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
