module snakebite.frontends.rules.overloads;


private:


import core.stdc.limits: CHAR_BIT;
import snakebite.frontends.rules.arguments: Argument, isDependent;
import snakebite.frontends.rules.deduction: Parameters;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.instances: Instance;
import snakebite.frontends.rules.meanings:
    InstanceIndex, Meaning, Symbol, TypedValue;
import snakebite.frontends.rules.nesting: Origin;
import snakebite.frontends.rules.typeconversions: Match;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value:
    Addressable, EnumTarget, forCall, hasKnownAddress;
import snakebite.frontends.syntax.numbers:
    MemberSlot, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    Node, ParameterUse, Template, TemplateParameterParts;
import std.algorithm.comparison: max, min;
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
    private Flags _flags;
    // Null when the value is not known, or when it has no effect.
    package Nullable!TypedValue constant;
    package EnumTarget enum_;

    private enum Flags : ubyte {
        none = 0,
        addressable = 1 << 0,
        runtimeSlice = 1 << 1,
        foldablePlace = 1 << 2,
    }

    package bool hasAddress() const @safe @nogc nothrow pure {
        return (_flags & Flags.addressable) != 0;
    }

    package bool isRuntimeSlice() const @safe @nogc nothrow pure {
        return (_flags & Flags.runtimeSlice) != 0;
    }

    private bool hasFoldablePlace() const @safe @nogc nothrow pure {
        return (_flags & Flags.foldablePlace) != 0;
    }

    private static Flags flagsOf(in Meaning meaning, in bool keepsPlace)
        @safe @nogc nothrow pure
    {
        const ordinary = meaning.isRuntime ? meaning.addressable : Addressable.no;
        const state = meaning.kind == Meaning.Kind.constantWithFoldablePlace
            ? Addressable.untilFolded
            : ordinary;
        const address = state.forCall(keepsPlace).hasKnownAddress
            ? Flags.addressable
            : Flags.none;
        const slice = meaning.kind == Meaning.Kind.runtimeSlice
            ? Flags.runtimeSlice
            : Flags.none;
        const foldable = state == Addressable.untilFolded
            ? Flags.foldablePlace
            : Flags.none;
        return cast(Flags) (address | slice | foldable);
    }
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
    // The bit `i` says that the argument `i` is of `Argument.Kind.any`, and in
    // the other mask of `Argument.Kind.specialised`. Only the comparison of two
    // templates has such arguments, and it stops when there are more
    // parameters than bits. Bits need no storage for each request.
    private ulong _any;
    private ulong _specialised;

    // The argument `index` of the call.
    private Called calledAt(Lookup)(
        ref const Elaboration!Lookup elaboration,
        in uint index,
        in bool keepsPlace = false,
        scope const(bool)[] folded = null,
    ) const {
        const held = elaboration
            .heldFrom(first)[numArguments + 1 + hasReceiver + index];
        const keeps = keepsPlace && (!folded.length || !folded[index]);
        if (!held.isValue)
            return Called(
                elaboration.runtimeTypeOf(held),
                Called.flagsOf(held, keeps),
                Nullable!TypedValue.init,
                elaboration.enumTargetOf(held),
            );
        const constant = elaboration.valueOf(held);
        return Called(
            constant.type,
            Called.flagsOf(held, keeps),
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


// Places that candidate matching folds away. The request keeps its original
// arguments so that a later call can use the same match.
package struct CallFolding {
    private bool[] _folded;
    private uint[] _required;

    private void uses(
        in Called argument,
        in uint index,
        in bool keepsPlace,
        in bool requiresPlace,
    ) {
        if (!_folded.length || !argument.hasFoldablePlace)
            return;
        if (!keepsPlace)
            _folded[index] = true;
        else if (requiresPlace)
            _required ~= index;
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
    // function then have. A template that is chosen can have an argument that
    // does not convert, and dmd then refuses the call.
    private Match ofCall = Match.exact;
    // Whether an argument does not convert to such a type.
    private bool isRefused;
    // Whether an argument can be a string constant that dmd takes as an exact
    // match: the type of the parameter has other qualifiers than `string` only
    // around the slice (`visitString` in `dcast.d`).
    private bool dependsOnText;

    private static Matches none() {
        return Matches(Match.none, Match.none, Match.none);
    }

    private bool isNone() const {
        return ofTemplate == Match.none;
    }

    // Whether the value of an argument says if the function matches.
    private bool isPossible() const {
        return isPossible(ofPattern) || isPossible(ofCall);
    }

    private static bool isPossible(in Match match) {
        return match == Match.possible || match == Match.possiblyQualifies;
    }

    // The best match that something can have which matches as well as this or
    // as `other`, which is possible.
    private Matches orBetter(in Matches other) const {
        const pattern = bestOf(other.ofPattern);
        if (other.ofTemplate != ofTemplate)
            return other.ofTemplate < ofTemplate
                ? this
                : Matches(other.ofTemplate, pattern);
        return Matches(ofTemplate, max(ofPattern, pattern));
    }

    // How well a value that fits converts when `match` is all that is known.
    private static Match bestOf(in Match match) {
        if (match == Match.possible)
            return Match.converts;
        return match == Match.possiblyQualifies ? Match.qualifies : match;
    }

    // Whether the arguments say that this is better than `other`, whatever the
    // types of the functions then are.
    private bool isBetterThan(in Matches other) const {
        return ofTemplate == other.ofTemplate
            ? ofPattern > other.ofPattern
            : ofTemplate > other.ofTemplate;
    }
}


// An instance of the template of `symbol` that is the best match for
// `arguments`, or none. Its parameters have their meaning.
package InstanceIndex choose(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in Arguments arguments,
    in Origin origin,
    ref CallFolding folding,
) {
    import snakebite.frontends.rules.compiletime: valueOfFunction;
    import snakebite.frontends.rules.elaboration: orderOfAnalysis;
    import snakebite.frontends.rules.nesting: originAround;
    import snakebite.frontends.rules.plainfunctions:
        canBeCovariant, checkNoTemplate, isInProgress, isMixed, isRepeated;

    const set = elaboration.symbolOf(symbol);
    const module_ = elaboration.scopeOf(set.module_);
    InstanceIndex best;
    // `auto`: a better match replaces it.
    auto bestMatch = Matches.none;
    // Whether another template is as good as the best one.
    bool isAmbiguous;
    // A value parameter that gets the value of a function: see `calledFor`.
    NodeIndex called;
    // A function that matches only if the value of an argument fits, or none,
    // and how well such functions can match.
    TemplateIndex possible;
    // `auto`: each of them can make it better.
    auto possibleMatch = Matches.none;
    // Whether the first function that is no template is a `@property`.
    Nullable!bool isProperty;
    const isCall = !arguments.numCalled.isNull;
    const isOnly = set.isAlone || elaboration.hasOneTemplate(set);
    const hasOthers = isOnly ? HasOthers.no : HasOthers.yes;
    if (hasOthers && isCall) {
        foreach (i; 0 .. arguments.numCalled.get)
            if (arguments.calledAt(elaboration, i).hasFoldablePlace) {
                folding._folded = new bool[arguments.numCalled.get];
                break;
            }
    }
    void rank(in InstanceIndex instance, in Matches match) {
        const template_ = elaboration.instance(instance).template_;
        const record = &module_.template_(template_);
        const isPlain = record.form == Template.Form.function_;
        if (match.isPossible) {
            possible = template_;
            possibleMatch = possibleMatch.orBetter(match);
            return;
        }
        const old = best.isNone
            ? TemplateIndex.init
            : elaboration.instance(best).template_;
        const isOldPlain = !best.isNone
            && module_.template_(old).form == Template.Form.function_;
        if (!best.isNone && isPlain != isOldPlain)
            module_.notImplementedAt(
                module_.positionOf(record.calledWith),
                twoMatches,
            );
        const isTextOpen = match.dependsOnText || bestMatch.dependsOnText;
        if (isTextOpen && isPlain && !best.isNone)
            module_.notImplementedAt(
                module_.positionOf(record.calledWith),
                qualifiedText,
            );
        // Not `auto`, which is `const` here: each step can change it.
        int order = match.ofTemplate - bestMatch.ofTemplate;
        if (order == 0)
            order = match.ofPattern - bestMatch.ofPattern;
        if (order == 0 && !isPlain)
            order = asSpecial(elaboration, symbol, module_, template_, old)
                - asSpecial(elaboration, symbol, module_, old, template_);
        const areFunctions = order == 0 && record.isFunction;
        if (areFunctions) {
            if (isTextOpen)
                module_.notImplementedAt(
                    module_.positionOf(record.calledWith),
                    qualifiedText,
                );
            order = match.ofCall - bestMatch.ofCall;
            if (order == 0 && isCall)
                order =
                    orderOfFunctions(elaboration, instance, best, arguments);
            const isOneFunction = order == 0 && isPlain
                && isRepeated(elaboration, module_, set, template_, old);
            if (isOneFunction) {
                // D takes the declaration that has the body, or else the first
                // one.
                if (!record.block.isNone) {
                    isAmbiguous = false;
                    best = instance;
                }
                return;
            }
            const isUnknown = order == 0 && (!isPlain || canBeCovariant(
                elaboration,
                module_,
                set,
                template_,
                old,
            ));
            if (isUnknown)
                module_.notImplementedAt(
                    module_.positionOf(record.calledWith),
                    twoMatches,
                );
            if (order == 0 && isCall)
                order = orderOfConstructors(
                    elaboration,
                    module_,
                    template_,
                    old,
                    arguments,
                );
        }
        if (order <= 0) {
            // dmd keeps the ambiguity of two functions before a worse one.
            isAmbiguous = order == 0 || (isPlain && isAmbiguous);
            return;
        }
        isAmbiguous = false;
        best = instance;
        bestMatch = match;
    }

    struct Candidate {
        InstanceIndex instance;
        Matches match;
        uint[] required;
    }
    Candidate[] pending;
    foreach (template_; elaboration.overloadsOf(set)) {
        const record = &module_.template_(template_);
        const isPlain = record.form == Template.Form.function_;
        if (isPlain) {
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
                hasOthers && elaboration.numFunctionsRead != 0;
            if (canBeInProgress && isInProgress(elaboration, set, template_))
                module_.notImplementedAt(
                    module_.positionOf(record.calledWith),
                    orderOfAnalysis,
                );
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
        if (record.form == Template.Form.functionTemplate)
            elaboration.setOrigin(instance, origin.whileMatched);
        folding._required = null;
        const match = matched(
            elaboration,
            instance,
            arguments,
            origin,
            WithConstraint.yes,
            hasOthers,
            &folding,
        );
        // An error in the constraint of one template is an error of the
        // program, also when another template matches.
        if (match.isNull)
            return InstanceIndex.init;
        if (match.get.isNone) {
            const canHaveFunction = isCall && hasOthers
                && record.form == Template.Form.block;
            if (canHaveFunction && hasFunction(elaboration, instance))
                module_.notImplementedAt(
                    module_.positionOf(record.parameters),
                    "a call that gives the arguments of a template to the"
                        ~ " function in it",
                );
            continue;
        }
        // dmd makes the instance of such a template. When that is no function,
        // the call has no function, also when another one matches
        // (`applyTemplate` in `functionResolve` in `templatesem.d`).
        if (isCall && !record.isFunction && isMixed(elaboration, set))
            module_.notImplementedAt(
                module_.positionOf(record.parameters),
                "a call of a function that shares its name with this template",
            );
        // A later candidate can fold a place that this candidate needs.
        // Keep ranking in source order once a match has to wait.
        if (folding._required.length || pending.length)
            pending ~= Candidate(instance, match.get, folding._required);
        else
            rank(instance, match.get);
    }
    foreach (ref candidate; pending) {
        import std.algorithm.searching: any;

        if (!candidate.required.any!(index => folding._folded[index]))
            rank(candidate.instance, candidate.match);
    }

    // A template that matches worse than two equal ones takes their ambiguity
    // away in dmd.
    if (!called.isNone
            && (isAmbiguous || bestMatch.ofTemplate <= Match.converts))
        module_.notImplemented(called, valueOfFunction);
    if (!possible.isNone
            && (isAmbiguous || !bestMatch.isBetterThan(possibleMatch)))
        module_.notImplementedAt(
            module_.positionOf(module_.template_(possible).calledWith),
            dependsOnValue,
        );
    return isAmbiguous || bestMatch.isRefused
        ? InstanceIndex.init
        : best;
}


// Whether the block of the template of `instance` has a function, and no
// template, with the name of the template. dmd then takes the arguments of the
// template from the ones of a call (`onemember` of `TemplateDeclaration`).
private bool hasFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    import snakebite.frontends.rules.declarations: memberAt, templateOf;
    import snakebite.frontends.syntax.parser: Validity;

    const own = elaboration.instance(instance);
    if (elaboration.readBody(own.module_, own.template_) != Validity.valid)
        return false;
    const slot = elaboration.templateOf(instance).eponymousSlot;
    if (slot.isNone)
        return false;
    const scope_ = elaboration.scopeOf(instance);
    const member = memberAt(elaboration, scope_, slot);
    return !member.isNone
        && scope_.node(member).kind == Node.Kind.template_
        && scope_.template_(templateOf(scope_, member)).form
            == Template.Form.function_;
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
    import snakebite.frontends.rules.arguments: canBeFunction, isFunction;
    import snakebite.frontends.syntax.representation: TemplateParameterParts;
    import std.algorithm.searching: any;

    const scope_ = elaboration.scopeOf(instance);
    const index = elaboration.instance(instance).template_;
    const template_ = scope_.template_(index);
    const hasOthers = template_.isFunction
        || !scope_.isAbsent(template_.constraint)
        || arguments.numArguments != template_.numParameters;
    if (hasOthers)
        return NodeIndex.init;
    // Most arguments are types, so most templates need no walk over their
    // parameters.
    const canHaveFunction = elaboration
        .heldFrom(arguments.first)[0 .. arguments.numArguments]
        .any!canBeFunction;
    if (!canHaveFunction)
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


private enum dependsOnValue =
    "the choice of a function that depends on a conversion";


private enum twoMatches = "the choice between two functions that both match";

private enum qualifiedText =
    "the choice of a function with a `string` that has qualifiers";

private enum choiceWithOut =
    "the choice of a function with this `out` parameter";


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


// Says which of `own` and `other`, which match the call as well, D prefers when
// they are constructors, in the way of `orderOfFunctions`: the one that has the
// qualifiers of the value to make.
private int orderOfConstructors(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TemplateIndex own,
    in TemplateIndex other,
    in Arguments arguments,
) {
    import snakebite.frontends.rules.constructors: isConstructor;

    if (!isConstructor(scope_, own) || !arguments.hasReceiver)
        return 0;
    const made = arguments.receiver(elaboration).runtimeType.qualifiers;
    const isOwn = scope_.template_(own).attributes.qualifiers == made;
    const isOther = scope_.template_(other).attributes.qualifiers == made;
    return isOwn - isOther;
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
    import snakebite.frontends.rules.constructors: isConstructor;
    import snakebite.frontends.rules.typeconversions:
        canQualify, conversionOf;
    import snakebite.frontends.syntax.representation: ParameterParts;

    const from = elaboration.scopeOf(function_);
    const to = elaboration.scopeOf(other);
    const index = elaboration.instance(function_).template_;
    const own = &from.template_(index);
    const taker = &to.template_(elaboration.instance(other).template_);
    if (own.isVariadic || taker.isVariadic)
        to.notImplementedAt(
            to.positionOf(taker.calledWith),
            "the order of two functions one of which takes a sequence",
        );
    if (!own.thisSlot.isNone && !taker.thisSlot.isNone) {
        const ownThis = own.attributes.qualifiers;
        const otherThis = taker.attributes.qualifiers;
        // A constructor gives its `this`, and another function takes it.
        // D does not take `inout` for another qualifier here.
        const converts = isConstructor(from, index)
            ? canQualify(otherThis, ownThis)
            : canQualify(ownThis, otherThis);
        if (!converts)
            return Match.none;
    }
    // `auto`: a loop goes over it.
    auto given = from.calledWith(index);
    // `auto`: each parameter can make it worse.
    auto result = Match.exact;
    uint numDone;
    foreach (node; to.calledWith(elaboration.instance(other).template_)) {
        const parts = to.parts!ParameterParts(node);
        if (given.empty) {
            // dmd compares a function template without its default arguments.
            const hasDefault = !to.isAbsent(parts.default_)
                && taker.form == Template.Form.function_;
            return hasDefault ? result : Match.none;
        }
        const argument = given.front;
        given.popFront;
        const number = numDone++;
        const hasAddress = number < arguments.numCalled.get
            && arguments.calledAt(elaboration, number).hasAddress;
        const isRef = to.node(node).passedAs.isRefFor(hasAddress);
        // The argument of a parameter that takes a value has no address.
        if (isRef && !from.node(argument).passedAs.isRefFor(hasAddress))
            return Match.none;
        const ownType = from.parts!ParameterParts(argument).type;
        const givenType = typeAt(elaboration, from, ownType).get;
        const type = typeAt(elaboration, to, parts.type).get;
        // D has no value here, so only the types count.
        const isOfType = !isRef && !elaboration.hasInout(type);
        const match = isOfType
            ? Nullable!Match(conversionOf(elaboration, givenType, type))
            : matchOf(elaboration, givenType, type, isRef);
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
    in HasOthers hasOthers,
    scope CallFolding* folding = null,
) {
    import snakebite.frontends.rules.arguments: argumentMatch, defaultMatch;
    import snakebite.frontends.rules.compiletime: staticCondition;
    import std.range.primitives: empty;

    const scope_ = elaboration.scopeOf(instance);
    const index = elaboration.instance(instance).template_;
    const template_ = scope_.template_(index);
    const numArguments = arguments.numArguments;
    if (numArguments > template_.numParameters && !template_.isVariadic)
        return Matches.none.nullable;

    // How many parameters of the template the call cannot give a meaning.
    const infers = !arguments.numCalled.isNull && infersArguments(
        elaboration,
        elaboration.symbolOf(elaboration.instance(instance).symbol),
        template_,
        arguments.numArguments,
    );
    const numGiven = infers
        ? numArguments
        : template_.numParameters;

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
            // The arguments of the call can give an empty one its items.
            const isOpen = infers && rest.empty;
            if (!isKnown && !isOpen)
                elaboration
                    .bind(scope_, use.slot, elaboration.ofSequence(rest));
            const isWorse = !arguments.numCalled.isNull
                || !isDependent(parameters, use.slot);
            if (isWorse)
                result = min(result, Match.converts);
            continue;
        }
        // The arguments of the call can give the parameter its meaning.
        if (place >= numGiven)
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
    // A function that is no template and that nothing calls has no choice.
    const isCalled = template_.form == Template.Form.functionTemplate
        || (template_.isFunction && !arguments.numCalled.isNull);
    // `auto`: a call can make it worse.
    auto all = Matches(result);
    if (withConstraint && isCalled) {
        const match = matchedCall(
            elaboration,
            parameters,
            index,
            arguments,
            numGiven,
            origin,
            hasOthers,
            infers,
            folding,
        );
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


// Whether the arguments of the call can give a parameter of the function
// `template_` of `set` its meaning. When the source gives arguments to the
// one template with the name, and each other parameter has a default argument,
// dmd makes the instance before it looks at the call (`needsTypeInference` in
// `expressionsem.d`).
package bool infersArguments(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Symbol set,
    in Template template_,
    in uint numArguments,
) {
    return template_.form == Template.Form.functionTemplate
        && (numArguments == 0
            || !hasAllArguments(elaboration, set, numArguments));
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
    const template_ = &scope_.template_(index);
    // dmd looks at the call of a variadic template also when each other
    // parameter has an argument. The last parameter is the sequence.
    enum numSequences = 1;
    const lacksArgument = template_.isVariadic
        ? template_.numParameters != numSequences
        : scope_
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
private Nullable!Matches matchedCall(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in TemplateIndex index,
    in Arguments arguments,
    in uint numGiven,
    in Origin origin,
    in HasOthers hasOthers,
    in bool infers,
    scope CallFolding* folding,
) {
    import snakebite.frontends.rules.arguments:
        argumentMatch, deducedMatch, defaultMatch;
    import snakebite.frontends.rules.calls: matchOfCalled;
    import snakebite.frontends.rules.deduction:
        deducedArgument, isAlias, withoutQualifiers;
    import snakebite.frontends.rules.elaboration: Local;
    import snakebite.frontends.rules.functions: canBeOut;
    import snakebite.frontends.rules.mixins: checkNoMixin;
    import snakebite.frontends.syntax.representation:
        ParameterParts, Qualifiers, Template, TemplateParameterParts;
    import snakebite.frontends.syntax.restored: setUntilEnd;
    import snakebite.frontends.rules.parametertypes:
        bindSequences, ParameterTypes, parameterTypesAt;

    const scope_ = parameters.scope_;
    const template_ = scope_.template_(index);
    const folded = folding is null ? null : folding._folded;
    alias Compared = Nullable!(Nullable!Match);
    const numCalled = arguments.numCalled.get(0);
    const numCompared = folded.length && infers ? numCalled : 0;
    // A comparison can be inconclusive. Keep that result too, so ranking
    // uses the same conversion that folded the argument.
    // `auto`: matching fills the array.
    auto compared = numCompared ? new Compared[numCompared] : null;
    bool reachesArgument = numCompared != 0;
    // `auto`: each argument can make it worse.
    auto result = Matches.init;
    // Whether a parameter of the function gets its default argument.
    bool hasDefault;
    // Whether dmd reads the types of the parameters before it reads the
    // instance: to choose the function, or because it is no template.
    bool isDeduced = hasOthers || template_.isVariadic
        || template_.form == Template.Form.function_;
    const firstDeduced =
        MemberSlot(min(numGiven, template_.numParameters));
    // Whether a parameter of the template gets no argument in the source.
    const hasOpen = firstDeduced.value < template_.numParameters;
    if (!template_.thisSlot.isNone) {
        const match = matchedThis(elaboration, scope_, index, arguments);
        if (match == Match.none)
            return Matches.none.nullable;
        result.ofPattern = match;
        result.ofCall = match;
    }
    if (!arguments.numCalled.isNull) {
        const isVariadic =
            template_.extraArguments != Template.ExtraArguments.none;
        if (isVariadic && hasOthers)
            scope_.notImplementedAt(
                scope_.positionOf(template_.calledWith),
                "the choice of a variadic function",
            );
        uint numDone;
        uint numRead;
        // `auto`: it loses the nodes that are done.
        auto nodes = scope_.calledWith(index);
        while (!nodes.empty) {
            const node = nodes.front;
            nodes.popFront;
            ++numRead;
            const parts = scope_.parts!ParameterParts(node);
            const isOfSequence = template_.isVariadic
                && isSequence(parameters, parts.type);
            if (isOfSequence)
                checkSequence(parameters, parts.type);
            // dmd takes no such function for a call.
            const isTyped =
                template_.extraArguments != Template.ExtraArguments.none;
            if (isOfSequence && isTyped)
                return Matches.none.nullable;
            const isOpen = isOfSequence
                && parameters.areOpenIn(elaboration, parts.type);
            const isKnownFromCall = isOfSequence && !isOpen
                && parameters.areInFrom(firstDeduced, parts.type);
            if (isKnownFromCall)
                scope_.notImplemented(
                    parts.type,
                    "a sequence as the type of two parameters",
                );
            if (isOpen) {
                const numRest = numNeeded(
                    elaboration,
                    parameters,
                    firstDeduced,
                    nodes.save,
                );
                if (numRest.isNull)
                    return matchedBefore(
                        elaboration,
                        parameters,
                        index,
                        arguments,
                        numGiven,
                        numDone,
                        infers,
                        folded,
                    );
                // The parameters before the sequence can have their default
                // arguments.
                const numFilled = max(numCalled, numDone);
                if (numFilled < numDone + numRest.get)
                    return Matches.none.nullable;
                const end = numFilled - numRest.get;
                deduceSequence(
                    elaboration,
                    parameters,
                    node,
                    arguments,
                    numDone,
                    end,
                    infers,
                    folded,
                );
                numDone = end;
                isDeduced = true;
                continue;
            }
            if (hasOpen)
                checkNoMixin(scope_, parts.type);
            // The argument goes to the type when the arguments of the template
            // give all of it.
            const isGiven = !parameters.areInFrom(firstDeduced, parts.type);
            // dmd reads such a type here. An error in it is an error of the
            // call, also when another function matches. When nothing is
            // deduced, dmd reads the types of one function with its instance.
            const isRead = isGiven && (isDeduced || hasOpen
                || !parameters.areIn(parts.type));
            const types = isRead
                ? parameterTypesAt(elaboration, scope_, parts.type)
                : ParameterTypes.unread;
            if (types.isInvalid)
                return matchedBefore(
                    elaboration,
                    parameters,
                    index,
                    arguments,
                    numGiven,
                    numDone,
                    infers,
                    folded,
                );
            if (!isGiven && !parameters.areSeenIn(firstDeduced, parts.type))
                scope_.notImplemented(
                    parts.type,
                    "a type with a parameter that has no meaning yet",
                );
            // A constant is no type of a parameter.
            if (isOfSequence && !types.areTypes(elaboration))
                return Matches.none.nullable;
            foreach (item; types.numbered(elaboration, numDone)) {
                if (item.number >= numCalled) {
                    if (types.isSequence && !scope_.isAbsent(parts.default_))
                        scope_.notImplemented(
                            node,
                            "a default argument of a sequence of parameters",
                        );
                    if (scope_.isAbsent(parts.default_)) {
                        // `T[] a...` can get no argument.
                        const takesRest = template_.extraArguments
                                == Template.ExtraArguments.typed
                            && numRead == template_.numCalledWith;
                        if (takesRest)
                            scope_.notImplemented(
                                node,
                                "a call of a variadic function with nothing "
                                    ~ "for the last parameter",
                            );
                        return Matches.none.nullable;
                    }
                    hasDefault = true;
                    continue;
                }
                const passedAs = scope_.node(node).passedAs;
                const keepsPlace = infers && passedAs.isRef;
                const argument = arguments.calledAt(
                    elaboration,
                    item.number,
                    keepsPlace,
                    folded,
                );
                const isRef = passedAs.isRefFor(argument.hasAddress);
                isDeduced |= passedAs.isAuto;
                const isOut = scope_.storageOf(node).isOut;
                enum fixed = Qualifiers.const_ | Qualifiers.immutable_
                    | Qualifiers.inout_;
                const isRefused = isRef && (!argument.hasAddress
                    || (isOut && (argument.type.qualifiers & fixed)));
                if (reachesArgument) {
                    const requiresPlace = isRef && !passedAs.isAuto;
                    folding.uses(
                        argument, item.number, keepsPlace, requiresPlace,
                    );
                    if (isGiven && !item.type.isNull) {
                        const match = matchOfCalled(
                            elaboration,
                            argument,
                            item.type.get,
                            isRef,
                        );
                        compared[item.number] = Compared(match);
                        reachesArgument = match.get(Match.possible) != Match.none;
                    }
                }
                // Ordinary matching checks the number of arguments before
                // a conversion can fold any of them.
                const checksAfterArity = folded.length && !infers;
                if (isGiven && isRefused && !checksAfterArity)
                    return parameterTypesAt(elaboration, scope_, parts.type)
                        .isInvalid
                        ? Nullable!Matches.init
                        : Matches.none.nullable;
                if (isGiven)
                    continue;
                const isRefOnly = isRef && !isOut;
                if (!isRefOnly && isAlias(parameters, parts.type))
                    return Matches.none.nullable;
                const hasKnown = parameters.areKnownIn(elaboration, parts.type);
                const match = deducedArgument(
                    elaboration,
                    parameters,
                    parts.type,
                    argument.type,
                    isRef,
                );
                if (match == Match.none && hasKnown && !isRefused)
                    scope_.notImplemented(
                        parts.type,
                        "a parameter of a template that gets two types",
                    );
                // dmd can refuse the program for it, also when another one
                // matches.
                if (isOut && !isRefused && hasOthers) {
                    const pattern = withoutQualifiers(scope_, parts.type);
                    if (pattern.qualifiers & fixed)
                        scope_.notImplemented(node, choiceWithOut);
                }
                // dmd reads the type before it looks at the argument.
                if (match == Match.none || isRefused)
                    return Matches.none.nullable;
                result.ofPattern = min(result.ofPattern, match);
            }
        }
        if (numCalled > numDone && !isVariadic)
            return Matches.none.nullable;
    }
    uint place;
    foreach (node; parameters.nodes.save) {
        if (place++ < numGiven)
            continue;
        const use = scope_.node(node).parameterUse;
        const known = elaboration.meaningIn(scope_, use.slot);
        if (known != Meaning.open) {
            const pattern =
                scope_.parts!TemplateParameterParts(node).specialisation;
            // Not `auto`, which is `const` here: dmd prefers a parameter that
            // takes no type.
            Match match = Match.converts;
            const isCompared = use.kind == ParameterUse.Kind.alias_
                || (hasOthers && use.kind == ParameterUse.Kind.value);
            if (!scope_.isAbsent(pattern)) {
                // The type that the call gives has to match the specialisation,
                // which can give a meaning to other parameters.
                const special = argumentMatch(
                    elaboration,
                    parameters,
                    node,
                    Argument(known),
                );
                if (special.isNull)
                    return Nullable!Matches.init;
                match = special.get;
            } else if (isCompared)
                match = deducedMatch(elaboration, parameters, node).get;
            if (match == Match.none)
                return Matches.none.nullable;
            result.ofTemplate = min(result.ofTemplate, match);
            isDeduced = true;
            continue;
        }
        if (use.kind == ParameterUse.Kind.sequence) {
            // Nothing in the call gives it an item.
            elaboration.bind(scope_, use.slot, elaboration.ofSequence(null));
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
    const firstLocal = elaboration.locals.next;
    bool hasSequence;
    foreach (node; scope_.calledWith(index)) {
        const parts = scope_.parts!ParameterParts(node);
        const types = parameterTypesAt(elaboration, scope_, parts.type);
        hasSequence |= types.isSequence;
        foreach (item; types.numbered(elaboration, numDone)) {
            const type = item.type;
            if (type.isNull) {
                // dmd reads the types when it knows what each parameter of
                // the template means (`doHeaderInstantiation`). An error in one
                // is an error of the call, also when another function matches.
                // With no call, dmd reads them only for the function that it
                // chooses.
                if (hasOthers && arguments.numCalled.isNull)
                    scope_.notImplemented(
                        node,
                        "the choice of a function with an invalid type",
                    );
                return matchedBefore(
                    elaboration,
                    parameters,
                    index,
                    arguments,
                    numGiven,
                    arguments.numCalled.get(0),
                    infers,
                    folded,
                );
            }
            const number = item.number;
            const passedAs = scope_.node(node).passedAs;
            // dmd can refuse the program for it, also when another one matches.
            const isUnknown = hasOthers && scope_.storageOf(node).isOut
                && template_.form == Template.Form.functionTemplate
                && !canBeOut(elaboration, type.get);
            if (isUnknown)
                scope_.notImplemented(node, choiceWithOut);
            const isGiven = number < arguments.numCalled.get(0);
            const argument = isGiven
                ? arguments.calledAt(
                    elaboration, number, infers && passedAs.isRef, folded,
                )
                : Called.init;
            const isRef = passedAs.isRefFor(argument.hasAddress);
            // With one function, a conversion with no answer is an error of the
            // call and not of the choice.
            if (isGiven && hasOthers) {
                if (folded.length && !infers) {
                    folding.uses(
                        argument,
                        number,
                        /*keepsPlace*/ false,
                        /*requiresPlace*/ false,
                    );
                    if (isRef && !argument.hasAddress)
                        return Matches.none.nullable;
                }
                const from = argument.type;
                const earlier = compared.length
                    ? compared[number]
                    : Compared.init;
                const match = earlier.get(
                    matchOfCalled(elaboration, argument, type.get, isRef),
                );
                // The enum that dmd finds in an argument can match in each way.
                if (match.isNull && (isRef || !argument.enum_.isNone))
                    scope_.notImplemented(node, dependsOnValue);
                const known =
                    match.get(matchIfItFits(elaboration, from, type.get));
                result.ofCall = min(result.ofCall, known);
                result.isRefused |= known == Match.none;
                result.dependsOnText |= known == Match.qualifies
                    && !argument.isRuntimeSlice && !argument.hasAddress
                    && isText(elaboration, from)
                    && from.unqualified == type.get.unqualified;
                // dmd compares such a type only to see if the function matches.
                if (types.isSequence) {
                    const isOwn = isSequence(parameters, parts.type);
                    if (known == Match.none && !isOwn)
                        return Matches.none.nullable;
                } else if (!parameters.areInFrom(firstDeduced, parts.type)) {
                    const isTemplate =
                        template_.form == Template.Form.functionTemplate;
                    const pattern = isTemplate
                        ? matchOfPattern(elaboration, from, type.get)
                        : known;
                    if (pattern == Match.none)
                        return Matches.none.nullable;
                    result.ofPattern = min(result.ofPattern, pattern);
                }
            }
            const reference =
                isRef ? Local.Reference.ref_ : Local.Reference.none;
            const local = Local(type.get, /*place*/ 0, reference);
            elaboration.addLocal(scope_, scope_.node(node).memberSlot, local);
        }
    }
    if (hasSequence)
        bindSequences(elaboration, scope_, index, firstLocal);
    // dmd compares two function templates without the default arguments of
    // their functions (`doHeaderInstantiation` in `templatesem.d`), so the call
    // then has too few arguments.
    if (hasDefault && template_.form == Template.Form.functionTemplate)
        result.ofCall = Match.none;
    return result.nullable;
}


// How well an argument of the type `from` matches the type `to` of a parameter
// of a function template, where `to` depends on no argument of the call.
// dmd chooses with this match first. It does not look at the qualifiers of a
// basic type, nor at a `ref` (`deduceType` in `templatesem.d`).
private Match matchOfPattern(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.typetable".Type from,
    in imported!"snakebite.frontends.rules.typetable".Type to,
) {
    import snakebite.frontends.rules.calls: matchOf;
    import snakebite.frontends.rules.typetable: TypeTable;

    const isSame = from.unqualified == to.unqualified;
    if (isSame && elaboration.valuesOf(from).isBasic)
        return Match.exact;
    const kind = elaboration.kindOf(from);
    const isOfOneKind = kind == elaboration.kindOf(to);
    if (kind == TypeTable.Kind.enum_ && !isOfOneKind) {
        const match =
            matchOfPattern(elaboration, elaboration.valuesOf(from), to);
        return match == Match.exact ? Match.converts : match;
    }
    const isOneArray = kind == TypeTable.Kind.staticArray && isOfOneKind
        && elaboration.lengthOf(from) == elaboration.lengthOf(to);
    const isInout = isOfOneKind && elaboration.hasInout(to)
        && (kind == TypeTable.Kind.pointer
            || kind == TypeTable.Kind.dynamicArray);
    if (isOneArray || isInout) {
        const match = matchOfPattern(
            elaboration,
            elaboration.nextOf(from),
            elaboration.nextOf(to),
        );
        if (match != Match.none)
            return match;
    }
    return matchOf(elaboration, from, to, /*isRef*/ false)
        .get(matchIfItFits(elaboration, from, to));
}


private bool isText(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.typetable".Type type,
) {
    import snakebite.frontends.rules.strings: isCharacter;
    import snakebite.frontends.rules.typetable: TypeTable;

    return elaboration.kindOf(type) == TypeTable.Kind.dynamicArray
        && elaboration.nextOf(type).isCharacter;
}


// How well a value of the type `from` can go to `to` when the types do not say
// if it does.
private Match matchIfItFits(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.typetable".Type from,
    in imported!"snakebite.frontends.rules.typetable".Type to,
) {
    const areNumbers = elaboration.valuesOf(from).isBasic
        && elaboration.valuesOf(to).isBasic;
    return areNumbers ? Match.possible : Match.possiblyQualifies;
}


// How well the value that the member `index` of a struct is called on matches
// its `this`, which becomes a local.
private Match matchedThis(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TemplateIndex index,
    in Arguments arguments,
) {
    import snakebite.frontends.rules.calls: matchOf;
    import snakebite.frontends.rules.constructors: isConstructor;
    import snakebite.frontends.rules.functions:
        declareThis, isThisRef, typeOfThis;
    import snakebite.frontends.syntax.representation: Qualifiers;

    const template_ = &scope_.template_(index);
    const type = typeOfThis(elaboration, scope_.instance);
    declareThis(elaboration, scope_, template_.thisSlot);
    if (!arguments.hasReceiver)
        return Match.exact;
    const receiver = arguments.receiver(elaboration).runtimeType;
    // A constructor gives the value its type, and another function takes a
    // value.
    const isGiven = isConstructor(scope_, index);
    // An `inout` constructor makes a value with any other qualifiers.
    const makesEach = isGiven
        && (template_.attributes.qualifiers & Qualifiers.inout_)
        && (template_.attributes.qualifiers & Qualifiers.shared_)
            == (receiver.qualifiers & Qualifiers.shared_);
    if (makesEach)
        return Match.exact;
    const from = isGiven ? type : receiver;
    const to = isGiven ? receiver : type;
    // Only the qualifiers of an object count: it can be of a derived class.
    const match = isThisRef(elaboration, type)
        ? matchOf(elaboration, from, to, /*isRef*/ true)
        : matchOf(
            elaboration,
            elaboration.qualified(type.unqualified, from.qualifiers),
            elaboration.qualified(type.unqualified, to.qualifiers),
            /*isRef*/ false,
        );
    if (match.isNull)
        scope_.notImplementedAt(
            scope_.positionOf(template_.calledWith),
            "a member function whose qualifier needs a conversion",
        );
    return isGiven && match.get != Match.none ? Match.exact : match.get;
}


// How the arguments of a call match the function template `index`, where the
// type of a parameter is not valid. dmd looks at the arguments one after the
// other. It does not reach the error when one of the first `numRead` arguments
// does not convert to a type that the first `numGiven` parameters of the
// template give.
private Nullable!Matches matchedBefore(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in TemplateIndex index,
    in Arguments arguments,
    in uint numGiven,
    in uint numRead,
    in bool infers,
    scope const(bool)[] folded,
) {
    import snakebite.frontends.rules.calls: matchOf;
    import snakebite.frontends.rules.parametertypes: parameterTypesAt;
    import snakebite.frontends.syntax.representation: ParameterParts;

    const scope_ = parameters.scope_;
    const template_ = &scope_.template_(index);
    // D reads the types of a function that is no template with its module.
    if (template_.form == Template.Form.function_)
        return Nullable!Matches.init;
    const firstDeduced =
        MemberSlot(min(numGiven, template_.numParameters));
    const numCompared = min(numRead, arguments.numCalled.get(0));
    uint numDone;
    foreach (node; scope_.calledWith(index)) {
        if (numDone >= numCompared)
            break;
        const typeNode = scope_.parts!ParameterParts(node).type;
        if (parameters.areInFrom(firstDeduced, typeNode)) {
            numDone += numDeduced(elaboration, parameters, typeNode);
            continue;
        }
        const types = parameterTypesAt(elaboration, scope_, typeNode);
        foreach (item; types.numbered(elaboration, numDone)) {
            if (item.type.isNull || item.number >= numCompared)
                return Nullable!Matches.init;
            const passedAs = scope_.node(node).passedAs;
            const argument = arguments.calledAt(
                elaboration, item.number, infers && passedAs.isRef, folded,
            );
            const match = matchOf(
                elaboration,
                argument.type,
                item.type.get,
                passedAs.isRefFor(argument.hasAddress),
            );
            if (match.isNull)
                scope_.notImplemented(node, dependsOnValue);
            if (match.get == Match.none)
                return Matches.none.nullable;
        }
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
    import snakebite.frontends.rules.parametertypes: parameterTypesAt;
    import snakebite.frontends.syntax.representation: ParameterParts;

    const scope_ = parameters.scope_;
    // `auto`: each argument can make it worse.
    auto result = Match.exact;
    uint numDone;
    foreach (node; scope_.calledWith(index)) {
        const parts = scope_.parts!ParameterParts(node);
        const isOpen = parameters.areOpenIn(elaboration, parts.type);
        const number = numDone;
        numDone += isOpen
            ? 1
            : parameterTypesAt(elaboration, scope_, parts.type).length;
        if (number < arguments.numCalled.get(0) || !isOpen)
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


// Whether the type at `node` of a parameter of a function is the parameter of
// the template that takes a sequence: D then has a parameter for each item.
private bool isSequence(in Parameters parameters, in NodeIndex node) @safe {
    import snakebite.frontends.rules.deduction:
        isLastSequence, withoutQualifiers;

    const type = withoutQualifiers(parameters.scope_, node).node;
    return isLastSequence(parameters, type);
}


// Stops when the type at `node` of a parameter of a function, which is a
// sequence, has qualifiers.
private void checkSequence(in Parameters parameters, in NodeIndex node) @safe {
    import snakebite.frontends.rules.deduction: withoutQualifiers;

    if (withoutQualifiers(parameters.scope_, node).node != node)
        parameters.scope_.notImplemented(
            node,
            "a sequence with qualifiers as the type of a parameter",
        );
}


// How many parameters the type at `node` of a parameter gives, which a call
// deduces.
private uint numDeduced(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
) {
    const scope_ = parameters.scope_;
    const item = scope_.node(node);
    if (item.kind != Node.Kind.slot)
        return 1;
    const meaning = elaboration.meaningIn(scope_, item.slotUse.slot);
    return meaning.isSequence
        ? cast(uint) elaboration.itemsOf(meaning).length
        : 1;
}


// How many arguments the parameters at `nodes`, which come after one that takes
// a sequence, need: those up to the first one with a default argument. A call
// deduces the slots from `firstDeduced` on. Null when a type is not valid.
private Nullable!uint numNeeded(Nodes, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in MemberSlot firstDeduced,
    Nodes nodes,
) {
    import snakebite.frontends.rules.parametertypes: parameterTypesAt;
    import snakebite.frontends.syntax.representation: ParameterParts;

    const scope_ = parameters.scope_;
    uint result;
    foreach (node; nodes) {
        const parts = scope_.parts!ParameterParts(node);
        if (!scope_.isAbsent(parts.default_))
            break;
        if (parameters.areInFrom(firstDeduced, parts.type)) {
            ++result;
            continue;
        }
        const types = parameterTypesAt(elaboration, scope_, parts.type);
        if (types.isInvalid)
            return Nullable!uint.init;
        result += types.length;
    }
    return result.nullable;
}


// The arguments of the call from `first` to `end` give the sequence that is the
// type of the parameter at `node` its items.
private void deduceSequence(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Arguments arguments,
    in uint first,
    in uint end,
    in bool infers,
    scope const(bool)[] folded,
) {
    import snakebite.frontends.rules.deduction: ofCopy;
    import snakebite.frontends.syntax.representation: ParameterParts;

    const scope_ = parameters.scope_;
    const passedAs = scope_.node(node).passedAs;
    const isOut = scope_.storageOf(node).isOut;
    const type = scope_.parts!ParameterParts(node).type;
    scope held = elaboration.startHolding;
    foreach (number; first .. end) {
        const argument = arguments.calledAt(
            elaboration, number, infers && passedAs.isRef, folded,
        );
        const isPlace = !isOut && passedAs.isRefFor(argument.hasAddress);
        const own = isPlace
            ? argument.type
            : ofCopy(elaboration, argument.type, scope_.node(type).kind);
        elaboration.hold(Meaning(own));
    }
    elaboration.bind(
        scope_,
        scope_.node(type).slotUse.slot,
        elaboration.ofSequence(elaboration.heldFrom(held.first)),
    );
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
    in CallFolding folding,
) {
    import snakebite.frontends.rules.parametertypes: parameterTypesAt;
    import snakebite.frontends.syntax.representation: ParameterParts;
    import std.algorithm.searching: any;

    const scope_ = elaboration.scopeOf(chosen);
    const instance = elaboration.instance(chosen);
    const template_ = scope_.template_(instance.template_);
    // `auto`: a range is no `const`.
    auto nodes = scope_.calledWith(instance.template_);
    AutoRefs result;
    if (!nodes.save.any!(node => scope_.node(node).passedAs.isAuto))
        return result;
    const infers = infersArguments(
        elaboration,
        elaboration.symbolOf(instance.symbol),
        template_,
        arguments.numArguments,
    );
    uint numDone;
    foreach (node; nodes) {
        const type = scope_.parts!ParameterParts(node).type;
        const types = parameterTypesAt(elaboration, scope_, type);
        foreach (item; types.numbered(elaboration, numDone)) {
            if (item.number == arguments.numCalled.get(0))
                return result;
            if (!scope_.node(node).passedAs.isAuto)
                continue;
            result.hasAny = true;
            const argument = arguments.calledAt(
                elaboration, item.number, infers, folding._folded,
            );
            if (!argument.hasAddress)
                continue;
            if (item.number >= Arguments.maxNumAny)
                scope_.notImplemented(node, "so many `auto ref` parameters");
            result.refs |= 1UL << item.number;
        }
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
    const match = matched(
        elaboration,
        taker,
        arguments,
        none,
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
                    moduleScope, integer, absent, functionType, parameterType:
                break;
            case parameter, boolean, break_, continue_, plainName, null_,
                    string_, dollar, obsoleteType, typeKeyword, templateRecord,
                    importedName, functionLiteral, attribute, fullImport,
                    message, foreachForm, missing, variable, uninitialized,
                    compound, expression, if_, while_, do_, for_, return_,
                    throw_,
                    comma, assign, conditional, andAnd, orOr, binary, unary,
                    not, prefixStep, postfixStep, cast_, call, addressOf,
                    dereference, dot, instance, arrayLiteral, typeof_, vector,
                    is_, traits, alias_, enumConstant, enumType, enumMember,
                    aggregate, bases, super_, new_, typeid_, field, template_,
                    templateParameter, aliasAssign, staticIf, staticForeach,
                    staticAssert, assert_, with_, namedArgument, floating_,
                    variableRecord, breakTo, continueTo, goto_, gotoDefault,
                    gotoCase, switch_, finalSwitch, case_, caseRange, default_,
                    label, foreach_, successor, staticVariable, lateName,
                    mixedPart, expansion, templateMixin, fileName, lineNumber,
                    scopeGuard, tryFinally:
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
