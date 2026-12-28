module snakebite.frontends.rules.checking;


private:


import snakebite.frontends.rules.compiletime: fieldAlone;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.rules.nocode: NoCode;
import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.rules.typetable: Type, TypeTable;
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


// As above, with the type that the expression has after dmd folds it: that of
// `true ? e : 0` is the enum of `e`.
package Meaning foldedMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const checked = checkedValue(elaboration, scope_, node);
    if (checked.isNull || checked.get._lacksValue)
        return Meaning.invalid;
    const value = checked.get._value;
    return value.isConstant
        ? elaboration.ofValue(TypedValue(value.foldedType, value.constant))
        : ofValue(elaboration, value);
}


// `result`, which a run gave for the `?:` at `node`, with the type that the run
// of dmd gives it: that of the arm that it chooses, when dmd converts no arm.
// `f ? e : 0` can be of the enum of `e`.
//
// It is not inlined, so that the meaning of each other argument stays small.
pragma(inline, false)
package Meaning withTypeOfArm(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning result,
    in NodeIndex node,
) {
    if (!result.isValue)
        return result;
    const value = elaboration.valueOf(result);
    const type = typeOfRun(elaboration, scope_, node);
    return type.isNull || type.get == value.type
        ? result
        : elaboration.ofValue(TypedValue(type.get, value.bits));
}


// The type of the value that a run of dmd gives for the expression at `node`,
// or null when it is not valid.
private Nullable!Type typeOfRun(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: truthOf;
    import snakebite.frontends.rules.conditions: isArmKept;
    import snakebite.frontends.syntax.representation: ConditionalParts;

    const checked = checkedValue(elaboration, scope_, node);
    if (checked.isNull)
        return Nullable!Type.init;
    const value = checked.get._value;
    if (scope_.node(node).kind != Node.Kind.conditional || value.isConstant)
        return Nullable!Type(value.foldedType);
    const parts = scope_.parts!ConditionalParts(node);
    const truth = truthOf(elaboration, scope_, parts.condition);
    const first = checkedValue(elaboration, scope_, parts.first);
    const second = checkedValue(elaboration, scope_, parts.second);
    if (truth.isNull || first.isNull || second.isNull)
        return Nullable!Type.init;
    const chosen = truth.get ? first.get._value : second.get._value;
    const other = truth.get ? second.get._value : first.get._value;
    // dmd converts no arm that has the type of the `?:`, and no enum that
    // `isArmKept` knows of. A `const int` becomes an `int`.
    const isEnumKept = !chosen.foldedType.isBasic
        && isArmKept(chosen, other, value.basic);
    const isKept = isEnumKept || chosen.type == value.type;
    return isKept
        ? typeOfRun(
            elaboration,
            scope_,
            truth.get ? parts.first : parts.second,
        )
        : Nullable!Type(value.type);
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
    reading.startStatement(node);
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
// converts to `byte`, and 200 does not. When `isFieldInitializer` is true,
// the array literals in the expression give the initial data of a field.
package Meaning convertedMeaningAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in bool isFieldInitializer = false,
) {
    import snakebite.frontends.rules.arrayconstants: arrayMeaningAs;
    import snakebite.frontends.rules.compiletime: valueMeaningOf;
    import snakebite.frontends.rules.evaluation: evaluated;
    import snakebite.frontends.rules.expressions:
        foldedOperand, implicitlyConverted;
    import snakebite.frontends.rules.mixins: ofPart;
    import snakebite.frontends.rules.strings: isCharacter;

    const item = scope_.node(node);
    if (item.kind == Node.Kind.mixedPart)
        return ofPart!convertedMeaningAt(
            elaboration,
            scope_,
            node,
            Meaning.invalid,
            type,
            isFieldInitializer,
        );
    // D gives a literal the type that its use needs.
    if (item.kind == Node.Kind.arrayLiteral) {
        const kind = elaboration.kindOf(type);
        // A field stores the elements. With a constant, D can use the
        // literal for a later conversion or a `~`.
        if (!isFieldInitializer && kind == TypeTable.Kind.dynamicArray
                && elaboration.nextOf(type).isCharacter)
            scope_.notImplemented(node, "a string from an array literal");
        if (kind == TypeTable.Kind.dynamicArray
                || kind == TypeTable.Kind.staticArray)
            return arrayMeaningAs(
                elaboration,
                scope_,
                node,
                type,
                isFieldInitializer,
            );
    }
    const wanted = Nullable!Type(type);
    // A `&&`, `||` or `!` converts as its value does.
    const isWritten = item.conditionForm == Node.ConditionForm.other
        && item.isOperator && type.isInteger;
    if (!isWritten) {
        const meaning = valueMeaningOf(elaboration, scope_, node, wanted);
        return convertedMeaning(elaboration, scope_, meaning, type, node);
    }
    // `auto`: the rules change it.
    auto reading = checkingOf(elaboration, scope_);
    const value = foldedOperand(reading, node);
    checkPromises(reading, node);
    if (reading.isInvalid)
        return Meaning.invalid;
    if (!value.isConstant) {
        // D converts the result of the run, which can fit when the type of the
        // expression does not.
        const result = evaluated(elaboration, scope_, node, wanted);
        return convertedMeaning(elaboration, scope_, result, type, node);
    }
    const constant = implicitlyConverted(reading, value, type, node);
    return reading.isInvalid
        ? Meaning.invalid
        : ofValue(elaboration, constant);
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
    if (local.constant.isNull) {
        if (local.initializer.isNone)
            stopAtRuntime(scope_, node);
        return convertedMeaningAt(
            elaboration,
            elaboration.scopeOf(local.instance),
            local.initializer,
            local.type,
        );
    }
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
    import snakebite.frontends.rules.compiletime: valueOfFunction;

    if (meaning.isValue)
        return;
    if (isGiven(elaboration, meaning))
        scope_.notImplemented(node, valueOfFunction);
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
    if (reading.isInvalid)
        return;
    // The end of a value to destroy is a call too.
    const canBreak = !reading.findings.keeps(reading.promises)
        || (reading.promises.hasPromise
            && reading.numLives != reading.firstLive);
    if (canBreak)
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
    import snakebite.frontends.rules.compiletime: indexed;
    import snakebite.frontends.rules.entities: namedEntity, sequenceAt;

    // `auto`: the rules change it.
    auto reading = checkingOf(elaboration, scope_);
    if (scope_.node(node).kind == Node.Kind.index) {
        // An item can be a variable, which has no value here.
        const base = sequenceAt(reading, scope_.firstChild(node));
        if (base.isSequence)
            return indexed(elaboration, scope_, node, base);
    }
    const entity = namedEntity(reading, node);
    checkPromises(reading, node);
    if (reading.isInvalid)
        return Meaning.invalid;
    return entity.isValue
        ? ofValue(elaboration, entity.value)
        : entity.meaning;
}


// Stops when the expression at `node` is a template, a module or a package that
// stands alone, after it made the program not valid. For D it is an expression
// of the type `void`. The caller read it in one of the places that take one:
// see also `stopAtTemplateIn`.
package void stopAtTemplate(Reading)(ref Reading reading, in NodeIndex node) {
    if (reading.isInvalid && reading.elaboration.loneTemplate == node)
        reading.notImplemented(
            node,
            "a template or a module in the place of a value",
        );
}


// As `stopAtTemplate`, for the operands of the `&&`, `||` or `?:` at `node`
// that can have the type `void`.
package void stopAtTemplateIn(Reading)(ref Reading reading, in NodeIndex node) {
    if (reading.isInvalid)
        stopAtOperandOf(reading, node);
}


// As `stopAtTemplateIn`, in a program that is not valid.
// It is seldom needed, so its code stays out of its caller.
pragma(inline, false)
private void stopAtOperandOf(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.syntax.representation:
        ConditionalParts, OperandParts;

    if (reading.node(node).kind != Node.Kind.conditional)
        return stopAtTemplate(reading, reading.parts!OperandParts(node).right);
    const parts = reading.parts!ConditionalParts(node);
    stopAtTemplate(reading, parts.first);
    stopAtTemplate(reading, parts.second);
}


// The function that the expression at `node` names with no call of it: see
// `uncalledMember`.
package Meaning uncalledMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: isMember, uncalledMember;

    if (!isMember(scope_, node))
        return Meaning.unset;
    // `auto`: the rules change it.
    auto reading = checkingOf(elaboration, scope_);
    const result = uncalledMember(reading, node);
    if (result != Meaning.unset)
        checkPromises(reading, node);
    return result;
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
    if (meaning.isField)
        scope_.notImplemented(node, fieldAlone);
    if (!meaning.isValue) {
        stopAtFunction(elaboration, scope_, meaning, node);
        if (meaning.isValid && !meaning.isType)
            elaboration.loneTemplate = node;
        return Value.init;
    }
    return valueOfTyped(elaboration.valueOf(meaning));
}


// What the rules for expressions know of the constant `value`. Most are
// integers, and an operand that is one needs no call for this.
pragma(inline, true)
package Value valueOfTyped(in TypedValue value) @safe @nogc nothrow pure {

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
