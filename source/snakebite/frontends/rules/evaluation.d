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
import std.typecons: Nullable;


// The value at compile time of the expression at `node`. D needs it as one of
// the type `wanted`, if that is not null: the run converts it when the type of
// the expression says that D can, so the value has no part in that answer.
// Most expressions need no run, so the code that asks for one stays small.
pragma(inline, false)
package Meaning evaluated(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Nullable!Type wanted = Nullable!Type.init,
) {
    import snakebite.frontends.rules.checking: ofValue;
    import snakebite.frontends.rules.expressions:
        expression, implicitlyConverted;
    import snakebite.frontends.rules.images: valueOfBytes;
    import snakebite.frontends.rules.reading: Reading;
    import snakebite.frontends.syntax.representation: FunctionAttributes;
    import snakebite.frontends.syntax.restored: setUntilEnd;
    import snakebite.language.layout.slots: SlotLayout;

    elaboration.checkStack(scope_, node);
    // The attributes of the function around the expression do not count.
    const outerPromises =
        elaboration.promises.setUntilEnd(FunctionAttributes.init);
    const outerIsInTypeof = elaboration.isInTypeof.setUntilEnd(false);
    // `auto`: the reading moves the writer.
    auto reading = Reading!(Lookup, CodeWriter)(
        &elaboration,
        scope_,
        elaboration.newWriter,
    );
    const lent = LentWriter!Lookup(&elaboration, &reading.writer);
    reading.beginFrame(SlotLayout.init);
    // The code has no variables: those of a function are not there yet.
    reading.firstOwn = elaboration.locals.next;

    // `auto`: it can get the type `wanted`.
    auto value = expression(reading, node);
    if (reading.isInvalid || !value.isUsable)
        return Meaning.invalid;
    if (value.isConstant)
        return ofValue(elaboration, value);
    if (!wanted.isNull && isConvertible(value, wanted.get))
        value = implicitlyConverted(reading, value, wanted.get, node);

    const facts = reading.factsOf(value.type);
    reading.returnValue(value);
    // Most results fit here. The GC looks for the addresses in both forms.
    enum numSmallWords = 4;
    void*[numSmallWords] small;
    // `auto`: the run writes to it.
    auto result = facts.size <= small.sizeof
        ? (cast(void[]) small[])[0 .. facts.size]
        : new void[facts.size];
    const running = elaboration.running.setUntilEnd(
        Elaboration!Lookup.Running(scope_, node, value.type),
    );
    // `auto`: the run changes it. The result can have addresses in it.
    auto run = elaboration.newRun;
    if (!elaboration.execute(run, reading.writer, value.type, result))
        return Meaning.invalid;
    return elaboration.ofValue(valueOfBytes(
        elaboration,
        run,
        scope_,
        node,
        value.type,
        cast(const(ubyte)[]) result,
    ));
}


// A writer of the compile, which gets it back when this goes.
private struct LentWriter(Lookup) {
    @disable this(this);

    private Elaboration!Lookup* _elaboration;
    private CodeWriter* _writer;

    ~this() {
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

    return value.isInteger && type.isNumber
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
) {
    return meaning.isRuntime
        ? evaluated(elaboration, scope_, node, wanted)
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
    seenOrder,
    sharedArray,
    replacedArray,
    variableOfLoop,
    untypedAddress,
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


// Stops: a run came to the operation `operation` at `node` in the source of
// `scope_`.
package(snakebite.frontends) void stopAt(
    in Scope scope_,
    in NodeIndex node,
    in StoppedOperation operation,
) {
    static string nameOf(in StoppedOperation operation) {
        final switch (operation) with (StoppedOperation) {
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
            case replacedArray:
                return "an assignment at compile time to a static array that"
                    ~ " has an address";
            case variableOfLoop:
                return "the address of a struct or a static array of the body"
                    ~ " of a loop at compile time";
            case untypedAddress:
                return "a comparison of `void*` at compile time";
            case seenOrder:
                return "an expression at compile time that changes what the"
                    ~ " part before it reads";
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
        case pointer:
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
        case basic, associativeArray, enum_, functionLiteral, placeholder:
            return;
    }
}
