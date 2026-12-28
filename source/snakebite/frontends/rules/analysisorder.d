module snakebite.frontends.rules.analysisorder;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, DeclarationIndex, ImportIndex, ModuleIndex, NodeIndex;
import snakebite.frontends.syntax.representation: Declaration;
import std.algorithm.searching: any;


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
// import in a `static if` or in a mixin does not count, and no import of a
// module that imports `current`: dmd is in `current`, and can be in such a
// module too. This gives a stop and no wrong answer. `searched` has the modules
// that need no other search.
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
        const isAdded = !import_.condition.isNone
            || scope_.source.isMixed(import_.start);
        if (import_.isLocal || isAdded)
            continue;
        const path = elaboration.pathOf(from, index);
        const imported = elaboration.loadedModule(path);
        if (leadsTo(elaboration, imported, wanted, current, searched))
            return true;
    }
    return false;
}


// As `checkIsAnalysed`, for something at the byte `position` that the module of
// `from` can get from the `static if` with the condition `condition`, which can
// be none, or from a mixin. dmd has anything else before it analyses the
// module.
pragma(inline, true)
package void checkIsAdded(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex user,
    in Scope from,
    in ConditionIndex condition,
    in uint position,
) {
    if (!condition.isNone)
        checkIsAnalysed(
            elaboration,
            user,
            from.module_,
            from.condition(condition).start,
        );
    // The rules read no mixin of another module.
    if (elaboration.isRoot(from.module_) && from.source.isMixed(position))
        checkIsAnalysed(elaboration, user, from.module_, position);
}


// The text that uses a name.
package struct NameUse {
    package ModuleIndex module_;
    // The byte of the text of the module.
    package uint position;
}


// Stops when dmd can read `use`, which finds something in the branch of
// `condition`, before it comes to the `static if`: dmd does not have what is in
// the branch then. The module of `scope_` has the branch. `condition` can be
// none.
//
// This is for a module that is not of the program. dmd reads each declaration
// of it at its place in the text, or at the first use before that, which the
// text of each module of the compile can have. The rules read only what
// something needs, so they do not know the place.
package void checkIsReached(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameUse use,
    in ConditionIndex condition,
) {
    if (condition.isNone || elaboration.isRoot(scope_.module_)
            || elaboration.isRoot(use.module_))
        return;
    elaboration.noteOrderedUse;
    const start = scope_.condition(condition).start;
    // Nothing can use a declaration in a `static if` before dmd comes to that.
    const isLater = use.module_ == scope_.module_
        && isInStaticIfFrom(scope_, use.position, start);
    if (!isLater)
        elaboration.scopeOf(use.module_).notImplementedAt(
            use.position,
            "a use in an imported module of a name that a `static if` declares",
        );
}


// Stops when dmd can read `use` before it analyses `declaration` of the module
// of `scope_`, which the module that asks does not see: dmd sees it before
// that. This is for a module that is not of the program, as `checkIsReached`.
// Many modules import a name that others have too, so such an import is only
// noted: it matters when the lookup finds nothing else.
package void checkIsHidden(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameUse use,
    in Declaration declaration,
) {
    const isOfProgram = elaboration.isRoot(scope_.module_)
        || elaboration.isRoot(use.module_);
    if (isOfProgram)
        return;
    if (declaration.import_.isNone)
        stopAtHidden(elaboration, use);
    elaboration.noteHiddenImport;
}


package noreturn stopAtHidden(Lookup)(
    ref Elaboration!Lookup elaboration,
    in NameUse use,
) {
    elaboration.scopeOf(use.module_).notImplementedAt(
        use.position,
        "a use in an imported module of a name that another module hides",
    );
}


// Whether the byte `position` of the module is in a declaration in a `static
// if` that starts at the byte `start` or after it.
private bool isInStaticIfFrom(
    in Scope scope_,
    in uint position,
    in uint start,
) @safe {
    const place = scope_.source.placeInFile(position);
    // Not `auto`, which is `const` here: the last declaration and the last
    // condition before the byte.
    DeclarationIndex last;
    foreach (index; scope_.declarationIndices) {
        const declaration = scope_.declaration(index);
        const isNearer = !declaration.isLocal && declaration.start <= place
            && (last.isNone
                || declaration.start >= scope_.declaration(last).start);
        if (isNearer)
            last = index;
    }
    if (last.isNone)
        return false;
    // The byte is in the condition, and not in the declaration before it.
    const isInCondition = scope_.conditionIndices.any!((index) {
        const other = scope_.condition(index).start;
        return other <= place && other > scope_.declaration(last).start;
    });
    const around = scope_.declaration(last).condition;
    return !isInCondition && !around.isNone
        && scope_.condition(around).start >= start;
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
