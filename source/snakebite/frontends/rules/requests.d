module snakebite.frontends.rules.requests;


private:


import snakebite.frontends.rules.elaboration:
    Elaboration, orderOfAnalysis, Scope;
import snakebite.frontends.rules.instances: Instance, RequestIndex;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning, Symbol;
import snakebite.frontends.rules.overloads: Arguments, AutoRefs;
import snakebite.frontends.rules.typetable: TypeTable;
import snakebite.frontends.syntax.numbers:
    MemberSlot, NameIndex, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    Node, Qualifiers, Template, TemplateParameterParts;
import std.typecons: Nullable;


// What the template with arguments at `node` means. The search for an instance
// comes before the choice of a template: the same arguments choose the same
// one each time.
package Meaning instanceMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.functions: demandBody;

    scope held = elaboration.startHolding;
    const first = held.first;
    const symbol = holdRequest(elaboration, scope_, node);
    if (!symbol.isValid)
        return symbol;
    const result = requested(
        elaboration,
        scope_,
        node,
        symbol,
        Arguments(first, elaboration.numHeld - first),
    );
    const isMixin = result.isContainer
        && elaboration.templateOf(result.instance).form
            == Template.Form.mixinTemplate;
    if (isMixin)
        return Meaning.invalid;
    // D reads the body of each function that a program names with arguments.
    return result.isFunction && !demandBody(elaboration, result.function_)
        ? Meaning.invalid
        : result;
}


// The instance of the `mixin template` with arguments at `node`, or none when
// it is not valid. It has the arguments, but not the meaning of the other names:
// these depend on the place of the mixin.
package InstanceIndex mixinDefinition(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    scope held = elaboration.startHolding;
    const first = held.first;
    const symbol = scope_.node(node).kind == Node.Kind.instance
        ? holdRequest(elaboration, scope_, node)
        : templateAt(elaboration, scope_, node);
    if (!symbol.isSymbol)
        return InstanceIndex.init;
    const set = elaboration.symbolOf(symbol);
    const form = elaboration.scopeOf(set.module_).template_(set.template_).form;
    if (form != Template.Form.mixinTemplate)
        scope_.notImplemented(
            node,
            "a mixin of a template that is no `mixin template`",
        );
    const result = requested(
        elaboration,
        scope_,
        node,
        symbol,
        Arguments(first, elaboration.numHeld - first),
    );
    return result.isContainer ? result.instance : InstanceIndex.init;
}


// The function that a call at `node` of `symbol` means. The arguments for the
// template are held from `first` on, and those of the call are the last ones
// of `Elaboration.callArguments`, from `firstCalled` on. What a call means
// depends only on the types of its arguments and on which of them have an
// address.
package Meaning calledMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
    in uint first,
    in uint firstCalled,
) {
    import snakebite.frontends.rules.plainfunctions:
        areFunctions, chosenFunction;

    const called = elaboration.callArguments.items[firstCalled .. $];
    foreach (argument; called) {
        const kind = scope_.node(argument.node).kind;
        // dmd replaces `true ? a : b` with one of its arms.
        if (kind == Node.Kind.slice || kind == Node.Kind.conditional)
            checkSlice(elaboration, scope_, argument.node, symbol);
        const value = argument.value;
        const isNewArray = value.isConstant
            && elaboration.kindOf(value.type) == TypeTable.Kind.staticArray;
        if (isNewArray)
            checkImmutable(elaboration, scope_, argument.node, symbol);
    }
    if (areFunctions(elaboration, symbol))
        return chosenFunction(elaboration, scope_, node, symbol, called);

    const numExplicit = elaboration.numHeld - first;
    const numCalled = cast(uint) called.length;
    scope held = elaboration.startHolding;
    // It comes after the arguments of the template.
    elaboration.hold(Meaning.open);
    foreach (argument; called)
        elaboration.hold(Meaning.ofRuntime(
            argument.value.type,
            argument.value.hasAddress,
        ));
    const Arguments arguments = {
        first: first,
        numArguments: numExplicit,
        numCalled: Nullable!uint(numCalled),
    };
    return requested(elaboration, scope_, node, symbol, arguments);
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
    bool isImmutableSlice(in Scope module_, in NodeIndex type) {
        // Not `auto`, which is `const` here: it goes to the inner types.
        NodeIndex each = type;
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
    if (anyParameterType!isImmutableSlice(elaboration, symbol))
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

    bool isStaticArray(in Scope module_, in NodeIndex type) {
        const inner = withoutQualifiers(module_, type).node;
        return module_.node(inner).kind == Node.Kind.index;
    }
    if (anyParameterType!isStaticArray(elaboration, symbol))
        scope_.notImplemented(node, "a slice as a static array");
}


// Whether `predicate` is true for the type of a parameter of a function that
// `symbol` means.
private bool anyParameterType(alias predicate, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
) {
    import snakebite.frontends.syntax.representation: ParameterParts;

    const set = elaboration.symbolOf(symbol);
    const module_ = elaboration.scopeOf(set.module_);
    foreach (each; elaboration.overloadsOf(set))
        foreach (parameter; module_.calledWith(each)) {
            const type = module_.parts!ParameterParts(parameter).type;
            if (predicate(module_, type))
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
    const templateNode = scope_.firstChild(node);
    if (symbol.isSequence)
        scope_.notImplemented(templateNode, "a sequence as a template");
    if (!symbol.isSymbol)
        return Meaning.invalid;
    const first = elaboration.numHeld;
    bool canHaveFields;
    foreach (argument; scope_.childrenAfter(node, templateNode)) {
        const meaning = argumentMeaning(elaboration, scope_, argument);
        if (!meaning.isValid)
            return Meaning.invalid;
        if (meaning.isLocal || meaning.isRuntime || meaning.isFunction)
            scope_.notImplemented(
                argument,
                "an argument of a template that is a part of a function",
            );
        elaboration.holdEach(meaning);
        canHaveFields |= meaning.isField || meaning.isSequence;
    }
    if (canHaveFields)
        holdFields(elaboration, scope_, node, first);
    return symbol;
}


// What the argument at `node` of a template means. D runs an expression that
// makes a new value; another one can stand for a variable.
private Meaning argumentMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex written,
) {
    import snakebite.frontends.rules.mixins: unmixed;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.evaluation: withValue;

    const meaning = meaningOf(elaboration, scope_, written);
    if (!meaning.isRuntime)
        return meaning;
    const node = unmixed(elaboration, scope_, written);
    const item = scope_.node(node);
    return item.kind == Node.Kind.call || item.isOperator
        ? withValue(elaboration, scope_, meaning, node)
        : meaning;
}


// Makes each field that is held from `first` on the declaration alone, which
// has no qualifiers. dmd refuses an instance with fields of two structs in some
// cases.
private void holdFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in uint first,
) {
    import snakebite.frontends.rules.typetable: Type;

    // `auto`: each field gives it a value.
    auto owner = Nullable!Type.init;
    foreach (i; 0 .. elaboration.numHeld - first) {
        const held = elaboration.heldFrom(first)[i];
        if (!held.isField)
            continue;
        const own = elaboration.field(held.field).owner;
        if (!owner.isNull && owner.get != own)
            scope_.notImplemented(
                node,
                "an instance with the fields of two structs",
            );
        owner = own;
        elaboration.replaceHeld(
            first + i,
            Meaning(held.field, Qualifiers.none),
        );
    }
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
private Meaning templateAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.properties: memberNamed;
    import snakebite.frontends.syntax.representation: DotParts;

    const item = scope_.node(node);
    if (item.kind == Node.Kind.dot) {
        const base = meaningOf(elaboration, scope_, scope_.firstChild(node));
        if (base.isValue || base.isLocal || base.isRuntime || base.isFunction)
            scope_.notImplemented(
                node,
                "a member of a value, with arguments for a template",
            );
        // In `a!int.b!int.c!int`, a second search for the instance would ask
        // for each one before it again.
        if (base.isContainer)
            return memberNamed(
                elaboration,
                scope_,
                node,
                base,
                scope_.identifierAt(scope_.parts!DotParts(node).name),
            );
    }
    if (item.kind == Node.Kind.lateName) {
        const own = eponymAround(elaboration, scope_, item.name);
        return own.isNone
            ? meaningOf(elaboration, scope_, node)
            : elaboration.instance(own).symbol;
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


// The innermost instance around `scope_` whose block declares `name`, when that
// is also the name of its template, or none.
private InstanceIndex eponymAround(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
) {
    const identifier = scope_.identifierOf(name);
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex around = scope_.instance;
    for (; !around.isNone; around = elaboration.instance(around).outer) {
        const outer = elaboration.scopeOf(around);
        if (elaboration.namesWith(outer, identifier).empty)
            continue;
        const template_ = elaboration.templateOf(around);
        const isEponym = !template_.eponymousSlot.isNone
            && outer.identifierOf(template_.name) == identifier;
        return isEponym ? around : InstanceIndex.init;
    }
    return InstanceIndex.init;
}


// The meaning of an instance that needs itself: it is known only when the
// member with its name has one.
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
    import snakebite.frontends.rules.overloads: autoRefsOf, choose;
    import snakebite.frontends.syntax.representation: FunctionAttributes;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    // An instance is not in the function that asks for it.
    const outerPromises =
        elaboration.promises.setUntilEnd(FunctionAttributes.init);
    const outerIsInTypeof = elaboration.isInTypeof.setUntilEnd(false);
    const outerIsInOperand = elaboration.isInOperand.setUntilEnd(false);
    const chosen = choose(elaboration, symbol, arguments);
    if (!chosen.isNone)
        elaboration.checkDepth(scope_, node, symbol);
    const isValid = !chosen.isNone
        && (!arguments.numCalled.isNull || !needsCall(elaboration, chosen));
    if (!isValid) {
        // The instance only keeps the answer.
        const failed = Instance(symbol: symbol, result: Meaning.invalid);
        const index = elaboration.addInstance(failed, /*numSlots*/ 0);
        elaboration.answer(request, index);
        return Meaning.invalid;
    }

    const autoRefs = autoRefsOf(elaboration, chosen, arguments);
    const same = sameInstance(elaboration, symbol, request, chosen, autoRefs);
    elaboration.answer(request, same);
    if (same != chosen)
        return elaboration.instance(same).result;

    const numOutside =
        elaboration.numInProgress.setUntilEnd(elaboration.numInProgress + 1);
    const outerSequence =
        elaboration.indexedSequence.setUntilEnd(Meaning.unset);
    const result = resultOf(elaboration, chosen, autoRefs.refs);
    elaboration.finish(chosen, result);
    return result;
}


// Whether D refuses the function `chosen` with no call: only an argument says
// what an `auto ref` parameter is.
private bool needsCall(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex chosen,
) {
    import snakebite.frontends.rules.functions: defaultOfAutoRef;
    import snakebite.frontends.syntax.representation: ParameterParts;
    import std.algorithm.searching: any;

    if (elaboration.templateOf(chosen).form != Template.Form.functionTemplate)
        return false;
    const scope_ = elaboration.scopeOf(chosen);
    const parameters =
        scope_.calledWith(elaboration.instance(chosen).template_);
    if (!parameters.save.any!(node => scope_.node(node).passedAs.isAuto))
        return false;
    // dmd then permits it in some places.
    foreach (node; parameters.save)
        if (!scope_.isAbsent(scope_.parts!ParameterParts(node).default_))
            scope_.notImplemented(node, defaultOfAutoRef);
    return true;
}


// The instance that `chosen` is the same as: a default argument, a conversion
// or a deduced parameter can make one that another request made.
private InstanceIndex sameInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in RequestIndex request,
    in InstanceIndex chosen,
    in AutoRefs autoRefs,
) {
    import snakebite.frontends.rules.compiletime: ofSize;

    const scope_ = elaboration.scopeOf(chosen);
    const template_ = elaboration.templateOf(chosen);
    scope held = elaboration.startHolding;
    const first = held.first;
    foreach (slot; 0 .. template_.numParameters)
        elaboration.holdEach(elaboration.meaningIn(scope_, MemberSlot(slot)));
    // An `auto ref` parameter makes two functions of one template. Neither is
    // what the arguments of the template mean with no call.
    if (autoRefs.hasAny) {
        elaboration.hold(Meaning.open);
        elaboration.hold(ofSize(elaboration, autoRefs.refs));
    }
    const set = elaboration.symbolOf(symbol);
    const index = elaboration.instance(chosen).template_;
    const isOnly =
        elaboration.hasOneTemplate(set) && !hasSpecialisation(scope_, index);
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
    import snakebite.frontends.rules.declarations:
        aliasedMeaning, constantMeaning;
    import snakebite.frontends.rules.functions: functionMeaning;
    import snakebite.failure.report: internalFailure;
    import std.conv: text;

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
        case mixinTemplate:
            readBlock(elaboration, scope_);
            return Meaning(instance);
        case functionTemplate, function_:
            return functionMeaning(elaboration, instance, refs);
        case literal, mixedStatements, mixedDeclarations:
            internalFailure(text(template_.form, " has no name"));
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
    import snakebite.frontends.rules.mixins: textMeaning;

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
    const own = slot.isNone
        ? Meaning.unset
        : elaboration.meaningIn(scope_, slot);
    const member = own == Meaning.unset
        ? textMeaning(
            elaboration,
            scope_,
            scope_.identifierOf(template_.name),
        )
        : own;
    // An instance can be without the member, as when it is in a `static if`.
    return member == Meaning.unset ? Meaning(scope_.instance) : member;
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
    const open = elaboration.openBlock(scope_);
    return declare(elaboration, scope_, scope_.bodyOf(index));
}
