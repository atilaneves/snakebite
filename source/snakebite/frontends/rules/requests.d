module snakebite.frontends.rules.requests;


private:


import snakebite.frontends.rules.elaboration:
    Elaboration, orderOfAnalysis, Scope;
import snakebite.frontends.rules.instances: Instance, RequestIndex;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning, Symbol;
import snakebite.frontends.syntax.numbers:
    MemberSlot, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    Node, Template, TemplateParameterParts;


// What the template with arguments at `node` means. The search for an instance
// comes before the choice of a template: the same arguments choose the same
// one each time.
package Meaning instanceMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    scope held = elaboration.startHolding;
    const first = held.first;
    const symbol = holdRequest(elaboration, scope_, node);
    if (!symbol.isValid)
        return symbol;

    uint hash;
    const known = elaboration.findRequest(symbol, first, hash);
    if (known.isNone) {
        const request = elaboration.addRequest(hash, symbol, first);
        elaboration.enter(scope_, node);
        scope(exit) elaboration.leave;
        return newMeaning(elaboration, symbol, request, first);
    }
    const instance = elaboration.instanceOf(known);
    if (instance.isNone)
        scope_.notImplemented(node, "a constraint that asks for itself");
    const result = elaboration.instance(instance).result;
    return result == Meaning.inProgress
        ? unfinished(elaboration, scope_, instance, node)
        : result;
}


// Holds what the arguments of the template at `node` mean, with each sequence
// as its items. Returns the template, or `Meaning.invalid`.
private Meaning holdRequest(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    const templateNode = scope_.firstChild(node);
    const symbol = templateAt(elaboration, scope_, templateNode);
    if (symbol.isSequence)
        scope_.notImplemented(templateNode, "a sequence as a template");
    if (!symbol.isSymbol)
        return Meaning.invalid;
    foreach (argument; scope_.childrenAfter(node, templateNode)) {
        const meaning = meaningOf(elaboration, scope_, argument);
        if (!meaning.isValid)
            return Meaning.invalid;
        elaboration.holdEach(meaning);
    }
    return symbol;
}


// The instance that the template with arguments at `node`, whose meaning is
// known, stands for. None when this frontend does not know it yet.
package InstanceIndex knownInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    scope held = elaboration.startHolding;
    const first = held.first;
    const symbol = holdRequest(elaboration, scope_, node);
    if (!symbol.isValid)
        return InstanceIndex.init;
    uint hash;
    const known = elaboration.findRequest(symbol, first, hash);
    return known.isNone ? InstanceIndex.init : elaboration.instanceOf(known);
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
        scope_.notImplemented(node, orderOfAnalysis);
    return member;
}


// Makes the instance for `request`, which is the first one for its template,
// `symbol`, with its arguments. They are held from `first` on.
private Meaning newMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in RequestIndex request,
    in uint first,
) {
    import snakebite.frontends.rules.overloads: choose;

    // D stops the compile at this number of instances that are in each other.
    enum maxNested = 500;

    const chosen =
        choose(elaboration, symbol, first, elaboration.numHeld - first);
    const isTooDeep = elaboration.numInProgress == maxNested;
    if (isTooDeep)
        elaboration.hasEndlessTemplate = true;
    if (chosen.isNone || isTooDeep) {
        // The instance only keeps the answer.
        const failed = Instance(symbol: symbol, result: Meaning.invalid);
        const index = elaboration.addInstance(failed, /*numSlots*/ 0);
        elaboration.answer(request, index);
        return Meaning.invalid;
    }

    const same = sameInstance(elaboration, symbol, request, chosen);
    elaboration.answer(request, same);
    if (same != chosen)
        return elaboration.instance(same).result;

    ++elaboration.numInProgress;
    scope(exit) --elaboration.numInProgress;
    const outerSequence = elaboration.indexedSequence;
    elaboration.indexedSequence = Meaning.unset;
    scope(exit) elaboration.indexedSequence = outerSequence;
    const result = resultOf(elaboration, chosen);
    elaboration.finish(chosen, result);
    return result;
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
    scope held = elaboration.startHolding;
    const first = held.first;
    foreach (slot; 0 .. template_.numParameters)
        elaboration.holdEach(elaboration.meaningIn(scope_, MemberSlot(slot)));
    const set = elaboration.symbolOf(symbol);
    const index = elaboration.instance(chosen).template_;
    const isOnly = set.template_ == index && template_.nextOverload.isNone
        && !hasSpecialisation(scope_, index);
    if (isOnly
            && elaboration.heldFrom(first) == elaboration.argumentsOf(request))
        return chosen;

    // The arguments that the template has can be others than those of the
    // request, so the key says that the choice was made.
    const alone = elaboration.ofSymbol(
        Symbol(set.module_, index, set.instance, /*isAlone*/ true),
    );
    const own = requestedBefore(elaboration, alone, first, chosen);
    // With one template, the request with all arguments is the same too.
    return own == chosen && isOnly
        ? requestedBefore(elaboration, symbol, first, chosen)
        : own;
}


// Whether a parameter of the template `index` has a specialisation. Then an
// argument is not what the parameter means: with `template A(T : T*)`, the
// parameter of `A!(int**)` is `int*`, and `A!(int*)` is another instance.
private bool hasSpecialisation(in Scope scope_, in TemplateIndex index)
    @safe @nogc nothrow pure
{
    foreach (node; scope_.parametersOf(index)) {
        const parts = scope_.parts!TemplateParameterParts(node);
        if (!scope_.isAbsent(parts.specialisation))
            return true;
    }
    return false;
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
    import snakebite.frontends.rules.declarations:
        aliasedMeaning, constantMeaning;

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
            return aliasedMeaning(elaboration, scope_, template_.value);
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
    import snakebite.frontends.rules.compiletime: meaningOf;

    readBlock(elaboration, scope_, numSlots);
    const index = elaboration.instance(scope_.instance).template_;
    const template_ = scope_.template_(index);
    // dmd makes no instance then: it reads no other declaration in the block,
    // so an error in one is no error of the program.
    if (!template_.argumentAlias.isNone)
        return meaningOf(elaboration, scope_, template_.argumentAlias);
    if (!declaresBlock(elaboration, scope_))
        return Meaning.invalid;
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


// Parses the block of the template of the instance of `scope_` if nothing did
// before. The instance has `numSlots` slots; it gets one for each name in the
// block.
private void readBlock(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in uint numSlots,
) {
    const index = elaboration.instance(scope_.instance).template_;
    elaboration.demandBody(scope_.module_, index);
    const newNumSlots = scope_.template_(index).numSlots;
    elaboration.extend(scope_.instance, numSlots, newNumSlots);
}


// Whether the declarations in the block of the template, which is parsed, are
// valid for the instance of `scope_`.
private bool declaresBlock(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import snakebite.frontends.rules.declarations: declare;

    const index = elaboration.instance(scope_.instance).template_;
    return declare(elaboration, scope_, scope_.bodyOf(index));
}


// Whether the declarations in the function literal at `node` are valid. Each
// use of the literal reads them again: the names around it can have changed.
package bool isValidLiteral(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    elaboration.enter(scope_, node);
    scope(exit) elaboration.leave;
    const made = Instance(
        module_: scope_.module_,
        template_: scope_.node(node).template_,
        outer: scope_.instance,
    );
    const index = elaboration.addInstance(made, /*numSlots*/ 0);
    const inner = elaboration.scopeOf(index);
    readBlock(elaboration, inner, /*numSlots*/ 0);
    return declaresBlock(elaboration, inner);
}
