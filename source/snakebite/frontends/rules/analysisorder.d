module snakebite.frontends.rules.analysisorder;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, ImportIndex, ModuleIndex, NodeIndex;


// Where the check of the declarations of the program is. dmd analyses a module
// from its start to its end, and each imported module at the import. A
// declaration in a `static if` is not there before dmd reads the condition, and
// a hidden declaration is visible before dmd analyses it. The rules demand
// things in another order, so they compare such a declaration with this place.
package struct AnalysisPlace {
    // The module whose declarations are being checked. None when dmd has
    // analysed all of them: a function body comes after that.
    package ModuleIndex module_;
    // The byte of the file of the module that the check is at.
    package uint position;
    // The module that a selective import names, while one of its names is
    // looked up. dmd analyses that module for the first use of such a name,
    // also when the use is before the import. None in another lookup.
    package ModuleIndex importedFirst;
}


// Stops when dmd can read a use in the module `user` before the byte
// `position` of the module `from`, where something is that changes the answer.
package void checkIsAnalysed(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex user,
    in ModuleIndex from,
    in uint position,
) {
    const place = elaboration.analysisPlace;
    // The conditions of a module of the program say what the module has now.
    if (place.module_.isNone || (user == from && from == place.module_))
        return;
    // Another module that is not analysed yet has asked for `user`.
    const isUserOther = user != place.module_
        && canImport(elaboration, user, place.module_);
    const isBefore = from == place.module_
        ? place.position
            <= elaboration.scopeOf(from).source.placeInFile(position)
        : canImport(elaboration, from, place.module_)
            || !isImportedAt(elaboration, place, from);
    if (isUserOther || isBefore)
        elaboration.scopeOf(from).notImplementedAt(
            position,
            "a use that the compile can read before this declaration",
        );
}


// D can keep a delegate's signature from an earlier declaration whose type
// the fused frontend has not read. The root declaration check supplies the
// order. An imported module has no such check.
package void checkDelegateOrder(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    const place = elaboration.analysisPlace;
    if (scope_.module_ == place.module_
            || !elaboration.dependsOnDelegateOrder(type))
        return;
    if (!elaboration.isRoot(scope_.module_))
        scope_.notImplemented(
            node,
            "the order of a qualified delegate type in an imported module",
        );
    checkIsAnalysed(
        elaboration, place.module_, scope_.module_, scope_.positionOf(node),
    );
}


// Whether dmd has analysed `from`, which the module of `place` imports, at
// `place`: an import that is not after `place` names it, or a module that
// imports it.
private bool isImportedAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in AnalysisPlace place,
    in ModuleIndex from,
) {
    import snakebite.frontends.rules.names: isActive;
    import std.algorithm.searching: any;

    const scope_ = elaboration.scopeOf(place.module_);
    bool isAfter(in ImportIndex index) {
        const import_ = scope_.import_(index);
        return !import_.isLocal && scope_.source.placeInFile(import_.start) > place.position;
    }
    const isInCycle = canImport(elaboration, place.module_, place.module_);
    if (!isInCycle && !scope_.importIndices.any!isAfter)
        return true;

    bool[ModuleIndex] searched;
    bool isIn(in ModuleIndex imported) {
        return leadsTo(elaboration, imported, from, place.module_, searched);
    }
    if (isIn(place.importedFirst) || isIn(elaboration.objectModule))
        return true;
    foreach (index; scope_.importIndices) {
        const import_ = scope_.import_(index);
        const counts = !import_.isLocal && !isAfter(index)
            && isActive(elaboration, scope_, import_.condition);
        const path = elaboration.pathOf(place.module_, index);
        if (counts && isIn(elaboration.loadedModule(path)))
            return true;
    }
    return false;
}


// Whether the module `from`, which can be none, is `wanted` or imports it. An
// import in a `static if` does not count, and no import of a module that
// imports `current`: dmd is in `current`, and can be in such a module too. This
// gives a stop and no wrong answer. `searched` has the modules that need no
// other search.
private bool leadsTo(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex from,
    in ModuleIndex wanted,
    in ModuleIndex current,
    ref bool[ModuleIndex] searched,
) {
    if (from.isNone || from in searched)
        return false;
    if (from == wanted)
        return true;
    searched[from] = true;
    if (from == current || canImport(elaboration, from, current))
        return false;
    const scope_ = elaboration.scopeOf(from);
    foreach (index; scope_.importIndices) {
        const import_ = scope_.import_(index);
        if (import_.isLocal || !import_.condition.isNone)
            continue;
        const path = elaboration.pathOf(from, index);
        const imported = elaboration.loadedModule(path);
        if (leadsTo(elaboration, imported, wanted, current, searched))
            return true;
    }
    return false;
}


// As `checkIsAnalysed`, for something in the `static if` with the condition
// `condition`, which can be none.
package void checkIsAnalysed(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex user,
    in ModuleIndex from,
    in ConditionIndex condition,
) {
    if (!condition.isNone)
        checkIsAnalysed(
            elaboration,
            user,
            from,
            elaboration.scopeOf(from).condition(condition).start,
        );
}


// Whether the module `from` imports the root module `wanted`, itself or through
// the root modules that it imports.
package bool canImport(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex from,
    in ModuleIndex wanted,
) {
    bool[ModuleIndex] searched;
    return canImport(elaboration, from, wanted, searched);
}


// `searched` has the modules that need no other search.
private bool canImport(Lookup)(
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
                || canImport(elaboration, imported, wanted, searched)))
            return true;
    }
    return false;
}
