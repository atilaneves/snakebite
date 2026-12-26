module snakebite.frontends.rules.assignments;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.arrays: IsInitial, valueFor;
import snakebite.frontends.rules.expressions:
    anyOperand, castTo, converted, lastNumber, lastOperand;
import snakebite.frontends.rules.lengths:
    isLengthOfArray, lengthAssignment, lengthCompound, lengthStep;
import snakebite.frontends.rules.operators:
    countAs, isBitwise, isCount, isShift, Operands, shiftOf, writeArithmetic,
    writeCombination;
import snakebite.frontends.rules.pointers: isPointer, moved;
import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.reading: placeAt, unplaced;
import snakebite.frontends.rules.types: commonType, factsOf, promoted;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Addressable, Assignment, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    AssignParts, BasicType, Node, OperandParts, Operator, Qualifiers;
import std.typecons: nullable, Nullable;


// The variable or the element that an assignment to the expression at `node`
// changes, or no value when D refuses the assignment. `isFirst` says that it
// gives a field its first value.
package Value targetOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in bool isFirst = false,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.constructors: isInConstructor;
    import snakebite.frontends.rules.lifetimes:
        hasLifetime, isPlainLiteral;
    import std.conv: text;

    const item = reading.node(node);
    final switch (item.kind) with (Node.Kind) {
        case binary: {
            // `size_t* p = null;` looks like an assignment to a product.
            const left = reading.parts!OperandParts(node).left;
            const kind = reading.node(left).kind;
            if (kind == name || kind == instance || kind == dot
                    || kind == moduleScope)
                anyOperand(reading, left);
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
            const target = targetOf(reading, reading.firstChild(node));
            if (reading.isInvalid)
                return Value.init;
            if (target.basic == target.basic.promoted)
                return target;
            break;
        }
        case integer, boolean, comma, andAnd, orOr, not, postfixStep:
            break;
        case name, slot, dot, moduleScope, index, slice, instance, call, null_,
                floating_, string_, dollar, functionLiteral, missing, addressOf,
                dereference, arrayLiteral, is_, traits, typeid_, fileName,
                lineNumber, new_, basicType, obsoleteType, namedArgument,
                qualified, pointer, functionType, parameterType, typeof_,
                vector: {
            reading.target = node;
            const target = anyOperand(reading, node);
            if (reading.isInvalid)
                return Value.init;
            // D permits one to each element of an array that has no address.
            const canBeOther = canCallOrChangeMore(item)
                || reading.elaboration.kindOf(target.type)
                    == TypeTable.Kind.staticArray;
            // D gives a struct with a destructor or a postblit the function
            // `opAssign`, and calls it on any value.
            const isNew = !target.isShared && !canBeOther
                && hasLifetime(reading, target.type)
                && !isPlainLiteral(reading, target);
            if (isNew)
                return targetOfNew(reading, target, node);
            if (canBeOther && !target.hasAddress)
                reading.notImplemented(
                    node,
                    "an assignment to a member or to elements",
                );
            enum constant = Qualifiers.const_ | Qualifiers.immutable_
                | Qualifiers.inout_;
            if (isFirst)
                return target;
            if (target.hasAddress && (target.type.qualifiers & constant)
                    && isInConstructor(reading))
                reading.notImplemented(
                    node,
                    "an assignment to a constant field in a constructor",
                );
            if (!target.hasAddress || !canChange(reading, target.type, node))
                break;
            return target;
        }
        case parameter, absent, break_, continue_, breakTo, continueTo, goto_,
                gotoDefault, variable, uninitialized, compound, if_, while_,
                do_, for_, switch_, finalSwitch, case_, caseRange, default_,
                gotoCase, label, foreach_, foreachReverse, return_, plainName,
                with_, typeKeyword, templateRecord, importedName, localImport,
                foreachForm, variableRecord, alias_, enumConstant, enumType,
                enumMember, successor, aggregate, field, template_,
                templateParameter, aliasAssign, staticVariable, staticIf,
                staticForeach, staticAssert, assert_:
        case Node.Kind.expression:
            internalFailure(text(item.kind, " is not an expression"));
    }
    return reading.invalid;
}


// The new value `value` of the expression at `node` as what an assignment
// changes. It stays until the end of the full expression.
private Value targetOfNew(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.lifetimes: kept;

    if (!canChange(reading, value.type, node))
        return reading.invalid;
    // `auto`: it gets an address.
    auto target = kept(reading, value, node);
    target.addressable = Addressable.yes;
    return target;
}


// Whether the assignment at `node` can change a variable or an element of
// `type`.
package bool canChange(Reading)(
    ref Reading reading,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: hasFixedField;
    import snakebite.frontends.rules.constructors: isInModuleConstructor;

    enum constant = Qualifiers.const_ | Qualifiers.immutable_
        | Qualifiers.inout_;
    if (type.qualifiers & constant) {
        if (isInModuleConstructor(reading))
            reading.notImplemented(
                node,
                "an assignment to a constant in a constructor of a module",
            );
        return false;
    }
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
        || item.kind == Node.Kind.name || item.kind == Node.Kind.slot;
}


// As `targetOf`, for an operator on integers and pointers.
private Value numberTargetOf(Reading)(ref Reading reading, in NodeIndex node) {
    const target = targetOf(reading, node);
    if (!reading.isInvalid && !target.isNumber
            && !isPointer(reading, target))
        reading.notImplemented(
            node,
            "an assignment with an operator to a value that is no number",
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
    reading.addAssignment;
    return target;
}


// The place of a variable or of an element for an instruction that writes it.
package CodeWriter.Destination destinationOf(in Value target)
    @safe @nogc nothrow pure
{
    return placeAt(target.place);
}


package Value assignment(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.constructors: setsFirst;
    import snakebite.frontends.rules.lifetimes: construct, replace;

    const parts = reading.parts!AssignParts(node);
    if (isLengthOfArray(reading, parts.target))
        return lengthAssignment(reading, node);
    const isFirst = setsFirst(reading, parts.target);
    // `auto`: it gets the target. The place of a field of `this` never changes.
    auto timed = isFirst
        ? TimedTarget(targetOf(reading, parts.target, isFirst))
        : startTarget!targetOf(reading, node);
    if (reading.isInvalid)
        return Value.init;
    const value = timed.finish(
        reading,
        valueFor(reading, parts.value, timed.target.type, IsInitial.no),
    );
    if (reading.isInvalid)
        return Value.init;
    const target = timed.target;
    if (isFirst)
        construct(reading, value, target.place, node);
    else
        replace(reading, target, value, node);
    reading.addAssignment;
    // Not `auto`, which is `const` here: it gets what D knows of the
    // assignment.
    Value result = target;
    result.range = value.range;
    result.assignment = Assignment.itself;
    return result;
}


// The target of an assignment, whose place compiled code finds before or after
// it makes the new value.
package struct TimedTarget {
    package Value target;
    // Its code, when it has to run after the one of the value.
    private Nullable!(CodeWriter.Part) _lateCode;

    private bool isLate() const @safe @nogc nothrow pure {
        return !_lateCode.isNull;
    }

    // Whether some code runs late, and not only the load of an address.
    private bool hasLateCode() const @safe @nogc nothrow pure {
        return isLate && _lateCode.get.first != _lateCode.get.end;
    }

    // Gives `value`, the new value, whose code is there, for a store in the
    // target.
    package Value finish(Reading)(ref Reading reading, in Value value) {
        if (_lateCode.isNull || reading.isInvalid)
            return value;
        const settled = reading.settled(value);
        reading.exchange(_lateCode.get.first, _lateCode.get.end);
        return settled;
    }
}


// Reads the target of the assignment at `node` with `read`, before the new
// value.
package TimedTarget startTarget(alias read, Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.lifetimes: hasLifetime;
    import snakebite.frontends.rules.order: isOrderSeen, placedBefore;

    const parts = reading.parts!AssignParts(node);
    if (!isOrderSeen(reading, parts.target, parts.value))
        return TimedTarget(read(reading, parts.target));
    const start = reading.mark;
    const target = read(reading, parts.target);
    if (reading.isInvalid)
        return TimedTarget.init;
    // Such an assignment is a call of a function of the target.
    const isCall = hasLifetime(reading, target.type);
    if (isCall || reading.runsOnceSince(start))
        return TimedTarget(placedBefore(reading, target, parts.value));
    const settled = reading.settled(target);
    return TimedTarget(settled, reading.codeSince(start).nullable);
}


package Value compoundAssignment(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.floating: floatingAssignment;
    import snakebite.frontends.rules.order:
        canAssign, readsTargetFirst, withOwnPlace;

    const operator = reading.node(node).operator;
    const parts = reading.parts!AssignParts(node);
    if (isLengthOfArray(reading, parts.target))
        return lengthCompound(reading, node);
    // `auto`: it gets the target.
    auto timed = startTarget!numberTargetOf(reading, node);
    if (reading.isInvalid)
        return Value.init;
    if (!timed.target.isNumber) {
        const index = timed.finish(reading, lastOperand(reading, parts.value));
        return movedTarget(reading, node, timed.target, index);
    }
    const type = timed.target.type;
    if (type.basic == BasicType.bool_ && !operator.isBitwise)
        return reading.invalid;

    reading.unrounded = node;
    const canChange = canAssign(reading, parts.value);
    const beforeOperand = reading.mark;
    const operand = type.basic == BasicType.bool_
        ? reading.settled(converted(reading, parts.value, type))
        : lastNumber(reading, parts.value);
    if (reading.isInvalid)
        return Value.init;
    const isStored = reading.hasStackStoreSince(beforeOperand);
    // `auto`: it can get a copy of the target.
    auto before = timed.target;
    const written = timed.target;
    const isReadFirst = canChange
        && readsTargetFirst(operator, type.basicOfValues, operand.basic);
    const late = timed;
    if (isReadFirst) {
        // The code of the target is before the one of the operand here. What
        // follows is the rest of it.
        const operandCode = reading.codeSince(beforeOperand);
        timed = TimedTarget(withOwnPlace(reading, written));
        before = reading.owned(timed.target);
        reading.exchange(operandCode.first, operandCode.end);
    }
    const value = timed.finish(reading, operand);
    const target = timed.target;
    // dmd finds a place with no effect again for the value of the assignment.
    if (isReadFirst && late.hasLateCode && !reading.isUnused(node))
        reading.notImplemented(
            node,
            "the value of an assignment whose target can be another one after it",
        );
    const result = isReadFirst && late.isLate ? written : target;
    if (target.isFloating || value.isFloating) {
        floatingAssignment(
            reading,
            operator,
            target,
            before,
            value,
            isStored,
        );
        reading.addAssignment;
        return reading.isInvalid ? Value.init : result;
    }

    const operationType = commonType(target.basic, value.basic);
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
            before,
            value,
            operationType,
            destination,
        );
    } else {
        Operands operands;
        operands.left = reading.settled(castTo(reading, before, operationType));
        operands.right = reading.settled(castTo(reading, value, operationType));
        writeArithmetic(reading, operator, operands, destination);
    }
    if (!isSameSize)
        writeNarrowed(reading, operationType, target);
    reading.addAssignment;
    return result;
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


// Writes a shift of the value `target` by `count`, at the size of `type`.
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


// Which value `++` or `--` gives.
package enum Kept {
    newValue,
    oldValue,
}


package Value step(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Kept kept,
) {
    import snakebite.frontends.rules.floating:
        floatingAssignment, floatingConstant;

    if (isLengthOfArray(reading, reading.firstChild(node)))
        return lengthStep(reading, node, kept);
    const target = numberTargetOf(reading, reading.firstChild(node));
    if (reading.isInvalid)
        return Value.init;
    if (target.basic == BasicType.bool_)
        return reading.invalid;

    const result = kept == Kept.oldValue ? reading.owned(target) : target;
    if (!target.isNumber) {
        const step = Value.ofConstant(/*constant*/ 1, BasicType.long_);
        movedTarget(reading, node, target, step);
        return result;
    }
    if (target.isFloating) {
        const one =
            floatingConstant(*reading.elaboration, /*value*/ 1, target.type);
        const operator = reading.node(node).operator;
        floatingAssignment(
            reading,
            operator,
            target,
            target,
            one,
            /*isStored*/ false,
        );
        reading.addAssignment;
        return result;
    }
    const one = Value.ofConstant(/*constant*/ 1, target.basic);
    writeArithmetic(
        reading,
        reading.node(node).operator,
        Operands(target, one),
        destinationOf(target),
    );
    reading.addAssignment;
    return result;
}
