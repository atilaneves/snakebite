module snakebite.frontends.rules.nativecalls;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.ffi.abi: ValueKind;
import snakebite.ffi.argumentplan: Linkage;
import snakebite.ffi.callplan: CallPlan, NativeSignature;
import snakebite.frontends.rules.elaboration: CallArgument, Elaboration, Scope;
import snakebite.frontends.rules.functions: DeclaredFunction;
import snakebite.frontends.rules.mangling: isConstructor;
import snakebite.frontends.rules.meanings: FunctionIndex, InstanceIndex;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Template;
import snakebite.native.address: Address;


// The facts of a type that `snakebite.ffi.abi` asks for. A function can have a
// value of the type, or it is `void`.
private struct NativeType(Lookup) {
    private Elaboration!Lookup* _elaboration;
    // The function whose value it is: a type that the functions do not have yet
    // stops there.
    private InstanceIndex _function;
    private Type _type;

    public ValueKind kind() {
        import snakebite.failure.report: internalFailure;

        final switch (_elaboration.kindOf(_type)) with (TypeTable.Kind) {
            case basic:
                return kindOf(_type.basic);
            case pointer:
                return _elaboration.isFunctionPointer(_type)
                    ? ValueKind.functionPointer
                    : ValueKind.pointer;
            case associativeArray, class_, interface_:
                return ValueKind.pointer;
            case delegate_:
                return ValueKind.delegate_;
            case dynamicArray:
                return ValueKind.slice;
            case staticArray:
                return ValueKind.staticArray;
            case struct_, union_:
                return ValueKind.aggregate;
            case enum_:
                return NativeType(
                    _elaboration,
                    _function,
                    _elaboration.nextOf(_type),
                ).kind;
            case functionLiteral, function_, parameter, placeholder:
                internalFailure("no function has a value of this type");
        }
    }

    private static ValueKind kindOf(in BasicType type)
        @safe @nogc nothrow pure
    {
        import snakebite.failure.report: internalFailure;

        final switch (type) with (BasicType) {
            case void_:
                return ValueKind.void_;
            case noreturn_:
                return ValueKind.noreturn_;
            case null_:
                return ValueKind.pointer;
            case bool_, ubyte_, ushort_, uint_, ulong_, char_, wchar_, dchar_:
                return ValueKind.unsigned;
            case byte_, short_, int_, long_:
                return ValueKind.signed;
            case float_, double_:
                return ValueKind.floating;
            case real_:
                return ValueKind.extended;
            case ifloat_, idouble_, ireal_, cfloat_, cdouble_, creal_:
                internalFailure("no function has a value of this type");
        }
    }

    public size_t numBytes() {
        return facts.size;
    }

    public size_t alignment() {
        return facts.alignment;
    }

    private auto facts() {
        import snakebite.frontends.rules.layouts: factsOf;

        const scope_ = _elaboration.scopeOf(_function);
        return factsOf(*_elaboration, scope_, _type);
    }

    public NativeType element() {
        return NativeType(
            _elaboration,
            _function,
            _elaboration.nextOf(_type),
        );
    }

    public size_t numElements() {
        return cast(size_t) _elaboration.lengthOf(_type);
    }

    public auto fields() {
        import std.algorithm.iteration: map;

        static struct Field {
            public NativeType type;
            public size_t offset;
        }

        // `auto`: the function literal takes the types from it.
        auto elaboration = _elaboration;
        const function_ = _function;
        return elaboration.aggregateOf(_type).indices.map!((index) {
            const field = elaboration.field(index);
            return Field(
                NativeType(elaboration, function_, field.type),
                cast(size_t) field.offset,
            );
        });
    }

    // A function has no value of a type with a copy constructor.
    public bool isTriviallyCopyable() {
        const aggregate = _elaboration.aggregateOf(_type);
        return !aggregate.hasDestructor && !aggregate.hasPostblit
            && !aggregate.hasContext;
    }
}


// Whether a call can give the function `template_` more arguments than it has
// parameters, as C does it.
package bool isUntypedVariadicOfC(in Template template_)
    @safe @nogc nothrow pure
{
    import snakebite.ffi.argumentplan: isVariadicOfC;

    return template_.extraArguments == Template.ExtraArguments.untyped
        && template_.attributes.linkage.isVariadicOfC;
}


// The arguments of a call: those that `Elaboration.callArguments` has from
// `first` on.
package struct GivenArguments {
    package uint first;
    package uint numArguments;
}


// The value that the call gives a function of C for `argument`, which has no
// parameter.
package Value promoted(Reading)(
    ref Reading reading,
    in CallArgument argument,
) {
    import snakebite.frontends.rules.expressions: castTo, implicitlyConverted;
    import snakebite.frontends.rules.lifetimes: hasLifetime;

    const own = reading.settled(argument.kept.get(argument.value));
    // dmd promotes a `float`, but not a value of an enum of `float`.
    if (!own.type.isBasic && own.isNumber && own.basic == BasicType.float_)
        return own;
    const value = reading.withoutEnum(own);
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    final switch (elaboration.kindOf(value.type)) with (TypeTable.Kind) {
        case basic:
            break;
        case pointer, class_, interface_:
            return value;
        case struct_, union_:
            return hasLifetime(reading, value.type)
                ? reading.invalid
                : value;
        // D refuses them, also a string literal.
        case dynamicArray, staticArray:
            return reading.invalid;
        case associativeArray, enum_, functionLiteral, function_, delegate_,
                parameter, placeholder:
            stopAtPromoted(reading, argument);
    }
    final switch (value.basic) with (BasicType) {
        case bool_, byte_, ubyte_, short_, ushort_, char_, wchar_:
            return implicitlyConverted(
                reading,
                value,
                Type(int_),
                argument.node,
            );
        case dchar_:
            return implicitlyConverted(
                reading,
                value,
                Type(uint_),
                argument.node,
            );
        case int_, uint_, long_, ulong_:
            return value;
        case null_:
            return implicitlyConverted(
                reading,
                value,
                elaboration.pointerTo(Type(void_)),
                argument.node,
            );
        case void_:
            return reading.invalid;
        case float_:
            return castTo(reading, value, double_);
        case double_, real_:
            return value;
        case ifloat_, idouble_, ireal_, cfloat_, cdouble_, creal_, noreturn_:
            reading.notImplemented(
                argument.node,
                "this argument of a variadic function",
            );
    }
}


private noreturn stopAtPromoted(Reading)(
    ref Reading reading,
    in CallArgument argument,
) {
    import snakebite.frontends.rules.layouts: missingFor;
    import std.conv: text;

    const value = missingFor(*reading.elaboration, argument.value.type);
    reading.notImplemented(
        argument.node,
        text(value, ", as an argument of a variadic function"),
    );
}


// Writes the call of the compiled function `index`, which returns `type`, with
// the arguments `given`. Gives what the function returns: the place of a value
// when it returns one.
package Value writeNativeCall(Reading)(
    ref Reading reading,
    in FunctionIndex index,
    in Type type,
    in GivenArguments given,
) {
    import snakebite.backends.bytecode.vm: CallSite, discardResult;
    import snakebite.frontends.rules.intrinsics: builtinOf;
    import snakebite.native.value: TypeFacts;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const function_ = elaboration.functionAt(index);
    // `auto`: a pointer to a function that writes.
    auto builtin = builtinOf(*elaboration, function_);
    const plan =
        builtin is null ? planOf(*elaboration, index, given) : null;
    // `auto`: the loop sets them.
    auto arguments = elaboration.arguments(given.numArguments);
    foreach (i; 0 .. given.numArguments) {
        const value = elaboration.callArguments[given.first + i].value;
        const isRef = i < function_.numParameters
            && elaboration.parametersOf(function_)[i].isRef;
        arguments[i] = isRef
            ? argumentAt(reading.addressOf(value.place), size_t.sizeof)
            : argumentOf(reading, value);
    }
    // The call for a result of `width` bytes.
    auto site(in size_t width) {
        return builtin is null
            ? CallSite.native(plan, arguments, width)
            : CallSite.builtin(builtin, arguments, width);
    }
    if (function_.returnsPlace) {
        const address = reading.reserveTemporary(TypeFacts.pointer);
        reading.call(site(size_t.sizeof), address);
        return Value.ofPlace(CodeWriter.placeBehind(address), type);
    }
    if (type.isAny(BasicType.void_)) {
        // A constructor gives the address of the value that it made.
        const result = isConstructor(*elaboration, function_)
            ? reading.reserveTemporary(TypeFacts.pointer)
            : discardResult;
        reading.call(site(/*width*/ 0), result);
        return Value.init;
    }
    const size = reading.factsOf(type).size;
    const kind = elaboration.kindOf(type);
    if (!kind.isAggregate && kind != TypeTable.Kind.staticArray) {
        reading.call(site(size));
        return reading.lastResult(type);
    }
    // The function can write the result while it reads what an argument refers
    // to, so no variable is the place of it.
    const place = reading.temporary(type);
    reading.call(site(size), place);
    return Value.ofNew(place, type);
}


// Where the code has `value` in the frame, for a call that reads it.
private imported!"snakebite.backends.bytecode.vm".Arg argumentOf(Reading)(
    ref Reading reading,
    in Value value,
) {
    const width = reading.factsOf(value.type).size;
    const isReady = !value.isConstant && !value.isResult
        && CodeWriter.isInFrame(value.place);
    if (isReady)
        return argumentAt(value.place, width);
    const place = reading.temporary(value.type);
    reading.store(value, place);
    return argumentAt(place, width);
}


// The argument of `width` bytes at `place`. Only a function with a frame has a
// place for it, and this is for one that has none.
private imported!"snakebite.backends.bytecode.vm".Arg argumentAt(
    in size_t place,
    in size_t width,
) @safe @nogc nothrow pure {
    import snakebite.backends.bytecode.vm: Arg;

    return Arg(place, /*calleeOffset*/ 0, width);
}


// How to call the function. The plan is the one of the function, but for a
// call that gives a variadic function more arguments.
private const(CallPlan)* planOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
    in GivenArguments given,
) {
    import snakebite.frontends.rules.functions: isInferred, readNow;

    // The symbol has the attributes. One of a body with an error stops there.
    if (isInferred(elaboration, index))
        readNow(elaboration, index);
    const function_ = elaboration.functionAt(index);
    if (function_.plan !is null)
        return function_.plan;
    // `auto`: `Elaboration` keeps it.
    auto plan = newPlan(elaboration, function_, given);
    if (!isUntypedVariadicOfC(elaboration.templateOf(function_.instance)))
        elaboration.functionAt(index).plan = plan;
    return plan;
}


private const(CallPlan)* newPlan(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction function_,
    in GivenArguments given,
) {
    import snakebite.frontends.rules.mangling: symbolOf;

    noteOutside(elaboration, function_);
    return elaboration.planOf(
        nativeSignatureOf(elaboration, function_, given),
        symbolOf(elaboration, function_),
        nameOf(elaboration, function_),
    );
}


// Notes that the code takes `function_` from another object.
private void noteOutside(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction function_,
) {
    import snakebite.frontends.rules.mangling: symbolOf;

    const instance = elaboration.instance(function_.instance);
    elaboration.noteOutside(
        symbolOf(elaboration, function_),
        instance.module_,
        elaboration.templateOf(function_.instance).calledWith,
    );
}


private const(char)[] nameOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction function_,
) {
    const template_ = &elaboration.templateOf(function_.instance);
    const scope_ = elaboration.scopeOf(function_.instance);
    return elaboration.spellingOf(scope_.identifierOf(template_.name));
}


// How to call the function that an object has in the place of the function
// `index` in its virtual table.
package DeclaredFunction.TableCall tableCallOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    const function_ = elaboration.functionAt(index);
    if (function_.tableCall.plan is null) {
        elaboration.functionAt(index).tableCall = DeclaredFunction.TableCall(
            elaboration.planOf(nativeSignatureOf(elaboration, function_)),
            elaboration.signatureOf(
                elaboration.scopeOf(function_.instance),
                function_,
            ),
        );
    }
    return elaboration.functionAt(index).tableCall;
}


// How native code calls the declared function with no more arguments than it
// has parameters.
private NativeSignature nativeSignatureOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction function_,
) {
    const given = GivenArguments(/*first*/ 0, function_.numParameters);
    return nativeSignatureOf(elaboration, function_, given);
}


// How native code calls the declared function with the arguments `given`.
private NativeSignature nativeSignatureOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction function_,
    in GivenArguments given,
) {
    const template_ = &elaboration.templateOf(function_.instance);
    return nativeSignatureOf(
        elaboration,
        function_.instance,
        function_,
        given,
        CallForm(
            linkage: template_.attributes.linkage,
            isVariadic: isUntypedVariadicOfC(*template_),
            returnsAddress: function_.returnsPlace
                || isConstructor(elaboration, function_),
        ),
    );
}


// What the convention of a call needs to know of a function besides its types.
private struct CallForm {
    private Linkage linkage;
    // Whether it has a `...` with no type.
    private bool isVariadic;
    // Whether it gives the address of a value of its type.
    private bool returnsAddress;
}


// As above, for a function that `form` describes. `user` is the function whose
// code has the values.
private NativeSignature nativeSignatureOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex user,
    in DeclaredFunction function_,
    in GivenArguments given,
    in CallForm form,
) {
    import snakebite.ffi.abi: NativeArgument, NativeCallee, signatureOf;
    import std.algorithm.iteration: map;
    import std.range: iota;

    alias Native = NativeType!Lookup;

    // `auto`: a question to a type can change the elaboration.
    auto callee = NativeCallee!Native(
        linkage: form.linkage == Linkage.default_ ? Linkage.d : form.linkage,
        hasContext: function_.hasThis,
        isVariadic: form.isVariadic,
        isVariadicCall: form.isVariadic,
        result: Native(&elaboration, user, function_.returnType),
        returnsAddress: form.returnsAddress,
    );
    // `auto`: the signature goes over them.
    auto arguments = iota(
        uint(function_.hasThis),
        given.numArguments,
    ).map!((i) {
        if (i >= function_.numParameters)
            return NativeArgument!Native(Native(
                &elaboration,
                user,
                elaboration.callArguments[given.first + i].value.type,
            ));
        const parameter = elaboration.parametersOf(function_)[i];
        return NativeArgument!Native(
            Native(&elaboration, user, parameter.type),
            isIndirect: parameter.isRef,
        );
    });
    return signatureOf(callee, arguments);
}


// How to call the native code that a pointer to a function of the type `type`
// points to.
package const(CallPlan)* planOfType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
) {
    import snakebite.frontends.rules.functiontypes: functionOfType;

    const index = functionOfType(elaboration, scope_, type);
    const function_ = elaboration.functionAt(index);
    if (function_.plan !is null)
        return function_.plan;
    // `auto`: `Elaboration` keeps it.
    auto plan = elaboration.planOf(nativeSignatureOf(
        elaboration,
        scope_.instance,
        function_,
        GivenArguments(/*first*/ 0, function_.numParameters),
        CallForm(linkage: elaboration.useOf(type).linkage),
    ));
    elaboration.functionAt(index).plan = plan;
    return plan;
}


// The place that native code has for the argument of `parameter`.
package(snakebite.frontends)
imported!"snakebite.native.signature".Shape shapeOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in DeclaredFunction.Parameter parameter,
) {
    import snakebite.ffi.abi: registerClassOf;
    import snakebite.frontends.rules.layouts: factsOf;
    import snakebite.native.signature: Shape;

    const class_ = parameter.hasAddress
        ? Shape.Class.integer
        : NativeType!Lookup(&elaboration, scope_.instance, parameter.type)
            .kind
            .registerClassOf;
    return Shape.of(factsOf(elaboration, scope_, parameter), class_);
}


// The address of the function `index`, as the value of a pointer to it.
package Address addressOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    import snakebite.frontends.rules.mangling: symbolOf;

    const function_ = elaboration.functionAt(index);
    if (function_.isCompiled) {
        noteOutside(elaboration, function_);
        return elaboration.addressOfSymbol(
            symbolOf(elaboration, function_),
            nameOf(elaboration, function_),
        );
    }
    return elaboration.addressOfGuest(
        function_.code,
        nativeSignatureOf(elaboration, function_),
    );
}
