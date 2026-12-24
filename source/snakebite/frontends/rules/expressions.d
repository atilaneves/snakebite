module snakebite.frontends.rules.expressions;


private:


import snakebite.frontends.rules.assignments:
    assignment, compoundAssignment, Kept, step;
import snakebite.frontends.rules.calls: callValue;
import snakebite.frontends.rules.conditions:
    conditionalValue, logical, negation;
import snakebite.frontends.rules.conversions: conversionsOf;
import snakebite.frontends.rules.operators: binaryValue, unaryValue;
import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.rules.types: factsOf;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.representation: BasicType, Node, Operator;


// Reads the expression at `node` and writes its code. The result is where the
// value is.
package Value expression(Host)(ref Reading!Host reading, in uint node) {
    import snakebite.failure.report: internalFailure;

    const item = reading.node(node);
    final switch (item.kind) with (Node.Kind) {
        case integer:
            return Value.ofConstant(
                reading.syntax.literals[item.operand], item.type);
        case boolean:
            return Value.ofConstant(item.operand, BasicType.bool_);
        case local:
            return variableValue(reading, item.operand);
        case name:
            if (reading.host.functionOf(item.operand, node) !is null)
                reading.syntax.notImplemented(
                    node, "a call with no parentheses");
            return knownValue(reading, node);
        case slot, moduleScope, dot, instance, is_, traits, index, slice,
            dollar, null_, text, arrayLiteral, functionLiteral, addressOf,
            dereference, basicType, obsoleteType, qualified, pointer,
            typeof_, vector, missing:
            return knownValue(reading, node);
        case assign:
            return item.operator == Operator.none
                ? assignment(reading, node)
                : compoundAssignment(reading, node);
        case conditional:
            return conditionalValue(reading, node);
        case andAnd, orOr:
            return logical(reading, node);
        case binary:
            return binaryValue(reading, node);
        case unary:
            return unaryValue(reading, node);
        case not:
            return negation(reading, node);
        case prefixStep:
            return step(reading, node, Kept.newValue);
        case postfixStep:
            return step(reading, node, Kept.oldValue);
        case cast_:
            return explicitCast(reading, node);
        case call:
            return callValue(reading, node);
        case comma:
            // D does not permit the use of the value of a comma expression.
            return reading.invalid;

        case parameter, block, absent, break_, continue_, typeKeyword,
            templateRecord, importedName, foreachForm, function_, variable,
            uninitialized, compound, if_, while_, do_, for_, return_, alias_,
            enumConstant, enumType, enumMember, aggregate, field, template_,
            templateParameter, aliasAssign, staticIf, staticForeach,
            staticAssert:
        case Node.Kind.expression:
            internalFailure("this node is not an expression");
    }
}


// The value of an expression that only the declarations of the program say.
private Value knownValue(Host)(ref Reading!Host reading, in uint node) {
    const value = reading.host.valueAt(node);
    return value.isConstant ? value : reading.invalid;
}


// Reads the expression at `node` and converts it to `type` as D does with no
// cast.
package Value converted(Host)(
    ref Reading!Host reading, in uint node, in BasicType type,
) {
    // `auto`: the conversion can put it in another place.
    auto value = expression(reading, node);
    if (reading.isInvalid)
        return value;
    return implicitlyConverted(reading, value, type, node);
}


package Value implicitlyConverted(Host)(
    ref Reading!Host reading, Value value, in BasicType type, in uint node,
) {
    import snakebite.frontends.rules.conversions:
        Conversion, implicitConversion;

    final switch (implicitConversion(value, type)) with (Conversion) {
        case refused:
            return reading.invalid;
        case undecided:
            reading.syntax.notImplemented(node,
                "the range of the values of this expression");
        case permitted:
            return castTo(reading, value, type);
    }
}


// The usable `value` as a value of `type`, which is not `void`.
package Value castTo(Host)(
    ref Reading!Host reading, Value value, in BasicType type,
) {
    import snakebite.language.operators.integral: integralCast;
    import snakebite.native.value: CastKind;

    if (value.type == type)
        return value;
    if (value.isConstant)
        return Value.ofConstant(value.constant, type);

    const convertsTo = conversionsOf(value);
    const from = value.type.factsOf;
    const to = type.factsOf;
    if (type == BasicType.bool_) {
        const truth = reading.owned(value);
        reading.code.reduceToBool(truth.place, from.size);
        auto result = Value.ofPlace(truth.place, type);
        result.convertsTo = convertsTo;
        return result;
    }
    const range = value.range.castTo(type);
    const kind = integralCast(from, to);
    if (kind == CastKind.copy) {
        // The same bytes are a value of each type.
        value.type = type;
        value.range = range;
        value.convertsTo = convertsTo;
        return value;
    }
    value = reading.settled(value);
    reading.code.castInteger(
        kind, unplaced, value.place, to.size, from.size);
    auto result = Value.ofResult(type, range);
    result.convertsTo = convertsTo;
    return result;
}


// The destination of an instruction until `CodeWriter.placeResult` sets it.
package enum size_t unplaced = 0;


package Value variableValue(Host)(ref Reading!Host reading, in uint slot) {
    const local = reading.locals[slot];
    auto value = Value.ofPlace(local.offset, local.type);
    value.variable = slot;
    return value;
}


// Reads the operand at `node`, whose value is used after the code of the
// expression at `later` ran. A variable that `later` changes is copied first:
// D evaluates the operands from left to right.
package Value operandBefore(Host)(
    ref Reading!Host reading, in uint node, in uint later,
) {
    auto value = expression(reading, node);
    if (reading.isInvalid)
        return value;
    if (!value.isUsable)
        return reading.invalid;
    value = reading.settled(value);
    return value.variable != Value.noVariable
            && changes(reading, later, value.variable)
        ? reading.owned(value) : value;
}


package Value lastOperand(Host)(ref Reading!Host reading, in uint node) {
    auto value = expression(reading, node);
    if (reading.isInvalid)
        return value;
    if (!value.isUsable)
        return reading.invalid;
    return reading.settled(value);
}


// Whether the expression at `node` can assign to the variable `slot`. It can
// say yes for one that reads the variable and assigns to another one.
private bool changes(Host)(
    ref const Reading!Host reading, in uint node, in uint slot,
) {
    bool assigns, names;
    foreach (index; node .. reading.syntax.after(node)) {
        const item = reading.node(index);
        assigns = assigns || item.kind == Node.Kind.assign
            || item.kind == Node.Kind.prefixStep
            || item.kind == Node.Kind.postfixStep;
        names = names
            || (item.kind == Node.Kind.local && item.operand == slot);
    }
    return assigns && names;
}


private Value explicitCast(Host)(ref Reading!Host reading, in uint node) {
    const type = reading.node(node + 1).type;
    const operand = node + 2;
    if (type == BasicType.void_) {
        expression(reading, operand);
        return reading.isInvalid ? Value.init : Value.none;
    }
    auto value = expression(reading, operand);
    if (reading.isInvalid)
        return value;
    if (!value.isUsable)
        return reading.invalid;
    auto result = castTo(reading, value, type);
    result.convertsTo = conversionsOf(value);
    return result;
}
