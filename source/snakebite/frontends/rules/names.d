module snakebite.frontends.rules.names;


private:


import snakebite.frontends.rules.elaboration:
    Elaboration, orderOfAnalysis, Scope;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, IdentifierNumber, MemberSlot, ModuleIndex, NameIndex,
    NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Condition, Declaration, Node, SlotUse, Template, TemplateName,
    Visibility;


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
    if (meaning.isLocal && use.depth != 0) {
        const owner = elaboration.ownerOf(scope_, use);
        if (isInStruct(elaboration, scope_, owner))
            scope_.notImplemented(node, variableInStruct);
    }
    if (meaning.isValid)
        return meaning;
    if (meaning == Meaning.inProgress)
        scope_.notImplemented(node, orderOfAnalysis);
    // The rules read the functions of a struct after the function around it.
    if (meaning == Meaning.ended)
        scope_.notImplemented(node, variableInStruct);
    return meaning == Meaning.unset
        ? laterMeaning(elaboration, scope_, use, node)
        : meaning;
}


private enum variableInStruct = "a variable of a function in a struct";


// Whether a struct is between the instance of `scope_` and `outer`, an instance
// around it.
private bool isInStruct(Lookup)(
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
    const name = scope_.node(node).name;
    const identifier = scope_.identifierOf(name);
    // `auto`: it goes out.
    auto place = UsePlace(innermost, scope_.module_, scope_.positionOf(node));
    while (!place.instance.isNone) {
        const outer = elaboration.scopeOf(place.instance);
        const position = place.positionIn(elaboration);
        const meaning = meaningAround(
            elaboration,
            outer,
            identifier,
            position,
        );
        if (meaning != Meaning.unset) {
            const isOutside = meaning.isLocal
                && isInStruct(elaboration, scope_, place.instance);
            if (isOutside)
                scope_.notImplemented(node, variableInStruct);
            if (!isReadLater(elaboration, scope_, node, innermost, outer))
                checkOrder(elaboration, outer, identifier, position);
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
        const definition = place.goOut(elaboration);
        if (definition.isNone)
            continue;
        const parameter = parameterAround(elaboration, definition, identifier);
        if (parameter != Meaning.unset)
            return parameter;
    }
    const meaning = place.module_ == scope_.module_
        ? moduleMeaning(elaboration, scope_, name, node)
        : moduleMeaningAt(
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


// Stops when `identifier`, which the text at the byte `position` uses and D
// reads in the order of the text, has its meaning from a mixin or a `static if`
// of the block of `scope_` that is after the use: D did not have the name yet.
private void checkOrder(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in uint position,
) {
    // The rules that call it for each node stay small without its code.
    pragma(inline, false);

    import snakebite.frontends.rules.mixins: isMixedBefore;

    const template_ = elaboration.instance(scope_.instance).template_;
    // A name of a function is not known before its declaration.
    if (scope_.template_(template_).isFunction)
        return;
    // D reads it now too. A loop can have given the name before.
    if (elaboration.isReached(scope_, position))
        return;
    bool isAfter;
    foreach (name; elaboration.namesWith(scope_, identifier)) {
        if (name.isParameter
                || elaboration.meaningIn(scope_, name.slot) == Meaning.unset)
            continue;
        const isLater = name.kind == TemplateName.Kind.conditional
            && name.isDeclaredAfter(position);
        if (!isLater)
            return;
        isAfter = true;
    }
    if (isAfter || !isMixedBefore(elaboration, scope_, identifier, position))
        scope_.notImplementedAt(position, laterDeclared);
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

    // Whether a mixin that D runs now can declare the name.
    bool runsMixin(in InstanceIndex instance) {
        return elaboration.readsInOrder(instance) && !elaboration.isInOperand;
    }

    // Not `auto`, which is `const` here: they go out.
    InstanceIndex around = scope_.instance;
    ModuleIndex module_ = scope_.module_;
    for (; !around.isNone; around = elaboration.instance(around).outer) {
        const outer = elaboration.scopeOf(around);
        const canGet = elaboration.readsInOrder(around)
            ? runsMixin(around) && elaboration.isOpen(around)
                && hasWaitingMixin(elaboration, outer)
            : elaboration.hasLaterBlock(outer);
        if (canGet)
            scope_.notImplementedAt(position, laterName);
        if (!elaboration.instance(around).mixin_.isNone)
            module_ = elaboration.mixinOf(around).module_;
    }
    const outermost = elaboration.scopeOf(module_);
    const canGet = elaboration.readsInOrder(InstanceIndex.init)
        ? runsMixin(InstanceIndex.init) && outermost.hasWaitingMixin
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
// of the template.
private Meaning meaningAround(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in uint position,
) {
    import snakebite.frontends.rules.mixins: mixedMeaning;

    const own = ownMeaning(elaboration, scope_, identifier, position);
    if (own != Meaning.unset)
        return own;
    const mixed = mixedMeaning(elaboration, scope_, identifier, position);
    return mixed == Meaning.unset
        ? namedMeaning(
            elaboration,
            scope_,
            identifier,
            position,
            AreParameters.yes,
        )
        : mixed;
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
    elaboration.checkStackAt(scope_, position);
    elaboration.bindName(scope_.module_, name, Meaning.inProgress);
    const meaning = found(elaboration, scope_, name, position);
    // The text after a mixin can use the names that this declares. A name that
    // the module declares already keeps its error.
    const canChange = !meaning.isValid
        && (scope_.isWaiting || elaboration.numModuleMixinsInProgress != 0)
        && elaboration.firstDeclaration(scope_, name).isNone;
    elaboration.bindName(
        scope_.module_,
        name,
        canChange ? Meaning.unset : meaning,
    );
    if (canChange)
        stopAtLaterName(
            elaboration,
            elaboration.scopeOf(scope_.module_),
            position,
        );
    return meaning;
}


// Searches the module, then what it imports, and then the module `object`.
private Meaning found(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
    in uint position,
) {
    import snakebite.frontends.rules.mixins: mixedInModule;
    import snakebite.frontends.rules.modulenames: startOfImport;

    const outermost = elaboration.scopeOf(scope_.module_);
    const own = declaredMeaning(elaboration, outermost, name);
    if (own != Meaning.unset)
        return own;
    const mixed =
        mixedInModule(elaboration, outermost, scope_.identifierOf(name));
    if (mixed != Meaning.unset)
        return mixed;
    if (scope_.hasHiddenNames)
        scope_.notImplementedAt(position, hiddenName);

    const identifier = scope_.identifierOf(name);
    const start =
        startOfImport(elaboration, outermost, identifier, position);
    if (start != Meaning.unset)
        return start;
    if (elaboration.startsModuleName(identifier))
        scope_.notImplementedAt(position, "the name of a module or a package");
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


private enum laterName =
    "a name that only a later mixin or `static if` can declare";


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
        if (isSame && !meaning.isValue) {
            if (meaning.isSymbol)
                elaboration.noteImportedTwice(meaning);
            continue;
        }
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
package bool isActive(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in ConditionIndex condition,
) {
    import snakebite.frontends.rules.compiletime: staticCondition;

    if (condition.isNone)
        return true;
    const state = scope_.condition(condition).state;
    if (state != Condition.State.unknown)
        return state == Condition.State.taken;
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
    const isTaken = truth.get != item.isElse;
    elaboration.setState(
        scope_.module_,
        condition,
        isTaken ? Condition.State.taken : Condition.State.left,
    );
    return isTaken;
}


// The meaning of a name that a selective import binds.
package Meaning boundMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Declaration binding,
) {
    const from = elaboration.importedModule(scope_.module_, binding.import_);
    const identifier = scope_.identifierOf(binding.importedName);
    const meaning =
        publicMeaning(elaboration, scope_.module_, from, identifier);
    return meaning == Meaning.unset ? Meaning.invalid : meaning;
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
package Meaning publicMeaning(Lookup)(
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
        case private_, protected_:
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
