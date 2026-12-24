module snakebite.frontends.rules.requests;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.instances: Instance, Instances;
import snakebite.frontends.rules.meanings: Meaning, Symbol;
import snakebite.frontends.rules.typeconversions: Match;
import snakebite.frontends.syntax.representation:
    Node, ParameterUse, SlotUse, Template;


// What the template with arguments at `node` means. The search for an instance
// comes before the choice of a template: the same arguments choose the same
// one each time.
package Meaning instanceMeaning(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf, ofOne;

    const symbol =
        templateAt(elaboration, scope_, node + 1).ofOne(elaboration);
    if (!symbol.isSymbol)
        return Meaning.invalid;

    const first = elaboration.arguments.length;
    scope(exit) elaboration.arguments.truncate(first);
    const end = scope_.after(node);
    for (uint argument = scope_.after(node + 1); argument != end;
            argument = scope_.after(argument)) {
        const meaning = meaningOf(elaboration, scope_, argument);
        if (!meaning.isValid)
            return Meaning.invalid;
        if (meaning.isSequence)
            foreach (item; elaboration.meanings.itemsOf(meaning))
                elaboration.arguments.put(item);
        else
            elaboration.arguments.put(meaning);
    }

    Instances.Missed missed;
    const known = elaboration.instances.find(
        symbol, elaboration.arguments.items[first .. $], missed);
    if (known == Instances.none)
        return newInstance(elaboration, symbol, first, missed);
    const result = elaboration.instances.items[known].result;
    return result == Meaning.inProgress
        ? unfinished(elaboration, scope_, known, node) : result;
}


// The template that the arguments at the use at `node` are for. In a
// template, its own name with arguments is the template, not the member with
// that name.
private Meaning templateAt(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    if (scope_.node(node).kind != Node.Kind.slot)
        return meaningOf(elaboration, scope_, node);
    const use = SlotUse(scope_.node(node));
    const owner = elaboration.instances.items[
        elaboration.instanceAt(scope_, use.depth)];
    const template_ =
        elaboration.host.syntaxOf(owner.module_).templates[owner.template_];
    return template_.eponymousSlot == use.slot
        ? owner.symbol : meaningOf(elaboration, scope_, node);
}


// The meaning of an instance that needs itself: it is known only when the
// member with its name has one.
private Meaning unfinished(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint instance,
    in uint node,
) {
    const made = elaboration.scopeOf(instance);
    const template_ = made.syntax.templates[
        elaboration.instances.items[instance].template_];
    if (template_.eponymousSlot != Template.none) {
        const member = elaboration.meaningIn(made, template_.eponymousSlot);
        if (member.isValid)
            return member;
    }
    scope_.syntax.notImplemented(node,
        "a compile-time test that depends on the order of analysis");
}


// Makes the instance of `symbol` with the arguments of `elaboration` from
// `first` on.
private Meaning newInstance(Host)(
    ref Elaboration!Host elaboration, in Meaning symbol, in uint first,
    in Instances.Missed missed,
) {
    // D has this limit too.
    enum maxDepth = 500;

    const request = elaboration.instances.add(missed, symbol,
        elaboration.arguments.items[first .. $], Instances.none);
    // An answer for a request that asks for itself, before the choice.
    const chosen = choose(elaboration, symbol, request);
    if (chosen == Instances.none || elaboration.depth == maxDepth) {
        // The instance has no slots: it only keeps the answer.
        const failed = elaboration.instances.items.put(Instance(
            /*module_*/ 0, /*template_*/ 0, Instances.none, /*firstSlot*/ 0,
            symbol, Meaning.invalid));
        elaboration.instances.answer(request, failed);
        return Meaning.invalid;
    }

    const same = sameInstance(elaboration, symbol, request, chosen);
    elaboration.instances.answer(request, same);
    if (same != chosen)
        return elaboration.instances.items[same].result;

    ++elaboration.depth;
    scope(exit) --elaboration.depth;
    const outerSequence = elaboration.indexedSequence;
    elaboration.indexedSequence = Meaning.unset;
    scope(exit) elaboration.indexedSequence = outerSequence;
    const result = resultOf(elaboration, chosen);
    elaboration.instances.items[chosen].result = result;
    return result;
}


// An instance of the template of `symbol` that is the best match for the
// arguments of `request`, or `Instances.none`. Its parameters have their
// meaning.
private uint choose(Host)(
    ref Elaboration!Host elaboration, in Meaning symbol, in uint request,
) {
    const set = elaboration.meanings.symbolOf(symbol);
    const syntax = elaboration.host.syntaxOf(set.module_);
    uint best = Instances.none;
    auto bestMatch = Match.none;
    for (uint template_ = set.template_; template_ != Template.none;
            template_ = syntax.templates[template_].nextOverload) {
        const instance = elaboration.instances.items.put(Instance(
            set.module_, template_, set.instance,
            elaboration.instances.slots.length, symbol));
        elaboration.instances.extend(
            instance, /*numKept*/ 0, syntax.templates[template_].numSlots);
        const match = matched(elaboration, instance, request);
        if (match == Match.none)
            continue;
        if (best != Instances.none && match == bestMatch) {
            const old = elaboration.instances.items[best].template_;
            const isNew = isAsSpecial(*syntax, template_, old);
            const isOld = isAsSpecial(*syntax, old, template_);
            // Neither is better: D calls it ambiguous.
            if (isNew == isOld)
                return Instances.none;
            if (isOld)
                continue;
        } else if (match < bestMatch)
            continue;
        best = instance;
        bestMatch = match;
    }
    return best;
}


// How well the arguments of `request` match the template of `instance`.
private Match matched(Host)(
    ref Elaboration!Host elaboration, in uint instance, in uint request,
) {
    import snakebite.frontends.rules.compiletime: truthOf;
    import snakebite.frontends.rules.deduction: Parameters;
    import std.algorithm.comparison: min;

    const scope_ = elaboration.scopeOf(instance);
    const template_ = scope_.syntax.templates[
        elaboration.instances.items[instance].template_];
    const numArguments = elaboration.instances.argumentsOf(request).length;
    if (numArguments > template_.numParameters && !template_.isVariadic)
        return Match.none;

    // The first slots are those of the parameters.
    foreach (slot; 0 .. template_.numParameters)
        elaboration.bind(scope_, slot, Meaning.open);
    const parameters = Parameters(
        scope_, template_.parameters, template_.constraint);
    auto result = Match.exact;
    uint node = template_.parameters;
    foreach (index; 0 .. template_.numParameters) {
        const use = ParameterUse(scope_.node(node));
        Match match;
        if (use.kind == ParameterUse.Kind.sequence) {
            const rest =
                elaboration.instances.argumentsOf(request)[
                    min(index, numArguments) .. $];
            elaboration.bind(scope_, use.slot,
                elaboration.meanings.ofSequence(rest));
            match = Match.converts;
        } else if (index < numArguments)
            match = argumentMatch(elaboration, parameters, scope_, node,
                elaboration.instances.argumentsOf(request)[index]);
        else
            match = defaultMatch(elaboration, scope_, node);
        if (match == Match.none)
            return match;
        result = min(result, match);
        node = scope_.after(node);
    }

    if (scope_.isAbsent(template_.constraint))
        return result;
    const truth = truthOf(elaboration, scope_, template_.constraint);
    return !truth.isNull && truth.get ? result : Match.none;
}


// A parameter with no argument: an argument before it can have given it a
// meaning, and it can have a default.
private Match defaultMatch(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf, ofOne;

    const slot = ParameterUse(scope_.node(node)).slot;
    if (elaboration.meaningIn(scope_, slot) != Meaning.open)
        return Match.exact;
    const defaultNode = scope_.after(scope_.after(node + 1));
    if (scope_.isAbsent(defaultNode))
        return Match.none;
    const meaning =
        meaningOf(elaboration, scope_, defaultNode).ofOne(elaboration);
    if (!meaning.isValid)
        return Match.none;
    elaboration.bind(scope_, slot, meaning);
    return Match.exact;
}


private Match argumentMatch(Parameters, Host)(
    ref Elaboration!Host elaboration, in Parameters parameters,
    in Scope scope_, in uint node, in Meaning argument,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.deduction: deduced, hasOpen;

    const use = ParameterUse(scope_.node(node));
    const special = scope_.after(node + 1);
    const isPlain = scope_.isAbsent(special);
    auto match = Match.converts;
    // The type is explicit: the parameter for a value changes a copy of
    // `argument`.
    Meaning bound = argument;

    final switch (use.kind) with (ParameterUse.Kind) {
        case sequence:
            return Match.none;
        case type:
            if (!argument.isType)
                return Match.none;
            if (!isPlain) {
                match = deduced(
                    elaboration, parameters, special, argument.type);
                if (match == Match.none)
                    return match;
                // `T : T*` gives `T` the type that the pointer points to.
                if (elaboration.meaningIn(scope_, use.slot) != Meaning.open)
                    return match;
            }
            break;
        case value: {
            match = valueMatch(elaboration, scope_, node, argument, bound);
            if (match == Match.none)
                return match;
            break;
        }
        case alias_:
            if (argument.isSymbol || argument.isValue)
                match = Match.exact;
            if (isPlain)
                break;
            if (!hasOpen(elaboration, scope_, special)) {
                if (meaningOf(elaboration, scope_, special) != argument)
                    return Match.none;
                break;
            }
            if (!argument.isType)
                scope_.syntax.notImplemented(special,
                    "a specialisation of an `alias` parameter");
            match = deduced(elaboration, parameters, special, argument.type);
            if (match == Match.none)
                return match;
            break;
    }
    const known = elaboration.meaningIn(scope_, use.slot);
    if (known != Meaning.open)
        return known == bound ? match : Match.none;
    elaboration.bind(scope_, use.slot, bound);
    return match;
}


private Match valueMatch(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
    in Meaning argument, ref Meaning bound,
) {
    import snakebite.frontends.rules.checking: convertedMeaning;
    import snakebite.frontends.rules.compiletime: meaningOf, typeAt;

    if (!argument.isValue)
        return Match.none;
    const type = typeAt(elaboration, scope_, node + 1);
    if (type.isNull)
        return Match.none;
    bound = convertedMeaning(elaboration, scope_, argument, type.get, node);
    if (!bound.isValue)
        return Match.none;
    const special = scope_.after(node + 1);
    if (!scope_.isAbsent(special)) {
        const wanted = convertedMeaning(elaboration, scope_,
            meaningOf(elaboration, scope_, special), type.get, special);
        return wanted == bound ? Match.exact : Match.none;
    }
    return bound == argument ? Match.exact : Match.converts;
}


// Whether each argument that `template_` can have is one that `other` can
// have: this makes it at least as special.
private bool isAsSpecial(Syntax)(
    ref const Syntax syntax, in uint template_, in uint other,
) {
    const own = syntax.templates[template_];
    const wider = syntax.templates[other];
    if (own.isVariadic && !wider.isVariadic)
        return false;
    if (own.numParameters > wider.numParameters && !wider.isVariadic)
        return false;
    uint node = own.parameters;
    uint otherNode = wider.parameters;
    foreach (index; 0 .. wider.numParameters) {
        const otherUse = ParameterUse(syntax.nodes[otherNode]);
        if (otherUse.kind == ParameterUse.Kind.sequence)
            return true;
        const special = syntax.after(otherNode + 1);
        if (index >= own.numParameters)
            return syntax.nodes[syntax.after(special)].kind
                != Node.Kind.absent;
        const use = ParameterUse(syntax.nodes[node]);
        if (use.kind != otherUse.kind
                && otherUse.kind != ParameterUse.Kind.alias_)
            return false;
        const ownSpecial = syntax.after(node + 1);
        if (syntax.nodes[special].kind != Node.Kind.absent) {
            if (syntax.nodes[ownSpecial].kind == Node.Kind.absent)
                return false;
            syntax.notImplemented(node,
                "the order of two templates with a specialisation");
        }
        node = syntax.after(node);
        otherNode = syntax.after(otherNode);
    }
    return true;
}


// The instance that `chosen` is the same as: a default argument, a conversion
// or a deduced parameter can make one that another request made.
private uint sameInstance(Host)(
    ref Elaboration!Host elaboration, in Meaning symbol, in uint request,
    in uint chosen,
) {
    const scope_ = elaboration.scopeOf(chosen);
    const index = elaboration.instances.items[chosen].template_;
    const template_ = scope_.syntax.templates[index];

    const first = elaboration.arguments.length;
    scope(exit) elaboration.arguments.truncate(first);
    foreach (slot; 0 .. template_.numParameters) {
        const meaning = elaboration.meaningIn(scope_, slot);
        if (meaning.isSequence)
            foreach (item; elaboration.meanings.itemsOf(meaning))
                elaboration.arguments.put(item);
        else
            elaboration.arguments.put(meaning);
    }
    const set = elaboration.meanings.symbolOf(symbol);
    const isOnly = set.template_ == index
        && template_.nextOverload == Template.none;
    if (isOnly && elaboration.arguments.items[first .. $]
            == elaboration.instances.argumentsOf(request))
        return chosen;

    // The arguments that the template has are not those of the request, so
    // the key says that the choice was made.
    const own = elaboration.meanings.ofSymbol(
        Symbol(set.module_, index, set.instance, /*isAlone*/ true));
    foreach (key; [own, symbol]) {
        // With one template, the request with all arguments is the same too.
        if (key == symbol && !isOnly)
            continue;
        Instances.Missed missed;
        const known = elaboration.instances.find(
            key, elaboration.arguments.items[first .. $], missed);
        if (known != Instances.none)
            return known;
        elaboration.instances.add(missed, key,
            elaboration.arguments.items[first .. $], chosen);
    }
    return chosen;
}


// Reads the body of the template for `instance`.
private Meaning resultOf(Host)(
    ref Elaboration!Host elaboration, in uint instance,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.declarations: constantMeaning, declare;

    const scope_ = elaboration.scopeOf(instance);
    const index = elaboration.instances.items[instance].template_;
    // The type is explicit: the parse of the body gives it more slots.
    Template template_ = scope_.syntax.templates[index];
    final switch (template_.form) with (Template.Form) {
        case constant:
            return constantMeaning(
                elaboration, scope_, template_.type, template_.value);
        case alias_:
            return meaningOf(elaboration, scope_, template_.value);
        case block: {
            const numKept = template_.numSlots;
            elaboration.host.demandBody(scope_.module_, index);
            template_ = scope_.syntax.templates[index];
            elaboration.instances.extend(
                instance, numKept, template_.numSlots);
            if (!declare(elaboration, scope_, bodyOf(scope_, template_)))
                return Meaning.invalid;
            const member = template_.eponymousSlot == Template.none
                ? Meaning.unset
                : elaboration.meaningIn(scope_, template_.eponymousSlot);
            if (member == Meaning.unset)
                scope_.syntax.notImplemented(template_.parameters,
                    "a template with no member that has its name");
            return member;
        }
    }
}


package uint bodyOf(in Scope scope_, in Template template_)
    @safe @nogc nothrow pure
{
    return scope_.syntax.blocks[template_.block].firstNode;
}


// Whether the declarations in the function literal `literal` are valid. Each
// use of the literal reads them again: the names around it can have changed.
package bool isValidLiteral(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint literal,
) {
    import snakebite.frontends.rules.declarations: declare;

    elaboration.host.demandBody(scope_.module_, literal);
    const template_ = scope_.syntax.templates[literal];
    const instance = elaboration.instances.items.put(Instance(
        scope_.module_, literal, scope_.instance,
        elaboration.instances.slots.length));
    elaboration.instances.extend(
        instance, /*numKept*/ 0, template_.numSlots);
    const inside = elaboration.scopeOf(instance);
    return declare(elaboration, inside, bodyOf(inside, template_));
}
