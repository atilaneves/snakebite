module snakebite.frontends.rules.declarations;


private:


import snakebite.frontends.rules.aliases: aliasedMeaning;
import snakebite.frontends.rules.compiletime: meaningOf, staticCondition;
import snakebite.frontends.rules.deduction: Parameters;
import snakebite.frontends.rules.elaboration:
    Elaboration, orderOfAnalysis, Reads, Scope;
import snakebite.frontends.rules.meanings: Meaning, Symbol;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.numbers:
    DeclarationIndex, MemberSlot, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    AliasParts, EnumConstantParts, Node, ParameterUse, StaticForeachParts,
    StaticIfParts, TemplateParameterParts, TemplateParts;
import std.typecons: Nullable;


// What the declaration `index` of the module of `scope_` declares.
package Meaning moduleDeclaration(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in DeclarationIndex index,
) {
    import snakebite.failure.report: internalFailure;
    import std.conv: text;

    elaboration.demandDeclaration(scope_.module_, index);
    const declaration = scope_.declaration(index);
    const node = declaration.node;
    const kind = scope_.node(node).kind;
    final switch (kind) with (Node.Kind) {
        case alias_, enumConstant, template_, aggregate, enumType,
                staticVariable: {
            const atDeclaration = elaboration.analyseAt(scope_, declaration.start);
            return declared(elaboration, scope_, node);
        }
        case templateMixin:
            return namedMixin(elaboration, scope_, node);
        case missing:
            elaboration.stopAt(scope_, node);
        case basicType, name, parameter, integer, boolean, absent, break_,
                continue_, breakTo, continueTo, goto_, gotoDefault, slot,
                plainName, null_, floating_, string_, dollar, obsoleteType,
                typeKeyword, templateRecord, importedName, functionLiteral,
                foreachForm, variableRecord, variable, uninitialized, compound,
                expression, if_, while_, do_, for_, switch_, finalSwitch, case_,
                caseRange, default_, gotoCase, label, foreach_, return_,
                throw_, comma,
                assign, with_, conditional, andAnd, orOr, binary, unary, not,
                prefixStep, postfixStep, cast_, call, addressOf, dereference,
                moduleScope, dot, instance, index, slice, arrayLiteral,
                qualified, pointer, functionType, parameterType, namedArgument,
                typeof_, vector, is_, traits, enumMember, bases, super_, new_,
                typeid_, successor, field, templateParameter, aliasAssign,
                staticIf, staticForeach, staticAssert, assert_, attribute,
                fullImport, message, lateName, mixedPart, expansion, fileName,
                lineNumber, scopeGuard, tryFinally:
            internalFailure(text(kind, " is not a declaration of a module"));
    }
}


// The names of the mixin at `node`, a mixin of the module that has a name.
private Meaning namedMixin(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    foreach (index; elaboration.moduleMixins) {
        const mixin_ = elaboration.mixinOf(index);
        if (mixin_.module_ == scope_.module_ && mixin_.node == node)
            return Meaning(index);
    }
    scope_.notImplemented(node, orderOfAnalysis);
}


// The meaning of the alias, the constant, the type or the template at `node`.
private Meaning declared(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in IsConditional isConditional = IsConditional.no,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.aggregates: aggregateType;
    import snakebite.frontends.rules.enums: declaredEnum = enumType;
    import snakebite.frontends.rules.variables: declaredVariable;
    import std.conv: text;

    const kind = scope_.node(node).kind;
    final switch (kind) with (Node.Kind) {
        case template_:
            return elaboration.ofSymbol(
                Symbol(
                    scope_.module_,
                    templateOf(scope_, node),
                    scope_.instance,
                    // The other branches of a `static if` can have its
                    // overloads.
                    /*isAlone*/ isConditional,
                ),
            );
        case alias_: {
            const parts = scope_.parts!AliasParts(node);
            return isAliasThis(scope_, node)
                ? aliasThisTarget(elaboration, scope_, parts.value)
                : aliasedMeaning(elaboration, scope_, parts.value);
        }
        case enumType:
            return declaredEnum(elaboration, scope_, node);
        case aggregate:
            return aggregateType(elaboration, scope_, node);
        case staticVariable:
            return declaredVariable(elaboration, scope_, node);
        case enumConstant: {
            const parts = scope_.parts!EnumConstantParts(node);
            return constantMeaning(
                elaboration,
                scope_,
                parts.type,
                parts.value,
            );
        }
        case basicType, name, parameter, integer, boolean, absent, break_,
                continue_, breakTo, continueTo, goto_, gotoDefault, slot,
                plainName, null_, floating_, string_, dollar, obsoleteType,
                typeKeyword, templateRecord, importedName, functionLiteral,
                foreachForm, variableRecord, namedArgument, with_, missing,
                variable, uninitialized, compound, expression, if_, while_, do_,
                for_, switch_, finalSwitch, case_, caseRange, default_,
                gotoCase, label, foreach_, return_, throw_, comma, assign,
                conditional,
                andAnd, orOr, binary, unary, not, prefixStep, postfixStep,
                cast_, call, addressOf, dereference, moduleScope, dot, instance,
                index, slice, arrayLiteral, qualified, pointer, functionType,
                parameterType, typeof_, vector, is_, traits, enumMember, bases,
                super_, new_, typeid_, successor, field, templateParameter,
                aliasAssign, staticIf, staticForeach, staticAssert, assert_,
                attribute, fullImport, message, lateName, mixedPart, expansion,
                templateMixin, fileName, lineNumber, scopeGuard, tryFinally:
            internalFailure(
                text(kind, " declares no alias, constant or template"),
            );
    }
}

private bool isAliasThis(in Scope scope_, in NodeIndex node)
    @safe @nogc nothrow pure
{
    import snakebite.frontends.syntax.declarations: aliasThisIdentifier;

    return scope_.node(node).kind == Node.Kind.alias_
        && scope_.identifierAt(scope_.parts!AliasParts(node).name)
            == aliasThisIdentifier;
}


private Meaning aliasThisTarget(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: aggregateOfMembers, memberOf;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    const owner = aggregateOfMembers(elaboration, scope_.instance);
    if (owner.isNull)
        scope_.notImplemented(node, "`alias this` without an aggregate");
    const name = scope_.identifierAt(node);
    const target = memberOf(elaboration, owner.get, name, scope_, node);
    if (!target.isValid)
        return Meaning.invalid;
    if (!target.isField)
        scope_.notImplemented(node, "`alias this` to something other than a field");
    const type = elaboration.field(target.field).type;
    if (conversionOf(elaboration, owner.get, type) != Match.none)
        return Meaning.invalid;
    return target;
}


// The value at `valueNode` of a constant with the type at `typeNode`, which
// can be absent.
package Meaning constantMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex typeNode,
    in NodeIndex valueNode,
) {
    import snakebite.frontends.rules.compiletime: valueMeaningOf;

    if (scope_.isAbsent(typeNode)) {
        const inside = scope_.reading(Reads.whatDecides);
        const value = valueMeaningOf(elaboration, inside, valueNode);
        return inferredConstant(elaboration, inside, valueNode, value);
    }
    const type = constantType(elaboration, scope_, typeNode);
    return type.isNull
        ? Meaning.invalid
        : typedConstant(elaboration, scope_, valueNode, type.get);
}


// Checks a constant whose type comes from its value.
package imported!"snakebite.frontends.rules.meanings".Meaning inferredConstant(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex valueNode,
    in imported!"snakebite.frontends.rules.meanings".Meaning value,
) {
    import snakebite.frontends.rules.checking: checkedType;
    import snakebite.frontends.rules.mixins: unmixed;
    import snakebite.frontends.rules.variables: checkNamedIsTyped;

    const part = unmixed(elaboration, scope_, valueNode);
    if (part.isNone)
        return Meaning.invalid;
    const item = scope_.node(part);
    // Nothing asks for a constant of a function before the function does.
    const isCallOutside = item.kind == Node.Kind.call
        && (scope_.instance.isNone
            || !elaboration.templateOf(scope_.instance).isFunction);
    const hasOnlyType = !value.isValid
        && (item.isOperator || isCallOutside)
        && !checkedType(elaboration, scope_, valueNode).isNull;
    // dmd finds this error, such as `1 / 0`, after it reads all the
    // declarations. A test that asked for the constant before hides it.
    if (hasOnlyType && canHaveTest(elaboration, scope_))
        scope_.notImplemented(
            valueNode,
            "a constant with no value in a module that has a test",
        );
    if (!value.isValue)
        return Meaning.invalid;
    const type = elaboration.valueOf(value).type;
    if (type.isFixed)
        checkNamedIsTyped(elaboration, scope_, part);
    // A trait does not see such a constant as a function.
    if (elaboration.kindOf(type) == TypeTable.Kind.functionLiteral)
        scope_.notImplemented(valueNode, "a constant that is a function");
    // Only a parameter or a variable of a function can be `inout`.
    return elaboration.hasInout(type) ? Meaning.invalid : value;
}


private imported!"std.typecons".Nullable!(
    imported!"snakebite.frontends.rules.typetable".Type,
) constantType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: typeAt;

    const type = typeAt(elaboration, scope_, node);
    return type.isNull || elaboration.hasInout(type.get) ? typeof(return).init : type;
}


private imported!"snakebite.frontends.rules.meanings".Meaning typedConstant(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex value,
    in imported!"snakebite.frontends.rules.typetable".Type type,
) {
    import snakebite.frontends.rules.checking: convertedMeaningAt;
    import snakebite.frontends.rules.enums: firstOfType;

    return scope_.isAbsent(value)
        ? firstOfType(elaboration, scope_, value, type)
        : convertedMeaningAt(elaboration, scope_, value, type);
}


// Whether the module can have an `is()` or a `__traits()` that hides an error in
// the module. Modules that import each other can also have such a test.
package bool canHaveTest(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import snakebite.frontends.rules.analysisorder: canImport;

    return scope_.hasTest
        || canImport(elaboration, scope_.module_, scope_.module_);
}


// Whether the text of the module that was read has an `is()` or a `__traits()`.
private bool hasTest(in Scope scope_) @safe {
    import std.algorithm.searching: any;

    return scope_.nodeIndices.any!((index) {
        const kind = scope_.node(index).kind;
        return kind == Node.Kind.is_ || kind == Node.Kind.traits;
    });
}


// Reads the declarations in the compound node `body_` for the instance of
// `scope_`, in the order of the text. The result says whether they are valid.
package bool declare(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex body_,
) {
    return declare(elaboration, scope_, body_, IsConditional.no);
}


// Whether an instance can be without the declaration.
package enum IsConditional : bool {
    no,
    yes,
}


private bool declare(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex body_,
    in IsConditional isConditional,
) {
    // Each instance with a block and each `static if` comes here.
    pragma(inline, true);

    addAggregateMembers(elaboration, scope_, body_, isConditional);
    // The declarations before an import see its names too.
    foreach (node; scope_.children(body_))
        if (scope_.node(node).kind == Node.Kind.fullImport)
            importInto(elaboration, scope_, node);
    foreach (node; scope_.children(body_)) {
        elaboration.reach(node);
        if (!declareOne(elaboration, scope_, node, isConditional))
            return false;
    }
    return true;
}


// All members of the body enter scope before D checks any of them. For a
// conditional branch this happens only when D selects that branch.
private void addAggregateMembers(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex body_,
    in IsConditional isConditional,
) {
    import snakebite.frontends.rules.aggregates: aggregateOfMembers;

    const aggregate = aggregateOfMembers(elaboration, scope_.instance);
    if (aggregate.isNull)
        return;
    // `auto`: these declarations go into the aggregate's member slots.
    auto members = &elaboration.aggregateOf(aggregate.get).memberDeclarations;
    foreach (node; scope_.children(body_)) {
        const item = scope_.node(node);
        if (!declaresMember(item))
            continue;
        const slot = item.memberSlot;
        if (!slot.isNone && slot !in *members)
            (*members)[slot] = MemberDeclaration(node, isConditional);
    }
}


private bool declaresMember(
    in imported!"snakebite.frontends.syntax.representation".Node item,
) @safe @nogc nothrow pure {
    return item.declaresMember || item.kind == Node.Kind.templateMixin;
}


// Reads the declaration at `node` for the instance of `scope_`. The result says
// whether it is valid.
package bool declareOne(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in IsConditional isConditional = IsConditional.no,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.aggregates: isValidAggregate, memberCondition;
    import snakebite.frontends.rules.attributes: isValidAttribute;
    import snakebite.frontends.rules.completeness: pauseDeclaration;
    import snakebite.frontends.rules.enums: hasValidMembers;
    import snakebite.frontends.rules.mixins:
        declareMixed, isSecondDeclaration, mixesIntoAggregate;
    import snakebite.frontends.rules.nesting: nestingAfterBlock;
    import snakebite.frontends.syntax.restored: setUntilEnd;
    import snakebite.frontends.rules.variables: isValidVariable;
    import std.conv: text;

    if (isSecondDeclaration(elaboration, scope_, node))
        return false;
    const item = scope_.node(node);
    final switch (item.kind) with (Node.Kind) {
        case alias_, enumConstant, importedName:
            return declareMember(elaboration, scope_, node, isConditional);
        case template_:
            if (scope_.template_(templateOf(scope_, node)).isFunction
                    && mixesIntoAggregate(elaboration, scope_))
                scope_.notImplemented(node, "a method from a template mixin");
            return declareMember(elaboration, scope_, node, isConditional)
                && hasValidBody(elaboration, scope_, node);
        case enumType:
            return declareMember(elaboration, scope_, node, isConditional)
                && hasValidMembers(
                    elaboration,
                    elaboration.meaningIn(scope_, item.memberSlot).type,
                );
        case aggregate:
            if (mixesIntoAggregate(elaboration, scope_))
                scope_.notImplemented(node, "a member type from a template mixin");
            return declareMember(elaboration, scope_, node, isConditional)
                && isValidAggregate(
                    elaboration,
                    elaboration.meaningIn(scope_, item.memberSlot).type,
                );
        case staticVariable:
            if (mixesIntoAggregate(elaboration, scope_))
                scope_.notImplemented(node, "a member variable from a template mixin");
            return declareMember(elaboration, scope_, node, isConditional)
                && isValidVariable(
                    elaboration,
                    elaboration.meaningIn(scope_, item.memberSlot).variable,
                );
        // The rules read the fields before.
        case field:
            return true;
        case aliasAssign: {
            const value = scope_.firstChild(node);
            const meaning = aliasedMeaning(elaboration, scope_, value);
            elaboration.bind(scope_, item.memberSlot, meaning);
            return meaning.isValid;
        }
        case staticIf: {
            const parts = scope_.parts!StaticIfParts(node);
            const truth = memberCondition(elaboration, scope_, node);
            if (truth.isNull)
                return false;
            const chosen = truth.get ? parts.body_ : parts.else_;
            return scope_.isAbsent(chosen)
                || declare(elaboration, scope_, chosen, IsConditional.yes);
        }
        case staticForeach:
            return declareEach(elaboration, scope_, node);
        case staticAssert: {
            const later = elaboration.readLater;
            const condition = scope_.firstChild(node);
            const outer = scope_.isInCode
                ? elaboration.nesting
                : nestingAfterBlock(elaboration.nesting);
            const nesting = elaboration.nesting.setUntilEnd(outer);
            scope pause = pauseDeclaration(elaboration, scope_.instance);
            const truth =
                staticCondition(elaboration, scope_.detached, condition);
            const isTrue = !truth.isNull && truth.get;
            if (!isTrue && elaboration.hasLaterBlock(scope_))
                scope_.notImplemented(
                    node,
                    "a `static assert` that a later mixin can change",
                );
            return isTrue;
        }
        case expansion, templateMixin:
            return declareMixed(elaboration, scope_, node);
        case fullImport:
            importInto(elaboration, scope_, node);
        case message:
            elaboration.noteMessage(scope_, node);
            return true;
        case attribute:
            return isValidAttribute(elaboration, scope_, node);
        case missing:
            elaboration.stopAt(scope_, node);
        case variable, uninitialized:
            scope_.notImplemented(node, "a variable in a mixin of this scope");
        case basicType, name, parameter, integer, boolean, absent, break_,
                continue_, breakTo, continueTo, goto_, gotoDefault, slot,
                plainName, null_, floating_, string_, dollar, obsoleteType,
                typeKeyword, templateRecord, functionLiteral, foreachForm,
                variableRecord, compound, expression, if_, while_, do_, for_,
                switch_, finalSwitch, case_, caseRange, default_, gotoCase,
                label, foreach_, return_, throw_, comma, assign, with_,
                conditional,
                andAnd, orOr, binary, unary, not, prefixStep, postfixStep,
                cast_, call, addressOf, dereference, moduleScope, dot, instance,
                index, slice, arrayLiteral, qualified, pointer, functionType,
                parameterType, namedArgument, typeof_, vector, is_, traits,
                enumMember, successor, templateParameter, assert_, lateName,
                mixedPart, super_, new_, typeid_, bases, fileName, lineNumber,
                scopeGuard, tryFinally:
            internalFailure(
                text(item.kind, " is not a declaration of a template"),
            );
    }
}


// Whether the template at `node`, which `scope_` declares, is valid when it is
// a function. D reads the body of such a function in the block of a template. It
// reads those of the functions of a struct later, and that of a template only
// for an instance.
private bool hasValidBody(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.requests: demandPlain;
    import snakebite.frontends.syntax.representation: Template;

    const template_ = templateOf(scope_, node);
    if (scope_.template_(template_).form != Template.Form.function_
            || elaboration.templateOf(scope_.instance).hasMembers)
        return true;
    if (!scope_.template_(template_).startRole.isNull)
        scope_.notImplemented(
            node,
            "a function that starts the program, in a template or a mixin",
        );
    const symbol =
        elaboration.meaningIn(scope_, scope_.node(node).memberSlot);
    return demandPlain(elaboration, scope_, symbol, template_).isValid;
}


// Imports the module of the import at `node`, which is in what `scope_` has,
// also when nothing uses it: dmd reads each module that an instance imports,
// and reports the errors in it.
private noreturn importInto(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    elaboration.importedModule(scope_.module_, scope_.node(node).import_);
    scope_.notImplemented(node, "an import of a full module in a template");
}


// Reads the declaration at `node` of a member. A use before it can have asked
// for its meaning already. The result says whether it is valid.
private bool declareMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in IsConditional isConditional,
) {
    import snakebite.frontends.rules.mixins: checkUses, secondDeclaration;
    import snakebite.frontends.rules.names: checkMissingName;

    const item = scope_.node(node);
    const isTemplate = item.kind == Node.Kind.template_;
    if (isTemplate) {
        checkOverloads(elaboration, scope_, node, isConditional);
        if (!hasValidParameters(elaboration, scope_, node))
            return false;
    }
    const known = elaboration.meaningIn(scope_, item.memberSlot);
    // The rules read the fields before.
    const isForwarding = isAliasThis(scope_, node);
    if (known.isField && !isForwarding)
        return false;
    const isKnown = known != Meaning.unset;
    const first = isKnown || isConditional
        ? visibleMemberAt(elaboration, scope_, item.memberSlot)
        : node;
    const isSecond = first != node && (!isConditional || isKnown || !first.isNone);
    // The names of a module are not noted, and only a mixin adds to them.
    const canBeUsed = elaboration.hasNotedUses
        || (isConditional && elaboration.hasMixins);
    if (canBeUsed)
        checkUses(elaboration, scope_, node);
    if (!isSecond) {
        if (known != Meaning.unset && !known.isValid)
            scope_.notImplemented(node, errorBefore);
        if (!isKnown && item.kind == Node.Kind.enumConstant) {
            const deferred = deferAggregateConstant(elaboration, scope_, node);
            if (!deferred.isNull)
                return deferred.get;
        }
        const isValid = isKnown || declareName(
            elaboration,
            scope_,
            node,
            isConditional,
        ).isValid;
        if (isValid)
            return true;
        if (item.kind == Node.Kind.importedName) {
            const binding = scope_.declaration(item.importedDeclaration);
            checkMissingName(scope_, binding);
        }
        return false;
    }
    // The first template has the next ones as its overloads.
    if (isTemplate && !first.isNone
            && scope_.node(first).kind == Node.Kind.template_)
        return true;
    // The one for each element of a loop is an overload too.
    if (isTemplate)
        scope_.notImplemented(node, "overloads that a loop declares");
    // Two imports can give the same thing to a name.
    if (item.kind == Node.Kind.importedName)
        scope_.notImplemented(node, secondDeclaration);
    if (isForwarding)
        return known == declared(elaboration, scope_, node);
    return item.kind == Node.Kind.alias_
        && isSameAlias(elaboration, scope_, node, first);
}


// The source of an aggregate member whose name is in scope.
package struct MemberDeclaration {
    private NodeIndex _node;
    private IsConditional _conditional;
    // An explicitly typed constant can enter scope before D needs its value.
    private Nullable!Type _deferredType;
}


// Null when this constant needs its value at the declaration.
private imported!"std.typecons".Nullable!bool deferAggregateConstant(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
) {
    import std.typecons: nullable;

    const slot = scope_.node(node).memberSlot;
    // `auto`: the checked type belongs to this declaration.
    auto declaration = aggregateMemberAt(elaboration, scope_, slot);
    const parts = scope_.parts!EnumConstantParts(node);
    if (declaration is null || scope_.isAbsent(parts.type))
        return typeof(return).init;
    const type = constantType(elaboration, scope_, parts.type);
    if (type.isNull)
        return nullable(false);
    declaration._deferredType = type;
    return nullable(true);
}


// Checks the initializers that no earlier declaration needed.
package bool readDeferredConstants(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.rules.typetable".Type type,
) {
    import std.algorithm.iteration: filter;
    import std.algorithm.sorting: sort;
    import std.array: array;

    // `auto`: the declarations are read in source order.
    auto constants = elaboration.aggregateOf(type).memberDeclarations.values
        .filter!(member => !member._deferredType.isNull).array;
    constants.sort!((first, second) => scope_.source.isBefore(
        scope_.positionOf(first._node), scope_.positionOf(second._node),
    ));
    foreach (constant; constants) {
        const slot = scope_.node(constant._node).memberSlot;
        const known = elaboration.meaningIn(scope_, slot);
        if (known == Meaning.unset) {
            if (!declareConstant(elaboration, scope_, constant).isValid)
                return false;
        } else if (!known.isValid)
            scope_.notImplemented(constant._node, errorBefore);
    }
    elaboration.aggregateOf(type).memberDeclarations = null;
    return true;
}


private imported!"snakebite.frontends.rules.meanings".Meaning declareConstant(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in MemberDeclaration constant,
) {
    elaboration.checkStack(scope_, constant._node);
    const item = scope_.node(constant._node);
    const parts = scope_.parts!EnumConstantParts(constant._node);
    elaboration.bind(scope_, item.memberSlot, Meaning.inProgress);
    const value =
        typedConstant(elaboration, scope_, parts.value, constant._deferredType.get);
    elaboration.bind(scope_, item.memberSlot, value);
    return value;
}


private MemberDeclaration* aggregateMemberAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".MemberSlot slot,
) {
    import snakebite.frontends.rules.aggregates: aggregateOfMembers;

    const aggregate = aggregateOfMembers(elaboration, scope_.instance);
    return aggregate.isNull
        ? null
        : slot in elaboration.aggregateOf(aggregate.get).memberDeclarations;
}


private imported!"snakebite.frontends.syntax.numbers".NodeIndex visibleMemberAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".MemberSlot slot,
) {
    const member = aggregateMemberAt(elaboration, scope_, slot);
    return member is null ? memberAt(elaboration, scope_, slot) : member._node;
}


// An error is no error of the program for dmd when a test found it before.
package enum errorBefore =
    "an error in a declaration that something used before it";


// Whether D permits the alias at `node` after another declaration of its name,
// which is at `first`, or none for one in a `static if` or a loop. For D, an
// alias of a function or of a template adds that to the ones with the name, so
// it can add the same one again. An alias of another thing adds nothing.
private bool isSameAlias(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in NodeIndex first,
) {
    const slot = scope_.node(node).memberSlot;
    const bound = elaboration.meaningIn(scope_, slot);
    // The first one can be after the `static if` that this one is in.
    const known = bound == Meaning.unset
        ? demandMember(elaboration, scope_, slot)
        : bound;
    if (!known.isSymbol)
        return false;
    const value = scope_.parts!AliasParts(node).value;
    const meaning = aliasedMeaning(elaboration, scope_, value);
    if (!meaning.isSymbol)
        return false;
    const isOfAlias =
        first.isNone || scope_.node(first).kind == Node.Kind.alias_;
    if (meaning != known || !isOfAlias)
        scope_.notImplemented(node, "overloads that an alias declares");
    return true;
}


// Stops when an instance can be without one of the overloads of the template
// at `node`: the parser makes a chain of all of them.
private void checkOverloads(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in IsConditional isConditional,
) {
    const template_ = templateOf(scope_, node);
    // Not `auto`, which is `const` here: it goes over the overloads.
    TemplateIndex next = scope_.template_(template_).nextOverload;
    if (next.isNone && !isConditional)
        return;
    const owner = elaboration.instance(scope_.instance).template_;
    const slot = scope_.node(node).memberSlot;
    // `auto`: the loop changes it.
    auto isOnly = true;
    foreach (other; scope_.children(scope_.bodyOf(owner))) {
        const item = scope_.node(other);
        if (item.kind != Node.Kind.template_ || item.memberSlot != slot)
            continue;
        isOnly = isOnly && other == node;
        if (templateOf(scope_, other) == next)
            next = scope_.template_(next).nextOverload;
    }
    const hasUnseen = !isConditional && !next.isNone;
    if (hasUnseen || (isConditional && !isOnly))
        scope_.notImplemented(node, "an overload in a `static if`");
    if (!isConditional)
        return;
    // Another branch can have a function with this name, but no other branch
    // that the instance has.
    const known = elaboration.meaningIn(scope_, slot);
    const isOther = known.isSymbol
        && elaboration.symbolOf(known).template_ != template_;
    if (isOther)
        scope_.notImplemented(node, "an overload in a `static if`");
}


// The template that the node `node` declares.
package TemplateIndex templateOf(in Scope scope_, in NodeIndex node)
    @safe @nogc nothrow pure
{
    return scope_.node(scope_.parts!TemplateParts(node).record).template_;
}


// Whether the parameters of the template that the node `node` declares are
// valid. dmd reads the type of a value and a specialisation when it reads the
// declaration, unless they depend on the arguments.
package bool hasValidParameters(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.instances: Instance;
    import snakebite.frontends.rules.nesting: originAround;

    const template_ = templateOf(scope_, node);
    // A use of a name in a parameter says how many templates are between it and
    // the declaration of the name, and this template is the first one. So the
    // search for the name starts in an instance of it, as for each other use.
    const made = Instance(
        module_: scope_.module_,
        template_: template_,
        outer: scope_.instance,
    );
    const origin = originAround(elaboration, scope_.instance);
    const index = elaboration.addInstance(made, /*numSlots*/ 0, origin);
    const parameters =
        Parameters(elaboration.scopeOf(index), scope_.parametersOf(template_));
    foreach (parameter; parameters.nodes.save)
        if (!isValidParameter(elaboration, parameters, parameter))
            return false;
    return true;
}


private bool isValidParameter(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.mixins: checkNoMixin;

    const scope_ = parameters.scope_;
    const parts = scope_.parts!TemplateParameterParts(node);
    checkNoMixin(scope_, parts.type);
    checkNoMixin(scope_, parts.specialisation);
    final switch (scope_.node(node).parameterUse.kind)
            with (ParameterUse.Kind) {
        case type:
            return isDependentOrType(
                elaboration,
                parameters,
                parts.specialisation,
            );
        case value:
            if (!parameters.areIn(parts.type))
                return isDependentOrType(elaboration, parameters, parts.type);
            checkParameterType(parameters, parts.type);
            return true;
        case alias_:
            const pattern = parts.specialisation;
            return scope_.isAbsent(pattern) || parameters.areIn(pattern)
                || meaningOf(elaboration, scope_, pattern).isValid;
        case sequence:
            return true;
    }
}


// Whether the part of a parameter at `node`, which can be absent, is a type or
// a sequence, or has a parameter in it.
private bool isDependentOrType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
) {
    const scope_ = parameters.scope_;
    if (scope_.isAbsent(node) || parameters.areIn(node))
        return true;
    const meaning = meaningOf(elaboration, scope_, node);
    return meaning.isType || meaning.isSequence;
}


// dmd reads the type of a value parameter also when it has a parameter in it,
// and refuses some of them, such as `T.x`. Stops unless the type at `node` is
// one that dmd accepts.
private void checkParameterType(in Parameters parameters, in NodeIndex node)
    @safe
{
    const scope_ = parameters.scope_;
    foreach (parameter; parameters.nodes.save) {
        const use = scope_.node(parameter).parameterUse;
        if (use.kind != ParameterUse.Kind.type
                && parameters.isIn(use.slot, node))
            scope_.notImplemented(node, typeOfValueParameter);
    }
    foreach (item; scope_.tree(node))
        if (item.kind != Node.Kind.slot && item.kind != Node.Kind.qualified
                && item.kind != Node.Kind.pointer
                && item.kind != Node.Kind.slice
                && item.kind != Node.Kind.absent)
            scope_.notImplemented(node, typeOfValueParameter);
}


private enum typeOfValueParameter = "this type of a value parameter";


// Gives the slot of the declaration at `node` its meaning.
private Meaning declareName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in IsConditional isConditional = IsConditional.no,
) {
    import snakebite.frontends.rules.aggregates:
        aggregateOfMembers, demandFields;
    import snakebite.frontends.rules.completeness: startDeclaration;
    import snakebite.frontends.rules.names: boundMeaning;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    const item = scope_.node(node);
    const aggregate = aggregateOfMembers(elaboration, scope_.instance);
    const atDeclaration = elaboration.analyseAt(aggregate);
    elaboration.checkStack(scope_, node);
    if (item.kind == Node.Kind.field) {
        demandFields(elaboration, aggregate.get);
        return elaboration.meaningIn(scope_, item.memberSlot);
    }
    scope declaration = startDeclaration(elaboration, scope_.instance);
    // The declaration is no part of the operand that asks for it.
    const outerIsInOperand = elaboration.isInOperand.setUntilEnd(false);
    elaboration.bind(scope_, item.memberSlot, Meaning.inProgress);
    const meaning = item.kind == Node.Kind.importedName
        ? boundMeaning(
            elaboration,
            scope_,
            scope_.declaration(item.importedDeclaration),
        )
        : declared(elaboration, scope_, node, isConditional);
    elaboration.bind(scope_, item.memberSlot, meaning);
    return meaning;
}


// The meaning of the member of the instance of `scope_` with the slot `slot`,
// which nothing asked for yet, or `Meaning.unset` when the instance may not
// have it.
package Meaning demandMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in MemberSlot slot,
) {
    import snakebite.frontends.rules.aggregates:
        Aggregate, aggregateOfMembers, demandFields, readDeclarations,
        readFields;

    const member = aggregateMemberAt(elaboration, scope_, slot);
    if (member !is null && !member._deferredType.isNull)
        return declareConstant(elaboration, scope_, *member);
    const node = member is null ? memberAt(elaboration, scope_, slot) : member._node;
    if (!node.isNone) {
        if (scope_.node(node).kind == Node.Kind.templateMixin)
            scope_.notImplemented(node, orderOfAnalysis);
        const isConditional = member is null ? IsConditional.no : member._conditional;
        return declareName(elaboration, scope_, node, isConditional);
    }
    const aggregate = aggregateOfMembers(elaboration, scope_.instance);
    // It can be in a `static if`.
    if (aggregate.isNull)
        return Meaning.unset;
    const fields = readFields(elaboration, aggregate.get);
    if (fields == Aggregate.State.inProgress
            && isField(elaboration, scope_, slot))
        demandFields(elaboration, aggregate.get);
    if (elaboration.meaningIn(scope_, slot) == Meaning.unset)
        readDeclarations(elaboration, aggregate.get);
    return elaboration.meaningIn(scope_, slot);
}


// Whether a field in the block of the instance of `scope_` has `slot`.
private bool isField(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in MemberSlot slot,
) {
    import std.algorithm.searching: any;

    const template_ = elaboration.instance(scope_.instance).template_;
    return scope_.tree(scope_.bodyOf(template_))
        .any!(item => item.kind == Node.Kind.field && item.memberSlot == slot);
}


// Whether each instance with the block of `scope_` has a declaration for
// `slot`.
package bool hasMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in MemberSlot slot,
) {
    return !memberAt(elaboration, scope_, slot).isNone;
}


// The declaration for `slot` that is not in a `static if`, or none.
package NodeIndex memberAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in MemberSlot slot,
) {
    const template_ = elaboration.instance(scope_.instance).template_;
    const body_ = scope_.bodyOf(template_);
    if (body_.isNone)
        return NodeIndex.init;
    foreach (node; scope_.children(body_)) {
        const item = scope_.node(node);
        const isOwn = declaresMember(item) && item.memberSlot == slot;
        if (isOwn)
            return node;
    }
    return NodeIndex.init;
}


// Reads the declarations of a `static foreach` for each element.
private bool declareEach(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.loops: eachOfStatic;

    const body_ = scope_.parts!StaticForeachParts(node).body_;
    return eachOfStatic(
        elaboration,
        scope_,
        node,
        () => declare(elaboration, scope_, body_, IsConditional.yes),
    );
}
