module snakebite.frontends.rules.checking;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NameIndex, NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, isOfFunctions;
import std.typecons: nullable, Nullable;


// The meaning of the expression with an operator at `node`.
package Meaning checkedMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const checked = checkedValue(elaboration, scope_, node);
    if (checked.isNull)
        return Meaning.invalid;
    const value = checked.get.value;
    // An arm of `?:` that is not chosen needs no value.
    return checked.get.lacksValue && !value.isConstant
        ? Meaning.invalid
        : ofChecked(elaboration, scope_, value, node);
}


// The type of the expression with an operator at `node`, or null when it is
// not valid. The expression can be one that D cannot give a value, such as
// `1 / 0`.
package Nullable!Type checkedType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const checked = checkedValue(elaboration, scope_, node);
    if (checked.isNull)
        return Nullable!Type.init;
    const value = checked.get.value;
    if (!value.isConstant && !checked.get.lacksValue)
        scope_.notImplemented(node, "the type of this expression");
    return Type(value.type).nullable;
}


// What the rules know of an expression that nothing runs.
private struct Checked {
    private Value value;
    // Whether an operator in it has operands that give no value.
    private bool lacksValue;
}


// Reads the expression with an operator at `node`, with the rules for an
// expression of a function. Nothing uses the code that they write. The result
// is null when the expression is not valid.
private Nullable!Checked checkedValue(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: expression;

    // `auto`: the reading changes both.
    auto checking = Checking!Lookup(&elaboration, scope_);
    auto reading = Reading!(Checking!Lookup)(&checking, scope_);
    reading.restart(elaboration.unusedWriter, BasicType.void_);
    const value = expression(reading, node);
    return reading.isInvalid
        ? Nullable!Checked.init
        : Checked(value, checking._lacksValue).nullable;
}


// `meaning`, which is what the expression at `node` means, as a value of
// `type`, when D converts it with no cast.
package Meaning convertedMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning meaning,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: implicitlyConverted;

    if (!meaning.isValue)
        return Meaning.invalid;
    if (elaboration.valueOf(meaning).type == type)
        return meaning;
    if (!type.isBasic || !type.basic.isOfFunctions)
        scope_.notImplemented(
            node,
            "a conversion of a value to this type at compile time",
        );
    if (type.basic == BasicType.void_)
        return Meaning.invalid;

    // `auto`: the reading changes both.
    auto checking = Checking!Lookup(&elaboration, scope_);
    auto reading = Reading!(Checking!Lookup)(&checking, scope_);
    reading.restart(elaboration.unusedWriter, BasicType.void_);
    const value = implicitlyConverted(
        reading,
        knownValue(elaboration, scope_, meaning, node),
        type.basic,
        node,
    );
    if (reading.isInvalid)
        return Meaning.invalid;
    const bits = elaboration
        .valueOf(ofChecked(elaboration, scope_, value, node))
        .bits;
    return elaboration.ofValue(TypedValue(type, bits));
}


// The meaning of the valid expression at `node`, of which the rules know
// `value`.
private Meaning ofChecked(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Value value,
    in NodeIndex node,
) {
    if (!value.isConstant)
        scope_.notImplemented(node, "this expression at compile time");
    return elaboration.ofValue(
        TypedValue(Type(value.type), value.constant),
    );
}


// The value of the expression at `node`, which is in a function and which only
// its meaning at compile time gives. It has the kind `none` when it is not
// valid.
package(snakebite.frontends) Value valueInFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    const meaning = meaningOf(elaboration, scope_, node);
    // It can be the start of a declaration, as in `S* p;`.
    if (meaning.isType)
        scope_.notImplemented(node, "a type in an expression");
    return knownValue(elaboration, scope_, meaning, node);
}


// What the rules for expressions know of `meaning`, which is what `node`
// means. It has the kind `none` when it is not a value.
private Value knownValue(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning meaning,
    in NodeIndex node,
) {
    if (meaning.isSequence)
        scope_.notImplemented(node, "a sequence in an expression");
    if (!meaning.isValue)
        return Value.init;
    const value = elaboration.valueOf(meaning);
    if (!value.type.isBasic || !value.type.basic.isOfFunctions)
        scope_.notImplemented(
            node,
            "a value that is not an integer in an expression",
        );
    return Value.ofConstant(value.bits, value.type.basic);
}


// The `Lookup` of a reading that only checks an expression.
private struct Checking(Lookup) {
    import snakebite.backends.bytecode.vm: Arg;
    import snakebite.frontends.rules.functions: FunctionType;
    import snakebite.native.address: Address;
    import snakebite.native.value: TypeFacts;

    private Elaboration!Lookup* _elaboration;
    private Scope _scope;
    private bool _lacksValue;

    package Value valueAt(in NodeIndex node) {
        import snakebite.frontends.rules.compiletime: meaningOf;

        const meaning = meaningOf(*_elaboration, _scope, node);
        return knownValue(*_elaboration, _scope, meaning, node);
    }

    // A name of a function has no meaning, so the lookup of `valueAt` stops
    // at it.
    package const(FunctionType)* functionOf(
        in NameIndex name,
        in NodeIndex node,
    ) {
        return null;
    }

    // `typeof` permits it.
    package bool permitsNoValue() {
        return _lacksValue = true;
    }

    // Nothing runs the code, so it needs no constant and no argument.

    package Address constant(in ulong value, in TypeFacts facts) {
        return Address.init;
    }

    package Arg[] arguments(in size_t numArguments) {
        return new Arg[numArguments];
    }
}
