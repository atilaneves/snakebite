module snakebite.language.operators.floating;


// How an operator with a floating point operand and a cast from or to a
// floating point type run, decided from `TypeFacts` alone, as
// `snakebite.language.operators.integral` does it for integers. The facts are
// those of an integer or a floating point type.
private:


import snakebite.native.value: CastKind, TypeFacts;


// How a number of the type `source` becomes one of the type `destination`,
// which is not `bool`.
package(snakebite) CastKind numberCast(
    in TypeFacts source,
    in TypeFacts destination,
) @safe @nogc nothrow pure {
    import snakebite.language.operators.integral: integralCast;

    if (source.isIntegral)
        return destination.isIntegral
            ? integralCast(source, destination)
            : CastKind.integralToFloat;
    if (destination.isIntegral)
        return CastKind.floatToIntegral;
    return source.size == destination.size
        ? CastKind.copy
        : CastKind.floatWidth;
}


// Whether a compound assignment whose operation has a floating point type
// reads its target before its right operand. dmd does so when it promotes the
// target: when that is an integer (`crossesKind`) or has another size. ldc
// reads the target after the right operand in every case: for `float x = 2;
// x += cast(double) f(&x)`, where `f` stores 10 in `x` and returns 1, dmd gives
// 3 and ldc gives 11, and `int += double` differs the same way. snakebite
// follows dmd, the host compiler of `bin/ut`.
package(snakebite) bool readsPromotedFirst(
    in bool crossesKind,
    in size_t targetSize,
    in size_t operationSize,
) @safe @nogc nothrow pure {
    return crossesKind || targetSize != operationSize;
}


// The size of the floating point type that native code runs a compound
// assignment in, whose target is an integer and whose operation has a type of
// `operationSize` bytes. That type does not decide it: native code widens a
// `float` to `double` for each integer target, and runs every operation on a
// `ulong` target on the x87 stack in `real`. A `double` or a `real` keeps its
// type. `isUlong` says whether the target is an `ulong`.
package(snakebite) size_t operationSizeFor(
    in bool isUlong,
    in size_t operationSize,
) @safe @nogc nothrow pure {
    if (isUlong)
        return real.sizeof;
    return operationSize == float.sizeof ? double.sizeof : operationSize;
}
