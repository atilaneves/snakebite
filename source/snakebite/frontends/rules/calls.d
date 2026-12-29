module snakebite.frontends.rules.calls;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.elaboration:
    CallArgument, Elaboration, Scope;
import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
import snakebite.frontends.rules.functions: DeclaredFunction, Finding;
import snakebite.frontends.rules.layouts: canHoldAddress, innermost;
import snakebite.frontends.rules.lifetimes:
    addUnowned, argumentOf, hasLifetime, kept;
import snakebite.frontends.rules.meanings:
    FunctionIndex, InstanceIndex, Meaning;
import snakebite.frontends.rules.mixins: unmixed;
import snakebite.frontends.rules.nativecalls: GivenArguments;
import snakebite.frontends.rules.overloads: Called, HasReceiver;
import snakebite.frontends.rules.plainfunctions: isFunctionSymbol;
import snakebite.frontends.rules.reading: Wanted;
import snakebite.frontends.rules.typeconversions: Match;
import snakebite.frontends.rules.typetable: isClassOrInterface, Type, TypeTable;
import snakebite.frontends.rules.value:
    Access, EnumTarget, forCall, Owner, Path, Value;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    BasicType, isFloating, Node, Qualifiers, Safety, Template;
import snakebite.language.call.druntimehook: ObjectMember;
import std.typecons: nullable, Nullable;


// What a call calls.
private struct Callee {
    private Meaning meaning;
    private HasReceiver hasReceiver;
    // Whether the source names the class that has the function, as `super.f()`
    // and `C.f()` do: no function of a derived class then replaces it.
    private bool isOfNamedClass;
    // Whether a constructor calls it on its own object: `this(a)`.
    private bool isOfOwnObject;

    // When the callee is a value. `meaning` is then the function that has what
    // its type says: see `functionOfType`.
    private Nullable!FunctionPointer pointer;

    // The same callee when its meaning is `known`.
    private Callee with_(in Meaning known) const @safe @nogc nothrow pure {
        // Not `auto`, which is `const` here: it gets the meaning.
        Callee result = this;
        result.meaning = known;
        return result;
    }
}


// The value of a pointer to a function.
private struct FunctionPointer {
    // The type of the function.
    private Type type;
    // Where the frame has the pointer, if evaluation gives the address.
    private Nullable!size_t place;
}


// The value of the call at `node`. `wanted` says where a new value of a struct
// goes.
package Value callValue(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Wanted wanted,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.typetable: isAggregate;

    const calleeNode = reading.firstChild(node);
    const calleePart = unmixed(reading, calleeNode);
    if (reading.isInvalid)
        return Value.init;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const firstCalled = elaboration.callArguments.length;
    const truncated = elaboration.startCallArguments;
    scope held = elaboration.startHolding;
    const firstHeld = held.first;

    if (reading.node(calleePart).kind == Node.Kind.functionLiteral)
        return callOfLiteral(reading, node, calleePart);
    const start = reading.mark;
    const callee = calleeOf(reading, calleeNode, calleePart);
    if (reading.isInvalid)
        return Value.init;
    // An instance of a template that is no function takes the place of the
    // template, and the arguments of the template are not for the call.
    const isInstance = reading.node(calleePart).kind == Node.Kind.instance
        && callee.meaning.isSymbol
        && !isFunctionSymbol(*elaboration, callee.meaning);
    const named = isInstance
        ? meaningOf(*elaboration, reading.source, calleePart)
        : callee.meaning;
    // The function in the template can take the rest of the arguments of the
    // template from the call.
    if (isInstance && !named.isValid)
        reading.notImplemented(node, callOfTemplate);
    if (named.isType && elaboration.kindOf(named.type).isAggregate)
        return aggregateValue(reading, node, calleeNode, named.type, wanted);
    // A function in a template in a struct has no `this` here.
    if (isInstance && callee.hasReceiver)
        reading.notImplemented(node, callOfTemplate);
    // D makes an object with `new` only.
    if (named.isType && elaboration.kindOf(named.type).isClassOrInterface)
        reading.notImplemented(node, "a call of a class");
    const called = callee.with_(named);
    const firstExplicit = isInstance ? elaboration.numHeld : firstHeld;
    if (!readArguments(reading, node, firstCalled, called, start))
        return Value.init;
    return callOf(reading, node, called, firstExplicit, firstCalled);
}


private enum callOfTemplate = "a call of this template";


// The value of the member call that an operator at `node` makes. The code of
// `receiver` starts at `start`. The operator supplies the template arguments
// and the source nodes of the call arguments.
package Value operatorCall(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Meaning member,
    in CallArgument receiver,
    in Reading.Mark start,
    in NodeIndex[] arguments,
    in Meaning[] templateArguments = null,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const firstCalled = elaboration.callArguments.length;
    const truncated = elaboration.startCallArguments;
    scope held = elaboration.startHolding;
    const firstHeld = held.first;
    elaboration.addCallArgument(receiver);
    foreach (argument; templateArguments)
        elaboration.hold(argument);
    const isOfNamedClass = isSuper(reading, receiver.node);
    const memberCall = Callee(member, HasReceiver.yes, isOfNamedClass);
    const callee = templateArguments.length == 0
        ? memberCall
        : templateCallee(reading, node, memberCall, /*hasNoArguments*/ false);
    if (!callee.meaning.isValid || reading.isInvalid)
        return reading.invalid;
    if (!readArguments(reading, node, arguments, firstCalled, callee, start))
        return Value.init;
    return callOf(reading, node, callee, firstHeld, firstCalled);
}


// The value that the arguments after `calleeNode` in the expression at `node`
// make of the struct or the union `type`. `wanted` says where the value goes.
package Value aggregateValue(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex calleeNode,
    in Type type,
    in Wanted wanted,
) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.literals: structLiteral;

    const constructor = memberOf(
        *reading.elaboration,
        type,
        Identifiers.WellKnown.__ctor_,
        reading.source,
        node,
    );
    if (constructor != Meaning.unset)
        return constructed(
            reading,
            node,
            calleeNode,
            type,
            constructor,
            wanted,
        );
    const literal = structLiteral(reading, node, calleeNode, type, wanted);
    addUnowned(reading, literal, node);
    return literal;
}


// The value of `S(a, b)` at `node`, where `S`, the struct `type`, has the
// constructor `constructor`. `wanted` says where the value goes.
private Value constructed(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex calleeNode,
    in Type type,
    in Meaning constructor,
    in Wanted wanted,
) {
    import snakebite.frontends.rules.aggregates: hasDefault;
    import snakebite.frontends.rules.contexts: hasContext;
    import snakebite.frontends.rules.expressions: checkRunnable;

    checkRunnable(reading, Value.ofInitial(type), node);
    if (reading.source.childrenAfter(node, calleeNode).empty) {
        if (hasContext(reading, type))
            reading.notImplemented(
                node,
                "`S()` of a struct in a function that uses its variables",
            );
        return hasDefault(*reading.elaboration, type)
            ? Value.ofInitial(type)
            : reading.invalid;
    }
    return constructedWith(
        reading,
        node,
        type,
        constructor,
        wanted,
        (in uint firstCalled, in Callee called, in Reading.Mark start) =>
            readArguments(
                reading,
                node,
                firstCalled,
                called,
                start,
            ),
    );
}


// The value of `S s = a;`, where `a`, at `node`, is `value` and `S`, the struct
// `type`, has the constructor `constructor`. `wanted` says where it goes.
package Value constructedFrom(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
    in Meaning constructor,
    in Value value,
    in Wanted wanted,
) {
    const argument = reading.settled(value);
    return constructedWith(
        reading,
        node,
        type,
        constructor,
        wanted,
        (in uint firstCalled, in Callee called, in Reading.Mark start) {
            reading.elaboration.addCallArgument(CallArgument(argument, node));
            return true;
        },
    );
}


// A new value of the struct `type` that `constructor` makes, with the arguments
// that `putArguments` adds to `Elaboration.callArguments`. `wanted` says where
// the value goes.
private Value constructedWith(Reading, PutArguments)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
    in Meaning constructor,
    in Wanted wanted,
    scope PutArguments putArguments,
) {
    import snakebite.frontends.rules.contexts: giveContexts;
    import snakebite.frontends.rules.lifetimes:
        checkEnd, IsComplete, StoredValue;
    import snakebite.frontends.rules.returns: IsConstructed, placeForNew;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const receiverType = typeOfConstructed(reading, node, type, constructor);
    const start = reading.mark;
    const place = placeForNew(reading, wanted, type, IsConstructed.yes);
    reading.store(Value.ofInitial(type), place);
    giveContexts(reading, StoredValue(type, place, node));
    // `auto`: it gets the owner of what the arguments refer to.
    auto result = Value.ofNew(place, type);
    addUnowned(reading, result, node, IsComplete.no);
    const firstCalled = elaboration.callArguments.length;
    const called = Callee(constructor, HasReceiver.yes);
    const truncated = elaboration.startCallArguments;
    elaboration.addCallArgument(
        CallArgument(Value.ofStorage(place, receiverType), node),
    );
    if (!putArguments(firstCalled, called, start))
        return Value.init;
    foreach (argument; elaboration.callArguments.items[firstCalled + 1 .. $])
        if (argument.value.points != Owner.other)
            result.points = Owner.unknown;
    if (!wanted.isOfVariable)
        reading.guardTemporary(result);
    callOf(reading, node, called, elaboration.numHeld, firstCalled);
    reading.startProtection(result);
    // dmd gives the value a variable before it calls the constructor, and
    // checks the destructor of that also when something takes the value.
    checkEnd(reading, StoredValue(type, place, node));
    return reading.isInvalid ? Value.init : result;
}


// Calls one of the constructors `constructors` of a class for the object that
// `object` refers to. The arguments are those of the expression at `node`.
package void construct(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value object,
    in Meaning constructors,
    in imported!"snakebite.frontends.rules.constructors".HasArguments
        hasArguments,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const start = reading.mark;
    const firstCalled = elaboration.callArguments.length;
    const truncated = elaboration.startCallArguments;
    const called = Callee(constructors, HasReceiver.yes);
    elaboration.addCallArgument(CallArgument(object, node));
    if (hasArguments
            && !readArguments(reading, node, firstCalled, called, start))
        return;
    callOf(reading, node, called, elaboration.numHeld, firstCalled);
}


// The type of `this` in the call of `constructor` that makes a value of
// `type`. A constructor with no qualifier can make a `const` value.
package Type typeOfConstructed(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
    in Meaning constructor,
) {
    import std.algorithm.searching: all;

    if (type.qualifiers == Qualifiers.none)
        return type;
    // An `immutable` value needs a constructor that keeps no other pointer to
    // what the value has.
    const symbol = reading.elaboration.symbolOf(constructor);
    const module_ = reading.elaboration.scopeOf(symbol.module_);
    const isKnown = type.qualifiers == Qualifiers.const_
        && reading.elaboration.overloadsOf(symbol).all!(
            index => module_.template_(index).attributes.qualifiers
                == Qualifiers.none,
        );
    if (!isKnown)
        reading.notImplemented(node, "a constructor of a qualified value");
    return type.unqualified;
}


// What the callee at `node` of a call means. The call has it at `written`,
// which can be a mixin. Holds its arguments when it is a template with
// arguments. The value that a member is called on becomes the first argument.
private Callee calleeOf(Reading)(
    ref Reading reading,
    in NodeIndex written,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.constructors: constructorOfThis;
    import snakebite.frontends.rules.entities: entityOf, isMember, thisValue;
    import snakebite.frontends.rules.requests: holdArguments, holdRequest;
    import snakebite.frontends.rules.variables: storedVariable;

    const kind = reading.node(node).kind;
    if (isMember(reading.source, node))
        return calledMember(reading, node);
    if (kind == Node.Kind.instance) {
        const template_ = reading.firstChild(node);
        // `auto`: it gets the meaning with the arguments.
        auto callee = Callee.init;
        if (isMember(reading.source, template_)) {
            callee = calledMember(reading, template_);
            callee.meaning = holdArguments(
                *reading.elaboration,
                reading.source,
                node,
                callee.meaning,
            );
        } else
            callee = ofThis(
                reading,
                holdRequest(*reading.elaboration, reading.source, node),
                node,
            );
        const hasNoArguments =
            reading.source.childrenAfter(node, template_).empty;
        return templateCallee(reading, node, callee, hasNoArguments);
    }
    // Most callees are a function of a module, and no value.
    if (kind == Node.Kind.name) {
        const meaning = meaningOf(*reading.elaboration, reading.source, node);
        if (meaning.isSymbol || meaning.isFunction)
            return ofThis(reading, meaning, node);
    }
    // The `this` of a mixin is a value for D.
    const constructor = written == node
        ? constructorOfThis(reading, node)
        : Meaning.unset;
    if (reading.isInvalid)
        return Callee(Meaning.invalid);
    if (constructor != Meaning.unset) {
        reading.elaboration
            .addCallArgument(CallArgument(thisValue(reading, node).get, node));
        // `auto`: the rules change it.
        auto callee = Callee(constructor, HasReceiver.yes);
        callee.isOfOwnObject = true;
        return callee;
    }
    // `(*p)()` is `p()`.
    const isBehind = kind == Node.Kind.dereference;
    const entity =
        entityOf(reading, isBehind ? reading.firstChild(node) : node);
    if (reading.isInvalid)
        return Callee(Meaning.invalid);
    if (entity.isValue)
        return calledValue(reading, node, entity.value, isBehind);
    if (!isBehind)
        return ofThis(reading, entity.meaning, node);
    if (entity.meaning.isVariable)
        return calledValue(
            reading,
            node,
            storedVariable(reading, entity.meaning.variable, node),
            isBehind,
        );
    reading.notImplemented(node, "a call of what is behind this pointer");
}


// The callee that the expression at `node` gives: `value`, or what is behind it
// when `isBehind`.
private Callee calledValue(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value value,
    in bool isBehind = false,
) {
    import snakebite.frontends.rules.entities: behind;
    import snakebite.frontends.rules.pointers: isPointer;
    import snakebite.frontends.rules.functiontypes: functionOfType;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (isBehind && isPointer(reading, value)
            && elaboration.isFunctionPointer(elaboration.nextOf(value.type)))
        return calledValue(
            reading,
            node,
            behind(reading, value, node),
        );
    if (!elaboration.isFunctionPointer(value.type))
        reading.notImplemented(node, "a call of a value");
    const type = elaboration.nextOf(value.type);
    checkParts(reading, node, type);
    const function_ = functionOfType(*elaboration, reading.source, type);
    // The arguments cannot change it.
    const place = value.isUnreachable
        ? Nullable!size_t.init
        : Nullable!size_t(reading.owned(value).place);
    Callee result = {
        meaning: Meaning(function_),
        pointer: FunctionPointer(type, place).nullable,
    };
    return result;
}


// Stops when a function of the type `type` gets or gives a value that the
// rules for functions do not have.
private void checkParts(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const result = elaboration.nextOf(type);
    // `auto`: the loop changes it.
    auto isKnown = result.isAny(BasicType.void_)
        || elaboration.isOfFunctions(result);
    const use = elaboration.useOf(type);
    isKnown = isKnown && !use.isRef
        && use.extraArguments == Template.ExtraArguments.none;
    foreach (parameter; elaboration.parameterTypes(type))
        isKnown = isKnown && !parameter.passing.storage.isLazy
            && !parameter.passing.storage.isReturn
            && elaboration.isOfFunctions(parameter.type);
    if (!isKnown)
        reading.notImplemented(
            node,
            "a call of a function with this parameter or result",
        );
}


// Stops when `callee`, which has arguments of a template at `node`, stands for
// functions and for other templates. dmd can then take the arguments before it
// looks at the call, and no function gets it.
private void checkMixed(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Meaning callee,
) {
    import snakebite.frontends.rules.plainfunctions: isMixed;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (callee.isSymbol
            && isMixed(*elaboration, elaboration.symbolOf(callee)))
        reading.notImplemented(
            node,
            "a function that shares its name with another template",
        );
}


// Stops when `callee`, a template with `!()` at `node`, gets all its arguments
// from its defaults and not from the call, or when functions that are no
// templates have the same name: dmd can then take only the template. A request
// does not say that `!()` is there.
private void checkDefaults(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Meaning callee,
) {
    import snakebite.frontends.rules.overloads: hasAllArguments;
    import snakebite.frontends.rules.plainfunctions: checkNoTemplate, isPlain;
    import std.algorithm.searching: any;

    if (!callee.isSymbol)
        return;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const set = elaboration.symbolOf(callee);
    const scope_ = elaboration.scopeOf(set.module_);
    if (elaboration.overloadsOf(set).any!(each => isPlain(scope_, each)))
        checkNoTemplate(*elaboration, scope_, callee);
    const template_ = &scope_.template_(set.template_);
    if (template_.numParameters != 0 && template_.numCalledWith != 0
            && hasAllArguments(*reading.elaboration, set, /*numArguments*/ 0))
        reading.notImplemented(node, "`!()` that takes default arguments");
}


// Which callee can take the explicit arguments of the template at `node`.
private Callee templateCallee(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Callee callee,
    in bool hasNoArguments,
) {
    import snakebite.frontends.rules.plainfunctions: areFunctions;

    checkMixed(reading, node, callee.meaning);
    if (hasNoArguments)
        checkDefaults(reading, node, callee.meaning);
    const isPlain = callee.meaning.isSymbol
        && areFunctions(*reading.elaboration, callee.meaning);
    return isPlain ? Callee(Meaning.invalid) : callee;
}


// The callee `meaning`, which the source at `node` names with no value before
// it: a member of the struct that the source is in is called on `this`.
pragma(inline, true)
private Callee ofThis(Reading)(
    ref Reading reading,
    in Meaning meaning,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: aggregateOfMembers;

    const scope_ = scopeOfCallee(*reading.elaboration, meaning);
    // A template, a mixin or a `static foreach` has no `this` of its own.
    const type = aggregateOfMembers(*reading.elaboration, scope_);
    if (type.isNull)
        return Callee(meaning);
    // An expression that runs while the program compiles has no `this`, and a
    // `static` function needs none.
    const isInProgram = !Reading.hasCode || !reading.function_.isNone;
    if (!isInProgram && !reading.elaboration.isInWith) {
        // dmd: "value of `this` is not known at compile time".
        if (needsThis(reading, meaning, node))
            reading.invalid;
        return Callee(meaning);
    }
    const receiver = receiverFor(reading, type.get, node);
    if (receiver.isNull)
        return Callee(meaning);
    reading.elaboration.addCallArgument(CallArgument(receiver.get, node));
    // The type before the dot is the class.
    const isOfNamedClass = reading.node(node).kind == Node.Kind.dot;
    return Callee(meaning, HasReceiver.yes, isOfNamedClass);
}


// Whether `callee`, a function of a struct that `node` names, is called on a
// value.
private bool needsThis(Reading)(
    ref Reading reading,
    in Meaning callee,
    in NodeIndex node,
) {
    import std.algorithm.searching: any;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (callee.isFunction)
        return elaboration.functionAt(callee.function_).hasThis;
    const set = elaboration.symbolOf(callee);
    const module_ = elaboration.scopeOf(set.module_);
    const isStatic = module_.template_(set.template_).attributes.isStatic;
    const hasOther = elaboration.overloadsOf(set).any!(
        each => module_.template_(each).attributes.isStatic != isStatic,
    );
    if (hasOther)
        reading.notImplemented(
            node,
            "a call of one of the functions of a struct at compile time",
        );
    return !isStatic;
}


// The instance that the declaration of `callee` is in, or none for a
// declaration of a module and for what is no function.
private InstanceIndex scopeOfCallee(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning callee,
) {
    if (callee.isSymbol)
        return elaboration.symbolOf(callee).instance;
    if (!callee.isFunction)
        return InstanceIndex.init;
    const instance = elaboration.functionAt(callee.function_).instance;
    return elaboration.instance(instance).outer;
}


// The value that a function, which is a member of the struct `type` and whose
// name is at `node`, is called on when the source names none, or null.
private Nullable!Value receiverFor(Reading)(
    ref Reading reading,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: isInContext, thisValue;
    import snakebite.frontends.rules.withs: subjectFor;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const name = reading.node(node).kind == Node.Kind.instance
        ? reading.firstChild(node)
        : node;
    const subject = subjectFor(
        reading,
        name,
        (in Type subject) => hasMembersOf(*elaboration, subject, type),
    );
    if (!subject.isNull)
        return subject;
    const this_ = thisValue(reading, node);
    const isOwn = !this_.isNull
        && hasMembersOf(*elaboration, this_.get.type, type);
    const isPlainName = reading.node(name).kind != Node.Kind.dot;
    if (!isOwn && isPlainName && isInContext(reading, node))
        reading.notImplemented(
            node,
            "a member of the struct around a function in a struct",
        );
    return isOwn ? this_ : Nullable!Value.init;
}


// Whether a value of `type` has the members that `owner` declares: `type` is
// `owner`, or a class that derives from it.
private bool hasMembersOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in Type owner,
) {
    import snakebite.frontends.rules.classes: isSameOrBase;

    if (type.unqualified == owner)
        return true;
    return elaboration.kindOf(type).isClassOrInterface
        && elaboration.kindOf(owner).isClassOrInterface
        && isSameOrBase(elaboration, owner, type);
}


// The value of the template with arguments at `node`, a function that is called
// with no parentheses. It is a member, or `isOneOfProperties` is true for it.
// Null when it is a member that is not called on a value.
package Nullable!Value calledInstance(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const isMember =
        reading.node(reading.firstChild(node)).kind == Node.Kind.dot;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const firstCalled = elaboration.callArguments.length;
    const truncated = elaboration.startCallArguments;
    scope held = elaboration.startHolding;
    const firstHeld = held.first;
    const callee = calleeOf(reading, node, node);
    if (reading.isInvalid)
        return Value.init.nullable;
    if (isMember && elaboration.callArguments.length == firstCalled)
        return Nullable!Value.init;
    return callOf(reading, node, callee, firstHeld, firstCalled).nullable;
}


// Whether `template_` is more than one function, and the first one is a
// `@property`: then a call decides which one a name with no parentheses means.
pragma(inline, true)
package bool isOneOfProperties(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning template_,
) {
    if (!template_.isSymbol)
        return false;
    const set = elaboration.symbolOf(template_);
    if (set.isAlone)
        return false;
    const first =
        &elaboration.scopeOf(set.module_).template_(set.template_);
    return !first.nextOverload.isNone && first.isFunction
        && first.attributes.isProperty;
}


// What the callee `a.b` at `node` means. When `a` is a value, it becomes the
// first argument of the call.
private Callee calledMember(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.entities: receiverOf;
    import snakebite.frontends.rules.variables: storedVariable;

    const receiver = receiverOf(reading, node);
    if (reading.isInvalid)
        return Callee(Meaning.invalid);
    if (!receiver.pointer.isNull)
        return calledValue(reading, node, receiver.pointer.get);
    if (receiver.callee.isVariable)
        return calledValue(
            reading,
            node,
            storedVariable(reading, receiver.callee.variable, node),
        );
    if (receiver.value.isNull)
        return ofThis(reading, receiver.callee, node);
    reading.elaboration.addCallArgument(
        CallArgument(receiver.value.get, receiver.node),
    );
    return Callee(
        receiver.callee,
        receiver.isMember,
        isSuper(reading, receiver.node),
    );
}


private bool isSuper(Reading)(ref Reading reading, in NodeIndex node) {
    return reading.node(node).kind == Node.Kind.super_;
}


// Reads the arguments of the call at `node`, which come after the callee.
// The result of an instruction gets its place when the call is written.
// `Elaboration.callArguments` has the arguments of the call from `firstCalled`
// on. `callee` is what the call calls, or none. The code of what comes before
// the arguments starts at `start`.
private bool readArguments(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in uint firstCalled,
    in Callee callee,
    in Reading.Mark start,
) {
    const calleeNode = reading.firstChild(node);
    return readArguments(
        reading,
        node,
        reading.source.childrenAfter(node, calleeNode),
        firstCalled,
        callee,
        start,
    );
}


private bool readArguments(Reading, Arguments)(
    ref Reading reading,
    in NodeIndex node,
    Arguments arguments,
    in uint firstCalled,
    in Callee callee,
    in Reading.Mark start,
) {
    import snakebite.frontends.rules.entities: sequenceAt;
    import snakebite.frontends.rules.lifetimes: checkEnd, StoredValue;
    import snakebite.frontends.rules.order: canAssign;
    import snakebite.frontends.rules.typetable: isAggregate;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // `auto`: each argument makes it greater.
    auto number = elaboration.callArguments.length - firstCalled
        - callee.hasReceiver;
    // The code of a receiver, or null.
    Nullable!CodeBefore codeBefore;
    if (callee.hasReceiver)
        codeBefore = CodeBefore.since(reading, start, firstCalled);
    // What `functionParameters` in `expressionsem.d` of dmd finds: after a
    // value that the function destroys, an argument comes that can throw. The
    // code for the arguments up to that one then comes before all other code of
    // the call.
    // `a.f(b)` can have the first argument before the callee.
    const hasFirst = !callee.hasReceiver && number != 0;
    // `auto`: each argument can change it.
    auto hasDestroyed = hasFirst
        && isDestroyedByCall(
            reading,
            callee.meaning,
            /*number*/ 0,
            elaboration.callArguments[firstCalled].value,
        );
    const objectRead = readOfObject(reading, callee, firstCalled, start);
    foreach (written; arguments) {
        const argument = unmixed(reading, written);
        if (reading.isInvalid)
            return false;
        const sequence = sequenceAt(reading, argument);
        const isItem = sequence.isSequence;
        enum numOfOther = 1;
        const numItems =
            isItem ? elaboration.itemsOf(sequence).length : numOfOther;
        foreach (item; 0 .. numItems) {
            const before = reading.mark;
            const numBefore = elaboration.callArguments.length;
            const canChange =
                numBefore != firstCalled && canAssign(reading, argument);
            foreach (i; firstCalled .. numBefore) {
                const earlier = &elaboration.callArguments[i].value;
                const isAffected = canChange || earlier.access != Access.direct;
                if (earlier.isShared && isAffected)
                    keepBefore(
                        reading,
                        callee,
                        firstCalled,
                        i,
                        objectRead,
                        argument,
                    );
            }
            // `auto`: the call can get a copy.
            auto value = isItem
                ? itemOperand(reading, sequence, item, argument)
                : writtenOperand(reading, callee, number, argument);
            if (reading.isInvalid)
                return false;
            const canNeedAddress = value.isAddressUnknown
                && takenBy(*elaboration, callee.meaning, number, value)
                    != Taken.value;
            if (canNeedAddress)
                reading.notImplemented(argument, "this argument of a call");
            // An array can become a slice of itself, which is no copy.
            const isInPrefix =
                hasDestroyed && canThrowSince(reading, before, value, argument);
            const isCopied = value.isShared
                && elaboration.kindOf(value.type).isAggregate
                && hasLifetime(reading, value.type)
                && takenBy(*elaboration, callee.meaning, number, value)
                    == Taken.value;
            const isDestroyed =
                isDestroyedByCall(reading, callee.meaning, number, value);
            hasDestroyed = hasDestroyed || isDestroyed;
            ++number;
            // An exception in a later argument destroys it in its place.
            if (isDestroyed && value.isConstant) {
                value = reading.owned(value);
                addUnowned(reading, value, argument);
            }
            // D copies it before it evaluates the next one.
            if (isCopied) {
                value = argumentOf(reading, value, argument);
                addUnowned(reading, value, argument);
            }
            elaboration.addCallArgument(CallArgument(value, argument));
            if (!isInPrefix)
                continue;
            const firstArgument = firstCalled + callee.hasReceiver;
            foreach (i; firstArgument .. elaboration.callArguments.length)
                elaboration.callArguments[i].isInPrefix = true;
            // The last one has a variable that dmd never destroys.
            foreach (i; firstArgument .. elaboration.callArguments.length - 1) {
                const earlier = elaboration.callArguments[i];
                const index = i - firstArgument;
                if (!isDestroyedByCall(
                        reading, callee.meaning, index, earlier.value))
                    continue;
                reading.protectUntilHere(earlier.value);
                checkEnd(
                    reading,
                    StoredValue(earlier.value.type, /*place*/ 0, argument),
                );
            }
            if (!codeBefore.isNull)
                codeBefore.get.moveToEnd(reading, node, firstCalled);
        }
    }
    return true;
}


// The value of `argument`, the expression that a call of `callee` has for the
// parameter `number`.
pragma(inline, true)
private Value writtenOperand(Reading)(
    ref Reading reading,
    in Callee callee,
    in uint number,
    in NodeIndex argument,
) {
    import snakebite.frontends.rules.arrayliterals: literalAsOneOf;
    import snakebite.frontends.rules.expressions: AllowsNoreturn, foldedOperand;

    const parameter = parameterForLiteral(reading, callee, number, argument);
    if (!parameter.isNull)
        return literalAsOneOf(reading, argument, [parameter.get]);
    // `auto`: folding the entire argument to a constant leaves only a value.
    auto value = foldedOperand(reading, argument, AllowsNoreturn.yes);
    if (value.isConstant && value.losesPlaceWhenFolded)
        value.dropAddress;
    return value;
}


// The value of the item `index` of `sequence`, which is at `node`, an operand.
private Value itemOperand(Reading)(
    ref Reading reading,
    in Meaning sequence,
    in size_t index,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: itemValue;

    const item = reading.elaboration.itemsOf(sequence)[index];
    // It is for this expression only, which is no literal.
    reading.takeWanted;
    // D refuses a type here.
    if (item.isType)
        return reading.invalid;
    const value = itemValue(reading, item, node);
    return value.isUsable ? value : reading.invalid;
}


// The type of the parameter `index` of `callee` when the argument at `node` is
// an array literal, which D can convert to it element by element. Null for
// another argument, and when `callee` can mean more than one function.
private Nullable!Type parameterForLiteral(Reading)(
    ref Reading reading,
    in Callee callee,
    in uint index,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.plainfunctions: isOneFunction;
    import snakebite.frontends.rules.requests: plainFunction;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (reading.node(node).kind != Node.Kind.arrayLiteral
            || !callee.meaning.isSymbol)
        return Nullable!Type.init;
    const set = elaboration.symbolOf(callee.meaning);
    if (!isOneFunction(*elaboration, set))
        return Nullable!Type.init;
    const function_ = plainFunction(
        *elaboration,
        reading.source,
        node,
        set,
        set.template_,
    );
    if (!function_.isFunction)
        return Nullable!Type.init;
    const parameters = elaboration
        .parametersOf(elaboration.functionAt(function_.function_));
    const isKnown = index < parameters.length && !parameters[index].isRef
        && !elaboration.hasInout(parameters[index].type);
    return isKnown
        ? Nullable!Type(parameters[index].type)
        : Nullable!Type.init;
}


// Whether a call of `callee` can destroy `argument`, its argument `index`
// without the value that a member is called on.
private bool isDestroyedByCall(Reading)(
    ref Reading reading,
    in Meaning callee,
    in uint index,
    in Value argument,
) {
    import snakebite.frontends.rules.lifetimes: isDestroyed;
    import snakebite.frontends.rules.typetable: isAggregate;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    return elaboration.kindOf(argument.type).isAggregate
        && isDestroyed(reading, argument.type)
        && takenBy(*elaboration, callee, index, argument) != Taken.place;
}


// Whether dmd takes `argument`, at `node`, whose code came since `before`, as
// one that can throw. dmd gives a value with a destructor a variable, whose end
// can throw too, but not a value that something takes, and not an argument that
// is itself a literal or the result of a function (`addDtorHook` in
// `expressionsem.d`).
private bool canThrowSince(Reading)(
    ref Reading reading,
    in Reading.Mark before,
    in Value argument,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.functions: isBroken;
    import snakebite.frontends.rules.lifetimes: Live, throwingOfEnd;

    if (isBroken(reading, node, reading.throwingSince(before)))
        return true;
    const hasNoVariable = argument.isLiteral || argument.isResult;
    foreach (i; reading.numLivesAt(before) .. reading.numLives) {
        const live = reading.live(i);
        const isCounted = live.state != Live.State.moved
            && !(hasNoVariable && live.isNewOne(argument));
        if (isCounted
                && isBroken(reading, node, throwingOfEnd(reading, live.value)))
            return true;
    }
    return false;
}


// The code of the receiver of a call: the value that a member is called on. dmd
// evaluates some arguments before it.
private struct CodeBefore {
    private CodeWriter.Part _code;
    private Value _receiver;
    // The values that it has to destroy.
    private uint _firstLive;
    private uint _numLives;

    // The code since `start`, which gives the receiver: the one at
    // `firstCalled` in `Elaboration.callArguments`.
    private static CodeBefore since(Reading)(
        ref Reading reading,
        in Reading.Mark start,
        in uint firstCalled,
    ) {
        const firstLive = reading.numLivesAt(start);
        return CodeBefore(
            reading.codeSince(start),
            reading.elaboration.callArguments[firstCalled].value,
            firstLive,
            reading.numLives - firstLive,
        );
    }

    // Moves the code after the one of the arguments, which are those after the
    // receiver, at `firstCalled` in `Elaboration.callArguments`. The full
    // expression then destroys the values of the two in the other order. The
    // call is at `node`.
    private void moveToEnd(Reading)(
        ref Reading reading,
        in NodeIndex node,
        in uint firstCalled,
    ) {
        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        // An argument before the last one could change where the receiver is.
        if (!elaboration.callArguments[firstCalled].value.hasPlaceOf(_receiver))
            reading.notImplemented(
                node,
                "a call with arguments that dmd evaluates before its receiver",
            );
        foreach (i; firstCalled + 1 .. elaboration.callArguments.length)
            elaboration.callArguments[i].value =
                reading.settled(elaboration.callArguments[i].value);
        static if (Reading.hasCode)
            _code = CodeWriter.Part(
                reading.exchange(_code.first, _code.end),
                reading.position,
            );
        _firstLive = reading.exchangeLives(_firstLive, _numLives);
    }
}


// When a call reads the reference to the object that it is of. dmd reads it
// after the arguments, but an expression with an effect runs before them
// (`callfunc` of `e2ir.d`).
private enum ObjectRead {
    beforeArguments,
    afterArguments,
    unknown,
}


// That of the call of `callee`, whose first argument, the one at `firstCalled`
// in `Elaboration.callArguments`, has its code since `start`.
private ObjectRead readOfObject(Reading)(
    ref Reading reading,
    in Callee callee,
    in uint firstCalled,
    in Reading.Mark start,
) {
    import snakebite.frontends.rules.order: isOwnName;

    if (!callee.hasReceiver)
        return ObjectRead.beforeArguments;
    // `auto`: the elaboration gives no `const` access to it.
    auto elaboration = reading.elaboration;
    const object = &elaboration.callArguments[firstCalled];
    if (!object.value.isShared
            || !elaboration.kindOf(object.value.type).isClassOrInterface)
        return ObjectRead.beforeArguments;
    const node = unmixed(reading, object.node);
    const kind = reading.node(node).kind;
    const isName = (kind.isOwnName || kind == Node.Kind.name)
        && !object.value.isOfCall;
    if (isName || !reading.codeSince(start).hasCode)
        return ObjectRead.afterArguments;
    return reading.certainlyRunsOnceSince(start)
        ? ObjectRead.beforeArguments
        : ObjectRead.unknown;
}


// Makes the argument `index` of a call of `callee`, whose arguments start at
// `firstCalled`, one that the code of the argument at `later` cannot change.
// `objectRead` says when the call reads the object that it is of.
private void keepBefore(Reading)(
    ref Reading reading,
    in Callee callee,
    in uint firstCalled,
    in uint index,
    in ObjectRead objectRead,
    in NodeIndex later,
) {
    import snakebite.frontends.rules.order:
        canAssign, hold, placedBefore;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const argument = &elaboration.callArguments[index];
    // The function takes the place of the value that it is called on, or a copy
    // of the reference to an object.
    const isOfPlace = callee.hasReceiver && index == firstCalled
        && !elaboration.kindOf(argument.value.type).isClassOrInterface;
    const isObject = callee.hasReceiver && index == firstCalled && !isOfPlace;
    if (isObject && objectRead == ObjectRead.afterArguments)
        return;
    if (isObject && objectRead == ObjectRead.unknown
            && canAssign(reading, later))
        reading.notImplemented(
            later,
            "an argument that can change the object of the call",
        );
    const number = index - firstCalled - callee.hasReceiver;
    const ofReceiver = isObject ? Taken.value : Taken.place;
    const taken = isOfPlace || isObject
        ? ofReceiver
        : takenBy(*elaboration, callee.meaning, number, argument.value);
    if (taken != Taken.place && hasLifetime(reading, argument.value.type)) {
        // Only the call copies it.
        if (canAssign(reading, later))
            reading.notImplemented(
                later,
                "a change after an argument that is copied",
            );
        return;
    }
    final switch (taken) with (Taken) {
        case value: {
            // Not `auto`, which is `const` here: it gets a place that stays.
            Value held = argument.value;
            hold(reading, held, later);
            elaboration.callArguments[index].value = held;
            break;
        }
        case place:
            elaboration.callArguments[index].value =
                placedBefore(reading, argument.value, later);
            break;
        case unknown: {
            if (!argument.kept.isNull)
                break;
            // Not `auto`, for the same reason.
            Value kept = argument.value;
            hold(reading, kept, later);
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


// What a call of `callee` takes of `argument`, its argument `index` without the
// value that a member is called on.
private Taken takenBy(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning callee,
    in uint index,
    in Value argument,
) {
    const isArray =
        elaboration.kindOf(argument.type) == TypeTable.Kind.staticArray;
    if (callee.isFunction) {
        const function_ = elaboration.functionAt(callee.function_);
        const number = index + function_.hasThis;
        if (number >= function_.numParameters)
            return Taken.value;
        const parameter = elaboration.parametersOf(function_)[number];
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
        const canHaveAddress =
            argument.hasAddress || argument.isAddressUnknown;
        uint number;
        foreach (parameter; scope_.calledWith(each)) {
            // One parameter can stand for a sequence of them.
            const isOther = scope_.template_(each).isVariadic
                ? number++ > index
                : number++ != index;
            if (isOther)
                continue;
            const isRef =
                scope_.node(parameter).passedAs.isRefFor(canHaveAddress);
            canBePlace = canBePlace || isRef || isArray;
            canBeValue = canBeValue || !isRef;
        }
    }
    if (canBePlace && canBeValue)
        return Taken.unknown;
    return canBePlace ? Taken.place : Taken.value;
}


// The value of a call with no parentheses at `node` of `callee`, which is a
// symbol or a function. `first` is the first argument, or null when the source
// has none.
package Value callWithoutParentheses(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Meaning callee,
    in Nullable!Value first = Nullable!Value.init,
    in HasReceiver hasReceiver = HasReceiver.no,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const firstCalled = elaboration.callArguments.length;
    const truncated = elaboration.startCallArguments;
    // `auto`: `this` can take the place of a missing value.
    auto called = Callee(callee, hasReceiver);
    if (first.isNull)
        called = ofThis(reading, callee, node);
    else {
        // The code that copies or destroys a value is at any node.
        const isWritten = reading.node(node).kind == Node.Kind.dot;
        const valueNode = isWritten ? reading.firstChild(node) : node;
        called.isOfNamedClass = isSuper(reading, valueNode);
        elaboration.addCallArgument(CallArgument(first.get, valueNode));
    }
    const numArguments =
        elaboration.callArguments.length - firstCalled - called.hasReceiver;
    if (node == reading.target && !reading.assigned.isNone
            && canTakeMore(*elaboration, callee, numArguments)
            && takesAssigned(reading, node, called, firstCalled))
        reading.notImplemented(node, "an assignment that calls a function");
    if (reading.isInvalid)
        return Value.init;
    return callOf(reading, node, called, elaboration.numHeld, firstCalled);
}


// The value of a call of the template `member` of druntime, which the compiler
// makes for the expression at `node`.
package Value callOfObject(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in ObjectMember member,
    in Value[] arguments,
) {
    const Type[0] noTypes;
    return callOfObject(reading, node, member, noTypes, arguments);
}


// As above, for the template with the arguments `types`.
package Value callOfObject(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in ObjectMember member,
    in Type[] types,
    in Value[] arguments,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const firstCalled = elaboration.callArguments.length;
    const truncated = elaboration.startCallArguments;
    foreach (argument; arguments)
        elaboration.addCallArgument(CallArgument(argument, node));
    return callOfObject(reading, node, member, types, firstCalled);
}


// As above, where the arguments are those that `Elaboration.callArguments` has
// from `firstCalled` on.
package Value callOfObject(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in ObjectMember member,
    in Type[] types,
    in uint firstCalled,
) {
    import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
    import snakebite.frontends.rules.names: objectMeaning;

    // The interpreter of dmd has rules of its own for these operations.
    stopNext(reading, node, StoppedOperation.druntimeFunction);
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const callee = Callee(objectMeaning(*elaboration, member));
    scope held = elaboration.startHolding;
    const firstHeld = held.first;
    foreach (type; types)
        elaboration.hold(Meaning(type));
    return callOf(reading, node, callee, firstHeld, firstCalled);
}


// Whether a function that `callee` can mean has more than `numArguments`
// parameters, without `this`.
private bool canTakeMore(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning callee,
    in uint numArguments,
) {
    import std.algorithm.searching: any;

    if (callee.isFunction) {
        const function_ = elaboration.functionAt(callee.function_);
        return function_.numParameters - function_.hasThis > numArguments;
    }
    if (!callee.isSymbol)
        return false;
    const symbol = elaboration.symbolOf(callee);
    const scope_ = elaboration.scopeOf(symbol.module_);
    return elaboration
        .overloadsOf(symbol)
        .any!(each => scope_.template_(each).isVariadic
            || scope_.template_(each).numCalledWith > numArguments);
}


// Whether a function that `callee` means takes the value of the assignment to
// the expression at `node` as its last argument. `Elaboration.callArguments`
// has the other ones from `firstCalled` on.
private bool takesAssigned(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Callee callee,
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
    const assigned = unmixed(reading, reading.assigned);
    elaboration.addCallArgument(CallArgument(value, assigned));
    const called = callee.meaning.isFunction
        ? callee.meaning
        : calledMeaning(
            *elaboration,
            reading.source,
            node,
            callee.meaning,
            elaboration.numHeld,
            firstCalled,
            callee.hasReceiver,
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
        const isThis = function_.hasThis && i == 0;
        passed(checking, argument, type, parameter.isRef, isThis);
    }
    return !checking.isInvalid;
}


// The value of the call at `node` of `callee` with the arguments that
// `Elaboration.callArguments` has from `firstCalled` on, and with the
// arguments for the template that are held from `firstHeld` on.
private Value callOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Callee callee,
    in uint firstHeld,
    in uint firstCalled,
) {
    const value = validCall(reading, node, callee, firstHeld, firstCalled);
    if (!reading.isInvalid)
        return value;
    // D gives the elements of a literal the type that the parameter needs, and
    // the search for the function saw the type of the literal alone.
    const called = reading.elaboration.callArguments.items[firstCalled .. $];
    foreach (argument; called)
        if (reading.node(argument.node).kind == Node.Kind.arrayLiteral)
            reading.notImplemented(
                argument.node,
                "an array literal as an argument of such a call",
            );
    return value;
}


// As above, but the call can have an argument that D converts.
private Value validCall(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Callee callee,
    in uint firstHeld,
    in uint firstCalled,
) {
    import snakebite.frontends.rules.overloads: infersArguments;
    import snakebite.frontends.rules.requests: calledMeaning;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const meaning = callee.meaning;
    if (!callee.pointer.isNull)
        return invokedThrough(
            reading,
            node,
            meaning.function_,
            callee.pointer.get,
            firstCalled,
        );
    if (meaning.isType || meaning.isSequence || meaning.isValue)
        reading.notImplemented(node, "a call of this callee");
    if (meaning.isFunction)
        return invoked(reading, node, callee, firstCalled);
    if (!meaning.isSymbol)
        return reading.invalid;
    if (!isFunctionSymbol(*elaboration, meaning))
        reading.notImplemented(node, callOfTemplate);
    const numExplicit = elaboration.numHeld - firstHeld;
    const called = calledMeaning(
        *elaboration,
        reading.source,
        node,
        meaning,
        firstHeld,
        firstCalled,
        callee.hasReceiver,
    );
    if (!called.isValid)
        return reading.invalid;
    const function_ = elaboration.functionAt(called.function_);
    const infers = infersArguments(
        *elaboration,
        elaboration.symbolOf(meaning),
        elaboration.templateOf(function_.instance),
        numExplicit,
    );
    return invoked(reading, node, callee.with_(called), firstCalled, infers);
}


// The value of the call at `node` of `callee`, which is a function. The
// arguments are as for `callOf`.
private Value invoked(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Callee callee,
    in uint firstCalled,
    in bool infers = false,
) {
    import snakebite.frontends.rules.entities: isAmongMembers;
    import snakebite.frontends.rules.functions: isInferred;
    import snakebite.frontends.rules.nativecalls:
        isUntypedVariadicOfC, promoted;
    import snakebite.frontends.syntax.representation: Template;
    import std.algorithm.comparison: max;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const index = callee.meaning.function_;
    // D refuses only a constructor that calls itself.
    if (callee.isOfOwnObject && index == reading.function_)
        return reading.invalid;
    if (!isReady(reading, node, index))
        return reading.invalid;
    const function_ = elaboration.functionAt(index);
    const template_ = &elaboration.templateOf(function_.instance);
    if (template_.attributes.isDisabled)
        return reading.invalid;
    if (function_.hasThis && !callee.hasReceiver) {
        // The type of such a call needs no value in D. A default argument of a
        // static member is an error for D only when a call uses it.
        const canBeValid = elaboration.isInTypeof
            || isOfStaticDeclaration(reading) || isAmongMembers(reading);
        if (canBeValid)
            reading.notImplemented(
                node,
                "a call of a member with no value",
            );
        return reading.invalid;
    }
    if (function_.hasThis && keepsPlace(*elaboration, function_))
        reading.notImplemented(
            node,
            "a constructor that is `return` or has such a `ref` parameter",
        );
    if (callee.hasReceiver && !function_.hasThis)
        dropReceiver(reading, node, firstCalled);
    const numGiven = elaboration.callArguments.length - firstCalled;
    const isVariadic = isUntypedVariadicOfC(*template_);
    const hasExtra = template_.extraArguments != Template.ExtraArguments.none;
    if (hasExtra && !isVariadic)
        reading.notImplemented(node, "a call of this variadic function");
    if (function_.numParameters < numGiven && !isVariadic)
        return reading.invalid;
    foldArgumentPlaces(*elaboration, function_, firstCalled, infers);
    // One that druntime has.
    const neverReturns = function_.returnType.isAny(BasicType.noreturn_);
    const isLeaving = function_.isCompiled && reading.leavingCall == node
        && neverReturns;
    static if (Reading.hasCode) {
        if (!function_.notRunnable.isNone && !isLeaving)
            elaboration.scopeOf(function_.instance).notImplemented(
                function_.notRunnable,
                "a call of a function with this parameter or result",
            );
    }
    const actual = inoutOf(reading, node, function_, firstCalled);
    foreach (i; numGiven .. function_.numParameters) {
        const default_ = defaultArgument(reading, node, function_, i);
        if (reading.isInvalid)
            return Value.init;
        elaboration.addCallArgument(default_);
    }

    if (function_.hasContext && !canGetContext(reading, node, index))
        return reading.invalid;
    const reachesCall = argumentsCanFinish(*elaboration, firstCalled);
    const owners = passArguments(
        reading, function_, actual, firstCalled, reachesCall,
    );
    foreach (i; function_.numParameters .. numGiven) {
        if (reading.isInvalid)
            return Value.init;
        const argument = elaboration.callArguments[firstCalled + i];
        elaboration.callArguments[firstCalled + i].value =
            promoted(reading, argument);
    }
    if (reading.isInvalid)
        return Value.init;
    const canBePure = (function_.findings.pure_ == Finding.kept
            && function_.findings.nothrow_ == Finding.kept)
        || isInferred(*elaboration, index);
    if (canBePure)
        reading.addPureCall(node);
    else
        reading.addEffect;
    reading.addStackStore;
    // dmd takes a call of a function in its own body as one that cannot throw.
    if (function_.findings.nothrow_ != Finding.kept
            && index != reading.function_)
        addThrowOf(reading, index);

    const type = withActual(*elaboration, function_.returnType, actual);
    if (!reachesCall)
        return function_.returnsPlace
            ? withReturnedPlace(Value.unreachableStorage(type), owners.isAnyOwn)
            : Value.unreachable(type);
    const given = GivenArguments(
        firstCalled,
        max(function_.numParameters, numGiven),
    );
    if (function_.isCompiled)
        stopNext(reading, node, StoppedOperation.compiledFunction);
    // Most functions are not of a class.
    const slot = function_.hasObject
        ? tableSlotFor(reading, node, callee)
        : Nullable!uint.init;
    // `auto`: it gets the owner of what it refers to.
    const emittedType = neverReturns ? Type(BasicType.void_) : type;
    auto result = resultOfCall(reading, node, index, slot, emittedType, given);
    if (neverReturns)
        return Value.unreachable;
    if (type.isAny(BasicType.void_))
        return Value.init;
    if (function_.returnsPlace)
        return ofPlaceReturned(result.place, type, owners.isAnyOwn);
    const canRefer = owners.isAnyOwn && !type.isBasic
        && canHoldAddress(*elaboration, innermost(elaboration.types, type));
    if (canRefer)
        result.points = ownerOfResult(reading, index, owners);
    addUnowned(reading, result, node);
    return result;
}


// The word of the virtual table that has the function which the call at `node`
// of `callee`, one of an object of a class, calls. Null for a call of the
// function itself.
private Nullable!uint tableSlotFor(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Callee callee,
) {
    import snakebite.frontends.rules.classes: tableSlotOf;
    import snakebite.frontends.rules.functions: isWithoutBody;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const index = callee.meaning.function_;
    // Nothing makes an object at compile time yet.
    stopNext(reading, node, StoppedOperation.objectMember);
    const slot = callee.isOfNamedClass
        ? Nullable!uint.init
        : tableSlotOf(*elaboration, index);
    if (!slot.isNull)
        return slot;
    if (isWithoutBody(*elaboration, elaboration.functionAt(index)))
        reading.notImplemented(
            node,
            "a direct call of an `abstract` function with no body",
        );
    return Nullable!uint.init;
}


// Whether the function `index`, which gets a context, can get it at the call at
// `node`.
private bool canGetContext(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in FunctionIndex index,
) {
    import snakebite.frontends.rules.closures: hasFrame, reachesCallee;
    import snakebite.frontends.syntax.representation: Template;

    if (hasFrame(reading))
        return reachesCallee(reading, index, node);
    // The code that uses the context of a literal stops when it runs.
    const instance = reading.elaboration.functionAt(index).instance;
    const isLiteral = reading.elaboration.templateOf(instance).form
        == Template.Form.literal;
    if (Reading.hasCode && !isLiteral)
        reading.notImplemented(
            node,
            "a function in a function that runs while the program compiles",
        );
    return true;
}


// The code gets a call of the function `index`, which is not `nothrow` as far
// as the rules know.
private void addThrowOf(Reading)(ref Reading reading, in FunctionIndex index) {
    import snakebite.frontends.rules.functions: isInferred;

    // `auto`: a question to it can change it.
    auto elaboration = reading.elaboration;
    const function_ = elaboration.functionAt(index);
    const isKnown = function_.state == DeclaredFunction.State.valid
        || !isInferred(*elaboration, index);
    if (isKnown)
        reading.addThrow(function_.findings.nothrow_);
    else if (function_.state == DeclaredFunction.State.inProgress)
        reading.addThrow(Finding.unknown);
    else
        reading.addOpenCall(index);
}


// The value of a call through `pointer`, where `index` is the function that has
// what its type says. The arguments are as for `callOf`.
private Value invokedThrough(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in FunctionIndex index,
    in FunctionPointer pointer,
    in uint firstCalled,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const function_ = elaboration.functionAt(index);
    const numGiven = elaboration.callArguments.length - firstCalled;
    if (numGiven != function_.numParameters)
        return reading.invalid;
    foldArgumentPlaces(*elaboration, function_, firstCalled);
    reading.findings.addCall(function_.findings);
    const reachesCall =
        !pointer.place.isNull && argumentsCanFinish(*elaboration, firstCalled);
    passArguments(
        reading, function_, Nullable!Qualifiers.init, firstCalled, reachesCall,
    );
    if (reading.isInvalid)
        return Value.init;
    reading.addEffect;
    reading.addStackStore;
    if (function_.findings.nothrow_ != Finding.kept)
        reading.addThrow(function_.findings.nothrow_);
    const type = function_.returnType;
    if (!reachesCall)
        return Value.unreachable(type);
    const neverReturns = type.isAny(BasicType.noreturn_);
    const emittedType = neverReturns ? Type(BasicType.void_) : type;
    const through = Nullable!FunctionPointer(pointer);
    // The next code gives the function its arguments, or calls it.
    stopNext(reading, node, StoppedOperation.pointerCall);
    const place = writeCall(
        reading,
        node,
        index,
        /*slot*/ Nullable!uint.init,
        emittedType,
        firstCalled,
        through,
    );
    if (neverReturns)
        return Value.unreachable;
    if (type.isAny(BasicType.void_))
        return Value.init;
    const result = Value.ofNew(place, type);
    addUnowned(reading, result, node);
    return result;
}


// Fold the arguments as for the selected function. Deduction can keep an
// address for a reference parameter of that function.
private void foldArgumentPlaces(Lookup)(
    ref Elaboration!Lookup elaboration,
    ref const(DeclaredFunction) function_,
    in uint firstCalled,
    in bool infers = false,
) {
    const parameters = elaboration.parametersOf(function_);
    foreach (i, ref argument; elaboration.callArguments.items[firstCalled .. $]) {
        if (function_.hasThis && i == 0)
            continue;
        const keepsPlace = infers && i < parameters.length
            && parameters[i].isRef;
        argument.value.addressable =
            argument.value.addressable.forCall(keepsPlace);
    }
}


// Writes the call of the function `index`, or of the one that the word `slot`
// of the virtual table has. It returns `type` and gets the values that
// `passArguments` made. Gives the result, or the place that the function
// returns.
private Value resultOfCall(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in FunctionIndex index,
    in Nullable!uint slot,
    in Type type,
    in GivenArguments given,
) {
    import snakebite.frontends.rules.nativecalls: writeNativeCall;

    // `auto`: a call can give it a plan.
    auto function_ = &reading.elaboration.functionAt(index);
    static if (Reading.hasCode)
        if (function_.isCompiled && slot.isNull)
            return writeNativeCall(reading, index, type, given);
    const place = writeCall(reading, node, index, slot, type, given.first);
    return function_.returnsPlace
        ? Value.ofStorage(place, type)
        : reading.lastResult(type);
}


// Whose storage the result of the function `index` refers to, for D: a function
// can return the address of the argument of a `ref` parameter or of the value
// that it is called on. D sees that in a `return` parameter and in the body of
// a function that it infers the attributes of. It permits the return of an
// argument with no `ref`.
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
    const scope_ = elaboration.scopeOf(instance);
    const template_ = elaboration.instance(instance).template_;
    const isMarked = saysWhere(scope_, template_)
        || scope_.template_(template_).attributes.givesObject;
    const isInferring = isInferred(*elaboration, index);
    if (!isMarked && !isInferring)
        return Owner.other;
    // `@safe` code cannot return a slice of a `ref` parameter.
    if (passed.hasSliceOfCaller && reading.isWrittenSafe)
        return Owner.unknown;
    // Outside a `@safe` function, D lets a function return what a parameter
    // that takes a value refers to.
    const isInSafe = reading.promises.safety == Safety.safe;
    if (!isInSafe && passed.byReference == Owner.other)
        return Owner.other;
    // This frontend does not know which parameter has the attribute.
    if (isMarked)
        return Owner.unknown;
    // D reads the body of such a function before the first call.
    if (!readNow(*elaboration, index))
        return Owner.other;
    const callee = elaboration.functionAt(index);
    if (callee.state == DeclaredFunction.State.inProgress)
        return Owner.unknown;
    if (!callee.findings.givesAddress)
        return Owner.other;
    return isInSafe ? Owner.unknown : passed.byReference;
}


// Whether the expression is in the declaration of a static function, as a
// default argument is, and not in its body.
private bool isOfStaticDeclaration(Reading)(ref Reading reading) {
    const instance = reading.source.instance;
    if (instance.isNone)
        return false;
    // `auto`: the elaboration gives no `const` access to it.
    auto elaboration = reading.elaboration;
    return elaboration.instance(instance).result == Meaning.inProgress
        && elaboration.templateOf(instance).attributes.isStatic;
}


// Whether `function_` is a constructor whose value can have the address of its
// own place or of an argument. D says so with `return`.
private bool keepsPlace(Lookup)(
    ref Elaboration!Lookup elaboration,
    ref const(DeclaredFunction) function_,
) {
    import snakebite.frontends.rules.constructors: isConstructor;
    import std.algorithm.searching: any;
    import std.range: dropOne;

    const scope_ = elaboration.scopeOf(function_.instance);
    const template_ = elaboration.instance(function_.instance).template_;
    if (!isConstructor(scope_, template_))
        return false;
    if (scope_.template_(template_).attributes.givesObject)
        return true;
    return saysWhere(scope_, template_) && elaboration
        .parametersOf(function_).dropOne.any!(each => each.isRef);
}


// Whether a parameter of the function says where the address in its argument
// can go.
private bool saysWhere(in Scope scope_, in TemplateIndex function_)
    @safe @nogc nothrow pure
{
    import std.algorithm.searching: any;

    return scope_.calledWith(function_).any!((node) {
        const storage = scope_.storageOf(node);
        return storage.isScope || storage.isReturn;
    });
}


// Takes the first argument from `firstCalled` on out of the arguments of the
// innermost call: a `static` function gets no value that it is called on.
private void dropReceiver(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in uint firstCalled,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    kept(reading, elaboration.callArguments[firstCalled].value, node);
    const last = elaboration.callArguments.length - 1;
    foreach (i; firstCalled .. last)
        elaboration.callArguments[i] = elaboration.callArguments[i + 1];
    elaboration.callArguments.truncate(last);
}


// What a function that returns `ref` gives. `isOfOwn` says whether the function
// can get the address of storage of the function that has the call.
private Value ofPlaceReturned(
    in size_t place,
    in Type type,
    in bool isOfOwn,
) @safe @nogc nothrow pure {
    return withReturnedPlace(Value.ofStorage(place, type), isOfOwn);
}


private Value withReturnedPlace(Value value, in bool isOfOwn)
    @safe @nogc nothrow pure
{
    value.owner = isOfOwn ? Owner.unknown : Owner.other;
    value.path = Path(Path.Kind.referent);
    value.isOfCall = true;
    return value;
}


// What `inout` in the types of `function_` stands for in the call at `node`,
// or null when no argument says it.
private Nullable!Qualifiers inoutOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    ref const(DeclaredFunction) function_,
    in uint firstCalled,
) {
    import std.algorithm.comparison: min;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    Nullable!Qualifiers result;
    const numGiven = elaboration.callArguments.length - firstCalled;
    // A variadic function can get more.
    const numTyped = min(numGiven, function_.numParameters);
    foreach (i, ref parameter;
            elaboration.parametersOf(function_)[0 .. numTyped]) {
        if (!elaboration.hasInout(parameter.type))
            continue;
        const place = firstCalled + cast(uint) i;
        const actual = qualifiersFor(
            *elaboration,
            parameter.type,
            elaboration.callArguments[place].value.type,
            parameter.isRef,
        );
        if (actual.isNull)
            continue;
        if (!result.isNull && result != actual)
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

    // The argument of a `ref` parameter is `value`, in storage of `owner`.
    private void addReference(in Value value, in Owner owner) {
        const isSame = !_hasReference || byReference == owner;
        byReference = isSame ? owner : Owner.unknown;
        _hasReference = true;
        isAnyOwn = isAnyOwn || owner != Owner.other
            || value.points != Owner.other;
    }

    // The argument of another parameter is `value`, in storage of `owner`, or
    // a slice of it.
    private void addValue(in Value value, in Owner owner, in bool isSlice) {
        const isOwn = isSlice && owner != Owner.other;
        isAnyOwn = isAnyOwn || isOwn || value.points != Owner.other;
        hasSliceOfCaller = hasSliceOfCaller || value.points == Owner.caller
            || (isOwn && owner == Owner.caller);
    }
}


// Argument evaluation must finish before the callee can get the arguments.
private bool argumentsCanFinish(Lookup)(
    ref Elaboration!Lookup elaboration,
    in uint firstCalled,
) {
    import std.algorithm.searching: any;

    return !elaboration.callArguments.items[firstCalled .. $]
        .any!(argument => argument.value.isUnreachable);
}


private PassedOwners passArguments(Reading)(
    ref Reading reading,
    ref const(DeclaredFunction) function_,
    in Nullable!Qualifiers actual,
    in uint firstCalled,
    in bool reachesCall,
) {
    if (reachesCall)
        return passedArguments(
            reading, function_, actual, firstCalled, reachesCall,
        );
    // The arguments that were made still have their ordinary owners. A later
    // throw protects an argument that the callee would destroy, as recorded
    // while reading the arguments.
    const parameters = reading.elaboration.parametersOf(function_);
    const end = reading.elaboration.callArguments.length;
    foreach (i; firstCalled .. end) {
        // `auto`: settling the argument changes it.
        auto argument = &reading.elaboration.callArguments[i];
        reading.settle(argument.value);
        const index = i - firstCalled;
        if (index < parameters.length && !parameters[index].isRef)
            argumentOf(reading, argument.value, argument.node);
        else
            kept(reading, argument.value, argument.node);
    }
    PassedOwners owners;
    reading.uncoded({
        owners = passedArguments(
            reading, function_, actual, firstCalled, reachesCall,
        );
    });
    return owners;
}


private PassedOwners passedArguments(Reading)(
    ref Reading reading,
    ref const(DeclaredFunction) function_,
    in Nullable!Qualifiers actual,
    in uint firstCalled,
    in bool reachesCall,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    PassedOwners owners;
    foreach (i, ref parameter; elaboration.parametersOf(function_)) {
        const type = withActual(*elaboration, parameter.type, actual);
        const place = firstCalled + cast(uint) i;
        const argument = &elaboration.callArguments[place];
        // Nothing has the new value that a function is called on.
        const owner = argument.value.hasAddress
            ? argument.value.owner
            : Owner.function_;
        if (parameter.isRef)
            owners.addReference(argument.value, owner);
        else if (owner != Owner.other || argument.value.points != Owner.other) {
            // An array becomes a slice of itself for a parameter that is a
            // slice.
            const isSlice = argument.value.type != type
                && elaboration.kindOf(argument.value.type)
                    == TypeTable.Kind.staticArray;
            owners.addValue(argument.value, owner, isSlice);
        }
        const isThis = function_.hasThis && i == 0;
        const value = passed(
            reading, *argument, type, parameter.isRef, isThis, reachesCall,
        );
        if (reading.isInvalid)
            return PassedOwners.init;
        if (reachesCall)
            elaboration.callArguments[place].value = parameter.isInCaller
                ? inCaller(reading, value, argument.isInPrefix)
                : value;
    }
    return owners;
}


// `value` in storage of the caller that only the function uses from now on.
private Value inCaller(Reading)(
    ref Reading reading,
    in Value value,
    in bool isInPrefix,
) {
    // `auto`: it gets another place and its path.
    auto result = reading.owned(value);
    if (isInPrefix) {
        const place = reading.temporary(result.type);
        reading.store(result, place);
        result = Value.ofPlace(place, result.type);
    }
    result.path = Path(Path.Kind.receiver);
    return result;
}


// Writes the call of the function `index`, or of the one that the word `slot`
// of the virtual table has. It returns `type` and gets the values that
// `passArguments` made. Gives the place that the function returns, if it
// returns one. With `through`, the callee is what a pointer points to, and the
// call gives the place of its result.
private size_t writeCall(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in FunctionIndex index,
    in Nullable!uint slot,
    in Type type,
    in uint firstCalled,
    in Nullable!FunctionPointer through = Nullable!FunctionPointer.init,
) {
    static if (!Reading.hasCode)
        return 0;
    else {
        import snakebite.backends.bytecode.vm: Arg, CallSite, discardResult;
        import snakebite.backends.bytecode.writer: inWindow;
        import snakebite.frontends.rules.arrays: ArrayTarget, storeArray;
        import snakebite.frontends.rules.closures:
            hasFrame, scopeAround, storeContext;
        import snakebite.frontends.rules.nativecalls: planOfType;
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
        // The context is the last one, for a callee that gets its arguments
        // outside the window: one with a closure.
        const numArguments = function_.numParameters + function_.hasContext;
        // `auto`: the loop sets them.
        auto arguments = elaboration.arguments(numArguments);
        foreach (i, ref parameter; elaboration.parametersOf(function_)) {
            const value =
                &elaboration.callArguments.items[firstCalled + i].value;
            const operand = inWindow(window, parameter.offset);
            const width = reading.factsOf(parameter).size;
            if (parameter.isInCaller)
                reading.guardTemporary(*value);
            if (parameter.hasAddress)
                reading.storeAddress(*value, operand);
            else if (!parameter.type.isBasic
                    && elaboration.kindOf(parameter.type)
                        == TypeTable.Kind.staticArray)
                storeArray(
                    reading,
                    *value,
                    elaboration.callArguments.items[firstCalled + i].node,
                    ArrayTarget(operand),
                );
            else
                reading.store(reading.settledForWindow(*value), operand);
            arguments[i] = Arg(operand, parameter.offset, width);
        }
        if (!through.isNull) {
            // `auto`: the code that is written keeps it.
            auto site = CallSite.indirect(
                through.get.place.get,
                arguments,
                arguments,
                facts.size,
                planOfType(*elaboration, reading.source, through.get.type),
            );
            // The function can write the result while it reads what an argument
            // refers to, so no variable is the place of it.
            const result = isVoid ? discardResult : reading.temporary(type);
            reading.callThroughPointer(
                site,
                elaboration.signatureOf(reading.source, function_),
                window,
                result,
            );
            return result;
        }
        if (function_.hasContext) {
            const operand = inWindow(window, CodeWriter.firstWord);
            if (hasFrame(reading))
                storeContext(
                    reading,
                    scopeAround(*elaboration, function_.instance),
                    operand,
                    node,
                );
            else
                reading.loadWord(operand, /*value*/ 0);
            arguments[$ - 1] =
                Arg(operand, CodeWriter.firstWord, size_t.sizeof);
        }
        // `auto`: the code that is written keeps it.
        CallSite site;
        if (slot.isNull)
            site = CallSite.guest(function_.code, arguments, facts.size);
        else {
            const object = elaboration.thisParameterOf(function_).offset;
            site = siteOfTable(
                reading,
                index,
                slot.get,
                inWindow(window, object),
                CallArguments(arguments, facts.size),
            );
        }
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


// What a call site has besides the function that it calls.
private struct CallArguments {
    import snakebite.backends.bytecode.vm: Arg;

    private Arg[] arguments;
    private size_t returnWidth;
}


// The call site of the function that the word `slot` of the virtual table has.
// The table is the one of the object that the frame has at `object`. `index` is
// the function that the source names.
private auto siteOfTable(Reading)(
    ref Reading reading,
    in FunctionIndex index,
    in uint slot,
    in size_t object,
    CallArguments given,
)
if (Reading.hasCode) {
    import snakebite.backends.bytecode.vm: CallSite;
    import snakebite.frontends.rules.nativecalls: tableCallOf;
    import snakebite.native.value: TypeFacts;

    // First the object, then its table, then the function.
    const place = reading.reserveTemporary(TypeFacts.pointer);
    reading.copyValue(place, object, size_t.sizeof);
    const behind = CodeWriter.placeBehind(place);
    reading.copyValue(place, behind, size_t.sizeof);
    const word = CodeWriter.placeAfter(behind, slot * size_t.sizeof);
    reading.copyValue(place, word, size_t.sizeof);
    const call = tableCallOf(*reading.elaboration, index);
    return CallSite.indirect(
        place,
        given.arguments,
        /*nativeArgs*/ given.arguments,
        given.returnWidth,
        call.plan,
        /*hasContext*/ true,
        call.signature,
    );
}


// The default argument of the parameter `index` of `function_` for the call at
// `node`.
private CallArgument defaultArgument(Reading)(
    ref Reading reading,
    in NodeIndex node,
    ref const(DeclaredFunction) function_,
    in uint index,
) {
    import snakebite.frontends.rules.checking: valueOfTyped;
    import snakebite.frontends.rules.compiletime: placeMeaning;
    import snakebite.frontends.rules.expressions: checkConstant;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const parameter = elaboration.parametersOf(function_)[index];
    const scope_ = elaboration.scopeOf(function_.instance);
    if (scope_.isAbsent(parameter.default_)) {
        reading.invalid;
        return CallArgument.init;
    }
    const kind = scope_.node(parameter.default_).kind;
    if (kind == Node.Kind.lineNumber && !reading.source.startsOnOneLine(node))
        reading.notImplemented(node, "the line of a call on two lines");
    if (kind == Node.Kind.fileName || kind == Node.Kind.lineNumber) {
        const meaning =
            placeMeaning(*elaboration, reading.source, kind, node);
        return CallArgument(valueOfTyped(elaboration.valueOf(meaning)), node);
    }
    const value = elaboration.defaultOf(parameter);
    if (!value.isConstant)
        scope_.notImplemented(
            parameter.default_,
            "a default argument that is known only when the program runs",
        );
    // A new array for each call.
    checkConstant(reading, value, node);
    return CallArgument(value, node);
}


// Demands the body of the function for a call. False when it is not valid.
private bool isReady(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in FunctionIndex index,
) {
    import snakebite.frontends.rules.functions: isInferred;

    if (!isKnown(reading, node, index, reading.needsAttributes))
        return false;
    // `auto`: the test of the inference does not take a `const` one.
    auto elaboration = reading.elaboration;
    const called = elaboration.functionAt(index);
    // Its findings are those of a part of its body: `isKnown` did what D does.
    const isPart = called.state == DeclaredFunction.State.inProgress
        && isInferred(*elaboration, index);
    if (!isPart)
        reading.findings.addCall(called.findings);
    return true;
}


// Demands the body of the function. False when it is not valid. With
// `needsAttributes` the rules also know the attributes of the function then.
package bool isKnown(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in FunctionIndex index,
    in bool needsAttributes,
) {
    import snakebite.frontends.rules.functions:
        demandBody, isInferred, readNow;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (!demandBody(*elaboration, index))
        return false;
    // The body says what the type or the attributes of the function are.
    const saysAttributes =
        needsAttributes && isInferred(*elaboration, index);
    const hasNoType = elaboration.functionAt(index).findings.returnType.isNull;
    if (saysAttributes || hasNoType) {
        if (!readNow(*elaboration, index))
            return false;
        if (elaboration.functionAt(index).state
                == DeclaredFunction.State.inProgress) {
            if (hasNoType)
                reading.notImplemented(
                    node,
                    "a call of a function in itself that needs its type",
                );
            // The attributes of a function do not depend on its calls of
            // itself.
            if (index == reading.function_)
                return true;
            elaboration.functionAt(index).isAskedInProgress = true;
            reading.findings.addIncompleteCall;
            return true;
        }
    }
    return true;
}


// The qualifiers that `inout` in the type `parameter` stands for when the
// argument has the type `argument`, or null when the argument does not say it:
// `deduceWild` of dmd. `isRef` says that the parameter gets the address of the
// argument.
private Nullable!Qualifiers qualifiersFor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type parameter,
    in Type argument,
    in bool isRef,
) {
    import snakebite.frontends.rules.typetable: TypeTable;

    if (!elaboration.hasInout(parameter))
        return Nullable!Qualifiers.init;
    // `inout` says nothing of `shared`.
    const outer = cast(Qualifiers) (argument.qualifiers & ~Qualifiers.shared_);
    const own = parameter.qualifiers & Qualifiers.inout_
        ? Nullable!Qualifiers(outer)
        : Nullable!Qualifiers.init;
    if (isRef && !own.isNull)
        return own;
    const kind = elaboration.kindOf(argument);
    // A pointer that goes to the function by value can lose its own
    // qualifiers, so what it points to decides.
    const isCopied = !isRef && (kind == TypeTable.Kind.pointer
        || kind == TypeTable.Kind.dynamicArray);
    const isKnown = !isCopied && !own.isNull;
    if (isKnown || !kind.hasNext || !elaboration.kindOf(parameter).hasNext)
        return own;
    const next = qualifiersFor(
        elaboration,
        elaboration.nextOf(parameter),
        elaboration.nextOf(argument),
        /*isRef*/ true,
    );
    return next.isNull ? own : next;
}


// Whether a type of `kind` is a pointer or an array.
private bool hasNext(
    in imported!"snakebite.frontends.rules.typetable".TypeTable.Kind kind,
) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.typetable: TypeTable;

    final switch (kind) with (TypeTable.Kind) {
        case pointer, dynamicArray, staticArray, associativeArray:
            return true;
        case basic, enum_, struct_, union_, class_, interface_, functionLiteral,
                function_, delegate_, parameter, placeholder:
            return false;
    }
}


// The value that a parameter of `type` gets for `argument`. When `isRef`, the
// parameter gets the address of the place of that value. A function can be
// called on a value with no address: `isThis` says that this is the value.
private Value passed(Reading)(
    ref Reading reading,
    ref const(CallArgument) argument,
    in Type type,
    in bool isRef,
    in bool isThis = false,
    in bool reachesCall = true,
) {
    import snakebite.frontends.rules.constructors: addAddressed;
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
        const converted =
            implicitlyConverted(reading, value, type, argument.node);
        return reachesCall
            ? argumentOf(reading, converted, argument.node)
            : converted;
    }
    if (!isThis)
        addAddressed(reading, argument.node);
    const match =
        matchOf(*elaboration, argument.value.type, type, /*isRef*/ true);
    if (match.isNull)
        reading.notImplemented(
            argument.node,
            "an argument of a `ref` parameter that has another type",
        );
    if (argument.value.isAddressUnknown)
        reading.notImplemented(argument.node, "this argument of a call");
    const canPass = argument.value.hasAddress || isThis;
    const place = canPass && reachesCall
        ? kept(reading, argument.value, argument.node)
        : argument.value;
    if (reading.isInvalid)
        return Value.init;
    if (!canPass || match.get == Match.none)
        return reading.invalid;
    if (!reachesCall)
        return place;
    // A variable with a constant cannot change, so a copy of it is as good.
    // `auto`: it is the same variable.
    auto result = Value.ofPlace(reading.placeOf(place), type);
    if (!argument.value.hasAddress)
        reading.guardTemporary(result);
    result.isVariable = place.isVariable;
    result.path = isThis ? place.path.asReceiver : place.path;
    return result;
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
        const qualifiers = qualifiersFor(elaboration, to, from, isRef);
        const actual = elaboration
            .withoutInout(to, qualifiers.get(Qualifiers.none));
        const match = matchOf(elaboration, from, actual, isRef);
        return match.isNull
            ? Nullable!Match.init
            : Nullable!Match(min(match.get, Match.qualifies));
    }
    const match = conversionOf(elaboration, from, to);
    // The place of a reference to an object can be read as one to a base class.
    const canBeOther = isRef && from.unqualified != to.unqualified
        && elaboration.kindOf(from).isClassOrInterface
        && elaboration.kindOf(to).isClassOrInterface;
    if (canBeOther || (isRef && from.unqualified == to.unqualified))
        return conversionOf(
            elaboration,
            elaboration.pointerTo(from),
            elaboration.pointerTo(to),
        ).nullable;
    if (isRef) {
        // Another type but for the qualifiers has another storage.
        return match < Match.qualifies
            ? Match.none.nullable
            : Nullable!Match.init;
    }
    // A value can fit in a narrower type, also one of an enum, and a new value
    // can become `immutable`, also when it is an array that converts to a
    // slice.
    const wanted = elaboration.kindOf(to);
    const kind = elaboration.kindOf(from);
    // A member of an enum can go where its value can.
    if (kind == TypeTable.Kind.enum_ && wanted != kind
            && match == Match.none)
        return matchOf(elaboration, elaboration.nextOf(from), to, isRef);
    const isSliced = kind == TypeTable.Kind.staticArray
        && wanted == TypeTable.Kind.dynamicArray;
    // A string literal has the type that its use needs.
    const canBeText = kind == TypeTable.Kind.dynamicArray
        && elaboration.nextOf(from).isCharacter
        && (wanted == TypeTable.Kind.pointer
            || wanted == TypeTable.Kind.staticArray);
    // No value of a floating point type converts to an integer.
    const isCertain = match != Match.none
        || (kind == TypeTable.Kind.basic && from.basic.isFloating)
        || (kind != wanted && !isSliced && !canBeText);
    return isCertain ? Nullable!Match(match) : Nullable!Match.init;
}


// How well `argument` goes to a parameter of the type `to`. Null when no rule
// here knows it.
package Nullable!Match matchOfCalled(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Called argument,
    in Type to,
    in bool isRef,
) {
    import snakebite.frontends.rules.conversions: implicitConversion;
    import snakebite.frontends.rules.floating: isLossless;
    import snakebite.frontends.rules.value: Targets;
    import snakebite.frontends.syntax.representation: isIntegerOrVoid;

    if (!argument.enum_.isNone && !isRef)
        return matchOfEnum(elaboration, argument, to);
    const match = matchOf(elaboration, argument.type, to, isRef);
    if (!isRef && match.isNull && argument.isRuntimeSlice
            && cannotConvertSliceElements(elaboration, argument.type, to))
        return Match.none.nullable;
    const isSameType = !match.isNull && match.get >= Match.qualifies;
    if (isRef || isSameType || !to.isBasic)
        return match;
    if (argument.constant.isNull) {
        // D looks at the range of a value of a basic type only, but it looks
        // into a cast to an enum. A variable is no cast.
        const isEnum =
            elaboration.kindOf(argument.type) == TypeTable.Kind.enum_;
        return match.isNull && isEnum && argument.hasAddress
            ? Match.none.nullable
            : match;
    }
    // The value of a constant decides, and an enum has no effect.
    const basic = elaboration.valuesOf(argument.type).basic;
    const number = Value.ofConstant(argument.constant.get.bits, basic);
    const isPossible = to.basic.isFloating
        ? isLossless(number, to.basic)
        : to.basic.isIntegerOrVoid && !to.isAny(BasicType.void_)
            && implicitConversion(number, to.basic)
                == Targets.Answer.permitted;
    return (isPossible ? Match.converts : Match.none).nullable;
}


// Whether `from`, which is a runtime slice, and `to` have basic elements
// that need a copy or a change to mutable. An implicit conversion of the
// slice itself still refers to its elements.
private bool cannotConvertSliceElements(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type from,
    in Type to,
) {
    if (elaboration.kindOf(to) != TypeTable.Kind.dynamicArray)
        return false;
    const source = elaboration.nextOf(from);
    const target = elaboration.nextOf(to);
    const isMutable = target.qualifiers == Qualifiers.none
        || target.qualifiers == Qualifiers.shared_;
    return source.isBasic && target.isBasic && !target.isAny(BasicType.void_)
        && (source.unqualified != target.unqualified
            || (source.isFixed && isMutable));
}


// As above, for an argument that D converts to an enum although it has another
// type.
private Nullable!Match matchOfEnum(Lookup)(
    ref Elaboration!Lookup elaboration,
    Called argument,
    in Type to,
) {
    import snakebite.frontends.rules.typeconversions: conversionOf;

    const target = argument.enum_;
    argument.enum_ = EnumTarget.init;
    const isEnum = elaboration.kindOf(to) == TypeTable.Kind.enum_
        && conversionOf(elaboration, target.type, to) != Match.none;
    if (!isEnum)
        return matchOfCalled(elaboration, argument, to, /*isRef*/ false);
    final switch (target.match) with (EnumTarget.Match) {
        case converts:
            return Match.converts.nullable;
        case exact:
            return conversionOf(elaboration, target.type, to).nullable;
        case none, undecided, folded:
            return Nullable!Match.init;
    }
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
    auto reading = Reading!(Lookup, NoCode)(&elaboration, scope_);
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

    const start = reading.mark;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const firstCalled = elaboration.callArguments.length;
    static if (Reading.hasCode) {
        const function_ =
            literalFunction(*elaboration, reading.source, literal);
        if (!function_.isValid)
            return reading.invalid;
        const own = Callee(function_);
        return readArguments(reading, node, firstCalled, own, start)
            ? invoked(reading, node, own, firstCalled)
            : Value.init;
    }
    const callee = Callee.init;
    if (!readArguments(reading, node, firstCalled, callee, start))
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
    reading.addStackStore;
    if (called.findings.nothrow_ != Finding.kept)
        reading.addThrow(called.findings.nothrow_);
    if (called.type.isAny(BasicType.void_))
        return Value.init;
    return called.returnsPlace
        ? ofPlaceReturned(/*place*/ 0, called.type, /*isOfOwn*/ true)
        : reading.lastResult(called.type);
}
