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
    BasicType, isFloating, isIntegerOrVoid, Node;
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
        : ofValue(elaboration, checked.get._value);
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
    return Nullable!Type(value.type);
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

    // `auto`: the rules change it.
    auto reading = checkingOf(elaboration, scope_);
    Checked checked;
    checked._lacksValue =
        reading.readDropped(() { checked._value = expression(reading, node); });
    checkPromises(reading, node);
    return reading.isInvalid ? Nullable!Checked.init : checked.nullable;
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
    import snakebite.frontends.rules.variables: ofVariable;

    if (meaning.isLocal)
        return convertedMeaning(
            elaboration,
            scope_,
            ofLocal(elaboration, scope_, meaning, node),
            type,
            node,
        );
    if (meaning.isVariable)
        return convertedMeaning(
            elaboration,
            scope_,
            ofVariable(elaboration, scope_, meaning.variable, node),
            type,
            node,
        );
    stopAtFunction(elaboration, scope_, meaning, node);
    if (!meaning.isValue)
        return Meaning.invalid;
    if (elaboration.valueOf(meaning).type == type)
        return meaning;
    if (type.isAny(BasicType.void_))
        return Meaning.invalid;

    // `auto`: the rules change it.
    auto reading = checkingOf(elaboration, scope_);
    const value = implicitlyConverted(
        reading,
        knownValue(elaboration, scope_, meaning, node),
        type,
        node,
    );
    if (reading.isInvalid)
        return Meaning.invalid;
    if (!value.isConstant)
        scope_.notImplemented(
            node,
            "a conversion of a value to this type at compile time",
        );
    return ofValue(elaboration, value);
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

    const item = scope_.node(node);
    // A `&&`, `||` or `!` converts as its value does.
    const isWritten = item.conditionForm == Node.ConditionForm.other
        && item.isOperator && type.isBasic
        && !type.isAny(BasicType.void_);
    if (!isWritten) {
        const meaning = oneMeaningOf(elaboration, scope_, node);
        return convertedMeaning(elaboration, scope_, meaning, type, node);
    }
    // `auto`: the rules change it.
    auto reading = checkingOf(elaboration, scope_);
    const value = converted(reading, node, type);
    checkPromises(reading, node);
    if (reading.isInvalid)
        return Meaning.invalid;
    if (!value.isConstant)
        stopAtRuntime(scope_, node);
    return ofValue(elaboration, value);
}


// The value at compile time of the variable that `meaning` is, which `node`
// names. D has one for a variable that cannot change.
package Meaning ofLocal(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning meaning,
    in NodeIndex node,
) {
    const local = elaboration.locals[meaning.local];
    if (local.constant.isNull)
        stopAtRuntime(scope_, node);
    return elaboration.ofValue(TypedValue(local.type, local.constant.get));
}


// Stops when `meaning`, which is what the expression at `node` means where D
// needs a value, is a function, which D calls, or what a function gives.
pragma(inline, true)
package void stopAtFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning meaning,
    in NodeIndex node,
) {
    if (meaning.isValue)
        return;
    if (isGiven(elaboration, meaning))
        scope_.notImplemented(
            node,
            "a value at compile time that a function gives",
        );
}


// Whether a function gives the value of an expression that means `meaning`.
// It is seldom needed, so its code stays out of its caller.
pragma(inline, false)
private bool isGiven(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    import snakebite.frontends.rules.plainfunctions: isFunctionSymbol;

    return meaning.isRuntime || meaning.isFunction
        || isFunctionSymbol(elaboration, meaning);
}


package noreturn stopAtRuntime(in Scope scope_, in NodeIndex node) @safe {
    scope_.notImplemented(
        node,
        "a value that is known only when the program runs",
    );
}


// A reading of an expression that nothing runs.
package auto checkingOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    // `auto`: the rules change it.
    auto reading = Reading!(Lookup, NoCode)(&elaboration, scope_, NoCode.init);
    if (!elaboration.isInTypeof) {
        reading.promises = elaboration.promises;
        reading.needsAttributes = reading.promises.hasPromise;
    }
    return reading;
}


// Stops when the expression at `node`, which `reading` read, can call a
// function that the attributes of the function around it do not permit.
private void checkPromises(Reading)(
    ref const Reading reading,
    in NodeIndex node,
) {
    if (!reading.isInvalid && !reading.findings.keeps(reading.promises))
        reading.notImplemented(
            node,
            "a test of a call that can break an attribute",
        );
}


// What `value`, of a valid expression, means at compile time.
package Meaning ofValue(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Value value,
) {
    return value.isConstant
        ? elaboration.ofValue(TypedValue(value.type, value.constant))
        : Meaning.ofRuntime(value.type, value.hasAddress);
}


// What the expression at `node`, which can have a part that is known only when
// the program runs, means.
package Meaning readMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: namedEntity;

    // `auto`: the rules change it.
    auto reading = checkingOf(elaboration, scope_);
    const entity = namedEntity(reading, node);
    checkPromises(reading, node);
    if (reading.isInvalid)
        return Meaning.invalid;
    return entity.isValue
        ? ofValue(elaboration, entity.value)
        : entity.meaning;
}


// The function that the expression at `node` names with no call of it: see
// `uncalledMember`.
package Meaning uncalledMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: uncalledMember;

    if (scope_.node(node).kind != Node.Kind.dot)
        return Meaning.unset;
    // `auto`: the rules change it.
    auto reading = checkingOf(elaboration, scope_);
    return uncalledMember(reading, node);
}


// What the rules for expressions know of `meaning`, which is what `node`
// means. It has no value when the meaning is not one.
package Value knownValue(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning meaning,
    in NodeIndex node,
) {
    if (meaning.isSequence)
        scope_.notImplemented(node, "a sequence in an expression");
    if (meaning.isLocal || meaning.isRuntime || meaning.isFunction
            || meaning.isField || meaning.isVariable)
        stopAtRuntime(scope_, node);
    if (!meaning.isValue)
        return Value.init;
    return valueOfTyped(elaboration.valueOf(meaning));
}


// What the rules for expressions know of the constant `value`. Most are
// integers, and an operand that is one needs no call for this.
pragma(inline, true)
package Value valueOfTyped(in TypedValue value) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.meanings: textOfBits;

    const basic = value.type.basicOfValues;
    if (basic.isIntegerOrVoid) {
        // `auto`: it gets the qualifiers.
        auto result = Value.ofConstant(value.bits, basic);
        result.type = value.type;
        return result;
    }
    if (basic.isFloating)
        return Value.ofFloating(value.bits, value.type);
    return Value.ofBits(value.bits, value.type);
}
