module snakebite.frontends.rules.assignments;


private:


import snakebite.frontends.rules.expressions:
    castTo, converted, implicitlyConverted,
    lastOperand, unplaced, variableValue;
import snakebite.frontends.rules.operators:
    isBitwise, isCount, isShift, Operands, shiftOf,
    writeArithmetic, writeCombination;
import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.rules.types: commonType, factsOf;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.representation: BasicType, Node, Operator;


// The variable that an assignment to the expression at `node` changes, or null
// when D refuses the assignment.
private const(Reading!Host.Local)* targetOf(Host)(
    ref Reading!Host reading, in uint node,
) {
    const item = reading.node(node);
    switch (item.kind) with (Node.Kind) {
        case local:
            return &reading.locals.items[item.operand];
        case name:
            if (reading.host.functionOf(item.operand, node) !is null)
                reading.syntax.notImplemented(
                    node, "an assignment that calls a function");
            break;
        case assign, prefixStep, conditional, cast_:
            reading.syntax.notImplemented(
                node, "an assignment to an expression that is no variable");
        default:
    }
    reading.invalid;
    return null;
}


package Value assignment(Host)(ref Reading!Host reading, in uint node) {
    const targetNode = node + 1;
    const target = targetOf(reading, targetNode);
    if (target is null)
        return Value.init;
    const value = converted(
        reading, reading.syntax.after(targetNode), target.type);
    if (reading.isInvalid)
        return Value.init;
    reading.store(value, target.offset);
    auto result = variableValue(reading, reading.node(targetNode).operand);
    result.range = value.range;
    return result;
}


package Value compoundAssignment(Host)(ref Reading!Host reading, in uint node) {
    const operator = reading.node(node).operator;
    const targetNode = node + 1;
    const target = targetOf(reading, targetNode);
    if (target is null)
        return Value.init;
    const type = target.type;
    if (type == BasicType.bool_ && !operator.isBitwise)
        return reading.invalid;

    // The right operand comes first: its effects can change the target.
    const valueNode = reading.syntax.after(targetNode);
    auto value = lastOperand(reading, valueNode);
    if (reading.isInvalid)
        return value;
    if (type == BasicType.bool_) {
        value = implicitlyConverted(reading, value, type, valueNode);
        if (reading.isInvalid)
            return value;
        value = reading.settled(value);
    }

    const operationType = commonType(type, value.type);
    const slot = reading.node(targetNode).operand;
    // The operation can write the target only when it has the same size.
    const isSameSize = operationType.factsOf.size == type.factsOf.size;
    const destination = isSameSize ? target.offset : unplaced;
    if (operator.isShift) {
        if (!isCount(value, operationType))
            return reading.invalid;
        writeCompoundShift(
            reading, operator, slot, value, operationType, destination);
    } else {
        Operands operands;
        operands.left = reading.settled(
            castTo(reading, variableValue(reading, slot), operationType));
        operands.right =
            reading.settled(castTo(reading, value, operationType));
        writeArithmetic(reading, operator, operands, destination);
    }
    if (!isSameSize) {
        const wide = reading.settled(
            Value.ofResult(operationType, Range.of(operationType)));
        writeNarrowed(reading, wide, *target);
    }
    return variableValue(reading, slot);
}


// Writes the low bytes of `value` to the variable `target`.
private void writeNarrowed(Host)(
    ref Reading!Host reading, in Value value, in Reading!Host.Local target,
) {
    import snakebite.native.value: CastKind;

    reading.code.castInteger(CastKind.narrow, target.offset, value.place,
        target.type.factsOf.size, value.type.factsOf.size);
}


// Writes a shift of the variable `slot` by `count`, at the size of `type`.
private void writeCompoundShift(Host)(
    ref Reading!Host reading, in Operator operator, in uint slot,
    Value count, in BasicType type, in size_t destination,
) {
    import snakebite.backends.bytecode.writer: shiftHandler;
    import snakebite.language.operators.integral: ShiftPlan;
    import snakebite.native.value: CastKind;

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
        reading.code.castInteger(
            plan.signExtend ? CastKind.widenSigned : CastKind.widenUnsigned,
            unplaced, target.place, width, facts.size,
        );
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


package Value step(Host)(ref Reading!Host reading, in uint node, in Kept kept) {
    const targetNode = node + 1;
    const target = targetOf(reading, targetNode);
    if (target is null)
        return Value.init;
    if (target.type == BasicType.bool_)
        return reading.invalid;

    const variable = variableValue(reading, reading.node(targetNode).operand);
    const result =
        kept == Kept.oldValue ? reading.owned(variable) : variable;
    const one = Value.ofConstant(1, target.type);
    writeArithmetic(reading, reading.node(node).operator,
        Operands(variable, one), target.offset);
    return result;
}
