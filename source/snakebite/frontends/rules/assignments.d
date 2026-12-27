module snakebite.frontends.rules.assignments;


private:


import snakebite.backends.bytecode.guarded: Guard;
import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.arrays: IsInitial, valueFor;
import snakebite.frontends.rules.expressions:
    anyOperand, castTo, converted, lastOperand, valueOperand;
import snakebite.frontends.rules.operators:
    countAs, isBitwise, isCount, isShift, Operands, shiftOf, writeArithmetic,
    writeCombination;
import snakebite.frontends.rules.pointers: isPointer, moved;
import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.reading:
    Code, CodeTurn, placeAt, unplaced;
import snakebite.frontends.rules.types: commonType, factsOf, promoted;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Assignment, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    AssignParts, BasicType, Node, OperandParts, Operator, Qualifiers;
import snakebite.language.operators.integral: CompoundRule;
import std.typecons: nullable, Nullable;


// The variable or the element that an assignment to the expression at `node`
// changes, or no value when D refuses the assignment. `assigned` is the value
// that the target gets, or none for an operator that changes the target.
private Value targetOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex assigned = NodeIndex.init,
) {
    import snakebite.frontends.rules.mixins: readPart;
    import snakebite.failure.report: internalFailure;
    import std.conv: text;

    const item = reading.node(node);
    final switch (item.kind) with (Node.Kind) {
        case mixedPart:
            return readPart!targetOf(reading, node, Value.init, assigned);
        case binary: {
            // `size_t* p = null;` looks like an assignment to a product.
            const left = reading.parts!OperandParts(node).left;
            const kind = reading.node(left).kind;
            if (kind == name || kind == lateName || kind == instance
                    || kind == dot || kind == moduleScope)
                anyOperand(reading, left);
            break;
        }
        case assign, prefixStep, conditional, cast_:
            reading.notImplemented(node, assignmentToValue);
        case unary: {
            // D puts the operand in the place of `+a`, after it converts it.
            if (item.operator != Operator.plus)
                break;
            const operand = reading.firstChild(node);
            const target = targetOf(reading, operand, assigned);
            if (reading.isInvalid)
                return Value.init;
            if (target.basic == target.basic.promoted)
                return target;
            break;
        }
        case integer, boolean, comma, andAnd, orOr, not, postfixStep:
            break;
        case name, lateName, slot, dot, moduleScope, index, slice, instance,
                call, null_,
                otherLiteral, string_, dollar, functionLiteral, missing,
                addressOf,
                dereference, arrayLiteral, is_, traits, basicType, obsoleteType,
                qualified, pointer, typeof_, vector: {
            reading.target = node;
            reading.assigned = assigned;
            const target = valueOperand(reading, node);
            if (reading.isInvalid)
                return Value.init;
            // D permits one to each element of an array that has no address.
            const canBeOther = canCallOrChangeMore(item)
                || reading.elaboration.kindOf(target.type)
                    == TypeTable.Kind.staticArray;
            if (canBeOther && !target.hasAddress)
                reading.notImplemented(
                    node,
                    "an assignment to a member or to elements",
                );
            if (!target.hasAddress || !canChange(reading, target.type, node))
                break;
            return target;
        }
        case parameter, absent, break_, continue_, variable, uninitialized,
                compound, if_, while_, do_, for_, return_, plainName,
                typeKeyword, templateRecord, importedName, foreachForm,
                alias_, enumConstant, enumType, enumMember, aggregate, field,
                template_, templateParameter, aliasAssign, staticIf,
                staticForeach, staticAssert, assert_, expansion,
                templateMixin:
        case Node.Kind.expression:
            internalFailure(text(item.kind, " is not an expression"));
    }
    return reading.invalid;
}


private enum assignmentToValue =
    "an assignment to an expression that is no variable";


// Whether the assignment at `node` can change a variable or an element of
// `type`.
package bool canChange(Reading)(
    ref Reading reading,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: hasFixedField;

    enum constant = Qualifiers.const_ | Qualifiers.immutable_
        | Qualifiers.inout_;
    if (type.qualifiers & constant)
        return false;
    if (hasFixedField(*reading.elaboration, type))
        reading.notImplemented(
            node,
            "an assignment to a value with a field that is `const`",
        );
    return true;
}


// Whether an assignment to the expression can be one that calls a function or
// that changes more than one element.
private bool canCallOrChangeMore(in Node item) @safe @nogc nothrow pure {
    return item.kind == Node.Kind.dot || item.kind == Node.Kind.slice
        || item.isIdentifier;
}


// As `targetOf`, for an operator on integers and pointers.
private Value numberTargetOf(Reading)(ref Reading reading, in NodeIndex node) {
    const target = targetOf(reading, node);
    if (!reading.isInvalid && !target.isInteger && !isPointer(reading, target))
        reading.notImplemented(
            node,
            "an assignment with an operator to a value that is no integer",
        );
    // D permits one only through an atomic operation.
    if (target.type.qualifiers & Qualifiers.shared_)
        return reading.invalid;
    return target;
}


// Changes the pointer `target` with the operator at `node` and `index`.
private Value movedTarget(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value target,
    in Value index,
) {
    if (reading.isInvalid)
        return Value.init;
    const operator = reading.node(node).operator;
    if (operator != Operator.add && operator != Operator.subtract)
        return reading.invalid;
    const value = moved(reading, node, operator, target, index);
    reading.store(value, target.place);
    reading.addEffect;
    return target;
}


// The place of a variable or of an element for an instruction that writes it.
private CodeWriter.Destination destinationOf(in Value target)
    @safe @nogc nothrow pure
{
    return placeAt(target.place);
}


package Value assignment(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Kept kept,
) {
    import snakebite.frontends.rules.arrays:
        ArrayTarget, isForEachElement, storeArray;

    const parts = reading.parts!AssignParts(node);
    // A function can take the value, so the target depends on it.
    Value target(ref Reading reading, in NodeIndex targetNode) {
        return targetOf(reading, targetNode, parts.value);
    }
    // `auto`: it gets the target.
    auto timed = startTarget!target(reading, node, kept);
    if (reading.isInvalid)
        return Value.init;
    const value = timed.finish(
        reading,
        valueFor(reading, parts.value, timed.target.type, IsInitial.no),
    );
    if (reading.isInvalid)
        return Value.init;
    const isArray = Reading.hasCode && !timed.target.type.isBasic
        && reading.elaboration.kindOf(timed.target.type)
            == TypeTable.Kind.staticArray;
    // One value for each element changes the array that is there.
    if (isArray && !isForEachElement(reading, parts.value, timed.target.type))
        storeArray(
            reading,
            value,
            parts.value,
            ArrayTarget(timed.target.place, parts.target),
        );
    else
        reading.store(value, timed.target.place);
    reading.addEffect;
    timed.runAgain(reading, kept);
    // Not `auto`, which is `const` here: it gets what D knows of the
    // assignment.
    Value result = timed.target;
    result.range = value.range;
    result.assignment = Assignment.itself;
    return result;
}


// As `assignment`, when something uses the result. D gives an assignment of one
// value to each element of a static array the type of a slice.
package Value usedAssignment(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.arrays: isForEachElement;

    const result = assignment(reading, node, Kept.newValue);
    if (reading.isInvalid)
        return Value.init;
    const value = reading.parts!AssignParts(node).value;
    if (isForEachElement(reading, value, result.type))
        reading.notImplemented(
            node,
            "the value of an assignment to each element",
        );
    return result;
}


// The target of an assignment, whose place compiled code finds before or after
// it makes the new value.
package struct TimedTarget {
    package Value target;
    private Code _code;
    // Whether the code has to run after the one of the value.
    private bool _isLate;
    // Whether the store can change where the target is, and the program uses
    // the value of the assignment.
    private bool _isKept;
    // The turn of the value.
    private CodeTurn _turn;

    // Gives `value`, the new value, whose code is there, for a store in the
    // target.
    pragma(inline, true)
    package Value finish(Reading)(ref Reading reading, in Value value) {
        // Most targets are variables, which are always in the same place.
        return _isLate ? finishLate(reading, value) : value;
    }

    pragma(inline, false)
    private Value finishLate(Reading)(ref Reading reading, in Value value) {
        import snakebite.frontends.rules.order:
            Taken, takenInTurn, withOwnAddress;

        if (reading.isInvalid)
            return value;
        const settled = reading.settled(value);
        // The code of the value goes there.
        _turn.place = _code.first;
        const boundary = reading.exchange(_code.first, _code.end);
        if (_isKept)
            target = withOwnAddress(reading, target);
        target = takenInTurn!(Taken.place)(reading, target, _turn, boundary);
        _code.place = CodeWriter.Part(boundary, reading.position);
        return settled;
    }

    // The value of the assignment is what is in the target after the store.
    // Native code finds the target again for it, when that has no effect
    // (`visitAssign`, `toElemBinAssign`): the store can change where it is.
    // While dmd compiles, it does not.
    private void runAgain(Reading)(ref Reading reading, in Kept kept) {
        if (kept == Kept.newValue && !_code.runsOnce)
            reading.repeatWhenRun(_code);
    }
}


// Reads the target of the assignment at `node` with `read`, before the new
// value.
package TimedTarget startTarget(alias read, Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Kept kept,
) {
    import snakebite.frontends.rules.order:
        isOrderSeen, placedBefore, withOwnAddress;

    const parts = reading.parts!AssignParts(node);
    const start = reading.mark;
    // `auto`: it can get an address of its own.
    auto target = reading.settled(read(reading, parts.target));
    if (reading.isInvalid)
        return TimedTarget.init;
    const isSeen = isOrderSeen(reading, parts.target, parts.value);
    if (!isSeen && kept != Kept.newValue)
        return TimedTarget(target);
    const isOnce = reading.runsOnceSince(start);
    // Only an address in the memory that changes can be what the store changes.
    const isKept = Reading.hasCode && kept == Kept.newValue
        && !target.type.isBasic;
    const isLate = isSeen && !isOnce;
    if (isKept && !isLate)
        target = withOwnAddress(reading, target);
    if (isSeen && isOnce)
        target = placedBefore(reading, target, parts.value);
    const code = reading.codeSince(start);
    return TimedTarget(target, code, isLate, isKept, reading.turn);
}


package Value compoundAssignment(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Kept kept,
) {
    const operator = reading.node(node).operator;
    const parts = reading.parts!AssignParts(node);
    // `auto`: it gets the target.
    auto timed = startTarget!numberTargetOf(reading, node, kept);
    if (reading.isInvalid)
        return Value.init;
    if (!timed.target.isInteger) {
        const index = timed.finish(reading, lastOperand(reading, parts.value));
        const target = movedTarget(reading, node, timed.target, index);
        timed.runAgain(reading, kept);
        return target;
    }
    const type = timed.target.type;
    if (type.basic == BasicType.bool_ && !operator.isBitwise)
        return reading.invalid;

    // The right operand comes first: its effects can change the target.
    const operand = type.basic == BasicType.bool_
        ? reading.settled(converted(reading, parts.value, type))
        : lastOperand(reading, parts.value);
    const right = timed.finish(reading, operand);
    if (reading.isInvalid)
        return Value.init;
    const target = timed.target;

    const operationType = commonType(target.basic, right.basic);
    const rule = differentRule(operator, target, right, operationType);
    const value = rule.isNull ? right : reading.settled(right);
    const start = reading.position;
    // The operation can write the target only when it has the same size.
    const isSameSize = operationType.factsOf.size == target.basic.factsOf.size;
    const destination = isSameSize ? destinationOf(target) : unplaced;
    if (operator.isShift) {
        if (!isCount(value, operationType))
            reading.unfoldable(operationType);
        if (reading.isInvalid)
            return Value.init;
        writeCompoundShift(
            reading,
            operator,
            target,
            value,
            operationType,
            destination,
        );
    } else {
        Operands operands;
        operands.left = reading.settled(castTo(reading, target, operationType));
        operands.right = reading.settled(castTo(reading, value, operationType));
        writeArithmetic(reading, operator, operands, destination);
    }
    if (!isSameSize)
        writeNarrowed(reading, operationType, target);
    if (!rule.isNull) {
        const source = Guard.Operand(
            value.isConstant,
            value.isConstant ? value.constant : value.place,
        );
        reading.guardCompound(start, rule.get, target.place, source);
    }
    reading.addEffect;
    timed.runAgain(reading, kept);
    return target;
}


// The rule by which dmd computes `target operator= value` at compile time, when
// it can give another result than the operation at the type `type`.
private Nullable!CompoundRule differentRule(
    in Operator operator,
    in Value target,
    in Value value,
    in BasicType type,
) @safe nothrow pure {
    import snakebite.frontends.rules.bound: Bound;

    CompoundRule.Operator kind;
    final switch (operator) with (Operator) {
        case divide:
            kind = CompoundRule.Operator.divide;
            break;
        case modulo:
            kind = CompoundRule.Operator.modulo;
            break;
        case shiftLeft:
            kind = CompoundRule.Operator.shiftLeft;
            break;
        case shiftRight:
            kind = CompoundRule.Operator.shiftRight;
            break;
        case unsignedShiftRight:
            kind = CompoundRule.Operator.shiftRightUnsigned;
            break;
        // The low bits of the result are those of the operands, for each type.
        case none, add, subtract, multiply, bitAnd, bitOr, bitXor, lessThan,
                lessOrEqual, greaterThan, greaterOrEqual, equal, notEqual,
                identical, notIdentical, negate, plus, complement,
                concatenate:
            return Nullable!CompoundRule.init;
    }
    const isNegative = value.range.least < Bound.zero;
    // `auto`: a `Nullable` of a `const` value is a different type.
    auto rule = CompoundRule(
        kind,
        CompoundRule.Operand(target.basic.factsOf),
        CompoundRule.Operand(value.basic.factsOf),
        CompoundRule.Operand(type.factsOf),
    );
    const canDiffer = rule.canDiffer(
        isNegative,
        /*isCountSmall*/ !isNegative && value.range.isUpTo(rule.greatestCount),
    );
    return canDiffer ? rule.nullable : Nullable!CompoundRule.init;
}


// Writes the result of the last instruction, which has the type `type`, to the
// variable `target` with a conversion to the type of `target`.
private void writeNarrowed(Reading)(
    ref Reading reading,
    in BasicType type,
    in Value target,
) {
    import snakebite.native.value: CastKind;

    const wide = reading.settled(reading.lastResult(type, Range.of(type)));
    reading.convert(
        CastKind.narrow,
        target.place,
        wide.place,
        target.basic.factsOf.size,
        type.factsOf.size,
    );
}


// Writes the shift of `target` by `count` of a compound assignment, at the size
// of `type`.
private void writeCompoundShift(Reading)(
    ref Reading reading,
    in Operator operator,
    in Value target,
    in Value count,
    in BasicType type,
    in CodeWriter.Destination destination,
) {
    import snakebite.backends.bytecode.writer: shiftHandler;
    import snakebite.language.operators.integral: ShiftPlan;
    import snakebite.native.value: CastKind;

    const facts = target.basic.factsOf;
    const width = type.factsOf.size;
    const plan = ShiftPlan.compound(shiftOf(operator), facts, facts, width);
    Operands operands;
    operands.right = reading.settled(countAs(reading, count, type));
    if (facts.size == width)
        operands.left = Value.ofStorage(target.place, Type(type));
    else {
        // The plan says how the target widens, and not its type.
        const kind =
            plan.signExtend ? CastKind.widenSigned : CastKind.widenUnsigned;
        reading.convert(kind, unplaced, target.place, width, facts.size);
        const wide = reading.lastResult(type, Range.of(type));
        operands.left = reading.settled(wide);
    }
    writeCombination(reading, shiftHandler(plan), operands, destination);
}


// Which value an assignment, `++` or `--` gives.
package enum Kept {
    newValue,
    oldValue,
    // The program does not use the value.
    none,
}


package Value step(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Kept kept,
) {
    const start = reading.mark;
    const target =
        reading.settled(numberTargetOf(reading, reading.firstChild(node)));
    if (reading.isInvalid)
        return Value.init;
    if (target.basic == BasicType.bool_)
        return reading.invalid;
    // `auto`: finding it again changes its code.
    auto timed = TimedTarget(target, reading.codeSince(start));

    const result = kept == Kept.oldValue ? reading.owned(target) : target;
    if (!target.isInteger) {
        const step = Value.ofConstant(/*constant*/ 1, BasicType.long_);
        movedTarget(reading, node, target, step);
        timed.runAgain(reading, kept);
        return result;
    }
    const one = Value.ofConstant(/*constant*/ 1, target.basic);
    writeArithmetic(
        reading,
        reading.node(node).operator,
        Operands(target, one),
        destinationOf(target),
    );
    reading.addEffect;
    timed.runAgain(reading, kept);
    return result;
}
