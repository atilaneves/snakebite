module snakebite.frontends.rules.analysisorder;


private:


import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.evaluation: PreparedEvaluation;
import snakebite.frontends.rules.importedmodules: isAdded, OnlyPublic;
import snakebite.frontends.rules.meanings: VariableIndex;
import snakebite.frontends.rules.names: Found;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, DeclarationIndex, IdentifierNumber, ImportIndex, ModuleIndex,
    NodeIndex;
import std.algorithm.searching: any;
import std.typecons: Nullable;
import std.sumtype: SumType;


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
    private bool _checksRoots;
    // The byte reached even if the next event cannot be analysed.
    private ModulePlace[ModuleIndex] _places;
    private DeclarationEffects[DeclarationSite] _early;
    private Search[ModuleIndex] _searches;
    private SumType!(VariableIndex, DeclarationSite)[] _laterInitializers;

    private struct DeclarationEffects {
        private Nullable!Found _resolvedTarget;
        private bool _hasAccessDiagnostic;
        private PreparedEvaluation* _prepared;
    }

    private struct ModulePlace {
        // The byte of the source, including the text of a mixin.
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

    package bool checksRoots() const @safe @nogc nothrow pure {
        return _checksRoots;
    }

    package void deferInitializer(in VariableIndex index) {
        _laterInitializers ~= typeof(_laterInitializers[0])(index);
    }

    package void deferInitializer(in DeclarationSite site, PreparedEvaluation* prepared) {
        noteAnalysis(site);
        _early[site]._prepared = prepared;
        _laterInitializers ~= typeof(_laterInitializers[0])(site);
    }

    package PreparedEvaluation* takeInitializer(in DeclarationSite site) {
        import std.algorithm.mutation: move;

        // `auto`: the caller is the only one that will run this initializer.
        auto effects = site in _early;
        return effects is null ? null : effects._prepared.move;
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

    package Nullable!Found resolvedTarget(in DeclarationSite site) const {
        const target = site in _early;
        return target is null ? Nullable!Found.init : target._resolvedTarget;
    }

    package void noteResolvedTarget(in DeclarationSite site, in Found target) {
        noteAnalysis(site);
        _early[site]._resolvedTarget = Nullable!Found(target);
    }

    package void clearResolvedTarget(in DeclarationSite site) {
        _early[site]._resolvedTarget.nullify;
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
    // An unresolved selection can keep its declaration for a later demand.
    package bool isSelection;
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
    in bool isSelection = false,
) {
    const place = elaboration.analysisPlace;
    const scope_ = elaboration.scopeOf(module_);
    if (place.module_.isNone)
        return DeclarationPhase.earlier;
    if (place.completed(module_))
        return DeclarationPhase.earlier;
    if (place.module_ == module_) {
        const reached = place.progress is null ? null : module_ in place.progress._places;
        const isEarlier = reached is null
            ? scope_.source.placeInFile(position) < place.position
            : isBefore(scope_, position, reached._position);
        return isEarlier ? DeclarationPhase.earlier : DeclarationPhase.later;
    }
    const progress = progressAtUse(elaboration);
    if (progress !is null) {
        const reached = module_ in progress._places;
        if (reached !is null && isBefore(scope_, position, reached._position))
            return DeclarationPhase.earlier;
        if (progress._places[place.module_]._isUncertain
                || (reached !is null && reached._isUncertain))
            return DeclarationPhase.uncertain;
        if (isSelection && reached is null) {
            // An import after an untraced event may have already run.
            foreach (importer, past; progress._places)
                if (past._isUncertain
                        && canImport(elaboration, importer, module_))
                    return DeclarationPhase.uncertain;
        }
        return DeclarationPhase.later;
    }
    if (elaboration.isRoot(place.module_)
            && !canImport(elaboration, module_, place.module_)
            && isImportedAt(elaboration, place, module_))
        return DeclarationPhase.earlier;
    return DeclarationPhase.uncertain;
}


// An expression can reach an import whose first pass this cursor did not
// follow. A selection must keep the alias for demand if that can matter.
package bool hasUntracedImports(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex module_,
) {
    const progress = elaboration.analysisPlace.progress;
    if (progress is null)
        return false;
    const reached = module_ in progress._places;
    if (reached is null || reached._isUncertain)
        return true;
    foreach (imported, place; progress._places)
        if (place._isUncertain && canImport(elaboration, module_, imported))
            return true;
    return false;
}


private bool isBefore(
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in uint one,
    in uint other,
) @safe nothrow pure {
    const source = scope_.source;
    return source.isMixed(one) || source.isMixed(other)
        ? source.isBefore(one, other)
        : one < other;
}


// Checks the root declarations in the same order that an early lookup uses.
package bool checkDeclarations(Lookup, Roots)(
    ref Elaboration!Lookup elaboration,
    Roots roots,
) {
    import snakebite.frontends.rules.names: finishDeferredConstant;
    import snakebite.frontends.rules.variables: isValidVariable;
    import std.sumtype: match;

    // `auto`: each declaration can advance the pass.
    auto progress = new AnalysisProgress;
    progress._checksRoots = true;
    progress._places[elaboration.objectModule] =
        AnalysisProgress.ModulePlace(AnalysisProgress.endOfModule);
    foreach (root; roots) {
        bool hasDiagnostic;
        const result = advanceModule(
            elaboration, *progress, root, AnalysisPlace.init, hasDiagnostic,
        );
        if (result == Advance.invalid || hasDiagnostic)
            return false;
    }
    // Function bodies still use the aliases resolved by the first pass.
    elaboration.analysisPlace = AnalysisPlace(ModuleIndex.init, 0, progress);
    foreach (index; progress._laterInitializers)
        if (!index.match!(
            (in VariableIndex variable) => isValidVariable(elaboration, variable),
            (in DeclarationSite site) => finishDeferredConstant(elaboration, site),
        ))
            return false;
    return true;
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
    auto progress = progressAtUse(elaboration);
    bool hasDiagnostic;
    if (progress is null)
        return false;
    const active = elaboration.analysisPlace.module_;
    if (progress._places[active]._isUncertain)
        return false;
    const result = advanceModule(
        elaboration, *progress, module_, AnalysisPlace.init, hasDiagnostic,
    );
    return result == Advance.invalid || hasDiagnostic;
}


// A library declaration can be needed after DMD would have read it. Follow the
// same pass to the earlier use when the current state cannot answer for it.
package AnalysisProgress* progressAtUse(Lookup)(
    ref Elaboration!Lookup elaboration,
) {
    const place = elaboration.analysisPlace;
    if (place.progress !is null && place.module_ in place.progress._places)
        return elaboration.analysisPlace.progress;
    if (place.module_.isNone || elaboration.isRoot(place.module_))
        return null;
    // `auto`: the first pass changes it.
    auto progress = new AnalysisProgress;
    progress._places[elaboration.objectModule] =
        AnalysisProgress.ModulePlace(AnalysisProgress.endOfModule);
    foreach (root; elaboration.roots) {
        // Diagnostics belong to the earlier use that caused them.
        bool hasDiagnostic;
        const result = advanceModule(elaboration, *progress, root, place, hasDiagnostic);
        final switch (result) with (Advance) {
            case atUse:
                elaboration.analysisPlace =
                    AnalysisPlace(place.module_, place.position, progress);
                return progress;
            case uncertain, invalid:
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


private enum Advance {
    complete,
    atUse,
    uncertain,
    invalid,
}


// Follows a module to its end or to the use, which can be in a module that it
// imports. A root also checks the declarations that no use demands.
private Advance advanceModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    ref AnalysisProgress progress,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex module_,
    in AnalysisPlace use,
    ref bool hasDiagnostic,
) {
    import snakebite.frontends.rules.checks: hasConflict;
    import snakebite.frontends.syntax.representation: Extent;

    if (module_ in progress._places)
        return Advance.complete;
    progress._places[module_] = AnalysisProgress.ModulePlace.init;
    const scope_ = elaboration.scopeOf(module_);
    const checksRoot = progress._checksRoots && elaboration.isRoot(module_);
    if (scope_.hasHiddenNames && !checksRoot) {
        progress.markUncertain(module_);
        return Advance.uncertain;
    }
    // `auto`: the earlier pass must keep mutable progress when it resumes.
    auto saved = elaboration.analysisPlace;
    scope(exit) elaboration.analysisPlace = saved;
    elaboration.analysisPlace = AnalysisPlace.init;
    const canAdd = scope_.isWaiting;
    if (checksRoot && hasConflict(elaboration, scope_))
        return Advance.invalid;
    const block = elaboration.openBlock(scope_);
    const result = advanceDeclarations(
        elaboration,
        progress,
        scope_,
        Extent.init,
        use,
        hasDiagnostic,
        checksRoot,
    );
    if (result == Advance.complete) {
        progress._places[module_]._position = AnalysisProgress.endOfModule;
        elaboration.analysisPlace = AnalysisPlace.init;
        if (checksRoot && canAdd && hasConflict(elaboration, scope_))
            return Advance.invalid;
    } else if (result == Advance.uncertain)
        progress.markUncertain(module_);
    return result;
}


// Conditions and mixins enter the pass before the declarations they add.
private Advance advanceDeclarations(Lookup)(
    ref Elaboration!Lookup elaboration,
    ref AnalysisProgress progress,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.representation".Extent start,
    in AnalysisPlace use,
    ref bool hasDiagnostic,
    in bool checksRoot,
) {
    import snakebite.frontends.rules.attributes: isAttributeKnown;
    import snakebite.frontends.rules.checks: checkDeclaration, checkMixin, isRead;
    import snakebite.frontends.rules.names: isActive;
    import std.algorithm.comparison: min;

    const module_ = scope_.module_;
    const hasUse = module_ == use.module_;
    const end = AnalysisProgress.endOfModule;
    const extent = scope_.end;
    // `auto`: each range advances through the source.
    auto declarations = start.declarationsTo(extent);
    auto conditions = start.conditionsTo(extent);
    auto imports = start.importsTo(extent);
    auto attributes = start.attributesTo(extent);
    auto mixins = checksRoot
        ? mixinsIn(scope_, scope_.topLevelNodes(start, extent))
        : MixinEvent[].init;
    while (true) {
        if (!attributes.empty && scope_.attribute(attributes.front).node.isNone) {
            attributes.popFront;
            continue;
        }
        const nextDeclaration = declarations.empty
            ? end
            : scope_.declaration(declarations.front).start;
        const nextCondition = conditions.empty
            ? end
            : scope_.condition(conditions.front).start;
        const nextImport = imports.empty
            ? end
            : scope_.import_(imports.front).start;
        const nextAttribute = attributes.empty
            ? end
            : scope_.positionOf(scope_.attribute(attributes.front).node);
        const nextMixin = mixins.length == 0
            ? end
            : scope_.positionOf(mixins[0]._node);
        const next =
            min(nextDeclaration, nextCondition, nextImport, nextAttribute, nextMixin);
        if (next == end) {
            if (hasUse)
                progress._places[module_]._position = use.position;
            return hasUse ? Advance.atUse : Advance.complete;
        }
        const position = scope_.source.placeInFile(next);
        if (hasUse && position >= use.position) {
            progress._places[module_]._position = use.position;
            return Advance.atUse;
        }
        const previous = progress._places[module_]._position;
        const atInsertion = position != scope_.source.placeInFile(previous);
        progress._places[module_]._position = next;
        elaboration.analysisPlace = AnalysisPlace(module_, position, &progress);
        if (next == nextCondition) {
            const index = conditions.front;
            conditions.popFront;
            const item = scope_.condition(index);
            if (item.isElse || !isActive(elaboration, scope_, item.outer))
                continue;
            const other = !conditions.empty
                && scope_.condition(conditions.front).isElse
                && scope_.condition(conditions.front).start == item.start
                ? conditions.front
                : ConditionIndex.init;
            if (!advanceCondition(elaboration, scope_, index, other, checksRoot))
                return Advance.invalid;
        } else if (next == nextAttribute) {
            const attribute = scope_.attribute(attributes.front);
            attributes.popFront;
            if (!isRead(elaboration, scope_, attribute))
                continue;
            if (!checksRoot)
                return Advance.uncertain;
            if (!isAttributeKnown(elaboration, scope_, attribute.node))
                return Advance.invalid;
        } else if (next == nextMixin) {
            const mixin_ = mixins[0];
            mixins = mixins[1 .. $];
            if (!isActive(elaboration, scope_, mixin_._guard))
                continue;
            const added = checkMixin(elaboration, scope_, mixin_._node);
            if (added.isNull)
                return Advance.invalid;
            if (added.get == scope_.end)
                continue;
            progress.clearSearch(module_);
            const result = advanceDeclarations(
                elaboration,
                progress,
                scope_,
                added.get,
                use,
                hasDiagnostic,
                checksRoot,
            );
            if (result != Advance.complete)
                return result;
        } else if (next == nextImport) {
            const index = imports.front;
            imports.popFront;
            const item = scope_.import_(index);
            if (item.isLocal || !isActive(elaboration, scope_, item.condition))
                continue;
            if (atInsertion && scope_.source.isMixed(item.start))
                progress.clearSearch(module_);
            const result = advanceImport(
                elaboration,
                progress,
                scope_,
                index,
                use,
                hasDiagnostic,
                checksRoot,
            );
            if (result != Advance.complete)
                return result;
        } else {
            const index = declarations.front;
            declarations.popFront;
            const item = scope_.declaration(index);
            if (item.isLocal || !item.import_.isNone
                    || !isActive(elaboration, scope_, item.condition))
                continue;
            if (atInsertion && scope_.source.isMixed(item.start))
                progress.clearSearch(module_);
            if (checksRoot) {
                if (!checkDeclaration(elaboration, scope_, index))
                    return Advance.invalid;
            } else if (!advanceDeclaration(elaboration, scope_, index))
                return Advance.uncertain;
        }
    }
}


private struct MixinEvent {
    private NodeIndex _node;
    private ConditionIndex _guard;
}


// A mixin in a branch is read only after the condition selects the branch.
private MixinEvent[] mixinsIn(
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    imported!"snakebite.frontends.syntax.representation".Children nodes,
    in imported!"snakebite.frontends.syntax.numbers".ConditionIndex guard
        = ConditionIndex.init,
) @safe {
    import snakebite.frontends.syntax.representation: Node, StaticIfParts;

    MixinEvent[] result;
    foreach (node; nodes) {
        const kind = scope_.node(node).kind;
        if (kind == Node.Kind.staticIf) {
            const parts = scope_.parts!StaticIfParts(node);
            const first = scope_.conditionAt(node);
            const second = ConditionIndex(first.value + 1);
            result ~= mixinsIn(scope_, scope_.children(parts.body_), first);
            if (!scope_.isAbsent(parts.else_))
                result ~= mixinsIn(scope_, scope_.children(parts.else_), second);
        } else if (scope_.node(node).addsNames)
            result ~= MixinEvent(node, guard);
    }
    return result;
}


private bool advanceCondition(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".ConditionIndex first,
    in imported!"snakebite.frontends.syntax.numbers".ConditionIndex other,
    in bool checksRoot,
) {
    import snakebite.frontends.rules.checks: checkBranch;
    import snakebite.frontends.rules.names: ConditionRead, isActive;
    import snakebite.frontends.syntax.representation: Condition;

    const taken = isActive(elaboration, scope_, first, ConditionRead.declaration);
    if (!other.isNone)
        elaboration.setState(
            scope_.module_,
            other,
            taken ? Condition.State.left : Condition.State.taken,
        );
    const inserted = taken ? first : other;
    // `auto`: adding a member invalidates the module's last search.
    auto progress = elaboration.analysisPlace.progress;
    if (!inserted.isNone && addsMember(scope_, inserted))
        progress.clearSearch(scope_.module_);
    return !checksRoot || checkBranch(elaboration, scope_, first, inserted);
}


private Advance advanceImport(Lookup)(
    ref Elaboration!Lookup elaboration,
    ref AnalysisProgress progress,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".ImportIndex index,
    in AnalysisPlace use,
    ref bool hasDiagnostic,
    in bool checksRoot,
) {
    import snakebite.frontends.rules.names: analyseSelectiveImport;

    const imported = elaboration.moduleAt(elaboration.pathOf(scope_.module_, index));
    if (imported.isNone)
        return checksRoot ? Advance.invalid : Advance.uncertain;
    const result = advanceModule(elaboration, progress, imported, use, hasDiagnostic);
    const isSelective = scope_.import_(index).isSelective;
    final switch (result) with (Advance) {
        case uncertain:
            if (!checksRoot) {
                if (isSelective)
                    analyseSelectiveImport(elaboration, scope_, index, ModuleIndex.init);
                return result;
            }
            // The import returned from the module. Its own declarations have
            // been reached, even when we cannot follow all of its effects.
            progress._places[imported]._position = AnalysisProgress.endOfModule;
            goto case complete;
        case complete:
            if (isSelective) {
                const reported =
                    analyseSelectiveImport(elaboration, scope_, index, imported);
                hasDiagnostic = hasDiagnostic || reported;
            }
            return Advance.complete;
        case atUse, invalid:
            return result;
    }
}


// A branch adds its own declarations. A nested conditional adds its
// declarations when DMD reaches that condition.
private bool addsMember(
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".ConditionIndex index,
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
    if (!canDemandModule(scope_, node))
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
private bool canDemandModule(
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
) @safe {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.syntax.representation:
        AggregateParts, EnumConstantParts, FieldParts, Node, StaticVariableParts;
    import std.conv: text;

    const kind = scope_.node(node).kind;
    final switch (kind) with (Node.Kind) {
        case template_:
            return headerCanDemandModule(scope_, node);
        case aggregate: {
            const parts = scope_.parts!AggregateParts(node);
            return scope_.node(parts.keyword).kind == Node.Kind.bases
                || (!scope_.isAbsent(parts.members)
                    && scope_.children(parts.members).any!((member) {
                        if (scope_.node(member).kind != Node.Kind.field
                                || !scope_.attributesOf(member).isNone)
                            return true;
                        const field = scope_.parts!FieldParts(member);
                        return !isBuiltInType(scope_, field.type)
                            || !scope_.isAbsent(field.initializer);
                    }));
        }
        case staticVariable: {
            const parts = scope_.parts!StaticVariableParts(node);
            return scope_.node(parts.type).kind != Node.Kind.basicType
                || !scope_.isAbsent(parts.initializer);
        }
        case enumConstant: {
            const parts = scope_.parts!EnumConstantParts(node);
            if (scope_.isAbsent(parts.value))
                return true;
            const value = scope_.node(parts.value).kind;
            const hasLiteral = value == Node.Kind.boolean || value == Node.Kind.integer
                || value == Node.Kind.floating_ || value == Node.Kind.string_
                || value == Node.Kind.null_;
            return !hasLiteral || !scope_.isAbsent(parts.type);
        }
        case alias_, enumType, templateMixin, missing:
            return true;
        case basicType, name, parameter, integer, boolean, absent, break_,
                continue_, breakTo, continueTo, goto_, gotoDefault, slot,
                plainName, null_, floating_, string_, dollar, obsoleteType,
                typeKeyword, templateRecord, importedName, functionLiteral,
                foreachForm, variableRecord, variable, uninitialized, compound,
                expression, if_, while_, do_, for_, switch_, finalSwitch, case_,
                caseRange, default_, gotoCase, label, foreach_, return_, throw_,
                comma, assign, with_, conditional, andAnd, orOr, binary, unary,
                not, prefixStep, postfixStep, cast_, call, addressOf, dereference,
                moduleScope, dot, instance, index, slice, arrayLiteral, qualified,
                pointer, functionType, parameterType, namedArgument, typeof_,
                vector, is_, traits, enumMember, bases, super_, new_, typeid_,
                successor, field, templateParameter, aliasAssign, staticIf,
                staticForeach, staticAssert, assert_, attribute, fullImport,
                message, lateName, mixedPart, expansion, fileName, lineNumber,
                scopeGuard, tryFinally:
            internalFailure(text(kind, " is not a declaration of a module"));
    }
}


// DMD can need a name in a signature before it reads a function body, or in
// a template parameter before it instantiates the template.
private bool headerCanDemandModule(
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
) @safe {
    import snakebite.frontends.rules.declarations: templateOf;
    import snakebite.frontends.syntax.representation:
        ParameterParts, Template, TemplateParameterParts;

    const index = templateOf(scope_, node);
    const header = scope_.template_(index);
    final switch (header.form) with (Template.Form) {
        case function_:
            if (!scope_.isAbsent(header.type)
                    && !isBuiltInType(scope_, header.type))
                return true;
            return scope_.calledWith(index).any!((parameter) {
                const parts = scope_.parts!ParameterParts(parameter);
                return !isBuiltInType(scope_, parts.type)
                    || !scope_.isAbsent(parts.default_)
                    || !scope_.attributesOf(parameter).isNone;
            });
        case block, functionTemplate, literal, constant, alias_, struct_,
                union_, class_, interface_, mixinTemplate:
            // The default, the constraint and the declaration inside the
            // template are read when DMD needs an instance.
            return scope_.parametersOf(index).any!((parameter) {
                const parts = scope_.parts!TemplateParameterParts(parameter);
                return !scope_.isAbsent(parts.specialisation)
                    || (!scope_.isAbsent(parts.type)
                        && !isBuiltInType(scope_, parts.type));
            });
        case mixedStatements, mixedDeclarations, members, classMembers:
            return true;
    }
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
