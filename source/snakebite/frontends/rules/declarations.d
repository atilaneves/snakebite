module snakebite.frontends.rules.declarations;


private:


import snakebite.frontends.rules.aliases: aliasedMeaning;
import snakebite.frontends.rules.compiletime: meaningOf, staticCondition;
import snakebite.frontends.rules.deduction: Parameters;
import snakebite.frontends.rules.elaboration: Elaboration, Reads, Scope;
import snakebite.frontends.rules.meanings: Meaning, Symbol;
import snakebite.frontends.rules.typetable: TypeTable;
import snakebite.frontends.syntax.numbers:
    DeclarationIndex, MemberSlot, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    AliasParts, EnumConstantParts, Node, ParameterUse, StaticForeachParts,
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
        case missing:
            elaboration.stopAt(scope_, node);
        case basicType, name, parameter, integer, boolean, absent, break_,
                continue_, slot, plainName, null_, otherLiteral, string_,
                dollar, obsoleteType, typeKeyword, templateRecord, importedName,
                functionLiteral, fullImport, message, foreachForm, variable,
                uninitialized, compound, expression, if_, while_, do_, for_,
                return_, comma, assign, with_, conditional, andAnd, orOr,
                binary, unary, not, prefixStep, postfixStep, cast_, call,
                addressOf, dereference, moduleScope, dot, instance, index,
                slice, arrayLiteral, qualified, pointer, namedArgument, typeof_,
                vector, is_, traits, enumMember, field, templateParameter,
                aliasAssign, staticIf, staticForeach, staticAssert, assert_:
            internalFailure(text(kind, " is not a declaration of a module"));
    }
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
            const value = scope_.parts!AliasParts(node).value;
            return aliasedMeaning(elaboration, scope_, value);
        }
        case enumType:
            return declaredEnum(elaboration, scope_, node);
        case aggregate:
            return aggregateType(elaboration, scope_, node);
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
                functionLiteral, fullImport, message, foreachForm,
                namedArgument, with_, missing, variable, uninitialized,
                compound, expression, if_, while_, do_, for_, return_, comma,
                assign, conditional, andAnd, orOr, binary, unary, not,
                prefixStep, postfixStep, cast_, call, addressOf, dereference,
                moduleScope, dot, instance, index, slice, arrayLiteral,
                qualified, pointer, typeof_, vector, is_, traits, enumMember,
                field, templateParameter, aliasAssign, staticIf, staticForeach,
                staticAssert, assert_:
            internalFailure(
                text(kind, " declares no alias, constant or template"),
            );
    }
}


// The value at `valueNode` of a constant with the type at `typeNode`, which
// can be absent.
package Meaning constantMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex typeNode,
    in NodeIndex valueNode,
) {
    import snakebite.frontends.rules.checking:
        checkedType, convertedMeaningAt, stopAtFunction;
    import snakebite.frontends.rules.compiletime: oneMeaningOf, typeAt;

    if (scope_.isAbsent(typeNode)) {
        const inside = scope_.reading(Reads.whatDecides);
        const value = oneMeaningOf(elaboration, inside, valueNode);
        stopAtFunction(elaboration, scope_, value, valueNode);
        const hasOnlyType = !value.isValid
            && scope_.node(valueNode).isOperator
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
    // The declarations before an import see its names too.
    foreach (node; scope_.children(body_))
        if (scope_.node(node).kind == Node.Kind.fullImport)
            importInto(elaboration, scope_, node);
    foreach (node; scope_.children(body_))
        if (!declareOne(elaboration, scope_, node, isConditional))
            return false;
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
    import snakebite.frontends.rules.completeness: pauseDeclaration;
    import snakebite.frontends.rules.enums: hasValidMembers;
    import snakebite.frontends.rules.nesting: nestingAfterBlock;
    import snakebite.frontends.syntax.restored: setUntilEnd;
    import std.conv: text;

    const item = scope_.node(node);
    final switch (item.kind) with (Node.Kind) {
        case alias_, enumConstant, importedName:
            return declareMember(elaboration, scope_, node, isConditional);
        case template_:
            return declareMember(elaboration, scope_, node, isConditional)
                && hasValidBody(elaboration, scope_, node);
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
            const condition = scope_.firstChild(node);
            const outer = scope_.isInCode
                ? elaboration.nesting
                : nestingAfterBlock(elaboration.nesting);
            const nesting = elaboration.nesting.setUntilEnd(outer);
            scope pause = pauseDeclaration(elaboration, scope_.instance);
            const truth =
                staticCondition(elaboration, scope_.detached, condition);
            return !truth.isNull && truth.get;
        }
        case fullImport:
            importInto(elaboration, scope_, node);
        case message:
            elaboration.noteMessage(scope_, node);
            return true;
        case missing:
            elaboration.stopAt(scope_, node);
        case basicType, name, parameter, integer, boolean, absent, break_,
                continue_, slot, plainName, null_, otherLiteral, string_,
                dollar, obsoleteType, typeKeyword, templateRecord,
                functionLiteral, foreachForm, variable, uninitialized, compound,
                expression, if_, while_, do_, for_, return_, comma, assign,
                with_, conditional, andAnd, orOr, binary, unary, not,
                prefixStep, postfixStep, cast_, call, addressOf, dereference,
                moduleScope, dot, instance, index, slice, arrayLiteral,
                qualified, pointer, namedArgument, typeof_, vector, is_, traits,
                enumMember, templateParameter, assert_:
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
    if (known.isField)
        return false;
    const isKnown = known != Meaning.unset;
    // The first one that each instance has.
    const first = isKnown || isConditional
        ? memberAt(elaboration, scope_, item.memberSlot)
        : node;
    const isSecond = isConditional ? isKnown || !first.isNone : first != node;
    if (!isSecond) {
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
    // Two imports can give the same thing to a name.
    if (item.kind == Node.Kind.importedName)
        scope_.notImplemented(node, secondDeclaration);
    return false;
}


package enum secondDeclaration = "a second declaration of this name";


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

    const item = scope_.node(node);
    elaboration.checkStack(scope_, node);
    if (item.kind == Node.Kind.field) {
        demandFields(
            elaboration,
            aggregateOfMembers(elaboration, scope_.instance).get,
        );
        return elaboration.meaningIn(scope_, item.memberSlot);
    }
    scope declaration = startDeclaration(elaboration, scope_.instance);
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
        aggregateOfMembers, readDeclarations, readFields;

    const node = memberAt(elaboration, scope_, slot);
    if (!node.isNone)
        return declareName(elaboration, scope_, node);
    const aggregate = aggregateOfMembers(elaboration, scope_.instance);
    // It can be in a `static if`.
    if (aggregate.isNull)
        return Meaning.unset;
    readFields(elaboration, aggregate.get);
    if (elaboration.meaningIn(scope_, slot) == Meaning.unset)
        readDeclarations(elaboration, aggregate.get);
    return elaboration.meaningIn(scope_, slot);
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
    import snakebite.frontends.rules.compiletime: itemInExpression, ofSize;

    const parts = scope_.parts!StaticForeachParts(node);
    const sequence = meaningOf(elaboration, scope_, parts.sequence);
    if (!sequence.isValid)
        return false;
    if (!scope_.isAbsent(parts.end))
        return declareEachNumber(elaboration, scope_, node, sequence);
    if (!sequence.isSequence)
        scope_.notImplemented(
            node,
            "a `static foreach` over something that is not a sequence",
        );

    checkPart(elaboration, scope_, parts.sequence, sequence);

    const form = scope_.node(parts.form).foreachUse;
    const slot = scope_.node(node).memberSlot;
    const indexSlot = MemberSlot(slot.value + 1);
    const length = elaboration.itemsOf(sequence).length;
    foreach (step; 0 .. length) {
        const index = form.isReverse ? length - 1 - step : step;
        const element = itemInExpression(elaboration, sequence, index);
        elaboration.bind(scope_, slot, element);
        if (form.hasIndex)
            elaboration.bind(scope_, indexSlot, ofSize(elaboration, index));
        if (!declare(elaboration, scope_, parts.body_, IsConditional.yes))
            return false;
    }
    return true;
}


// As `declareEach`, for each number of a range that starts with `first`.
private bool declareEachNumber(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning first,
) {
    import snakebite.frontends.rules.compiletime: oneMeaningOf;
    import snakebite.frontends.rules.meanings: TypedValue;
    import snakebite.frontends.rules.types:
        commonTypeOfArms, factsOf, isCharacter, normalised, promoted;
    import snakebite.frontends.rules.typetable: Type;
    import snakebite.frontends.syntax.representation: BasicType;

    const parts = scope_.parts!StaticForeachParts(node);
    const last = oneMeaningOf(elaboration, scope_, parts.end);
    if (!last.isValid)
        return false;
    const form = scope_.node(parts.form).foreachUse;
    const areIntegers = isInteger(elaboration, first)
        && isInteger(elaboration, last) && !form.hasIndex;
    if (!areIntegers)
        scope_.notImplemented(
            parts.end,
            "a `static foreach` over this range",
        );
    const start = elaboration.valueOf(first);
    const end = elaboration.valueOf(last);
    const isOneType = start.type.basic == end.type.basic;
    // D has no next value for a `bool`.
    if (isOneType && start.type.basic == BasicType.bool_)
        return false;
    const own = start.type.basic.isCharacter
        ? start.type.basic
        : start.type.basic.promoted;
    const type = isOneType
        ? own
        : commonTypeOfArms(start.type.basic, end.type.basic);
    const from = start.bits.normalised(type);
    const to = end.bits.normalised(type);
    const isEmpty = type.factsOf.isUnsigned
        ? from >= to
        : cast(long) from >= cast(long) to;
    const length = isEmpty ? 0 : to - from;
    // dmd makes an array of all the numbers first. If it can do so depends on
    // the memory of the machine.
    enum maxNumbers = 1 << 24;
    if (length > maxNumbers)
        scope_.notImplemented(
            parts.end,
            "a `static foreach` over so many numbers",
        );
    const slot = scope_.node(node).memberSlot;
    foreach (step; 0 .. length) {
        const bits = form.isReverse ? to - 1 - step : from + step;
        const value = TypedValue(Type(type), bits.normalised(type));
        elaboration.bind(scope_, slot, elaboration.ofValue(value));
        if (!declare(elaboration, scope_, parts.body_, IsConditional.yes))
            return false;
    }
    return true;
}


private bool isInteger(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    import snakebite.frontends.syntax.representation:
        BasicType, isOfFunctions;

    if (!meaning.isValue)
        return false;
    const type = elaboration.valueOf(meaning).type;
    return type.isBasic && type.basic.isOfFunctions
        && type.basic != BasicType.void_;
}


// Stops when `sequence`, which the expression at `node` is, is a part of a
// sequence and dmd reads an item of it in another manner than as an item of
// `sequence`: see `itemInExpression`.
private void checkPart(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning sequence,
) {
    import snakebite.frontends.rules.typetable: isDeclaredByName;
    import snakebite.frontends.syntax.representation: Qualifiers;
    import std.algorithm.searching: all, any;

    if (scope_.node(node).kind != Node.Kind.slice)
        return;
    const hasQualified = elaboration.itemsOf(sequence).any!(
        item => item.isType && item.type.qualifiers != Qualifiers.none
            && elaboration.kindOf(item.type).isDeclaredByName
    );
    if (!hasQualified)
        return;
    const whole = meaningOf(elaboration, scope_, scope_.firstChild(node));
    const isOfTypes = whole.isSequence
        && elaboration.itemsOf(whole).all!(item => item.isType);
    if (!isOfTypes)
        scope_.notImplemented(node, "a part of a sequence with a value");
}
