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
import snakebite.frontends.syntax.numbers: LocalIndex, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, CastParts, Node, Operator;


// Reads the expression at `node` and writes its code. The result is where the
// value is.
package Value expression(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    import snakebite.failure.report: internalFailure;
    import std.conv: text;

    if (reading.isInvalid)
        return Value.init;
    const item = reading.node(node);
    final switch (item.kind) with (Node.Kind) {
        case integer:
            return Value.ofConstant(reading.literalOf(item), item.type);
        case boolean:
            return Value.ofConstant(item.truth, BasicType.bool_);
        case local:
            return variableValue(reading, localAt(reading, node));
        case name:
            if (reading.functionOf(item.name) !is null)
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
            static if (reading.hasCode)
                return callValue(reading, node);
            else
                return reading.valueAt(node);
        case comma:
            // D does not permit the use of the value of a comma expression.
            return reading.invalid;

        case slot, null_, otherLiteral, dollar, functionLiteral, missing,
                addressOf, dereference, moduleScope, dot, instance, index,
                slice, arrayLiteral, is_, traits, basicType, obsoleteType,
                qualified, pointer, typeof_, vector:
            return reading.valueAt(node);

        case parameter, block, absent, break_, continue_, function_,
                variable, uninitialized, compound, if_, while_, do_, for_,
                return_, plainName, typeKeyword, templateRecord,
                importedName, foreachForm, alias_, enumConstant, enumType,
                enumMember, aggregate, field, template_, templateParameter,
                aliasAssign, staticIf, staticForeach, staticAssert:
        case Node.Kind.expression:
            internalFailure(text(item.kind, " is not an expression"));
    }
}


// As `expression`, for an operand: an expression with no value is an error.
package Value operand(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    const value = expression(reading, node);
    return value.isUsable ? value : reading.invalid;
}


// Reads the operand at `node`, whose value has a place that stays when more
// code is written.
package Value lastOperand(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    return reading.settled(operand(reading, node));
}


// The operand `value`, for use after the code of the expression at `later`
// ran. A variable is copied when that expression can change it: D evaluates
// the operands from left to right.
package Value keptBefore(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in Value value,
    in NodeIndex later,
) {
    return !value.variable.isNone && reading.node(later).assigns
        ? reading.owned(value)
        : reading.settled(value);
}


// Reads the expression at `node` and converts it to `type` as D does with no
// cast.
package Value converted(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
    in BasicType type,
) {
    const value = reading.readFolded(node, () => operand(reading, node));
    return implicitlyConverted(reading, value, type, node);
}


// The value `value` of the expression at `node`, converted to `type` as D does
// with no cast.
package Value implicitlyConverted(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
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
package Value castTo(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in Value value,
    in BasicType type,
) {
    import snakebite.language.operators.integral: integralCast;
    import snakebite.native.value: CastKind;

    if (!value.isUsable || value.type == type)
        return value;
    if (value.isConstant) {
        // `auto`: it gets what D knows of `value`.
        auto constant = Value.ofConstant(value.constant, type);
        constant.isChoice = value.isChoice;
        constant.conversions = conversionsAfterCast(value, constant);
        return constant;
    }

    const range = castRange(value, type);
    const from = value.type.factsOf;
    const to = type.factsOf;
    const kind = integralCast(from, to);
    // Nothing that D knows of the expression itself stays but its arms.
    Value ofCast(in Value source) {
        // `auto`: it gets what D knows of `value`.
        auto result = source.isResult
            ? Value.ofResult(type, range)
            : Value.ofVariable(source.variable, source.place, type);
        result.range = range;
        result.isChoice = value.isChoice;
        result.conversions = conversionsAfterCast(value, result);
        return result;
    }
    if (type == BasicType.bool_) {
        const truth = reading.owned(value);
        reading.reduceToBool(truth.place, from.size);
        return ofCast(truth);
    }
    // After `CastKind.copy`, the same bytes are a value of each type.
    if (kind == CastKind.copy)
        return ofCast(value);
    const source = reading.settled(value).place;
    reading.convert(kind, unplaced, source, to.size, from.size);
    return ofCast(Value.ofResult(type, range));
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


// The variable of the function that the name at `node` is.
package LocalIndex localAt(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    // The reading of an expression that nothing runs is not the one of the
    // function, and it does not have the variables.
    if (!reading.hasCode)
        reading.notImplemented(
            node,
            "a variable in an expression that nothing runs",
        );
    return reading.node(node).local;
}


package Value variableValue(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in LocalIndex variable,
) {
    const local = reading.locals[variable];
    return Value.ofVariable(variable, local.offset, local.type);
}


private Value explicitCast(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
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
