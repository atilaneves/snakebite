module snakebite.frontends.rules.checking;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.rules.nocode: NoCode;
import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, isOfFunctions, Node, Qualifiers;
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
    return checked.get._lacksValue
        ? Meaning.invalid
        : ofChecked(
            elaboration,
            scope_,
            checked.get._value,
            Type(checked.get._value.type),
            node,
        );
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
    const value = checked.get._value;
    if (!value.isConstant)
        scope_.notImplemented(node, "the type of this expression");
    return Type(value.type).nullable;
}


// What the rules know of an expression that nothing runs.
private struct Checked {
    private Value _value;
    // Whether D cannot fold it, as `1 / 0`.
    private bool _lacksValue;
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
    auto operands = Operands!Lookup(&elaboration, scope_);
    auto reading = checkingOf(operands);
    Checked checked;
    checked._lacksValue =
        reading.readDropped(() { checked._value = expression(reading, node); });
    if (reading.isInvalid)
        return Nullable!Checked.init;
    if (operands._areQualified && keepsType(scope_.node(node)))
        scope_.notImplemented(node, "an operator on a value that is `const`");
    return checked.nullable;
}


// What the expression at `node` means as a value of `type`, when D converts it
// with no cast. dmd converts the expression as it is written: `cast(ubyte) 200`
// converts to `byte`, and 200 does not.
package Meaning convertedMeaningAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.compiletime: oneMeaningOf;
    import snakebite.frontends.rules.expressions: converted;

    const isWritten = scope_.node(node).isOperator && type.isBasic
        && type.basic.isOfFunctions && type.basic != BasicType.void_;
    if (!isWritten) {
        const meaning = oneMeaningOf(elaboration, scope_, node);
        return convertedMeaning(elaboration, scope_, meaning, type, node);
    }
    // `auto`: the reading changes both.
    auto operands = Operands!Lookup(&elaboration, scope_);
    auto reading = checkingOf(operands);
    const value = converted(reading, node, type.basic);
    return reading.isInvalid
        ? Meaning.invalid
        : ofChecked(elaboration, scope_, value, type, node);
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
    auto operands = Operands!Lookup(&elaboration, scope_);
    auto reading = checkingOf(operands);
    const value = implicitlyConverted(
        reading,
        knownValue(elaboration, scope_, meaning, node),
        type.basic,
        node,
    );
    return reading.isInvalid
        ? Meaning.invalid
        : ofChecked(elaboration, scope_, value, type, node);
}


// The meaning of the valid expression at `node` of the type `type`, of which
// the rules know `value`.
private Meaning ofChecked(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    if (!value.isConstant)
        scope_.notImplemented(node, "this expression at compile time");
    return elaboration.ofValue(TypedValue(type, value.constant));
}


// The value of the expression at `node`, which is in a function and which only
// its meaning at compile time gives. It has no value when it is not valid.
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
// means. It has no value when the meaning is not one.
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


// A reading of an expression that nothing runs, whose operands have the values
// that `operands` gives.
private auto checkingOf(Lookup)(ref Operands!Lookup operands) {
    // `auto`: the rules change it.
    auto reading =
        Reading!(Operands!Lookup, NoCode)(&operands, operands._scope);
    reading.reads = operands._scope.reads;
    return reading;
}


// The operands, in an expression that nothing runs, that only their meaning at
// compile time gives a value. It is the `Lookup` of the reading.
private struct Operands(Lookup) {
    private Elaboration!Lookup* _elaboration;
    private Scope _scope;
    // Whether one of them has a type with a qualifier. The result of an
    // operator can keep the qualifier, and this frontend does not know when.
    private bool _areQualified;

    package Value valueAt(in NodeIndex node) {
        import snakebite.frontends.rules.compiletime: checkOperand, meaningOf;

        const meaning = meaningOf(*_elaboration, _scope, node);
        if (meaning.isType)
            checkOperand(*_elaboration, _scope, meaning.type, node);
        if (meaning.isValue)
            _areQualified = _areQualified || _elaboration
                .valueOf(meaning).type.qualifiers != Qualifiers.none;
        return knownValue(*_elaboration, _scope, meaning, node);
    }
}


// Whether the type of the expression with the operator of `node` depends on the
// one of an operand.
private bool keepsType(in Node node) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.operators: isComparison;

    return node.kind == Node.Kind.unary || node.kind == Node.Kind.conditional
        || (node.kind == Node.Kind.binary && !node.operator.isComparison);
}
