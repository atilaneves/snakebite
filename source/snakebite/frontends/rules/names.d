module snakebite.frontends.rules.names;


private:


import snakebite.frontends.rules.analysisorder:
    analyseImportedModule, checkIsAdded,
    checkIsAnalysed, checkIsReached, DeclarationPhase, declarationPhase,
    DeclarationSite, NameUse, progressAtUse, stopAtHidden;
import snakebite.frontends.rules.elaboration:
    Elaboration, orderOfAnalysis, Scope, SelectionRead;
import snakebite.frontends.rules.importedmodules: OnlyPublic;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning;
import snakebite.frontends.rules.modulepaths: ModulePath;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, DeclarationIndex, IdentifierNumber, ImportIndex, MemberSlot,
    ModuleIndex, NameIndex, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Condition, Declaration, Node, SlotUse, Template, TemplateName,
    Visibility;
import snakebite.language.call.druntimehook: ObjectMember;
import std.typecons: Nullable, nullable;


// What the slot that the node `node` uses means.
package Meaning slotMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const use = scope_.node(node).slotUse;
    const meaning = elaboration.meaningOfUse(scope_, use);
    if (meaning.isValid)
        return meaning;
    if (meaning == Meaning.inProgress)
        scope_.notImplemented(node, orderOfAnalysis);
    // Something asked for a template of a struct after the function around it.
    if (meaning == Meaning.ended)
        scope_.notImplemented(node, variableInStruct);
    return meaning == Meaning.unset
        ? laterMeaning(elaboration, scope_, use, node)
        : meaning;
}


private enum variableInStruct = "a variable of a function in a struct";


// Whether a struct is between the instance of `scope_` and `outer`, an instance
// around it.
package bool isInStruct(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in InstanceIndex outer,
) {
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex instance = scope_.instance;
    for (; instance != outer; instance = elaboration.instance(instance).outer)
        if (elaboration.templateOf(instance).hasMembers)
            return true;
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
    // The rules that call it for each node stay small without its code.
    pragma(inline, false);

    import snakebite.frontends.rules.declarations: demandMember;

    const owner = elaboration.ownerOf(scope_, use);
    const member =
        demandMember(elaboration, elaboration.scopeOf(owner), use.slot);
    if (member != Meaning.unset)
        return member;

    return meaningOutside(elaboration, scope_, owner, node);
}


// What the name at `node` means, which a mixin can declare.
package Meaning lateMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    // The rules that call it for each node stay small without its code.
    pragma(inline, false);

    return meaningOutside(elaboration, scope_, scope_.instance, node);
}


// What the name that `node` uses means in the first instance that has it, from
// `innermost` on to the outside, or in the module.
private Meaning meaningOutside(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in InstanceIndex innermost,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.laternames: localTemplateName;

    const name = scope_.node(node).name;
    const identifier = scope_.identifierOf(name);
    // `auto`: it goes out.
    auto place = UsePlace(innermost, scope_.module_, scope_.positionOf(node));
    InstanceIndex inner;
    while (!place.instance.isNone) {
        const outer = elaboration.scopeOf(place.instance);
        const position = place.positionIn(elaboration);
        if (!inner.isNone) {
            const later =
                localTemplateName(elaboration, outer, inner, identifier);
            if (later == Meaning.ended)
                scope_.notImplemented(node, variableInStruct);
            if (later != Meaning.unset)
                return later;
        }
        const ownUse = outer.instance == scope_.instance ? node : NodeIndex.init;
        const meaning = meaningAround(
            elaboration,
            outer,
            identifier,
            position,
            (in Meaning candidate) =>
                isReadLater(elaboration, scope_, node, innermost, outer)
                || isVisibleInOrder(
                    elaboration,
                    outer,
                    identifier,
                    position,
                    candidate,
                    ownUse,
                ),
        );
        if (meaning != Meaning.unset) {
            if (elaboration.templateOf(place.instance).hasMembers)
                checkHeaders(elaboration, scope_, node, innermost, outer);
            return meaning;
        }
        if (elaboration.templateOf(place.instance).form
                == Template.Form.classMembers) {
            const inherited = memberOfBase(
                elaboration,
                scope_,
                node,
                place.instance,
                identifier,
            );
            if (inherited != Meaning.unset)
                return inherited;
        }
        noteMissing(elaboration, outer, identifier);
        inner = place.instance;
        const definition = place.goOut(elaboration);
        if (definition.isNone)
            continue;
        const parameter = parameterAround(elaboration, definition, identifier);
        if (parameter != Meaning.unset)
            return parameter;
    }
    const meaning = place.module_ == scope_.module_
        ? outerMeaningAt(elaboration, scope_, name, place.position)
        : outerMeaningAt(
            elaboration,
            elaboration.scopeOf(place.module_),
            elaboration.nameIn(place.module_, identifier),
            place.position,
        );
    if (!meaning.isValid)
        stopAtLaterName(elaboration, scope_, scope_.positionOf(node));
    return meaning;
}


// What the name `identifier`, which `node` uses, means as a member of the base
// classes of the class with the members `members`, or `Meaning.unset`.
private Meaning memberOfBase(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in InstanceIndex members,
    in IdentifierNumber identifier,
) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.classes: baseOf;

    const type = elaboration.instance(members).result.type;
    if (elaboration.kindOf(type) != TypeTable.Kind.class_)
        return Meaning.unset;
    const base = baseOf(elaboration, type);
    return base.isNull
        ? Meaning.unset
        : memberOf(elaboration, base.get, identifier, scope_, node);
}


// The place of the use of a name for one of the instances around it.
private struct UsePlace {
    // None for the module.
    private InstanceIndex instance;
    // The module of the text of the place: a mixin can be in another module
    // than its template.
    private ModuleIndex module_;
    // The byte of the use, or of the text around it that is in the block of
    // the instance.
    private uint position;

    // The position in the text of the template of the instance.
    private uint positionIn(Lookup)(ref Elaboration!Lookup elaboration) const {
        const template_ = elaboration.instance(instance).template_;
        return elaboration.scopeOf(instance).placeIn(template_, position);
    }

    // Goes to the instance around this one. Returns the definition of the
    // mixin of a template that this one is, or none.
    private InstanceIndex goOut(Lookup)(ref Elaboration!Lookup elaboration) {
        const inner = instance;
        position = positionIn(elaboration);
        instance = elaboration.instance(inner).outer;
        if (elaboration.instance(inner).mixin_.isNone)
            return InstanceIndex.init;
        const mixin_ = elaboration.mixinOf(inner);
        if (!mixin_.definition.isNone) {
            module_ = mixin_.module_;
            position = elaboration.scopeOf(module_).positionOf(mixin_.node);
        }
        return mixin_.definition;
    }
}


// Whether D reads the use at `node` after all the declarations of the instance
// of `outer`, which is `innermost` or around it.
private bool isReadLater(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in InstanceIndex innermost,
    in Scope outer,
) {
    // `auto`: each instance on the way out changes them.
    auto isLater = false;
    auto place = UsePlace(innermost, scope_.module_, scope_.positionOf(node));
    while (place.instance != outer.instance) {
        const around = elaboration.scopeOf(place.instance);
        isLater = isAfterDeclarations(
            around,
            elaboration.instance(place.instance).template_,
            place.positionIn(elaboration),
            isLater,
        );
        place.goOut(elaboration);
    }
    return isLater;
}


// Whether D reads the part of the template of `scope_` at the byte `position`
// after all the declarations around the template: the body of a function, and
// what each instance of a template reads. What the header of a function has,
// and the types and the specialisations of the parameters of a template, D
// reads when it comes to the declaration. `isInsideLater` is the answer for the
// template inside this one that has the use.
private bool isAfterDeclarations(
    in Scope scope_,
    in TemplateIndex index,
    in uint position,
    in bool isInsideLater,
) @safe {
    import snakebite.frontends.syntax.representation:
        ParameterUse, Template, TemplateParameterParts;
    import std.algorithm.searching: any;

    const template_ = scope_.template_(index);
    final switch (template_.form) with (Template.Form) {
        case literal, members, classMembers, mixedStatements, mixedDeclarations:
            return isInsideLater;
        case function_:
            return !template_.block.isNone
                && position >= scope_.bodyStart(index);
        case block, functionTemplate, constant, alias_, struct_, union_,
                class_, interface_, mixinTemplate: {
            bool hasUse(in NodeIndex part) {
                foreach (value; 0 .. cast(uint) scope_.tree(part).length)
                    if (scope_.positionOf(NodeIndex(part.value + value))
                            == position)
                        return true;
                return false;
            }
            return !scope_.parametersOf(index).any!((node) {
                const parts = scope_.parts!TemplateParameterParts(node);
                // Only an argument decides if a value matches.
                const isValue = scope_.node(node).parameterUse.kind
                    == ParameterUse.Kind.value;
                return hasUse(isValue ? parts.type : parts.specialisation);
            });
        }
    }
}


// Whether D sees `meaning` for `identifier` at `position`, or stops if the
// order of declarations can change the meaning. `ownUse` is the name node
// when it is in the scope that can declare the name.
private bool isVisibleInOrder(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in uint position,
    in Meaning meaning,
    in NodeIndex ownUse,
) {
    // The rules that call it for each node stay small without its code.
    pragma(inline, false);

    import snakebite.frontends.rules.aggregates: Aggregate, isFieldAdded;
    import snakebite.frontends.rules.mixins: isMixedBefore;

    const template_ = elaboration.instance(scope_.instance).template_;
    // A name of a function is not known before its declaration.
    if (scope_.template_(template_).isFunction)
        return true;
    // An initializer that D reads after the declaration pass sees the names
    // that the pass added, even when the initializer precedes their text.
    const hasMembers = scope_.template_(template_).hasMembers;
    if (hasMembers) {
        const type = elaboration.instance(scope_.instance).result.type;
        if (elaboration.aggregateOf(type).declaredState == Aggregate.State.known)
            return true;
    }
    // D reads it now too. A loop can have given the name before. The rules know
    // all fields before that.
    if (!meaning.isField && elaboration.isReached(scope_, position))
        return true;
    bool isAfter;
    foreach (name; elaboration.namesWith(scope_, identifier)) {
        if (name.isParameter
                || elaboration.meaningIn(scope_, name.slot) == Meaning.unset)
            continue;
        const isLater = name.kind == TemplateName.Kind.conditional
            && name.isDeclaredAfter(position);
        if (!isLater)
            return true;
        isAfter = true;
    }
    if (isAfter && meaning.isField && hasMembers
            && elaboration.readsAtDeclaration(scope_, ownUse))
        return isFieldAdded(elaboration, scope_, meaning.field);
    if (isAfter || !isMixedBefore(elaboration, scope_, identifier, position))
        scope_.notImplementedAt(position, laterDeclared);
    return true;
}


private enum laterDeclared =
    "a use of a name that a later mixin or `static if` declares";


// Stops when the name that `node` uses has its meaning from a mixin or a
// `static if` of the struct of `outer`, and D can read the use before it comes
// to that: a header before it can ask for the member that has the use. The use
// is in the instance `innermost`.
private void checkHeaders(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in InstanceIndex innermost,
    in Scope outer,
) {
    // The rules that call it for each node stay small without its code.
    pragma(inline, false);

    import snakebite.frontends.rules.headers: canNeedBefore, memberWith;
    import std.algorithm.comparison: max;

    const identifier = scope_.identifierOf(scope_.node(node).name);
    // `auto`: each declaration can change it.
    auto end = uint.min;
    foreach (name; elaboration.namesWith(outer, identifier)) {
        if (name.isParameter
                || elaboration.meaningIn(outer, name.slot) == Meaning.unset)
            continue;
        if (name.kind != TemplateName.Kind.conditional)
            return;
        end = max(end, name.last);
    }
    // A mixin has it.
    if (end == uint.min)
        end = uint.max;
    // `auto`: it goes out to the first struct.
    auto place = UsePlace(innermost, scope_.module_, scope_.positionOf(node));
    while (!elaboration.templateOf(place.instance).hasMembers)
        place.goOut(elaboration);
    const member = memberWith(
        elaboration,
        elaboration.scopeOf(place.instance),
        place.positionIn(elaboration),
    );
    if (member.isNone)
        return;
    if (canNeedBefore(elaboration, outer, member, end))
        scope_.notImplemented(node, laterDeclared);
}


// Notes that a use of `identifier` that D does not make now did not find it in
// the block of `scope_`, when the block can still get it.
private void noteMissing(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
) {
    if (!elaboration.readsInOrder(scope_.instance)
            && elaboration.hasLaterBlock(scope_))
        elaboration.noteUse(scope_, identifier);
}


// Stops at a name that means nothing when something after it can declare it.
//
// For what D reads now it does not matter, but for a type D then runs each
// mixin that is directly in the same block, in a manner that loses some errors,
// and the text after the name sees their names. It does not do that for an
// operand of `typeof` or of a trait. What D reads later sees each name.
private void stopAtLaterName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in uint position,
) {
    import snakebite.frontends.rules.mixins: hasWaitingMixin;

    // dmd keeps the answer of a test in an attribute. The rules read the
    // attribute a second time for its value, and then the name can be there.
    const isLasting = elaboration.isInAttribute && elaboration.isInOperand;
    // Not `auto`, which is `const` here: they go out.
    InstanceIndex around = scope_.instance;
    ModuleIndex module_ = scope_.module_;
    for (; !around.isNone; around = elaboration.instance(around).outer) {
        const outer = elaboration.scopeOf(around);
        const canGet = elaboration.readsInOrder(around) && !isLasting
            ? !elaboration.isInOperand && elaboration.isOpen(around)
                && hasWaitingMixin(elaboration, outer)
            : elaboration.hasLaterBlock(outer);
        if (canGet)
            scope_.notImplementedAt(position, laterName);
        if (!elaboration.instance(around).mixin_.isNone)
            module_ = elaboration.mixinOf(around).module_;
    }
    const outermost = elaboration.scopeOf(module_);
    // A call forced during the first pass reads its body at the value use.
    // An operand there sees the declarations that the cursor has added.
    const place = elaboration.analysisPlace;
    const isForced = place.module_ == module_ && place.progress !is null
        && place.progress.checksRoots && !elaboration.running.node.isNone
        && elaboration.isInOperand;
    const isInOrder = elaboration.readsInOrder(module_) || isForced;
    const canGet = isInOrder && !isLasting
        ? !elaboration.isInOperand && outermost.hasWaitingMixin
        : outermost.isWaiting;
    if (canGet)
        scope_.notImplementedAt(position, laterName);
}


// What `identifier` means as a parameter of the template that has the
// declaration of `definition`, an instance of a `mixin template`. D knows no
// other name of the declaration's place in the mixin.
private Meaning parameterAround(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex definition,
    in IdentifierNumber identifier,
) {
    const around = elaboration.instance(definition).outer;
    if (around.isNone || elaboration.templateOf(around).isFunction)
        return Meaning.unset;
    return namedMeaning(
        elaboration,
        elaboration.scopeOf(around),
        identifier,
        /*position*/ 0,
        AreParameters.yes,
    );
}


// What `identifier` means at the byte `position` as a name that the instance of
// `scope_` has, or `Meaning.unset`. A declaration of a mixin hides a parameter
// of the template. `isVisible` says whether D has a candidate at this use.
private Meaning meaningAround(Lookup, Visible)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in uint position,
    scope Visible isVisible,
) {
    import snakebite.frontends.rules.mixins: mixedMeaning;

    const own = ownMeaning(elaboration, scope_, identifier, position);
    if (own != Meaning.unset && isVisible(own))
        return own;
    const mixed = mixedMeaning(elaboration, scope_, identifier, position);
    if (mixed != Meaning.unset && isVisible(mixed))
        return mixed;
    const parameter = namedMeaning(
        elaboration,
        scope_,
        identifier,
        position,
        AreParameters.yes,
    );
    // When D has yet to add a field with this name, it sees the parameter.
    const canUse = parameter != Meaning.unset
        && (own != Meaning.unset || isVisible(parameter));
    return canUse ? parameter : Meaning.unset;
}


// As `meaningAround`, for the names that the text of the template declares and
// that are no parameters.
package Meaning ownMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in uint position,
) {
    return namedMeaning(
        elaboration,
        scope_,
        identifier,
        position,
        AreParameters.no,
    );
}


private enum AreParameters : bool {
    no,
    yes,
}


// What the last declaration of `identifier` that the instance has means, or
// `Meaning.unset` when it has none. An `is()` can declare the name of a
// parameter again: an instance for which it does not match has the parameter.
private Meaning namedMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in uint position,
    in AreParameters areParameters,
) {
    import snakebite.frontends.rules.declarations: demandMember;
    import snakebite.frontends.rules.mixins: hidingMeaning;

    const template_ = elaboration.instance(scope_.instance).template_;
    // A name of a function is not known before its declaration.
    const isFunction = scope_.template_(template_).isFunction;
    // No `filter`: its function would need memory for `position`.
    foreach (name; elaboration.namesWith(scope_, identifier)) {
        const canUse =
            isFunction ? name.isVisibleAt(position) : position < name.end;
        if (!canUse || name.isParameter != areParameters)
            continue;
        const hiding = isFunction
            ? hidingMeaning(elaboration, scope_, name, position)
            : Meaning.unset;
        if (hiding != Meaning.unset)
            return hiding;
        const known = elaboration.meaningIn(scope_, name.slot);
        // `position` can be after the text of a mixin, so it has no line.
        if (known == Meaning.ended)
            scope_.notImplementedAt(name.start, variableInStruct);
        const meaning = known == Meaning.unset
            ? demandMember(elaboration, scope_, name.slot)
            : known;
        if (meaning != Meaning.unset)
            return meaning;
        // The declarations of a block are in the order of the text for the
        // rules, but not for D.
        if (!isFunction && hasVariable(scope_, template_, name.slot))
            scope_.notImplemented(
                scope_.bodyOf(template_),
                "a block that uses a variable before its declaration",
            );
    }
    return Meaning.unset;
}


// Whether a variable directly in the block of the template at `index` has
// `slot`.
private bool hasVariable(
    in Scope scope_,
    in TemplateIndex index,
    in MemberSlot slot,
) @safe {
    import std.algorithm.searching: any;

    const body_ = scope_.bodyOf(index);
    // Something can ask before the rules need the body.
    return !body_.isNone && scope_.children(body_).any!((node) {
        const item = scope_.node(node);
        return (item.kind == Node.Kind.variable
            || item.kind == Node.Kind.uninitialized)
            && item.memberSlot == slot;
    });
}


// What `identifier`, which the node `node` of `user` names, means as a member
// of the instance `index`, or `Meaning.unset` when the instance has no such
// member. The parameters of the template are no members.
package Meaning declaredIn(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope user,
    in NodeIndex node,
    in InstanceIndex index,
    in IdentifierNumber identifier,
) {
    import snakebite.frontends.rules.mixins: memberOf;

    const scope_ = elaboration.scopeOf(index);
    const template_ = elaboration.instance(index).template_;
    foreach (name; scope_.namesOf(template_)) {
        if (!name.isVisibleAs(identifier))
            continue;
        if (name.isParameter)
            return Meaning.unset;
        if (name.isPrivate && user.module_ != scope_.module_)
            user.notImplemented(node, "a private member of an instance");
    }
    foreach (item; scope_.tree(scope_.bodyOf(template_))) {
        if (item.kind != Node.Kind.importedName)
            continue;
        const binding = scope_.declaration(item.importedDeclaration);
        if (scope_.identifierOf(binding.name) == identifier)
            user.notImplemented(node, "a member that is an import");
    }
    return memberOf(elaboration, index, identifier);
}


// As `moduleMeaning`, for a name with no dot before it. In a function, the
// imports of the blocks around the name come after the declarations of the
// module and before the imports of the module.
pragma(inline, true)
package Meaning outerMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
    in NodeIndex node,
    imported!"snakebite.frontends.rules.analysisorder".DeclarationSite* target = null,
) {
    return scope_.functionImports.length == 0
        ? moduleMeaning(elaboration, scope_, name, node, target)
        : outerMeaningAt(elaboration, scope_, name, scope_.positionOf(node), target);
}


// As above, for a use at the byte `position` of the text.
private Meaning outerMeaningAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
    in uint position,
    imported!"snakebite.frontends.rules.analysisorder".DeclarationSite* target = null,
) {
    if (scope_.functionImports.length != 0
            && scope_.declarationOf(name).isNone) {
        const meaning = blockMeaning(elaboration, scope_, name, position, target);
        if (meaning != Meaning.unset)
            return meaning;
    }
    return moduleMeaningAt(elaboration, scope_, name, position, NameRead.lookup, target);
}


// What the imports of the functions around the byte `position` say of `name`,
// or `Meaning.unset`.
private Meaning blockMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
    in uint position,
    imported!"snakebite.frontends.rules.analysisorder".DeclarationSite* target,
) {
    import snakebite.frontends.rules.mixins: mixedInModule;

    const identifier = scope_.identifierOf(name);
    const place = scope_.source.placeInFile(position);
    const isSelection = elaboration.selectionRead == SelectionRead.looking;
    const use = NameUse(scope_.module_, position, isSelection);
    Found result;
    foreach (index; scope_.functionImports) {
        const import_ = scope_.import_(index);
        if (!import_.isVisibleAt(place))
            continue;
        if (scope_.pathOf(index)[0] == identifier)
            scope_.notImplementedAt(
                position,
                "the name of a module that a function imports",
            );
        const from = elaboration.importedModule(scope_.module_, index);
        const found = publicMeaning(
            elaboration,
            scope_.module_,
            from,
            identifier,
            use,
        );
        if (found._meaning == Meaning.pendingSelection)
            return elaboration.selectionResult(found._meaning);
        if (!found.isNamed || found.sameBinding(result))
            continue;
        if (result.isNamed)
            scope_.notImplementedAt(position, "one name in two imported modules");
        result = found;
    }
    const isMixed = result.isNamed
        && mixedInModule(elaboration, scope_, identifier) != Meaning.unset;
    if (isMixed)
        return Meaning.unset;
    if (result.isNamed && scope_.hasHiddenNames)
        scope_.notImplementedAt(position, hiddenName);
    const access = isSelection ? NameAccess.selection : NameAccess.open;
    return readFound(elaboration, result, access, target);
}


// What `name`, which `node` uses, means at the level of the module of
// `scope_`.
package Meaning moduleMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
    in NodeIndex node,
    imported!"snakebite.frontends.rules.analysisorder".DeclarationSite* target = null,
) {
    if (elaboration.selectionRead == SelectionRead.pending)
        return Meaning.pendingSelection;
    const known = elaboration.meaningOfName(scope_.module_, name);
    if (target is null && known.isValid && canUseCachedName(elaboration, scope_, name)) {
        clearExportedSearch(elaboration, scope_.module_);
        return known;
    }
    return moduleMeaningAt(
        elaboration, scope_, name, scope_.positionOf(node), NameRead.lookup, target,
    );
}


package enum NameRead {
    lookup,
    analyse,
    resolve,
    checkAlias,
}


// As `moduleMeaning`, for a use at the byte `position` of the text.
package Meaning moduleMeaningAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
    in uint position,
    in NameRead read = NameRead.lookup,
    DeclarationSite* target = null,
) {
    if (elaboration.selectionRead == SelectionRead.pending)
        return Meaning.pendingSelection;
    const isLookup = read == NameRead.lookup;
    // The replay can read this name in an earlier declaration.
    if (isLookup
            && elaboration.analysisPlace.module_ == scope_.module_
            && scope_.declarationOf(name).isNone)
        progressAtUse(elaboration);
    if (isLookup)
        clearExportedSearch(elaboration, scope_.module_);
    const known = elaboration.meaningOfName(scope_.module_, name);
    if (known == Meaning.inProgress)
        scope_.notImplementedAt(position, orderOfAnalysis);
    if (target is null && read != NameRead.analyse && known != Meaning.unset
            && canUseCachedName(elaboration, scope_, name))
        return known;
    // Resolving a declaration in another module can need to replay how DMD
    // reached it. Do that before reserving the name for this use.
    const place = elaboration.analysisPlace;
    if (!place.module_.isNone && place.module_ != scope_.module_)
        progressAtUse(elaboration);
    elaboration.checkStackAt(scope_, position);
    // Following the alias can reconstruct an earlier use of the same name.
    // The root check has not started analysis of that use.
    if (read != NameRead.checkAlias)
        elaboration.bindName(scope_.module_, name, Meaning.inProgress);
    const numOrderedUses = elaboration.numOrderedUses;
    const isSelection =
        isLookup && elaboration.selectionRead == SelectionRead.looking;
    const use = NameUse(scope_.module_, position, isSelection);
    const result = found(elaboration, scope_, name, use, target);
    const meaning = elaboration.selectionResult(result);
    const isOrdered = elaboration.numOrderedUses != numOrderedUses;
    // A declaration keeps its meaning when a use analysed it before its
    // turn. The place of a lookup alone gives no such guarantee.
    const progress = elaboration.analysisPlace.progress;
    const isDeclared = read == NameRead.analyse || (read == NameRead.resolve
        && progress !is null && progress.checksRoots);
    // The text after a mixin can use the names that this declares. A name that
    // the module declares already keeps its error.
    const canChange = !meaning.isValid
        && (scope_.isWaiting || elaboration.numModuleMixinsInProgress != 0)
        && elaboration.firstDeclaration(scope_, name).isNone;
    const keepsPrior = canChange || (isOrdered && !isDeclared)
        || meaning == Meaning.pendingSelection;
    const binding = keepsPrior ? known : meaning;
    elaboration.bindName(scope_.module_, name, binding);
    if (canChange && meaning != Meaning.pendingSelection)
        stopAtLaterName(
            elaboration,
            elaboration.scopeOf(scope_.module_),
            position,
        );
    return meaning;
}


// An unqualified lookup displaces the module's search for an importer.
private void clearExportedSearch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex module_,
) {
    // `auto`: the lookup changes the cached binding.
    auto progress = elaboration.analysisPlace.progress;
    if (progress !is null)
        progress.clearSearch(module_);
}


// A cached result from a function body can include a name that a declaration
// read earlier cannot see.
private bool canUseCachedName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NameIndex name,
) {
    pragma(inline, true);

    if (scope_.conditionIndices.empty || elaboration.isRoot(scope_.module_))
        return true;
    if (elaboration.analysisPlace.module_.isNone && scope_.instance.isNone)
        return true;
    // `auto`: it goes to each declaration.
    auto index = scope_.declarationOf(name);
    for (; !index.isNone; index = scope_.declaration(index).next) {
        if (!scope_.declaration(index).condition.isNone)
            return false;
    }
    return true;
}


// As `moduleMeaning`, for the `a` of `.a` at `node`: the name of the module
// itself, of a package around it, and `__ctfe` are not visible there.
package Meaning globalMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    DeclarationSite* target = null,
) {
    const name = scope_.node(node).name;
    const position = scope_.positionOf(node);
    const meaning = moduleMeaning(elaboration, scope_, name, node, target);
    const isCtfe =
        scope_.identifierOf(name) == Identifiers.WellKnown.__ctfe_;
    if (!meaning.isModule && !isCtfe)
        return meaning;
    const isSelection = elaboration.selectionRead == SelectionRead.looking;
    const use = NameUse(scope_.module_, position, isSelection);
    const inModule = foundInModule(elaboration, scope_, name, use, target);
    return inModule == Meaning.unset ? Meaning.invalid : inModule;
}


// Searches the module and what it imports, and then the package around the
// module.
private Meaning found(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
    in NameUse use,
    DeclarationSite* target,
) {
    const inModule = foundInModule(elaboration, scope_, name, use, target);
    if (inModule != Meaning.unset)
        return inModule;
    const outermost = elaboration.scopeOf(scope_.module_);
    const identifier = scope_.identifierOf(name);
    // The own name of a module is visible in it.
    const ownPath = elaboration.pathOf(scope_.module_);
    const path = elaboration.pathOf(identifier);
    if (elaboration.isIn(ownPath, path))
        return moduleAs(elaboration, outermost, path, use);
    if (identifier == Identifiers.WellKnown.__ctfe_)
        return Meaning.ofRuntime(
            Type(BasicType.bool_),
            /*hasAddress*/ false,
        );
    if (elaboration.isReserved(identifier))
        scope_.notImplementedAt(
            use.position,
            "a name that the compiler can declare",
        );
    return Meaning.invalid;
}


// Searches the module, then what it imports, and then the module `object`.
// `Meaning.unset` when none of them has the name.
private Meaning foundInModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
    in NameUse use,
    DeclarationSite* target = null,
) {
    import snakebite.frontends.rules.mixins: mixedInModule;

    const outermost = elaboration.scopeOf(scope_.module_);
    const own = declaredMeaning(elaboration, outermost, name, use, target);
    if (own != Meaning.unset)
        return own;
    const mixed =
        mixedInModule(elaboration, outermost, scope_.identifierOf(name));
    if (mixed != Meaning.unset)
        return mixed;
    if (scope_.hasHiddenNames) {
        if (use.isSelection)
            return Meaning.pendingSelection;
        scope_.notImplementedAt(use.position, hiddenName);
    }

    const identifier = scope_.identifierOf(name);
    const importedName = importedNamePresence(
        elaboration, outermost, identifier, OnlyPublic.no, use,
    );
    final switch (importedName) with (Presence) {
        case present:
            return moduleAs(
                elaboration, outermost, elaboration.pathOf(identifier), use,
            );
        case uncertain:
            return Meaning.pendingSelection;
        case absent:
            break;
    }
    const imported = importedMeaning(
        elaboration,
        outermost,
        identifier,
        OnlyPublic.no,
        use,
    );
    const access = use.isSelection ? NameAccess.selection : NameAccess.open;
    return readFound(elaboration, imported, access, target);
}


// Whether an import gives the module the name `identifier`: `import a.b;`
// gives it `a`, and each module imports `object`.
private Presence importedNamePresence(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in OnlyPublic onlyPublic,
    in NameUse use,
) {
    const isObject = identifier == Identifiers.WellKnown.object_;
    return isObject && !onlyPublic
        ? Presence.present
        : importPresence(elaboration, scope_, identifier, onlyPublic, use);
}


// Whether an import declaration of the module names a module whose name starts
// with `identifier`.
package bool startsImport(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in OnlyPublic onlyPublic,
    in NameUse use,
) {
    return importPresence(elaboration, scope_, identifier, onlyPublic, use)
        == Presence.present;
}


private Presence importPresence(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in OnlyPublic onlyPublic,
    in NameUse use,
) {
    // `auto`: it goes to each import with this first part.
    auto index = scope_.importOf(identifier);
    for (; !index.isNone; index = scope_.import_(index).next) {
        const import_ = scope_.import_(index);
        if (onlyPublic && !import_.isPublic)
            continue;
        const presence = presenceOf(
            elaboration,
            scope_.module_,
            scope_,
            import_.condition,
            import_.start,
            use,
        );
        if (presence != Presence.absent)
            return presence;
    }
    return Presence.absent;
}


// The module or the package `path` as the module of `scope_` sees it.
private Meaning moduleAs(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in ModulePath path,
    in NameUse use,
) {
    const isImported = sees(elaboration, scope_, path, IsWhole.yes, use);
    return Meaning.ofModule(path, isImported);
}


// What the member `identifier`, which the node `node` asks for, of the module or
// the package `base` means.
package Meaning memberOfModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning base,
    in IdentifierNumber identifier,
    DeclarationSite* target = null,
    in QualifiedRead read = QualifiedRead.expression,
) {
    import snakebite.frontends.rules.properties:
        isOfEachType, isOfType, isTextOf;

    if (elaboration.selectionRead == SelectionRead.pending)
        return Meaning.pendingSelection;
    const testsMember = read == QualifiedRead.testMember;
    if (!testsMember) {
        if (isOfType(identifier))
            return Meaning.invalid;
        if (isOfEachType(identifier))
            scope_.notImplemented(node, "this property of a module");
    }
    const path = base.modulePath;
    const part = elaboration.pathIn(path, identifier);
    const user = elaboration.scopeOf(scope_.module_);
    const isSelection = elaboration.selectionRead == SelectionRead.looking;
    const use = NameUse(scope_.module_, scope_.positionOf(node), isSelection);
    if (sees(elaboration, user, part, IsWhole.no, use))
        return moduleAs(elaboration, user, part, use);
    // dmd has one tree of packages for the whole compile, so it can find what
    // is in a package also when only another module imports it. What it finds
    // depends on the modules that it has read up to here.
    const isOwn = path == elaboration.pathOf(scope_.module_);
    // Not `auto`, which is `const` here: a package has no module.
    ModuleIndex from = isOwn ? scope_.module_ : ModuleIndex.init;
    if (base.isImported && !isOwn)
        from = elaboration.moduleAt(path);
    const isPackage = !from.isNone && elaboration.isPackage(from);
    const isInTree = !base.isImported
        && !elaboration.loadedModule(path).isNone;
    const canFind = isInTree || ((!base.isImported || isPackage)
        && elaboration.canBeLoaded(part));
    if (canFind)
        scope_.notImplemented(
            node,
            "a member of a package that this module does not import",
        );
    if (!base.isImported)
        return Meaning.invalid;
    if (isOwn && !testsMember) {
        const own = moduleMeaningAt(
            elaboration,
            scope_,
            elaboration.nameIn(scope_.module_, identifier),
            scope_.positionOf(node),
            NameRead.lookup,
            target,
        );
        if (own.isModule)
            scope_.notImplemented(node, "a module as a member of a module");
        return own;
    }
    if (from.isNone)
        return Meaning.invalid;
    const access = isSelection ? NameAccess.selection : NameAccess.qualified;
    if (isSelection || read != QualifiedRead.expression) {
        // DMD searches a type path or a member test before it tries a dot
        // expression, which can analyse the module.
        const direct = searchModule(
            elaboration, scope_.module_, from, identifier, use, OnlyPublic.no,
        );
        if (testsMember) {
            if (direct._meaning == Meaning.pendingSelection)
                return elaboration.selectionResult(direct._meaning);
            // DMD's symbol search can find a private declaration, and it
            // needs no type or value of that declaration.
            if (direct.isNamed && !direct._hasError)
                return Meaning.ofBool(true);
            if (isOfEachType(identifier) && !direct._hasError)
                return isTextOf(identifier)
                    ? Meaning.ofBool(true)
                    : Meaning.invalid;
        }
        if (direct.isNamed || direct._hasError)
            return canUseBinding(elaboration, scope_.module_, direct, use)
                ? readFound(elaboration, direct, access, target)
                : Meaning.invalid;
    }
    const hasDiagnostic = analyseImportedModule(elaboration, from);
    const found = publicMeaning(elaboration, scope_.module_, from, identifier, use);
    const meaning = readFound(elaboration, found, access, target);
    return hasDiagnostic || meaning == Meaning.unset ? Meaning.invalid : meaning;
}


package enum QualifiedRead {
    expression,
    alias_,
    testMember,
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
    const isSelection = elaboration.selectionRead == SelectionRead.looking;
    const use = NameUse(ModuleIndex.init, /*position*/ 0, isSelection);
    const found = publicMeaning(
        elaboration, object, object, Identifiers.identifierOf(member), use,
    );
    const access = isSelection ? NameAccess.selection : NameAccess.open;
    const meaning = readFound(elaboration, found, access);
    if (meaning != Meaning.pendingSelection)
        elaboration.objectMembers[member] = meaning;
    return meaning;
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
    in NameUse use,
) {
    import snakebite.frontends.rules.importedmodules: importsPath;

    bool matches(in ModulePath found) {
        return isWhole ? found == path : elaboration.isIn(found, path);
    }
    const own = elaboration.pathOf(scope_.module_);
    // A `package.d` sees the packages around it, and not itself.
    const outer = elaboration.packageOf(own);
    const seesItself = !elaboration.isPackage(scope_.module_) || outer.isNone;
    const isOwn = (seesItself && matches(own))
        || (!isWhole && !outer.isNone && matches(outer))
        || matches(elaboration.pathOf(elaboration.objectModule));
    return isOwn
        || importsPath(elaboration, scope_, path, /*isPackage*/ !isWhole, use);
}


private enum laterName =
    "a name that only a later mixin or `static if` can declare";


private enum hiddenName = "a name of a module that has a mixin of declarations";


// The meaning of the declarations of `name` in the module, or `Meaning.unset`
// when it does not have one.
private Meaning declaredMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
    in NameUse use,
    DeclarationSite* target,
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
        const presence =
            presenceOf(elaboration, scope_.module_, scope_, declaration, use);
        if (presence == Presence.uncertain)
            return Meaning.pendingSelection;
        if (presence == Presence.absent)
            continue;
        const site = DeclarationSite(scope_.module_, index);
        const isImport = !declaration.import_.isNone;
        if (!isImport)
            elaboration.demandDeclaration(scope_.module_, index);
        const isAlias = !isImport
            && scope_.node(scope_.declaration(index).node).kind
                == Node.Kind.alias_;
        if (target !is null)
            *target = site;
        // DMD resolves a library alias at its use, after the declaration pass
        // has applied protection.
        const canForward = isImport || isAlias;
        const access = use.isSelection ? NameAccess.selection : NameAccess.open;
        const meaning = canForward
            ? readFound(elaboration, Found(Meaning.unset, site), access, target)
            : resolvedDeclaration(elaboration, scope_, site);
        if (meaning == Meaning.pendingSelection)
            return meaning;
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
        // Two imports can give the same thing to a name when it is a type, a
        // function or a template: dmd adds the second one to the overloads of
        // the first one, and nothing else has overloads.
        const isSame = isFirstImported && !declaration.import_.isNone
            && result == meaning;
        if (isSame && meaning.isSymbol)
            elaboration.noteImportedTwice(meaning);
        if (isSame && (meaning.isType || meaning.isSymbol))
            continue;
        const isKnown = result.isValid && meaning.isValid;
        if (!isKnown || (isSame && !meaning.isSequence))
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


// A later use can find a declaration that a previous use already analysed.
// The first pass keeps that result even after another member enters scope.
private imported!"snakebite.frontends.rules.meanings".Meaning resolvedDeclaration(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in DeclarationSite site,
) {
    import snakebite.frontends.rules.declarations: inferredConstant, moduleDeclaration;
    import snakebite.frontends.rules.evaluation: executePrepared;
    import snakebite.frontends.syntax.representation: EnumConstantParts;

    // `auto`: the first analysis can record its result.
    auto progress = elaboration.analysisPlace.progress;
    const node = scope_.declaration(site.declaration).node;
    if (progress is null || !progress.checksRoots
            || scope_.node(node).kind != Node.Kind.enumConstant)
        return moduleDeclaration(elaboration, scope_, site.declaration);
    const known = progress.resolvedTarget(site);
    if (!known.isNull) {
        if (known.get._meaning == Meaning.inProgress)
            scope_.notImplemented(node, orderOfAnalysis);
        return known.get._meaning;
    }
    // `auto`: running the code consumes its writer.
    auto prepared = progress.takeInitializer(site);
    if (prepared is null) {
        const declared =
            moduleDeclaration(elaboration, scope_, site.declaration);
        const meaning = elaboration.selectionResult(declared);
        if (meaning != Meaning.pendingSelection)
            progress.noteResolvedTarget(site, Found(meaning, site));
        return meaning;
    }
    progress.noteResolvedTarget(site, Found(Meaning.inProgress, site));
    const value = scope_.parts!EnumConstantParts(node).value;
    const result = executePrepared(elaboration, scope_, value, *prepared);
    const meaning = inferredConstant(elaboration, scope_, value, result);
    progress.noteResolvedTarget(site, Found(meaning, site));
    return meaning;
}


// D analyses an inferred initializer at the declaration, but runs its code
// only for the value. A type written on a constant can force an earlier run.
package imported!"std.typecons".Nullable!bool deferInferredConstant(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".DeclarationIndex index,
) {
    import snakebite.frontends.rules.compiletime: valueMeaningOf;
    import snakebite.frontends.rules.declarations: inferredConstant;
    import snakebite.frontends.rules.elaboration: Reads;
    import snakebite.frontends.rules.evaluation: PreparedEvaluation;
    import snakebite.frontends.syntax.representation: EnumConstantParts;
    import std.algorithm.mutation: move;

    const declaration = scope_.declaration(index);
    const node = declaration.node;
    if (node.isNone || scope_.node(node).kind != Node.Kind.enumConstant)
        return typeof(return).init;
    const parts = scope_.parts!EnumConstantParts(node);
    if (!scope_.isAbsent(parts.type))
        return typeof(return).init;
    // `auto`: the declaration records its result on the first pass.
    auto progress = elaboration.analysisPlace.progress;
    const site = DeclarationSite(scope_.module_, index);
    if (!progress.resolvedTarget(site).isNull)
        return typeof(return).init;
    PreparedEvaluation prepared;
    const inside = scope_.reading(Reads.whatDecides);
    const value = valueMeaningOf(
        elaboration,
        inside,
        parts.value,
        Nullable!Type.init,
        &prepared,
    );
    if (value.isRuntime) {
        // `auto`: the declaration keeps the code until it runs.
        auto kept = new PreparedEvaluation;
        *kept = prepared.move;
        progress.deferInitializer(site, kept);
        return nullable(true);
    }
    const constant = inferredConstant(elaboration, inside, parts.value, value);
    progress.noteResolvedTarget(site, Found(constant, site));
    return nullable(finishDeferredConstant(elaboration, site));
}


package bool finishDeferredConstant(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclarationSite site,
) {
    const scope_ = elaboration.scopeOf(site.module_);
    const declaration = scope_.declaration(site.declaration);
    return moduleMeaningAt(
        elaboration, scope_, declaration.name, declaration.start, NameRead.resolve,
    ).isValid;
}


private enum Presence {
    absent,
    present,
    uncertain,
}


// DMD adds the branch before it analyses its declarations. The condition's
// result can already be in memory when the use predates the condition.
private Presence presenceOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex user,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.representation".Declaration declaration,
    in imported!"snakebite.frontends.rules.analysisorder".NameUse use,
) {
    return presenceOf(
        elaboration, user, scope_, declaration.condition, declaration.start, use,
    );
}


private Presence presenceOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex user,
    in Scope scope_,
    in ConditionIndex condition,
    in uint position,
    in NameUse use,
) {
    const place = elaboration.analysisPlace;
    const isAdded = !condition.isNone || scope_.source.isMixed(position);
    const hasOrder = !place.module_.isNone
        && (place.progress !is null || !elaboration.isRoot(place.module_));
    if (isAdded && hasOrder) {
        elaboration.noteOrderedUse;
        const start = condition.isNone
            ? scope_.source.placeOfMixed(position)
            : scope_.condition(condition).start;
        const phase = declarationPhase(
            elaboration, scope_.module_, start, use.isSelection,
        );
        final switch (phase) with (DeclarationPhase) {
            case later:
                return Presence.absent;
            case earlier:
                break;
            case uncertain:
                if (use.isSelection)
                    return Presence.uncertain;
                elaboration.scopeOf(place.module_).notImplementedAt(
                    place.position,
                    "a name whose conditional declaration can come later",
                );
        }
    } else
        checkIsAdded(elaboration, user, scope_, condition, position);
    const presence =
        conditionPresence(elaboration, scope_, condition, use.isSelection);
    // A template can have been instantiated at an earlier use of its name.
    const isEarlierText = use.module_ == place.module_
        && scope_.module_ == use.module_
        && scope_.source.placeInFile(use.position) < place.position;
    if (presence == Presence.present && (place.module_.isNone || isEarlierText))
        checkIsReached(elaboration, scope_, use, condition);
    return presence;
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
    in ConditionRead read = ConditionRead.lookup,
) {
    const presence = conditionPresence(
        elaboration, scope_, condition, /*isSelection*/ false, read,
    );
    return presence == Presence.present;
}


private Presence conditionPresence(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in ConditionIndex condition,
    in bool isSelection,
    in ConditionRead read = ConditionRead.lookup,
) {
    import snakebite.frontends.rules.compiletime: staticCondition;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    if (elaboration.selectionRead == SelectionRead.pending)
        return Presence.uncertain;
    if (condition.isNone)
        return Presence.present;
    const state = scope_.condition(condition).state;
    // What dmd finds here depends on where it started: it has only the
    // declarations that it came to before.
    if (state == Condition.State.inProgress)
        scope_.notImplementedAt(
            scope_.condition(condition).start,
            "a `static if` with a condition that asks for what is in it",
        );
    // Reconstructing the first pass must also replay the lookups of a
    // condition whose branch the rules already know.
    const atDeclaration = read == ConditionRead.declaration;
    if (state != Condition.State.unknown && !atDeclaration) {
        const isTaken = state == Condition.State.taken;
        return isTaken ? Presence.present : Presence.absent;
    }
    const outer = conditionPresence(
        elaboration, scope_, scope_.condition(condition).outer, isSelection,
    );
    if (outer != Presence.present)
        return outer;
    elaboration.demandCondition(scope_.module_, condition);
    elaboration.setState(
        scope_.module_,
        condition,
        Condition.State.inProgress,
    );
    const item = scope_.condition(condition);
    const atCondition = elaboration.analyseAt(scope_, item.start);
    const readSelection =
        isSelection ? SelectionRead.looking : SelectionRead.ordinary;
    const savedRead = elaboration.selectionRead.setUntilEnd(readSelection);
    const truth = staticCondition(elaboration, scope_, item.node);
    if (elaboration.selectionRead == SelectionRead.pending) {
        elaboration.setState(scope_.module_, condition, state);
        return Presence.uncertain;
    }
    if (truth.isNull)
        scope_.notImplementedAt(
            item.start,
            "the condition of this `static if`",
        );
    const isTaken = truth.get != item.isElse;
    elaboration.setState(
        scope_.module_,
        condition,
        isTaken ? Condition.State.taken : Condition.State.left,
    );
    return isTaken ? Presence.present : Presence.absent;
}


package enum ConditionRead {
    lookup,
    declaration,
}


// The meaning of a name that an import binds.
package Meaning boundMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Declaration binding,
    in NameAccess access = NameAccess.open,
    DeclarationSite* target = null,
    in DeclarationSite site = DeclarationSite.init,
) {
    // `import a = b;` binds the module.
    if (binding.importedName.isNone)
        return Meaning.ofModule(
            elaboration.pathOf(scope_.module_, binding.import_),
            /*isImported*/ true,
        );
    const from = elaboration.importedModule(scope_.module_, binding.import_);
    const isSelection = access == NameAccess.selection;
    const found =
        selectiveTarget(elaboration, scope_, binding, from, site, isSelection);
    const meaning = readFound(elaboration, found, access, target);
    return meaning == Meaning.unset && access != NameAccess.selection
        ? Meaning.invalid
        : meaning;
}


// A selective import applies its access check once. A gagged diagnostic can
// fail the current probe while leaving the binding usable by later probes.
private Found selectiveTarget(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Declaration binding,
    in ModuleIndex from,
    in DeclarationSite site,
    in bool isSelection,
) {
    if (isSelection && !binding.isLocal
            && elaboration.analysisPlace.isUntracedImport(scope_.module_, from))
        return Found(Meaning.pendingSelection);
    const hasDiagnostic = analyseImportedModule(elaboration, from);
    const place = elaboration.analysisPlace;
    const progress = place.progress;
    if (progress is null || site.declaration.isNone
            || (place.module_.isNone && progress.resolvedTarget(site).isNull)) {
        // `auto`: the target module can have reported a diagnostic.
        auto found =
            searchImportTarget(elaboration, scope_, binding, from, isSelection);
        found._hasError = found._hasError || hasDiagnostic;
        return found;
    }
    const reported = analyseSelectiveImport(
        elaboration, scope_, binding.import_, from, isSelection,
    );
    // `auto`: the returned copy gets the current lookup's diagnostics.
    auto target = progress.resolvedTarget(site);
    if (isSelection && target.isNull)
        return Found(Meaning.pendingSelection);
    // `auto`: only the current use sees the diagnostics.
    auto found = target.get;
    found._hasError = reported || hasDiagnostic;
    return found;
}


// DMD checks every selected name when it analyses the import. When the
// target's analysis is unknown, a private binding still gives no visible name
// to another module, whether DMD resolves that binding or reports it missing.
package bool analyseSelectiveImport(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in ImportIndex import_,
    in ModuleIndex from,
    in bool isSelection = false,
) {
    // `auto`: the first check records each selected target.
    auto progress = elaboration.analysisPlace.progress;
    // DMD defers resolution of a selective import alias in a dependency.
    const resolvesAliases = elaboration.isRoot(scope_.module_);
    bool hasError;
    foreach (index; scope_.declarationIndices) {
        const binding = scope_.declaration(index);
        if (binding.import_ != import_)
            continue;
        const site = DeclarationSite(scope_.module_, index);
        if (from.isNone) {
            if (binding.visibility == Visibility.private_)
                progress.noteAnalysis(site);
            continue;
        }
        if (!progress.resolvedTarget(site).isNull)
            continue;
        // `auto`: the diagnostic belongs only to this first attempt.
        auto found =
            searchImportTarget(elaboration, scope_, binding, from, isSelection);
        if (found._meaning == Meaning.pendingSelection)
            continue;
        hasError = hasError || found._hasError;
        found._hasError = false;
        progress.noteResolvedTarget(site, found);
        if (resolvesAliases) {
            const resolved = resolveFound(
                elaboration,
                found,
                NameAccess.selection,
                /*isSelectionTarget*/ true,
            );
            hasError = hasError || resolved._meaning == Meaning.invalid;
        }
    }
    return hasError;
}


private Found searchImportTarget(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Declaration binding,
    in ModuleIndex from,
    in bool isSelection,
) {
    const use = NameUse(scope_.module_, binding.start, isSelection);
    const identifier = scope_.identifierOf(binding.importedName);
    // `auto`: access to a target can fail the lookup that first resolves it.
    auto found = searchModule(elaboration, scope_.module_, from, identifier, use);
    const visible = canUseBinding(elaboration, scope_.module_, found, use);
    // `auto`: DMD records the diagnostic on the declaration it finds.
    auto progress = elaboration.analysisPlace.progress;
    const denied = found.isNamed && !visible
        && (progress is null || progress.reportAccessDiagnostic(found._binding));
    found._hasError = found._hasError || !found.isNamed || denied;
    return found;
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


// The binding returned by a module search. Its visibility can change
// when a later lookup resolves it.
package struct Found {
    private Meaning _meaning = Meaning.unset;
    private DeclarationSite _binding;
    private bool _hasError;

    private bool isNamed() const @safe @nogc nothrow pure {
        return !_binding.declaration.isNone || _meaning != Meaning.unset;
    }

    private bool sameBinding(in Found other) const @safe @nogc nothrow pure {
        return _binding == other._binding && _meaning == other._meaning;
    }
}


private enum NameAccess {
    open,
    qualified,
    compare,
    selection,
}


// DMD can return a binding after it reports an ambiguity. Resolving that
// binding can still change what a later lookup sees.
private Meaning readFound(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Found found,
    in NameAccess access = NameAccess.open,
    DeclarationSite* target = null,
) {
    const resolved = resolveFound(elaboration, found, access);
    if (target !is null && !resolved._binding.declaration.isNone)
        *target = resolved._binding;
    const meaning = found._hasError ? Meaning.invalid : resolved._meaning;
    return elaboration.selectionResult(meaning);
}


private Found resolveFound(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Found found,
    in NameAccess access,
    in bool isSelectionTarget = false,
) {
    import snakebite.frontends.rules.aliases: aliasedMeaning;
    import snakebite.frontends.syntax.representation: AliasParts;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    if (elaboration.selectionRead == SelectionRead.pending)
        return Found(Meaning.pendingSelection);
    const binding = found._binding;
    if (binding.declaration.isNone)
        return found;
    const scope_ = elaboration.scopeOf(binding.module_);
    if (scope_.declaration(binding.declaration).import_.isNone)
        elaboration.demandDeclaration(binding.module_, binding.declaration);
    const declaration = scope_.declaration(binding.declaration);
    const isImport = !declaration.import_.isNone;
    const isAlias = !isImport && scope_.node(declaration.node).kind == Node.Kind.alias_;
    // A root selection follows aliases. It does not read the value of the
    // declaration that the last alias names.
    if (isSelectionTarget && !isImport && !isAlias)
        return found;
    // `auto`: resolving a binding can apply its protection.
    auto progress = elaboration.analysisPlace.progress;
    if (progress !is null
            && (access == NameAccess.open || access == NameAccess.selection
                || needsDeclaration(scope_, declaration)))
        progress.noteAnalysis(binding);
    // `auto`: an alias can give the binding the identity of its target.
    auto resolved = Found(Meaning.unset, binding);
    if (isImport) {
        resolved._meaning = boundMeaning(
            elaboration, scope_, declaration, access, &resolved._binding, binding,
        );
        return resolved;
    }
    if (isAlias) {
        const target = progress is null
            ? Nullable!Found.init
            : progress.resolvedTarget(binding);
        if (!target.isNull) {
            const meaning = target.get._meaning;
            // A later use could see a declaration DMD had yet to reach.
            if (meaning == Meaning.inProgress
                    || (meaning == Meaning.pendingSelection
                        && access != NameAccess.selection))
                scope_.notImplementedAt(declaration.start, orderOfAnalysis);
            return target.get;
        }
        if (progress !is null)
            progress.noteResolvedTarget(binding, Found(Meaning.inProgress, binding));
        const value = scope_.parts!AliasParts(declaration.node).value;
        const read = access == NameAccess.selection
            ? SelectionRead.looking
            : elaboration.selectionRead;
        const savedRead = elaboration.selectionRead.setUntilEnd(read);
        const meaning =
            aliasedMeaning(elaboration, scope_, value, &resolved._binding);
        resolved._meaning = elaboration.selectionResult(meaning);
        if (progress !is null) {
            if (resolved._meaning == Meaning.unset)
                progress.clearResolvedTarget(binding);
            else
                progress.noteResolvedTarget(binding, resolved);
        }
        return resolved;
    }
    resolved._meaning = moduleMeaningAt(
        elaboration,
        scope_,
        declaration.name,
        declaration.start,
        NameRead.resolve,
    );
    return resolved;
}


// A qualified access can use a variable's explicit type before analysing its
// declaration. An unqualified access in `typeof` analyses the variable.
private bool needsDeclaration(
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.representation".Declaration declaration,
) @safe @nogc nothrow pure {
    import snakebite.frontends.syntax.representation:
        EnumConstantParts, StaticVariableParts;

    if (!declaration.import_.isNone)
        return true;
    const node = declaration.node;
    const kind = scope_.node(node).kind;
    if (kind == Node.Kind.enumConstant)
        return scope_.isAbsent(scope_.parts!EnumConstantParts(node).type);
    if (kind == Node.Kind.staticVariable)
        return scope_.isAbsent(scope_.parts!StaticVariableParts(node).type);
    return true;
}


// The binding that the open imports of the module give.
private Found importedMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in OnlyPublic onlyPublic,
    in NameUse use,
) {
    import snakebite.frontends.rules.importedmodules:
        checkConditionalImports, importedModulesOf, modulesNaming;

    if (!elaboration.analysisPlace.module_.isNone
            && progressAtUse(elaboration) !is null) {
        elaboration.noteOrderedUse;
        return searchedMeaning(elaboration, scope_, identifier, onlyPublic, use);
    }

    const modules = importedModulesOf(elaboration, scope_, onlyPublic);
    const naming = modulesNaming(elaboration, *modules, identifier);
    if (naming.isConditional)
        checkConditionalImports(elaboration, *modules, scope_.module_, use);
    foreach (root; modules.roots) {
        const rootScope = elaboration.scopeOf(root);
        if (checkMixedNames(elaboration, rootScope, identifier, use.isSelection))
            return Found(Meaning.pendingSelection);
    }
    if (!modules.haveHiddenNames) {
        if (naming.module_.isNone)
            return Found.init;
        if (!naming.isMoreThanOne) {
            const own = meaningIn(
                elaboration,
                scope_.module_,
                naming.module_,
                identifier,
                use,
            );
            const found = own.isNull ? Found.init : own.get;
            // Each module on the way to the name must see it.
            if (found._binding.declaration.isNone
                    || elaboration.scopeOf(found._binding.module_)
                        .declaration(found._binding.declaration).visibility
                        == Visibility.public_)
                return found;
        }
    }
    return searchedMeaning(elaboration, scope_, identifier, onlyPublic, use);
}


// As `importedMeaning`: goes over the imports as DMD does.
private Found searchedMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in OnlyPublic onlyPublic,
    in NameUse use,
) {
    Found result;
    bool search(in ModuleIndex from, in uint position) {
        const found = publicMeaning(
            elaboration,
            scope_.module_,
            from,
            identifier,
            use,
        );
        if (found._meaning == Meaning.pendingSelection) {
            result = found;
            return false;
        }
        // `auto`: resolving either binding can give an error.
        auto hasError = result._hasError || found._hasError;
        result._hasError = hasError;
        if (!found.isNamed)
            return true;
        if (!result.isNamed) {
            result = found;
            result._hasError = hasError;
            return true;
        }
        if (found.sameBinding(result))
            return true;
        const access =
            use.isSelection ? NameAccess.selection : NameAccess.compare;
        const resolvedFirst = resolveFound(elaboration, result, access);
        if (resolvedFirst._meaning == Meaning.pendingSelection) {
            result = resolvedFirst;
            return false;
        }
        const resolvedNext = resolveFound(elaboration, found, access);
        if (resolvedNext._meaning == Meaning.pendingSelection) {
            result = resolvedNext;
            return false;
        }
        const first = resolvedFirst._meaning;
        const second = resolvedNext._meaning;
        const prior = resolvedFirst._binding;
        const next = resolvedNext._binding;
        hasError = hasError
            || first == Meaning.invalid || second == Meaning.invalid;
        result._hasError = hasError;
        const hasSameTarget = !prior.declaration.isNone && prior == next;
        const hasNoTarget = prior.declaration.isNone && next.declaration.isNone;
        const isSame =
            hasSameTarget || (first == second && (first.isType || hasNoTarget));
        if (isSame) {
            const previous = protection(elaboration, result);
            if (previous < protection(elaboration, found)) {
                result = found;
                result._hasError = hasError;
            }
            return true;
        }
        const canOverload = (first.isSymbol || first.isFunction)
            && (second.isSymbol || second.isFunction);
        if (canOverload)
            scope_.notImplementedAt(position, "one name in two imported modules");
        result._hasError = true;
        return false;
    }

    // Each module imports `object` before its other imports.
    if (!onlyPublic && elaboration.objectModule != scope_.module_)
        search(elaboration.objectModule, /*position*/ 0);
    foreach (index; scope_.importIndices) {
        const import_ = scope_.import_(index);
        const canHave = import_.isOpen && !import_.isLocal
            && (!onlyPublic || import_.isPublic);
        if (!canHave)
            continue;
        const presence = presenceOf(
            elaboration,
            scope_.module_,
            scope_,
            import_.condition,
            import_.start,
            use,
        );
        final switch (presence) with (Presence) {
            case uncertain:
                return Found(Meaning.pendingSelection);
            case absent:
                continue;
            case present:
                break;
        }
        const from = elaboration.importedModule(scope_.module_, index);
        if (!search(from, import_.start))
            break;
    }
    return result;
}


// The order of the protection levels of a binding as DMD compares them.
private enum BindingVisibility {
    undefined,
    private_,
    package_,
    protected_,
    public_,
}


private BindingVisibility protection(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Found found,
) {
    const binding = found._binding;
    if (binding.declaration.isNone)
        return BindingVisibility.public_;
    const scope_ = elaboration.scopeOf(binding.module_);
    const declaration = scope_.declaration(binding.declaration);
    if (protectionPending(elaboration, binding, declaration.start))
        return BindingVisibility.undefined;
    final switch (declaration.visibility.kind) with (Visibility.Kind) {
        case private_: return BindingVisibility.private_;
        case package_, namedPackage: return BindingVisibility.package_;
        case protected_: return BindingVisibility.protected_;
        case public_: return BindingVisibility.public_;
    }
}


// Looks up a name in an imported module, then checks the returned binding
// in the scope that asked for it.
private Found publicMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex user,
    in ModuleIndex from,
    in IdentifierNumber identifier,
    in NameUse use,
) {
    const found = searchModule(elaboration, user, from, identifier, use);
    return canUseBinding(elaboration, user, found, use)
        ? found
        : Found(Meaning.unset, DeclarationSite.init, found._hasError);
}


private bool canUseBinding(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex user,
    in Found found,
    in NameUse use,
) {
    return found._binding.declaration.isNone || isVisibleAtUse(
        elaboration,
        user,
        found._binding.module_,
        found._binding.declaration,
        use,
    );
}


// A module search keeps the binding itself. Its caller can find it
// inaccessible, or resolve it and change its protection.
private Found searchModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex user,
    in ModuleIndex from,
    in IdentifierNumber identifier,
    in NameUse use,
    in OnlyPublic onlyPublic = OnlyPublic.yes,
) {
    if (elaboration.selectionRead == SelectionRead.pending)
        return Found(Meaning.pendingSelection);
    if (elaboration.setSearched(from, /*isSearched*/ true))
        return Found.init;
    scope(exit) elaboration.setSearched(from, /*isSearched*/ false);

    // Later reads share resolved declarations. They do not replay searches
    // made before the first pass finished adding names.
    // `auto`: a search can replace the cached binding in the first pass.
    auto place = elaboration.analysisPlace;
    auto progress = place.module_.isNone ? null : place.progress;
    if (progress !is null) {
        const cached = progress.cachedSearch(from, identifier, onlyPublic);
        if (cached !is null)
            return *cached;
    }
    const scope_ = elaboration.scopeOf(from);
    const own = meaningIn(elaboration, user, from, identifier, use, onlyPublic);
    if (own.isNull && scope_.hasHiddenNames) {
        if (use.isSelection)
            return Found(Meaning.pendingSelection);
        scope_.notImplementedAt(/*position*/ 0, hiddenName);
    }
    const found = own.isNull
        ? importedMeaning(elaboration, scope_, identifier, onlyPublic, use)
        : own.get;
    if (elaboration.selectionRead == SelectionRead.pending)
        return Found(Meaning.pendingSelection);
    if (progress !is null && !found._hasError
            && found._meaning != Meaning.pendingSelection)
        progress.cacheSearch(from, identifier, onlyPublic, found);
    return found;
}


// What the text of the module `from` declares for `identifier`. A hidden
// local name gives an empty result and stops the search of that module.
private imported!"std.typecons".Nullable!Found meaningIn(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex user,
    in ModuleIndex from,
    in IdentifierNumber identifier,
    in NameUse use,
    in OnlyPublic onlyPublic = OnlyPublic.yes,
) {
    const scope_ = elaboration.scopeOf(from);
    // `auto`: it goes to each declaration.
    auto index = scope_.declarationOf(identifier);
    for (; !index.isNone; index = scope_.declaration(index).next) {
        const declaration = scope_.declaration(index);
        final switch (presenceOf(elaboration, user, scope_, declaration, use))
                with (Presence) {
            case uncertain:
                return nullable(Found(Meaning.pendingSelection));
            case present:
                return nullable(
                    Found(Meaning.unset, DeclarationSite(from, index)),
                );
            case absent:
                break;
        }
    }
    if (user != from
            && checkMixedNames(elaboration, scope_, identifier, use.isSelection))
        return nullable(Found(Meaning.pendingSelection));
    const ownImport = importedNamePresence(
        elaboration, scope_, identifier, OnlyPublic.no, use,
    );
    if (ownImport == Presence.uncertain)
        return nullable(Found(Meaning.pendingSelection));
    if (ownImport == Presence.absent)
        return Nullable!Found.init;
    if (onlyPublic) {
        const publicImport = importedNamePresence(
            elaboration, scope_, identifier, OnlyPublic.yes, use,
        );
        if (publicImport == Presence.uncertain)
            return nullable(Found(Meaning.pendingSelection));
        if (publicImport == Presence.absent)
            return nullable(Found.init);
    }
    const meaning =
        moduleAs(elaboration, scope_, elaboration.pathOf(identifier), use);
    return nullable(Found(meaning));
}


// DMD applies protection when it analyses the declaration. A name which
// the import will hide can take part in this earlier lookup.
private bool isVisibleAtUse(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex user,
    in imported!"snakebite.frontends.syntax.numbers".ModuleIndex from,
    in imported!"snakebite.frontends.syntax.numbers".DeclarationIndex index,
    in imported!"snakebite.frontends.rules.analysisorder".NameUse use,
) {
    if (isVisible(elaboration, user, from, index))
        return isVisibleOverload(elaboration, user, from, index, use);
    const scope_ = elaboration.scopeOf(from);
    const declaration = scope_.declaration(index);
    const place = elaboration.analysisPlace;
    if (place.module_.isNone
            || (place.progress is null && elaboration.isRoot(place.module_))) {
        checkIsAnalysed(elaboration, user, from, declaration.start);
        return false;
    }
    elaboration.noteOrderedUse;
    const phase = declarationPhase(elaboration, from, declaration.start);
    const progress = elaboration.analysisPlace.progress;
    if (progress !is null && progress.analysedEarly(DeclarationSite(from, index)))
        return false;
    final switch (phase) with (DeclarationPhase) {
        case earlier:
            return false;
        case later:
            return true;
        case uncertain:
            if (!use.module_.isNone)
                stopAtHidden(elaboration, use);
            elaboration.scopeOf(place.module_).notImplementedAt(
                place.position, "a name whose protection can come later",
            );
    }
}


private bool protectionPending(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclarationSite binding,
    in uint position,
) {
    const phase = declarationPhase(elaboration, binding.module_, position);
    const progress = elaboration.analysisPlace.progress;
    return phase == DeclarationPhase.later
        && (progress is null || !progress.analysedEarly(binding));
}


private bool isVisibleOverload(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex user,
    in ModuleIndex from,
    in DeclarationIndex index,
    in NameUse use,
) {
    const declaration = elaboration.scopeOf(from).declaration(index);
    return user == from || declaration.visibility != Visibility.package_
        || !hasProtected(
            elaboration, user, from,
            elaboration.scopeOf(from).identifierOf(declaration.name), use,
        );
}


// A mixin of another module can declare a name with unknown visibility.
// A selection can leave such a name for demand.
private bool checkMixedNames(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in bool isSelection,
) {
    const isMixed = !elaboration
        .mixinsWith(scope_.module_, InstanceIndex.init, identifier).empty;
    const progress = elaboration.analysisPlace.progress;
    const knowsInsertions = progress !is null && progress.checksRoots
        && elaboration.isRoot(scope_.module_);
    if (!isMixed && (!scope_.canGetHiddenNames || knowsInsertions))
        return false;
    if (isSelection)
        return true;
    scope_.notImplementedAt(
        /*position*/ 0,
        "a name that a mixin can declare in another module",
    );
}


// Whether the module `from` has a `protected` declaration of `identifier`, which
// it also has as `package`, and none that is public. For dmd, the overload that
// is the most visible one decides. `protected` is more visible than `package`,
// but in a module no other module can use it, also not one of the same package
// (`mostVisibleOverload` and `symbolIsVisible` of `access.d`).
private bool hasProtected(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex user,
    in ModuleIndex from,
    in IdentifierNumber identifier,
    in NameUse use,
) {
    const scope_ = elaboration.scopeOf(from);
    bool result;
    // `auto`: it goes to each declaration.
    auto index = scope_.declarationOf(identifier);
    for (; !index.isNone; index = scope_.declaration(index).next) {
        const declaration = scope_.declaration(index);
        checkIsAdded(
            elaboration, user, scope_, declaration.condition, declaration.start,
        );
        if (!isActive(elaboration, scope_, declaration.condition))
            continue;
        checkIsReached(elaboration, scope_, use, declaration.condition);
        if (declaration.visibility == Visibility.public_)
            return false;
        result = result || declaration.visibility == Visibility.protected_;
    }
    return result;
}


private bool isVisible(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex user,
    in ModuleIndex from,
    in DeclarationIndex index,
) {
    // A module can import itself.
    if (user == from)
        return true;
    const scope_ = elaboration.scopeOf(from);
    const declaration = scope_.declaration(index);
    final switch (declaration.visibility.kind) with (Visibility.Kind) {
        case public_:
            return true;
        case private_, protected_:
            return false;
        case package_:
            return elaboration.isInPackageOf(user, from);
        case namedPackage:
            return elaboration.isInPackageOf(
                user,
                from,
                declaration.visibility.numNameParts,
            );
    }
}
