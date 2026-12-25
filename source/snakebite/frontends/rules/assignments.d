module snakebite.frontends.rules.assignments;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.expressions:
    castTo, converted, lastOperand, localAt, variableValue;
import snakebite.frontends.rules.operators:
    countAs, isBitwise, isCount, isShift, Operands, shiftOf, writeArithmetic,
    writeCombination;
import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.reading: Local, placeAt, Reading, unplaced;
import snakebite.frontends.rules.types: commonType, factsOf, promoted;
import snakebite.frontends.rules.value: Assignment, Value;
import snakebite.frontends.syntax.numbers: LocalIndex, NodeIndex;
import snakebite.frontends.syntax.representation:
    AssignParts, BasicType, Node, OperandParts, Operator;


// The variable that an assignment to the expression at `node` changes, or none
// when D refuses the assignment.
private LocalIndex targetOf(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    import snakebite.failure.report: internalFailure;
    import std.conv: text;

    const item = reading.node(node);
    final switch (item.kind) with (Node.Kind) {
        case local:
            return localAt(reading, node);
        case name:
            if (reading.functionOf(item.name) !is null)
                reading.notImplemented(
                    node,
                    "an assignment that calls a function",
                );
            // It stops at a name whose meaning this frontend does not have.
            reading.valueAt(node);
            break;
        case binary: {
            // `size_t* p = null;` looks like an assignment to a product.
            const left = reading.parts!OperandParts(node).left;
            const kind = reading.node(left).kind;
            if (kind == name || kind == instance || kind == dot
                    || kind == moduleScope)
                reading.valueAt(left);
            break;
        }
        case assign, prefixStep, conditional, cast_:
            reading.notImplemented(
                node,
                "an assignment to an expression that is no variable",
            );
        case unary: {
            // D puts the operand in the place of `+a`, after it converts it.
            if (item.operator != Operator.plus)
                break;
            const variable = targetOf(reading, reading.firstChild(node));
            if (reading.isInvalid)
                return variable;
            const type = reading.locals[variable].type;
            if (type == type.promoted)
                return variable;
            break;
        }
        case integer, boolean, comma, andAnd, orOr, not, postfixStep, call:
            break;
        case slot, null_, otherLiteral, dollar, functionLiteral, missing,
                addressOf, dereference, moduleScope, dot, instance, index,
                slice, arrayLiteral, is_, traits, basicType, obsoleteType,
                qualified, pointer, typeof_, vector:
            // It stops at an expression that this frontend does not have. No
            // other one is a variable.
            reading.valueAt(node);
            break;
        case parameter, block, absent, break_, continue_, function_,
                variable, uninitialized, compound, if_, while_, do_, for_,
                return_, plainName, typeKeyword, templateRecord,
                importedName, foreachForm, alias_, enumConstant, enumType,
                enumMember, aggregate, field, template_, templateParameter,
                aliasAssign, staticIf, staticForeach, staticAssert:
        case Node.Kind.expression:
            internalFailure(text(item.kind, " is not an expression"));
    }
    reading.invalid;
    return LocalIndex.init;
}


package Value assignment(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    const parts = reading.parts!AssignParts(node);
    const variable = targetOf(reading, parts.target);
    if (reading.isInvalid)
        return Value.init;
    const target = reading.locals[variable];
    const value = converted(reading, parts.value, target.type);
    if (reading.isInvalid)
        return Value.init;
    reading.store(value, target.offset);
    reading.addEffect;
    // `auto`: it gets what D knows of the assignment.
    auto result = variableValue(reading, variable);
    result.range = value.range;
    result.assignment = Assignment.itself;
    return result;
}


package Value compoundAssignment(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
) {
    const operator = reading.node(node).operator;
    const parts = reading.parts!AssignParts(node);
    const variable = targetOf(reading, parts.target);
    if (reading.isInvalid)
        return Value.init;
    const target = reading.locals[variable];
    if (target.type == BasicType.bool_ && !operator.isBitwise)
        return reading.invalid;

    // The right operand comes first: its effects can change the target.
    const value = target.type == BasicType.bool_
        ? reading.settled(converted(reading, parts.value, target.type))
        : lastOperand(reading, parts.value);
    if (reading.isInvalid)
        return Value.init;

    const operationType = commonType(target.type, value.type);
    // The operation can write the target only when it has the same size.
    const isSameSize = operationType.factsOf.size == target.type.factsOf.size;
    const destination = isSameSize ? placeAt(target.offset) : unplaced;
    if (operator.isShift) {
        if (!isCount(value, operationType))
            reading.unfoldable(operationType);
        if (reading.isInvalid)
            return Value.init;
        writeCompoundShift(
            reading,
            operator,
            variable,
            value,
            operationType,
            destination,
        );
    } else {
        Operands operands;
        operands.left = reading.settled(
            castTo(reading, variableValue(reading, variable), operationType),
        );
        operands.right = reading.settled(castTo(reading, value, operationType));
        writeArithmetic(reading, operator, operands, destination);
    }
    if (!isSameSize)
        writeNarrowed(reading, operationType, target);
    reading.addEffect;
    return variableValue(reading, variable);
}


// Writes the low bytes of the result of the last instruction, which has the
// type `type`, to the variable `target`.
private void writeNarrowed(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in BasicType type,
    in Local target,
) {
    import snakebite.native.value: CastKind;

    const wide = reading.settled(Value.ofResult(type, Range.of(type)));
    reading.convert(
        CastKind.narrow,
        target.offset,
        wide.place,
        target.type.factsOf.size,
        type.factsOf.size,
    );
}


// Writes a shift of `variable` by `count`, at the size of `type`.
private void writeCompoundShift(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in Operator operator,
    in LocalIndex variable,
    in Value count,
    in BasicType type,
    in CodeWriter.Destination destination,
) {
    import snakebite.backends.bytecode.writer: shiftHandler;
    import snakebite.language.operators.integral: ShiftPlan;
    import snakebite.native.value: CastKind;

    const target = variableValue(reading, variable);
    const facts = target.type.factsOf;
    const width = type.factsOf.size;
    const plan = ShiftPlan.compound(shiftOf(operator), facts, facts, width);
    Operands operands;
    operands.right = reading.settled(countAs(reading, count, type));
    if (facts.size == width)
        operands.left = Value.ofVariable(variable, target.place, type);
    else {
        // The plan says how the target widens, and not its type.
        const kind =
            plan.signExtend ? CastKind.widenSigned : CastKind.widenUnsigned;
        reading.convert(kind, unplaced, target.place, width, facts.size);
        operands.left = reading.settled(Value.ofResult(type, Range.of(type)));
    }
    writeCombination(reading, shiftHandler(plan), operands, destination);
}


// Which value `++` or `--` gives.
package enum Kept {
    newValue,
    oldValue,
}


package Value step(Lookup, Writer)(
    ref Reading!(Lookup, Writer) reading,
    in NodeIndex node,
    in Kept kept,
) {
    const variable = targetOf(reading, reading.firstChild(node));
    if (reading.isInvalid)
        return Value.init;
    const target = reading.locals[variable];
    if (target.type == BasicType.bool_)
        return reading.invalid;

    const value = variableValue(reading, variable);
    const result = kept == Kept.oldValue ? reading.owned(value) : value;
    const one = Value.ofConstant(/*constant*/ 1, target.type);
    writeArithmetic(
        reading,
        reading.node(node).operator,
        Operands(value, one),
        placeAt(target.offset),
    );
    reading.addEffect;
    return result;
}
