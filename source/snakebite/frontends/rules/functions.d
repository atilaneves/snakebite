module snakebite.frontends.rules.functions;


private:


import snakebite.backends.bytecode.vm: Function;
import snakebite.frontends.rules.elaboration: Elaboration, Local, Scope;
import snakebite.frontends.rules.meanings:
    DefaultIndex, FunctionIndex, InstanceIndex, LocalIndex, Meaning;
import snakebite.frontends.rules.nesting: Nesting;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, FunctionAttributes, Node, ParameterParts, Qualifiers, Safety,
    Template;
import std.typecons: nullable, Nullable;


// What the rules know of an attribute that D infers from the body of a
// function. A later member is stronger when a body has more than one.
package enum Finding : ubyte {
    // D gives the function the attribute.
    kept,
    broken,
    // The rules cannot tell what D finds.
    unknown,
}


// What the rules find in the body of a function. D infers the attributes of
// some functions from it. See `certainFindings`.
package struct Findings {
    // None until the first `return`, for a function that has no type in the
    // text.
    package Nullable!Type returnType;
    package Finding safe;
    package Finding pure_;
    package Finding nothrow_;
    package Finding nogc;
    // Whether what the function returns can have the address of what a `ref`
    // parameter or `this` refers to: D infers `return` for that one.
    package bool givesAddress;

    // The body calls a function with the attributes `called`.
    package void addCall(in Findings called) @safe @nogc nothrow pure {
        import std.algorithm.comparison: max;

        safe = max(safe, called.safe);
        pure_ = max(pure_, called.pure_);
        nothrow_ = max(nothrow_, called.nothrow_);
        nogc = max(nogc, called.nogc);
    }

    // The body calls a function whose body is not complete.
    package void addIncompleteCall() @safe @nogc nothrow pure {
        safe = pure_ = nothrow_ = nogc = Finding.unknown;
    }

    // Only rules that this frontend does not have can tell whether the body is
    // `@safe`, if nothing else in it breaks that.
    package void loseCertainSafety() @safe @nogc nothrow pure {
        if (safe == Finding.kept)
            safe = Finding.unknown;
    }

    package bool isCertain() const @safe @nogc nothrow pure {
        import std.algorithm.searching: canFind;
        import std.range: only;

        return !only(safe, pure_, nothrow_, nogc).canFind(Finding.unknown);
    }

    // Whether the body keeps each promise in `attributes`. When
    // `allowsUnknown`, a promise fails only when the rules know it fails.
    package bool keeps(
        in FunctionAttributes attributes,
        in bool allowsUnknown = false,
    ) const @safe @nogc nothrow pure
    {
        bool permits(in Finding finding) {
            return finding == Finding.kept
                || (allowsUnknown && finding == Finding.unknown);
        }
        return (attributes.safety != Safety.safe || permits(safe))
            && (!attributes.isPure || permits(pure_))
            && (!attributes.isNothrow || permits(nothrow_))
            && (!attributes.isNogc || permits(nogc));
    }
}


// The attributes that a function of a class has only because the one that it
// replaces has them. D checks the body for them too.
package struct InheritedAttributes {
    package bool isSafe;
    package bool isPure;
    package bool isNothrow;
    package bool isNogc;

    // `attributes`, which are those that the text gives, and these.
    package FunctionAttributes with_(FunctionAttributes attributes) const
        @safe @nogc nothrow pure
    {
        if (isSafe)
            attributes.safety = Safety.safe;
        attributes.isPure = attributes.isPure || isPure;
        attributes.isNothrow = attributes.isNothrow || isNothrow;
        attributes.isNogc = attributes.isNogc || isNogc;
        return attributes;
    }
}


// A function: one instance, with what a call needs to know of it.
package(snakebite.frontends) struct DeclaredFunction {
    // What a call needs of a function that is known only when it runs.
    package static struct TableCall {
        import snakebite.ffi.callplan: CallPlan;
        import snakebite.native.signature: Signature;

        // For a function of another object.
        package const(CallPlan)* plan;
        // The one that a function of the program has to have.
        package const(Signature)* signature;
    }

    import snakebite.language.layout.slots: SlotLayout;

    package(snakebite.frontends) static struct Parameter {
        package(snakebite.frontends) Type type;
        package(snakebite.frontends) size_t offset;
        // Whether the parameter is the argument itself.
        package(snakebite.frontends) bool isRef;
        // Whether the value stays where the caller made it, and the frame has
        // its address. dmd passes a struct that is no plain data in this way
        // (`ISX64REF` in `e2ir.d`).
        package(snakebite.frontends) bool isInCaller;
        package MemberSlot slot;
        // What declares it, or none for `this` and for the type of a function.
        package NodeIndex node;
        // Can be absent.
        package NodeIndex default_;
        // Of the default argument: see `Elaboration.defaultOf`.
        package DefaultIndex defaultValue;

        // Whether the frame has the address of the value and not the value.
        package(snakebite.frontends) bool hasAddress() const
            @safe @nogc nothrow pure
        {
            return isRef || isInCaller;
        }
    }

    // What the rules know of the body.
    package enum State {
        unread,
        inProgress,
        valid,
        invalid,
    }

    package(snakebite.frontends) InstanceIndex instance;
    // Whether the function returns the place of a value.
    package(snakebite.frontends) bool returnsPlace;
    // Whether the first parameter is `this`: the place of the value that a
    // member of a struct is called on, or the reference to an object.
    package bool hasThis;
    // Whether that one is the reference to an object of a class.
    package(snakebite.frontends) bool hasObject;
    // Whether the frame starts with the context of the function: where what the
    // function around it has is. It is no parameter.
    package bool hasContext;
    // Whether D makes it pure because the function around it is: see
    // `isPureFromOutside`.
    package bool isPureFromOutside;
    // The place of the first parameter in those of all functions: see
    // `Elaboration.parametersOf`.
    package uint firstParameter;
    package(snakebite.frontends) uint numParameters;
    // Whether a parameter in the text stands for a sequence of them.
    package bool hasSequence;
    // The part of the frame that holds the parameters, with the alignment of
    // the frame.
    package(snakebite.frontends) SlotLayout frame;
    // The compiled function. It is empty until its body is compiled.
    package(snakebite.frontends) Function* code;
    package State state;
    // What dmd was reading when something first asked for the body.
    package Nesting nesting;
    // A part of the declaration with a type that no function can have when it
    // runs, or none. An expression that nothing runs can call the function.
    package NodeIndex notRunnable;
    package bool isQueued;
    // Whether another object has the code: a call goes to the symbol of the
    // function.
    package(snakebite.frontends) bool isCompiled;
    // How to call it then. Null until a call needs it.
    package const(imported!"snakebite.ffi.callplan".CallPlan)* plan;
    // How to call the function that has its place in a virtual table. Empty
    // until a call needs it.
    package TableCall tableCall;
    // Whether something took the body for a valid one before all of it was
    // read.
    package bool isAssumedValid;
    // Whether another function asked for its attributes before the end of its
    // body.
    package bool isAskedInProgress;
    package Findings findings;
    package InheritedAttributes inherited;

    // It is a short read, see `CONTEXT.md`.
    pragma(inline, true)
    package(snakebite.frontends) Type returnType() const
        @safe @nogc nothrow pure
    {
        return findings.returnType.get;
    }

    // Whether the frame starts with `this` or a context.
    package bool hasFirstWord() const @safe @nogc nothrow pure {
        return hasThis || hasContext;
    }
}


// The type of `this` in the function `instance` of a struct, a union or a
// class.
package Type typeOfThis(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    const outer = elaboration.instance(instance).outer;
    const qualifiers = elaboration.templateOf(instance).attributes.qualifiers;
    return elaboration
        .qualified(elaboration.instance(outer).result.type, qualifiers);
}


// Whether a function of `type` gets the place of the value that it is called
// on: a value of a class is a reference already.
package bool isThisRef(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.typetable: isClassOrInterface;

    return !elaboration.kindOf(type).isClassOrInterface;
}


// Lets the text of the declaration of the function of `scope_` name `this`,
// which is at `slot`. Nothing calls the function there.
package void declareThis(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in MemberSlot slot,
) {
    const type = typeOfThis(elaboration, scope_.instance);
    const reference = isThisRef(elaboration, type)
        ? Local.Reference.this_
        : Local.Reference.classThis;
    const local = Local(type, /*place*/ 0, reference);
    elaboration.addLocal(scope_, slot, local);
}


// The function that the instance is. `refs` has a bit for each `auto ref`
// parameter whose argument has an address.
pragma(inline, true)
package Meaning functionMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in ulong refs,
) {
    import snakebite.frontends.rules.aggregates: hasFixedField;
    import snakebite.frontends.rules.attributes: hasValidAttributes;
    import snakebite.frontends.rules.closures: isNested, isPureFromOutside;
    import snakebite.frontends.rules.compiletime: meaningOf, typeAt;
    import snakebite.frontends.rules.definitions: isDefinedElsewhere;
    import snakebite.frontends.rules.layouts: factsOf, isPassedInMemory;
    import snakebite.frontends.rules.parametertypes: parameterTypesAt;
    import snakebite.frontends.syntax.identifiers: Identifiers;
    import snakebite.native.value: TypeFacts;

    const scope_ = elaboration.scopeOf(instance);
    const template_ = &elaboration.templateOf(instance);
    const isForbidden = isForbiddenDefault(
        scope_,
        elaboration.instance(instance).template_,
    );
    // `new` calls such a constructor of a class.
    if (isForbidden
            && isThisRef(elaboration, typeOfThis(elaboration, instance)))
        return Meaning.invalid;
    const attributes = template_.attributes;
    DeclaredFunction result = {
        instance: instance,
        returnsPlace: attributes.isRef,
        isCompiled: isDefinedElsewhere(elaboration, instance),
    };
    // The qualifiers are those of `this`, and such a function has none.
    if (attributes.isStatic && attributes.qualifiers != Qualifiers.none)
        return Meaning.invalid;
    if (!hasPermittedParameters(*template_))
        return Meaning.invalid;
    // D calls it also on a value that is not `shared`.
    const isDestructor = !template_.name.isNone
        && scope_.identifierOf(template_.name)
            == Identifiers.WellKnown.__dtor_;
    if (isDestructor && (attributes.qualifiers & Qualifiers.shared_))
        scope_.notImplementedAt(
            scope_.positionOf(template_.calledWith),
            "a destructor that is `shared`",
        );
    if (attributes.isRef && attributes.isAuto)
        scope_.notImplementedAt(
            scope_.positionOf(template_.calledWith),
            "a function that returns `auto ref`",
        );

    const isCallableInSafe = attributes.safety == Safety.safe
        || attributes.safety == Safety.trusted;
    result.findings.safe = declaredFinding(isCallableInSafe);
    // Most functions are directly in a module.
    if (!elaboration.instance(instance).outer.isNone) {
        result.isPureFromOutside = isPureFromOutside(elaboration, instance);
        result.hasContext = isNested(elaboration, instance);
    }
    result.findings.pure_ =
        declaredFinding(attributes.isPure || result.isPureFromOutside);
    result.findings.nothrow_ = declaredFinding(attributes.isNothrow);
    result.findings.nogc = declaredFinding(attributes.isNogc);

    result.hasThis = !template_.thisSlot.isNone;
    if (result.hasContext)
        result.frame.reserve(TypeFacts.pointer);
    // Not `auto`, which is `const` here: a sequence needs more.
    uint numReserved = template_.numCalledWith + result.hasThis;
    result.firstParameter = elaboration.addParameters(numReserved);
    bool hasInoutParameter;
    // The text of the parameters can use `this`.
    const truncated = elaboration.startLocals;
    if (result.hasThis) {
        const type = typeOfThis(elaboration, instance);
        const DeclaredFunction.Parameter this_ = {
            type: type,
            offset: result.frame.reserve(TypeFacts.pointer),
            isRef: isThisRef(elaboration, type),
            slot: template_.thisSlot,
        };
        hasInoutParameter = elaboration.hasInout(this_.type);
        result.hasObject = !this_.isRef;
        elaboration.setParameter(result.firstParameter, this_);
        ++result.numParameters;
        bindParameter(elaboration, scope_, this_);
    }
    uint numDone;
    foreach (node; scope_.calledWith(
        elaboration.instance(instance).template_,
    )) {
        const types = parameterTypesAt(
            elaboration,
            scope_,
            scope_.parts!ParameterParts(node).type,
        );
        if (types.isInvalid || !hasValidAttributes(elaboration, scope_, node))
            return Meaning.invalid;
        if (types.isSequence) {
            result.hasSequence = true;
            const default_ = scope_.parts!ParameterParts(node).default_;
            // D converts one value to the sequence, which only another sequence
            // can do.
            if (types.length != 0 && !scope_.isAbsent(default_)) {
                if (meaningOf(elaboration, scope_, default_).isSequence)
                    scope_.notImplemented(
                        node,
                        "a default argument that is a sequence",
                    );
                return Meaning.invalid;
            }
            // The text of the parameter has room for one.
            enum numInText = 1;
            numReserved += types.length - numInText;
            result.firstParameter = elaboration.moveParameters(
                result.firstParameter,
                result.numParameters,
                numReserved,
            );
        }
        foreach (item; types.numbered(elaboration, numDone)) {
            // `auto`: it gets its place.
            auto parameter = parameterOf(scope_, node, item.type);
            if (parameter.isNull)
                return Meaning.invalid;
            const place = result.firstParameter + result.numParameters++;
            const passedAs = scope_.node(node).passedAs;
            if (passedAs.isAuto && template_.form == Template.Form.function_) {
                // The default says then whether it is a `ref`.
                if (!scope_.isAbsent(parameter.get.default_))
                    scope_.notImplemented(node, defaultOfAutoRef);
                return Meaning.invalid;
            }
            const hasAddress = (refs >> item.number & 1) != 0;
            parameter.get.isRef = passedAs.isRefFor(hasAddress);
            // D reads the default argument here, and not at each call.
            if (!scope_.isAbsent(parameter.get.default_)) {
                const value = defaultValue(elaboration, scope_, parameter.get);
                if (value.isNull)
                    return Meaning.invalid;
                parameter.get.defaultValue = elaboration.addDefault(value.get);
            }
            const type = scope_.parts!ParameterParts(node).type;
            const storage = scope_.storageOf(node);
            if (storage.isOut && !canBeOut(elaboration, parameter.get.type))
                return Meaning.invalid;
            // dmd refuses a call of the function, and not the function.
            if (storage.isOut && hasFixedField(elaboration, parameter.get.type))
                scope_.notImplemented(
                    type,
                    "an `out` parameter with a field that is `const`",
                );
            const isRunnable = !storage.isLazy
                && elaboration.isOfFunctions(parameter.get.type);
            if (!isRunnable) {
                checkIsData(elaboration, scope_, type, parameter.get.type);
                result.notRunnable = type;
            } else {
                parameter.get.isInCaller = !parameter.get.isRef
                    && isPassedInMemory(elaboration, parameter.get.type);
                const facts = factsOf(elaboration, scope_, parameter.get);
                parameter.get.offset = result.frame.reserve(facts);
            }
            hasInoutParameter = hasInoutParameter
                || elaboration.hasInout(parameter.get.type);
            elaboration.setParameter(place, parameter.get);
        }
    }
    if (result.hasSequence && attributes.isProperty)
        scope_.notImplementedAt(
            scope_.positionOf(template_.calledWith),
            "a `@property` with a sequence as the type of a parameter",
        );

    // Such a function has no object. D permits a `return` that has no effect.
    const needsObject =
        attributes.isReturn && template_.thisSlot.isNone
        && template_.form != Template.Form.literal;
    if (!scope_.isAbsent(template_.type)) {
        if (attributes.isAuto && !attributes.isRef)
            return Meaning.invalid;
        const type = typeAt(elaboration, scope_, template_.type);
        if (type.isNull)
            return Meaning.invalid;
        if (needsObject && (attributes.isRef
                || holdsAddress(elaboration, scope_, type.get)))
            return Meaning.invalid;
        if (!type.get.isAny(BasicType.void_)
                && !elaboration.isOfFunctions(type.get)) {
            checkIsData(elaboration, scope_, template_.type, type.get);
            result.notRunnable = template_.type;
        }
        result.findings.returnType = type;
        // Nothing says what the `inout` stands for then.
        if (elaboration.hasInout(type.get) && !hasInoutParameter)
            return Meaning.invalid;
    } else if (needsObject)
        return Meaning.invalid;
    else if (attributes.isRef)
        scope_.notImplementedAt(
            scope_.positionOf(template_.calledWith),
            "a function that returns `ref` and has no type",
        );
    return Meaning(elaboration.addFunction(result));
}


package enum defaultOfAutoRef = "a default of an `auto ref`";


// What a caller knows of an attribute from the text of a function.
package Finding declaredFinding(in bool isDeclared)
    @safe @nogc nothrow pure
{
    return isDeclared ? Finding.kept : Finding.broken;
}


// Whether D permits the number of parameters of `template_`, a function, with
// its attributes.
private bool hasPermittedParameters(
    in ref imported!"snakebite.frontends.syntax.representation"
        .Template template_,
) @safe @nogc nothrow pure {
    import snakebite.ffi.argumentplan: Linkage;
    import snakebite.frontends.syntax.representation: Template;

    // With a `@property`: `a.b = c` calls it with `a` and `c`.
    enum maxNumOfProperty = 2;
    const attributes = &template_.attributes;
    final switch (template_.extraArguments) with (Template.ExtraArguments) {
        case none:
            return !attributes.isProperty
                || template_.numCalledWith <= maxNumOfProperty;
        case untyped: {
            // A function of C finds them after a parameter.
            const isOfD = attributes.linkage == Linkage.default_
                || attributes.linkage == Linkage.d;
            return !attributes.isProperty
                && (isOfD || template_.numCalledWith != 0);
        }
        case typed:
            return !attributes.isProperty;
    }
}


// Whether a function can give a value of `type` to an `out` parameter: first it
// gets the initial value.
package bool canBeOut(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: hasDefault;
    import snakebite.frontends.rules.typetable: isAggregate;

    enum fixed =
        Qualifiers.const_ | Qualifiers.immutable_ | Qualifiers.inout_;
    return !(type.qualifiers & fixed)
        && (!elaboration.kindOf(type).isAggregate
            || hasDefault(elaboration, type));
}


// Whether a value of `type`, which the function of `scope_` returns, can have
// an address.
private bool holdsAddress(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
) {
    import snakebite.frontends.rules.layouts: stopAtValue;
    import snakebite.frontends.rules.typetable: TypeTable;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return false;
        case pointer, delegate_, dynamicArray, associativeArray, class_,
                interface_:
            return true;
        case staticArray, enum_:
            return holdsAddress(elaboration, scope_, elaboration.nextOf(type));
        case struct_, union_, functionLiteral, function_, parameter,
                placeholder:
            stopAtValue(elaboration, scope_);
    }
}


// The parameter at `node`, with no place yet, or null when it has no valid
// type.
pragma(inline, true)
private Nullable!(DeclaredFunction.Parameter) parameterAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: typeAt;

    const type = scope_.parts!ParameterParts(node).type;
    return parameterOf(scope_, node, typeAt(elaboration, scope_, type));
}


// As above, for a parameter of the type `type`.
pragma(inline, true)
private Nullable!(DeclaredFunction.Parameter) parameterOf(
    in Scope scope_,
    in NodeIndex node,
    in Nullable!Type type,
) @safe @nogc nothrow pure {
    if (type.isNull || type.get.isAny(BasicType.void_))
        return Nullable!(DeclaredFunction.Parameter).init;
    DeclaredFunction.Parameter parameter = {
        type: type.get,
        slot: scope_.node(node).memberSlot,
        node: node,
        default_: scope_.parts!ParameterParts(node).default_,
    };
    return parameter.nullable;
}


// Stops when `type`, at `node`, can be the type of a function, which no
// function takes or returns.
private void checkIsData(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.typetable: TypeTable;

    if (elaboration.kindOf(type) == TypeTable.Kind.functionLiteral)
        scope_.notImplemented(node, "a value of the type of a function");
}


// Whether the default argument of the parameter, if it has one, converts to the
// type of the parameter.
private bool isDefaultValid(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in DeclaredFunction.Parameter parameter,
) {
    return scope_.isAbsent(parameter.default_)
        || !defaultValue(elaboration, scope_, parameter).isNull;
}


// The default argument of the parameter of the function of `scope_`, or null
// when it is not valid.
private Nullable!Value defaultValue(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in DeclaredFunction.Parameter parameter,
) {
    import snakebite.frontends.rules.checking: checkingOf;
    import snakebite.frontends.rules.expressions: converted;
    import snakebite.frontends.rules.layouts: canHoldAddress;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    if (parameter.isRef)
        scope_.notImplemented(parameter.default_, "a default of a `ref`");
    const outer = elaboration.isInDefault.setUntilEnd(true);
    // `auto`: the rules change it.
    auto reading = checkingOf(elaboration, scope_);
    const type = elaboration.withoutInout(parameter.type, Qualifiers.none);
    // dmd converts the value to the type with `inout`, which refuses more.
    const canBeRefused = type != parameter.type
        && canHoldAddress(elaboration, type)
        && scope_.node(parameter.default_).kind != Node.Kind.null_;
    if (canBeRefused)
        scope_.notImplemented(
            parameter.default_,
            "a default argument of an `inout` parameter",
        );
    const value = converted(reading, parameter.default_, type);
    return reading.isInvalid ? Nullable!Value.init : Nullable!Value(value);
}


// Stops at the type at `node` if a function cannot have a value of `type`.
package void checkType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.layouts: missingFor;

    if (!elaboration.isOfFunctions(type))
        scope_.notImplemented(node, missingFor(elaboration, type));
}


// Checks that the function can have a variable of `type`, also one that dmd
// makes for the statement at `node`: an `inout` needs one in a parameter.
package void checkInout(Reading)(
    ref Reading reading,
    in Type type,
    in NodeIndex node,
) {
    if (!reading.elaboration.hasInout(type))
        return;
    if (reading.function_.isNone)
        reading.notImplemented(node, "an `inout` variable");
    if (!hasInoutParameter(*reading.elaboration, reading.function_))
        reading.invalid;
}


// Whether a parameter of the function says what `inout` stands for.
private bool hasInoutParameter(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    import std.algorithm.searching: any;

    return elaboration
        .parametersOf(elaboration.functionAt(index))
        .any!(parameter => elaboration.hasInout(parameter.type));
}


// Something asks for the body of a function. D reads the body at once when an
// error is an answer or when the function is in another one, and otherwise after
// what asks. False when the body is known not to be valid.
package bool demandBody(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    import snakebite.frontends.rules.closures: isInFunction;

    // `auto`: its state changes.
    auto function_ = &elaboration.functionAt(index);
    // Most functions are not of a class.
    if (function_.hasObject) {
        demandInherited(elaboration, index);
        // The rules can make other functions, which moves this one.
        function_ = &elaboration.functionAt(index);
        if (isWithoutBody(elaboration, *function_))
            return true;
    }
    if (function_.isCompiled)
        return true;
    const isUnread = function_.state == DeclaredFunction.State.unread;
    if (isUnread && !function_.isQueued)
        function_.nesting = elaboration.nesting;
    const isReadLater = isUnread && elaboration.numTests == 0
        && !isInFunction(elaboration, function_.instance);
    if (isReadLater) {
        if (!function_.isQueued)
            elaboration.enqueue(index);
        function_.isQueued = true;
        return true;
    }
    if (function_.state == DeclaredFunction.State.inProgress)
        function_.isAssumedValid = true;
    return readNow(elaboration, index);
}


// Finds what the function `index`, which is one of an object of a class, gets
// from the one that it replaces, if nothing did before.
package void demandInherited(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    import snakebite.frontends.rules.classes: methodsOf;

    const function_ = &elaboration.functionAt(index);
    const instance = function_.instance;
    if (elaboration.templateOf(instance).attributes.isOverride)
        methodsOf(elaboration, typeOfThis(elaboration, instance).unqualified);
}


// The attributes of the function, including those from an overridden method
// or an enclosing pure function.
package FunctionAttributes attributesOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ref DeclaredFunction function_,
) {
    const written = elaboration.templateOf(function_.instance).attributes;
    // Not `auto`, which is `const` here: it gets the purity of its context.
    FunctionAttributes result = function_.hasObject
        ? function_.inherited.with_(written)
        : written;
    result.isPure = result.isPure || function_.isPureFromOutside;
    return result;
}


// Gives the function `index` the attributes `inherited`.
package void inherit(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
    in InheritedAttributes inherited,
) {
    // `auto`: it gets them.
    auto function_ = &elaboration.functionAt(index);
    function_.inherited = inherited;
    const attributes = attributesOf(elaboration, *function_);
    function_.findings = withPromises(function_.findings, attributes);
}


// Whether `function_` is `abstract` and has no body: only the ones that replace
// it have code.
package(snakebite.frontends) bool isWithoutBody(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction function_,
) {
    const template_ = &elaboration.templateOf(function_.instance);
    return template_.attributes.isAbstract && template_.block.isNone;
}


// Reads the body now if nothing did before. False when it is not valid.
package(snakebite.frontends) bool readNow(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    if (elaboration.functionAt(index).state == DeclaredFunction.State.unread) {
        if (elaboration.functionAt(index).hasObject)
            demandInherited(elaboration, index);
        compile(elaboration, index);
    }
    return elaboration.functionAt(index).state
        != DeclaredFunction.State.invalid;
}


// The attributes of the function, for something that shows them or depends on
// them, such as the symbol of the function. It stops when the rules do not
// know each of them: a body can be incomplete, and a rule can leave one open.
// The body has to be read before, if D infers the attributes from it.
package Findings certainFindings(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction function_,
) {
    const isKnown = !infersAttributes(elaboration, function_.instance)
        || function_.state == DeclaredFunction.State.valid;
    if (!isKnown || !function_.findings.isCertain)
        elaboration.scopeOf(function_.instance).notImplemented(
            elaboration.templateOf(function_.instance).calledWith,
            "a function whose attributes are not certain",
        );
    return function_.findings;
}


// The attributes that the text of `function_` declares, plus enclosing purity,
// with no inferred or overridden ones.
package Findings declaredFindings(
    in DeclaredFunction function_,
    in FunctionAttributes attributes,
) @safe @nogc nothrow pure {
    Findings result;
    result.pure_ =
        declaredFinding(attributes.isPure || function_.isPureFromOutside);
    result.nothrow_ = declaredFinding(attributes.isNothrow);
    result.nogc = declaredFinding(attributes.isNogc);
    result.safe = declaredFinding(attributes.safety == Safety.safe);
    return result;
}


// Whether D infers that the function, which the code calls, is `nothrow`. The
// rules read its body now if nothing did before.
package Finding nothrowOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    // An error in the body stops the compile when its turn comes.
    readNow(elaboration, index);
    const function_ = elaboration.functionAt(index);
    return function_.state == DeclaredFunction.State.inProgress
        ? Finding.unknown
        : function_.findings.nothrow_;
}


// Whether `throwing`, what the rules find for the expression at `node`, says
// that it can throw. It stops when they cannot tell.
package bool isBroken(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Finding throwing,
) {
    if (throwing == Finding.unknown)
        reading.notImplemented(
            node,
            "a value to destroy in an expression that calls a function whose"
                ~ " attributes are not certain",
        );
    return throwing == Finding.broken;
}


// Whether what the rules know of the function comes from its body. D infers
// nothing for a function that has none.
package bool isInferred(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    const instance = elaboration.functionAt(index).instance;
    return infersAttributes(elaboration, instance);
}


// As above, for the function that `instance` stands for. For most functions, the
// declaration of the function is sufficient to know it. That test is in line,
// and only the look at what is around the function is a call.
pragma(inline, true)
private bool infersAttributes(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    import snakebite.frontends.syntax.representation: Template;

    const template_ = &elaboration.templateOf(instance);
    if (template_.block.isNone)
        return false;
    return template_.form != Template.Form.function_
        || elaboration.scopeOf(instance).isAbsent(template_.type)
        || infersFromOutside(elaboration, instance);
}


// Whether D infers the attributes of a function with a body and a type because
// of what `instance`, which stands for the function, is in.
private bool infersFromOutside(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.definitions: isInTemplate;
    import snakebite.frontends.syntax.representation: Template;

    const outer = outsideTexts(elaboration, instance);
    if (outer.isNone)
        return false;
    const around = &elaboration.templateOf(outer);
    final switch (around.form) with (Template.Form) {
        case function_, functionTemplate, literal:
            return true;
        case mixinTemplate:
            return isInTemplate(elaboration, outer);
        case members:
            return isInTemplate(elaboration, outer)
                || isInSafe(elaboration, outer);
        case classMembers:
            return !canBeReplaced(elaboration, instance)
                && (isInTemplate(elaboration, outer)
                    || isInSafe(elaboration, outer));
        // Only the function that a use of the template stands for.
        case block:
            return hasNameOfTemplate(elaboration, instance);
        case constant, alias_, struct_, union_, class_, interface_:
            return false;
        case mixedStatements, mixedDeclarations:
            internalFailure("the text of a mixin is not around a function");
            return false;
    }
}


// Whether the function that `instance` stands for is a member of a class that D
// takes as one that a class can replace: `isVirtualMethod` in `funcsem.d` of
// dmd. A `final` one that replaces another one is that too.
package bool canBeReplaced(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    import snakebite.frontends.rules.classes: isFinal, isVirtual;
    import snakebite.frontends.syntax.representation: Template;

    const outer = outsideTexts(elaboration, instance);
    const template_ = elaboration.instance(instance).template_;
    return !outer.isNone
        && elaboration.templateOf(outer).form == Template.Form.classMembers
        && isVirtual(elaboration.scopeOf(instance), template_)
        && (elaboration.templateOf(instance).attributes.isOverride
            || !isFinal(elaboration, instance));
}


// The innermost instance around `instance` that is not the text of a mixin, or
// none: for D, what such a text declares is directly in what is around it.
private InstanceIndex outsideTexts(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex outer = elaboration.instance(instance).outer;
    while (!outer.isNone && elaboration.templateOf(outer).isMixedText)
        outer = elaboration.instance(outer).outer;
    return outer;
}


// Whether the function around the struct whose members are `members` says that
// it is `@safe`.
private bool isInSafe(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.meanings".InstanceIndex members,
) {
    import snakebite.frontends.rules.meanings: InstanceIndex;

    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex around = members;
    for (; !around.isNone; around = elaboration.instance(around).outer) {
        const template_ = &elaboration.templateOf(around);
        if (template_.isFunction && !template_.isMixedText)
            return template_.attributes.safety == Safety.safe;
    }
    return false;
}


// Whether the function that `instance` stands for, which is no template, has
// the name of the template that it is in.
package bool hasNameOfTemplate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    const scope_ = elaboration.scopeOf(instance);
    const template_ = elaboration.templateOf(instance);
    const outer = outsideTexts(elaboration, instance);
    // A function literal has no name.
    if (outer.isNone || template_.name.isNone)
        return false;
    const name = elaboration.templateOf(outer).name;
    return !name.isNone && elaboration.scopeOf(outer).identifierOf(name)
        == scope_.identifierOf(template_.name);
}


// Reads the body of the function and writes its code.
private void compile(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.rules.nocode: NoCode;
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.layouts: missingFor;
    import snakebite.frontends.rules.nesting:
        checkBodies, countedFunction, nestingOfBody;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    const instance = elaboration.functionAt(index).instance;
    const scope_ = elaboration.scopeOf(instance).inCode;
    const template_ = elaboration.instance(instance).template_;
    const start = scope_.template_(template_).calledWith;
    elaboration.checkStack(scope_, start);
    if (scope_.template_(template_).block.isNone)
        scope_.notImplemented(start, "a function with no body");
    const isCompiled = elaboration.functionAt(index).isCompiled;
    const notRunnable = elaboration.functionAt(index).notRunnable;
    if (!notRunnable.isNone && !isCompiled)
        scope_.notImplemented(
            notRunnable,
            missingFor(
                elaboration,
                typeAt(elaboration, scope_, notRunnable).get,
            ),
        );

    const outerNesting =
        elaboration.nesting.setUntilEnd(nestingOfBody(elaboration, index));
    checkBodies(elaboration, scope_, start);
    const outerCount = countedFunction(elaboration, scope_, start, instance);
    const attributes =
        attributesOf(elaboration, elaboration.functionAt(index));
    const outerPromises = elaboration.promises.setUntilEnd(attributes);
    const later = elaboration.readLater;
    const outerIsInTypeof = elaboration.isInTypeof.setUntilEnd(false);
    elaboration.functionAt(index).state = DeclaredFunction.State.inProgress;
    // Only what the body says of the function counts when another object has
    // the code.
    if (isCompiled)
        compileWith!NoCode(elaboration, index, scope_);
    else
        compileWith!CodeWriter(elaboration, index, scope_);
}


// Reads the body of the function, whose source is `scope_` and whose code goes
// to a `Writer`.
private void compileWith(Writer, Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
    in Scope scope_,
) {
    import snakebite.frontends.rules.closures:
        completeCode, dropCode, markUses;

    import snakebite.frontends.rules.reading: Reading;

    // `auto`: the rules change it.
    auto reading = Reading!(Lookup, Writer)(&elaboration, scope_);
    reading.beginFrame(elaboration.functionAt(index).frame);
    const uses = markUses(elaboration);
    const isValid = readBody(reading, index, uses);
    reading.endUnwinding;

    // `auto`: it gets what was found.
    auto function_ = &elaboration.functionAt(index);
    function_.state = isValid
        ? DeclaredFunction.State.valid
        : DeclaredFunction.State.invalid;
    const start = elaboration.templateOf(function_.instance).calledWith;
    if (!isValid) {
        dropCode(elaboration, uses);
        if (elaboration.numTests != 0 && !isSpeculative(elaboration, index))
            elaboration.hasErrorOutsideTests = true;
        if (function_.isAssumedValid && elaboration.numTests != 0)
            scope_.notImplemented(
                start,
                "a compile-time test that depends on the order of analysis",
            );
        return;
    }
    const attributes = &reading.promises;
    if (!reading.findings.keeps(*attributes))
        scope_.notImplemented(
            start,
            "a function whose attributes are not certain",
        );
    function_.findings.returnType = reading.findings.returnType;
    if (isInferred(elaboration, index)) {
        // dmd takes an attribute from a function when another one that it
        // calls asks for it before the end of the body.
        if (function_.isAskedInProgress)
            reading.findings.addIncompleteCall;
        function_.findings = withPromises(reading.findings, *attributes);
    }
    static if (reading.hasCode)
        completeCode(elaboration, index, reading.writer, uses);
}


// Whether a test that asks for the body of the function gets the errors in it
// as its answer. dmd reads the body of another function for the type of the
// result, and then an error in it is an error of the program
// (`functionSemantic3` in `funcsem.d`).
private bool isSpeculative(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    import snakebite.frontends.rules.definitions: isInTemplate;
    import snakebite.frontends.syntax.representation: Template;

    const instance = elaboration.functionAt(index).instance;
    if (elaboration.templateOf(instance).form != Template.Form.function_
            || isInTemplate(elaboration, instance))
        return true;
    // dmd reads a function in another one at its declaration, so the answer of
    // the test has the errors in it, or the function around it has them.
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex around = elaboration.instance(instance).outer;
    for (; !around.isNone; around = elaboration.instance(around).outer)
        if (elaboration.templateOf(around).isFunction)
            return true;
    return false;
}


private Findings withPromises(
    Findings findings,
    ref const FunctionAttributes attributes,
) @safe @nogc nothrow pure {
    final switch (attributes.safety) with (Safety) {
        case inferred:
            break;
        case safe, trusted:
            findings.safe = Finding.kept;
            break;
        case system:
            findings.safe = Finding.broken;
    }
    if (attributes.isPure)
        findings.pure_ = Finding.kept;
    if (attributes.isNothrow)
        findings.nothrow_ = Finding.kept;
    if (attributes.isNogc)
        findings.nogc = Finding.kept;
    return findings;
}


// Reads the body of the function `index`, whose attributes are the promises of
// the rules now and whose instance is the source of
// `reading`. `uses` is from before it. The result says whether it is valid.
private bool readBody(Reading)(
    ref Reading reading,
    in FunctionIndex index,
    in imported!"snakebite.frontends.rules.closures".UsesMark uses,
) {
    import snakebite.frontends.rules.classes: isVirtual;
    import snakebite.frontends.rules.closures: settleClosure;
    import snakebite.frontends.rules.constructors:
        checkFieldsSet, isInConstructor, startWithBase;
    import snakebite.frontends.rules.layouts: factsOf;
    import snakebite.frontends.rules.jumps: endJumps;
    import snakebite.frontends.rules.lifetimes: begin, StoredValue;
    import snakebite.frontends.rules.parametertypes: bindSequences;
    import snakebite.frontends.rules.statements: Flow, statement;
    import snakebite.native.value: TypeFacts;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const function_ = elaboration.functionAt(index);
    const template_ = elaboration.instance(function_.instance).template_;
    reading.function_ = index;
    reading.returnsPlace = function_.returnsPlace;
    reading.findings.returnType = function_.findings.returnType;
    reading.promises = elaboration.promises;
    reading.needsAttributes =
        reading.promises.hasPromise || isInferred(*elaboration, index);
    elaboration.demandBody(reading.source.module_, template_);
    elaboration.extend(
        function_.instance,
        reading.source.template_(template_).numSlots,
    );

    const truncated = elaboration.startLocals;
    reading.firstOwn = elaboration.locals.next;
    foreach (parameter; elaboration.parametersOf(function_))
        bindParameter(*elaboration, reading.source, parameter);
    if (function_.hasSequence)
        bindSequences(
            *elaboration,
            reading.source,
            template_,
            LocalIndex(reading.firstOwn.value + function_.hasThis),
        );

    const start = reading.source.template_(template_).calledWith;
    scope(exit) {
        reading.dropLives(reading.firstLive);
        reading.endControlFlow;
    }
    // The first parameter ends first.
    foreach_reverse (parameter; elaboration.parametersOf(function_))
        if (!parameter.isRef)
            begin(
                reading,
                StoredValue(parameter.type, placeOf(parameter), start),
            );
    const ends = ParameterEnds.of(reading);
    beginOut(reading, function_);
    if (elaboration.previews.dip1000)
        noteScope(reading, function_);
    const parsedBody = reading.source.bodyOf(template_);
    const hasPreconditions = reading.node(parsedBody).hasPreconditions;
    Flow preconditionFlow;
    if (hasPreconditions) {
        const preconditions = reading.firstChild(parsedBody);
        if (function_.hasObject && isVirtual(reading.source, template_))
            reading.notImplemented(
                preconditions,
                "contracts of a virtual method",
            );
        preconditionFlow = statement(reading, preconditions);
        endJumps(reading);
        reading.endControlFlow;
        if (reading.isInvalid)
            return false;
        reading.body_ = reading.source.after(preconditions);
    } else
        reading.body_ = parsedBody;
    reading.isOfConstructor = isInConstructor(reading);

    const startOfBody = reading.position;
    // `auto`: the end of the parameters can throw.
    auto flow = statement(reading, reading.body_);
    endJumps(reading);
    checkFieldsSet(reading, start);
    startWithBase(reading, startOfBody, start);
    if (reading.findings.returnType.isNull)
        reading.findings.returnType = Type(BasicType.void_);
    if (elaboration.previews.dip1000)
        checkReturnedScope(reading, function_, index);
    const returnsValue =
        !reading.findings.returnType.get.isAny(BasicType.void_);
    if (returnsValue && flow.assumed.falls)
        reading.invalid;
    else if (returnsValue && flow.possible.falls) {
        const record = reading.source.template_(template_);
        // A function literal has no name.
        const name =
            record.nameNode.isNone ? record.calledWith : record.nameNode;
        reading.trapAtEnd(
            elaboration.fileNameOf(reading.source, name),
            elaboration.lineOf(reading.source, name),
        );
        flow.possible.falls = false;
    }
    if (hasPreconditions) {
        preconditionFlow.follow(flow);
        flow = preconditionFlow;
    }
    const throwing = throwingOfBody(reading, flow);
    checkCopies(reading, reading.body_, throwing, ends);
    // dmd decides from the body without the end of the parameters.
    const exits = flow.assumed;
    flow.endParameters(reading, reading.firstLive);
    if (flow.possible.falls)
        reading.returnVoid;
    if (reading.hasUnwinding)
        finishUnwinding(reading, exits, throwing, ends);
    // The caller gets what the end of a parameter throws, whatever the body
    // does.
    if (ends.throwing != Finding.kept)
        flow.addThrow;
    settleNothrow(reading, flow);
    if (!reading.isInvalid)
        settleClosure(reading, uses);
    return !reading.isInvalid;
}


// The ends of the parameters that a function destroys.
private struct ParameterEnds {
    // Whether one of them can throw.
    private Finding throwing;
    // Whether that of the first parameter can: dmd looks at it first.
    private Finding throwingOfFirst;
    private bool isAny;

    // The code up to now has only the parameters to destroy.
    private static ParameterEnds of(Reading)(ref Reading reading) {
        import snakebite.frontends.rules.lifetimes: throwingOfEnd;
        import std.algorithm.comparison: max;

        ParameterEnds result;
        // The first parameter is the last one there.
        foreach (i; reading.firstLive .. reading.numLives) {
            result.isAny = true;
            result.throwingOfFirst =
                throwingOfEnd(reading, reading.live(i).value);
            result.throwing = max(result.throwing, result.throwingOfFirst);
        }
        return result;
    }
}


// Whether dmd finds that the body, whose flow is `flow`, can throw. The flow
// then agrees. Most functions have nothing to end for an exception, and there
// the answer can be that of the flow, which takes each open call as one that
// throws.
private Finding throwingOfBody(Reading)(
    ref Reading reading,
    ref imported!"snakebite.frontends.rules.statements".Flow flow,
) {
    if (!flow.assumed.throws)
        return Finding.kept;
    const needsAnswer =
        reading.hasUnwinding || reading.numLives != reading.firstLive;
    if (!needsAnswer || reading.isInvalid)
        return Finding.broken;
    const result = reading.throwing;
    if (result == Finding.kept)
        flow.assumed.throws = false;
    return result;
}


// dmd looks at the body again for each parameter that it destroys, after it
// made the copies of the results. When the function is `nothrow` without them,
// a copy that can throw is then an error. `throwing` is of the body, at
// `body_`.
private void checkCopies(Reading)(
    ref Reading reading,
    in NodeIndex body_,
    in Finding throwing,
    in ParameterEnds ends,
) {
    import std.algorithm.comparison: max;

    if (!ends.isAny || reading.throwingOfCopies == Finding.kept)
        return;
    // D infers the attributes of a function literal.
    const isNothrow = reading.promises.isNothrow || reading.function_.isNone
        || isInferred(*reading.elaboration, reading.function_);
    if (!isNothrow || throwing == Finding.broken
            || ends.throwingOfFirst == Finding.broken)
        return;
    const isKnown = max(
        throwing,
        ends.throwingOfFirst,
        reading.throwingOfCopies,
    ) != Finding.unknown;
    if (!isKnown)
        reading.notImplemented(body_, uncertainCalls);
    reading.invalid;
}


private enum uncertainCalls = "a value to destroy in a function that calls one"
    ~ " whose attributes are not certain";


// Writes the code that exceptions run in the function. Its body has the exits
// `body_` and throws what `throwing` says.
private void finishUnwinding(Reading)(
    ref Reading reading,
    imported!"snakebite.language.control.protection".StatementExits body_,
    in Finding throwing,
    in ParameterEnds ends,
) {
    import snakebite.frontends.rules.constructors: hasCatchForFields;
    import snakebite.language.control.protection: FunctionFacts, runsCleanups;

    if (reading.isInvalid || reading.unwinding.numHandlers == 0)
        return;
    // The exact answer replaces that of the flow.
    body_.throws = throwing == Finding.broken;
    const facts = FunctionFacts(
        body_,
        hasCatch: reading.unwinding.hasCatch || hasCatchForFields(reading),
        canParameterEndThrow: ends.throwing == Finding.broken,
    );
    const canRun = runsCleanups(facts);
    // What the body throws also decides how a parameter ends.
    const isBodyOpen = throwing == Finding.unknown && (!canRun || ends.isAny);
    if (isBodyOpen || (ends.throwing == Finding.unknown && !canRun))
        reading.notImplemented(reading.body_, uncertainCalls);
    if (!canRun && reading.unwinding.hasTrap)
        reading.notImplemented(
            reading.body_,
            "a scope that ends after a `do` that dmd takes for one with no end",
        );
    reading.unwinding.finish(reading, canRun);
}


// Notes that the function has a `scope` parameter, for `-preview=dip1000`: only
// rules for what refers to it can tell whether the body stays `@safe`.
private void noteScope(Reading)(
    ref Reading reading,
    in DeclaredFunction function_,
) {
    import snakebite.frontends.syntax.representation: Template;

    const index = reading.elaboration.instance(function_.instance).template_;
    const template_ = reading.source.template_(index);
    if (template_.extraArguments == Template.ExtraArguments.typed
            || template_.attributes.isScope
            || !scopeParameters(reading, function_).empty)
        reading.findings.loseCertainSafety;
}


// The parameters of the function that are `scope` and refer to something.
private auto scopeParameters(Reading)(
    ref Reading reading,
    in DeclaredFunction function_,
) {
    import snakebite.frontends.rules.layouts: hasPointers;
    import std.algorithm.iteration: filter, map;
    import std.typecons: tuple;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // `auto`: it is only to read.
    auto source = &reading.source;
    // `this` has no node in the text.
    const numHidden = function_.hasThis;
    return elaboration.parametersOf(function_)[numHidden .. $]
        .map!(each => tuple!("parameter", "node", "storage")(
            each,
            each.node,
            source.storageOf(each.node),
        ))
        .filter!(each => (each.storage.isScope || each.storage.isIn)
            && hasPointers(*elaboration, each.parameter.type));
}


// D checks which `scope` references a throw can let escape.
package void checkThrownScope(Reading)(ref Reading reading, in NodeIndex node) {
    if (!reading.elaboration.previews.dip1000 || reading.function_.isNone)
        return;
    const function_ = reading.elaboration.functionAt(reading.function_);
    foreach (each; scopeParameters(reading, function_))
        if (usesSlot(reading, node, each.parameter.slot))
            reading.notImplemented(node, "`throw` of a scope parameter");
}


// With `-preview=dip1000`, D does not permit a `scope` parameter in what the
// function returns, also when the function is not `@safe` (`onValue` of
// `escape.d`). When D infers the attributes of the function, it makes the
// parameter a `return scope` one. It does so only if nothing gave the parameter
// the address of a variable.
private void checkReturnedScope(Reading)(
    ref Reading reading,
    in DeclaredFunction function_,
    in FunctionIndex index,
) {
    import snakebite.frontends.rules.layouts: hasPointers;

    const canReturn = function_.returnsPlace || hasPointers(
        *reading.elaboration,
        reading.findings.returnType.get,
    );
    if (!canReturn)
        return;
    const isInferred = isInferred(*reading.elaboration, index);
    foreach (each; scopeParameters(reading, function_)) {
        if (each.storage.isReturn)
            continue;
        const slot = each.parameter.slot;
        const isRefused = mentions(reading, reading.body_, slot, Role.returned)
            && (!isInferred
                || mentions(reading, reading.body_, slot, Role.assigned));
        if (isRefused)
            reading.notImplemented(
                each.node,
                "a `scope` parameter in the result of a function, with"
                    ~ " `-preview=dip1000`",
            );
    }
}


// Where a function uses a parameter.
private enum Role {
    // In the expression of a `return`. Its length does not count.
    returned,
    // In the target of an assignment.
    assigned,
}


// Whether a part of the body at `node` can use the parameter `slot` as `role`
// says. A function literal can do it at any place in it.
private bool mentions(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in MemberSlot slot,
    in Role role,
) {
    const kind = reading.node(node).kind;
    if (kind == Node.Kind.functionLiteral)
        return true;
    if (role == Role.returned && kind == Node.Kind.return_
            || role == Role.assigned && kind == Node.Kind.assign)
        return usesSlot(reading, reading.firstChild(node), slot);
    foreach (child; reading.children(node))
        if (mentions(reading, child, slot, role))
            return true;
    return false;
}


private bool usesSlot(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in MemberSlot slot,
) {
    import snakebite.frontends.syntax.identifiers: Identifiers;
    import snakebite.frontends.syntax.representation: DotParts;

    const item = reading.node(node);
    if (item.kind == Node.Kind.functionLiteral)
        return true;
    if (item.kind == Node.Kind.slot)
        return item.slotUse.depth == 0 && item.slotUse.slot == slot;
    if (item.kind == Node.Kind.dot) {
        const parts = reading.parts!DotParts(node);
        const isLength = reading.source.identifierAt(parts.name)
            == Identifiers.WellKnown.length_;
        if (isLength && reading.node(parts.base).kind == Node.Kind.slot)
            return false;
    }
    foreach (child; reading.children(node))
        if (usesSlot(reading, child, slot))
            return true;
    return false;
}


// Finds whether the function can throw. `flow` is that of its body. dmd counts
// only what it can reach, and it infers the other attributes from each call.
private void settleNothrow(Reading)(
    ref Reading reading,
    in imported!"snakebite.frontends.rules.statements".Flow flow,
) {
    if (reading.findings.nothrow_ != Finding.broken || flow.assumed.throws)
        return;
    reading.findings.nothrow_ =
        reading.hasThrow ? Finding.unknown : Finding.kept;
}


// Gives each `out` parameter its first value.
private void beginOut(Reading)(
    ref Reading reading,
    in DeclaredFunction function_,
) {
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.rules.statements: initialOf;

    // `this` has no node in the text.
    const parameters =
        reading.elaboration.parametersOf(function_)[function_.hasThis .. $];
    foreach (parameter; parameters) {
        if (!reading.source.storageOf(parameter.node).isOut)
            continue;
        reading.store(
            initialOf(reading, parameter.type),
            CodeWriter.placeBehind(parameter.offset),
        );
    }
}


// Whether the template is a constructor that a call with no argument can call.
// `S()` is the initial value in D, so only `@disable this();` can have no
// parameter. D accepts a constructor that is a template.
private bool isForbiddenDefault(
    in Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".TemplateIndex index,
) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.constructors: isConstructor;
    import snakebite.frontends.syntax.representation: Template;

    const template_ = scope_.template_(index);
    if (template_.form != Template.Form.function_
            || !isConstructor(scope_, index))
        return false;
    if (template_.numCalledWith == 0)
        return !template_.attributes.isDisabled || !template_.block.isNone;
    const first = scope_.parts!ParameterParts(template_.calledWith);
    return !scope_.isAbsent(first.default_);
}


// Makes the parameter a local of the function of `scope_`.
private void bindParameter(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in DeclaredFunction.Parameter parameter,
) {
    const thisSlot = elaboration.templateOf(scope_.instance).thisSlot;
    // A parameter with no name has no slot.
    const isThis = !thisSlot.isNone && parameter.slot == thisSlot;
    const reference = isThis
        ? (parameter.isRef ? Local.Reference.this_ : Local.Reference.classThis)
        : (parameter.isRef ? Local.Reference.ref_ : Local.Reference.none);
    const local = Local(parameter.type, placeOf(parameter), reference);
    elaboration.addLocal(scope_, parameter.slot, local);
}


// Where the function has the value of `parameter`, or the address of the
// argument of a `ref` one.
private size_t placeOf(in DeclaredFunction.Parameter parameter)
    @safe @nogc nothrow pure
{
    import snakebite.backends.bytecode.writer: CodeWriter;

    return parameter.isInCaller
        ? CodeWriter.placeBehind(parameter.offset)
        : parameter.offset;
}


// A new instance for a use of the function literal at `node`.
private InstanceIndex literalInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.instances: Instance;
    import snakebite.frontends.rules.nesting: originAround;

    const template_ = scope_.node(node).template_;
    elaboration.demandBody(scope_.module_, template_);
    const Instance made = {
        module_: scope_.module_,
        template_: template_,
        outer: scope_.instance,
    };
    const origin = originAround(elaboration, scope_.instance);
    const numSlots = scope_.template_(template_).numSlots;
    return elaboration.addInstance(made, numSlots, origin);
}


// The function that the literal at `node` is, for a call of it that runs.
pragma(inline, false)
package Meaning literalFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    elaboration.checkStack(scope_, node);
    const instance = literalInstance(elaboration, scope_, node);
    // A `ref` parameter of a literal says so itself.
    const result = functionMeaning(elaboration, instance, /*refs*/ 0);
    // A function in the literal finds it there.
    elaboration.finish(instance, result);
    return result;
}


// What a call of a function literal gives.
package struct LiteralResult {
    package Type type;
    package bool returnsPlace;
    package Findings findings;
}


// Checks the function literal at `node`, with `numArguments` arguments that
// `Elaboration.callArguments` has last, or none when nothing calls it. The
// result is null when it is not valid. Each use of the literal reads it again:
// the names around it can have changed.
package Nullable!LiteralResult checkedLiteral(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Nullable!uint numArguments = Nullable!uint.init,
) {
    import snakebite.frontends.rules.calls: takesArgument;
    import snakebite.frontends.rules.lifetimes: begin, isDestroyed, StoredValue;
    import snakebite.frontends.rules.nocode: NoCode;
    import snakebite.frontends.rules.reading: Reading;
    import snakebite.frontends.rules.jumps: endJumps;
    import snakebite.frontends.rules.statements: statement;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    alias Result = Nullable!LiteralResult;

    elaboration.checkStack(scope_, node);
    const own = elaboration
        .scopeOf(literalInstance(elaboration, scope_, node)).inCode;
    const inner = scope_.isDetached ? own.detached : own;
    const template_ = scope_.node(node).template_;
    const record = scope_.template_(template_);
    // Not `auto`, which is `const` here: it gets what the function around the
    // literal says.
    FunctionAttributes attributes = record.attributes;
    attributes.isPure = attributes.isPure || elaboration.promises.isPure;
    const outerPromises = elaboration.promises.setUntilEnd(attributes);
    const outerIsInTypeof = elaboration.isInTypeof.setUntilEnd(false);
    // `auto`: the rules change it.
    auto reading = Reading!(Lookup, NoCode)(&elaboration, inner);
    reading.isInLiteral = true;
    reading.returnsPlace = attributes.isRef;
    reading.promises = attributes;
    // D infers those that the literal does not have.
    reading.needsAttributes = true;

    const truncated = elaboration.startLocals;
    reading.firstOwn = elaboration.locals.next;
    const numGiven = numArguments.get(record.numCalledWith);
    if (numGiven > record.numCalledWith)
        return Result.init;
    const firstArgument =
        elaboration.callArguments.length - numArguments.get(0);
    uint numDone;
    // The parameters to destroy.
    StoredValue[] owned;
    foreach (parameterNode; scope_.calledWith(template_)) {
        // `auto`: it can become a `ref` one.
        auto parameter = parameterAt(elaboration, inner, parameterNode);
        if (parameter.isNull)
            return Result.init;
        parameter.get.isRef = scope_.node(parameterNode).passedAs.isRef;
        const number = numDone++;
        const isGiven = number < numGiven;
        if (!isDefaultValid(elaboration, inner, parameter.get)
                || (!isGiven && scope_.isAbsent(parameter.get.default_)))
            return Result.init;
        if (isGiven && !numArguments.isNull && !takesArgument(
            elaboration,
            inner,
            parameter.get,
            elaboration.callArguments[firstArgument + number],
        ))
            return Result.init;
        bindParameter(elaboration, inner, parameter.get);
        const isOwned = !parameter.get.isRef
            && isDestroyed(reading, parameter.get.type);
        if (isOwned)
            owned ~=
                StoredValue(parameter.get.type, /*place*/ 0, parameterNode);
    }
    scope(exit) {
        reading.dropLives(reading.firstLive);
        reading.endUnwinding;
    }
    // The first parameter ends first.
    foreach_reverse (value; owned)
        begin(reading, value);
    const ends = ParameterEnds.of(reading);

    const bodyNode = inner.bodyOf(template_);
    // `auto`: the end of the parameters can throw.
    auto flow = statement(reading, bodyNode);
    endJumps(reading);
    const isVoid = reading.findings.returnType.isNull;
    if (!isVoid && flow.assumed.falls
            && !reading.findings.returnType.get.isAny(BasicType.void_))
        reading.invalid;
    if (reading.isInvalid)
        return Result.init;
    checkCopies(reading, bodyNode, throwingOfBody(reading, flow), ends);
    if (reading.isInvalid)
        return Result.init;
    if (ends.throwing != Finding.kept)
        flow.addThrow;
    settleNothrow(reading, flow);
    if (!reading.findings.keeps(attributes))
        scope_.notImplemented(
            node,
            "a function literal whose attributes are not certain",
        );
    return LiteralResult(
        isVoid ? Type(BasicType.void_) : reading.findings.returnType.get,
        reading.returnsPlace,
        withPromises(reading.findings, attributes),
    ).nullable;
}
