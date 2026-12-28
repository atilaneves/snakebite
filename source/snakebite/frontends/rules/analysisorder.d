module snakebite.frontends.rules.analysisorder;


private:


import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.importedmodules: isAdded, OnlyPublic;
import snakebite.frontends.rules.names: Found;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, DeclarationIndex, IdentifierNumber, ImportIndex, ModuleIndex;
import std.algorithm.searching: any;
import std.typecons: Nullable;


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
    package AnalysisProgress* progress;

    package bool completed(in ModuleIndex module_) const
        @safe @nogc nothrow pure
    {
        return progress !is null && progress.completed(module_);
    }
}


// A declaration can have the same value as another declaration in its module.
package struct DeclarationSite {
    package ModuleIndex module_;
    package DeclarationIndex declaration;
}


// What the first pass has reached. A lookup can analyse a declaration before
// the pass comes to its position in the module.
package struct AnalysisProgress {
    private enum endOfModule = uint.max;
    // The byte reached even if the next event cannot be analysed.
    private ModulePlace[ModuleIndex] _places;
    private DeclarationEffects[DeclarationSite] _early;
    private Search[ModuleIndex] _searches;

    private struct DeclarationEffects {
        private Nullable!Found _importedTarget;
        private bool _hasAccessDiagnostic;
    }

    private struct ModulePlace {
        private uint _position;
        private bool _isUncertain;
    }

    // A module keeps the last search, including a miss. Searches with other
    // flags replace it and adding a member invalidates it.
    private struct Search {
        private IdentifierNumber _name;
        private OnlyPublic _onlyPublic;
        private Found _found;
    }

    package const(Found)* cachedSearch(
        in ModuleIndex module_,
        in IdentifierNumber name,
        in OnlyPublic onlyPublic,
    ) const {
        const search = module_ in _searches;
        return search !is null && search._name == name
                && search._onlyPublic == onlyPublic
            ? &search._found
            : null;
    }

    package void cacheSearch(
        in ModuleIndex module_,
        in IdentifierNumber name,
        in OnlyPublic onlyPublic,
        in Found found,
    ) {
        _searches[module_] = Search(name, onlyPublic, found);
    }

    package void clearSearch(in ModuleIndex module_) {
        _searches.remove(module_);
    }

    package bool completed(in ModuleIndex module_) const
        @safe @nogc nothrow pure
    {
        const place = module_ in _places;
        return place !is null && place._position == endOfModule;
    }

    private void markUncertain(in ModuleIndex module_) {
        // `auto`: the module can have reached part of its text already.
        auto place = module_ in _places;
        if (place is null)
            _places[module_] = ModulePlace(uint.min, /*isUncertain*/ true);
        else
            place._isUncertain = true;
    }

    package void noteAnalysis(in DeclarationSite site) {
        if (site !in _early)
            _early[site] = DeclarationEffects.init;
    }

    package bool analysedEarly(in DeclarationSite site) const {
        return (site in _early) !is null;
    }

    package Nullable!Found importedTarget(in DeclarationSite site) const {
        const target = site in _early;
        return target is null ? Nullable!Found.init : target._importedTarget;
    }

    package void noteImportedTarget(in DeclarationSite site, in Found target) {
        noteAnalysis(site);
        _early[site]._importedTarget = Nullable!Found(target);
    }

    // DMD reports an inaccessible target only on the first import of it.
    package bool reportAccessDiagnostic(in DeclarationSite site) {
        noteAnalysis(site);
        const wasReported = _early[site]._hasAccessDiagnostic;
        _early[site]._hasAccessDiagnostic = true;
        return !wasReported;
    }
}

// Stops when dmd can read a use in the module `user` before the byte
// `position` of the module `from`, where something is that changes the answer.
package void checkIsAnalysed(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex user,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex from,
    in uint position,
) {
    const place = elaboration.analysisPlace;
    // The conditions of a module of the program say what the module has now.
    if (place.module_.isNone || place.completed(from)
            || (user == from && from == place.module_))
        return;
    // The cursor can see that an earlier initializer already read an import.
    if (!elaboration.isRoot(place.module_)
            && declarationPhase(elaboration, from, position)
                == DeclarationPhase.earlier)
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
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
    in imported!"snakebite.frontends.rules.typetable".Type type,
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
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex from,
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
    if (place.completed(from) || isIn(elaboration.objectModule))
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
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex from,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex wanted,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex current,
    ref bool[imported!"snakebite.frontends.syntax.numbers".ModuleIndex] searched,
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
        if (import_.isLocal || isAdded(scope_, import_))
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
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex user,
    in imported!"snakebite.frontends.rules.elaboration".Scope from,
    in imported!"snakebite.frontends.syntax.numbers".ConditionIndex condition,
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


// Whether DMD has started semantic analysis of a declaration at the use.
package enum DeclarationPhase {
    earlier,
    later,
    uncertain,
}


// DMD can reach the declaration via an earlier import or a use of its name.
// The source order gives an answer only when neither route can change it.
package DeclarationPhase declarationPhase(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex module_,
    in uint position,
) {
    const place = elaboration.analysisPlace;
    const scope_ = elaboration.scopeOf(module_);
    const start = scope_.source.placeInFile(position);
    if (place.module_.isNone)
        return DeclarationPhase.earlier;
    if (place.module_ == module_)
        return start < place.position
            ? DeclarationPhase.earlier
            : DeclarationPhase.later;
    if (place.completed(module_))
        return DeclarationPhase.earlier;
    const progress = progressAtUse(elaboration);
    if (progress !is null) {
        const reached = module_ in progress._places;
        if (reached !is null && start < reached._position)
            return DeclarationPhase.earlier;
        if (progress._places[place.module_]._isUncertain
                || (reached !is null && reached._isUncertain))
            return DeclarationPhase.uncertain;
        return DeclarationPhase.later;
    }
    if (elaboration.isRoot(place.module_)
            && !canImport(elaboration, module_, place.module_)
            && isImportedAt(elaboration, place, module_))
        return DeclarationPhase.earlier;
    return DeclarationPhase.uncertain;
}


// DMD analyses an unentered module when an expression names it. It leaves an
// active module at its current position. The result is true when this step
// reports a diagnostic.
package bool analyseImportedModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex module_,
) {
    const place = elaboration.analysisPlace;
    if (place.module_.isNone || place.completed(module_))
        return false;
    // `auto`: the module can advance the first pass.
    auto progress = progressAtUse(elaboration, ReadOrder.atImport);
    bool hasDiagnostic;
    if (progress !is null
            && !progress._places[elaboration.analysisPlace.module_]._isUncertain)
        advanceModule(elaboration, *progress, module_, AnalysisPlace.init, hasDiagnostic);
    return hasDiagnostic;
}


// The root declaration check reads the bound name at the import, when DMD has
// analysed its target. The check already owns the positions of the roots.
package void applyingSelectiveImport(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex module_,
) {
    // `auto`: the duration of the lookup gives it a target.
    auto place = elaboration.analysisPlace;
    place.progress = new AnalysisProgress;
    place.progress._places[place.module_] =
        AnalysisProgress.ModulePlace(place.position);
    place.progress._places[module_] =
        AnalysisProgress.ModulePlace(AnalysisProgress.endOfModule);
    elaboration.analysisPlace = place;
}


// The place of a use can be known before Fused reads the use. Reconstruct the
// first pass to that place with the same rules used for an import.
package AnalysisProgress* progressAtUse(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ReadOrder read = ReadOrder.atName,
) {
    const place = elaboration.analysisPlace;
    if (place.progress !is null && place.module_ in place.progress._places)
        return elaboration.analysisPlace.progress;
    if (read == ReadOrder.atName && elaboration.isRoot(place.module_))
        return null;
    // `auto`: the first pass changes it.
    auto progress = new AnalysisProgress;
    progress._places[elaboration.objectModule] =
        AnalysisProgress.ModulePlace(AnalysisProgress.endOfModule);
    foreach (root; elaboration.roots) {
        // Diagnostics belong to the earlier use that caused them.
        bool hasDiagnostic;
        final switch (advanceModule(elaboration, *progress, root, place, hasDiagnostic))
                with (Advance) {
            case atUse:
                elaboration.analysisPlace =
                    AnalysisPlace(place.module_, place.position, progress);
                return progress;
            case uncertain:
                // A later event cannot undo an import already analysed.
                progress.markUncertain(place.module_);
                elaboration.analysisPlace =
                    AnalysisPlace(place.module_, place.position, progress);
                return progress;
            case complete:
                break;
        }
    }
    return null;
}


private enum ReadOrder {
    atName,
    atImport,
}

private enum Advance {
    complete,
    atUse,
    uncertain,
}


// Follows a module to its end or to the use, which can be in a module that it
// imports. Each of the three ranges is in the order of the source.
private Advance advanceModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    ref AnalysisProgress progress,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex module_,
    in AnalysisPlace use,
    ref bool hasDiagnostic,
) {
    import snakebite.frontends.rules.names:
        analyseSelectiveImport, ConditionRead, isActive;
    import snakebite.frontends.syntax.representation: Condition;
    import std.algorithm.comparison: min;

    if (module_ in progress._places)
        return Advance.complete;
    progress._places[module_] = AnalysisProgress.ModulePlace.init;
    const scope_ = elaboration.scopeOf(module_);
    Advance stopAdvancing() {
        progress.markUncertain(module_);
        return Advance.uncertain;
    }
    if (scope_.hasHiddenNames)
        return stopAdvancing;
    // `auto`: the saved first pass can remain active.
    auto saved = elaboration.analysisPlace;
    scope(exit) elaboration.analysisPlace = saved;
    const hasUse = module_ == use.module_;
    const end = hasUse ? use.position : AnalysisProgress.endOfModule;
    // `auto`: each range advances through the declarations of one kind.
    auto declarations = scope_.declarationIndices;
    auto conditions = scope_.conditionIndices;
    auto imports = scope_.importIndices;
    while (true) {
        const nextDeclaration = declarations.empty
            ? end
            : scope_.source.placeInFile(scope_.declaration(declarations.front).start);
        const nextCondition = conditions.empty
            ? end
            : scope_.condition(conditions.front).start;
        const nextImport = imports.empty
            ? end
            : scope_.source.placeInFile(scope_.import_(imports.front).start);
        const next = min(end, nextDeclaration, nextCondition, nextImport);
        const atInsertion = next != progress._places[module_]._position;
        progress._places[module_]._position = next;
        if (next == end)
            return hasUse ? Advance.atUse : Advance.complete;
        elaboration.analysisPlace = AnalysisPlace(module_, next, &progress);
        if (next == nextCondition) {
            const index = conditions.front;
            conditions.popFront;
            const item = scope_.condition(index);
            if (item.isElse)
                continue;
            const taken =
                isActive(elaboration, scope_, index, ConditionRead.declaration);
            const hasElse = !conditions.empty
                && scope_.condition(conditions.front).isElse
                && scope_.condition(conditions.front).start == item.start;
            const other = hasElse ? conditions.front : ConditionIndex.init;
            if (hasElse
                    && scope_.condition(index).state != Condition.State.unknown)
                elaboration.setState(
                    module_,
                    other,
                    taken ? Condition.State.left : Condition.State.taken,
                );
            const inserted = taken ? index : other;
            if (!inserted.isNone && addsMember(scope_, inserted))
                progress.clearSearch(module_);
        } else if (next == nextImport) {
            const index = imports.front;
            imports.popFront;
            const item = scope_.import_(index);
            if (item.isLocal || !isActive(elaboration, scope_, item.condition))
                continue;
            if (atInsertion && scope_.source.isMixed(item.start))
                progress.clearSearch(module_);
            const imported = elaboration.moduleAt(
                elaboration.pathOf(module_, index),
            );
            if (imported.isNone)
                return stopAdvancing;
            const advanced =
                advanceModule(elaboration, progress, imported, use, hasDiagnostic);
            final switch (advanced) with (Advance) {
                case complete:
                    if (item.isSelective) {
                        const reported = analyseSelectiveImport(
                            elaboration, scope_, index, imported,
                        );
                        hasDiagnostic = hasDiagnostic || reported;
                    }
                    break;
                case atUse:
                    return atUse;
                case uncertain:
                    if (item.isSelective)
                        analyseSelectiveImport(elaboration, scope_, index, ModuleIndex.init);
                    return stopAdvancing;
            }
        } else {
            const index = declarations.front;
            declarations.popFront;
            const item = scope_.declaration(index);
            if (item.isLocal || !item.import_.isNone
                    || !isActive(elaboration, scope_, item.condition))
                continue;
            if (atInsertion && scope_.source.isMixed(item.start))
                progress.clearSearch(module_);
            if (!advanceDeclaration(elaboration, scope_, index))
                return stopAdvancing;
        }
    }
}


// A branch adds its own declarations. A nested conditional adds its
// declarations when DMD reaches that condition.
private bool addsMember(
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in ConditionIndex index,
) @safe {
    return scope_.declarationIndices.any!(declaration =>
            !scope_.declaration(declaration).isLocal
            && scope_.declaration(declaration).condition == index)
        || scope_.importIndices.any!(import_ =>
            !scope_.import_(import_).isLocal
            && scope_.import_(import_).condition == index);
}


// An imported alias gets its protection in the first pass, but DMD does not
// resolve it until a use. An initializer of a manifest constant runs now.
private bool advanceDeclaration(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".DeclarationIndex index,
) {
    import snakebite.frontends.rules.names: moduleMeaningAt, NameRead;
    import snakebite.frontends.rules.variables:
        isInitialReadLater, isValidVariable;
    import snakebite.frontends.syntax.representation: Node;

    const item = scope_.declaration(index);
    if (!item.group.isNone)
        return false;
    elaboration.demandDeclaration(scope_.module_, index);
    const node = scope_.declaration(index).node;
    if (!scope_.attributesOf(node).isNone)
        return false;
    const kind = scope_.node(node).kind;
    if (kind == Node.Kind.alias_ && !elaboration.isRoot(scope_.module_))
        return true;
    if (!canDemandModule(elaboration, scope_, index))
        return true;
    if (kind != Node.Kind.enumConstant && kind != Node.Kind.staticVariable)
        return false;
    const site = DeclarationSite(scope_.module_, index);
    if (elaboration.analysisPlace.progress.analysedEarly(site))
        return true;
    elaboration.analysisPlace.progress.noteAnalysis(site);
    const meaning = moduleMeaningAt(
        elaboration, scope_, item.name, item.start, NameRead.analyse,
    );
    if (!meaning.isVariable)
        return meaning.isValid;
    const variable = elaboration.variableAt(meaning.variable);
    return isInitialReadLater(elaboration, variable)
        || isValidVariable(elaboration, meaning.variable);
}


// Whether the first pass can need another declaration.
private bool canDemandModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".DeclarationIndex index,
) {
    import snakebite.frontends.syntax.representation:
        AggregateParts, EnumConstantParts, Node, ParameterParts,
        StaticVariableParts, Template,
        TemplateParameterParts;
    import snakebite.frontends.rules.declarations: templateOf;

    if (!scope_.declaration(index).group.isNone)
        return true;
    elaboration.demandDeclaration(scope_.module_, index);
    const node = scope_.declaration(index).node;
    if (!scope_.attributesOf(node).isNone)
        return true;
    const kind = scope_.node(node).kind;
    if (kind == Node.Kind.template_) {
        const index_ = templateOf(scope_, node);
        const header = scope_.template_(index_);
        if (header.form == Template.Form.function_) {
            if (!isBuiltInType(scope_, header.type))
                return true;
            return scope_.calledWith(index_).any!((parameter) {
                const parts = scope_.parts!ParameterParts(parameter);
                return !isBuiltInType(scope_, parts.type)
                    || !scope_.isAbsent(parts.default_)
                    || !scope_.attributesOf(parameter).isNone;
            });
        }
        if (header.form != Template.Form.constant
                || !scope_.isAbsent(header.type)
                || !scope_.isAbsent(header.constraint))
            return true;
        foreach (parameter; scope_.parametersOf(index_)) {
            const parts = scope_.parts!TemplateParameterParts(parameter);
            if (!scope_.isAbsent(parts.type)
                    || !scope_.isAbsent(parts.specialisation)
                    || !scope_.isAbsent(parts.default_))
                return true;
        }
        return false;
    }
    if (kind == Node.Kind.aggregate) {
        const parts = scope_.parts!AggregateParts(node);
        return scope_.node(parts.keyword).kind == Node.Kind.bases
            || (!scope_.isAbsent(parts.members)
                && !scope_.children(parts.members).empty);
    }
    if (kind == Node.Kind.staticVariable) {
        const parts = scope_.parts!StaticVariableParts(node);
        return scope_.node(parts.type).kind != Node.Kind.basicType
            || !scope_.isAbsent(parts.initializer);
    }
    if (kind != Node.Kind.enumConstant)
        return true;
    const parts = scope_.parts!EnumConstantParts(node);
    if (scope_.isAbsent(parts.value))
        return true;
    const value = scope_.node(parts.value).kind;
    const hasLiteral = value == Node.Kind.boolean || value == Node.Kind.integer
        || value == Node.Kind.floating_ || value == Node.Kind.string_
        || value == Node.Kind.null_;
    return !hasLiteral || !scope_.isAbsent(parts.type);
}


// Types whose text needs no name lookup or compile-time evaluation.
private bool isBuiltInType(
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
) @safe {
    import snakebite.frontends.syntax.representation: Node;

    const kind = scope_.node(node).kind;
    if (kind == Node.Kind.basicType)
        return true;
    return (kind == Node.Kind.pointer || kind == Node.Kind.qualified)
        && isBuiltInType(scope_, scope_.firstChild(node));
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
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in NameUse use,
    in imported!"snakebite.frontends.syntax.numbers".ConditionIndex condition,
) {
    if (condition.isNone || use.module_.isNone
            || elaboration.analysisPlace.completed(scope_.module_)
            || elaboration.isRoot(scope_.module_)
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
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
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


// Whether the imports that the rules have read lead from `from` to `wanted`.
package bool canImport(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex from,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex wanted,
) {
    bool[ModuleIndex] searched;
    return canImport(elaboration, from, wanted, searched);
}


// `searched` has the modules that need no other search.
private bool canImport(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex from,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex wanted,
    ref bool[imported!"snakebite.frontends.syntax.numbers".ModuleIndex] searched,
) {
    if (from.isNone || from in searched)
        return false;
    searched[from] = true;
    const scope_ = elaboration.scopeOf(from);
    foreach (index; scope_.importIndices) {
        if (scope_.import_(index).isLocal)
            continue;
        const path = elaboration.pathOf(from, index);
        const imported = elaboration.loadedModule(path);
        if (!imported.isNone && (imported == wanted
                || canImport(elaboration, imported, wanted, searched)))
            return true;
    }
    return false;
}
