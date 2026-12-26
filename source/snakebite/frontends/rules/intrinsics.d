// The functions that the compiler of the druntime source makes with an
// operation of its own: `pragma(LDC_intrinsic, "llvm.umul.with.overflow.i#")`.
module snakebite.frontends.rules.intrinsics;


private:


import snakebite.builtin.call: BuiltinCall;
import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.functions: DeclaredFunction;


// The wrapper that does the work of `function_`, or null for a function that
// has a symbol.
package BuiltinCall builtinOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction function_,
) {
    const template_ = &elaboration.templateOf(function_.instance);
    const attributes = template_.attributes;
    if (!attributes.isIntrinsic)
        return null;
    const own = elaboration.scopeOf(function_.instance);
    const name = elaboration.spellingOf(
        own.identifierOf(attributes.symbolName),
    );
    const isGeneric = name[$ - 1] == sizeMark;
    // `auto`: a pointer to a function that writes.
    auto result = entryOf(
        isGeneric ? nameWithSize(elaboration, function_, name) : name,
    );
    if (result is null)
        own.notImplemented(
            template_.calledWith,
            "this function of the compiler",
        );
    return result;
}


// It stands for the number of bits of the argument of the template.
private enum sizeMark = '#';


// `name` with the number of bits of the type that is the argument of the
// template of `function_`, or null when that is not an integer.
private const(char)[] nameWithSize(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction function_,
    in char[] name,
) {
    import snakebite.frontends.rules.typeconversions: isArithmetic;
    import snakebite.frontends.rules.types: factsOf;
    import snakebite.frontends.syntax.numbers: MemberSlot;
    import snakebite.frontends.syntax.representation: BasicType, isFloating;
    import std.conv: text;

    enum bitsPerByte = 8;
    const argument = elaboration.meaningIn(
        elaboration.scopeOf(function_.instance),
        MemberSlot(/*value*/ 0),
    );
    const isInteger = argument.isType && argument.type.isBasic
        && argument.type.basic.isArithmetic
        && !argument.type.basic.isFloating
        && argument.type.basic != BasicType.bool_
        && name.length >= 2 && name[$ - 2] == 'i';
    return isInteger
        ? text(
            name[0 .. $ - 1],
            bitsPerByte * argument.type.basic.factsOf.size,
        )
        : null;
}


private BuiltinCall entryOf(in char[] name) nothrow @nogc {
    version (LDC) {
        import snakebite.builtin.ldc: intrinsicEntryOf;

        return intrinsicEntryOf(name);
    } else
        // Only the druntime of LDC has these functions.
        return null;
}
