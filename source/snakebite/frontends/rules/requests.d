module snakebite.frontends.rules.requests;


private:


import snakebite.frontends.rules.deduction: Parameters;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.instances: Instance, RequestIndex;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning, Symbol;
import snakebite.frontends.rules.typeconversions: Match;
import snakebite.frontends.syntax.numbers:
    MemberSlot, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    Node, ParameterUse, Template, TemplateParameterParts;


// What the template with arguments at `node` means. The search for an instance
// comes before the choice of a template: the same arguments choose the same
// one each time.
package Meaning instanceMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    const templateNode = scope_.firstChild(node);
    const symbol =
        elaboration.ofOne(templateAt(elaboration, scope_, templateNode));
    if (!symbol.isSymbol)
        return Meaning.invalid;

    const first = elaboration.numHeld;
    scope(exit) elaboration.releaseFrom(first);
    foreach (argument; scope_.childrenAfter(node, templateNode)) {
        const meaning = meaningOf(elaboration, scope_, argument);
        if (!meaning.isValid)
            return Meaning.invalid;
        elaboration.holdEach(meaning);
    }

    uint hash;
    const known = elaboration.findRequest(symbol, first, hash);
    if (known.isNone) {
        const request = elaboration.addRequest(hash, symbol, first);
        return newMeaning(elaboration, symbol, request);
    }
    const instance = elaboration.instanceOf(known);
    if (instance.isNone)
        scope_.notImplemented(node, "a constraint that asks for itself");
    const result = elaboration.instance(instance).result;
    return result == Meaning.inProgress
        ? unfinished(elaboration, scope_, instance, node)
        : result;
}


// The template that the arguments at the use at `node` are for. In a
// template, its own name with arguments is the template, not the member with
// that name.
private Meaning templateAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    const item = scope_.node(node);
    if (item.kind != Node.Kind.slot)
        return meaningOf(elaboration, scope_, node);
    const use = item.slotUse;
    const owner = elaboration.ownerOf(scope_, use);
    const own = elaboration.templateOf(owner);
    return own.eponymousSlot == use.slot
        ? elaboration.instance(owner).symbol
        : meaningOf(elaboration, scope_, node);
}


// The meaning of an instance that needs itself: it is known only when the
// member with its name has one.
private Meaning unfinished(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in InstanceIndex instance,
    in NodeIndex node,
) {
    const slot = elaboration.templateOf(instance).eponymousSlot;
    const member = slot.isNone
        ? Meaning.unset
        : elaboration.meaningIn(elaboration.scopeOf(instance), slot);
    if (!member.isValid)
        scope_.notImplemented(
            node,
            "a compile-time test that depends on the order of analysis",
        );
    return member;
}


// Makes the instance for `request`, which is the first one for its template,
// `symbol`, with its arguments.
private Meaning newMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in RequestIndex request,
) {
    // D has this limit too.
    enum maxDepth = 500;

    const chosen = choose(elaboration, symbol, request);
    if (chosen.isNone || elaboration.depth == maxDepth) {
        // The instance only keeps the answer.
        const Instance failed = { symbol: symbol, result: Meaning.invalid };
        const index = elaboration.addInstance(failed, /*numSlots*/ 0);
        elaboration.answer(request, index);
        return Meaning.invalid;
    }

    const same = sameInstance(elaboration, symbol, request, chosen);
    elaboration.answer(request, same);
    if (same != chosen)
        return elaboration.instance(same).result;

    ++elaboration.depth;
    scope(exit) --elaboration.depth;
    const outerSequence = elaboration.indexedSequence;
    elaboration.indexedSequence = Meaning.unset;
    scope(exit) elaboration.indexedSequence = outerSequence;
    const result = resultOf(elaboration, chosen);
    elaboration.finish(chosen, result);
    return result;
}


// An instance of the template of `symbol` that is the best match for the
// arguments of `request`, or none. Its parameters have their meaning.
private InstanceIndex choose(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in RequestIndex request,
) {
    const set = elaboration.symbolOf(symbol);
    const module_ = elaboration.scopeOf(set.module_);
    InstanceIndex best;
    // `auto`: a better match replaces it.
    auto bestMatch = Match.none;
    // Not `auto`, which is `const` here: it goes over the overloads.
    TemplateIndex template_ = set.template_;
    for (; !template_.isNone;
            template_ = module_.template_(template_).nextOverload) {
        const Instance made = {
            module_: set.module_,
            template_: template_,
            outer: set.instance,
            symbol: symbol,
        };
        const numSlots = module_.template_(template_).numSlots;
        const instance = elaboration.addInstance(made, numSlots);
        const match = matched(elaboration, instance, request);
        if (match == Match.none || match < bestMatch)
            continue;
        if (match == bestMatch) {
            const old = elaboration.instance(best).template_;
            const isNew = isAsSpecial(module_, template_, old);
            const isOld = isAsSpecial(module_, old, template_);
            // Neither is better: D calls it ambiguous.
            if (isNew == isOld)
                return InstanceIndex.init;
            if (isOld)
                continue;
        }
        best = instance;
        bestMatch = match;
    }
    return best;
}


// How well the arguments of `request` match the template of `instance`.
private Match matched(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in RequestIndex request,
) {
    import snakebite.frontends.rules.compiletime: truthOf;
    import std.algorithm.comparison: min;

    const scope_ = elaboration.scopeOf(instance);
    const index = elaboration.instance(instance).template_;
    const template_ = scope_.template_(index);
    const numArguments = elaboration.argumentsOf(request).length;
    if (numArguments > template_.numParameters && !template_.isVariadic)
        return Match.none;

    // The first slots are those of the parameters.
    foreach (slot; 0 .. template_.numParameters)
        elaboration.bind(scope_, MemberSlot(slot), Meaning.open);
    const parameters = Parameters(scope_, scope_.parametersOf(index));
    // `auto`: each parameter can make it worse.
    auto result = Match.exact;
    size_t numDone;
    foreach (node; scope_.parametersOf(index)) {
        const use = scope_.node(node).parameterUse;
        const numBefore = min(numDone++, numArguments);
        const arguments = elaboration.argumentsOf(request)[numBefore .. $];
        if (use.kind == ParameterUse.Kind.sequence) {
            elaboration.bind(
                scope_,
                use.slot,
                elaboration.ofSequence(arguments),
            );
            result = min(result, Match.converts);
            continue;
        }
        const match = arguments.length == 0
            ? defaultMatch(elaboration, scope_, node)
            : argumentMatch(elaboration, parameters, node, arguments[0]);
        if (match == Match.none)
            return match;
        result = min(result, match);
    }

    if (scope_.isAbsent(template_.constraint))
        return result;
    const truth = truthOf(elaboration, scope_, template_.constraint);
    return !truth.isNull && truth.get ? result : Match.none;
}


// A parameter with no argument: an argument before it can have given it a
// meaning, and it can have a default.
private Match defaultMatch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: oneMeaningOf;

    const slot = scope_.node(node).parameterUse.slot;
    if (elaboration.meaningIn(scope_, slot) != Meaning.open)
        return Match.exact;
    const defaultNode = scope_.parts!TemplateParameterParts(node).default_;
    if (scope_.isAbsent(defaultNode))
        return Match.none;
    const meaning = oneMeaningOf(elaboration, scope_, defaultNode);
    if (!meaning.isValid)
        return Match.none;
    elaboration.bind(scope_, slot, meaning);
    return Match.exact;
}


private Match argumentMatch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Meaning argument,
) {
    const scope_ = parameters.scope_;
    final switch (scope_.node(node).parameterUse.kind)
            with (ParameterUse.Kind) {
        case type:
            return typeMatch(elaboration, parameters, node, argument);
        case value:
            return valueMatch(elaboration, scope_, node, argument);
        case alias_:
            return aliasMatch(elaboration, parameters, node, argument);
        case sequence:
            return Match.none;
    }
}


// Gives the parameter at `node` the meaning `meaning`, unless it has another
// one. Returns `match`, or that there is none.
private Match boundTo(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning meaning,
    in Match match,
) {
    const slot = scope_.node(node).parameterUse.slot;
    const known = elaboration.meaningIn(scope_, slot);
    if (known != Meaning.open)
        return known == meaning ? match : Match.none;
    elaboration.bind(scope_, slot, meaning);
    return match;
}


private Match typeMatch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Meaning argument,
) {
    import snakebite.frontends.rules.deduction: deduced;

    if (!argument.isType)
        return Match.none;
    const scope_ = parameters.scope_;
    const special =
        scope_.parts!TemplateParameterParts(node).specialisation;
    if (scope_.isAbsent(special))
        return boundTo(
            elaboration,
            scope_,
            node,
            argument,
            Match.converts,
        );
    const match = deduced(elaboration, parameters, special, argument.type);
    const slot = scope_.node(node).parameterUse.slot;
    // `T : T*` gives `T` the type that the pointer points to.
    if (match == Match.none
            || elaboration.meaningIn(scope_, slot) != Meaning.open)
        return match;
    elaboration.bind(scope_, slot, argument);
    return match;
}


private Match valueMatch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning argument,
) {
    import snakebite.frontends.rules.checking: convertedMeaning;
    import snakebite.frontends.rules.compiletime: meaningOf, typeAt;

    if (!argument.isValue)
        return Match.none;
    const parts = scope_.parts!TemplateParameterParts(node);
    const type = typeAt(elaboration, scope_, parts.type);
    if (type.isNull)
        return Match.none;
    const value =
        convertedMeaning(elaboration, scope_, argument, type.get, node);
    if (!value.isValue)
        return Match.none;
    if (scope_.isAbsent(parts.specialisation)) {
        const match = value == argument ? Match.exact : Match.converts;
        return boundTo(elaboration, scope_, node, value, match);
    }
    const wanted = convertedMeaning(
        elaboration,
        scope_,
        meaningOf(elaboration, scope_, parts.specialisation),
        type.get,
        parts.specialisation,
    );
    return wanted == value
        ? boundTo(elaboration, scope_, node, value, Match.exact)
        : Match.none;
}


private Match aliasMatch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Meaning argument,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.deduction: deduced, hasOpen;

    const scope_ = parameters.scope_;
    const special =
        scope_.parts!TemplateParameterParts(node).specialisation;
    // `auto`: the specialisation changes it.
    auto match = argument.isType ? Match.converts : Match.exact;
    if (scope_.isAbsent(special))
        return boundTo(elaboration, scope_, node, argument, match);
    if (hasOpen(elaboration, scope_, special)) {
        if (!argument.isType)
            scope_.notImplemented(
                special,
                "a specialisation of an `alias` parameter",
            );
        match = deduced(elaboration, parameters, special, argument.type);
    } else if (meaningOf(elaboration, scope_, special) != argument)
        match = Match.none;
    return match == Match.none
        ? match
        : boundTo(elaboration, scope_, node, argument, match);
}


// Whether each argument that `template_` can have is one that `other` can
// have: this makes it at least as special.
private bool isAsSpecial(
    in Scope module_,
    in TemplateIndex template_,
    in TemplateIndex other,
) @safe {
    const own = module_.template_(template_);
    const wider = module_.template_(other);
    if (own.isVariadic && !wider.isVariadic)
        return false;
    if (own.numParameters > wider.numParameters && !wider.isVariadic)
        return false;
    // `auto`: the loop goes over it.
    auto ownNodes = module_.parametersOf(template_);
    foreach (otherNode; module_.parametersOf(other)) {
        const otherKind = module_.node(otherNode).parameterUse.kind;
        if (otherKind == ParameterUse.Kind.sequence)
            return true;
        const otherParts = module_.parts!TemplateParameterParts(otherNode);
        if (ownNodes.empty)
            return !module_.isAbsent(otherParts.default_);
        const node = ownNodes.front;
        ownNodes.popFront;
        if (module_.node(node).parameterUse.kind != otherKind
                && otherKind != ParameterUse.Kind.alias_)
            return false;
        if (module_.isAbsent(otherParts.specialisation))
            continue;
        const parts = module_.parts!TemplateParameterParts(node);
        if (module_.isAbsent(parts.specialisation))
            return false;
        module_.notImplemented(
            node,
            "the order of two templates with a specialisation",
        );
    }
    return true;
}


// The instance that `chosen` is the same as: a default argument, a conversion
// or a deduced parameter can make one that another request made.
private InstanceIndex sameInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in RequestIndex request,
    in InstanceIndex chosen,
) {
    const scope_ = elaboration.scopeOf(chosen);
    const template_ = elaboration.templateOf(chosen);
    const first = elaboration.numHeld;
    scope(exit) elaboration.releaseFrom(first);
    foreach (slot; 0 .. template_.numParameters)
        elaboration.holdEach(
            elaboration.meaningIn(scope_, MemberSlot(slot)),
        );
    const set = elaboration.symbolOf(symbol);
    const index = elaboration.instance(chosen).template_;
    const isOnly = set.template_ == index && template_.nextOverload.isNone;
    if (isOnly
            && elaboration.heldFrom(first) == elaboration.argumentsOf(request))
        return chosen;

    // The arguments that the template has are not those of the request, so
    // the key says that the choice was made.
    const alone = elaboration.ofSymbol(
        Symbol(set.module_, index, set.instance, /*isAlone*/ true),
    );
    const own = requestedBefore(elaboration, alone, first, chosen);
    // With one template, the request with all arguments is the same too.
    return own == chosen && isOnly
        ? requestedBefore(elaboration, symbol, first, chosen)
        : own;
}


// The instance of `symbol` with the arguments that are held from `first` on.
// It is `chosen` when no request asked for it.
private InstanceIndex requestedBefore(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in uint first,
    in InstanceIndex chosen,
) {
    uint hash;
    const known = elaboration.findRequest(symbol, first, hash);
    if (!known.isNone && !elaboration.instanceOf(known).isNone)
        return elaboration.instanceOf(known);
    if (known.isNone)
        elaboration.addRequest(hash, symbol, first, chosen);
    return chosen;
}


// Reads the body of the template for `instance`.
private Meaning resultOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.declarations: constantMeaning;

    const scope_ = elaboration.scopeOf(instance);
    const template_ = elaboration.templateOf(instance);
    final switch (template_.form) with (Template.Form) {
        case constant:
            return constantMeaning(
                elaboration,
                scope_,
                template_.type,
                template_.value,
            );
        case alias_:
            return meaningOf(elaboration, scope_, template_.value);
        case block:
            return memberOfBlock(elaboration, scope_, template_.numSlots);
    }
}


// Reads the block of the template for the instance of `scope_`, which has
// `numSlots` slots. Returns what the member with the name of the template
// means.
private Meaning memberOfBlock(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in uint numSlots,
) {
    if (!declaresBlock(elaboration, scope_, numSlots))
        return Meaning.invalid;
    const template_ = elaboration.templateOf(scope_.instance);
    const slot = template_.eponymousSlot;
    const member = slot.isNone
        ? Meaning.unset
        : elaboration.meaningIn(scope_, slot);
    if (member == Meaning.unset)
        scope_.notImplementedAt(
            scope_.positionOf(template_.parameters),
            "a template with no member that has its name",
        );
    return member;
}


// Reads the declarations in the block of the template for the instance of
// `scope_`, which has `numSlots` slots. Returns whether they are valid.
private bool declaresBlock(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in uint numSlots,
) {
    import snakebite.frontends.rules.declarations: declare;

    const index = elaboration.instance(scope_.instance).template_;
    elaboration.demandBody(scope_.module_, index);
    // The parse of the block gives the template more slots.
    const newNumSlots = scope_.template_(index).numSlots;
    elaboration.extend(scope_.instance, numSlots, newNumSlots);
    return declare(elaboration, scope_, scope_.bodyOf(index));
}


// Whether the declarations in the function literal `literal` are valid. Each
// use of the literal reads them again: the names around it can have changed.
package bool isValidLiteral(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TemplateIndex literal,
) {
    const Instance made = {
        module_: scope_.module_,
        template_: literal,
        outer: scope_.instance,
    };
    const index = elaboration.addInstance(made, /*numSlots*/ 0);
    return declaresBlock(
        elaboration,
        elaboration.scopeOf(index),
        /*numSlots*/ 0,
    );
}
