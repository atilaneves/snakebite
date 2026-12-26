module snakebite.frontends.rules.requests;


private:


import snakebite.frontends.rules.elaboration:
    Elaboration, orderOfAnalysis, Scope;
import snakebite.frontends.rules.instances: Instance, RequestIndex;
import snakebite.frontends.rules.meanings:
    InstanceIndex, Meaning, Symbol, TypedValue;
import snakebite.frontends.rules.overloads: Arguments, HasReceiver;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.numbers:
    MemberSlot, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    isIntegerOrVoid, Node, ParameterParts, Qualifiers, Template,
    TemplateParameterParts;
import std.typecons: Nullable;


// What the template with arguments at `node` means. The search for an instance
// comes before the choice of a template: the same arguments choose the same
// one each time.
package Meaning instanceMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const symbol = templateAt(elaboration, scope_, scope_.firstChild(node));
    return instanceMeaning(elaboration, scope_, node, symbol);
}


// As above, when `template_` is what the source before the arguments means.
package Meaning instanceMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning template_,
) {
    import snakebite.frontends.rules.functions: demandBody;

    scope held = elaboration.startHolding;
    const first = held.first;
    const symbol = holdArguments(elaboration, scope_, node, template_);
    if (!symbol.isValid)
        return symbol;
    const result = requested(
        elaboration,
        scope_,
        node,
        symbol,
        Arguments(first, elaboration.numHeld - first),
    );
    // D reads the body of each function that a program names with arguments.
    return result.isFunction && !demandBody(elaboration, result.function_)
        ? Meaning.invalid
        : result;
}


// The function that a call at `node` of `symbol` means. The arguments for the
// template are held from `first` on, and those of the call are the last ones
// of `Elaboration.callArguments`, from `firstCalled` on. What a call means
// depends only on the types of its arguments and on which of them have an
// address. `hasReceiver` says whether the first argument is the value that a
// member of a struct is called on.
package Meaning calledMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
    in uint first,
    in uint firstCalled,
    in HasReceiver hasReceiver,
) {
    import snakebite.frontends.rules.plainfunctions: isOneFunction, isPlain;
    import snakebite.frontends.rules.value: Conversions;

    if (elaboration.isInDefault)
        checkOverloads(elaboration, scope_, node, symbol);
    // `auto`: a loop goes over it.
    auto called = elaboration.callArguments.items[firstCalled .. $];
    foreach (ref argument; called) {
        const kind = scope_.node(argument.node).kind;
        // dmd replaces `true ? a : b` with one of its arms.
        if (kind == Node.Kind.slice || kind == Node.Kind.conditional)
            checkSlice(elaboration, scope_, argument.node, symbol);
        const value = &argument.value;
        if (value.isAddressUnknown)
            checkRef(elaboration, scope_, argument.node, symbol);
        const isNewArray = value.isConstant
            && elaboration.kindOf(value.type) == TypeTable.Kind.staticArray;
        if (isNewArray)
            checkImmutable(elaboration, scope_, argument.node, symbol);
    }
    const numExplicit = elaboration.numHeld - first;
    const set = elaboration.symbolOf(symbol);
    // The call finds out if the arguments go to the one function.
    if (numExplicit == 0 && isOneFunction(elaboration, set))
        return plainFunction(elaboration, scope_, node, set, set.template_);
    const numCalled = cast(uint) called.length;
    scope held = elaboration.startHolding;
    // It comes after the arguments of the template, and says if the first
    // value is one that a member is called on.
    const mark = hasReceiver ? Meaning.unset : Meaning.open;
    elaboration.hold(mark);
    // Each request has its instance, and D makes one for each type only.
    const module_ = elaboration.scopeOf(set.module_);
    const hasOthers = !set.isAlone && isPlain(module_, set.template_)
        && !module_.template_(set.template_).nextOverload.isNone;
    const hasRef = hasOthers && anyParameter!isRef(elaboration, symbol);
    foreach (ref argument; called) {
        const value = &argument.value;
        // The number of a constant decides which function takes it, but the
        // types count too for a cast of one.
        const isNumber = hasOthers && value.isConstant && !value.isChoice
            && value.conversions == Conversions.init
            && !(value.hasAddress && hasRef)
            && isInteger(elaboration, value.type);
        const isEnum =
            elaboration.kindOf(value.type) == TypeTable.Kind.enum_;
        if (value.isConstant && value.hasAddress && hasRef && isEnum)
            scope_.notImplemented(
                argument.node,
                "the choice of a function for a variable with a constant",
            );
        // The value of a `?:` does not say what its arms are.
        const canBeCast = value.conversions != Conversions.init
            || scope_.node(argument.node).kind == Node.Kind.conditional;
        if (hasOthers && value.isFloating && canBeCast)
            scope_.notImplemented(
                argument.node,
                "the choice of a function for a cast of an integer",
            );
        const enum_ = value.conversions.enum_;
        const isOfEnum = !enum_.isNone
            && (enum_.isFolded || value.type.isBasic);
        if (isNumber)
            elaboration.hold(
                elaboration.ofValue(TypedValue(value.type, value.constant)),
            );
        else if (isOfEnum && value.isInteger)
            elaboration.hold(
                elaboration.ofRuntime(value.type, enum_),
            );
        else
            elaboration.hold(Meaning.ofRuntime(value.type, value.hasAddress));
    }
    const Arguments arguments = {
        first: first,
        numArguments: numExplicit,
        numCalled: Nullable!uint(numCalled - hasReceiver),
        hasReceiver: hasReceiver,
    };
    return requested(elaboration, scope_, node, symbol, arguments);
}


// Whether the values of `type`, which can be an enum, are integers.
private bool isInteger(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const values = elaboration.valuesOf(type);
    return values.isBasic && values.basic.isIntegerOrVoid;
}


private bool isRef(in Scope module_, in NodeIndex parameter)
    @safe @nogc nothrow pure
{
    return module_.node(parameter).passedAs.isRef;
}


// Stops when a function that `symbol` means can refer to the argument at
// `node`, a `?:`: the rules do not know whether it has an address.
private void checkRef(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
) {
    if (anyParameter!isRef(elaboration, symbol))
        scope_.notImplemented(node, "this argument of a call");
}


// Stops when a function that `symbol` means can take the constant at `node`, a
// static array, as a slice of elements that are `immutable`. D permits that for
// a new value, and the answer to a request depends only on the types of the
// arguments.
private void checkImmutable(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
) {
    bool isImmutableSlice(in Scope module_, in NodeIndex parameter) {
        // Not `auto`, which is `const` here: it goes to the inner types.
        NodeIndex each = module_.parts!ParameterParts(parameter).type;
        bool isSlice;
        bool isImmutable;
        while (true) {
            const item = module_.node(each);
            isSlice = isSlice || item.kind == Node.Kind.slice;
            if (item.kind == Node.Kind.qualified)
                isImmutable = isImmutable
                    || item.qualifiers == Qualifiers.immutable_;
            else if (item.kind != Node.Kind.slice)
                return isSlice && isImmutable;
            each = module_.firstChild(each);
        }
    }
    if (anyParameter!isImmutableSlice(elaboration, symbol))
        scope_.notImplemented(node, "a new static array as this slice");
}


// Stops when a function that `symbol` means can take the slice at `node` as a
// static array: D does so when it knows the length of the slice, and the
// answer to a request depends only on the types of the arguments.
private void checkSlice(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
) {
    import snakebite.frontends.rules.deduction: withoutQualifiers;

    bool isStaticArray(in Scope module_, in NodeIndex parameter) {
        const type = module_.parts!ParameterParts(parameter).type;
        const inner = withoutQualifiers(module_, type).node;
        return module_.node(inner).kind == Node.Kind.index;
    }
    if (anyParameter!isStaticArray(elaboration, symbol))
        scope_.notImplemented(node, "a slice as a static array");
}


// Whether `predicate` is true for a parameter of a function that `symbol`
// means.
private bool anyParameter(alias predicate, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
) {

    const set = elaboration.symbolOf(symbol);
    const module_ = elaboration.scopeOf(set.module_);
    foreach (each; elaboration.overloadsOf(set))
        foreach (parameter; module_.calledWith(each)) {
            if (predicate(module_, parameter))
                return true;
        }
    return false;
}


// The function `template_` of those that `set` has. It is no template, so it
// is one function, whatever calls it. `node` is what asks for it.
package Meaning plainFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Symbol set,
    in TemplateIndex template_,
) {
    const alone = elaboration.ofSymbol(
        Symbol(set.module_, template_, set.instance, /*isAlone*/ true),
    );
    const arguments = Arguments(elaboration.numHeld);
    return requested(elaboration, scope_, node, alone, arguments);
}


// Asks for the body of `template_`, a function that is no template and one of
// those that `symbol` stands for. False when its declaration is not valid.
package bool demandPlain(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning symbol,
    in TemplateIndex template_,
) {
    import snakebite.frontends.rules.functions: demandBody;
    import snakebite.frontends.rules.plainfunctions: isNewOverload;

    const set = elaboration.symbolOf(symbol);
    const node = scope_.template_(template_).calledWith;
    const meaning = plainFunction(elaboration, scope_, node, set, template_);
    if (!meaning.isValid || !isNewOverload(elaboration, scope_, set, template_))
        return false;
    if (demandBody(elaboration, meaning.function_))
        return true;
    // In a test, dmd reads the bodies in an instance of a struct only for the
    // instance that the test asks for and for those that a body asks for, and
    // only when it makes the instance (`templateInstanceSemantic3` in
    // `templatesem.d`).
    if (isInInstance(elaboration, set.instance))
        scope_.notImplemented(
            node,
            "a test of a struct that has a function that is not valid",
        );
    return false;
}


// Whether the members with the scope `members` are those of an instance of a
// template, and not those of a struct in a function or in a module.
private bool isInInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex members,
) {
    if (members.isNone)
        return false;
    const outer = elaboration.instance(members).outer;
    return !outer.isNone && !elaboration.templateOf(outer).isFunction;
}


// What `symbol` means with the arguments that are held from
// `arguments.first` on.
private Meaning requested(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
    in Arguments arguments,
) {
    const first = arguments.first;
    uint hash;
    const known = elaboration.findRequest(symbol, first, hash);
    if (known.isNone) {
        const request = elaboration.addRequest(hash, symbol, first);
        elaboration.checkStack(scope_, node);
        return newMeaning(
            elaboration,
            scope_,
            node,
            symbol,
            request,
            arguments,
        );
    }
    const instance = elaboration.instanceOf(known);
    if (instance.isNone)
        scope_.notImplemented(node, "a constraint that asks for itself");
    return knownResult(elaboration, scope_, node, instance);
}


// Stops when the rules are reading the declaration of one of the functions that
// `symbol` means, and there is more than one. The default argument of a
// function can ask for them. dmd refuses some of these programs
// (`functionResolve` in `templatesem.d`).
// It is seldom needed, so its code stays out of its caller.
pragma(inline, false)
private void checkOverloads(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
) {
    import snakebite.frontends.rules.plainfunctions: isInProgress, isPlain;

    const set = elaboration.symbolOf(symbol);
    if (set.isAlone)
        return;
    const module_ = elaboration.scopeOf(set.module_);
    foreach (each; elaboration.overloadsOf(set))
        if (isPlain(module_, each) && isInProgress(elaboration, set, each))
            scope_.notImplemented(node, orderOfAnalysis);
}


// What `instance`, which a request made before, stands for. `node` asks for it.
private Meaning knownResult(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in InstanceIndex instance,
) {
    const result = elaboration.instance(instance).result;
    return result == Meaning.inProgress
        ? unfinished(elaboration, scope_, instance, node)
        : result;
}


// Holds what the arguments of the template at `node` mean, with each sequence
// as its items. Returns the template, or `Meaning.invalid`.
package Meaning holdRequest(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const symbol = templateAt(elaboration, scope_, scope_.firstChild(node));
    return holdArguments(elaboration, scope_, node, symbol);
}


// As above, when `symbol` is what the source before the arguments means.
package Meaning holdArguments(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    const templateNode = scope_.firstChild(node);
    if (symbol.isSequence)
        scope_.notImplemented(templateNode, "a sequence as a template");
    if (!symbol.isSymbol)
        return Meaning.invalid;
    foreach (argument; scope_.childrenAfter(node, templateNode)) {
        const meaning = meaningOf(elaboration, scope_, argument);
        if (!meaning.isValid)
            return Meaning.invalid;
        if (meaning.isLocal || meaning.isRuntime || meaning.isFunction
                || meaning.isField)
            scope_.notImplemented(
                argument,
                "an argument of a template that is a part of a function",
            );
        elaboration.holdEach(asArgument(elaboration, scope_, meaning, argument));
    }
    return symbol;
}


// What `meaning`, that of the argument of a template at `node`, is there. A
// slice of a string constant gives a literal.
private Meaning asArgument(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning meaning,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.checking: valueOfTyped;
    import snakebite.frontends.rules.meanings: bitsOf, keptTypeBit;

    if (!meaning.isValue)
        return meaning;
    const typed = elaboration.valueOf(meaning);
    // A number can have this bit too.
    if ((typed.bits & keptTypeBit) == 0 || !valueOfTyped(typed).keepsType)
        return meaning;
    const text = valueOfTyped(typed).text;
    // The first use of an instance says whether the constant keeps its type.
    if (scope_.node(node).kind != Node.Kind.slice)
        elaboration.addKept(text);
    return elaboration.ofValue(TypedValue(typed.type, bitsOf(text)));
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
package Meaning templateAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    const item = scope_.node(node);
    if (item.kind == Node.Kind.dot) {
        const base = meaningOf(elaboration, scope_, scope_.firstChild(node));
        if (base.isValue || base.isLocal || base.isRuntime || base.isVariable
                || base.isFunction)
            scope_.notImplemented(
                node,
                "a member of a value, with arguments for a template",
            );
    }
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
// It is seldom needed, so its code stays out of its caller.
pragma(inline, false)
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
// `symbol`, with `arguments`.
private Meaning newMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
    in RequestIndex request,
    in Arguments arguments,
) {
    import snakebite.frontends.rules.overloads: choose, refsOf;
    import snakebite.frontends.syntax.representation: FunctionAttributes;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    // D stops the compile at this number of instances that are in each other.
    enum maxNested = 500;

    // An instance is not in the function that asks for it.
    const outerPromises =
        elaboration.promises.setUntilEnd(FunctionAttributes.init);
    const outerIsInTypeof = elaboration.isInTypeof.setUntilEnd(false);
    const chosen = choose(elaboration, symbol, arguments);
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

    const numInChain = numAround(elaboration, scope_.instance) + 1;
    // dmd refuses it, but it starts some chains again.
    if (numInChain > maxNested)
        scope_.notImplemented(
            node,
            "so many instances that ask for each other",
        );
    elaboration.putInChain(chosen, numInChain);
    const refs = refsOf(elaboration, chosen, arguments);
    const same = sameInstance(elaboration, symbol, request, chosen, refs);
    elaboration.answer(request, same);
    if (same != chosen)
        return knownResult(elaboration, scope_, node, same);

    const numOutside =
        elaboration.numInProgress.setUntilEnd(elaboration.numInProgress + 1);
    const outerSequence =
        elaboration.indexedSequence.setUntilEnd(Meaning.unset);
    const result = resultOf(elaboration, chosen, refs);
    elaboration.finish(chosen, result);
    return result;
}


// The length of the chain of instances up to the one of a template that
// `instance` is in, or 0.
private uint numAround(Lookup)(
    ref Elaboration!Lookup elaboration,
    InstanceIndex instance,
) {
    while (!instance.isNone) {
        const around = elaboration.instance(instance);
        if (around.numInChain != 0)
            return around.numInChain;
        instance = around.outer;
    }
    return 0;
}


// The instance that `chosen` is the same as: a default argument, a conversion
// or a deduced parameter can make one that another request made.
private InstanceIndex sameInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in RequestIndex request,
    in InstanceIndex chosen,
    in ulong refs,
) {
    import snakebite.frontends.rules.compiletime: ofSize;

    const scope_ = elaboration.scopeOf(chosen);
    const template_ = elaboration.templateOf(chosen);
    scope held = elaboration.startHolding;
    const first = held.first;
    foreach (slot; 0 .. template_.numParameters)
        elaboration.holdEach(elaboration.meaningIn(scope_, MemberSlot(slot)));
    // An `auto ref` parameter makes two functions of one template.
    if (refs != 0) {
        elaboration.hold(Meaning.open);
        elaboration.hold(ofSize(elaboration, refs));
    }
    const set = elaboration.symbolOf(symbol);
    const index = elaboration.instance(chosen).template_;
    // A function that is no template is one function, whatever calls it.
    const isInSet = template_.form != Template.Form.function_
        && set.template_ == index && template_.nextOverload.isNone;
    const isOnly =
        (set.isAlone || isInSet) && !hasSpecialisation(scope_, index);
    if (isOnly
            && elaboration.heldFrom(first) == elaboration.argumentsOf(request))
        return chosen;

    // With one template, the request with all arguments is the same too.
    if (isOnly)
        return requestedBefore(elaboration, symbol, first, chosen);
    // The arguments that the template has can be others than those of the
    // request, so the key says that the choice was made.
    const alone = elaboration.ofSymbol(
        Symbol(set.module_, index, set.instance, /*isAlone*/ true),
    );
    return requestedBefore(elaboration, alone, first, chosen);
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
    in ulong refs,
) {
    import snakebite.frontends.rules.aliases: aliasedMeaning;
    import snakebite.frontends.rules.declarations: constantMeaning;
    import snakebite.frontends.rules.functions: functionMeaning;
    import snakebite.failure.report: internalFailure;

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
        case block, struct_, union_:
            return memberOfBlock(elaboration, scope_);
        case functionTemplate, function_:
            return functionMeaning(elaboration, instance, refs);
        case literal, members:
            internalFailure("no name refers to this scope");
            return Meaning.invalid;
    }
}


// Reads the block of the template for the instance of `scope_`. Returns what
// the member with the name of the template means.
private Meaning memberOfBlock(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    readBlock(elaboration, scope_);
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
// before. The instance gets a slot for each name in the block.
private void readBlock(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    const index = elaboration.instance(scope_.instance).template_;
    elaboration.demandBody(scope_.module_, index);
    elaboration.extend(scope_.instance, scope_.template_(index).numSlots);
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
