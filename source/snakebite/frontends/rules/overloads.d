module snakebite.frontends.rules.overloads;


private:


import core.stdc.limits: CHAR_BIT;
import snakebite.frontends.rules.arguments: Argument, isDependent;
import snakebite.frontends.rules.deduction: Parameters;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.instances: Instance;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning, Symbol;
import snakebite.frontends.rules.typeconversions: Match;
import snakebite.frontends.syntax.numbers:
    MemberSlot, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    Node, ParameterUse, TemplateParameterParts;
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
    // Whether the value that a member of a struct is called on is before the
    // arguments of the call. `numCalled` does not count it.
    package bool hasReceiver;
    // A bit for each argument: see `Argument.isAny`.
    private ulong _any;

    // The argument `index` of the call.
    private Meaning calledAt(Lookup)(
        ref const Elaboration!Lookup elaboration,
        in uint index,
    ) const {
        return elaboration
            .heldFrom(first)[numArguments + 1 + hasReceiver + index];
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
    const set = elaboration.symbolOf(symbol);
    const module_ = elaboration.scopeOf(set.module_);
    InstanceIndex best;
    // `auto`: a better match replaces it.
    auto bestMatch = Match.none;
    // Whether another template is as good as the best one.
    bool isAmbiguous;
    // A template that can match, or none.
    TemplateIndex possible;
    const hasOthers = !set.isAlone
        && !module_.template_(set.template_).nextOverload.isNone;
    // Not `auto`, which is `const` here: it goes over the overloads.
    TemplateIndex template_ = set.template_;
    for (; !template_.isNone;
            template_ = overloadAfter(module_, set, template_)) {
        const instance =
            newInstance(elaboration, symbol, set, module_, template_);
        const match =
            matched(
                elaboration,
                instance,
                arguments,
                WithConstraint.yes,
                hasOthers ? HasOthers.yes : HasOthers.no,
            );
        // An error in the constraint of one template is an error of the
        // program, also when another template matches.
        if (match.isNull)
            return InstanceIndex.init;
        if (match.get == Match.none)
            continue;
        if (match.get == Match.possible) {
            possible = template_;
            continue;
        }
        const isFunction = module_.template_(template_).isFunction;
        if (!best.isNone && isFunction) {
            const old = elaboration.instance(best).template_;
            const isKnown = isPlain(module_, template_)
                && isPlain(module_, old);
            if (!isKnown)
                module_.notImplementedAt(
                    module_.positionOf(
                        module_.template_(template_).calledWith),
                    "the choice between two functions that both match",
                );
        }
        if (match.get == bestMatch) {
            const old = elaboration.instance(best).template_;
            const newMatch = isFunction
                ? functionAsSpecial(elaboration, instance, best)
                : asSpecial(elaboration, symbol, module_, template_, old);
            const oldMatch = isFunction
                ? functionAsSpecial(elaboration, best, instance)
                : asSpecial(elaboration, symbol, module_, old, template_);
            if (newMatch == oldMatch && isFunction
                    && isRepeated(elaboration, symbol, template_, old)) {
                // D takes the declaration that has the body, or else the
                // first one.
                if (!module_.template_(template_).block.isNone) {
                    isAmbiguous = false;
                    best = instance;
                }
                continue;
            }
            if (newMatch == oldMatch) {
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
    // It is a worse match than an exact one.
    if (!possible.isNone && bestMatch != Match.exact)
        module_.notImplementedAt(
            module_.positionOf(module_.template_(possible).calledWith),
            "the choice of a function that depends on a conversion",
        );
    return isAmbiguous ? InstanceIndex.init : best;
}


// Whether `one` and `other`, two of the functions that `symbol` stands for and
// that a call can mean, are declarations of one function: at least one of them
// has no body.
private bool isRepeated(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in TemplateIndex one,
    in TemplateIndex other,
) {
    import snakebite.frontends.rules.requests: functionAlone;

    const scope_ =
        elaboration.scopeOf(elaboration.symbolOf(symbol).module_);
    const isOnlyDeclared = scope_.template_(one).block.isNone
        || scope_.template_(other).block.isNone;
    if (!isOnlyDeclared || !isPlain(scope_, one) || !isPlain(scope_, other))
        return false;
    const own = functionAlone(elaboration, scope_, symbol, one);
    const second = functionAlone(elaboration, scope_, symbol, other);
    if (own.isFunction && second.isFunction) {
        const function_ = elaboration.functionAt(own.function_);
        const known = elaboration.functionAt(second.function_);
        const isSame = haveSameParameters(elaboration, function_, known)
            && function_.findings.returnType == known.findings.returnType
            && haveSameAttributes(scope_, one, other);
        if (isSame)
            return true;
    }
    scope_.notImplementedAt(
        scope_.positionOf(scope_.template_(one).calledWith),
        "the choice between two declarations that both match",
    );
    return false;
}


// The template that comes after `index` in `set`, or none.
package TemplateIndex overloadAfter(
    in Scope scope_,
    in Symbol set,
    in TemplateIndex index,
) @safe @nogc nothrow pure {
    return set.isAlone
        ? TemplateIndex.init
        : scope_.template_(index).nextOverload;
}


// Whether the template is a function with no parameters of a template.
private bool isPlain(in Scope scope_, in TemplateIndex template_)
    @safe @nogc nothrow pure
{
    import snakebite.frontends.syntax.representation: Template;

    return scope_.template_(template_).form == Template.Form.function_;
}


// How well the parameters of the function `own` go where `other` takes its
// arguments: of two functions that match a call in the same way, D prefers the
// one whose parameters the other one takes better.
private Match functionAsSpecial(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex own,
    in InstanceIndex other,
) {
    import snakebite.frontends.rules.calls: matchOf;
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.functions: typeOfThis;
    import snakebite.frontends.rules.typeconversions: conversionOf;
    import snakebite.frontends.syntax.identifiers: Identifiers;
    import snakebite.frontends.syntax.representation: ParameterParts;

    const from = elaboration.scopeOf(own);
    const to = elaboration.scopeOf(other);
    const ownTemplate = elaboration.templateOf(own);
    const otherTemplate = elaboration.templateOf(other);
    if (!ownTemplate.thisSlot.isNone && !otherTemplate.thisSlot.isNone) {
        const isConstructor = from.identifierOf(ownTemplate.name)
            == Identifiers.WellKnown.__ctor_;
        // A constructor gives its `this`, and another function takes it.
        const match = matchOf(
            elaboration,
            typeOfThis(elaboration, isConstructor ? other : own),
            typeOfThis(elaboration, isConstructor ? own : other),
            /*isRef*/ true,
        );
        if (match.get(Match.none) == Match.none)
            return Match.none;
    }
    // `auto`: each parameter can make it worse.
    auto result = Match.exact;
    // `auto`: the loop takes the parameters from it.
    auto given = from.calledWith(elaboration.instance(own).template_);
    foreach (node; to.calledWith(elaboration.instance(other).template_)) {
        const parts = to.parts!ParameterParts(node);
        if (given.empty) {
            if (to.isAbsent(parts.default_))
                return Match.none;
            continue;
        }
        const ownType = from.parts!ParameterParts(given.front).type;
        const type = typeAt(elaboration, to, parts.type).get;
        const givenType = typeAt(elaboration, from, ownType).get;
        const isRef = to.node(node).passedAs.isRef;
        // The argument of a parameter that takes a value has no address.
        if (isRef && !from.node(given.front).passedAs.isRef)
            return Match.none;
        // D has no value here, so only the types count.
        const isOfType = !isRef && !elaboration.hasInout(type);
        const match = isOfType
            ? Nullable!Match(conversionOf(elaboration, givenType, type))
            : matchOf(elaboration, givenType, type, isRef);
        given.popFront;
        if (match.isNull)
            to.notImplemented(
                node,
                "the order of two functions that depends on a conversion",
            );
        if (match.get == Match.none)
            return Match.none;
        result = min(result, match.get);
    }
    return given.empty ? result : Match.none;
}


// Whether `template_`, one of the functions that `symbol` stands for, has other
// parameters than each function before it.
package bool isNewOverload(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning symbol,
    in TemplateIndex template_,
) {
    import snakebite.frontends.rules.requests: functionAlone;

    if (!symbol.isSymbol)
        return true;
    // Not `auto`, which is `const` here: it goes over the functions.
    TemplateIndex index = elaboration.symbolOf(symbol).template_;
    if (index == template_)
        return true;
    const own = functionAlone(elaboration, scope_, symbol, template_);
    for (; !index.isNone && index != template_;
            index = scope_.template_(index).nextOverload) {
        if (!isPlain(scope_, index))
            continue;
        const other = functionAlone(elaboration, scope_, symbol, index);
        if (!own.isFunction || !other.isFunction)
            return false;
        // D permits a declaration with no body beside any other one.
        const isOnlyDeclared = scope_.template_(index).block.isNone
            || scope_.template_(template_).block.isNone;
        if (isOnlyDeclared || !haveSameParameters(
            elaboration,
            elaboration.functionAt(own.function_),
            elaboration.functionAt(other.function_),
        ))
            continue;
        if (!haveSameAttributes(scope_, index, template_))
            scope_.notImplementedAt(
                scope_.positionOf(scope_.template_(template_).calledWith),
                "two functions with the same parameters",
            );
        return false;
    }
    return true;
}


// Whether all but the parameters and the result of two functions is known to
// be the same.
private bool haveSameAttributes(
    in Scope scope_,
    in TemplateIndex one,
    in TemplateIndex other,
) @safe @nogc nothrow pure {
    const own = &scope_.template_(one);
    const second = &scope_.template_(other);
    return own.attributes == second.attributes
        && own.extraArguments == second.extraArguments
        && !hasStorage(scope_, one) && !hasStorage(scope_, other);
}


// Whether a parameter of the function has more storage classes than `ref`.
private bool hasStorage(in Scope scope_, in TemplateIndex index)
    @safe @nogc nothrow pure
{
    foreach (node; scope_.calledWith(index))
        if (scope_.node(node).passedAs.hasStorage)
            return true;
    return false;
}


private bool haveSameParameters(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.functions".DeclaredFunction one,
    in imported!"snakebite.frontends.rules.functions".DeclaredFunction other,
) {
    if (one.numParameters != other.numParameters
            || one.hasThis != other.hasThis)
        return false;
    foreach (i; 0 .. one.numParameters) {
        const own = elaboration.parameters[one.firstParameter + i];
        const second = elaboration.parameters[other.firstParameter + i];
        if (own.type != second.type || own.isRef != second.isRef)
            return false;
    }
    return true;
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
        const isFromCall = place >= numArguments
            && !arguments.numCalled.isNull && template_.isFunction;
        if (isFromCall)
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
    if (template_.isFunction) {
        const match = matchedCall(
            elaboration,
            parameters,
            index,
            arguments,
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


// How well the arguments of a call match the function template `index`. They
// give a meaning to each parameter of the template that has none yet. The
// parameters of the function are then locals, for the constraint.
private Nullable!Match matchedCall(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in TemplateIndex index,
    in Arguments arguments,
    in HasOthers hasOthers,
) {
    import snakebite.frontends.rules.arguments: defaultMatch;
    import snakebite.frontends.rules.calls: matchOf;
    import snakebite.frontends.rules.deduction: deducedArgument;
    import snakebite.frontends.rules.elaboration: Local;
    import snakebite.frontends.rules.functions: typeOfThis;
    import snakebite.frontends.syntax.identifiers: Identifiers;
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
        const local =
            elaboration.addLocal(Local(type, /*place*/ 0, /*isRef*/ true));
        elaboration.bind(scope_, template_.thisSlot, Meaning(local));
        if (arguments.hasReceiver) {
            const receiver = arguments.receiver(elaboration).runtimeType;
            const isConstructor = scope_.identifierOf(template_.name)
                == Identifiers.WellKnown.__ctor_;
            // A constructor gives the value its type, and another function
            // takes a value.
            result = matchOf(
                elaboration,
                isConstructor ? type : receiver,
                isConstructor ? receiver : type,
                /*isRef*/ true,
            ).get(Match.possible);
            if (isConstructor && result > Match.possible)
                result = Match.exact;
        }
        if (result == Match.possible)
            scope_.notImplementedAt(
                scope_.positionOf(template_.calledWith),
                "this qualifier of a member function",
            );
        if (result == Match.none)
            return result.nullable;
    }
    if (!arguments.numCalled.isNull) {
        const numCalled = arguments.numCalled.get;
        if (template_.extraArguments != Template.ExtraArguments.none && hasOthers)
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
                if (scope_.isAbsent(parts.default_))
                    return Match.none.nullable;
                hasDefault = true;
                continue;
            }
            const argument = arguments.calledAt(elaboration, number);
            const passedAs = scope_.node(node).passedAs;
            const isRef = passedAs.isRef
                && (!passedAs.isAuto || argument.hasAddress);
            if (isRef && !argument.hasAddress)
                return Match.none.nullable;
            // The argument goes to the type when the arguments of the template
            // give all of it.
            const firstDeduced = MemberSlot(
                min(arguments.numArguments, template_.numParameters),
            );
            if (!parameters.areInFrom(firstDeduced, parts.type))
                continue;
            const hasKnown = parameters.areKnownIn(elaboration, parts.type);
            const match = deducedArgument(
                elaboration,
                parameters,
                parts.type,
                argument.runtimeType,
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
                && template_.extraArguments == Template.ExtraArguments.none)
            return Match.none.nullable;
    }
    uint place;
    foreach (node; parameters.nodes.save) {
        if (place++ < arguments.numArguments)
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
        const isRef = passedAs.isRef && (!passedAs.isAuto || (isGiven
            && arguments.calledAt(elaboration, number).hasAddress));
        // With one function, a conversion with no answer is an error of the
        // call and not of the choice.
        if (isGiven && hasOthers) {
            const match = matchOf(
                elaboration,
                arguments.calledAt(elaboration, number).runtimeType,
                type.get,
                isRef,
            );
            if (match.isNull && isRef)
                scope_.notImplemented(
                    node,
                    "the choice of a function that depends on a conversion",
                );
            const known = match.get(Match.possible);
            if (known == Match.none)
                return match;
            result = min(result, known);
        }
        const local =
            elaboration.addLocal(Local(type.get, /*place*/ 0, isRef));
        elaboration.bind(scope_, scope_.node(node).memberSlot, Meaning(local));
    }
    return result.nullable;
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
                case basicType, qualified, pointer, slice, index, slot, name,
                        moduleScope, integer, absent:
                    break;
                case parameter, boolean, break_, continue_, plainName, null_,
                        otherLiteral, string_, dollar, obsoleteType,
                        typeKeyword, templateRecord, importedName,
                        functionLiteral, foreachForm, missing, variable,
                        uninitialized, compound, expression, if_, while_, do_,
                        with_,
                        for_, return_, comma, assign, conditional, andAnd, orOr,
                        binary, unary, not, prefixStep, postfixStep, cast_,
                        call, addressOf, dereference, dot, instance,
                        arrayLiteral, typeof_, vector, is_, traits, alias_,
                        namedArgument,
                        enumConstant, enumType, enumMember, aggregate, field,
                        template_, templateParameter, aliasAssign, staticIf,
                        staticForeach, staticAssert, assert_:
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
