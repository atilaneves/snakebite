module snakebite.frontends.rules.calls;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.elaboration:
    CallArgument, Elaboration, Scope;
import snakebite.frontends.rules.functions: DeclaredFunction;
import snakebite.frontends.rules.layouts: canHoldAddress;
import snakebite.frontends.rules.meanings: FunctionIndex, Meaning;
import snakebite.frontends.rules.typeconversions: Match;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Access, Owner, Path, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Node, Qualifiers;
import std.typecons: nullable, Nullable;


// The value of the call at `node`.
//
// A literal of a struct is made at `wanted` if that is a place.
package Value callValue(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in CodeWriter.Destination wanted,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.literals: structLiteral;
    import snakebite.frontends.rules.typetable: isAggregate;

    const calleeNode = reading.firstChild(node);
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const firstCalled = elaboration.callArguments.length;
    const truncated = elaboration.startCallArguments;
    scope held = elaboration.startHolding;
    const firstHeld = held.first;

    if (reading.node(calleeNode).kind == Node.Kind.functionLiteral)
        return callOfLiteral(reading, node, calleeNode);
    // `auto`: an instance of a struct takes the place of the template.
    auto callee = calleeOf(reading, calleeNode);
    if (reading.isInvalid)
        return Value.init;
    // Not `auto`, which is `const` here: the arguments of a template that is no
    // function are not for the call.
    uint firstExplicit = firstHeld;
    if (reading.node(calleeNode).kind == Node.Kind.instance
            && !isFunctionTemplate(*elaboration, callee)) {
        callee = meaningOf(*elaboration, reading.source, calleeNode);
        firstExplicit = elaboration.numHeld;
        // The function in the template can take the rest of the arguments of
        // the template from the call.
        if (!callee.isValid)
            reading.notImplemented(node, callOfTemplate);
    }
    if (callee.isType && elaboration.kindOf(callee.type).isAggregate)
        return structLiteral(reading, node, calleeNode, callee.type, wanted);
    if (!readArguments(reading, node, calleeNode, callee, firstCalled))
        return Value.init;
    return callOf(reading, node, callee, firstExplicit, firstCalled);
}


private enum callOfTemplate = "a call of this template";


// Whether `callee` is a function or a template of one. True for what is no
// template.
package bool isFunctionTemplate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning callee,
) {
    if (!callee.isSymbol)
        return true;
    const symbol = elaboration.symbolOf(callee);
    return elaboration.scopeOf(symbol.module_)
        .template_(symbol.template_).isFunction;
}


// What the callee at `node` of a call means. Holds its arguments when it is a
// template with arguments.
private Meaning calleeOf(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.mixins: readPart;
    import snakebite.frontends.rules.entities: entityOf;
    import snakebite.frontends.rules.plainfunctions: areFunctions;
    import snakebite.frontends.rules.requests: holdArguments, holdRequest;

    const kind = reading.node(node).kind;
    if (kind == Node.Kind.dot)
        return calledMember(reading, node);
    if (kind == Node.Kind.instance) {
        const template_ = reading.firstChild(node);
        const callee = reading.node(template_).kind == Node.Kind.dot
            ? holdArguments(
                *reading.elaboration,
                reading.source,
                node,
                calledMember(reading, template_),
            )
            : holdRequest(*reading.elaboration, reading.source, node);
        // Such a function takes no arguments of a template.
        const isPlain =
            callee.isSymbol && areFunctions(*reading.elaboration, callee);
        return isPlain ? Meaning.invalid : callee;
    }
    if (kind == Node.Kind.mixedPart)
        return readPart!calleeOf(reading, node, Meaning.invalid);
    const entity = entityOf(reading, node);
    if (reading.isInvalid)
        return Meaning.invalid;
    if (entity.isValue)
        reading.notImplemented(node, "a call of a value");
    return entity.meaning;
}


// What the callee `a.b` at `node` means. When `a` is a value, it becomes the
// first argument of the call.
private Meaning calledMember(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.entities: receiverOf;

    const receiver = receiverOf(reading, node);
    if (!receiver.value.isNull)
        reading.elaboration.addCallArgument(CallArgument(
            receiver.value.get,
            reading.firstChild(node),
        ));
    return receiver.callee;
}


// Reads the arguments of the call at `node`, which come after the callee.
// The result of an instruction gets its place when the call is written.
// `Elaboration.callArguments` has the arguments of the call from `firstCalled`
// on.
private bool readArguments(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex calleeNode,
    in Meaning callee,
    in uint firstCalled,
) {
    import snakebite.frontends.rules.expressions: valueOperand;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    foreach (argument; reading.source.childrenAfter(node, calleeNode)) {
        foreach (i; firstCalled .. elaboration.callArguments.length)
            if (elaboration.callArguments[i].value.isShared)
                keepBefore(reading, callee, firstCalled, i, argument);
        const value =
            reading
            .readFolded(argument, () => valueOperand(reading, argument));
        if (reading.isInvalid)
            return false;
        if (value.isAddressUnknown)
            reading.notImplemented(argument, "this argument of a call");
        elaboration.addCallArgument(CallArgument(value, argument));
    }
    return true;
}


// Makes the argument `index` of a call of `callee`, whose arguments start at
// `firstCalled`, one that the code of the argument at `later` cannot change.
private void keepBefore(Reading)(
    ref Reading reading,
    in Meaning callee,
    in uint firstCalled,
    in uint index,
    in NodeIndex later,
) {
    import snakebite.frontends.rules.order: heldBefore, placedBefore;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const argument = elaboration.callArguments[index];
    const taken = takenBy(
        *elaboration,
        callee,
        index - firstCalled,
        argument.value,
    );
    final switch (taken) with (Taken) {
        case value:
            elaboration.callArguments[index].value =
                heldBefore(reading, argument.value, later);
            break;
        case place:
            elaboration.callArguments[index].value =
                placedBefore(reading, argument.value, later);
            break;
        case unknown: {
            if (!argument.kept.isNull)
                break;
            const kept = heldBefore(reading, argument.value, later);
            if (kept.isShared)
                break;
            // The function can take the address of what is not there.
            if (argument.value.access != Access.direct)
                reading.notImplemented(
                    argument.node,
                    "this argument before one that has an effect",
                );
            elaboration.callArguments[index].kept = kept;
            break;
        }
    }
}


// What a function takes of an argument: its value, or its place for a `ref`
// parameter and for a slice of a static array.
private enum Taken {
    value,
    place,
    // The rules know it only when they know the function.
    unknown,
}


// What a call of `callee` takes of `argument`, its argument `index`.
private Taken takenBy(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning callee,
    in uint index,
    in Value argument,
) {
    import std.range: dropExactly, walkLength;

    const isArray =
        elaboration.kindOf(argument.type) == TypeTable.Kind.staticArray;
    if (callee.isFunction) {
        const function_ = elaboration.functionAt(callee.function_);
        if (index >= function_.numParameters)
            return Taken.value;
        const parameter = elaboration.parametersOf(function_)[index];
        const isSliced = isArray && elaboration.kindOf(parameter.type)
            == TypeTable.Kind.dynamicArray;
        return parameter.isRef || isSliced ? Taken.place : Taken.value;
    }
    if (!callee.isSymbol)
        return Taken.unknown;
    const symbol = elaboration.symbolOf(callee);
    const scope_ = elaboration.scopeOf(symbol.module_);
    bool canBePlace;
    bool canBeValue;
    foreach (each; elaboration.overloadsOf(symbol)) {
        // `auto`: it loses the parameters before the one of the argument.
        auto parameters = scope_.calledWith(each);
        if (index >= parameters.save.walkLength)
            continue;
        const passedAs =
            scope_.node(parameters.dropExactly(index).front).passedAs;
        const isRef = passedAs.isRefFor(argument.hasAddress);
        canBePlace = canBePlace || isRef || isArray;
        canBeValue = canBeValue || !isRef;
    }
    if (canBePlace && canBeValue)
        return Taken.unknown;
    return canBePlace ? Taken.place : Taken.value;
}


// The value of a call with no parentheses at `node` of `callee`, which is a
// symbol or a function.
package Value callWithoutParentheses(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Meaning callee,
    in Nullable!Value receiver = Nullable!Value.init,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const firstCalled = elaboration.callArguments.length;
    const truncated = elaboration.startCallArguments;
    const numArguments = receiver.isNull ? 0 : 1;
    if (!receiver.isNull) {
        const argument = CallArgument(receiver.get, reading.firstChild(node));
        elaboration.addCallArgument(argument);
    }
    if (node == reading.target && !reading.assigned.isNone
            && canTakeMore(*elaboration, callee, numArguments)
            && takesAssigned(reading, node, callee, firstCalled))
        reading.notImplemented(node, "an assignment that calls a function");
    if (reading.isInvalid)
        return Value.init;
    return callOf(reading, node, callee, elaboration.numHeld, firstCalled);
}


// Whether a function that `callee` can mean has more than `numArguments`
// parameters.
private bool canTakeMore(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning callee,
    in uint numArguments,
) {
    import std.algorithm.searching: any;

    if (callee.isFunction) {
        const function_ = elaboration.functionAt(callee.function_);
        return function_.numParameters > numArguments;
    }
    if (!callee.isSymbol)
        return false;
    const symbol = elaboration.symbolOf(callee);
    const scope_ = elaboration.scopeOf(symbol.module_);
    return elaboration
        .overloadsOf(symbol)
        .any!(each => scope_.template_(each).numCalledWith > numArguments);
}


// Whether a function that `callee` means takes the value of the assignment to
// the expression at `node` as its last argument. `Elaboration.callArguments`
// has the other ones from `firstCalled` on.
private bool takesAssigned(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Meaning callee,
    in uint firstCalled,
) {
    import snakebite.frontends.rules.checking: checkingOf;
    import snakebite.frontends.rules.expressions: valueOperand;
    import snakebite.frontends.rules.requests: calledMeaning;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // The assignment reads the value again: only its type counts here.
    // `auto`: the rules change it.
    auto checking = checkingOf(*elaboration, reading.source);
    const value = valueOperand(checking, reading.assigned);
    if (checking.isInvalid) {
        reading.invalid;
        return false;
    }
    const truncated = elaboration.startCallArguments;
    elaboration.addCallArgument(CallArgument(value, reading.assigned));
    const called = callee.isFunction
        ? callee
        : calledMeaning(
            *elaboration,
            reading.source,
            node,
            callee,
            elaboration.numHeld,
            firstCalled,
        );
    if (!called.isFunction)
        return called.isValid;
    const function_ = elaboration.functionAt(called.function_);
    const numGiven = elaboration.callArguments.length - firstCalled;
    if (function_.numParameters < numGiven)
        return false;
    const actual = inoutOf(checking, node, function_, firstCalled);
    foreach (i; 0 .. numGiven) {
        const parameter = elaboration.parametersOf(function_)[i];
        const type = withActual(*elaboration, parameter.type, actual);
        const argument = elaboration.callArguments[firstCalled + i];
        passed(checking, argument, type, parameter.isRef);
    }
    return !checking.isInvalid;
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
    auto elaboration = reading.elaboration;
    if (callee.isType || callee.isSequence || callee.isValue)
        reading.notImplemented(node, "a call of this callee");
    if (callee.isFunction)
        return invoked(reading, node, callee.function_, firstCalled);
    if (!callee.isSymbol)
        return reading.invalid;
    if (!isFunctionTemplate(*elaboration, callee))
        reading.notImplemented(node, callOfTemplate);
    const called = calledMeaning(
        *elaboration,
        reading.source,
        node,
        callee,
        firstHeld,
        firstCalled,
    );
    return called.isValid
        ? invoked(reading, node, called.function_, firstCalled)
        : reading.invalid;
}


// The value of the call at `node` of the function `index`. The arguments are
// as for `callOf`.
private Value invoked(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in FunctionIndex index,
    in uint firstCalled,
) {
    import snakebite.frontends.rules.functions: isInferred;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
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
    const actual = inoutOf(reading, node, function_, firstCalled);
    foreach (i; numGiven .. function_.numParameters) {
        const default_ = defaultArgument(reading, node, function_, i);
        if (reading.isInvalid)
            return Value.init;
        elaboration.addCallArgument(default_);
    }

    const owners = passArguments(reading, function_, actual, firstCalled);
    if (reading.isInvalid)
        return Value.init;
    const canBePure = isInferred(*elaboration, index)
        || (function_.findings.isPure && function_.findings.isNothrow);
    if (canBePure)
        reading.addPureCall(node);
    else
        reading.addEffect;
    // dmd takes a call of a function in its own body as one that cannot throw.
    if (!function_.findings.isNothrow && index != reading.function_)
        reading.addThrow;

    const type = withActual(*elaboration, function_.returnType, actual);
    const place = writeCall(reading, index, type, firstCalled);
    if (type.isAny(BasicType.void_))
        return Value.init;
    if (function_.returnsPlace)
        return ofPlaceReturned(place, type, owners.isAnyOwn);
    // `auto`: it gets the owner of what it refers to.
    auto result = reading.lastResult(type);
    const canRefer = owners.isAnyOwn && !type.isBasic
        && canHoldAddress(*elaboration, type);
    if (canRefer)
        result.points = ownerOfResult(reading, index, owners);
    return result;
}


// Whose storage the result of the function `index` refers to, for D: a function
// can return the address of the argument of a `ref` parameter. D sees that in a
// `return` parameter and in the body of a function that it infers the
// attributes of. It permits the return of an argument with no `ref`.
private Owner ownerOfResult(Reading)(
    ref Reading reading,
    in FunctionIndex index,
    in PassedOwners passed,
) {
    import snakebite.frontends.rules.functions:
        DeclaredFunction, isInferred, readNow;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const instance = elaboration.functionAt(index).instance;
    const attributes = elaboration.templateOf(instance).attributes;
    const isMarked = attributes.hasMore || attributes.isReturn;
    const isInferring = isInferred(*elaboration, index);
    if (!isMarked && !isInferring)
        return Owner.other;
    // `@safe` code cannot return a slice of a `ref` parameter.
    if (passed.hasSliceOfCaller && reading.isWrittenSafe)
        return Owner.unknown;
    if (passed.byReference == Owner.other)
        return Owner.other;
    // This frontend does not know which parameter has the attribute.
    if (isMarked)
        return Owner.unknown;
    // D reads the body of such a function before the first call.
    readNow(*elaboration, index);
    const callee = elaboration.functionAt(index);
    if (callee.state == DeclaredFunction.State.inProgress)
        return Owner.unknown;
    return callee.findings.givesArgument
        ? passed.byReference
        : Owner.other;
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
    value.path = Path(Path.Kind.referent);
    return value;
}


// What `inout` in the types of `function_` stands for in the call at `node`,
// or null when no argument says it.
private Nullable!Qualifiers inoutOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in DeclaredFunction function_,
    in uint firstCalled,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    Nullable!Qualifiers result;
    foreach (i, argument; elaboration.callArguments.items[firstCalled .. $]) {
        const type = elaboration.parametersOf(function_)[i].type;
        // `null` says nothing of it.
        if (!elaboration.hasInout(type)
                || argument.value.type.isAny(BasicType.null_))
            continue;
        const actual = qualifiersFor(*elaboration, type, argument.value.type);
        if (!result.isNull && result.get != actual)
            reading.notImplemented(node, "a call with more than one `inout`");
        result = actual;
    }
    return result;
}


// `type` with `actual` for its `inout`.
private Type withActual(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in Nullable!Qualifiers actual,
) {
    return actual.isNull ? type : elaboration.withoutInout(type, actual.get);
}


// Whose storage the arguments of a call are in or refer to.
private struct PassedOwners {
    // Whether one is that of the function that has the call, or of its caller.
    private bool isAnyOwn;
    // The owner of the arguments of the `ref` parameters, when it is the same
    // one for all of them.
    private Owner byReference;
    // Whether another parameter gets the address of the argument of a `ref`
    // parameter.
    private bool hasSliceOfCaller;
    private bool _hasReference;

    @safe @nogc nothrow pure:

    // The argument of a `ref` parameter is `value`.
    private void addReference(in Value value) {
        const isSame = !_hasReference || byReference == value.owner;
        byReference = isSame ? value.owner : Owner.unknown;
        _hasReference = true;
        isAnyOwn = isAnyOwn || value.owner != Owner.other
            || value.points != Owner.other;
    }

    // The argument of another parameter is `value`, or a slice of it.
    private void addValue(in Value value, in bool isSlice) {
        const isOwn = isSlice && value.owner != Owner.other;
        isAnyOwn = isAnyOwn || isOwn || value.points != Owner.other;
        hasSliceOfCaller = hasSliceOfCaller || value.points == Owner.caller
            || (isOwn && value.owner == Owner.caller);
    }
}


// Makes each argument of the call the value that the parameter of `function_`
// gets.
private PassedOwners passArguments(Reading)(
    ref Reading reading,
    in DeclaredFunction function_,
    in Nullable!Qualifiers actual,
    in uint firstCalled,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    PassedOwners owners;
    foreach (i, parameter; elaboration.parametersOf(function_)) {
        const type = withActual(*elaboration, parameter.type, actual);
        const place = firstCalled + cast(uint) i;
        const argument = elaboration.callArguments[place];
        if (parameter.isRef)
            owners.addReference(argument.value);
        else if (argument.value.owner != Owner.other
                || argument.value.points != Owner.other) {
            // An array becomes a slice of itself for a parameter that is a
            // slice.
            const isSlice = argument.value.type != type
                && elaboration.kindOf(argument.value.type)
                    == TypeTable.Kind.staticArray;
            owners.addValue(argument.value, isSlice);
        }
        const value = passed(reading, argument, type, parameter.isRef);
        if (reading.isInvalid)
            return PassedOwners.init;
        elaboration.callArguments[place].value = value;
    }
    return owners;
}


// Writes the call of the function `index`, which returns `type`, with the
// values that `passArguments` made. Gives the place that the function returns,
// if it returns one.
private size_t writeCall(Reading)(
    ref Reading reading,
    in FunctionIndex index,
    in Type type,
    in uint firstCalled,
) {
    static if (!Reading.hasCode)
        return 0;
    else {
        import snakebite.backends.bytecode.vm: Arg, CallSite, discardResult;
        import snakebite.backends.bytecode.writer: inWindow;
        import snakebite.frontends.rules.arrays: ArrayTarget, storeArray;
        import snakebite.frontends.rules.types: factsOf;
        import snakebite.native.value: TypeFacts;

        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        const function_ = elaboration.functionAt(index);
        const isVoid = type.isAny(BasicType.void_);
        const valueFacts =
            isVoid ? BasicType.void_.factsOf : reading.factsOf(type);
        const returnsPlace = function_.returnsPlace && !isVoid;
        const facts = returnsPlace ? TypeFacts.pointer : valueFacts;
        const window = reading.windowOf(function_.frame, facts);
        // `auto`: the loop sets them.
        auto arguments = elaboration.arguments(function_.numParameters);
        foreach (i, parameter; elaboration.parametersOf(function_)) {
            const value =
                elaboration.callArguments.items[firstCalled + i].value;
            const operand = inWindow(window, parameter.offset);
            const width = reading.factsOf(parameter).size;
            if (parameter.isRef)
                reading.storeAddress(value, operand);
            else if (!parameter.type.isBasic
                    && elaboration.kindOf(parameter.type)
                        == TypeTable.Kind.staticArray)
                storeArray(
                    reading,
                    value,
                    elaboration.callArguments.items[firstCalled + i].node,
                    ArrayTarget(operand),
                );
            else
                reading.store(reading.settledForWindow(value), operand);
            arguments[i] = Arg(operand, parameter.offset, width);
        }
        // `auto`: the code that is written keeps it.
        auto site = CallSite.guest(function_.code, arguments, facts.size);
        if (!returnsPlace) {
            if (isVoid)
                reading.callInWindow(
                    site,
                    window,
                    discardResult,
                    index.value,
                );
            else
                reading.callInWindow(site, window, index.value);
            return 0;
        }
        const address = reading.reserveTemporary(facts);
        reading.callInWindow(site, window, address, index.value);
        return CodeWriter.placeBehind(address);
    }
}


// The default argument of the parameter `index` of `function_` for the call at
// `node`.
private CallArgument defaultArgument(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in DeclaredFunction function_,
    in uint index,
) {
    import snakebite.frontends.rules.functions: defaultValue;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const parameter = elaboration.parametersOf(function_)[index];
    const scope_ = elaboration.scopeOf(function_.instance);
    if (scope_.isAbsent(parameter.default_)) {
        reading.invalid;
        return CallArgument.init;
    }
    const value = defaultValue(*elaboration, scope_, parameter);
    if (value.isNull) {
        reading.invalid;
        return CallArgument.init;
    }
    if (!value.get.isConstant)
        scope_.notImplemented(
            parameter.default_,
            "a default argument that is known only when the program runs",
        );
    return CallArgument(value.get, node);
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
    auto elaboration = reading.elaboration;
    if (!demandBody(*elaboration, index))
        return false;
    // The body says what the type or the attributes of the function are.
    const saysAttributes =
        reading.needsAttributes && isInferred(*elaboration, index);
    const hasNoType = elaboration.functionAt(index).findings.returnType.isNull;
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
private Qualifiers qualifiersFor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type parameter,
    in Type argument,
) {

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


// The value that a parameter of `type` gets for `argument`. When `isRef`, the
// parameter gets the address of the place of that value.
private Value passed(Reading)(
    ref Reading reading,
    in CallArgument argument,
    in Type type,
    in bool isRef,
) {
    import snakebite.frontends.rules.expressions: implicitlyConverted;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (!isRef) {
        // A slice of an array sees the changes after it.
        const isSliced = elaboration.kindOf(type)
                == TypeTable.Kind.dynamicArray
            && elaboration.kindOf(argument.value.type)
                == TypeTable.Kind.staticArray;
        const value =
            isSliced ? argument.value : argument.kept.get(argument.value);
        return implicitlyConverted(reading, value, type, argument.node);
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
    // A variable with a constant cannot change, so a copy of it is as good.
    // `auto`: it is the same variable.
    auto place = Value.ofPlace(reading.placeOf(argument.value), type);
    place.isVariable = argument.value.isVariable;
    place.path = argument.value.path;
    return place;
}


// How well an argument of the type `from` goes to a parameter of the type
// `to`. Null when that depends on more than the types.
package Nullable!Match matchOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type from,
    in Type to,
    in bool isRef,
) {
    import snakebite.frontends.rules.strings: isCharacter;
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
    // `immutable`, also when it is an array that converts to a slice.
    const kind = elaboration.kindOf(from);
    const wanted = elaboration.kindOf(to);
    const isSliced = kind == TypeTable.Kind.staticArray
        && wanted == TypeTable.Kind.dynamicArray;
    // A string literal has the type that its use needs.
    const canBeText = kind == TypeTable.Kind.dynamicArray
        && elaboration.nextOf(from).isCharacter
        && (wanted == TypeTable.Kind.pointer
            || wanted == TypeTable.Kind.staticArray);
    const isCertain = match != Match.none
        || (kind != wanted && !isSliced && !canBeText);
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
    auto reading = Reading!(Lookup, NoCode)(&elaboration, scope_, NoCode.init);
    passed(reading, argument, parameter.type, parameter.isRef);
    return !reading.isInvalid;
}


// The value of the call at `node` of the function literal at `literal`.
private Value callOfLiteral(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex literal,
) {
    import snakebite.frontends.rules.functions:
        checkedLiteral, literalFunction;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const firstCalled = elaboration.callArguments.length;
    static if (Reading.hasCode) {
        // The literal of a function can use the variables of that function.
        if (!reading.function_.isNone)
            reading.notImplemented(literal, "a function literal that runs");
        const callee = literalFunction(*elaboration, reading.source, literal);
        if (!callee.isValid)
            return reading.invalid;
        return readArguments(reading, node, literal, callee, firstCalled)
            ? invoked(reading, node, callee.function_, firstCalled)
            : Value.init;
    }
    if (!readArguments(reading, node, literal, Meaning.init, firstCalled))
        return Value.init;
    const result = checkedLiteral(
        *elaboration,
        reading.source,
        literal,
        nullable(elaboration.callArguments.length - firstCalled),
    );
    if (result.isNull)
        return reading.invalid;
    const called = result.get;
    reading.findings.addCall(called.findings);
    reading.addPureCall(node);
    if (!called.findings.isNothrow)
        reading.addThrow;
    if (called.type.isAny(BasicType.void_))
        return Value.init;
    return called.returnsPlace
        ? ofPlaceReturned(/*place*/ 0, called.type, /*isOfOwn*/ true)
        : reading.lastResult(called.type);
}
