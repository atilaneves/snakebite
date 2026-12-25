module snakebite.frontends.rules.nativecalls;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.ffi.abi: ValueKind;
import snakebite.ffi.argumentplan: Linkage;
import snakebite.ffi.callplan: CallPlan;
import snakebite.frontends.rules.elaboration: CallArgument, Elaboration;
import snakebite.frontends.rules.functions: DeclaredFunction;
import snakebite.frontends.rules.meanings: FunctionIndex;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Owner, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Template;


// The facts of a type that `snakebite.ffi.abi` asks for. A function can have a
// value of the type, or it is `void`.
private struct NativeType(Lookup) {
    private Elaboration!Lookup* _elaboration;
    private Type _type;

    public ValueKind kind() {
        import snakebite.failure.report: internalFailure;

        final switch (_elaboration.kindOf(_type)) with (TypeTable.Kind) {
            case basic:
                return kindOf(_type.basic);
            case pointer, associativeArray:
                return ValueKind.pointer;
            case dynamicArray:
                return ValueKind.slice;
            case staticArray:
                return ValueKind.staticArray;
            case struct_, union_:
                return ValueKind.aggregate;
            case enum_:
                return NativeType(_elaboration, _elaboration.nextOf(_type)).kind;
            case functionLiteral, placeholder:
                internalFailure("no function has a value of this type");
        }
    }

    private static ValueKind kindOf(in BasicType type)
        @safe @nogc nothrow pure
    {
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

        return factsOf(*_elaboration, _type);
    }

    public NativeType element() {
        return NativeType(_elaboration, _elaboration.nextOf(_type));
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
        return elaboration.aggregateOf(_type).indices.map!((index) {
            const field = elaboration.field(index);
            return Field(
                NativeType(elaboration, field.type),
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
    final switch (template_.attributes.linkage) with (Linkage) {
        case c, system:
            return template_.variadic == Template.Variadic.untyped;
        case default_, d, cpp, windows, objc:
            return false;
    }
}


// The value that the call gives a function of C for `argument`, which has no
// parameter.
package Value promoted(Reading)(
    ref Reading reading,
    in CallArgument argument,
) {
    import snakebite.frontends.rules.expressions: castTo, implicitlyConverted;
    import snakebite.frontends.rules.lifetimes: hasLifetime;

    const value = reading.withoutEnum(
        reading.settled(argument.kept.get(argument.value)),
    );
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    final switch (elaboration.kindOf(value.type)) with (TypeTable.Kind) {
        case basic:
            break;
        case pointer:
            return value;
        case struct_, union_:
            return hasLifetime(reading, value.type)
                ? reading.invalid
                : value;
        // D refuses them, also a string literal.
        case dynamicArray, staticArray:
            return reading.invalid;
        case associativeArray, enum_, functionLiteral, placeholder:
            reading.notImplemented(
                argument.node,
                "this argument of a variadic function",
            );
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
        case noreturn_:
            reading.notImplemented(
                argument.node,
                "this argument of a variadic function",
            );
    }
}


// Writes the call of the compiled function `index`, which returns `type`, with
// the `numArguments` arguments that `Elaboration.callArguments` has from
// `firstCalled` on. Gives what the function returns: the place of a value when
// it returns one.
package Value writeNativeCall(Reading)(
    ref Reading reading,
    in FunctionIndex index,
    in Type type,
    in uint firstCalled,
    in uint numArguments,
) {
    import snakebite.backends.bytecode.vm: Arg, discardResult;
    import snakebite.native.value: TypeFacts;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const function_ = elaboration.functionAt(index);
    const plan = planOf(*elaboration, index, firstCalled, numArguments);
    // `auto`: the loop sets them.
    auto arguments = elaboration.arguments(numArguments);
    foreach (i; 0 .. numArguments) {
        const value = elaboration.callArguments[firstCalled + i].value;
        const isRef = i < function_.numParameters
            && elaboration.parameters[function_.firstParameter + i].isRef;
        arguments[i] = isRef
            ? Arg(reading.addressOf(value.place), 0, size_t.sizeof)
            : argumentOf(reading, value);
    }
    if (function_.returnsPlace) {
        const address = reading.reserveTemporary(TypeFacts.pointer);
        reading.callNative(plan, arguments, size_t.sizeof, address);
        return Value.ofPlace(CodeWriter.placeBehind(address), type);
    }
    if (type.isAny(BasicType.void_)) {
        // A constructor gives the address of the value that it made.
        const result = isConstructor(*elaboration, function_)
            ? reading.reserveTemporary(TypeFacts.pointer)
            : discardResult;
        reading.callNative(plan, arguments, /*returnWidth*/ 0, result);
        return Value.init;
    }
    const size = reading.factsOf(type).size;
    const kind = elaboration.kindOf(type);
    if (!kind.isAggregate && kind != TypeTable.Kind.staticArray) {
        reading.callNative(plan, arguments, size);
        return reading.lastResult(type);
    }
    // The function can write the result while it reads what an argument refers
    // to, so no variable is the place of it.
    const place = reading.temporary(type);
    reading.callNative(plan, arguments, size, place);
    return Value.ofNew(place, type);
}


// Where the code has `value` in the frame, for a call that reads it.
private auto argumentOf(Reading)(ref Reading reading, in Value value) {
    import snakebite.backends.bytecode.vm: Arg;

    const width = reading.factsOf(value.type).size;
    const isReady = !value.isConstant && !value.isResult
        && CodeWriter.isInFrame(value.place);
    if (isReady)
        return Arg(value.place, 0, width);
    const place = reading.temporary(value.type);
    reading.store(value, place);
    return Arg(place, 0, width);
}


// How to call the function. The plan is the one of the function, but for a
// call that gives a variadic function more arguments.
private const(CallPlan)* planOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
    in uint firstCalled,
    in uint numArguments,
) {
    const function_ = elaboration.functionAt(index);
    if (function_.plan !is null)
        return function_.plan;
    // `auto`: `Elaboration` keeps it.
    auto plan = newPlan(elaboration, function_, firstCalled, numArguments);
    if (!isUntypedVariadicOfC(elaboration.templateOf(function_.instance)))
        elaboration.functionAt(index).plan = plan;
    return plan;
}


private const(CallPlan)* newPlan(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction function_,
    in uint firstCalled,
    in uint numArguments,
) {
    import snakebite.ffi.abi: parameterOf, setResult;
    import snakebite.ffi.callplan: NativeSignature;
    import snakebite.frontends.rules.mangling: symbolOf;

    alias Native = NativeType!Lookup;

    const template_ = &elaboration.templateOf(function_.instance);
    const linkage = template_.attributes.linkage;
    const isVariadic = isUntypedVariadicOfC(*template_);
    NativeSignature signature = {
        linkage: linkage == Linkage.default_ ? Linkage.d : linkage,
        hasContext: function_.hasThis,
        variadic: isVariadic,
        variadicCall: isVariadic,
    };
    setResult(
        signature,
        Native(&elaboration, function_.returnType),
        function_.returnsPlace || isConstructor(elaboration, function_),
    );
    signature.parameters.reserve(numArguments);
    foreach (i; uint(function_.hasThis) .. numArguments) {
        const isDeclared = i < function_.numParameters;
        const parameter = isDeclared
            ? elaboration.parameters[function_.firstParameter + i]
            : DeclaredFunction.Parameter(
                elaboration.callArguments[firstCalled + i].value.type,
            );
        signature.parameters ~= parameterOf(
            Native(&elaboration, parameter.type),
            parameter.isRef,
            /*isLazy*/ false,
        );
    }
    const scope_ = elaboration.scopeOf(function_.instance);
    const name = scope_.identifierOf(template_.name);
    return elaboration.planOf(
        signature,
        symbolOf(elaboration, function_),
        elaboration.spellingOf(name),
    );
}


private bool isConstructor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction function_,
) {
    import snakebite.frontends.syntax.identifiers: Identifiers;

    const scope_ = elaboration.scopeOf(function_.instance);
    const name = elaboration.templateOf(function_.instance).name;
    return function_.hasThis
        && scope_.identifierOf(name) == Identifiers.WellKnown.__ctor_;
}
