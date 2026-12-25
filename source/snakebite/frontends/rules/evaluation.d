module snakebite.frontends.rules.evaluation;


// Runs functions while the program compiles. D gives an expression a value
// where the program needs one to compile, also when the expression calls a
// function. The rules write the code of such an expression as for a function
// with no parameters, and the VM runs it at once.
private:


import snakebite.backends.bytecode.guarded: GuardedFunction;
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
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.rules.checking:
        isConvertedAsWritten, ofValue;
    import snakebite.frontends.rules.expressions:
        converted, expression, implicitlyConverted;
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
    const touches = elaboration.touches.truncatedAtEnd;
    // `auto`: the reading moves the writer.
    auto reading = Reading!(Lookup, CodeWriter)(
        &elaboration,
        scope_,
        elaboration.newWriter,
    );
    scope(exit) elaboration.putBack(reading.writer);
    reading.beginFrame(SlotLayout.init);
    // The code has no variables: those of a function are not there yet.
    reading.firstOwn = elaboration.locals.next;

    const isWritten = !wanted.isNull
        && isConvertedAsWritten(scope_.node(node), wanted.get);
    // `auto`: it can get the type `wanted`.
    auto value = isWritten
        ? converted(reading, node, wanted.get)
        : expression(reading, node);
    if (reading.isInvalid || !value.isUsable)
        return Meaning.invalid;
    if (value.isConstant)
        return ofValue(elaboration, value);
    if (!wanted.isNull && isConvertible(value, wanted.get))
        value = implicitlyConverted(reading, value, wanted.get, node);

    const facts = reading.factsOf(value.type);
    reading.returnValue(value);
    // Most results fit here. The GC looks for the addresses in both forms.
    void*[4] small;
    // `auto`: the run writes to it.
    auto result = facts.size <= small.sizeof
        ? (cast(void[]) small[])[0 .. facts.size]
        : new void[facts.size];
    if (!elaboration.run(scope_, reading.writer, facts, result))
        return Meaning.invalid;
    return elaboration.ofValue(valueOfBytes(
        elaboration,
        scope_,
        node,
        value.type,
        cast(const(ubyte)[]) result,
    ));
}


// Whether D converts `value`, which only a run gives, to the integer type
// `type`.
private bool isConvertible(in Value value, in Type type)
    @safe @nogc nothrow pure
{
    import snakebite.frontends.rules.conversions: implicitConversion;
    import snakebite.frontends.rules.value: Targets;
    import snakebite.frontends.syntax.representation:
        BasicType, isOfFunctions;

    return value.isInteger && type.isBasic && type.basic.isOfFunctions
        && type.basic != BasicType.void_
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


// Stops at the operation at `node` in the function `index`, or in the expression
// of `running` when there is no function: the run came to it, and the rules do
// not know if D permits it while the program compiles.
package(snakebite.frontends) void stopRun(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope running,
    in FunctionIndex index,
    in NodeIndex node,
) {
    const scope_ = index.isNone
        ? running
        : elaboration.scopeOf(elaboration.functionAt(index).instance);
    scope_.notImplemented(
        node,
        "this operation in a function that runs at compile time",
    );
}
