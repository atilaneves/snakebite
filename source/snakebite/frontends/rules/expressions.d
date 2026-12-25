module snakebite.frontends.rules.expressions;


private:


import snakebite.frontends.rules.assignments:
    assignment, compoundAssignment, Kept, step;
import snakebite.frontends.rules.calls: callValue;
import snakebite.frontends.rules.conditions:
    conditionalValue, logical, negation;
import snakebite.frontends.rules.conversions: conversionsAfterCast;
import snakebite.frontends.rules.operators: binaryValue, unaryValue;
import snakebite.frontends.rules.reading: Reading, unplaced;
import snakebite.frontends.rules.types: factsOf;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex, Slot;
import snakebite.frontends.syntax.representation:
    BasicType, CastParts, Node, Operator;


// Reads the expression at `node` and writes its code. The result is where the
// value is.
package Value expression(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    import snakebite.failure.report: internalFailure;

    if (reading.isInvalid)
        return Value.init;
    const item = reading.node(node);
    final switch (item.kind) with (Node.Kind) {
        case integer:
            return Value.ofConstant(reading.literalOf(item), item.type);
        case boolean:
            return Value.ofConstant(item.truth, BasicType.bool_);
        case local:
            return variableValue(reading, item.slot);
        case name:
            if (reading.functionOf(item.name, node) !is null)
                reading.notImplemented(node, "a call with no parentheses");
            return reading.valueAt(node);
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

        case slot, null_, text, dollar, functionLiteral, missing, addressOf,
                dereference, moduleScope, dot, instance, index, slice,
                arrayLiteral, is_, traits, basicType, obsoleteType,
                qualified, pointer, typeof_, vector:
            return reading.valueAt(node);

        case parameter, block, absent, break_, continue_, function_,
                variable, uninitialized, compound, if_, while_, do_, for_,
                return_, plainName, typeKeyword, templateRecord,
                importedName, foreachForm, alias_, enumConstant, enumType,
                enumMember, aggregate, field, template_, templateParameter,
                aliasAssign, staticIf, staticForeach, staticAssert:
        case Node.Kind.expression:
            internalFailure("this node is not an expression");
    }
}


// As `expression`, for an operand: an expression with no value is an error.
package Value operand(Lookup)(ref Reading!Lookup reading, in NodeIndex node) {
    const value = expression(reading, node);
    return value.isUsable ? value : reading.invalid;
}


// Reads the operand at `node`, whose value has a place that stays when more
// code is written.
package Value lastOperand(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    return reading.settled(operand(reading, node));
}


// The operand `value`, for use after the code of the expression at `later`
// ran. A variable is copied when that expression can change it: D evaluates
// the operands from left to right.
package Value keptBefore(Lookup)(
    ref Reading!Lookup reading,
    in Value value,
    in NodeIndex later,
) {
    return !value.variable.isNone && reading.node(later).assigns
        ? reading.owned(value)
        : reading.settled(value);
}


// Reads the expression at `node` and converts it to `type` as D does with no
// cast.
package Value converted(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
    in BasicType type,
) {
    const value = operand(reading, node);
    return implicitlyConverted(reading, value, type, node);
}


// The value `value` of the expression at `node`, converted to `type` as D does
// with no cast.
package Value implicitlyConverted(Lookup)(
    ref Reading!Lookup reading,
    in Value value,
    in BasicType type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.conversions: implicitConversion;
    import snakebite.frontends.rules.value: Targets;

    if (reading.isInvalid)
        return Value.init;
    final switch (implicitConversion(value, type)) with (Targets.Answer) {
        case refused:
            return reading.invalid;
        case undecided:
            reading.notImplemented(
                node,
                "the range of the values of this expression",
            );
        case permitted:
            return castTo(reading, value, type);
    }
}


// The value `value` as one of `type`, which is not `void`.
package Value castTo(Lookup)(
    ref Reading!Lookup reading,
    Value value,
    in BasicType type,
) {
    import snakebite.language.operators.integral: integralCast;
    import snakebite.native.value: CastKind;

    if (!value.isUsable || value.type == type)
        return value;
    const before = value;
    if (value.isConstant) {
        // `auto`: it gets what D knows of `value`.
        auto constant = Value.ofConstant(value.constant, type);
        constant.isChoice = before.isChoice;
        constant.conversions = conversionsAfterCast(before, constant);
        return constant;
    }

    const range = castRange(value, type);
    const from = value.type.factsOf;
    const to = type.factsOf;
    const kind = integralCast(from, to);
    if (type == BasicType.bool_) {
        value = reading.owned(value);
        reading.reduceToBool(value.place, from.size);
    } else if (kind != CastKind.copy) {
        value = reading.settled(value);
        reading.convert(kind, unplaced, value.place, to.size, from.size);
        value.kind = Value.Kind.result;
        value.variable = Slot.init;
    }
    // After `CastKind.copy`, the same bytes are a value of each type.
    value.type = type;
    value.range = range;
    value.conversions = conversionsAfterCast(before, value);
    return value;
}


// The range of `value` after a cast to `type`.
package imported!"snakebite.frontends.rules.ranges".Range castRange(
    in Value value,
    in BasicType type,
) @safe @nogc nothrow pure {
    // `auto`: it can get `isExact`.
    auto range = value.range.castTo(type);
    // The union of the arms of a `?:` does not say what each arm gives after a
    // cast that changes a value.
    if (value.isChoice && !value.range.fits(type))
        range.isExact = false;
    return range;
}


package Value variableValue(Lookup)(ref Reading!Lookup reading, in Slot slot) {
    const local = reading.locals[slot];
    // `auto`: it gets the variable.
    auto value = Value.ofPlace(local.offset, local.type);
    value.variable = slot;
    return value;
}


private Value explicitCast(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.discards: discarded;

    const parts = reading.parts!CastParts(node);
    const type = reading.node(parts.type).type;
    if (type == BasicType.void_) {
        discarded(reading, parts.operand);
        return Value.init;
    }
    const value = operand(reading, parts.operand);
    return castTo(reading, value, type);
}
