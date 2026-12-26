module snakebite.frontends.rules.declarations;


private:


import snakebite.frontends.rules.compiletime: meaningOf, staticCondition;
import snakebite.frontends.rules.deduction: Parameters;
import snakebite.frontends.rules.elaboration:
    Elaboration, orderOfAnalysis, Reads, Scope;
import snakebite.frontends.rules.meanings: Meaning, Symbol;
import snakebite.frontends.rules.typetable: TypeTable;
import snakebite.frontends.syntax.numbers:
    DeclarationIndex, MemberSlot, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    AliasParts, EnumConstantParts, Node, ParameterUse, ForeachParts,
    StaticIfParts, TemplateParameterParts, TemplateParts;


// What the declaration `index` of the module of `scope_` declares.
package Meaning moduleDeclaration(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in DeclarationIndex index,
) {
    import snakebite.failure.report: internalFailure;
    import std.conv: text;

    elaboration.demandDeclaration(scope_.module_, index);
    const node = scope_.declaration(index).node;
    const kind = scope_.node(node).kind;
    final switch (kind) with (Node.Kind) {
        case alias_, enumConstant, template_, aggregate, enumType:
            return declared(elaboration, scope_, node);
        case templateMixin:
            return namedMixin(elaboration, scope_, node);
        case missing:
            elaboration.stopAt(scope_, node);
        case basicType, name, parameter, integer, boolean, absent, break_,
                continue_, slot, plainName, null_, otherLiteral, string_,
                dollar, obsoleteType, typeKeyword, templateRecord, importedName,
                functionLiteral, foreachForm, variable, uninitialized, compound,
                expression, if_, while_, do_, for_, return_, comma, assign,
                conditional, andAnd, orOr, binary, unary, not, prefixStep,
                postfixStep, cast_, call, addressOf, dereference, moduleScope,
                dot, instance, index, slice, arrayLiteral, qualified, pointer,
                typeof_, vector, is_, traits, enumMember, field,
                templateParameter, aliasAssign, staticIf, staticForeach,
                staticAssert, assert_, lateName, mixedPart, expansion:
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
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.aggregates: aggregateType;
    import snakebite.frontends.rules.enums: declaredEnum = enumType;
    import std.conv: text;

    const kind = scope_.node(node).kind;
    final switch (kind) with (Node.Kind) {
        case template_:
            return elaboration.ofSymbol(
                Symbol(
                    scope_.module_,
                    templateOf(scope_, node),
                    scope_.instance,
                ),
            );
        case alias_: {
            const value = scope_.parts!AliasParts(node).value;
            return aliasedMeaning(elaboration, scope_, value);
        }
        case aggregate:
            return aggregateType(elaboration, scope_, node);
        case enumType:
            return declaredEnum(elaboration, scope_, node);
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
                continue_, slot, plainName, null_, otherLiteral, string_,
                dollar, obsoleteType, typeKeyword, templateRecord, importedName,
                functionLiteral, foreachForm, missing, variable, uninitialized,
                compound, expression, if_, while_, do_, for_, return_, comma,
                assign, conditional, andAnd, orOr, binary, unary, not,
                prefixStep, postfixStep, cast_, call, addressOf, dereference,
                moduleScope, dot, instance, index, slice, arrayLiteral,
                qualified, pointer, typeof_, vector, is_, traits, enumMember,
                field, templateParameter, aliasAssign, staticIf,
                staticForeach, staticAssert, assert_, lateName, mixedPart,
                expansion,
                templateMixin:
            internalFailure(
                text(kind, " declares no alias, constant or template"),
            );
    }
}


// What the node at `node`, which an `alias` gives a name to, means. It can be a
// value only when it is a name of one: `alias a = b.sizeof;` is an error.
package Meaning aliasedMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex written,
) {
    import snakebite.frontends.rules.mixins: unmixed;
    import snakebite.frontends.rules.properties: isEnumMember;

    const meaning = meaningOf(elaboration, scope_, written);
    if (!meaning.isValue)
        return meaning;
    const node = unmixed(elaboration, scope_, written);
    const kind = scope_.node(node).kind;
    if (kind == Node.Kind.traits)
        scope_.notImplemented(node, "an alias of a value that a trait gives");
    // D permits it when the item is the name of a constant. The rules do not
    // know of an item if it was a name.
    if (kind == Node.Kind.index)
        scope_.notImplemented(node, "an alias of a value in a sequence");
    const isName = scope_.node(node).isIdentifier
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
    import snakebite.frontends.rules.checking: checkedType, convertedMeaningAt;
    import snakebite.frontends.rules.compiletime: typeAt, valueMeaningOf;
    import snakebite.frontends.rules.mixins: unmixed;

    if (scope_.isAbsent(typeNode)) {
        const inside = scope_.reading(Reads.whatDecides);
        const value = valueMeaningOf(elaboration, inside, valueNode);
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
            && !checkedType(elaboration, inside, valueNode).isNull;
        // dmd finds this error, such as `1 / 0`, after it reads all the
        // declarations. A test that asked for the constant before hides it.
        if (hasOnlyType && hasTest(scope_))
            scope_.notImplemented(
                valueNode,
                "a constant with no value in a module that has a test",
            );
        if (!value.isValue)
            return Meaning.invalid;
        const type = elaboration.valueOf(value).type;
        // A trait does not see such a constant as a function.
        if (elaboration.kindOf(type) == TypeTable.Kind.functionLiteral)
            scope_.notImplemented(valueNode, "a constant that is a function");
        // Only a parameter or a variable of a function can be `inout`.
        return elaboration.hasInout(type) ? Meaning.invalid : value;
    }
    const type = typeAt(elaboration, scope_, typeNode);
    if (type.isNull || elaboration.hasInout(type.get))
        return Meaning.invalid;
    return convertedMeaningAt(elaboration, scope_, valueNode, type.get);
}


// Whether the text of the module that was read has an `is()` or a
// `__traits()`, which can hide an error.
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

    foreach (node; scope_.children(body_)) {
        elaboration.reach(node);
        if (!declareOne(elaboration, scope_, node, isConditional))
            return false;
    }
    return true;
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
    import snakebite.frontends.rules.aggregates: isValidAggregate;
    import snakebite.frontends.rules.enums: hasValidMembers;
    import snakebite.frontends.rules.mixins:
        declareMixed, isSecondDeclaration;
    import std.conv: text;

    if (isSecondDeclaration(elaboration, scope_, node))
        return false;
    const item = scope_.node(node);
    final switch (item.kind) with (Node.Kind) {
        case alias_, enumConstant, importedName:
            return declareMember(elaboration, scope_, node, isConditional);
        case template_:
            return declareMember(elaboration, scope_, node, isConditional)
                && isValidFunction(
                    elaboration,
                    scope_,
                    node,
                    templateOf(scope_, node),
                );
        case enumType:
            return declareMember(elaboration, scope_, node, isConditional)
                && hasValidMembers(
                    elaboration,
                    elaboration.meaningIn(scope_, item.memberSlot).type,
                );
        case aggregate:
            return declareMember(elaboration, scope_, node, isConditional)
                && isValidAggregate(
                    elaboration,
                    elaboration.meaningIn(scope_, item.memberSlot).type,
                );
        case aliasAssign: {
            const value = scope_.firstChild(node);
            const meaning = aliasedMeaning(elaboration, scope_, value);
            elaboration.bind(scope_, item.memberSlot, meaning);
            return meaning.isValid;
        }
        case staticIf: {
            const parts = scope_.parts!StaticIfParts(node);
            const truth = staticCondition(elaboration, scope_, parts.condition);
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
            const truth = staticCondition(elaboration, scope_, condition);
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
        case missing:
            elaboration.stopAt(scope_, node);
        case variable, uninitialized:
            scope_.notImplemented(node, "a variable in a mixin of this scope");
        case basicType, name, parameter, integer, boolean, absent, break_,
                continue_, slot, plainName, null_, otherLiteral, string_,
                dollar, obsoleteType, typeKeyword, templateRecord,
                functionLiteral, foreachForm, compound,
                expression, if_, while_, do_, for_, return_, comma, assign,
                conditional, andAnd, orOr, binary, unary, not, prefixStep,
                postfixStep, cast_, call, addressOf, dereference, moduleScope,
                dot, instance, index, slice, arrayLiteral, qualified, pointer,
                typeof_, vector, is_, traits, enumMember, field,
                templateParameter, assert_, lateName, mixedPart:
            internalFailure(
                text(item.kind, " is not a declaration of a template"),
            );
    }
}


// Whether the function `template_`, which the code at `node` declares, is
// valid. True for a template, whose body only an instance has.
package bool isValidFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in TemplateIndex template_,
) {
    import snakebite.frontends.rules.functions: demandBody;
    import snakebite.frontends.rules.meanings: Symbol;
    import snakebite.frontends.rules.plainfunctions: isRepeated;
    import snakebite.frontends.rules.requests: plainFunction;
    import snakebite.frontends.syntax.representation: Template;

    if (scope_.template_(template_).form != Template.Form.function_)
        return true;
    const set = Symbol(scope_.module_, template_, scope_.instance);
    const meaning =
        plainFunction(elaboration, scope_, node, set, template_);
    if (!meaning.isValid)
        return false;
    if (isRepeated(elaboration, scope_, set, meaning.function_))
        return false;
    return demandBody(elaboration, meaning.function_);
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
    const isKnown =
        elaboration.meaningIn(scope_, item.memberSlot) != Meaning.unset;
    // The first one that each instance has.
    const first = isKnown || isConditional
        ? memberAt(elaboration, scope_, item.memberSlot)
        : node;
    const isSecond = isConditional ? isKnown || !first.isNone : first != node;
    // The names of a module are not noted, and only a mixin adds to them.
    const canBeUsed = elaboration.hasNotedUses
        || (isConditional && elaboration.hasMixins);
    if (canBeUsed)
        checkUses(elaboration, scope_, node);
    if (!isSecond) {
        if (isKnown || declareName(elaboration, scope_, node).isValid)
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
    return item.kind == Node.Kind.alias_
        && isSameAlias(elaboration, scope_, node, first);
}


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
    const known = elaboration.meaningIn(scope_, scope_.node(node).memberSlot);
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
    // A use of a name in a parameter says how many templates are between it and
    // the declaration of the name, and this template is the first one. So the
    // search for the name starts in an instance of it, as for each other use.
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
            const pattern = parts.specialisation;
            if (scope_.isAbsent(pattern) || parameters.areIn(pattern))
                return true;
            return meaningOf(elaboration, scope_, pattern).isValid;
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
    if (node.isNone)
        return Meaning.unset;
    if (scope_.node(node).kind == Node.Kind.templateMixin)
        scope_.notImplemented(node, orderOfAnalysis);
    return declareName(elaboration, scope_, node);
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
        const isOwn = (item.declaresMember
            || item.kind == Node.Kind.templateMixin)
            && item.memberSlot == slot;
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
    import snakebite.frontends.rules.loops: eachElement;

    const body_ = scope_.parts!ForeachParts(node).body_;
    return eachElement(
        elaboration,
        scope_,
        node,
        () => declare(elaboration, scope_, body_, IsConditional.yes),
    );
}
