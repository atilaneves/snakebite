module snakebite.frontends.rules.deduction;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning;
import snakebite.frontends.rules.typeconversions: conversionOf, Match;
import snakebite.frontends.rules.typetable: combined, Type, TypeTable;
import snakebite.frontends.syntax.numbers: MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Children, IndexParts, Node, ParameterUse, Qualifiers;


// The parameters of a template or of an `is()`, whose slots are open until a
// type gives them a meaning.
package struct Parameters {
    package Scope scope_;
    package Children nodes;
    // The slot of the name that an `is()` declares before its pattern, or
    // none. dmd reads that name as a first parameter, which is a type.
    package MemberSlot name;
    // Whether an `is()` declares them. dmd then compares each specialisation
    // part by part, and no parameter depends on another one.
    package bool areOfTest;

    // The node of the parameter with `slot`, or none.
    private NodeIndex at(in MemberSlot slot) const @safe @nogc nothrow pure {
        foreach (node; nodes.save)
            if (scope_.node(node).parameterUse.slot == slot)
                return node;
        return NodeIndex.init;
    }

    // Whether the node `item` is the name of a parameter. Most nodes are no
    // such name, so there is no call for them.
    pragma(inline, true)
    private bool has(in Node item) const @safe @nogc nothrow pure {
        return item.kind == Node.Kind.slot && item.slotUse.depth == 0
            && hasSlot(item.slotUse.slot);
    }

    private bool hasSlot(in MemberSlot slot) const @safe @nogc nothrow pure {
        return slot == name || !at(slot).isNone;
    }

    // Whether the source at `node` has the name of a parameter.
    package bool areIn(in NodeIndex node) const @safe @nogc nothrow pure {
        foreach (item; scope_.tree(node))
            if (has(item))
                return true;
        return false;
    }

    // Whether the source at `node` has the name of a parameter whose slot is
    // `first` or one after it.
    package bool areInFrom(in MemberSlot first, in NodeIndex node) const
        @safe @nogc nothrow pure
    {
        foreach (item; scope_.tree(node))
            if (has(item) && item.slotUse.slot.value >= first.value)
                return true;
        return false;
    }

    // Whether dmd sees that the type at `node` has the name of a parameter
    // whose slot is `first` or one after it (`reliesOnTemplateParameters`). It
    // does not look in an expression that is an argument of a template or the
    // length of an array.
    package bool areSeenIn(in MemberSlot first, in NodeIndex node) const
        @safe @nogc nothrow pure
    {
        final switch (scope_.node(node).kind) with (Node.Kind) {
            case qualified, pointer, Node.Kind.slice, index, vector, instance:
                foreach (child; scope_.children(node))
                    if (areSeenIn(first, child))
                        return true;
                return false;
            case integer, boolean, null_, floating_, string_, dollar,
                    functionLiteral, compound, expression, comma, assign,
                    conditional, andAnd, orOr, binary, unary, not, prefixStep,
                    postfixStep, cast_, call, addressOf, dereference,
                    arrayLiteral, is_, traits, namedArgument, mixedPart,
                    typeid_, fileName, lineNumber, new_:
                return false;
            // The deduction stops at the ones that it does not know.
            case slot, basicType, name, moduleScope, dot, typeof_, functionType,
                    parameterType, parameter, absent, break_, continue_,
                    breakTo, continueTo, goto_, gotoDefault, gotoCase,
                    plainName, obsoleteType, typeKeyword, templateRecord,
                    importedName, attribute, fullImport, message, foreachForm,
                    variableRecord, missing, variable, uninitialized, if_,
                    while_, do_, for_, switch_, finalSwitch, case_, caseRange,
                    default_, label, foreach_, with_, return_, alias_,
                    enumConstant, enumType, enumMember, successor, aggregate,
                    bases, super_, field, template_, templateParameter,
                    aliasAssign, staticVariable, staticIf, staticForeach,
                    staticAssert, assert_, lateName, expansion, templateMixin,
                    scopeGuard, tryFinally, synchronized_:
                return areInFrom(first, node);
        }
    }

    // Whether the source at `node` has the name of a parameter that has a
    // meaning.
    package bool areKnownIn(Lookup)(
        ref const Elaboration!Lookup elaboration,
        in NodeIndex node,
    ) const {
        foreach (item; scope_.tree(node))
            if (has(item) && elaboration
                    .meaningIn(scope_, item.slotUse.slot) != Meaning.open)
                return true;
        return false;
    }

    // Whether the source at `node` has the name of a parameter that has no
    // meaning yet.
    package bool areOpenIn(Lookup)(
        ref const Elaboration!Lookup elaboration,
        in NodeIndex node,
    ) const {
        foreach (item; scope_.tree(node))
            if (has(item) && elaboration
                    .meaningIn(scope_, item.slotUse.slot) == Meaning.open)
                return true;
        return false;
    }

    // Whether the source at `node` has the parameter with `slot`.
    package bool isIn(in MemberSlot slot, in NodeIndex node) const
        @safe @nogc nothrow pure
    {
        foreach (item; scope_.tree(node))
            if (item.kind == Node.Kind.slot && item.slotUse.depth == 0
                    && item.slotUse.slot == slot)
                return true;
        return false;
    }
}


// How well `type` matches the specialisation at `node` of a parameter. The
// parameters in it get their meaning. dmd reads a specialisation of a template
// with no parameter in it as a type, and compares any other one part by part.
package Match specialised(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Type type,
) {
    return parameters.areOfTest || parameters.areIn(node)
        ? deduced(elaboration, parameters, node, type)
        : ofType(elaboration, parameters.scope_, node, Qualifiers.none, type);
}


// How well `type` matches the pattern at `node`, which dmd compares part by
// part. The parameters in it get their meaning.
package Match deduced(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Type type,
) {
    return deduced(elaboration, parameters, node, Qualifiers.none, type);
}


// As `deduced`, for the type at `node` of a parameter of a function whose
// argument has the type `type`. `isRef` says that the parameter is the argument
// itself. An `inout` in the pattern stands for each qualifier.
package Match deducedArgument(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Type type,
    in bool isRef,
) {
    import std.algorithm.comparison: min;

    const scope_ = parameters.scope_;
    const item = scope_.node(node);
    const unqualified = withoutQualifiers(scope_, node);
    const isWhole = parameters.has(scope_.node(unqualified.node));
    const own = isRef
        ? type
        : ofCopy(elaboration, type, isWhole ? item.kind : Node.Kind.absent);
    if (item.isInout && hasInnerInout(scope_, node))
        scope_.notImplemented(node, "an `inout` inside another one");
    if (item.isInout) {
        const isOwnInout = (own.qualifiers & Qualifiers.inout_) != 0;
        const replaced = isOwnInout
            ? Qualifiers.inout_
            : own.qualifiers & (Qualifiers.const_ | Qualifiers.immutable_);
        return deduced(
            elaboration,
            parameters,
            scope_.firstChild(node),
            elaboration.without(own, cast(Qualifiers) replaced),
        );
    }
    if (own.isAny(BasicType.null_)
            && scope_.node(unqualified.node).kind == Node.Kind.slice)
        scope_.notImplemented(node, "`null` for a parameter that is a slice");
    if (!isRef && isWhole)
        return ofCopied(elaboration, parameters, node, unqualified.node, own);
    const kind = elaboration.kindOf(own);
    const isOfNext = (item.kind == Node.Kind.pointer
            && kind == TypeTable.Kind.pointer)
        || (item.kind == Node.Kind.slice
            && (kind == TypeTable.Kind.dynamicArray
                || kind == TypeTable.Kind.staticArray));
    if (!isOfNext || !scope_.node(scope_.firstChild(node)).isInout)
        return deduced(elaboration, parameters, node, own);
    const match = deducedArgument(
        elaboration,
        parameters,
        scope_.firstChild(node),
        elaboration.nextOf(own),
        /*isRef*/ true,
    );
    return kind == TypeTable.Kind.staticArray
        ? min(match, Match.converts)
        : match;
}


// The part of a type in the source that has no qualifiers of its own, and the
// qualifiers around it.
package struct Unqualified {
    package NodeIndex node;
    package Qualifiers qualifiers;
}


package Unqualified withoutQualifiers(in Scope scope_, in NodeIndex node)
    @safe @nogc nothrow pure
{
    // `auto`: the loop goes to the inner types.
    auto result = Unqualified(node);
    while (scope_.node(result.node).kind == Node.Kind.qualified) {
        const item = scope_.node(result.node);
        result = Unqualified(
            scope_.firstChild(result.node),
            combined(result.qualifiers, item.qualifiers),
        );
    }
    return result;
}


// The type of a copy of an argument of the type `type`. A copy of a pointer or
// of a slice has none of its qualifiers. When a parameter is only a parameter
// of the template with qualifiers, `kind` is `qualified`, and the copy has the
// qualifiers of what it refers to.
package Type ofCopy(ref TypeTable types, in Type type, in Node.Kind kind)
    @safe nothrow pure
{
    const typeKind = types.kindOf(type);
    const isReference = typeKind == TypeTable.Kind.pointer
        || typeKind == TypeTable.Kind.dynamicArray;
    if (!isReference)
        return type;
    return kind == Node.Kind.qualified
        ? types.qualified(type.unqualified, types.nextOf(type).qualifiers)
        : type.unqualified;
}


// How well a copy of an argument, of the type `own`, matches the type at `node`
// of a parameter, which is only the parameter of the template at
// `parameterNode` with qualifiers.
private Match ofCopied(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in NodeIndex parameterNode,
    in Type own,
) {
    const scope_ = parameters.scope_;
    const slot = scope_.node(parameterNode).slotUse.slot;
    const wasOpen = elaboration.meaningIn(scope_, slot) == Meaning.open;
    const match = deduced(elaboration, parameters, node, own);
    if (match != Match.none || !wasOpen
            || !isType(parameters, slot)
            || !canLoseQualifiers(elaboration, scope_, node, own))
        return match;
    // The value itself can get other qualifiers: `int` goes to `immutable T`.
    const rest = cast(Qualifiers) (own.qualifiers & Qualifiers.shared_);
    const found = elaboration.qualified(own.unqualified, rest);
    elaboration.bind(scope_, slot, Meaning(found));
    return Match.converts;
}


// Whether the type at `node` of a parameter of a function is an `alias`
// parameter of the template, with qualifiers or without them. dmd gives that
// one no meaning from an argument that is a copy: it does so only for a
// parameter that takes a type (`DeduceType.visit(Expression)`).
package bool isAlias(in Parameters parameters, in NodeIndex node)
    @safe @nogc nothrow pure
{
    const scope_ = parameters.scope_;
    const item = scope_.node(withoutQualifiers(scope_, node).node);
    if (!parameters.has(item))
        return false;
    const parameter = parameters.at(item.slotUse.slot);
    return !parameter.isNone && scope_.node(parameter)
        .parameterUse.kind == ParameterUse.Kind.alias_;
}


// Whether the parameter with `slot` takes a type.
private bool isType(in Parameters parameters, in MemberSlot slot)
    @safe @nogc nothrow pure
{
    const parameter = parameters.at(slot);
    return parameter.isNone || parameters.scope_.node(parameter)
        .parameterUse.kind == ParameterUse.Kind.type;
}


// Whether D gives a copy of a value of `type` other qualifiers when it deduces
// the type at `node`: not when the value has references in it. It does so for
// a pointer and a slice, and refuses the call later.
private bool canLoseQualifiers(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic, pointer, dynamicArray, enum_:
            return true;
        case staticArray: {
            const element = elaboration.nextOf(type);
            return canLoseQualifiers(elaboration, scope_, node, element);
        }
        case associativeArray:
            return false;
        case struct_, union_, class_, interface_, functionLiteral, function_,
                delegate_, parameter, placeholder:
            scope_.notImplemented(node, "a copy of this argument");
    }
}


// Whether a part of the `inout` type at `node` is also `inout`.
private bool hasInnerInout(in Scope scope_, in NodeIndex node)
    @safe @nogc nothrow pure
{
    foreach (item; scope_.tree(node)[/*the outer one*/ 1 .. $])
        if (item.isInout)
            return true;
    return false;
}


private bool isInout(in Node item) @safe @nogc nothrow pure {
    return item.kind == Node.Kind.qualified
        && item.qualifiers == Qualifiers.inout_;
}


// How well `type` matches the pattern at `node`, which is in a type that has
// the qualifiers `outer`. The parameters of the template in the pattern get
// their meaning.
private Match deduced(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Qualifiers outer,
    in Type type,
) {
    const scope_ = parameters.scope_;
    const item = scope_.node(node);
    final switch (item.kind) with (Node.Kind) {
        case qualified:
            return deduced(
                elaboration,
                parameters,
                scope_.firstChild(node),
                combined(outer, item.qualifiers),
                type,
            );
        case slot:
            return parameters.has(item)
                ? ofParameter(elaboration, parameters, node, outer, type)
                : ofType(elaboration, scope_, node, outer, type);
        case dot: {
            const base = scope_.firstChild(node);
            if (parameters.areIn(base) || scope_.node(base).kind == instance)
                break;
            return ofType(elaboration, scope_, node, outer, type);
        }
        case functionType, parameterType:
            scope_.notImplemented(
                node,
                "a pattern with the type of a function",
            );
        case basicType, name, moduleScope, typeof_:
            if (parameters.areIn(node))
                break;
            return ofType(elaboration, scope_, node, outer, type);
        // dmd never reads an instance in a pattern as a type.
        case instance, pointer, Node.Kind.slice, index, vector:
            return ofParts(elaboration, parameters, node, outer, type);
        case parameter, integer, boolean, absent, break_, continue_, breakTo,
                continueTo, goto_, gotoDefault, plainName, null_, floating_,
                string_, dollar, obsoleteType, typeKeyword, templateRecord,
                importedName, functionLiteral, foreachForm, variableRecord,
                missing, variable, uninitialized, compound, expression, if_,
                while_, do_, for_, switch_, finalSwitch, case_, caseRange,
                default_, gotoCase, label, foreach_, return_, comma, assign,
                conditional, andAnd, with_, orOr, binary, unary, not,
                prefixStep, postfixStep, cast_, call, addressOf, dereference,
                arrayLiteral, is_, traits, alias_, namedArgument, enumConstant,
                enumType, enumMember, successor, aggregate, bases, super_, new_,
                typeid_, field, template_, templateParameter, aliasAssign,
                staticVariable, staticIf, staticForeach, staticAssert, assert_,
                attribute, fullImport, message, lateName, mixedPart, expansion,
                templateMixin, fileName, lineNumber, scopeGuard, tryFinally,
                synchronized_:
            break;
    }
    scope_.notImplemented(node, "this part of a type that `is()` compares");
}


// Matches `type` with the type at `node`, which has no parameter in it.
private Match ofType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Qualifiers outer,
    in Type type,
) {
    import snakebite.frontends.rules.compiletime: typeAt;

    checkArgument(elaboration, scope_, node, type);
    const wanted = typeAt(elaboration, scope_, node);
    if (wanted.isNull)
        scope_.notImplemented(
            node,
            "a pattern or a specialisation that is not a valid type",
        );
    return withType(
        elaboration,
        elaboration.qualified(wanted.get, outer),
        type,
    );
}


// Stops when `type` stands for the types that a parameter of a template can
// be. To compare it with the pattern at `node`, dmd searches the name of that
// parameter in the scope that asks for the template, and refuses the program
// when the name is not there.
private void checkArgument(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case placeholder:
            scope_.notImplemented(node, "the order of two such templates");
        case associativeArray:
            checkArgument(elaboration, scope_, node, elaboration.keyOf(type));
            goto case;
        case staticArray:
            const next = elaboration.nextOf(type);
            return checkArgument(elaboration, scope_, node, next);
        case basic, pointer, dynamicArray, enum_, struct_, union_, class_,
                interface_, functionLiteral, function_, delegate_, parameter:
            return;
    }
}


// Matches `type` with the type `wanted`.
private Match withType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type wanted,
    in Type type,
) {
    import snakebite.failure.report: internalFailure;

    if (type == wanted)
        return Match.exact;
    const kind = elaboration.kindOf(type);
    const wantedKind = elaboration.kindOf(wanted);
    final switch (kind) with (TypeTable.Kind) {
        case basic:
            // D does not compare the qualifiers of two basic types here.
            if (type.unqualified == wanted.unqualified)
                return Match.exact;
            break;
        case enum_: {
            const base = elaboration.valuesOf(type);
            if (wantedKind == enum_) {
                if (type.unqualified != wanted.unqualified)
                    return Match.none;
                final switch (elaboration.kindOf(base)) {
                    // As for two basic types.
                    case basic, struct_, union_, class_, interface_,
                            functionLiteral, function_, delegate_, parameter,
                            placeholder:
                        return Match.exact;
                    // dmd compares the elements of the values, which are the
                    // same, when there is an `inout`.
                    case pointer, dynamicArray, staticArray, associativeArray:
                        if (elaboration.hasInout(wanted))
                            return Match.exact;
                        break;
                    case enum_:
                        internalFailure("the values of an enum are of an enum");
                }
                break;
            }
            // The values of the enum are what can match.
            const isAlike = elaboration.kindOf(base) == wantedKind
                && (!base.isBasic || base.basic == wanted.basic);
            if (!isAlike)
                break;
            return ofValues(withType(elaboration, wanted, base));
        }
        case staticArray: {
            const next = elaboration.nextOf(type);
            if (wantedKind == dynamicArray) {
                const match =
                    withType(elaboration, elaboration.nextOf(wanted), next);
                return match >= Match.qualifies ? Match.converts : Match.none;
            }
            if (wantedKind == staticArray && elaboration.lengthOf(type)
                    == elaboration.lengthOf(wanted))
                return withType(elaboration, elaboration.nextOf(wanted), next);
            // dmd does not compare the lengths when there is an `inout`.
            goto case pointer;
        }
        case associativeArray:
            if (wantedKind == associativeArray
                    && withType(
                        elaboration,
                        elaboration.keyOf(wanted),
                        elaboration.keyOf(type),
                    ) == Match.none)
                return Match.none;
            goto case;
        case pointer, dynamicArray:
            if (kind == wantedKind && elaboration.hasInout(wanted))
                return withType(
                    elaboration,
                    elaboration.nextOf(wanted),
                    elaboration.nextOf(type),
                );
            break;
        case struct_, union_, class_, interface_, functionLiteral, function_,
                delegate_, parameter, placeholder:
            break;
    }
    return conversionOf(elaboration, type, wanted);
}


// How well an enum matches when its values match as `match` says.
private Match ofValues(in Match match) @safe @nogc nothrow pure {
    return match == Match.exact ? Match.converts : match;
}


// Matches `type` with the pattern at `node`, which is `a*`, `a[]`, `a[b]`,
// `a!b` or `__vector(a)`.
private Match ofParts(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Qualifiers outer,
    in Type type,
) {
    const scope_ = parameters.scope_;
    checkArgument(elaboration, scope_, node, type);
    const kind = elaboration.kindOf(type);
    const patternKind = scope_.node(node).kind;
    if (kind == TypeTable.Kind.enum_) {
        if (patternKind == Node.Kind.instance)
            return Match.none;
        const base = elaboration.valuesOf(type);
        const match = ofParts(elaboration, parameters, node, outer, base);
        // An array of an enum converts to a slice only as a value.
        if (elaboration.kindOf(base) == TypeTable.Kind.staticArray
                && patternKind == Node.Kind.slice && match != Match.none)
            scope_.notImplemented(
                node,
                "an enum of a static array as a slice in `is()`",
            );
        return ofValues(match);
    }
    // It converts to each type.
    if (type.isAny(BasicType.noreturn_))
        return Match.converts;

    const isNull = type.isAny(BasicType.null_);
    if (patternKind == Node.Kind.instance)
        return ofInstance(elaboration, parameters, node, type);
    // No type that this frontend has is a vector.
    if (patternKind == Node.Kind.vector)
        return Match.none;
    if (patternKind == Node.Kind.index) {
        if (isNull)
            return isTable(scope_, node) ? Match.qualifies : Match.none;
        if (kind == TypeTable.Kind.staticArray)
            return ofStaticArray(elaboration, parameters, node, outer, type);
        return kind == TypeTable.Kind.associativeArray
            ? ofTable(elaboration, parameters, node, outer, type)
            : Match.none;
    }
    // `null` gives the parameters in the pattern no meaning.
    if (isNull)
        return Match.qualifies;
    if (patternKind == Node.Kind.pointer)
        return kind == TypeTable.Kind.pointer
            ? ofNext(elaboration, parameters, node, outer, type)
            : Match.none;
    if (kind == TypeTable.Kind.dynamicArray)
        return ofNext(elaboration, parameters, node, outer, type);
    if (kind != TypeTable.Kind.staticArray)
        return Match.none;
    const match = ofNext(elaboration, parameters, node, outer, type);
    return match >= Match.qualifies ? Match.converts : Match.none;
}


// Matches `type` with the pattern `a!b` at `node`: it can be the struct or the
// union that an instance of `a` stands for. dmd compares the two instances,
// and those have no qualifiers.
private Match ofInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.classes: hasBaseInstance;
    import snakebite.frontends.rules.typetable: hasMembers, isClassOrInterface;

    if (!elaboration.kindOf(type).hasMembers)
        return Match.none;
    const scope_ = parameters.scope_;
    // D also looks at the base classes when the class itself does not match.
    const isObject = elaboration.kindOf(type).isClassOrInterface;
    if (isObject && hasBaseInstance(elaboration, type))
        scope_.notImplemented(
            node,
            "a pattern for a class whose base class is one of a template",
        );
    const index = elaboration.declaredType(type).instance;
    if (index.isNone)
        return Match.none;
    const result = elaboration.instance(index).result;
    if (result == Meaning.inProgress)
        scope_.notImplemented(node, typeInProgress);
    return result == Meaning(type.unqualified)
            && matchesInstance(elaboration, parameters, node, index)
        ? Match.exact
        : Match.none;
}


package enum typeInProgress = "a pattern for this type of an instance";


// Whether the instance `index` matches the pattern `a!b` at `node`.
package bool matchesInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in InstanceIndex index,
) {
    import std.algorithm.comparison: min;

    const scope_ = parameters.scope_;
    const callee = scope_.firstChild(node);
    if (!isOfTemplate(elaboration, parameters, callee, index))
        return false;

    scope held = elaboration.startHolding;
    const first = held.first;
    holdArguments(elaboration, index);
    const numArguments = elaboration.numHeld - first;

    uint i;
    // `auto`: the loop goes over it.
    auto patterns = scope_.childrenAfter(node, callee);
    for (; !patterns.empty; ++i) {
        const pattern = patterns.front;
        patterns.popFront;
        const isRest = patterns.empty && isLastSequence(parameters, pattern);
        if (isRest) {
            const slot = scope_.node(pattern).slotUse.slot;
            const items = elaboration.ofSequence(
                elaboration.heldFrom(first)[min(i, numArguments) .. $],
            );
            const known = elaboration.meaningIn(scope_, slot);
            if (known == Meaning.open)
                elaboration.bind(scope_, slot, items);
            return known == Meaning.open || known == items;
        }
        // dmd takes a pattern with more arguments than the template has
        // parameters, but an empty sequence is no argument.
        if (i >= numArguments)
            return i >= elaboration.templateOf(index).numParameters;
        const argument = elaboration.heldFrom(first)[i];
        if (!matchesArgument(elaboration, parameters, pattern, argument))
            return false;
    }
    return i >= numArguments
        || haveDefaults(elaboration, elaboration.scopeOf(index), i);
}


// Holds the arguments that dmd keeps for the instance `index`: those in the
// source, but the value that a value parameter has, and then the default ones.
private void holdArguments(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex index,
) {
    const scope_ = elaboration.scopeOf(index);
    const numGiven = cast(uint) elaboration.givenTo(index).length;
    uint i;
    const template_ = elaboration.instance(index).template_;
    foreach (node; scope_.parametersOf(template_)) {
        const use = scope_.node(node).parameterUse;
        const isGiven =
            i < numGiven && use.kind != ParameterUse.Kind.value;
        if (use.kind == ParameterUse.Kind.sequence && isGiven) {
            foreach (rest; i .. numGiven)
                elaboration.hold(elaboration.givenTo(index)[rest]);
            return;
        }
        const argument = isGiven
            ? elaboration.givenTo(index)[i]
            : elaboration.meaningIn(scope_, use.slot);
        elaboration.holdEach(argument);
        ++i;
    }
}


// Whether each parameter of the template of `scope_` from the one with the
// number `first` on has a default. dmd then lets a pattern leave them out, also
// when the instance has other arguments.
private bool haveDefaults(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in size_t first,
) {
    import snakebite.frontends.syntax.representation: TemplateParameterParts;
    import std.range: dropExactly;

    const index = elaboration.instance(scope_.instance).template_;
    foreach (node; scope_.parametersOf(index).dropExactly(first)) {
        const kind = scope_.node(node).parameterUse.kind;
        if (kind == ParameterUse.Kind.sequence)
            break;
        const parts = scope_.parts!TemplateParameterParts(node);
        if (scope_.isAbsent(parts.default_))
            return false;
    }
    return true;
}


// Whether the pattern at `node` is the last parameter, which takes a sequence.
package bool isLastSequence(in Parameters parameters, in NodeIndex node)
    @safe @nogc nothrow pure
{
    const scope_ = parameters.scope_;
    const item = scope_.node(node);
    if (!parameters.has(item))
        return false;
    // `auto`: the loop changes it.
    auto last = NodeIndex.init;
    foreach (parameter; parameters.nodes.save)
        last = parameter;
    if (last.isNone)
        return false;
    const use = scope_.node(last).parameterUse;
    return use.slot == item.slotUse.slot
        && use.kind == ParameterUse.Kind.sequence;
}


// Whether the pattern at `node` can be the template of the instance `index`.
private bool isOfTemplate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in InstanceIndex index,
) {
    import snakebite.frontends.rules.arguments: Argument, argumentMatch;
    import snakebite.frontends.rules.compiletime: meaningOf;

    const scope_ = parameters.scope_;
    const symbol = elaboration.instance(index).symbol;
    if (!parameters.areIn(node)) {
        const wanted = meaningOf(elaboration, scope_, node);
        // Two names can be of one template, and an alias can stand for an
        // instance.
        if (wanted != symbol
                && (!wanted.isSymbol || isAlias(elaboration, wanted)))
            scope_.notImplemented(node, "a pattern with an alias");
        return wanted == symbol;
    }
    const parameter = parameters.at(scope_.node(node).slotUse.slot);
    if (!parameters.has(scope_.node(node)) || parameter.isNone
            || !elaboration.hasOneTemplate(elaboration.symbolOf(symbol)))
        scope_.notImplemented(node, "a parameter that is a template");
    const match = argumentMatch(
        elaboration,
        parameters,
        parameter,
        Argument(symbol),
    );
    return !match.isNull && match.get != Match.none;
}


private bool isAlias(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    import snakebite.frontends.syntax.representation: Template;

    const symbol = elaboration.symbolOf(meaning);
    return elaboration.scopeOf(symbol.module_)
        .template_(symbol.template_).form == Template.Form.alias_;
}


// Whether the argument `argument` of an instance matches the pattern at `node`
// of one.
private bool matchesArgument(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Meaning argument,
) {
    import snakebite.frontends.rules.arguments: Argument, argumentMatch;
    import snakebite.frontends.rules.compiletime: meaningOf;

    const scope_ = parameters.scope_;
    if (!parameters.areIn(node)) {
        const wanted = meaningOf(elaboration, scope_, node);
        if (!argument.isType || !wanted.isType)
            return isArgument(scope_, node, argument, wanted);
    }
    if (argument.isType)
        return deduced(elaboration, parameters, node, argument.type)
            != Match.none;
    const item = scope_.node(node);
    const parameter = parameters.has(item)
        ? parameters.at(item.slotUse.slot)
        : NodeIndex.init;
    if (parameter.isNone)
        scope_.notImplemented(node, otherArgument);
    const match = argumentMatch(
        elaboration,
        parameters,
        parameter,
        Argument(argument),
    );
    if (match.isNull)
        scope_.notImplemented(node, invalidParameterType);
    return match.get != Match.none;
}


private enum invalidParameterType = "a parameter with no valid type";


// Whether the argument `argument` is `wanted`, which the pattern at `node`
// means. They are not both types.
private bool isArgument(
    in Scope scope_,
    in NodeIndex node,
    in Meaning argument,
    in Meaning wanted,
) @safe {
    if (argument == wanted)
        return true;
    // A value can also convert to the type of the argument.
    const areValues = argument.isValue && wanted.isValue;
    if (areValues || !wanted.isValid || wanted.isSequence)
        scope_.notImplemented(node, otherArgument);
    return false;
}


// What the stop at an argument of an instance says.
private enum otherArgument = "this argument of an instance in a pattern";


// Matches the elements of `type`, or what it points to, with the first child
// of the pattern at `node`.
private Match ofNext(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Qualifiers outer,
    in Type type,
) {
    import snakebite.frontends.rules.mergedtypes: isMerged;

    const scope_ = parameters.scope_;
    const child = scope_.firstChild(node);
    const next = elaboration.nextOf(type);
    if (outer == Qualifiers.none)
        return deduced(elaboration, parameters, child, outer, next);
    if (isMerged(scope_, child, outer))
        return ofType(elaboration, scope_, child, outer, next);
    const inner = withoutQualifiers(scope_, child);
    const item = scope_.node(inner.node);
    if (!parameters.has(item))
        return deduced(elaboration, parameters, child, outer, next);

    const slot = item.slotUse.slot;
    const wasOpen = elaboration.meaningIn(scope_, slot) == Meaning.open;
    const match = deduced(elaboration, parameters, child, outer, next);
    const found = elaboration.meaningIn(scope_, slot);
    if (match == Match.none || !found.isType)
        return match;
    const all = combined(outer, inner.qualifiers);
    if (isMadeTwice(elaboration, found.type, all)) {
        elaboration.noteTwice(found.type);
        if (!wasOpen)
            checkOnce(elaboration, scope_, child, found.type);
    }
    return match;
}


// Whether dmd can have `type` two times, when a parameter that is inside a
// type with the qualifiers `outer` stands for it: its parser makes it again
// when it puts qualifiers on a part that has them already. The types of the
// strings of D are known before each program.
private bool isMadeTwice(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in Qualifiers outer,
) {
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic, enum_, struct_, union_, class_, interface_, functionLiteral,
                placeholder:
            return false;
        case pointer, delegate_, dynamicArray, staticArray, associativeArray,
                function_, parameter:
            break;
    }
    if (isString(elaboration, type))
        return false;
    const next = elaboration.nextOf(type).qualifiers;
    return combined(outer, next) == next;
}


private bool isString(Lookup)(ref Elaboration!Lookup elaboration, in Type type)
{
    import snakebite.frontends.rules.types: isCharacter;

    if (elaboration.kindOf(type) != TypeTable.Kind.dynamicArray)
        return false;
    const element = elaboration.nextOf(type);
    return element.isBasic && element.basic.isCharacter
        && element.qualifiers == Qualifiers.immutable_;
}


// Stops when dmd can have two types that are both `type`, which a parameter
// gets from two places. It then says that they are not the same, or that they
// are, and that depends on what else is in the program.
package void checkOnce(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    if (elaboration.isNotedTwice(type))
        scope_.notImplemented(
            node,
            "a parameter that gets one type from two places",
        );
}


// Whether the parser of dmd reads the pattern `a[b]` at `node` as an
// associative array: `b` can be a type, and is not in parentheses. It can also
// be a value.
private bool isTable(in Scope scope_, in NodeIndex node)
    @safe @nogc nothrow pure
{
    return !scope_.node(node).isValueAsked
        && scope_.node(scope_.parts!IndexParts(node).index).canBeType;
}


private Match ofTable(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Qualifiers outer,
    in Type type,
) {
    const scope_ = parameters.scope_;
    if (!isTable(scope_, node))
        return Match.none;
    const key = elaboration.keyOf(type);
    const keyNode = scope_.parts!IndexParts(node).index;
    const keyItem = scope_.node(keyNode);
    // dmd can make the contents of the keys of `type` `const` and not those of
    // the pattern: see `isMerged`.
    if (outer != Qualifiers.none && keyItem.kind != Node.Kind.basicType
            && !parameters.has(keyItem))
        scope_.notImplemented(
            keyNode,
            "the keys of an associative array in a pattern with a qualifier",
        );
    // dmd refuses such keys, but only when the table is a part of a type.
    if (keyItem.kind == Node.Kind.qualified
            && elaboration.kindOf(key) == TypeTable.Kind.staticArray)
        scope_.notImplemented(
            keyNode,
            "a static array as the key of a pattern with a qualifier",
        );
    const keyMatch = deduced(elaboration, parameters, keyNode, key);
    return keyMatch == Match.none
        ? Match.none
        : ofNext(elaboration, parameters, node, outer, type);
}


private Match ofStaticArray(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Qualifiers outer,
    in Type type,
) {
    const scope_ = parameters.scope_;
    const index = scope_.parts!IndexParts(node).index;
    if (!isTable(scope_, node)) {
        if (parameters.areIn(index))
            scope_.notImplemented(index, computedLength);
        // dmd does not compare this length: `int[1]` matches `T[3]`.
        return ofNext(elaboration, parameters, node, outer, type);
    }
    return isLength(elaboration, parameters, index, elaboration.lengthOf(type))
        ? ofNext(elaboration, parameters, node, outer, type)
        : Match.none;
}


private enum computedLength = "a length that is computed from a parameter";


// Whether the name or the member at `node` is the length `length`. A
// parameter gets it as its meaning.
private bool isLength(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in ulong length,
) {
    import snakebite.frontends.rules.arguments: Argument, argumentMatch;
    import snakebite.frontends.rules.compiletime: oneMeaningOf, ofSize;

    const scope_ = parameters.scope_;
    const item = scope_.node(node);
    if (parameters.has(item)) {
        const parameter = parameters.at(item.slotUse.slot);
        if (parameter.isNone)
            return false;
        const match = argumentMatch(
            elaboration,
            parameters,
            parameter,
            Argument(ofSize(elaboration, length)),
        );
        if (match.isNull)
            scope_.notImplemented(node, invalidParameterType);
        return match.get != Match.none;
    }
    if (parameters.areIn(node))
        scope_.notImplemented(node, computedLength);
    const meaning = oneMeaningOf(elaboration, scope_, node);
    if (!meaning.isValid)
        scope_.notImplemented(node, "an index that is not valid");
    return meaning.isValue && elaboration.valueOf(meaning).bits == length;
}


private Match ofParameter(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Qualifiers outer,
    in Type type,
) {
    const scope_ = parameters.scope_;
    const slot = scope_.node(node).slotUse.slot;
    const parameter = parameters.at(slot);
    const kind = parameter.isNone
        ? ParameterUse.Kind.type
        : scope_.node(parameter).parameterUse.kind;
    if (kind == ParameterUse.Kind.alias_) {
        elaboration.bind(scope_, slot, Meaning(type));
        return Match.exact;
    }
    if (kind != ParameterUse.Kind.type)
        return Match.none;

    const own = without(outer, type.qualifiers);
    if (own._match == Match.none)
        return own._match;
    // The elements stay `shared` for dmd 2.113 and not for 2.114.
    const losesShared = (type.qualifiers & Qualifiers.shared_)
        && !(own._rest & Qualifiers.shared_);
    if (losesShared
            && elaboration.kindOf(type) == TypeTable.Kind.staticArray)
        scope_.notImplemented(node, "a static array that loses `shared`");
    const found = elaboration.qualified(type.unqualified, own._rest);
    const known = elaboration.meaningIn(scope_, slot);
    if (known == Meaning.open) {
        elaboration.bind(scope_, slot, Meaning(found));
        return own._match;
    }
    if (known == Meaning(found))
        checkOnce(elaboration, scope_, node, found);
    return known == Meaning(found) || isArrayOf(elaboration, known, found)
        ? Match.exact
        : Match.none;
}


// Whether the parameter that means `known` can also stand for the static array
// `found`: it is a slice of the same elements.
private bool isArrayOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning known,
    in Type found,
) {
    if (!known.isType || elaboration.kindOf(known.type)
            != TypeTable.Kind.dynamicArray
            || elaboration.kindOf(found) != TypeTable.Kind.staticArray)
        return false;
    const element = elaboration.nextOf(found);
    const target = elaboration.nextOf(known.type);
    return conversionOf(elaboration, element, target) >= Match.qualifies;
}


// How a type matches a parameter that has qualifiers in the pattern, and the
// qualifiers that the type of the parameter gets.
private struct Unwrapped {
    private Match _match;
    private Qualifiers _rest;
}


// Matches a type with the qualifiers `own` with a parameter that has the
// qualifiers `asked`.
private Unwrapped without(in Qualifiers asked, in Qualifiers own)
    @safe @nogc nothrow pure
{
    with (Qualifiers) {
        enum readOnlyInout = const_ | inout_;
        if (asked == none)
            return Unwrapped(Match.exact, own);
        if (asked == own)
            return Unwrapped(Match.exact);
        if (own == (asked | shared_) && !(asked & shared_))
            return Unwrapped(Match.exact, shared_);
        if (asked == shared_ && own & shared_)
            return Unwrapped(Match.exact, cast(Qualifiers) (own & ~shared_));
        if (asked == const_)
            return Unwrapped(Match.qualifies, cast(Qualifiers) (own & shared_));
        const isMatch = asked == (shared_ | const_)
            ? own & shared_ || own == immutable_
            : (asked == readOnlyInout && own == immutable_)
                || (asked == (shared_ | readOnlyInout)
                    && (own == immutable_ || own == (shared_ | inout_)));
        return Unwrapped(isMatch ? Match.qualifies : Match.none);
    }
}
