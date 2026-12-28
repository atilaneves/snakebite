module snakebite.frontends.rules.analysisorder;


private:


import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.importedmodules: isAdded;
import snakebite.frontends.syntax.numbers:
    DeclarationIndex, ImportIndex, ModuleIndex;
import std.algorithm.searching: any, canFind;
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
    // Modules that a qualified or selective lookup has made dmd analyse at
    // this place, including for another lookup in the same expression.
    package const(ModuleIndex)[] completedImports;

    package bool completed(in ModuleIndex module_) const
        @safe @nogc nothrow pure
    {
        return completedImports.canFind(module_);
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
    if (place.completedImports.any!isIn || isIn(elaboration.objectModule))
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
    if (elaboration.isRoot(place.module_))
        return !canImport(elaboration, module_, place.module_)
            && isImportedAt(elaboration, place, module_)
            ? DeclarationPhase.earlier
            : DeclarationPhase.uncertain;
    return phaseAtUse(elaboration, place, module_, Nullable!uint(start));
}


// Whether a qualified use can finish analysing `module_`: dmd leaves a
// module alone when the first pass is already in it.
package bool completesAtUse(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex module_,
) {
    const place = elaboration.analysisPlace;
    return !place.module_.isNone && place.module_ != module_
        && !place.completed(module_)
        && phaseAtUse(elaboration, place, module_, Nullable!uint.init)
            == DeclarationPhase.earlier;
}


// Follow the first pass from the first root to the use. For a declaration,
// report whether the pass has reached its position. For a qualified lookup,
// report whether it can see the completed module.
private DeclarationPhase phaseAtUse(Lookup)(
    ref Elaboration!Lookup elaboration,
    in AnalysisPlace place,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex wanted,
    in Nullable!uint declarationPosition,
) {
    // `auto`: visiting the import of the declaration's module can change it.
    auto phase = DeclarationPhase.later;
    bool[ModuleIndex] entered;
    bool visit(in ModuleIndex module_) {
        if (module_ in entered)
            return false;
        entered[module_] = true;
        const scope_ = elaboration.scopeOf(module_);
        const hasUse = module_ == place.module_;
        const limit = hasUse ? place.position : uint.max;
        const demand = firstDemand(elaboration, scope_, limit);
        void advance(in uint until) {
            if (!declarationPosition.isNull && module_ == wanted
                    && declarationPosition.get < until
                    && declarationPosition.get < demand)
                phase = DeclarationPhase.earlier;
            else if (demand < until)
                phase = DeclarationPhase.uncertain;
        }
        foreach (index; scope_.importIndices) {
            const import_ = scope_.import_(index);
            const start = scope_.source.placeInFile(import_.start);
            if (import_.isLocal || start >= limit)
                continue;
            advance(start);
            if (phase != DeclarationPhase.later)
                return true;
            if (isAdded(scope_, import_)) {
                phase = DeclarationPhase.uncertain;
                return true;
            }
            const path = elaboration.pathOf(module_, index);
            const imported = elaboration.moduleAt(path);
            if (imported.isNone) {
                phase = DeclarationPhase.uncertain;
                return true;
            }
            if (visit(imported))
                return true;
        }
        advance(limit);
        if (declarationPosition.isNull && phase == DeclarationPhase.later) {
            if ((!hasUse && module_ == wanted)
                    || (hasUse && wanted !in entered))
                phase = DeclarationPhase.earlier;
        }
        return hasUse || phase != DeclarationPhase.later;
    }

    if (place.completedImports.length != 0 || wanted == elaboration.objectModule)
        return DeclarationPhase.uncertain;
    entered[elaboration.objectModule] = true;
    foreach (root; elaboration.roots)
        if (visit(root))
            return phase;
    return DeclarationPhase.uncertain;
}


// A declaration can ask for something from an import that follows it.
private uint firstDemand(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    uint first,
) {
    import std.algorithm.comparison: min;
    import snakebite.frontends.syntax.representation: Node;

    if (scope_.hasHiddenNames)
        return uint.min;
    foreach (index; scope_.conditionIndices) {
        const start = scope_.condition(index).start;
        if (start >= first)
            continue;
        elaboration.demandCondition(scope_.module_, index);
        if (scope_.node(scope_.condition(index).node).kind != Node.Kind.boolean)
            first = min(first, start);
    }
    foreach (index; scope_.declarationIndices) {
        const declaration = scope_.declaration(index);
        const start = scope_.source.placeInFile(declaration.start);
        if (start < first && !declaration.isLocal && declaration.import_.isNone
                && canDemandModule(elaboration, scope_, index))
            first = start;
    }
    return first;
}


// A literal of a built-in type requires no name lookup or compile-time call.
private bool canDemandModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".DeclarationIndex index,
) {
    import snakebite.frontends.syntax.representation:
        EnumConstantParts, Node, StaticVariableParts, Template,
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
