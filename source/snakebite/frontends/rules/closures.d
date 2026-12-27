module snakebite.frontends.rules.closures;


// The variables of a function that a function in it uses.
//
// A function that is in another one gets a context, a word that says where the
// variables of that one are. The rules write the code of the inner function
// before they know if the outer one has to keep its variables after it returns
// (`needsClosure` of `funcsem.d`). So a variable has one distance from the
// context in both cases: the one that it has from the start of the frame. At the
// end of the outer function, the rules find whether the context is the address
// of its frame or of memory of the garbage collector, and the writer changes the
// code of the outer function for that memory (`CodeWriter.moveToClosure`).
//
// When no function uses a variable of the outer one, dmd gives an inner
// function what the outer one has as its own: its context, its `this`, or null
// (`getEthis` of `toir.d`).
private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.elaboration: Elaboration, Local;
import snakebite.frontends.rules.evaluation: StoppedOperation;
import snakebite.frontends.rules.functions: DeclaredFunction;
import snakebite.frontends.rules.meanings:
    FunctionIndex, InstanceIndex, Meaning;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: FunctionAttributes;
import snakebite.native.value: TypeFacts;


// A use of what a function has in its frame, by a function in it.
package struct OuterUse {
    private FunctionIndex _user;
    private FunctionIndex _owner;
    // The storage in the frame of the owner, whose size is 0 when the user
    // only needs a function that the owner has: that is no use of a variable.
    private size_t _place;
    private size_t _size;
    // Whether something destroys the variable, or its storage is not in the
    // frame of the owner.
    private bool _staysInPlace;
    // Whether the owner gets it from its caller and only reads the address
    // that is there.
    private bool _isFixed;
    private bool _isGiven;

    private bool isOfVariable() const @safe @nogc nothrow pure {
        return _size != 0;
    }
}


// A call of a function in another one by a function that is not the one around
// it.
package struct SiblingCall {
    private FunctionIndex _callee;
    private FunctionIndex _caller;
}


// Where a function starts in the tables of the uses and the calls.
package struct UsesMark {
    private uint _numUses;
    private uint _numCalls;
}


package UsesMark markUses(Lookup)(ref const Elaboration!Lookup elaboration) {
    return UsesMark(
        elaboration.outerUses.length,
        elaboration.siblingCalls.length,
    );
}


// The function or the members of the struct that `instance` is directly in, or
// none. For D, a mixin and a template are not around what they have
// (`toParent2`).
package InstanceIndex scopeAround(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    return declaringScope(elaboration, elaboration.instance(instance).outer);
}


// The function or the members of the struct whose declarations are in
// `instance`, or none.
private InstanceIndex declaringScope(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex around = instance;
    for (; !around.isNone; around = elaboration.instance(around).outer) {
        const template_ = &elaboration.templateOf(around);
        const isMixin = template_.isMixedText
            || !elaboration.instance(around).mixin_.isNone;
        if (!isMixin && (template_.isFunction || template_.hasMembers))
            return around;
    }
    return around;
}


// Whether the function `instance` gets the context of the function that it is
// in (`isNested` of `func.d`).
package bool isNested(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    return isNestedIn(
        elaboration,
        elaboration.instance(instance).outer,
        elaboration.templateOf(instance).attributes,
    );
}


// As above, for a function that `outer` declares with these `attributes`.
private bool isNestedIn(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex outer,
    in FunctionAttributes attributes,
) {
    import snakebite.ffi.argumentplan: Linkage;

    // Most functions are directly in a module.
    if (outer.isNone)
        return false;
    const isOfD = attributes.linkage == Linkage.default_
        || attributes.linkage == Linkage.d;
    if (attributes.isStatic || !isOfD)
        return false;
    const around = declaringScope(elaboration, outer);
    return !around.isNone && elaboration.templateOf(around).isFunction;
}


// Whether `meaning` is a function that `isNested`. An instance with it as an
// argument is in the function around it too (`hasNestedArgs` of
// `templatesem.d`).
package bool isNestedFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    import snakebite.frontends.syntax.representation: Template;

    if (!meaning.isSymbol)
        return false;
    const symbol = elaboration.symbolOf(meaning);
    if (symbol.instance.isNone)
        return false;
    const scope_ = elaboration.scopeOf(symbol.module_);
    const template_ = &scope_.template_(symbol.template_);
    return template_.form == Template.Form.function_
        && isNestedIn(elaboration, symbol.instance, template_.attributes);
}


// Whether a function is around `instance`, also with a struct between them. dmd
// reads the body of such a function where it is declared.
package bool isInFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex around = elaboration.instance(instance).outer;
    for (; !around.isNone; around = elaboration.instance(around).outer)
        if (elaboration.templateOf(around).isFunction)
            return true;
    return false;
}


// Whether D makes the function `instance` pure because the one around it is
// declared so (`funcDeclarationSemantic` in `funcsem.d`): the function is in
// that one, or is of a struct whose values have a context for it.
package bool isPureFromOutside(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    import snakebite.frontends.rules.definitions: isInTemplate;
    import snakebite.frontends.rules.functions: attributesOf;
    import snakebite.frontends.syntax.representation: Template;

    // Most functions are directly in a module.
    if (elaboration.instance(instance).outer.isNone)
        return false;
    // The code around a literal says it, as for one that nothing runs.
    if (elaboration.templateOf(instance).form == Template.Form.literal)
        return elaboration.promises.isPure;
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex around = instance;
    do {
        if (elaboration.templateOf(around).attributes.isStatic)
            return false;
        around = scopeAround(elaboration, around);
    } while (!around.isNone && elaboration.templateOf(around).hasMembers);
    if (around.isNone || isInTemplate(elaboration, instance))
        return false;
    const result = elaboration.instance(around).result;
    // A rule reads such a function with the text of the literal around it.
    return result.isFunction
        ? attributesOf(elaboration, result.function_).isPure
        : elaboration.promises.isPure;
}


// The function that has the locals of `instance`: a mixin has none of its own.
private InstanceIndex functionOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    const template_ = &elaboration.templateOf(instance);
    const isOwn = template_.isFunction && !template_.isMixedText
        && elaboration.instance(instance).mixin_.isNone;
    return isOwn ? instance : scopeAround(elaboration, instance);
}


// Whether the code that is read has the frame of a function: an expression
// that nothing runs, or that runs while the program compiles, has none.
package bool hasFrame(Reading)(ref const Reading reading) {
    return !reading.function_.isNone;
}


// The function around `inner`, a function or none when it has no context or
// the values of its struct have none.
private InstanceIndex functionAround(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex inner,
) {
    const function_ = elaboration.functionAt(indexOf(elaboration, inner));
    if (!function_.hasThis)
        return function_.hasContext
            ? scopeAround(elaboration, inner)
            : InstanceIndex.init;
    const type = elaboration.parametersOf(function_)[0].type;
    return elaboration.aggregateOf(type).contextFunction;
}


private FunctionIndex indexOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    return elaboration.instance(instance).result.function_;
}


// Notes that the function of `reading` uses something that is directly in the
// function `owner`. False when it has no context that gets there: D refuses the
// use then (`getLevelAndCheck` of `funcsem.d`).
package bool reachesFunction(Reading)(
    ref Reading reading,
    in InstanceIndex owner,
    in NodeIndex node,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const start = elaboration.functionAt(reading.function_).instance;
    if (start == owner)
        return true;
    if (!hasPath(reading, start, owner, node)) {
        // dmd finds this one only when it makes the machine code
        // (`getEthis` of `toir.d`), so its frontend has no error to print.
        if (!isWithin(*elaboration, start, owner))
            reading.notImplemented(
                node,
                "a function in a function that an argument of a template gives",
            );
        return false;
    }
    const OuterUse use = {
        _user: reading.function_,
        _owner: indexOf(*elaboration, owner),
    };
    elaboration.outerUses.put(use);
    return true;
}


// Whether the source of `inner` is in `outer`.
private bool isWithin(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex inner,
    in InstanceIndex outer,
) {
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex around = inner;
    while (!around.isNone && around != outer)
        around = elaboration.instance(around).outer;
    return !around.isNone;
}


// Whether the contexts from the function `start` on get to the function
// `owner`. Each function between them has to give its own frame then.
private bool hasPath(Reading)(
    ref Reading reading,
    in InstanceIndex start,
    in InstanceIndex owner,
    in NodeIndex node,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex around = functionAround(*elaboration, start);
    while (!around.isNone && around != owner) {
        // A literal that nothing runs is no function.
        if (!elaboration.instance(around).result.isFunction)
            reading.notImplemented(
                node,
                "a function in a function literal that uses what is around it",
            );
        elaboration.functionAt(indexOf(*elaboration, around)).isPassed = true;
        around = functionAround(*elaboration, around);
    }
    return !around.isNone;
}


// Writes the context for something that is directly in the function `owner` to
// `target`. `reachesFunction` said that the function of `reading` gets there.
package void storeContext(Reading)(
    ref Reading reading,
    in InstanceIndex owner,
    in size_t target,
    in NodeIndex node,
) {
    const start =
        reading.elaboration.functionAt(reading.function_).instance;
    if (start == owner)
        return reading.loadFrameAddress(
            target,
            node.value,
            StoppedOperation.context,
        );
    reading.copyValue(target, contextOf(reading, owner), size_t.sizeof);
}


// The place of the word that says where the frame of `owner` is, for the
// function of `reading`, which is in it.
private size_t contextOf(Reading)(
    ref Reading reading,
    in InstanceIndex owner,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex inner = elaboration.functionAt(reading.function_).instance;
    // `auto`: as above.
    auto place = CodeWriter.firstWord;
    while (true) {
        const function_ =
            elaboration.functionAt(indexOf(*elaboration, inner));
        if (function_.hasThis) {
            const type = elaboration.parametersOf(function_)[0].type;
            // The layout says where the word is.
            reading.factsOf(type);
            place = CodeWriter.placeAfter(
                CodeWriter.placeBehind(inFrame(reading, place)),
                cast(size_t) elaboration.aggregateOf(type).contextOffset,
            );
        }
        inner = functionAround(*elaboration, inner);
        if (inner == owner)
            return place;
        place = CodeWriter.placeAfter(
            CodeWriter.placeBehind(inFrame(reading, place)),
            CodeWriter.firstWord,
        );
    }
}


// A frame slot with the word at `place`.
private size_t inFrame(Reading)(ref Reading reading, in size_t place) {
    if (CodeWriter.isInFrame(place))
        return place;
    const slot = reading.reserveTemporary(TypeFacts.pointer);
    reading.copyValue(slot, place, size_t.sizeof);
    return slot;
}


// Notes that the function of `reading` uses `local`, a variable of a function
// around it. False when D refuses it.
package bool usesOuter(Reading)(
    ref Reading reading,
    in Local local,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.lifetimes: hasLifetime;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const owner = functionOf(*elaboration, local.function_);
    if (!elaboration.instance(owner).result.isFunction)
        reading.notImplemented(
            node,
            "a function in a function literal that uses a variable of it",
        );
    if (!reachesFunction(reading, owner, node))
        return false;
    const index = indexOf(*elaboration, owner);
    const function_ = elaboration.functionAt(index);
    const isInFrame = CodeWriter.isInFrame(local.place);
    const hasAddress = local.isRef || !isInFrame;
    const place =
        isInFrame ? local.place : CodeWriter.pointerSlotOf(local.place);
    const isGiven = place < function_.frame.size;
    // `reachesFunction` put it there.
    auto use = &elaboration.outerUses.items[$ - 1];
    use._place = place;
    use._size = hasAddress
        ? size_t.sizeof
        : reading.factsOf(local.type).size;
    // An empty struct has an address too.
    if (use._size == 0)
        use._size = 1;
    use._staysInPlace = !isInFrame
        || (!local.isRef && hasLifetime(reading, local.type));
    use._isFixed = isGiven && hasAddress;
    use._isGiven = isGiven;
    return !isRefusedThere(reading, owner, node);
}


// Whether a function from the one of `reading` out to `owner` cannot use what
// `owner` has because of its qualifiers (`checkPurity` in `expressionsem.d`).
private bool isRefusedThere(Reading)(
    ref Reading reading,
    in InstanceIndex owner,
    in NodeIndex node,
) {
    import snakebite.frontends.syntax.representation: Qualifiers;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex inner = elaboration.functionAt(reading.function_).instance;
    for (; inner != owner; inner = functionAround(*elaboration, inner)) {
        const qualifiers =
            elaboration.templateOf(inner).attributes.qualifiers;
        const isOther = (qualifiers & ~Qualifiers.immutable_) != 0
            && !elaboration.functionAt(indexOf(*elaboration, inner)).hasThis;
        if (isOther || (qualifiers & Qualifiers.shared_))
            reading.notImplemented(
                node,
                "a variable around a function with this qualifier",
            );
        if (qualifiers & Qualifiers.immutable_)
            return true;
    }
    return false;
}


// The place of `local`, for which `usesOuter` is true.
package size_t placeOfOuter(Reading)(
    ref Reading reading,
    in Local local,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.evaluation: stopNext;

    static if (!Reading.hasCode)
        return 0;
    else {
        const owner =
            functionOf(*reading.elaboration, local.function_);
        stopNext(reading, node, StoppedOperation.context);
        const frame = CodeWriter
            .placeBehind(inFrame(reading, contextOf(reading, owner)));
        if (!CodeWriter.isInFrame(local.place)) {
            const slot = CodeWriter.pointerSlotOf(local.place);
            return CodeWriter.withPointerIn(
                local.place,
                inFrame(reading, CodeWriter.placeAfter(frame, slot)),
            );
        }
        const place = CodeWriter.placeAfter(frame, local.place);
        return local.isRef
            ? CodeWriter.placeBehind(inFrame(reading, place))
            : place;
    }
}


// Notes that the function of `reading` calls the function `callee`, which gets
// a context. False when D refuses the call (`checkNestedReference` in
// `expressionsem.d`).
package bool reachesCallee(Reading)(
    ref Reading reading,
    in FunctionIndex callee,
    in NodeIndex node,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const caller = elaboration.functionAt(reading.function_).instance;
    const owner =
        scopeAround(*elaboration, elaboration.functionAt(callee).instance);
    if (owner == caller)
        return true;
    if (callee != reading.function_)
        elaboration.siblingCalls.put(SiblingCall(callee, reading.function_));
    return reachesFunction(reading, owner, node);
}


// Finds how the functions in the function of `reading` get its variables, at the
// end of its body. `start` is from the start of the body.
package void settleClosure(Reading)(ref Reading reading, in UsesMark start) {
    import snakebite.backends.bytecode.writer: ClosureVariable;
    import snakebite.frontends.rules.functions: Finding;
    import std.algorithm.searching: any;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const index = reading.function_;
    const function_ = elaboration.functionAt(index);
    // Not `auto`: they are only to read.
    const uses = elaboration.outerUses.items[start._numUses .. $];
    // `auto`: a search is not `const`.
    auto calls = elaboration.siblingCalls.items[start._numCalls .. $];
    bool canStay(in OuterUse use) {
        return use._user != index
            && staysAfter(*elaboration, use._user, function_.instance, calls);
    }
    const isUsed =
        uses.any!(use => use._owner == index && use.isOfVariable);
    // dmd says that the function allocates.
    const isClosure = isUsed
        && uses.any!(use => use._owner == index && use.isOfVariable
            && canStay(use));
    if (isClosure) {
        if (reading.promises.isNogc)
            reading.invalid;
        reading.findings.nogc = Finding.broken;
    }
    const isInMemory = isClosure
        || (function_.isPassed && uses.any!canStay);
    if (isInMemory) {
        ClosureVariable[] variables;
        if (function_.hasThis || function_.hasContext)
            variables ~= ClosureVariable(
                CodeWriter.firstWord,
                size_t.sizeof,
                isGiven: true,
                isFixed: true,
            );
        const node =
            elaboration.templateOf(function_.instance).calledWith;
        foreach (use; uses) {
            if (use._owner != index || !use.isOfVariable)
                continue;
            if (use._staysInPlace)
                reading.notImplemented(
                    node,
                    "a closure with a variable that has a destructor, that"
                        ~ " the function returns, or that its caller has",
                );
            const variable = ClosureVariable(
                use._place,
                use._size,
                use._isGiven,
                use._isFixed,
            );
            if (!variables.any!(each => each.place == variable.place))
                variables ~= variable;
        }
        reading.moveToClosure(
            variables,
            node.value,
            StoppedOperation.context,
        );
    } else if (!isUsed && !function_.isPassed)
        reading.settleFrameAddresses(
            function_.hasThis || function_.hasContext,
        );
    dropUses(*elaboration, index, start);
}


// Whether the function `user`, which is in the function `outer`, can run after
// `outer` returns (`needsClosure` of `funcsem.d`). It is so for a function of a
// struct, for one whose address the program takes, for one in such a function,
// and for one that such a function calls.
private bool staysAfter(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex user,
    in InstanceIndex outer,
    in SiblingCall[] calls,
) {
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex each = elaboration.functionAt(user).instance;
    for (; !each.isNone && each != outer;
            each = scopeAround(elaboration, each)) {
        if (elaboration.templateOf(each).hasMembers)
            continue;
        const index = indexOf(elaboration, each);
        if (elaboration.functionAt(index).canLeave
                || hasLeavingCaller(elaboration, index, outer, calls))
            return true;
    }
    return false;
}


// As above, for the functions that call `callee`, those that call them, and so
// on (`checkEscapingSiblings` of `funcsem.d`). dmd does not look for a function
// of a struct around a caller.
private bool hasLeavingCaller(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex callee,
    in InstanceIndex outer,
    in SiblingCall[] calls,
) {
    import std.algorithm.searching: canFind;

    // Each function comes one time.
    FunctionIndex[] found = [callee];
    for (size_t i; i < found.length; ++i)
        foreach (call; calls) {
            if (call._callee != found[i] || found.canFind(call._caller))
                continue;
            const caller = elaboration.functionAt(call._caller);
            if (caller.canLeave)
                return true;
            // Not `auto`, which is `const` here: it goes out.
            InstanceIndex each = scopeAround(elaboration, caller.instance);
            for (; !each.isNone && each != outer;
                    each = scopeAround(elaboration, each)) {
                const isTaken = elaboration.templateOf(each).isFunction
                    && elaboration.functionAt(indexOf(elaboration, each))
                        .numAddresses != 0;
                if (isTaken)
                    return true;
            }
            found ~= call._caller;
        }
    return false;
}


// Takes back what only the function `index` needs. What a function around it
// has stays, and so do the calls.
private void dropUses(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
    in UsesMark start,
) {
    const instance = elaboration.functionAt(index).instance;
    if (!isInFunction(elaboration, instance)) {
        elaboration.outerUses.truncate(start._numUses);
        elaboration.siblingCalls.truncate(start._numCalls);
        return;
    }
    uint numKept = start._numUses;
    foreach (i; start._numUses .. elaboration.outerUses.length) {
        const use = elaboration.outerUses[i];
        if (use._owner != index)
            elaboration.outerUses[numKept++] = use;
    }
    elaboration.outerUses.truncate(numKept);
}
