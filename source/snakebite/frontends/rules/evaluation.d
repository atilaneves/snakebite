module snakebite.frontends.rules.evaluation;


// Runs functions while the program compiles. D gives an expression a value
// where the program needs one to compile, also when the expression calls a
// function. The rules write the code of such an expression as for a function
// with no parameters, and the VM runs it at once.
private:


import snakebite.backends.bytecode.guarded: GuardedFunction, Run;
import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: FunctionIndex, Meaning;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import std.sumtype: match, SumType;
import std.typecons: Nullable;


// An array element is either a known value or an expression to run later.
package alias PreparedElement = SumType!(Meaning, PreparedEvaluation*);


// An expression whose value D needs at a later use.
package struct PreparedEvaluation {
    private Type _type;
    private SumType!(CodeWriter, PreparedElement[]) _body;

    package Meaning array(in Type type, PreparedElement[] elements) {
        _type = type;
        _body = elements;
        return Meaning.ofRuntime(type, /*hasAddress*/ false);
    }
}


// The value of `node` at compile time. If `wanted` gives the type, the run
// converts to it when the expression's type permits that. If `prepared` is
// set, keep the code for the later value use instead of running it here.
pragma(inline, false)
package Meaning evaluated(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
    in imported!"std.typecons".Nullable!(imported!"snakebite.frontends.rules.typetable".Type)
        wanted = Nullable!Type.init,
    PreparedEvaluation* prepared = null,
) {
    import snakebite.frontends.rules.checking: ofValue;
    import snakebite.frontends.rules.expressions:
        expression, implicitlyConverted;
    import snakebite.frontends.rules.reading: Reading;
    import snakebite.frontends.syntax.representation: FunctionAttributes;
    import snakebite.frontends.syntax.restored: setUntilEnd;
    import snakebite.language.layout.slots: SlotLayout;
    import std.algorithm.mutation: move;

    elaboration.checkStack(scope_, node);
    // The attributes of the function around the expression do not count.
    const outerPromises =
        elaboration.promises.setUntilEnd(FunctionAttributes.init);
    const outerIsInTypeof = elaboration.isInTypeof.setUntilEnd(false);
    // `auto`: the rules change it.
    auto reading = Reading!(Lookup, CodeWriter)(&elaboration, scope_);
    // `auto`: a prepared expression keeps the writer until it runs.
    auto lent = LentWriter!Lookup(&elaboration, &reading.writer);
    reading.beginFrame(SlotLayout.init);
    // The code has no variables: those of a function are not there yet.
    reading.firstOwn = elaboration.locals.next;

    // The expression is all that there is: it is as a statement.
    reading.startStatement(node);
    // `auto`: it can get the type `wanted`.
    auto value = expression(reading, node);
    if (reading.isInvalid || !value.isUsable)
        return Meaning.invalid;
    if (value.isConstant)
        return ofValue(elaboration, value);
    if (!wanted.isNull && isConvertible(value, wanted.get))
        value = implicitlyConverted(reading, value, wanted.get, node);

    reading.returnValue(value);
    if (prepared !is null) {
        prepared._type = value.type;
        prepared._body = reading.writer.move;
        lent._writer = null;
        return Meaning.ofRuntime(value.type, /*hasAddress*/ false);
    }
    return runEvaluation(elaboration, scope_, node, reading.writer, value.type);
}


package Meaning executePrepared(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
    ref PreparedEvaluation prepared,
) {
    import snakebite.frontends.rules.arrayconstants: arrayFromElements;
    import snakebite.frontends.rules.mixins: unmixed;

    const part = unmixed(elaboration, scope_, node);
    if (part.isNone)
        return Meaning.invalid;
    return prepared._body.match!(
        (ref CodeWriter writer) =>
            runPreparedCode(elaboration, scope_, part, writer, prepared._type),
        (PreparedElement[] elements) =>
            arrayFromElements(elaboration, scope_, part, prepared._type, elements),
    );
}


private Meaning runPreparedCode(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
    ref imported!"snakebite.backends.bytecode.writer".CodeWriter writer,
    in imported!"snakebite.frontends.rules.typetable".Type type,
) {
    import snakebite.frontends.syntax.representation: FunctionAttributes;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    const lent = LentWriter!Lookup(&elaboration, &writer);
    const outerPromises = elaboration.promises.setUntilEnd(FunctionAttributes.init);
    const outerIsInTypeof = elaboration.isInTypeof.setUntilEnd(false);
    return runEvaluation(elaboration, scope_, node, writer, type);
}


private Meaning runEvaluation(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
    ref imported!"snakebite.backends.bytecode.writer".CodeWriter writer,
    in imported!"snakebite.frontends.rules.typetable".Type type,
) {
    import snakebite.frontends.rules.images: valueOfBytes;
    import snakebite.frontends.rules.layouts: factsOf;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    const facts = factsOf(elaboration, scope_, type);
    // Most results fit here. The GC looks for the addresses in both forms.
    enum numSmallWords = 4;
    void*[numSmallWords] small;
    // `auto`: the run writes to it.
    auto result = facts.size <= small.sizeof
        ? (cast(void[]) small[])[0 .. facts.size]
        : new void[facts.size];
    const running = elaboration.running.setUntilEnd(
        Elaboration!Lookup.Running(scope_, node, type),
    );
    // `auto`: the run changes it. The result can have addresses in it.
    auto run = elaboration.newRun;
    if (!elaboration.execute(run, writer, type, result))
        return Meaning.invalid;
    return elaboration.ofValue(valueOfBytes(
        elaboration,
        run,
        scope_,
        node,
        type,
        cast(const(ubyte)[]) result,
    ));
}


// A writer of the compile, which gets it back when this goes.
private struct LentWriter(Lookup) {
    @disable this(this);

    private Elaboration!Lookup* _elaboration;
    private CodeWriter* _writer;

    ~this() {
        if (_writer !is null)
            _elaboration.putBack(*_writer);
    }
}


// Whether D converts `value`, which only a run gives, to the integer type
// `type` for any result of the run.
private bool isConvertible(in Value value, in Type type)
    @safe @nogc nothrow pure
{
    import snakebite.frontends.rules.conversions: implicitConversion;
    import snakebite.frontends.rules.value: Targets;

    return value.isInteger && type.isInteger
        && implicitConversion(value, type.basic) == Targets.Answer.permitted;
}


// `meaning`, which is what the expression at `node` means, or its value when
// only a run gives it: see `evaluated`.
package Meaning withValue(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning meaning,
    in NodeIndex node,
    in Nullable!Type wanted = Nullable!Type.init,
    imported!"snakebite.frontends.rules.evaluation".PreparedEvaluation* prepared = null,
) {
    return meaning.isRuntime
        ? evaluated(elaboration, scope_, node, wanted, prepared)
        : meaning;
}


// The copy of the function `index` for a run while the program compiles, or
// null when D refuses to call the function then.
package(snakebite.frontends) GuardedFunction* guardedFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    import snakebite.frontends.rules.elaboration: orderOfAnalysis;
    import snakebite.frontends.rules.functions: DeclaredFunction, readNow;

    if (!readNow(elaboration, index))
        return null;
    const function_ = elaboration.functionAt(index);
    if (function_.state == DeclaredFunction.State.inProgress) {
        const scope_ = elaboration.scopeOf(function_.instance);
        scope_.notImplemented(
            elaboration.templateOf(function_.instance).calledWith,
            orderOfAnalysis,
        );
    }
    return elaboration.guardedCopyOf(index);
}


// The operations that a program can have in a function that runs while the
// program compiles, and that this frontend does not have there.
package(snakebite.frontends) enum StoppedOperation : ubyte {
    unionField,
    pointerCast,
    pointerOrder,
    pointerArithmetic,
    uninitializedVariable,
    sharedArray,
    untypedAddress,
    nestedElement,
    emptyTarget,
    copiedElements,
    assignedStruct,
    targetWithEffect,
    context,
    compiledFunction,
    newObject,
    objectMember,
    pointerCall,
    moduleVariable,
    floating,
    guardedResult,
    druntimeFunction,
    typeInformation,
    throw_,
}


// Stops a run that comes to the operation `operation` at `node`, whose code is
// next. The function can still run when the program does.
package void stopNext(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in StoppedOperation operation,
) {
    import snakebite.backends.bytecode.guarded: Guard;

    reading.guardNext(Guard.Kind.stop, node.value, operation);
}


// dmd refuses a run that comes to the next instruction.
package void refuseNext(Reading)(ref Reading reading) {
    import snakebite.backends.bytecode.guarded: Guard;

    reading.guardNext(Guard.Kind.refused);
}


// Stops: a run came to the operation `operation` at `node` in the source of
// `scope_`.
package(snakebite.frontends) void stopAt(
    in Scope scope_,
    in NodeIndex node,
    in StoppedOperation operation,
) {
    static string nameOf(in StoppedOperation operation) {
        final switch (operation) with (StoppedOperation) {
            case targetWithEffect:
                return "an assignment at compile time to the elements of what"
                    ~ " an assignment or a call gives";
            case context:
                return "a struct of a function with a `this` at compile time";
            case compiledFunction:
                return "a call of a compiled function at compile time";
            case newObject:
                return "a `new` at compile time";
            case objectMember:
                return "a use of an object at compile time";
            case pointerCall:
                return "a call through a pointer at compile time";
            case moduleVariable:
                return "a variable of a module at compile time";
            case floating:
                return "a floating point number at compile time that its type"
                    ~ " can round";
            case guardedResult:
                return "this result of a `return` through a scope guard at"
                    ~ " compile time";
            case druntimeFunction:
                return "a `new`, an array literal, an append or a new length"
                    ~ " of an array at compile time";
            case typeInformation:
                return "a `typeid` at compile time";
            case throw_:
                return "a `throw` at compile time";
            case unionField:
                return "a field of a `union` at compile time";
            case pointerCast:
                return "a cast of a pointer at compile time";
            case pointerOrder:
                return "the order of two pointers at compile time";
            case pointerArithmetic:
                return "arithmetic on a pointer at compile time";
            case uninitializedVariable:
                return "a variable with `= void` at compile time";
            case sharedArray:
                return "a copy of a static array at compile time";
            case untypedAddress:
                return "a comparison of `void*` at compile time";
            case nestedElement:
                return "the address of an element of an array in an array at"
                    ~ " compile time";
            case assignedStruct:
                return "the value of an assignment of a struct at compile"
                    ~ " time";
            case copiedElements:
                return "the value of an assignment at compile time to the"
                    ~ " elements of a slice that is a variable";
            case emptyTarget:
                return "the value of an assignment at compile time to the"
                    ~ " elements of an empty slice";
        }
    }

    scope_.notImplemented(node, nameOf(operation));
}


// Stops: the code of the function `index` in a run, or that of the expression
// that runs for none, used memory in the way that `construct` names.
package(snakebite.frontends) void stopIn(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
    in string construct,
) {
    if (index.isNone) {
        const running = elaboration.running;
        running.scope_.notImplemented(running.node, construct);
        return;
    }
    const instance = elaboration.functionAt(index).instance;
    elaboration.scopeOf(instance).notImplemented(
        elaboration.templateOf(instance).calledWith,
        construct,
    );
}


// Whether `is` of the values at `left` and `right`, which have the type with
// the number `typeNumber`, is true while dmd compiles (`ctfeIdentity`). dmd
// compares the contents of two slices, and a slice that is null is not one that
// is empty.
package(snakebite.frontends) bool areIdentical(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in uint typeNumber,
    const(ubyte)* left,
    const(ubyte)* right,
) {
    import snakebite.frontends.rules.typetable: TypeTable;
    import snakebite.native.value: arrayPointerOffset;

    static bool isNull(const(ubyte)* slice) {
        return *cast(const(void)**) (slice + arrayPointerOffset) is null;
    }

    const type = Type.ofNumber(typeNumber);
    if (elaboration.kindOf(type) == TypeTable.Kind.dynamicArray) {
        const isLeftNull = isNull(left);
        if (isLeftNull || isNull(right))
            return isLeftNull && isNull(right);
    }
    return haveEqualParts(elaboration, scope_, type, left, right);
}


// As above, for a part of a value: a null slice there is an empty one
// (`ctfeRawCmp`).
private bool haveEqualParts(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
    const(ubyte)* left,
    const(ubyte)* right,
) {
    import snakebite.frontends.rules.layouts: factsOf;
    import snakebite.frontends.rules.typetable: TypeTable;
    import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;
    import std.algorithm.searching: all;
    import std.range: iota;

    bool haveEqualElements(
        in ulong length,
        const(ubyte)* leftStart,
        const(ubyte)* rightStart,
    ) {
        const element = elaboration.nextOf(type);
        const size = factsOf(elaboration, scope_, element).size;
        return iota(cast(size_t) length).all!(i => haveEqualParts(
            elaboration,
            scope_,
            element,
            leftStart + i * size,
            rightStart + i * size,
        ));
    }

    static size_t wordAt(const(ubyte)* place) {
        return *cast(const(size_t)*) place;
    }

    static const(ubyte)* startOf(const(ubyte)* slice) {
        return *cast(const(ubyte)**) (slice + arrayPointerOffset);
    }

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic, pointer, delegate_, class_, interface_: {
            const size = factsOf(elaboration, scope_, type).size;
            return left[0 .. size] == right[0 .. size];
        }
        case enum_:
            return haveEqualParts(
                elaboration,
                scope_,
                elaboration.valuesOf(type),
                left,
                right,
            );
        case dynamicArray: {
            const length = wordAt(left + arrayLengthOffset);
            return length == wordAt(right + arrayLengthOffset)
                && haveEqualElements(length, startOf(left), startOf(right));
        }
        case staticArray:
            return haveEqualElements(elaboration.lengthOf(type), left, right);
        case struct_:
            return elaboration.aggregateOf(type).indices.all!((index) {
                const field = elaboration.field(index);
                return haveEqualParts(
                    elaboration,
                    scope_,
                    field.type,
                    left + field.offset,
                    right + field.offset,
                );
            });
        case union_, associativeArray, functionLiteral, function_, parameter,
                placeholder:
            scope_.notImplemented(
                NodeIndex.init,
                "`is` on values of this type at compile time",
            );
    }
}


// Calls `visit` with each pointer that the value of `type` at `value`, which
// `run` left, holds: also one in a field, or in an element of an array.
// `isElement` says that the value is in an element of a slice.
package(snakebite.frontends) void eachPointer(Lookup, Visit)(
    ref Elaboration!Lookup elaboration,
    ref const Run run,
    in Scope scope_,
    in Type type,
    const(ubyte)* value,
    in bool isElement,
    scope Visit visit,
) {
    import snakebite.frontends.rules.layouts: canHoldAddress, factsOf;
    import snakebite.frontends.rules.typetable: TypeTable;
    import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;

    void eachIn(in Type part, const(ubyte)* place, in bool isElement) {
        eachPointer(
            elaboration,
            run,
            scope_,
            part,
            place,
            isElement,
            visit,
        );
    }
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case pointer, delegate_, class_, interface_:
            visit(*cast(const(void)**) value, isElement);
            return;
        case dynamicArray: {
            const element = elaboration.nextOf(type);
            if (!canHoldAddress(elaboration, element))
                return;
            const length = *cast(const(size_t)*) (value + arrayLengthOffset);
            const start = *cast(const(size_t)*) (value + arrayPointerOffset);
            const size = factsOf(elaboration, scope_, element).size;
            const elements = run.bytesAt(start, length * size);
            foreach (i; 0 .. length)
                eachIn(element, elements.ptr + i * size, /*isElement*/ true);
            return;
        }
        case staticArray: {
            const element = elaboration.nextOf(type);
            if (!canHoldAddress(elaboration, element))
                return;
            const size = factsOf(elaboration, scope_, element).size;
            foreach (i; 0 .. cast(size_t) elaboration.lengthOf(type))
                eachIn(element, value + i * size, isElement);
            return;
        }
        case struct_, union_:
            foreach (index; elaboration.aggregateOf(type).indices) {
                const field = elaboration.field(index);
                eachIn(field.type, value + field.offset, isElement);
            }
            return;
        case enum_:
            return eachIn(elaboration.valuesOf(type), value, isElement);
        case basic, associativeArray, functionLiteral, function_, parameter,
                placeholder:
            return;
    }
}
