module snakebite.frontends.rules.overloads;


private:


import core.stdc.limits: CHAR_BIT;
import snakebite.frontends.rules.arguments: Argument, isDependent;
import snakebite.frontends.rules.deduction: Parameters;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.instances: Instance;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning, Symbol;
import snakebite.frontends.rules.nesting: Origin;
import snakebite.frontends.rules.typeconversions: Match;
import snakebite.frontends.syntax.numbers:
    MemberSlot, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    Node, ParameterUse, Template, TemplateParameterParts;
import std.algorithm.comparison: min;
import std.typecons: nullable, Nullable;


// Arguments that the elaboration holds.
package struct Arguments {
    // The first one of those that are held.
    package uint first;
    package uint numArguments;
    // How many arguments the call has that follows them, or null when none
    // does. The elaboration holds one more item before those arguments.
    package Nullable!uint numCalled;
    // The bit `i` says that the argument `i` is of `Argument.Kind.any`, and in
    // the other mask of `Argument.Kind.specialised`. Only the comparison of two
    // templates has such arguments, and it stops when there are more
    // parameters than bits. Bits need no storage for each request.
    private ulong _any;
    private ulong _specialised;

    // The argument `index` of the call.
    private Meaning calledAt(Lookup)(
        ref const Elaboration!Lookup elaboration,
        in uint index,
    ) const {
        return elaboration.heldFrom(first)[numArguments + 1 + index];
    }

    private enum maxNumAny = CHAR_BIT * _any.sizeof;

    private Argument.Kind kindAt(in uint index) const {
        if (index >= maxNumAny)
            return Argument.Kind.one;
        if (_specialised >> index & 1)
            return Argument.Kind.specialised;
        return _any >> index & 1 ? Argument.Kind.any : Argument.Kind.one;
    }

    private Argument at(Lookup)(
        ref const Elaboration!Lookup elaboration,
        in uint index,
    ) const {
        return Argument(elaboration.heldFrom(first)[index], kindAt(index));
    }
}


// How well a template matches, in the order in which dmd compares two of them.
private struct Matches {
    @safe @nogc nothrow pure:

    // How well the parameters of the template take their arguments.
    private Match ofTemplate = Match.exact;
    // How well the arguments of a call match the types that the source gives
    // the parameters of the function, with the parameters of the template in
    // them.
    private Match ofPattern = Match.exact;
    // How well those arguments convert to the types that the parameters of the
    // function then have. dmd finds out only after the choice that one does
    // not.
    private Match ofCall = Match.exact;

    private static Matches none() {
        return Matches(Match.none, Match.none, Match.none);
    }

    private bool isNone() const {
        return ofTemplate == Match.none;
    }
}


// An instance of the template of `symbol` that is the best match for
// `arguments`, or none. Its parameters have their meaning.
package InstanceIndex choose(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in Arguments arguments,
    in Origin origin,
) {
    import snakebite.frontends.rules.compiletime: valueOfFunction;
    import snakebite.frontends.rules.nesting: originAround;
    import snakebite.frontends.rules.plainfunctions: checkNoTemplate;

    const set = elaboration.symbolOf(symbol);
    const module_ = elaboration.scopeOf(set.module_);
    InstanceIndex best;
    // `auto`: a better match replaces it.
    auto bestMatch = Matches.none;
    // Whether another template is as good as the best one.
    bool isAmbiguous;
    // A value parameter that gets the value of a function: see `calledFor`.
    NodeIndex called;
    foreach (template_; elaboration.overloadsOf(set)) {
        const form = module_.template_(template_).form;
        const isPlain = form == Template.Form.function_;
        // A function that is no template takes no arguments of a template.
        if (isPlain && !set.isAlone) {
            checkNoTemplate(elaboration, module_, symbol);
            return InstanceIndex.init;
        }
        const instance = newInstance(
            elaboration,
            symbol,
            set,
            module_,
            template_,
            isPlain ? originAround(elaboration, set.instance) : origin,
        );
        const calledHere = calledFor(elaboration, instance, arguments);
        if (!calledHere.isNone) {
            called = calledHere;
            continue;
        }
        if (form == Template.Form.functionTemplate)
            elaboration.setOrigin(instance, origin.whileMatched);
        const match = matched(
            elaboration,
            instance,
            arguments,
            origin,
            WithConstraint.yes,
        );
        // An error in the constraint of one template is an error of the
        // program, also when another template matches.
        if (match.isNull)
            return InstanceIndex.init;
        if (match.get.isNone)
            continue;
        // Not `auto`, which is `const` here: each step can change it.
        int order = match.get.ofTemplate - bestMatch.ofTemplate;
        if (order == 0)
            order = match.get.ofPattern - bestMatch.ofPattern;
        if (order == 0) {
            const old = elaboration.instance(best).template_;
            order = asSpecial(elaboration, symbol, module_, template_, old)
                - asSpecial(elaboration, symbol, module_, old, template_);
        }
        const areFunctions =
            order == 0 && module_.template_(template_).isFunction;
        if (areFunctions) {
            order = match.get.ofCall - bestMatch.ofCall;
            if (order == 0 && !isAmbiguous && !arguments.numCalled.isNull)
                order =
                    orderOfFunctions(elaboration, instance, best, arguments);
            if (order == 0)
                module_.notImplementedAt(
                    module_.positionOf(
                        module_.template_(template_).calledWith,
                    ),
                    twoMatches,
                );
        }
        isAmbiguous = order == 0;
        if (order <= 0)
            continue;
        best = instance;
        bestMatch = match.get;
    }
    if (!called.isNone && bestMatch.ofTemplate <= Match.converts)
        module_.notImplemented(called, valueOfFunction);
    return isAmbiguous || bestMatch.ofCall == Match.none
        ? InstanceIndex.init
        : best;
}


// The first value parameter of the template of `instance` that gets a function
// as its argument, or none. dmd calls the function to get a value. If that is
// possible, the template matches with a conversion and not better
// (`matchArgValue`), so nothing has to call the function when another template
// matches better. None also where another part of the template can say how it
// matches.
private NodeIndex calledFor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in Arguments arguments,
) {
    import snakebite.frontends.rules.arguments: isFunction;
    import snakebite.frontends.syntax.representation: TemplateParameterParts;

    const scope_ = elaboration.scopeOf(instance);
    const index = elaboration.instance(instance).template_;
    const template_ = scope_.template_(index);
    const hasOthers = template_.isFunction
        || !scope_.isAbsent(template_.constraint)
        || arguments.numArguments != template_.numParameters;
    if (hasOthers)
        return NodeIndex.init;
    const parameters = Parameters(scope_, scope_.parametersOf(index));
    uint numDone;
    foreach (node; parameters.nodes.save) {
        const argument = arguments.at(elaboration, numDone++);
        const use = scope_.node(node).parameterUse;
        const isCalled = use.kind == ParameterUse.Kind.value
            && isFunction(elaboration, argument)
            && !isDependent(parameters, use.slot)
            && scope_.isAbsent(
                scope_.parts!TemplateParameterParts(node).specialisation,
            );
        if (isCalled)
            return node;
    }
    return NodeIndex.init;
}


package enum twoMatches = "the choice between two functions that both match";


// Says which of the functions `function_` and `other`, which match the call as
// well, D prefers: more than zero for `function_`, less for `other`. That is
// the one whose parameters the other one takes better. The parameters of both
// are locals.
private int orderOfFunctions(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex function_,
    in InstanceIndex other,
    in Arguments arguments,
) {
    return asSpecialFunction(elaboration, function_, other, arguments)
        - asSpecialFunction(elaboration, other, function_, arguments);
}


// How well `other` can be called with the parameters of `function_`.
private Match asSpecialFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex function_,
    in InstanceIndex other,
    in Arguments arguments,
) {
    import snakebite.frontends.rules.calls: matchOf;
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.syntax.representation: ParameterParts;

    const from = elaboration.scopeOf(function_);
    const to = elaboration.scopeOf(other);
    // `auto`: a loop goes over it.
    auto given = from.calledWith(elaboration.instance(function_).template_);
    // `auto`: each parameter can make it worse.
    auto result = Match.exact;
    uint numDone;
    foreach (node; to.calledWith(elaboration.instance(other).template_)) {
        const parts = to.parts!ParameterParts(node);
        if (given.empty)
            return to.isAbsent(parts.default_) ? Match.none : result;
        const argument = given.front;
        given.popFront;
        const number = numDone++;
        const hasAddress = number < arguments.numCalled.get
            && arguments.calledAt(elaboration, number).hasAddress;
        const isRef = to.node(node).passedAs.isRefFor(hasAddress);
        if (isRef && !from.node(argument).passedAs.isRefFor(hasAddress))
            return Match.none;
        const type =
            typeAt(elaboration, from, from.parts!ParameterParts(argument).type);
        const match = matchOf(
            elaboration,
            type.get,
            typeAt(elaboration, to, parts.type).get,
            isRef,
        );
        if (match.isNull)
            to.notImplemented(
                node,
                "the order of two functions that depends on a conversion",
            );
        result = min(result, match.get);
        if (result == Match.none)
            return result;
    }
    return given.empty ? result : Match.none;
}


private InstanceIndex newInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in Symbol set,
    in Scope scope_,
    in TemplateIndex template_,
    in Origin origin,
) {
    const made = Instance(
        module_: set.module_,
        template_: template_,
        outer: set.instance,
        symbol: symbol,
    );
    const numSlots = scope_.template_(template_).numSlots;
    return elaboration.addInstance(made, numSlots, origin);
}


// Whether the choice is of a template for arguments, or only of the more
// special one of two templates: dmd then looks at no constraint and at no
// parameter of a function.
private enum WithConstraint : bool {
    no,
    yes,
}


// How well `arguments` match the template of `instance`, whose parameters get
// their meaning. The result is null when the program is not valid.
private Nullable!Matches matched(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in Arguments arguments,
    in Origin origin,
    in WithConstraint withConstraint,
) {
    import snakebite.frontends.rules.arguments: argumentMatch, defaultMatch;
    import snakebite.frontends.rules.compiletime: staticCondition;

    const scope_ = elaboration.scopeOf(instance);
    const index = elaboration.instance(instance).template_;
    const template_ = scope_.template_(index);
    const numArguments = arguments.numArguments;
    if (numArguments > template_.numParameters && !template_.isVariadic)
        return Matches.none.nullable;

    // The first slots are those of the parameters.
    foreach (slot; 0 .. template_.numParameters)
        elaboration.bind(scope_, MemberSlot(slot), Meaning.open);
    const parameters = Parameters(scope_, scope_.parametersOf(index));
    // `auto`: each parameter can make it worse.
    auto result = Match.exact;
    uint numDone;
    foreach (node; parameters.nodes.save) {
        const place = numDone++;
        const use = scope_.node(node).parameterUse;
        if (use.kind == ParameterUse.Kind.sequence) {
            // dmd then ignores the arguments for the sequence.
            const isKnown =
                elaboration.meaningIn(scope_, use.slot) != Meaning.open;
            const rest = elaboration.heldFrom(arguments.first)
                [min(place, numArguments) .. numArguments];
            if (!isKnown)
                elaboration
                    .bind(scope_, use.slot, elaboration.ofSequence(rest));
            const isWorse = !arguments.numCalled.isNull
                || !isDependent(parameters, use.slot);
            if (isWorse)
                result = min(result, Match.converts);
            continue;
        }
        // The arguments of the call can give the parameter its meaning.
        if (place >= numArguments && !arguments.numCalled.isNull)
            continue;
        const match = place < numArguments
            ? argumentMatch(
                elaboration,
                parameters,
                node,
                arguments.at(elaboration, place),
            )
            : defaultMatch(elaboration, parameters, node);
        if (match.isNull)
            return Nullable!Matches.init;
        if (match.get == Match.none)
            return Matches.none.nullable;
        result = min(result, match.get);
    }

    const truncated = elaboration.startLocals;
    // The arguments of a call are not for the choice of a plain function.
    // `auto`: a call can make it worse.
    auto all = Matches(result);
    if (withConstraint && template_.form == Template.Form.functionTemplate) {
        const match =
            matchedCall(elaboration, parameters, index, arguments, origin);
        if (match.isNull || match.get.isNone)
            return match;
        all = match.get;
        all.ofTemplate = min(all.ofTemplate, result);
    }
    if (!withConstraint || scope_.isAbsent(template_.constraint))
        return all.nullable;
    const truth =
        staticCondition(elaboration, scope_.detached, template_.constraint);
    if (truth.isNull)
        return Nullable!Matches.init;
    return (truth.get ? all : Matches.none).nullable;
}


// How well the arguments of a call match the function template `index`. They
// give a meaning to each parameter of the template that has none yet. The
// parameters of the function are then locals, for the constraint.
private Nullable!Matches matchedCall(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in TemplateIndex index,
    in Arguments arguments,
    in Origin origin,
) {
    import snakebite.frontends.rules.arguments: deducedMatch, defaultMatch;
    import snakebite.frontends.rules.calls: matchOf;
    import snakebite.frontends.rules.deduction: deducedArgument, isAlias;
    import snakebite.frontends.rules.elaboration: Local;
    import snakebite.frontends.syntax.representation:
        ParameterParts, TemplateParameterParts;
    import snakebite.frontends.syntax.restored: setUntilEnd;
    import snakebite.frontends.rules.compiletime: typeAt;

    const scope_ = parameters.scope_;
    const template_ = scope_.template_(index);
    // `auto`: each argument can make it worse.
    auto result = Matches.init;
    const symbol = elaboration.instance(scope_.instance).symbol;
    // The set of a name has its first template.
    const isOneOfMore = !template_.nextOverload.isNone
        || elaboration.symbolOf(symbol).template_ != index;
    // Whether a parameter of the function gets its default argument.
    bool hasDefault;
    // Whether dmd reads the types of the parameters to choose the function, and
    // not when it reads the instance.
    bool isDeduced = isOneOfMore || template_.isVariadic;
    const firstDeduced =
        MemberSlot(min(arguments.numArguments, template_.numParameters));
    // Whether a parameter of the template gets no argument in the source.
    const hasOpen = firstDeduced.value < template_.numParameters;
    if (!arguments.numCalled.isNull) {
        const numCalled = arguments.numCalled.get;
        uint numDone;
        foreach (node; scope_.calledWith(index)) {
            const number = numDone++;
            const parts = scope_.parts!ParameterParts(node);
            if (template_.isVariadic)
                checkOneParameter(elaboration, scope_, parts.type);
            // The argument goes to the type when the arguments of the template
            // give all of it.
            const isGiven = !parameters.areInFrom(firstDeduced, parts.type);
            // dmd reads such a type here. An error in it is an error of the
            // call, also when another function matches. When nothing is
            // deduced, dmd reads the types of one function with its instance.
            const isRead = isGiven && (isDeduced || hasOpen
                || !parameters.areIn(parts.type));
            if (isRead && typeAt(elaboration, scope_, parts.type).isNull)
                return matchedBefore(
                    elaboration,
                    parameters,
                    index,
                    arguments,
                    number,
                );
            if (!isGiven && !parameters.areSeenIn(firstDeduced, parts.type))
                scope_.notImplemented(
                    parts.type,
                    "a type with a parameter that has no meaning yet",
                );
            if (number >= numCalled) {
                if (scope_.isAbsent(parts.default_))
                    return Matches.none.nullable;
                hasDefault = true;
                continue;
            }
            const argument = arguments.calledAt(elaboration, number);
            const passedAs = scope_.node(node).passedAs;
            const isRef = passedAs.isRefFor(argument.hasAddress);
            isDeduced |= passedAs.isAuto;
            const isRefused = isRef && !argument.hasAddress;
            if (isGiven && isRefused)
                return typeAt(elaboration, scope_, parts.type).isNull
                    ? Nullable!Matches.init
                    : Matches.none.nullable;
            if (isGiven)
                continue;
            if (!isRef && isAlias(parameters, parts.type))
                return Matches.none.nullable;
            const hasKnown = parameters.areKnownIn(elaboration, parts.type);
            const match = deducedArgument(
                elaboration,
                parameters,
                parts.type,
                argument.runtimeType,
                isRef,
            );
            if (match == Match.none && hasKnown && !isRefused)
                scope_.notImplemented(
                    parts.type,
                    "a parameter of a template that gets two types",
                );
            // dmd reads the type before it looks at the argument.
            if (match == Match.none || isRefused)
                return Matches.none.nullable;
            result.ofPattern = min(result.ofPattern, match);
        }
        if (numCalled > template_.numCalledWith)
            return Matches.none.nullable;
    }
    uint place;
    foreach (node; parameters.nodes.save) {
        if (place++ < arguments.numArguments)
            continue;
        const use = scope_.node(node).parameterUse;
        if (elaboration.meaningIn(scope_, use.slot) != Meaning.open) {
            const pattern =
                scope_.parts!TemplateParameterParts(node).specialisation;
            if (!scope_.isAbsent(pattern))
                scope_.notImplemented(
                    pattern,
                    "a specialised parameter that a call gives a type",
                );
            // Not `auto`, which is `const` here: dmd prefers a parameter that
            // takes no type.
            Match match = Match.converts;
            const isCompared = use.kind == ParameterUse.Kind.alias_
                || (isOneOfMore && use.kind == ParameterUse.Kind.value);
            if (isCompared)
                match = deducedMatch(elaboration, parameters, node).get;
            if (match == Match.none)
                return Matches.none.nullable;
            result.ofTemplate = min(result.ofTemplate, match);
            isDeduced = true;
            continue;
        }
        const default_ = scope_.parts!TemplateParameterParts(node).default_;
        // A default argument of the function can give it a meaning.
        if (hasDefault && scope_.isAbsent(default_))
            continue;
        const match = defaultMatch(elaboration, parameters, node);
        if (match.isNull)
            return Nullable!Matches.init;
        if (match.get == Match.none)
            return Matches.none.nullable;
    }
    if (hasDefault) {
        const match =
            matchedDefaults(elaboration, parameters, index, arguments);
        if (match == Match.none)
            return Matches.none.nullable;
        result.ofPattern = min(result.ofPattern, match);
    }

    if (!isDeduced)
        elaboration.setOrigin(scope_.instance, origin);
    const outerNesting = elaboration.nesting.setUntilEnd(
        isDeduced ? elaboration.nesting : elaboration.nesting.inBlock,
    );
    uint numDone;
    foreach (node; scope_.calledWith(index)) {
        const parts = scope_.parts!ParameterParts(node);
        const type = typeAt(elaboration, scope_, parts.type);
        if (type.isNull) {
            // dmd reads the types when it knows what each parameter of the
            // template means (`doHeaderInstantiation`). An error in one is an
            // error of the call, also when another function matches. With no
            // call, dmd reads them only for the function that it chooses.
            if (isOneOfMore && arguments.numCalled.isNull)
                scope_.notImplemented(
                    node,
                    "the choice of a function with a type that is not valid",
                );
            return matchedBefore(
                elaboration,
                parameters,
                index,
                arguments,
                arguments.numCalled.get(0),
            );
        }
        const number = numDone++;
        const passedAs = scope_.node(node).passedAs;
        const isGiven = number < arguments.numCalled.get(0);
        const isRef = passedAs.isRefFor(
            isGiven && arguments.calledAt(elaboration, number).hasAddress,
        );
        // With one function, a conversion with no answer is an error of the
        // call and not of the choice.
        if (isGiven && isOneOfMore) {
            const match = matchOf(
                elaboration,
                arguments.calledAt(elaboration, number).runtimeType,
                type.get,
                isRef,
            );
            if (match.isNull)
                scope_.notImplemented(
                    node,
                    "the choice of a function that depends on a conversion",
                );
            result.ofCall = min(result.ofCall, match.get);
            if (!parameters.areInFrom(firstDeduced, parts.type)) {
                if (match.get == Match.none)
                    return Matches.none.nullable;
                result.ofPattern = min(result.ofPattern, match.get);
            }
        }
        const local = elaboration.addLocal(Local(type.get, /*place*/ 0, isRef));
        elaboration.bind(scope_, scope_.node(node).memberSlot, Meaning(local));
    }
    return result.nullable;
}


// How the arguments of a call match the function template `index`, where the
// type of a parameter is not valid. dmd looks at the arguments one after the
// other. It does not reach the error when one of the first `numRead` arguments
// does not convert to a type that the arguments of the template give.
private Nullable!Matches matchedBefore(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in TemplateIndex index,
    in Arguments arguments,
    in uint numRead,
) {
    import snakebite.frontends.rules.calls: matchOf;
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.syntax.representation: ParameterParts;

    const scope_ = parameters.scope_;
    const firstDeduced = MemberSlot(
        min(arguments.numArguments, scope_.template_(index).numParameters),
    );
    const numGiven = min(numRead, arguments.numCalled.get(0));
    uint numDone;
    foreach (node; scope_.calledWith(index)) {
        const number = numDone++;
        if (number >= numGiven)
            break;
        const parts = scope_.parts!ParameterParts(node);
        if (parameters.areInFrom(firstDeduced, parts.type))
            continue;
        const type = typeAt(elaboration, scope_, parts.type);
        if (type.isNull)
            break;
        const argument = arguments.calledAt(elaboration, number);
        const match = matchOf(
            elaboration,
            argument.runtimeType,
            type.get,
            scope_.node(node).passedAs.isRefFor(argument.hasAddress),
        );
        if (match.isNull)
            scope_.notImplemented(
                node,
                "the choice of a function that depends on a conversion",
            );
        if (match.get == Match.none)
            return Matches.none.nullable;
    }
    return Nullable!Matches.init;
}


// How well the default arguments of the function template `index` match the
// parameters that the call gives no argument. They give a meaning to each
// parameter of the template that has none yet.
private Match matchedDefaults(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in TemplateIndex index,
    in Arguments arguments,
) {
    import snakebite.frontends.rules.checking: checkingOf;
    import snakebite.frontends.rules.deduction: deducedArgument, isAlias;
    import snakebite.frontends.rules.expressions: anyOperand;
    import snakebite.frontends.syntax.representation: ParameterParts;

    const scope_ = parameters.scope_;
    // `auto`: each argument can make it worse.
    auto result = Match.exact;
    uint numDone;
    foreach (node; scope_.calledWith(index)) {
        if (numDone++ < arguments.numCalled.get(0))
            continue;
        const parts = scope_.parts!ParameterParts(node);
        if (!parameters.areOpenIn(elaboration, parts.type))
            continue;
        if (parameters.areKnownIn(elaboration, parts.type))
            scope_.notImplemented(
                parts.type,
                "a type that a default argument gives a part of",
            );
        if (isAlias(parameters, parts.type))
            return Match.none;
        // `auto`: the rules change it.
        auto reading = checkingOf(elaboration, scope_);
        const value = anyOperand(reading, parts.default_);
        if (reading.isInvalid)
            scope_.notImplemented(
                parts.default_,
                "a default argument that is not valid",
            );
        const match = deducedArgument(
            elaboration,
            parameters,
            parts.type,
            value.type,
            /*isRef*/ false,
        );
        result = min(result, match);
        if (match == Match.none)
            return match;
    }
    foreach (node; parameters.nodes.save)
        if (elaboration.meaningIn(
            scope_,
            scope_.node(node).parameterUse.slot,
        ) == Meaning.open)
            return Match.none;
    return result;
}


// Stops when the type at `node` of a parameter of a function is a sequence: D
// then has a parameter for each item.
private void checkOneParameter(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.deduction: withoutQualifiers;

    const type = withoutQualifiers(scope_, node).node;
    const item = scope_.node(type);
    const isSequence = item.kind == Node.Kind.slot && item.slotUse.depth == 0
        && elaboration.meaningIn(scope_, item.slotUse.slot).isSequence;
    if (isSequence)
        scope_.notImplemented(type, "a sequence as the type of a parameter");
}


// The `auto ref` parameters of a function that a call gives an argument.
package struct AutoRefs {
    // Whether there is one.
    package bool hasAny;
    // A bit for each one whose argument has an address.
    package ulong refs;
}


// The `auto ref` parameters of the function `chosen`, called with `arguments`.
package AutoRefs autoRefsOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex chosen,
    in Arguments arguments,
) {
    const scope_ = elaboration.scopeOf(chosen);
    const index = elaboration.instance(chosen).template_;
    AutoRefs result;
    uint numDone;
    foreach (node; scope_.calledWith(index)) {
        const number = numDone++;
        if (number == arguments.numCalled.get(0))
            break;
        if (!scope_.node(node).passedAs.isAuto)
            continue;
        result.hasAny = true;
        if (!arguments.calledAt(elaboration, number).hasAddress)
            continue;
        if (number >= Arguments.maxNumAny)
            scope_.notImplemented(node, "so many `auto ref` parameters");
        result.refs |= 1UL << number;
    }
    return result;
}


// How well the arguments that `template_` can have match `other`: D prefers
// the template whose arguments the other one takes better.
private Match asSpecial(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in Scope scope_,
    in TemplateIndex template_,
    in TemplateIndex other,
) {
    const set = elaboration.symbolOf(symbol);
    scope held = elaboration.startHolding;
    const first = held.first;
    // Nothing asks for the two instances.
    const none = Origin.init;
    const own = newInstance(elaboration, symbol, set, scope_, template_, none);
    const arguments =
        holdAny(elaboration, elaboration.scopeOf(own), template_);

    checkDefaults(scope_, other, arguments.numArguments);
    const taker = newInstance(elaboration, symbol, set, scope_, other, none);
    const match =
        matched(elaboration, taker, arguments, none, WithConstraint.no);
    if (match.isNull)
        scope_.notImplementedAt(
            scope_.positionOf(scope_.template_(other).parameters),
            "the order of two templates one of which is not valid",
        );
    const isLessSpecial = !scope_.template_(other).isVariadic
        && scope_.template_(template_).isVariadic
        && !hasDependentSequence(scope_, template_);
    return isLessSpecial ? Match.none : match.get.ofTemplate;
}


private bool hasDependentSequence(in Scope scope_, in TemplateIndex template_)
    @safe @nogc nothrow pure
{
    const parameters = Parameters(scope_, scope_.parametersOf(template_));
    foreach (node; parameters.nodes.save) {
        const use = scope_.node(node).parameterUse;
        if (use.kind == ParameterUse.Kind.sequence)
            return isDependent(parameters, use.slot);
    }
    return false;
}


// Stops at a default argument of `template_` that comes after `numArguments`
// arguments and is made from one of them.
private void checkDefaults(
    in Scope scope_,
    in TemplateIndex template_,
    in uint numArguments,
) @safe {
    const parameters = Parameters(scope_, scope_.parametersOf(template_));
    uint numDone;
    foreach (node; parameters.nodes.save) {
        if (numDone++ < numArguments)
            continue;
        const default_ = scope_.parts!TemplateParameterParts(node).default_;
        if (!scope_.isAbsent(default_) && parameters.areIn(default_))
            scope_.notImplemented(
                default_,
                "the order of two templates with such a default argument",
            );
    }
}


// Holds the arguments that stand for all those that the template `template_`,
// whose instance `scope_` is in, can have: the specialisation of a parameter,
// or one that stands for any.
private Arguments holdAny(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TemplateIndex template_,
) {
    const parameters = Parameters(scope_, scope_.parametersOf(template_));
    if (scope_.template_(template_).numParameters > Arguments.maxNumAny)
        scope_.notImplementedAt(
            scope_.positionOf(scope_.template_(template_).parameters),
            "the order of two templates with so many parameters",
        );
    // The number 0 is for a parameter that no specialisation has in it.
    const plain = Meaning(elaboration.placeholder(/*number*/ 0));
    foreach (node; parameters.nodes.save) {
        const slot = scope_.node(node).parameterUse.slot;
        const own = Meaning(elaboration.placeholder(slot.value + 1));
        elaboration.bind(scope_, slot, own);
    }

    // `auto`: it gets a bit for each parameter.
    auto result = Arguments(elaboration.numHeld);
    uint numDone;
    foreach (node; parameters.nodes.save) {
        const use = scope_.node(node).parameterUse;
        if (use.kind == ParameterUse.Kind.sequence
                || isDependent(parameters, use.slot))
            break;
        const parts = scope_.parts!TemplateParameterParts(node);
        if (scope_.isAbsent(parts.specialisation)) {
            result._any |= 1UL << numDone;
            elaboration.hold(
                anyFor(elaboration, parameters, node, use.kind, plain),
            );
        } else if (isReadable(parameters, parts.specialisation))
            elaboration.hold(
                specialisedFor(elaboration, scope_, parts.specialisation),
            );
        else {
            result._specialised |= 1UL << numDone;
            elaboration.hold(plain);
        }
        ++numDone;
    }
    result.numArguments = numDone;
    return result;
}


// What stands for each argument of the parameter at `node`. `plain` does for a
// type.
private Meaning anyFor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in ParameterUse.Kind kind,
    in Meaning plain,
) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.properties: initialValue;

    const scope_ = parameters.scope_;
    if (kind == ParameterUse.Kind.type)
        return plain;
    if (kind == ParameterUse.Kind.alias_)
        // No template has this symbol.
        return elaboration.ofSymbol(Symbol.init);
    const typeNode = scope_.parts!TemplateParameterParts(node).type;
    if (parameters.areIn(typeNode))
        scope_.notImplemented(
            typeNode,
            "the order of two templates with such a value parameter",
        );
    const type = typeAt(elaboration, scope_, typeNode);
    if (type.isNull)
        scope_.notImplemented(typeNode, "a value parameter with no type");
    return initialValue(elaboration, type.get);
}


// Whether the rules can read the specialisation at `node` of a parameter as a
// type when the parameters in it stand for any type.
private bool isReadable(in Parameters parameters, in NodeIndex node)
    @safe @nogc nothrow pure
{
    if (!parameters.areIn(node))
        return true;
    foreach (item; parameters.scope_.tree(node))
        final switch (item.kind) with (Node.Kind) {
            case basicType, qualified, pointer, slice, index, slot, name,
                    moduleScope, integer, absent:
                break;
            case parameter, boolean, break_, continue_, plainName, null_,
                    otherLiteral, string_, dollar, obsoleteType,
                    typeKeyword, templateRecord, importedName,
                    functionLiteral, foreachForm, missing, variable,
                    uninitialized, compound, expression, if_, while_, do_,
                    for_, return_, comma, assign, conditional, andAnd, orOr,
                    binary, unary, not, prefixStep, postfixStep, cast_,
                    call, addressOf, dereference, dot, instance,
                    arrayLiteral, typeof_, vector, is_, traits, alias_,
                    enumConstant, enumType, enumMember, aggregate, field,
                    template_, templateParameter, aliasAssign, staticIf,
                    staticForeach, staticAssert, assert_:
                return false;
        }
    return true;
}


// What the specialisation at `node` of a parameter means, where the parameters
// in it stand for any type.
private Meaning specialisedFor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: oneMeaningOf;

    const meaning = oneMeaningOf(elaboration, scope_, node);
    if (!meaning.isValid)
        scope_.notImplemented(node, "a specialisation that is not valid");
    return meaning;
}
