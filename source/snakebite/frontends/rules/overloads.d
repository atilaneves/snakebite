module snakebite.frontends.rules.overloads;


private:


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
import std.typecons: nullable, Nullable;


// Arguments that the elaboration holds.
private struct Arguments {
    // The first one of those that are held.
    private uint first;
    private uint numArguments;
    // A bit for each argument: see `Argument.isAny`.
    private ulong any;

    private enum bitsPerByte = 8;
    private enum maxNumAny = bitsPerByte * any.sizeof;

    private Argument at(Lookup)(
        ref const Elaboration!Lookup elaboration,
        in uint index,
    ) const {
        const isAny = index < maxNumAny && (any >> index & 1) != 0;
        return Argument(elaboration.heldFrom(first)[index], isAny);
    }
}


// An instance of the template of `symbol` that is the best match for the
// `numArguments` arguments that are held from `first` on, or none. Its
// parameters have their meaning.
package InstanceIndex choose(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in uint first,
    in uint numArguments,
) {
    const set = elaboration.symbolOf(symbol);
    const module_ = elaboration.scopeOf(set.module_);
    const arguments = Arguments(first, numArguments);
    InstanceIndex best;
    // `auto`: a better match replaces it.
    auto bestMatch = Match.none;
    // Whether another template is as good as the best one.
    bool isAmbiguous;
    // Not `auto`, which is `const` here: it goes over the overloads.
    TemplateIndex template_ = set.template_;
    for (; !template_.isNone;
            template_ = module_.template_(template_).nextOverload) {
        const instance =
            newInstance(elaboration, symbol, set, module_, template_);
        const match =
            matched(elaboration, instance, arguments, WithConstraint.yes);
        // An error in the constraint of one template is an error of the
        // program, also when another template matches.
        if (match.isNull)
            return InstanceIndex.init;
        if (match.get == Match.none)
            continue;
        if (match.get == bestMatch) {
            const old = elaboration.instance(best).template_;
            const isNew =
                asSpecial(elaboration, symbol, module_, template_, old);
            const isOld =
                asSpecial(elaboration, symbol, module_, old, template_);
            if (isNew == isOld) {
                isAmbiguous = true;
                continue;
            }
            if (isOld > isNew) {
                isAmbiguous = false;
                continue;
            }
        }
        isAmbiguous = false;
        if (match.get < bestMatch)
            continue;
        best = instance;
        bestMatch = match.get;
    }
    return isAmbiguous ? InstanceIndex.init : best;
}


private InstanceIndex newInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in Symbol set,
    in Scope module_,
    in TemplateIndex template_,
) {
    const Instance made = {
        module_: set.module_,
        template_: template_,
        outer: set.instance,
        symbol: symbol,
    };
    const numSlots = module_.template_(template_).numSlots;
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
) {
    import snakebite.frontends.rules.arguments: argumentMatch, defaultMatch;
    import snakebite.frontends.rules.compiletime: truthOf;
    import std.algorithm.comparison: min;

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

    if (!withConstraint || scope_.isAbsent(template_.constraint))
        return result.nullable;
    const truth = truthOf(elaboration, scope_, template_.constraint);
    if (truth.isNull)
        return Nullable!Match.init;
    return (truth.get ? result : Match.none).nullable;
}


// How well the arguments that `template_` can have match `other`: D prefers
// the template whose arguments the other one takes better.
private Match asSpecial(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in Scope module_,
    in TemplateIndex template_,
    in TemplateIndex other,
) {
    const set = elaboration.symbolOf(symbol);
    const first = elaboration.numHeld;
    scope(exit) elaboration.releaseFrom(first);
    const own = newInstance(elaboration, symbol, set, module_, template_);
    const any = holdAny(elaboration, elaboration.scopeOf(own), template_);
    const arguments = Arguments(first, elaboration.numHeld - first, any);

    checkDefaults(module_, other, arguments.numArguments);
    const taker = newInstance(elaboration, symbol, set, module_, other);
    const match = matched(elaboration, taker, arguments, WithConstraint.no);
    if (match.isNull)
        module_.notImplementedAt(
            module_.positionOf(module_.template_(other).parameters),
            "the order of two templates one of which is not valid",
        );
    const isLessSpecial = !module_.template_(other).isVariadic
        && module_.template_(template_).isVariadic
        && !hasDependentSequence(module_, template_);
    return isLessSpecial ? Match.none : match.get;
}


private bool hasDependentSequence(in Scope module_, in TemplateIndex template_)
    @safe @nogc nothrow pure
{
    const parameters = Parameters(module_, module_.parametersOf(template_));
    foreach (node; parameters.nodes.save) {
        const use = module_.node(node).parameterUse;
        if (use.kind == ParameterUse.Kind.sequence)
            return isDependent(parameters, use.slot);
    }
    return false;
}


// Stops at a default argument of `template_` that comes after `numArguments`
// arguments and is made from one of them.
private void checkDefaults(
    in Scope module_,
    in TemplateIndex template_,
    in uint numArguments,
) @safe {
    const parameters = Parameters(module_, module_.parametersOf(template_));
    uint numDone;
    foreach (node; parameters.nodes.save) {
        if (numDone++ < numArguments)
            continue;
        const default_ =
            module_.parts!TemplateParameterParts(node).default_;
        if (!module_.isAbsent(default_) && parameters.areIn(default_))
            module_.notImplemented(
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
                special(
                    elaboration,
                    parameters,
                    parts.specialisation,
                ),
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
                case parameter, block, boolean, local, break_, continue_,
                        plainName, null_, otherLiteral, dollar, obsoleteType,
                        typeKeyword, templateRecord, importedName,
                        functionLiteral, foreachForm, missing, function_,
                        variable, uninitialized, compound, expression, if_,
                        while_, do_, for_, return_, comma, assign, conditional,
                        andAnd, orOr, binary, unary, not, prefixStep,
                        postfixStep, cast_, call, addressOf, dereference, dot,
                        instance, arrayLiteral, typeof_, vector, is_, traits,
                        alias_, enumConstant, enumType, enumMember, aggregate,
                        field, template_, templateParameter, aliasAssign,
                        staticIf, staticForeach, staticAssert:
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
