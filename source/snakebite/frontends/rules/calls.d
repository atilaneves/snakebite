module snakebite.frontends.rules.calls;


private:


import snakebite.frontends.rules.elaboration:
    CallArgument, Elaboration, Scope;
import snakebite.frontends.rules.functions: DeclaredFunction;
import snakebite.frontends.rules.meanings: FunctionIndex, Meaning;
import snakebite.frontends.rules.typeconversions: Match;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: Owner, Value;
import snakebite.frontends.syntax.numbers: NameIndex, NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Node;
import std.typecons: nullable, Nullable;


// The value of the call at `node`.
package Value callValue(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.members: Entity, entityOf, receiverOf;
    import snakebite.frontends.rules.requests: holdArguments, holdRequest;

    const calleeNode = reading.firstChild(node);
    const kind = reading.node(calleeNode).kind;
    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const firstCalled = elaboration.callArguments.length;
    scope(exit) elaboration.callArguments.truncate(firstCalled);
    const firstHeld = elaboration.numHeld;
    scope(exit) elaboration.releaseFrom(firstHeld);

    if (kind == Node.Kind.functionLiteral)
        return callOfLiteral(reading, node, calleeNode);
    Meaning callee;
    if (kind == Node.Kind.dot) {
        const receiver = receiverOf(reading, calleeNode);
        if (!receiver.value.isNull)
            elaboration.callArguments.put(
                CallArgument(receiver.value.get, calleeNode),
            );
        callee = receiver.callee;
    } else if (kind == Node.Kind.instance) {
        const templateNode = reading.firstChild(calleeNode);
        if (reading.node(templateNode).kind == Node.Kind.dot) {
            const receiver = receiverOf(reading, templateNode);
            if (!receiver.value.isNull)
                elaboration.callArguments.put(
                    CallArgument(receiver.value.get, templateNode),
                );
            callee = holdArguments(
                *elaboration,
                reading.source,
                calleeNode,
                receiver.callee,
            );
        } else
            callee = holdRequest(*elaboration, reading.source, calleeNode);
    }
    else {
        const entity = entityOf(reading, calleeNode);
        if (reading.isInvalid)
            return Value.init;
        if (entity.isValue)
            reading.notImplemented(node, "a call of a value");
        callee = entity.meaning;
    }
    if (!readArguments(reading, node, calleeNode, firstCalled))
        return Value.init;
    return callOf(reading, node, callee, firstHeld, firstCalled);
}


// Reads the arguments of the call at `node`, which come after the callee.
// Their values stay in their place while more code is written.
// `Elaboration.callArguments` has the arguments of the call from `firstCalled`
// on.
private bool readArguments(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex calleeNode,
    in uint firstCalled,
) {
    import snakebite.frontends.rules.expressions: anyOperand;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    foreach (argument; reading.source.childrenAfter(node, calleeNode)) {
        // D evaluates the arguments from left to right.
        if (reading.node(argument).assigns)
            foreach (i; firstCalled .. elaboration.callArguments.length) {
                // `auto`: it gets the value from before the change.
                auto before = &elaboration.callArguments[i];
                if (before.value.isShared && before.kept.isNull)
                    before.kept = reading.owned(before.value);
            }
        const value = reading.settled(anyOperand(reading, argument));
        if (reading.isInvalid)
            return false;
        if (value.isAddressUnknown)
            reading.notImplemented(argument, "this argument of a call");
        elaboration.callArguments.put(CallArgument(value, argument));
    }
    return true;
}


// The value of a call with no parentheses at `node` of `callee`, which is a
// symbol or a function.
package Value callWithout(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Meaning callee,
    in Nullable!Value receiver = Nullable!Value.init,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const firstCalled = elaboration.callArguments.length;
    scope(exit) elaboration.callArguments.truncate(firstCalled);
    const numArguments = receiver.isNull ? 0 : 1;
    if (!receiver.isNull)
        elaboration.callArguments.put(CallArgument(receiver.get, node));
    if (node == reading.target
            && canTakeMore(*elaboration, callee, numArguments))
        reading.notImplemented(node, "an assignment that calls a function");
    return callOf(reading, node, callee, elaboration.numHeld, firstCalled);
}


// Whether a function that `callee` can mean has more than `numArguments`
// parameters.
private bool canTakeMore(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning callee,
    in uint numArguments,
) {
    import snakebite.frontends.syntax.numbers: TemplateIndex;

    if (callee.isFunction) {
        const function_ = elaboration.functionAt(callee.function_);
        return function_.numParameters > numArguments;
    }
    if (!callee.isSymbol)
        return false;
    const symbol = elaboration.symbolOf(callee);
    const scope_ = elaboration.scopeOf(symbol.module_);
    // Not `auto`, which is `const` here: it goes to each overload.
    TemplateIndex each = symbol.template_;
    for (; !each.isNone; each = scope_.template_(each).nextOverload)
        if (scope_.template_(each).numCalledWith > numArguments)
            return true;
    return false;
}


// The value of the call at `node` of `callee` with the arguments that
// `Elaboration.callArguments` has from `firstCalled` on, and with the
// arguments for the template that are held from `firstHeld` on.
private Value callOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Meaning callee,
    in uint firstHeld,
    in uint firstCalled,
) {
    import snakebite.frontends.rules.requests: calledMeaning;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    if (callee.isType || callee.isSequence || callee.isValue)
        reading.notImplemented(node, "a call of this callee");
    if (callee.isFunction)
        return invoked(reading, node, callee.function_, firstCalled);
    if (!callee.isSymbol)
        return reading.invalid;
    const called = calledMeaning(
        *elaboration,
        reading.source,
        node,
        callee,
        firstHeld,
        firstCalled,
    );
    if (called.isValid && !called.isFunction)
        reading.notImplemented(node, "a call of this template");
    return called.isValid
        ? invoked(reading, node, called.function_, firstCalled)
        : reading.invalid;
}


private Value invoked(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in FunctionIndex index,
    in uint firstCalled,
) {
    import snakebite.backends.bytecode.vm: discardResult;
    import snakebite.backends.bytecode.writer: CodeWriter, inWindow;
    import snakebite.frontends.rules.functions: isInferred;
    import snakebite.frontends.syntax.representation: Qualifiers;
    import snakebite.native.value: TypeFacts;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    if (!isReady(reading, node, index))
        return reading.invalid;
    const function_ = elaboration.functionAt(index);
    const numGiven = elaboration.callArguments.length - firstCalled;
    if (function_.numParameters < numGiven)
        return reading.invalid;
    static if (Reading.hasCode) {
        const template_ = elaboration.templateOf(function_.instance);
        if (!function_.notRunnable.isNone || template_.block.isNone)
            reading.notImplemented(
                node,
                "a call of a function that cannot run",
            );
    }
    foreach (i; numGiven .. function_.numParameters) {
        const default_ =
            defaultArgument(reading, node, function_, i);
        if (reading.isInvalid)
            return Value.init;
        elaboration.callArguments.put(default_);
    }

    // What an `inout` in the types of the function stands for.
    auto actual = Qualifiers.none;
    bool hasActual;
    foreach (i; 0 .. numGiven) {
        const own = elaboration.parameters[function_.firstParameter + i].type;
        if (!elaboration.hasInout(own))
            continue;
        const other = qualifiersFor(
            *elaboration,
            own,
            elaboration.callArguments[firstCalled + i].value.type,
        );
        if (hasActual && other != actual)
            reading.notImplemented(node, "a call with more than one `inout`");
        actual = other;
        hasActual = true;
    }

    const returned = hasActual
        ? elaboration.withoutInout(function_.returnType, actual)
        : function_.returnType;
    const isVoid = returned.isAny(BasicType.void_);
    const ofVoid = BasicType.void_.ofBasic;
    const resultFacts = function_.returnsPlace && !isVoid
        ? TypeFacts.pointer
        : (isVoid ? ofVoid : reading.factsOf(returned));
    bool isOfOwn;
    foreach (i; 0 .. function_.numParameters) {
        const parameter =
            elaboration.parameters[function_.firstParameter + i];
        const type = hasActual
            ? elaboration.withoutInout(parameter.type, actual)
            : parameter.type;
        // `auto`: it gets its value for the parameter.
        auto argument = elaboration.callArguments[firstCalled + i];
        // An array becomes a slice of itself for a parameter that is a slice.
        const isOwn = argument.value.owner != Owner.other
            && (parameter.isRef || argument.value.type != type);
        isOfOwn =
            isOfOwn || isOwn || argument.value.points != Owner.other;
        argument.value = passed(reading, argument, type, parameter.isRef);
        if (reading.isInvalid)
            return Value.init;
        elaboration.callArguments[firstCalled + i] = argument;
    }
    const canBePure = isInferred(*elaboration, index)
        || (function_.findings.isPure && function_.findings.isNothrow);
    if (canBePure)
        reading.addPureCall(node);
    else
        reading.addEffect;

    static if (Reading.hasCode) {
        import snakebite.backends.bytecode.vm: Arg, CallSite;

        const window = reading.windowOf(function_.frame, resultFacts);
        // `auto`: the loop sets them.
        auto arguments = elaboration.arguments(function_.numParameters);
        foreach (i; 0 .. function_.numParameters) {
            const parameter =
                elaboration.parameters[function_.firstParameter + i];
            const value = elaboration.callArguments[firstCalled + i].value;
            const place = inWindow(window, parameter.offset);
            reading.store(value, place);
            arguments[i] = Arg(
                place,
                parameter.offset,
                reading.factsOf(value.type).size,
            );
        }
        // `auto`: the code that is written keeps it.
        auto site =
            CallSite.guest(function_.code, arguments, resultFacts.size);
        if (isVoid)
            reading.callInWindow(site, window, discardResult);
        else if (function_.returnsPlace) {
            const address = reading.reserveTemporary(resultFacts);
            reading.callInWindow(site, window, address);
            return ofPlaceReturned(
                CodeWriter.placeBehind(address),
                returned,
                isOfOwn,
            );
        } else
            reading.callInWindow(site, window);
    }
    if (isVoid)
        return Value.init;
    return function_.returnsPlace
        ? ofPlaceReturned(/*place*/ 0, returned, isOfOwn)
        : Value.ofResult(returned);
}


// What a function that returns `ref` gives. `isOfOwn` says that the place can
// be one of a variable of the function that has the call.
private Value ofPlaceReturned(
    in size_t place,
    in Type type,
    in bool isOfOwn,
) @safe @nogc nothrow pure {
    // `auto`: it gets the owner.
    auto value = Value.ofStorage(place, type);
    value.owner = isOfOwn ? Owner.unknown : Owner.other;
    return value;
}


private imported!"snakebite.native.value".TypeFacts ofBasic(in BasicType type)
    @safe @nogc nothrow pure
{
    import snakebite.frontends.rules.types: factsOf;

    return type.factsOf;
}


// The default argument of the parameter `index` of `function_` for the call at
// `node`.
private CallArgument defaultArgument(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in DeclaredFunction function_,
    in uint index,
) {
    import snakebite.frontends.rules.checking: knownValue;
    import snakebite.frontends.rules.compiletime: meaningOf;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const parameter =
        elaboration.parameters[function_.firstParameter + index];
    const scope_ = elaboration.scopeOf(function_.instance);
    if (scope_.isAbsent(parameter.default_)) {
        reading.invalid;
        return CallArgument.init;
    }
    if (parameter.isRef)
        scope_.notImplemented(parameter.default_, "a default of a `ref`");
    const meaning = meaningOf(*elaboration, scope_, parameter.default_);
    const value =
        knownValue(*elaboration, scope_, meaning, parameter.default_);
    if (!value.isUsable)
        reading.invalid;
    return CallArgument(value, node);
}


// Demands the body of the function. False when it is not valid.
private bool isReady(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in FunctionIndex index,
) {
    import snakebite.frontends.rules.functions:
        demandBody, isInferred, readNow;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    if (!demandBody(*elaboration, index))
        return false;
    // The body says what the type or the attributes of the function are.
    const saysAttributes =
        reading.needsAttributes && isInferred(*elaboration, index);
    const hasNoType =
        elaboration.functionAt(index).findings.returnType.isNull;
    if (saysAttributes || hasNoType) {
        if (!readNow(*elaboration, index))
            return false;
        const isInProgress = elaboration.functionAt(index).state
            == DeclaredFunction.State.inProgress;
        if (isInProgress && (hasNoType || reading.promises.hasPromise))
            reading.notImplemented(
                node,
                "a call of a function in itself that needs its body",
            );
    }
    reading.findings.addCall(elaboration.functionAt(index).findings);
    return true;
}


// The qualifiers that `inout` in the type `parameter` stands for when the
// argument has the type `argument`.
private imported!"snakebite.frontends.syntax.representation".Qualifiers
qualifiersFor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type parameter,
    in Type argument,
) {
    import snakebite.frontends.rules.typetable: TypeTable;
    import snakebite.frontends.syntax.representation: Qualifiers;

    if (parameter.qualifiers & Qualifiers.inout_)
        return argument.qualifiers;
    const kind = elaboration.kindOf(argument);
    const hasNext = kind == TypeTable.Kind.pointer
        || kind == TypeTable.Kind.dynamicArray
        || kind == TypeTable.Kind.staticArray;
    return hasNext
        ? qualifiersFor(
            elaboration,
            elaboration.nextOf(parameter),
            elaboration.nextOf(argument),
        )
        : Qualifiers.none;
}


// The value that a parameter of `type` gets for `argument`: the address of the
// argument when `isRef`.
private Value passed(Reading)(
    ref Reading reading,
    in CallArgument argument,
    in Type type,
    in bool isRef,
) {
    import snakebite.frontends.rules.expressions: implicitlyConverted;
    import snakebite.frontends.rules.typetable: TypeTable;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    if (!isRef) {
        // A slice of an array sees the changes after it.
        const isSliced = elaboration.kindOf(type)
                == TypeTable.Kind.dynamicArray
            && elaboration.kindOf(argument.value.type)
                == TypeTable.Kind.staticArray;
        const value =
            isSliced ? argument.value : argument.kept.get(argument.value);
        return reading.settled(
            implicitlyConverted(reading, value, type, argument.node),
        );
    }
    const match =
        matchOf(*elaboration, argument.value.type, type, /*isRef*/ true);
    if (match.isNull)
        reading.notImplemented(
            argument.node,
            "an argument of a `ref` parameter that has another type",
        );
    if (!argument.value.hasAddress || match.get == Match.none)
        return reading.invalid;
    const pointer = elaboration.pointerTo(type);
    const address = reading.temporary(pointer);
    // A variable with a constant cannot change, so a copy of it is as good.
    reading.loadAddress(address, reading.placeOf(argument.value));
    return Value.ofPlace(address, pointer);
}


// How well an argument of the type `from` goes to a parameter of the type
// `to`. Null when that depends on more than the types.
package Nullable!Match matchOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type from,
    in Type to,
    in bool isRef,
) {
    import snakebite.frontends.rules.typeconversions: conversionOf;

    import std.algorithm.comparison: min;

    if (from == to)
        return Match.exact.nullable;
    if (elaboration.hasInout(to) && !elaboration.hasInout(from)) {
        // What `inout` stands for makes the qualifiers equal.
        const actual = elaboration
            .withoutInout(to, qualifiersFor(elaboration, to, from));
        const match = matchOf(elaboration, from, actual, isRef);
        return match.isNull
            ? Nullable!Match.init
            : Nullable!Match(min(match.get, Match.qualifies));
    }
    const match = conversionOf(elaboration, from, to);
    if (isRef) {
        // Another type but for the qualifiers has another storage.
        return match < Match.qualifies
            ? Match.none.nullable
            : Nullable!Match.init;
    }
    // A value can fit in a narrower type, and a new value can become
    // `immutable`.
    const isCertain = match != Match.none
        || elaboration.kindOf(from) != elaboration.kindOf(to);
    return isCertain ? Nullable!Match(match) : Nullable!Match.init;
}


// Whether the parameter of a function literal takes the argument.
package bool takesArgument(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in DeclaredFunction.Parameter parameter,
    in CallArgument argument,
) {
    import snakebite.frontends.rules.nocode: NoCode;
    import snakebite.frontends.rules.reading: Reading;

    // `auto`: the rules change it.
    auto reading =
        Reading!(Lookup, NoCode)(&elaboration, scope_, NoCode.init);
    passed(reading, argument, parameter.type, parameter.isRef);
    return !reading.isInvalid;
}


// The value of the call at `node` of the function literal at `literal`.
private Value callOfLiteral(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex literal,
) {
    import snakebite.frontends.rules.functions: checkedLiteral;

    if (Reading.hasCode)
        reading.notImplemented(literal, "a function literal that runs");
    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const firstCalled = elaboration.callArguments.length;
    if (!readArguments(reading, node, literal, firstCalled))
        return Value.init;
    const result = checkedLiteral(
        *elaboration,
        reading.source,
        literal,
        nullable(elaboration.callArguments.length - firstCalled),
    );
    if (!result.isValid)
        return reading.invalid;
    reading.addPureCall(node);
    if (result.type.isAny(BasicType.void_))
        return Value.init;
    return result.returnsPlace
        ? ofPlaceReturned(/*place*/ 0, result.type, /*isOfOwn*/ true)
        : Value.ofResult(result.type);
}
