module snakebite.frontends.rules.declarations;


private:


import snakebite.frontends.rules.compiletime: meaningOf, truthOf;
import snakebite.frontends.rules.deduction: Parameters;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, Symbol;
import snakebite.frontends.syntax.numbers:
    DeclarationIndex, MemberSlot, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    AliasParts, EnumConstantParts, Node, ParameterUse, SlotUse,
    StaticForeachParts, StaticIfParts, TemplateParameterParts, TemplateParts;


// What the declaration `index` of the module of `scope_` declares.
package Meaning moduleDeclaration(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in DeclarationIndex index,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.aggregates: aggregateType;
    import snakebite.frontends.rules.enums: declaredEnum = enumType;
    import std.conv: text;

    elaboration.demandDeclaration(scope_.module_, index);
    const node = scope_.declaration(index).node;
    const kind = scope_.node(node).kind;
    final switch (kind) with (Node.Kind) {
        case alias_, enumConstant, template_:
            return declared(elaboration, scope_, node);
        case enumType:
            return declaredEnum(elaboration, scope_, node);
        case aggregate:
            return aggregateType(elaboration, scope_, node);
        case missing:
            elaboration.stopAt(scope_, node);
        case function_:
            scope_.notImplemented(
                node,
                "a function in a compile-time expression",
            );
        case basicType, name, parameter, block, integer, boolean, local, absent,
                break_, continue_, slot, plainName, null_, otherLiteral, dollar,
                obsoleteType, typeKeyword, templateRecord, importedName,
                functionLiteral, foreachForm, variable, uninitialized, compound,
                expression, if_, while_, do_, for_, return_, comma, assign,
                conditional, andAnd, orOr, binary, unary, not, prefixStep,
                postfixStep, cast_, call, addressOf, dereference, moduleScope,
                dot, instance, index, slice, arrayLiteral, qualified, pointer,
                typeof_, vector, is_, traits, enumMember, field,
                templateParameter, aliasAssign, staticIf, staticForeach,
                staticAssert:
            internalFailure(text(kind, " is not a declaration of a module"));
    }
}


// The meaning of the alias, the constant or the template at `node`.
private Meaning declared(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const kind = scope_.node(node).kind;
    if (kind == Node.Kind.template_) {
        const template_ = templateOf(scope_, node);
        return elaboration.ofSymbol(
            Symbol(scope_.module_, template_, scope_.instance),
        );
    }
    if (kind == Node.Kind.alias_) {
        const value = scope_.parts!AliasParts(node).value;
        return aliasedMeaning(elaboration, scope_, value);
    }
    const parts = scope_.parts!EnumConstantParts(node);
    return constantMeaning(elaboration, scope_, parts.type, parts.value);
}


// What the node at `node`, which an `alias` gives a name to, means. It can be a
// value only when it is a name of one: `alias a = b.sizeof;` is an error.
package Meaning aliasedMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.properties: isEnumMember;

    const meaning = meaningOf(elaboration, scope_, node);
    if (!meaning.isValue)
        return meaning;
    const kind = scope_.node(node).kind;
    const isName = kind == Node.Kind.slot || kind == Node.Kind.name
        || kind == Node.Kind.moduleScope || kind == Node.Kind.instance
        || kind == Node.Kind.functionLiteral
        || (kind == Node.Kind.dot && isEnumMember(elaboration, scope_, node));
    return isName ? meaning : Meaning.invalid;
}


// The value at `valueNode` of a constant with the type at `typeNode`, which
// can be absent.
package Meaning constantMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex typeNode,
    in NodeIndex valueNode,
) {
    import snakebite.frontends.rules.checking: convertedMeaning;
    import snakebite.frontends.rules.compiletime:
        oneMeaningOf, Reads, typeAt;

    if (scope_.isAbsent(typeNode)) {
        const value = oneMeaningOf(
            elaboration,
            scope_,
            valueNode,
            Reads.whatDecides,
        );
        return value.isValue ? value : Meaning.invalid;
    }
    const type = typeAt(elaboration, scope_, typeNode);
    if (type.isNull)
        return Meaning.invalid;
    const value = oneMeaningOf(elaboration, scope_, valueNode);
    return convertedMeaning(elaboration, scope_, value, type.get, valueNode);
}


// The value of the member that has the name of the template `index`, when the
// member is an alias of the one parameter of the template, or none. The block
// is parsed. dmd makes no instance of such a template: it reads no other
// declaration in the block, so an error in one is no error of the program.
package NodeIndex argumentAliasOf(in Scope scope_, in TemplateIndex index)
    @safe @nogc nothrow pure
{
    const template_ = scope_.template_(index);
    if (template_.numParameters != 1 || template_.eponymousSlot.isNone)
        return NodeIndex.init;
    const node =
        eponymousAlias(scope_, scope_.bodyOf(index), template_.eponymousSlot);
    if (node.isNone)
        return node;
    const aliased = scope_.parts!AliasParts(node).value;
    const use = scope_.node(template_.parameters).parameterUse;
    final switch (use.kind) with (ParameterUse.Kind) {
        case type:
            return isUseOf(scope_, unqualified(scope_, aliased), use.slot)
                ? aliased
                : NodeIndex.init;
        case sequence:
            return isUseOf(scope_, aliased, use.slot)
                ? aliased
                : NodeIndex.init;
        case value, alias_:
            return NodeIndex.init;
    }
}


// The first alias in the compound node `body_` that declares `slot`. None when
// dmd cannot know the member of the slot before it reads the declarations.
private NodeIndex eponymousAlias(
    in Scope scope_,
    in NodeIndex body_,
    in MemberSlot slot,
) @safe @nogc nothrow pure {
    NodeIndex result;
    foreach (node; scope_.children(body_)) {
        const item = scope_.node(node);
        if (item.kind != Node.Kind.alias_ || item.memberSlot != slot) {
            if (canDeclare(scope_, node, slot))
                return NodeIndex.init;
        } else if (result.isNone)
            result = node;
    }
    return result;
}


// Whether an instance can get a declaration of `slot` from the one at `node`.
private bool canDeclare(
    in Scope scope_,
    in NodeIndex node,
    in MemberSlot slot,
) @safe @nogc nothrow pure {
    const item = scope_.node(node);
    if (item.declaresMember)
        return item.memberSlot == slot;
    // The names in a `static foreach` can depend on the element, and those of a
    // construct that this frontend does not have are not known.
    if (item.kind == Node.Kind.staticForeach || item.kind == Node.Kind.missing)
        return true;
    if (item.kind != Node.Kind.staticIf)
        return false;
    const parts = scope_.parts!StaticIfParts(node);
    return canDeclareIn(scope_, parts.body_, slot)
        || (!scope_.isAbsent(parts.else_)
            && canDeclareIn(scope_, parts.else_, slot));
}


private bool canDeclareIn(
    in Scope scope_,
    in NodeIndex body_,
    in MemberSlot slot,
) @safe @nogc nothrow pure {
    foreach (node; scope_.children(body_))
        if (canDeclare(scope_, node, slot))
            return true;
    return false;
}


// The type at `node` without the qualifiers around it.
private NodeIndex unqualified(in Scope scope_, NodeIndex node)
    @safe @nogc nothrow pure
{
    while (scope_.node(node).kind == Node.Kind.qualified)
        node = scope_.firstChild(node);
    return node;
}


// Whether the node at `node` is a use of `slot` of the innermost template.
private bool isUseOf(in Scope scope_, in NodeIndex node, in MemberSlot slot)
    @safe @nogc nothrow pure
{
    const item = scope_.node(node);
    return item.kind == Node.Kind.slot
        && item.slotUse == SlotUse(/*depth*/ 0, slot);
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
private enum IsConditional : bool {
    no,
    yes,
}


private bool declare(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex body_,
    in IsConditional isConditional,
) {
    foreach (node; scope_.children(body_))
        if (!declareOne(elaboration, scope_, node, isConditional))
            return false;
    return true;
}


private bool declareOne(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in IsConditional isConditional,
) {
    import snakebite.failure.report: internalFailure;
    import std.conv: text;

    const item = scope_.node(node);
    final switch (item.kind) with (Node.Kind) {
        case alias_, enumConstant, template_, importedName:
            return declareMember(elaboration, scope_, node, isConditional);
        case aliasAssign: {
            const value = scope_.firstChild(node);
            const meaning = meaningOf(elaboration, scope_, value);
            elaboration.bind(scope_, item.memberSlot, meaning);
            return meaning.isValid;
        }
        case staticIf: {
            const parts = scope_.parts!StaticIfParts(node);
            const truth = truthOf(elaboration, scope_, parts.condition);
            if (truth.isNull)
                return false;
            const chosen = truth.get ? parts.body_ : parts.else_;
            return scope_.isAbsent(chosen)
                || declare(elaboration, scope_, chosen, IsConditional.yes);
        }
        case staticForeach:
            return declareEach(elaboration, scope_, node);
        case staticAssert: {
            const condition = scope_.firstChild(node);
            const truth = truthOf(elaboration, scope_, condition);
            return !truth.isNull && truth.get;
        }
        case missing:
            elaboration.stopAt(scope_, node);
        case basicType, name, parameter, block, integer, boolean, local, absent,
                break_, continue_, slot, plainName, null_, otherLiteral, dollar,
                obsoleteType, typeKeyword, templateRecord, functionLiteral,
                foreachForm, function_, variable, uninitialized, compound,
                expression, if_, while_, do_, for_, return_, comma, assign,
                conditional, andAnd, orOr, binary, unary, not, prefixStep,
                postfixStep, cast_, call, addressOf, dereference, moduleScope,
                dot, instance, index, slice, arrayLiteral, qualified, pointer,
                typeof_, vector, is_, traits, enumType, enumMember, aggregate,
                field, templateParameter:
            internalFailure(
                text(item.kind, " is not a declaration of a template"),
            );
    }
}


// Reads the declaration at `node` of a member. A use before it can have asked
// for its meaning already. The result says whether it is valid.
private bool declareMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in IsConditional isConditional,
) {
    const item = scope_.node(node);
    const isTemplate = item.kind == Node.Kind.template_;
    if (isTemplate) {
        checkOverloads(elaboration, scope_, node, isConditional);
        if (!hasValidParameters(elaboration, scope_, node))
            return false;
    }
    const isKnown =
        elaboration.meaningIn(scope_, item.memberSlot) != Meaning.unset;
    // The first one that each instance has.
    const first = isKnown || isConditional
        ? memberAt(elaboration, scope_, item.memberSlot)
        : node;
    const isSecond = isConditional ? isKnown || !first.isNone : first != node;
    if (!isSecond)
        return isKnown || declareName(elaboration, scope_, node).isValid;
    // The first template has the next ones as its overloads.
    if (isTemplate && !first.isNone
            && scope_.node(first).kind == Node.Kind.template_)
        return true;
    // Two imports can give the same thing to a name.
    if (item.kind == Node.Kind.importedName)
        scope_.notImplemented(node, "a second declaration of this name");
    return false;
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
    if (!next.isNone || (isConditional && !isOnly))
        scope_.notImplemented(node, "an overload in a `static if`");
}


// The template that the node `node` declares.
private TemplateIndex templateOf(in Scope scope_, in NodeIndex node)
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

    const template_ = templateOf(scope_, node);
    // The uses of names in the parameters are at the level of the template.
    const made = Instance(
        module_: scope_.module_,
        template_: template_,
        outer: scope_.instance,
    );
    const index = elaboration.addInstance(made, /*numSlots*/ 0);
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
    const scope_ = parameters.scope_;
    const parts = scope_.parts!TemplateParameterParts(node);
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
            const special = parts.specialisation;
            return scope_.isAbsent(special) || parameters.areIn(special)
                || meaningOf(elaboration, scope_, special).isValid;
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
            scope_.notImplemented(node, "this type of a value parameter");
    }
    foreach (item; scope_.tree(node))
        if (item.kind != Node.Kind.slot && item.kind != Node.Kind.qualified
                && item.kind != Node.Kind.pointer
                && item.kind != Node.Kind.slice
                && item.kind != Node.Kind.absent)
            scope_.notImplemented(node, "this type of a value parameter");
}


// Gives the slot of the declaration at `node` its meaning.
private Meaning declareName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.names: boundMeaning;

    const item = scope_.node(node);
    elaboration.bind(scope_, item.memberSlot, Meaning.inProgress);
    const meaning = item.kind == Node.Kind.importedName
        ? boundMeaning(
            elaboration,
            scope_,
            scope_.declaration(item.importedDeclaration),
        )
        : declared(elaboration, scope_, node);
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
    const node = memberAt(elaboration, scope_, slot);
    return node.isNone ? Meaning.unset : declareName(elaboration, scope_, node);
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
        if (item.declaresMember && item.memberSlot == slot)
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
    import snakebite.frontends.rules.compiletime: ofSize;

    const parts = scope_.parts!StaticForeachParts(node);
    const sequence = meaningOf(elaboration, scope_, parts.sequence);
    if (!sequence.isValid)
        return false;
    if (!scope_.isAbsent(parts.end))
        scope_.notImplemented(
            parts.end,
            "a `static foreach` over a range of numbers",
        );
    if (!sequence.isSequence)
        scope_.notImplemented(
            node,
            "a `static foreach` over something that is not a sequence",
        );

    const form = scope_.node(parts.form).foreachUse;
    const slot = scope_.node(node).memberSlot;
    const indexSlot = MemberSlot(slot.value + 1);
    const length = elaboration.itemsOf(sequence).length;
    foreach (step; 0 .. length) {
        const index = form.isReverse ? length - 1 - step : step;
        const element = elaboration.itemsOf(sequence)[index];
        elaboration.bind(scope_, slot, element);
        if (form.hasIndex)
            elaboration.bind(scope_, indexSlot, ofSize(elaboration, index));
        if (!declare(elaboration, scope_, parts.body_, IsConditional.yes))
            return false;
    }
    return true;
}
