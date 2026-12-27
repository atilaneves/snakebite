module snakebite.frontends.rules.functions;


private:


import snakebite.backends.bytecode.vm: Function;
import snakebite.frontends.rules.elaboration: Elaboration, Local, Scope;
import snakebite.frontends.rules.meanings:
    DefaultIndex, FunctionIndex, InstanceIndex, Meaning;
import snakebite.frontends.rules.nesting: Nesting;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, FunctionAttributes, ParameterParts, Qualifiers, Safety,
    Template;
import std.typecons: nullable, Nullable;


// What the rules find in the body of a function. D infers the attributes of
// some functions from it.
package struct Findings {
    // None until the first `return`, for a function that has no type in the
    // text.
    package Nullable!Type returnType;
    package bool isSafe = true;
    package bool isPure = true;
    package bool isNothrow = true;
    package bool isNogc = true;
    // Whether what the function returns can have the address of what a `ref`
    // parameter or `this` refers to: D infers `return` for that one.
    package bool givesAddress;

    // The body calls a function with the attributes `called`.
    package void addCall(in Findings called) @safe @nogc nothrow pure {
        isSafe = isSafe && called.isSafe;
        isPure = isPure && called.isPure;
        isNothrow = isNothrow && called.isNothrow;
        isNogc = isNogc && called.isNogc;
    }

    // Whether the body keeps each promise in `attributes`.
    package bool keeps(in FunctionAttributes attributes) const
        @safe @nogc nothrow pure
    {
        return (isSafe || attributes.safety != Safety.safe)
            && (isPure || !attributes.isPure)
            && (isNothrow || !attributes.isNothrow)
            && (isNogc || !attributes.isNogc);
    }
}


// A function: one instance, with what a call needs to know of it.
package(snakebite.frontends) struct DeclaredFunction {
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
    // member of a struct is called on.
    package bool hasThis;
    // The place of the first parameter in those of all functions: see
    // `Elaboration.parametersOf`.
    package uint firstParameter;
    package(snakebite.frontends) uint numParameters;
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
    // Whether something took the body for a valid one before all of it was
    // read.
    package bool isAssumedValid;
    package Findings findings;

    package(snakebite.frontends) Type returnType() const
        @safe @nogc nothrow pure
    {
        return findings.returnType.get;
    }
}


// The type of `this` in the function `instance` of a struct or a union.
package Type typeOfThis(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    const outer = elaboration.instance(instance).outer;
    const qualifiers = elaboration.templateOf(instance).attributes.qualifiers;
    return elaboration
        .qualified(elaboration.instance(outer).result.type, qualifiers);
}


// Lets the text of the declaration of the function of `scope_` name `this`,
// which is at `slot`. Nothing calls the function there.
package void declareThis(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in MemberSlot slot,
) {
    const type = typeOfThis(elaboration, scope_.instance);
    const local = Local(type, /*place*/ 0, /*isRef*/ true);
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
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.layouts: factsOf, isPassedInMemory;
    import snakebite.native.value: TypeFacts;

    const scope_ = elaboration.scopeOf(instance);
    const template_ = elaboration.templateOf(instance);
    if (!template_.outer.isNone && isInFunction(elaboration, instance))
        scope_.notImplementedAt(
            scope_.positionOf(template_.calledWith),
            "a function in a function",
        );
    if (isForbiddenDefault(scope_, elaboration.instance(instance).template_))
        return Meaning.invalid;
    const attributes = template_.attributes;
    DeclaredFunction result = {
        instance: instance,
        returnsPlace: attributes.isRef,
    };
    // The qualifiers are those of `this`, and such a function has none.
    if (attributes.isStatic && attributes.qualifiers != Qualifiers.none)
        return Meaning.invalid;
    enum maxOfProperty = 2;
    if (attributes.isProperty && template_.numCalledWith > maxOfProperty)
        return Meaning.invalid;
    if (attributes.isRef && attributes.isAuto)
        scope_.notImplementedAt(
            scope_.positionOf(template_.calledWith),
            "a function that returns `auto ref`",
        );

    result.findings.isSafe = attributes.safety == Safety.safe
        || attributes.safety == Safety.trusted;
    result.findings.isPure = attributes.isPure;
    result.findings.isNothrow = attributes.isNothrow;
    result.findings.isNogc = attributes.isNogc;

    result.hasThis = !template_.thisSlot.isNone;
    result.firstParameter = elaboration
        .addParameters(template_.numCalledWith + result.hasThis);
    bool hasInoutParameter;
    // The text of the parameters can use `this`.
    const truncated = elaboration.startLocals;
    if (result.hasThis) {
        const DeclaredFunction.Parameter this_ = {
            type: typeOfThis(elaboration, instance),
            offset: result.frame.reserve(TypeFacts.pointer),
            isRef: true,
            slot: template_.thisSlot,
        };
        hasInoutParameter = elaboration.hasInout(this_.type);
        elaboration.setParameter(result.firstParameter, this_);
        ++result.numParameters;
        bindParameter(elaboration, scope_, this_);
    }
    uint numDone;
    foreach (node; scope_.calledWith(
        elaboration.instance(instance).template_,
    )) {
        // `auto`: it gets its place.
        auto parameter = parameterAt(elaboration, scope_, node);
        if (parameter.isNull)
            return Meaning.invalid;
        const number = numDone++;
        const place = result.firstParameter + result.numParameters++;
        const passedAs = scope_.node(node).passedAs;
        if (passedAs.isAuto && template_.form == Template.Form.function_) {
            // The default says then whether it is a `ref`.
            if (!scope_.isAbsent(parameter.get.default_))
                scope_.notImplemented(node, defaultOfAutoRef);
            return Meaning.invalid;
        }
        parameter.get.isRef = passedAs.isRefFor((refs >> number & 1) != 0);
        // D reads the default argument here, and not at each call.
        if (!scope_.isAbsent(parameter.get.default_)) {
            const value = defaultValue(elaboration, scope_, parameter.get);
            if (value.isNull)
                return Meaning.invalid;
            parameter.get.defaultValue = elaboration.addDefault(value.get);
        }
        const type = scope_.parts!ParameterParts(node).type;
        if (!elaboration.isOfFunctions(parameter.get.type)) {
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


// Whether the function `instance` is in another one: a mixin can be in it.
private bool isInFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex around = elaboration.instance(instance).outer;
    for (; !around.isNone; around = elaboration.instance(around).outer) {
        const template_ = elaboration.templateOf(around);
        // It is a function of the struct.
        if (template_.hasMembers)
            return false;
        if (template_.isFunction)
            return true;
    }
    return false;
}


package enum defaultOfAutoRef = "a default of an `auto ref`";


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
        case pointer, dynamicArray, associativeArray:
            return true;
        case staticArray:
            return holdsAddress(elaboration, scope_, elaboration.nextOf(type));
        case enum_, struct_, union_, functionLiteral, placeholder:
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

    const parts = scope_.parts!ParameterParts(node);
    const type = typeAt(elaboration, scope_, parts.type);
    if (type.isNull || type.get.isAny(BasicType.void_))
        return Nullable!(DeclaredFunction.Parameter).init;
    DeclaredFunction.Parameter parameter = {
        type: type.get,
        slot: scope_.node(node).memberSlot,
        default_: parts.default_,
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
    import snakebite.frontends.syntax.restored: setUntilEnd;

    if (parameter.isRef)
        scope_.notImplemented(parameter.default_, "a default of a `ref`");
    const outer = elaboration.isInDefault.setUntilEnd(true);
    // `auto`: the rules change it.
    auto reading = checkingOf(elaboration, scope_);
    const type = elaboration.withoutInout(parameter.type, Qualifiers.none);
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


// Whether a parameter of the function says what `inout` stands for.
package bool hasInoutParameter(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    import std.algorithm.searching: any;

    return elaboration
        .parametersOf(elaboration.functionAt(index))
        .any!(parameter => elaboration.hasInout(parameter.type));
}


// Something asks for the body of a function. D reads the body at once when an
// error is an answer, and otherwise after what asks. False when the body is
// known not to be valid.
package bool demandBody(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    // `auto`: its state changes.
    auto function_ = &elaboration.functionAt(index);
    if (elaboration.templateOf(function_.instance).block.isNone)
        return true;
    const isUnread = function_.state == DeclaredFunction.State.unread;
    if (isUnread && !function_.isQueued)
        function_.nesting = elaboration.nesting;
    if (elaboration.numTests == 0 && isUnread) {
        if (!function_.isQueued)
            elaboration.enqueue(index);
        function_.isQueued = true;
        return true;
    }
    if (function_.state == DeclaredFunction.State.inProgress)
        function_.isAssumedValid = true;
    return readNow(elaboration, index);
}


// Reads the body now if nothing did before. False when it is not valid.
package(snakebite.frontends) bool readNow(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    if (elaboration.functionAt(index).state == DeclaredFunction.State.unread)
        compile(elaboration, index);
    return elaboration.functionAt(index).state
        != DeclaredFunction.State.invalid;
}


// Whether what the rules know of the function comes from its body. D infers
// nothing for a function that has none.
package bool isInferred(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    const instance = elaboration.functionAt(index).instance;
    const template_ = elaboration.templateOf(instance);
    if (template_.block.isNone)
        return false;
    if (template_.form != Template.Form.function_)
        return true;
    const scope_ = elaboration.scopeOf(instance);
    if (scope_.isAbsent(template_.type))
        return true;
    // Of the functions in a template, dmd infers the one with its name.
    return hasNameOfTemplate(elaboration, index);
}


// Whether the function, which is no template, has the name of the template that
// it is in.
package bool hasNameOfTemplate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    const instance = elaboration.functionAt(index).instance;
    const scope_ = elaboration.scopeOf(instance);
    const template_ = elaboration.templateOf(instance);
    // A function literal has no name.
    if (template_.outer.isNone || template_.name.isNone)
        return false;
    const outer = scope_.template_(template_.outer).name;
    return !outer.isNone
        && scope_.identifierOf(outer) == scope_.identifierOf(template_.name);
}


// Reads the body of the function and writes its code.
private void compile(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.layouts: missingFor;
    import snakebite.frontends.rules.nesting:
        checkBodies, countedFunction, nestingOfBody;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    const instance = elaboration.functionAt(index).instance;
    const scope_ = elaboration.scopeOf(instance).inCode;
    const template_ = elaboration.instance(instance).template_;
    const attributes = scope_.template_(template_).attributes;
    const start = scope_.template_(template_).calledWith;
    elaboration.checkStack(scope_, start);
    if (scope_.template_(template_).block.isNone)
        scope_.notImplemented(start, "a function with no body");
    const notRunnable = elaboration.functionAt(index).notRunnable;
    if (!notRunnable.isNone)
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
    const outerPromises = elaboration.promises.setUntilEnd(attributes);
    const later = elaboration.readLater;
    const outerIsInTypeof = elaboration.isInTypeof.setUntilEnd(false);
    elaboration.functionAt(index).state = DeclaredFunction.State.inProgress;
    // `auto`: the reading moves the writer.
    auto reading = readingOf(elaboration, scope_, elaboration.newWriter);
    reading.beginFrame(elaboration.functionAt(index).frame);
    const isValid = readBody(reading, index);

    // `auto`: it gets what was found.
    auto function_ = &elaboration.functionAt(index);
    function_.state = isValid
        ? DeclaredFunction.State.valid
        : DeclaredFunction.State.invalid;
    if (!isValid) {
        if (function_.isAssumedValid && elaboration.numTests != 0)
            scope_.notImplemented(
                start,
                "a compile-time test that depends on the order of analysis",
            );
        return;
    }
    if (!reading.findings.keeps(attributes))
        scope_.notImplemented(
            start,
            "a function whose attributes are not certain",
        );
    function_.findings.returnType = reading.findings.returnType;
    if (isInferred(elaboration, index))
        function_.findings = withPromises(reading.findings, attributes);
    elaboration.complete(index, reading.writer);
}


private Findings withPromises(
    Findings findings,
    in FunctionAttributes attributes,
) @safe @nogc nothrow pure {
    final switch (attributes.safety) with (Safety) {
        case inferred, safe:
            break;
        case trusted:
            findings.isSafe = true;
            break;
        case system:
            findings.isSafe = false;
    }
    return findings;
}


private auto readingOf(Lookup, Writer)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    Writer writer,
) {
    import snakebite.frontends.rules.reading: Reading;

    return Reading!(Lookup, Writer)(&elaboration, scope_, writer);
}


// Reads the body of the function `index`, whose instance is the source of
// `reading`. The result says whether it is valid.
private bool readBody(Reading)(ref Reading reading, in FunctionIndex index) {
    import snakebite.frontends.rules.constructors:
        checkFieldsSet, isInConstructor;
    import snakebite.frontends.rules.layouts: factsOf;
    import snakebite.frontends.rules.lifetimes: begin, leave, StoredValue;
    import snakebite.frontends.rules.statements: statement;
    import snakebite.native.value: TypeFacts;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const function_ = elaboration.functionAt(index);
    const template_ = elaboration.instance(function_.instance).template_;
    reading.function_ = index;
    reading.returnsPlace = function_.returnsPlace;
    reading.findings.returnType = function_.findings.returnType;
    reading.promises = reading.source.template_(template_).attributes;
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

    const start = reading.source.template_(template_).calledWith;
    scope(exit) reading.dropLives(reading.firstLive);
    // The first parameter ends first.
    foreach_reverse (parameter; elaboration.parametersOf(function_))
        if (!parameter.isRef)
            begin(
                reading,
                StoredValue(parameter.type, placeOf(parameter), start),
            );
    reading.body_ = reading.source.bodyOf(template_);
    reading.isOfConstructor = isInConstructor(reading);

    const flow = statement(reading, reading.body_);
    checkFieldsSet(reading, reading.source.template_(template_).calledWith);
    if (reading.findings.returnType.isNull)
        reading.findings.returnType = Type(BasicType.void_);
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
    } else if (flow.possible.falls) {
        leave(reading, reading.firstLive);
        reading.returnVoid;
    }
    return !reading.isInvalid;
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
    // `auto`: it gets what the parameter is.
    auto local = Local(parameter.type, placeOf(parameter), parameter.isRef);
    const thisSlot = elaboration.templateOf(scope_.instance).thisSlot;
    local.isThis = parameter.isRef && parameter.slot == thisSlot;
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
    return functionMeaning(elaboration, instance, /*refs*/ 0);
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
    import snakebite.frontends.rules.nocode: NoCode;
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
    auto reading = readingOf(elaboration, inner, NoCode.init);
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
    }

    const flow = statement(reading, inner.bodyOf(template_));
    const isVoid = reading.findings.returnType.isNull;
    if (!isVoid && flow.assumed.falls
            && !reading.findings.returnType.get.isAny(BasicType.void_))
        reading.invalid;
    if (reading.isInvalid)
        return Result.init;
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
