module snakebite.frontends.rules.checking;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.representation: BasicType;


// The meaning of the expression with an operator at `node`. The rules that
// read an expression of a function read it too, but they write no code.
package Meaning checkedMeaning(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    import snakebite.frontends.rules.expressions: expression;

    // `reading` and its host do not leave this function.
    auto checking = (() @trusted =>
        Checking!Host(&elaboration, scope_.syntax, scope_.module_,
            scope_.instance))();
    auto reading = (() @trusted =>
        Reading!(Checking!Host)(&checking, scope_.syntax))();
    return meaningOfValue(
        elaboration, scope_, expression(reading, node), node);
}


// `meaning`, which is what the expression at `node` means, as a value of
// `type`, when D converts it with no cast.
package Meaning convertedMeaning(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in Meaning meaning,
    in Type type, in uint node,
) {
    import snakebite.frontends.rules.expressions: implicitlyConverted;

    if (!meaning.isValue)
        return Meaning.invalid;
    if (elaboration.meanings.valueOf(meaning).type == type)
        return meaning;
    if (!type.isInteger)
        scope_.syntax.notImplemented(node,
            "a conversion of a value to this type at compile time");
    if (type.basic == BasicType.void_)
        return Meaning.invalid;

    auto checking = (() @trusted =>
        Checking!Host(&elaboration, scope_.syntax, scope_.module_,
            scope_.instance))();
    auto reading = (() @trusted =>
        Reading!(Checking!Host)(&checking, scope_.syntax))();
    const value = implicitlyConverted(reading,
        valueOf(elaboration, scope_, meaning, node), type.basic, node);
    const result = meaningOfValue(elaboration, scope_, value, node);
    if (!result.isValue || type.qualifiers == 0)
        return result;
    return elaboration.meanings.ofValue(
        TypedValue(type, elaboration.meanings.valueOf(result).bits));
}


// Whether the rules for expressions have the type.
private bool isInteger(in Type type) @safe @nogc nothrow pure {
    return type.isBasic && type.basic <= BasicType.ulong_;
}


private Meaning meaningOfValue(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in Value value,
    in uint node,
) {
    if (value.kind == Value.Kind.invalid)
        return Meaning.invalid;
    if (!value.isConstant)
        scope_.syntax.notImplemented(node,
            "this expression at compile time");
    return elaboration.meanings.ofValue(
        TypedValue(Type(value.type), value.constant));
}


// What the rules for expressions know of `meaning`, which is what `node`
// means.
package(snakebite.frontends) Value valueOf(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in Meaning meaning,
    in uint node,
) {
    import snakebite.frontends.rules.compiletime: ofOne;

    const one = meaning.ofOne(elaboration);
    if (!one.isValue)
        return Value.init;
    const value = elaboration.meanings.valueOf(one);
    if (!value.type.isInteger)
        scope_.syntax.notImplemented(node,
            "a value that is not an integer in an expression");
    return Value.ofConstant(value.bits, value.type.basic);
}


// The host of a reading that writes no code.
private struct Checking(Host) {
    import snakebite.frontends.rules.functions: FunctionType;
    import snakebite.frontends.syntax.representation: Representation;
    import snakebite.native.address: Address;
    import snakebite.native.value: TypeFacts;

    package alias Code = NoCode;

    private Elaboration!Host* _elaboration;
    private const(Representation)* _syntax;
    private uint _module;
    private uint _instance;

    package Value valueAt(in uint node) {
        import snakebite.frontends.rules.compiletime: meaningOf;

        const scope_ = Scope(_syntax, _module, _instance);
        return valueOf(*_elaboration, scope_,
            meaningOf(*_elaboration, scope_, node), node);
    }

    // A name of a function has no meaning, so the lookup of `valueAt` stops
    // at it.
    package const(FunctionType)* functionOf(in uint name, in uint node) {
        return null;
    }

    package Address constant(in ulong value, in TypeFacts facts) {
        return Address.init;
    }
}


// Takes what `CodeWriter` takes and writes nothing.
private struct NoCode {
    import snakebite.backends.bytecode.vm: CallSite;

    package static struct PendingJumps {}

    package CallSite.Window windowOf(
        in uint alignment, in size_t argumentsSize, in size_t resultSize,
        in uint resultAlignment,
    ) {
        return CallSite.Window.init;
    }

    // The place, the instruction or the mark that `CodeWriter` gives. Nothing
    // reads what is there.
    package size_t opDispatch(string name, Args...)(auto ref Args args) {
        static assert(
            __traits(hasMember, CodeWriter, name)
                || __traits(hasMember, typeof(CodeWriter.code), name),
            "`CodeWriter` has no `" ~ name ~ "`");
        return 0;
    }

    import snakebite.backends.bytecode.writer: CodeWriter;
}
