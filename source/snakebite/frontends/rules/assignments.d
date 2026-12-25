module snakebite.frontends.rules.assignments;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.expressions:
    castTo, converted, implicitlyConverted, lastOperand, variableValue;
import snakebite.frontends.rules.operators:
    isBitwise, isCount, isShift, Operands, shiftOf, writeArithmetic,
    writeCombination;
import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.reading: Local, placeAt, Reading, unplaced;
import snakebite.frontends.rules.types: commonType, factsOf;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex, Slot;
import snakebite.frontends.syntax.representation:
    AssignParts, BasicType, Node, OperandParts, Operator;


// The variable that an assignment to the expression at `node` changes, or none
// when D refuses the assignment.
private Slot targetOf(Lookup)(ref Reading!Lookup reading, in NodeIndex node) {
    import snakebite.failure.report: internalFailure;

    const item = reading.node(node);
    final switch (item.kind) with (Node.Kind) {
        case local:
            return item.slot;
        case name:
            if (reading.functionOf(item.name, node) !is null)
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
        case integer, boolean, comma, andAnd, orOr, unary, not, postfixStep,
                call:
            break;
        case slot, null_, text, dollar, functionLiteral, missing, addressOf,
                dereference, moduleScope, dot, instance, index, slice,
                arrayLiteral, is_, traits, basicType, obsoleteType,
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
            internalFailure("this node is not an expression");
    }
    reading.invalid;
    return Slot.init;
}


package Value assignment(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    const parts = reading.parts!AssignParts(node);
    const slot = targetOf(reading, parts.target);
    if (reading.isInvalid)
        return Value.init;
    const target = reading.locals[slot];
    const value = converted(reading, parts.value, target.type);
    if (reading.isInvalid)
        return Value.init;
    reading.store(value, target.offset);
    // `auto`: it gets the range.
    auto result = variableValue(reading, slot);
    result.range = value.range;
    return result;
}


package Value compoundAssignment(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
) {
    const operator = reading.node(node).operator;
    const parts = reading.parts!AssignParts(node);
    const slot = targetOf(reading, parts.target);
    if (reading.isInvalid)
        return Value.init;
    const target = reading.locals[slot];
    if (target.type == BasicType.bool_ && !operator.isBitwise)
        return reading.invalid;

    // The right operand comes first: its effects can change the target.
    // `auto`: the conversion can put it in another place.
    auto value = lastOperand(reading, parts.value);
    if (target.type == BasicType.bool_)
        value = reading.settled(implicitlyConverted(
            reading,
            value,
            target.type,
            parts.value,
        ));
    if (reading.isInvalid)
        return Value.init;

    const operationType = commonType(target.type, value.type);
    // The operation can write the target only when it has the same size.
    const isSameSize =
        operationType.factsOf.size == target.type.factsOf.size;
    const destination = isSameSize ? placeAt(target.offset) : unplaced;
    if (operator.isShift) {
        if (!isCount(value, operationType))
            return reading.invalid;
        writeCompoundShift(
            reading,
            operator,
            slot,
            value,
            operationType,
            destination,
        );
    } else {
        Operands operands;
        operands.left = reading.settled(
            castTo(reading, variableValue(reading, slot), operationType),
        );
        operands.right =
            reading.settled(castTo(reading, value, operationType));
        writeArithmetic(reading, operator, operands, destination);
    }
    if (!isSameSize)
        writeNarrowed(reading, operationType, target);
    return variableValue(reading, slot);
}


// Writes the low bytes of the result of the last instruction, which has the
// type `type`, to the variable `target`.
private void writeNarrowed(Lookup)(
    ref Reading!Lookup reading,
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


// Writes a shift of the variable `slot` by `count`, at the size of `type`.
private void writeCompoundShift(Lookup)(
    ref Reading!Lookup reading,
    in Operator operator,
    in Slot slot,
    in Value count,
    in BasicType type,
    in CodeWriter.Destination destination,
) {
    import snakebite.backends.bytecode.writer: shiftHandler;
    import snakebite.language.operators.integral: ShiftPlan;
    import snakebite.native.value: CastKind;

    // `auto`: it gets the type of the operation.
    auto target = variableValue(reading, slot);
    const facts = target.type.factsOf;
    const width = type.factsOf.size;
    const plan = ShiftPlan.compound(shiftOf(operator), facts, facts, width);
    Operands operands;
    operands.right = reading.settled(castTo(reading, count, type));
    if (facts.size == width) {
        target.type = type;
        operands.left = target;
    } else {
        // The plan says how the target widens, and not its type.
        const kind =
            plan.signExtend ? CastKind.widenSigned : CastKind.widenUnsigned;
        reading.convert(kind, unplaced, target.place, width, facts.size);
        operands.left =
            reading.settled(Value.ofResult(type, Range.of(type)));
    }
    writeCombination(reading, shiftHandler(plan), operands, destination);
}


// Which value `++` or `--` gives.
package enum Kept {
    newValue,
    oldValue,
}


package Value step(Lookup)(
    ref Reading!Lookup reading,
    in NodeIndex node,
    in Kept kept,
) {
    const slot = targetOf(reading, reading.firstChild(node));
    if (reading.isInvalid)
        return Value.init;
    const target = reading.locals[slot];
    if (target.type == BasicType.bool_)
        return reading.invalid;

    const variable = variableValue(reading, slot);
    const result = kept == Kept.oldValue
        ? reading.owned(variable)
        : variable;
    const one = Value.ofConstant(/*constant*/ 1, target.type);
    writeArithmetic(
        reading,
        reading.node(node).operator,
        Operands(variable, one),
        placeAt(target.offset),
    );
    return result;
}
