module snakebite.frontends.rules.overloads;


private:


import core.stdc.limits: CHAR_BIT;
import snakebite.frontends.rules.arguments: Argument, isDependent;
import snakebite.frontends.rules.deduction: Parameters;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.instances: Instance;
import snakebite.frontends.rules.meanings:
    InstanceIndex, Meaning, Symbol, TypedValue;
import snakebite.frontends.rules.typeconversions: Match;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: EnumTarget;
import snakebite.frontends.syntax.numbers:
    MemberSlot, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    Node, ParameterUse, Template, TemplateParameterParts;
import std.algorithm.comparison: min;
import std.typecons: nullable, Nullable;


// Whether the first argument of a call is the value that a member of a struct
// is called on.
package enum HasReceiver : bool {
    no,
    yes,
}


// An argument of a call, for the choice of the function.
package struct Called {
    package Type type;
    package bool hasAddress;
    // Null when the value is not known, or when it has no effect.
    package Nullable!TypedValue constant;
    package EnumTarget enum_;
}


// Arguments that the elaboration holds.
package struct Arguments {
    // The first one of those that are held.
    package uint first;
    package uint numArguments;
    // How many arguments the call has that follows them, or null when none
    // does. The elaboration holds one more item before those arguments.
    package Nullable!uint numCalled;
    // Whether the value that a member of a struct is called on is before the
    // arguments of the call. `numCalled` does not count it.
    package HasReceiver hasReceiver;
    // A bit for each argument: see `Argument.isAny`.
    private ulong _any;

    // The argument `index` of the call.
    private Called calledAt(Lookup)(
        ref const Elaboration!Lookup elaboration,
        in uint index,
    ) const {
        const held = elaboration
            .heldFrom(first)[numArguments + 1 + hasReceiver + index];
        if (!held.isValue)
            return Called(
                elaboration.runtimeTypeOf(held),
                held.isRuntime && held.hasAddress,
                Nullable!TypedValue.init,
                elaboration.enumTargetOf(held),
            );
        const constant = elaboration.valueOf(held);
        return Called(
            constant.type,
            /*hasAddress*/ false,
            Nullable!TypedValue(constant),
        );
    }

    private Meaning receiver(Lookup)(
        ref const Elaboration!Lookup elaboration,
    ) const
    in (hasReceiver)
    {
        return elaboration.heldFrom(first)[numArguments + 1];
    }

    private enum maxNumAny = CHAR_BIT * _any.sizeof;

    private Argument at(Lookup)(
        ref const Elaboration!Lookup elaboration,
        in uint index,
    ) const {
        const isAny = index < maxNumAny && (_any >> index & 1) != 0;
        return Argument(elaboration.heldFrom(first)[index], isAny);
    }
}


// An instance of the template of `symbol` that is the best match for
// `arguments`, or none. Its parameters have their meaning.
package InstanceIndex choose(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in Arguments arguments,
) {
    import snakebite.frontends.rules.elaboration: orderOfAnalysis;
    import snakebite.frontends.rules.plainfunctions:
        canBeCovariant, checkNoTemplate, functionAsSpecial, isInProgress,
        isMixed, isPlain, isRepeated;

    const set = elaboration.symbolOf(symbol);
    const module_ = elaboration.scopeOf(set.module_);
    InstanceIndex best;
    // `auto`: a better match replaces it.
    auto bestMatch = Match.none;
    // Whether another template is as good as the best one.
    bool isAmbiguous;
    // A template that can match, or none.
    TemplateIndex possible;
    // A template that matches as `Match.refused`, or none.
    TemplateIndex refused;
    // Whether the first function that is no template is a `@property`.
    Nullable!bool isProperty;
    const isCall = !arguments.numCalled.isNull;
    const isOnly = set.isAlone
        || module_.template_(set.template_).nextOverload.isNone;
    const hasOthers = isOnly ? HasOthers.no : HasOthers.yes;
    foreach (template_; elaboration.overloadsOf(set)) {
        const record = &module_.template_(template_);
        if (record.form == Template.Form.function_) {
            // A function that is no template takes no arguments of a template.
            if (!isCall && !set.isAlone) {
                checkNoTemplate(elaboration, module_, symbol);
                return InstanceIndex.init;
            }
            // D permits no overloads of which only some are a `@property`.
            if (isProperty.isNull)
                isProperty = record.attributes.isProperty;
            if (isProperty.get != record.attributes.isProperty)
                return InstanceIndex.init;
            // dmd refuses some of these (`functionResolve` in
            // `templatesem.d`).
            const canBeInProgress =
                hasOthers && elaboration.numInProgress != 0;
            if (canBeInProgress && isInProgress(elaboration, set, template_))
                module_.notImplementedAt(
                    module_.positionOf(record.calledWith),
                    orderOfAnalysis,
                );
        }
        const instance =
            newInstance(elaboration, symbol, set, module_, template_);
        const match =
            matched(
                elaboration,
                instance,
                arguments,
                WithConstraint.yes,
                hasOthers,
            );
        // An error in the constraint of one template is an error of the
        // program, also when another template matches.
        if (match.isNull)
            return InstanceIndex.init;
        if (match.get == Match.none)
            continue;
        // dmd makes the instance of such a template. When that is no function,
        // the call has no function, also when another one matches
        // (`applyTemplate` in `functionResolve` in `templatesem.d`).
        const isOther = isCall && !module_.template_(template_).isFunction;
        if (isOther && isMixed(elaboration, set))
            module_.notImplementedAt(
                module_.positionOf(module_.template_(template_).parameters),
                "a call of a function that shares its name with this template",
            );
        if (match.get == Match.refused) {
            refused = template_;
            continue;
        }
        if (match.get == Match.possible) {
            if (possible.isNone || isPlain(module_, template_))
                possible = template_;
            continue;
        }
        const isFunction = module_.template_(template_).isFunction;
        const old = best.isNone
            ? TemplateIndex.init
            : elaboration.instance(best).template_;
        if (!best.isNone && isFunction) {
            const isKnown =
                isPlain(module_, template_) && isPlain(module_, old);
            if (!isKnown)
                module_.notImplementedAt(
                    module_.positionOf(
                        module_.template_(template_).calledWith),
                    "the choice between two functions that both match",
                );
        }
        if (match.get == bestMatch) {
            Match special(in InstanceIndex own, in InstanceIndex other) {
                return isFunction
                    ? functionAsSpecial(elaboration, own, other)
                    : asSpecial(
                        elaboration,
                        symbol,
                        module_,
                        elaboration.instance(own).template_,
                        elaboration.instance(other).template_,
                    );
            }
            const newMatch = special(instance, best);
            const oldMatch = special(best, instance);
            if (newMatch == oldMatch && isFunction
                    && isRepeated(elaboration, module_, set, template_, old)) {
                // D takes the declaration that has the body, or else the
                // first one.
                if (!module_.template_(template_).block.isNone) {
                    isAmbiguous = false;
                    best = instance;
                }
                continue;
            }
            if (newMatch == oldMatch) {
                if (isFunction && canBeCovariant(
                        elaboration, module_, set, template_, old))
                    module_.notImplementedAt(
                        module_.positionOf(
                            module_.template_(template_).calledWith),
                        "the choice between two functions that both match",
                    );
                isAmbiguous = true;
                continue;
            }
            if (oldMatch > newMatch) {
                // dmd keeps the ambiguity of two functions before this one.
                isAmbiguous = isFunction && isAmbiguous;
                continue;
            }
        }
        if (match.get < bestMatch) {
            isAmbiguous = isFunction && isAmbiguous;
            continue;
        }
        isAmbiguous = false;
        best = instance;
        bestMatch = match.get;
    }
    // It is a worse match than an exact one. But when one of the two is a
    // function template, dmd first compares how well the parameters of the
    // templates match, and a function that is no template is exact there
    // (`functionResolve` in `templatesem.d`).
    const isExact = bestMatch == Match.exact;
    const canBeBest = !possible.isNone && (!isExact
        || (module_.template_(possible).isFunction
            && !isPlain(module_, elaboration.instance(best).template_)));
    if (canBeBest)
        module_.notImplementedAt(
            module_.positionOf(module_.template_(possible).calledWith),
            "the choice of a function that depends on a conversion",
        );
    if (!refused.isNone && !best.isNone)
        module_.notImplementedAt(
            module_.positionOf(module_.template_(refused).calledWith),
            "a choice of a function that dmd can refuse after it",
        );
    return isAmbiguous ? InstanceIndex.init : best;
}


// Whether the source gives a choice between more than one template.
private enum HasOthers : bool {
    no,
    yes,
}


private InstanceIndex newInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in Symbol set,
    in Scope scope_,
    in TemplateIndex template_,
) {
    const made = Instance(
        module_: set.module_,
        template_: template_,
        outer: set.instance,
        symbol: symbol,
    );
    const numSlots = scope_.template_(template_).numSlots;
    return elaboration.addInstance(made, numSlots);
}


private enum WithConstraint : bool {
    no,
    yes,
}


// How well `arguments` match the template of `instance`, whose parameters get
// their meaning. The result is null when the program is not valid.
private Nullable!Match matched(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in Arguments arguments,
    in WithConstraint withConstraint,
    in HasOthers hasOthers,
) {
    import snakebite.frontends.rules.arguments: argumentMatch, defaultMatch;
    import snakebite.frontends.rules.compiletime: staticCondition;

    const scope_ = elaboration.scopeOf(instance);
    const index = elaboration.instance(instance).template_;
    const template_ = scope_.template_(index);
    const numArguments = arguments.numArguments;
    if (numArguments > template_.numParameters && !template_.isVariadic)
        return Match.none.nullable;

    const isInferred = infersArguments(elaboration, instance, arguments);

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
            const rest = elaboration.heldFrom(arguments.first)
                [min(place, numArguments) .. numArguments];
            elaboration.bind(scope_, use.slot, elaboration.ofSequence(rest));
            if (!isDependent(parameters, use.slot))
                result = min(result, Match.converts);
            continue;
        }
        // The arguments of the call can give a parameter of a function its
        // meaning.
        if (place >= numArguments && isInferred)
            continue;
        const match = place < numArguments
            ? argumentMatch(
                elaboration,
                parameters,
                node,
                arguments.at(elaboration, place),
            )
            : defaultMatch(elaboration, parameters, node);
        if (match.isNull || match.get == Match.none)
            return match;
        result = min(result, match.get);
    }

    const truncated = elaboration.startLocals;
    // A function that is no template and that nothing calls has no choice.
    const isChosen = template_.form == Template.Form.functionTemplate
        || (template_.isFunction && !arguments.numCalled.isNull);
    if (isChosen) {
        const match = matchedCall(
            elaboration,
            parameters,
            index,
            arguments,
            isInferred ? numArguments : template_.numParameters,
            hasOthers,
        );
        if (match.isNull || match.get == Match.none)
            return match;
        result = min(result, match.get);
    }
    if (!withConstraint || scope_.isAbsent(template_.constraint))
        return result.nullable;
    const truth = staticCondition(elaboration, scope_, template_.constraint);
    if (truth.isNull)
        return Nullable!Match.init;
    return (truth.get ? result : Match.none).nullable;
}


// Whether the arguments of the call can give a parameter of the function
// template of `instance` its meaning. When the source gives arguments to the
// one template with the name, and each other parameter has a default argument,
// dmd makes the instance before it looks at the call (`needsTypeInference` in
// `expressionsem.d`).
private bool infersArguments(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in Arguments arguments,
) {
    const scope_ = elaboration.scopeOf(instance);
    const index = elaboration.instance(instance).template_;
    if (arguments.numCalled.isNull || !scope_.template_(index).isFunction)
        return false;
    return arguments.numArguments == 0 || !hasAllArguments(
        elaboration,
        elaboration.symbolOf(elaboration.instance(instance).symbol),
        arguments.numArguments,
    );
}


// Whether `set` has one function template, for which `numArguments` arguments
// and the default ones are enough.
package bool hasAllArguments(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Symbol set,
    in uint numArguments,
) {
    import snakebite.frontends.rules.plainfunctions: isPlain;
    import std.algorithm.iteration: filter;
    import std.algorithm.searching: any, count;
    import std.range: drop;

    const scope_ = elaboration.scopeOf(set.module_);
    // `auto`: a range is no `const`.
    auto templates = elaboration
        .overloadsOf(set)
        .filter!(each => !isPlain(scope_, each));
    if (templates.save.count != 1)
        return false;
    const index = templates.front;
    const lacksArgument = scope_
        .parametersOf(index)
        .drop(numArguments)
        .any!(node => scope_.isAbsent(
            scope_.parts!TemplateParameterParts(node).default_,
        ));
    return !lacksArgument && !scope_
        .calledWith(index)
        .any!(node => scope_.node(node).passedAs.isAuto);
}


// How well the arguments of a call match the function template `index`. They
// give a meaning to each parameter of the template after the first `numGiven`
// that has none yet. The parameters of the function are then locals, for the
// constraint.
private Nullable!Match matchedCall(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in TemplateIndex index,
    in Arguments arguments,
    in uint numGiven,
    in HasOthers hasOthers,
) {
    import snakebite.frontends.rules.arguments: defaultMatch;
    import snakebite.frontends.rules.calls: matchOf, matchOfCalled;
    import snakebite.frontends.rules.deduction: deducedArgument;
    import snakebite.frontends.rules.elaboration: Local;
    import snakebite.frontends.rules.constructors: isConstructor;
    import snakebite.frontends.rules.functions: declareThis, typeOfThis;
    import snakebite.frontends.syntax.representation:
        ParameterParts, Template, TemplateParameterParts;
    import snakebite.frontends.rules.compiletime: typeAt;

    const scope_ = parameters.scope_;
    const template_ = scope_.template_(index);
    // `auto`: each argument can make it worse.
    auto result = Match.exact;
    // Whether a parameter of the function gets its default argument.
    bool hasDefault;
    if (!template_.thisSlot.isNone) {
        const type = typeOfThis(elaboration, scope_.instance);
        declareThis(elaboration, scope_, template_.thisSlot);
        if (arguments.hasReceiver) {
            const receiver = arguments.receiver(elaboration).runtimeType;
            // A constructor gives the value its type, and another function
            // takes a value.
            const isGiven = isConstructor(scope_, index);
            const from = isGiven ? type : receiver;
            const to = isGiven ? receiver : type;
            result = matchOf(elaboration, from, to, /*isRef*/ true)
                .get(Match.possible);
            if (isGiven && result > Match.possible)
                result = Match.exact;
        }
        if (result == Match.possible)
            scope_.notImplementedAt(
                scope_.positionOf(template_.calledWith),
                "a member function whose qualifier needs a conversion",
            );
        if (result == Match.none)
            return result.nullable;
    }
    if (!arguments.numCalled.isNull) {
        const numCalled = arguments.numCalled.get;
        const isVariadic =
            template_.extraArguments != Template.ExtraArguments.none;
        if (isVariadic && hasOthers)
            scope_.notImplementedAt(
                scope_.positionOf(template_.calledWith),
                "the choice of a variadic function",
            );
        uint numDone;
        foreach (node; scope_.calledWith(index)) {
            const number = numDone++;
            const parts = scope_.parts!ParameterParts(node);
            // dmd reads a type that depends on no argument here. An error in
            // it is an error of the call, also when another function matches.
            if (!parameters.areIn(parts.type)
                    && typeAt(elaboration, scope_, parts.type).isNull)
                return Nullable!Match.init;
            if (number >= numCalled) {
                if (scope_.isAbsent(parts.default_)) {
                    // `T[] a...` can get no argument.
                    const takesRest = template_.extraArguments
                            == Template.ExtraArguments.typed
                        && numDone == template_.numCalledWith;
                    if (takesRest)
                        scope_.notImplemented(
                            node,
                            "a call of a variadic function with nothing for "
                                ~ "the last parameter",
                        );
                    stopAtSequence(elaboration, scope_, index);
                    return Match.none.nullable;
                }
                hasDefault = true;
                continue;
            }
            const argument = arguments.calledAt(elaboration, number);
            const passedAs = scope_.node(node).passedAs;
            const isRef = passedAs.isRefFor(argument.hasAddress);
            if (isRef && !argument.hasAddress)
                return Match.none.nullable;
            // The argument goes to the type when the arguments of the template
            // give all of it.
            const firstDeduced = MemberSlot(
                min(numGiven, template_.numParameters),
            );
            if (!parameters.areInFrom(firstDeduced, parts.type))
                continue;
            const hasKnown = parameters.areKnownIn(elaboration, parts.type);
            const match = deducedArgument(
                elaboration,
                parameters,
                parts.type,
                argument.type,
                isRef,
            );
            if (match == Match.none && hasKnown)
                scope_.notImplemented(
                    parts.type,
                    "a parameter of a template that gets two types",
                );
            if (match == Match.none)
                return Nullable!Match(match);
            result = min(result, match);
        }
        if (numCalled > template_.numCalledWith
                && template_.extraArguments == Template.ExtraArguments.none) {
            stopAtSequence(elaboration, scope_, index);
            return Match.none.nullable;
        }
    }
    uint place;
    foreach (node; parameters.nodes.save) {
        if (place++ < numGiven)
            continue;
        const slot = scope_.node(node).parameterUse.slot;
        if (elaboration.meaningIn(scope_, slot) != Meaning.open) {
            const special =
                scope_.parts!TemplateParameterParts(node).specialisation;
            if (!scope_.isAbsent(special))
                scope_.notImplemented(
                    special,
                    "a specialised parameter that a call gives a type",
                );
            continue;
        }
        const default_ = scope_.parts!TemplateParameterParts(node).default_;
        // A default argument of the function can give it a meaning.
        if (hasDefault && scope_.isAbsent(default_))
            continue;
        const match = defaultMatch(elaboration, parameters, node);
        if (match.isNull || match.get == Match.none)
            return match;
    }
    if (hasDefault) {
        const match =
            matchedDefaults(elaboration, parameters, index, arguments);
        if (match == Match.none)
            return Nullable!Match(match);
        result = min(result, match);
    }

    uint numDone;
    foreach (node; scope_.calledWith(index)) {
        const parts = scope_.parts!ParameterParts(node);
        const type = typeAt(elaboration, scope_, parts.type);
        if (type.isNull)
            return Match.none.nullable;
        const number = numDone++;
        const passedAs = scope_.node(node).passedAs;
        const isGiven = number < arguments.numCalled.get(0);
        const isRef = passedAs.isRefFor(
            isGiven && arguments.calledAt(elaboration, number).hasAddress,
        );
        // With one function, a conversion with no answer is an error of the
        // call and not of the choice.
        if (isGiven && hasOthers) {
            const match = matchOfCalled(
                elaboration,
                arguments.calledAt(elaboration, number),
                type.get,
                isRef,
            );
            const isRefused = isRef && !match.isNull
                && match.get == Match.none
                && template_.form == Template.Form.functionTemplate
                && matchOfCalled(
                    elaboration,
                    arguments.calledAt(elaboration, number),
                    type.get,
                    /*isRef*/ false,
                ).get(Match.possible) != Match.none;
            if (match.isNull && isRef)
                scope_.notImplemented(
                    node,
                    "the choice of a function that depends on a conversion",
                );
            const known =
                isRefused ? Match.refused : match.get(Match.possible);
            if (known == Match.none)
                return match;
            result = min(result, known);
        }
        const local = Local(type.get, /*place*/ 0, isRef);
        elaboration.addLocal(scope_, scope_.node(node).memberSlot, local);
    }
    return result.nullable;
}


// Stops when a parameter of the function template `index` has the sequence that
// a parameter `T...` of the template stands for: it takes as many arguments as
// the sequence has items, and not one.
private void stopAtSequence(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TemplateIndex index,
) {
    import snakebite.frontends.syntax.representation: ParameterParts;

    if (!scope_.template_(index).isVariadic)
        return;
    foreach (parameter; scope_.calledWith(index)) {
        // Not `auto`, which is `const` here: it goes past the qualifiers.
        NodeIndex type = scope_.parts!ParameterParts(parameter).type;
        while (scope_.node(type).kind == Node.Kind.qualified)
            type = scope_.firstChild(type);
        const item = scope_.node(type);
        const isSequence = item.kind == Node.Kind.slot
            && item.slotUse.depth == 0
            && elaboration.meaningIn(scope_, item.slotUse.slot).isSequence;
        if (isSequence)
            scope_.notImplemented(type, "a sequence in the place of one thing");
    }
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
    import snakebite.frontends.rules.deduction: deducedArgument;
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


// A bit for each `auto ref` parameter of the function `chosen` whose argument
// has an address.
package ulong refsOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex chosen,
    in Arguments arguments,
) {
    const scope_ = elaboration.scopeOf(chosen);
    const index = elaboration.instance(chosen).template_;
    ulong refs;
    uint numDone;
    foreach (node; scope_.calledWith(index)) {
        const number = numDone++;
        if (number == arguments.numCalled.get(0))
            break;
        if (!scope_.node(node).passedAs.isAuto
                || !arguments.calledAt(elaboration, number).hasAddress)
            continue;
        if (number >= Arguments.maxNumAny)
            scope_.notImplemented(node, "so many `auto ref` parameters");
        refs |= 1UL << number;
    }
    return refs;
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
    const own = newInstance(elaboration, symbol, set, scope_, template_);
    const any = holdAny(elaboration, elaboration.scopeOf(own), template_);
    const Arguments arguments = {
        first: first,
        numArguments: elaboration.numHeld - first,
        _any: any,
    };

    checkDefaults(scope_, other, arguments.numArguments);
    const taker = newInstance(elaboration, symbol, set, scope_, other);
    const match = matched(
        elaboration,
        taker,
        arguments,
        WithConstraint.no,
        HasOthers.yes,
    );
    if (match.isNull)
        scope_.notImplementedAt(
            scope_.positionOf(scope_.template_(other).parameters),
            "the order of two templates one of which is not valid",
        );
    const isLessSpecial = !scope_.template_(other).isVariadic
        && scope_.template_(template_).isVariadic
        && !hasDependentSequence(scope_, template_);
    return isLessSpecial ? Match.none : match.get;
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
// or one that stands for any. Returns the bits for `Arguments.any`.
private ulong holdAny(Lookup)(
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

    ulong any;
    uint numDone;
    foreach (node; parameters.nodes.save) {
        const use = scope_.node(node).parameterUse;
        if (use.kind == ParameterUse.Kind.sequence
                || isDependent(parameters, use.slot))
            break;
        const parts = scope_.parts!TemplateParameterParts(node);
        if (scope_.isAbsent(parts.specialisation)) {
            any |= 1UL << numDone;
            elaboration.hold(
                anyFor(elaboration, parameters, node, use.kind, plain),
            );
        } else
            elaboration.hold(
                special(elaboration, parameters, parts.specialisation),
            );
        ++numDone;
    }
    return any;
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


// What the specialisation at `node` of a parameter means, where the parameters
// in it stand for any type.
private Meaning special(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: oneMeaningOf;

    const scope_ = parameters.scope_;
    if (parameters.areIn(node))
        foreach (item; scope_.tree(node))
            final switch (item.kind) with (Node.Kind) {
                case basicType, qualified, pointer, functionType, parameterType,
                        slice, index, slot, name, moduleScope, integer, absent:
                    break;
                case parameter, boolean, break_, continue_, breakTo, continueTo,
                        goto_, gotoDefault, plainName, null_, floating_,
                        string_, dollar, obsoleteType, typeKeyword,
                        templateRecord, importedName, functionLiteral,
                        foreachForm, variableRecord, missing, variable,
                        uninitialized, compound, expression, if_, while_, do_,
                        with_, for_, switch_, finalSwitch, case_, caseRange,
                        default_, gotoCase, label, foreach_, foreachReverse,
                        return_, comma, assign, conditional, andAnd, orOr,
                        binary, unary, not, prefixStep, postfixStep, cast_,
                        call, addressOf, dereference, dot, instance,
                        arrayLiteral, typeof_, vector, is_, traits, alias_,
                        namedArgument, enumConstant, enumType, enumMember,
                        successor, aggregate, field, template_,
                        templateParameter, aliasAssign, staticVariable,
                        staticIf, staticForeach, staticAssert, assert_:
                    scope_.notImplemented(
                        node,
                        "the order of two templates with such a"
                            ~ " specialisation",
                    );
            }
    const meaning = oneMeaningOf(elaboration, scope_, node);
    if (!meaning.isValid)
        scope_.notImplemented(node, "a specialisation that is not valid");
    return meaning;
}
