module snakebite.frontends.rules.lengths;


private:


import snakebite.frontends.rules.assignments: canChange, Kept;
import snakebite.frontends.rules.entities: lengthOf;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.order: hold, isStoredArray, placedBefore;
import snakebite.frontends.rules.reading: unplaced;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: Assignment, Truth, Unused, Value;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    AssignParts, BasicType, DotParts, Node, Operator;


// Whether the expression at `node` is `a.length`, where `a` is a dynamic array
// that is a variable, or a field, an element or the target of a pointer. A
// change of it changes the array. The rules for assignments stop at the length
// of another array.
package bool isLengthOfArray(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    if (reading.node(node).kind != Node.Kind.dot)
        return false;
    const parts = reading.parts!DotParts(node);
    return reading.source.identifierAt(parts.name)
            == Identifiers.WellKnown.length_
        && isStoredArray(reading, parts.base);
}


// `a.length = b` at `node`.
package Value lengthAssignment(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: converted;

    const parts = reading.parts!AssignParts(node);
    const start = reading.mark;
    const array = arrayOf(reading, parts.target, parts.value);
    if (reading.isInvalid)
        return Value.init;
    // dmd takes the place of the array two times for a length of 0.
    const hasEffect = reading.hasEffectSince(start);
    const length = converted(reading, parts.value, Type(BasicType.ulong_));
    if (hasEffect && length.truth == Truth.alwaysFalse)
        reading.notImplemented(
            node,
            "a length of 0 for an array whose place has an effect",
        );
    return resized(reading, node, array, length);
}


// `a.length += b` at `node`, or with another operator.
package Value lengthCompound(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.expressions: lastNumber;
    import snakebite.frontends.rules.operators: isShift;

    const parts = reading.parts!AssignParts(node);
    const operator = reading.node(node).operator;
    const array = arrayOf(reading, parts.target, parts.value);
    if (reading.isInvalid)
        return Value.init;
    noteReference(reading, parts.target);
    // `auto`: it gets a place that stays.
    auto old = lengthOf(reading, array);
    hold(reading, old, parts.value);
    const operand = lastNumber(reading, parts.value);
    if (reading.isInvalid)
        return Value.init;
    if (operator.isShift || operand.isFloating)
        reading.notImplemented(node, "this operator on the length of an array");
    return resized(
        reading,
        node,
        array,
        combined(reading, operator, old, operand),
    );
}


// `++` or `--` at `node` on `a.length`.
package Value lengthStep(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Kept kept,
) {
    const target = reading.firstChild(node);
    const array = arrayOf(reading, target, node);
    if (reading.isInvalid)
        return Value.init;
    noteReference(reading, target);
    const before = lengthOf(reading, array);
    const old = kept == Kept.oldValue ? reading.owned(before) : before;
    const one = Value.ofConstant(/*constant*/ 1, BasicType.ulong_);
    const result = resized(
        reading,
        node,
        array,
        combined(reading, reading.node(node).operator, old, one),
    );
    const isPostfix = reading.node(node).kind == Node.Kind.postfixStep;
    if (!isPostfix)
        return result;
    reading.addTemporaryVariable;
    reading.drop(result);
    // Not `auto`, which is `const` here: dmd makes a variable for it.
    Value variable = old;
    variable.unused = Unused.ofTemporary;
    return variable;
}


// dmd gives a reference to an array that is not a variable a variable, for a
// change that starts with the length at `target`.
private void noteReference(Reading)(ref Reading reading, in NodeIndex target) {
    import snakebite.frontends.rules.entities: isNamedVariable;

    if (!isNamedVariable(reading, reading.parts!DotParts(target).base))
        reading.addTemporaryVariable;
}


// The array whose length the expression at `target` is, for a change after the
// code of the expression at `later`.
private Value arrayOf(Reading)(
    ref Reading reading,
    in NodeIndex target,
    in NodeIndex later,
) {
    import snakebite.frontends.rules.aggregates: hasDefault;
    import snakebite.frontends.rules.expressions: anyOperand;

    const node = reading.parts!DotParts(target).base;
    const array = anyOperand(reading, node);
    if (reading.isInvalid)
        return Value.init;
    if (!array.hasAddress || !canChange(reading, array.type, node))
        return reading.invalid;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (!hasDefault(*elaboration, elaboration.nextOf(array.type)))
        return reading.invalid;
    return placedBefore(reading, array, later);
}


private Value combined(Reading)(
    ref Reading reading,
    in Operator operator,
    in Value length,
    in Value operand,
) {
    import snakebite.frontends.rules.expressions: castTo;
    import snakebite.frontends.rules.operators: Operands, writeArithmetic;

    const right = reading.settled(castTo(reading, operand, BasicType.ulong_));
    writeArithmetic(
        reading,
        operator,
        Operands(reading.settled(length), right),
        unplaced,
    );
    return reading.settled(reading.lastResult(Type(BasicType.ulong_)));
}


// Gives `array` the length `length`: the value of the expression at `node`.
private Value resized(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value array,
    in Value length,
) {
    import snakebite.frontends.rules.calls: callOfObject;
    import snakebite.frontends.rules.ranges: Range;
    import snakebite.language.call.druntimehook: ObjectMember;
    import snakebite.native.value: arrayLengthOffset;

    if (reading.isInvalid)
        return Value.init;
    reading.addEffect;
    // dmd makes `a = a[0 .. 0], 0` here, which allocates nothing. It is no
    // assignment, and D knows its value.
    if (length.truth == Truth.alwaysFalse) {
        const zero = 0;
        reading.loadWord(array.place + arrayLengthOffset, zero);
        // `auto`: it gets its range.
        auto result = reading.owned(length).withTruth(length.truth);
        result.range = Range.ofConstant(zero, BasicType.ulong_);
        return result;
    }
    reading.findings.nogc = Finding.broken;
    const Value[2] arguments = [array, reading.settled(length)];
    // `auto`: it gets what D knows of the assignment.
    auto result = callOfObject(
        reading,
        node,
        ObjectMember._d_arraysetlengthT,
        arguments,
    );
    result.assignment = Assignment.itself;
    return reading.isInvalid ? Value.init : result;
}
