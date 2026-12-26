module snakebite.frontends.rules.analysisorder;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.syntax.numbers: ConditionIndex, ModuleIndex;


// Where the check of the declarations of the program is. dmd analyses a module
// from its start to its end, and each imported module at the import. A
// declaration in a `static if` is not there before dmd reads the condition, and
// a hidden declaration is visible before dmd analyses it. The rules demand
// things in another order, so they compare such a declaration with this place.
package struct AnalysisPlace {
    // The module whose declarations are being checked. None when dmd has
    // analysed all of them: a function body comes after that.
    package ModuleIndex module_;
    // The byte of the module that the check is at.
    package uint position;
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
    if (place.module_.isNone)
        return;
    // Another module that is not analysed yet has asked for `user`.
    const isUserOther = user != place.module_
        && canImport(elaboration, user, place.module_);
    const isBefore = from == place.module_
        ? place.position <= position
        : canImport(elaboration, from, place.module_)
            || hasImportAfter(elaboration.scopeOf(place.module_), place);
    if (isUserOther || isBefore)
        elaboration.scopeOf(from).notImplementedAt(
            position,
            "a use that the compile can read before this declaration",
        );
}


private bool hasImportAfter(in Scope scope_, in AnalysisPlace place) {
    import std.algorithm.searching: any;

    return scope_.importIndices.any!((index) {
        const import_ = scope_.import_(index);
        return !import_.isLocal && import_.start > place.position;
    });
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
