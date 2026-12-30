module snakebite.frontends.rules.assignments;


private:


import snakebite.backends.bytecode.guarded: Guard;
import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.arrays: IsInitial, valueFor;
import snakebite.frontends.rules.expressions:
    anyOperand, castTo, converted, lastNumber, lastOperand, valueOperand;
import snakebite.frontends.rules.lengths:
    isLengthOfArray, lengthAssignment, lengthCompound, lengthStep;
import snakebite.frontends.rules.operators:
    countAs, isBitwise, isCount, isShift, Operands, shiftOf, writeArithmetic,
    writeCombination;
import snakebite.frontends.rules.pointers: isPointer, moved;
import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.reading:
    Code, CodeTurn, placeAt, unplaced, Wanted;
import snakebite.frontends.rules.types: commonType, factsOf, promoted;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Addressable, Assignment, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    AssignParts, BasicType, Node, OperandParts, Operator, Qualifiers;
import snakebite.language.operators.integral: CompoundRule;
import std.typecons: nullable, Nullable;


// The variable or the element that an assignment to the expression at `node`
// changes, or no value when D refuses the assignment. `assigned` is the value
// that the target gets, or none for an operator that changes the target.
// `isFirst` says that it gives a field its first value.
package Value targetOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex assigned = NodeIndex.init,
    in bool isFirst = false,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.lifetimes:
        hasGeneratedAssign, isCopied, isDestroyed;
    import snakebite.frontends.rules.mixins: readPart;
    import std.conv: text;

    const item = reading.node(node);
    final switch (item.kind) with (Node.Kind) {
        case mixedPart:
            return readPart!targetOf(
                reading,
                node,
                /*invalid*/ Value.init,
                assigned,
                isFirst,
            );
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
            const target = targetOf(reading, operand, assigned, isFirst);
            if (reading.isInvalid)
                return Value.init;
            if (target.basic == target.basic.promoted)
                return target;
            break;
        }
        case integer, boolean, comma, andAnd, orOr, not, postfixStep, super_,
                new_, typeid_:
            break;
        case name, lateName, slot, dot, moduleScope, index, slice, instance,
                call, null_, floating_, string_, dollar, functionLiteral,
                missing, addressOf, dereference, arrayLiteral, is_, traits,
                fileName, lineNumber, basicType, obsoleteType, namedArgument,
                qualified, pointer, functionType, parameterType, typeof_,
                vector: {
            reading.target = node;
            reading.assigned = assigned;
            const target = valueOperand(reading, node);
            if (reading.isInvalid)
                return Value.init;
            // D permits one to each element of an array that has no address.
            const canBeOther = canCallOrChangeMore(item)
                || reading.elaboration.kindOf(target.type)
                    == TypeTable.Kind.staticArray;
            // D gives a struct with a destructor, a postblit or a field with
            // `opAssign` the function `opAssign`, and calls it on any value.
            // When a postblit-only struct gets an rvalue, dmd blits instead
            // (`hasBlitAssign` in `clone.d` and `opOverloadAssign` in
            // `opover.d`).
            const isBlitForRvalue = isCopied(reading, target.type)
                && !isDestroyed(reading, target.type)
                && !isAssignedLvalue(reading, assigned);
            const isNew = !target.isShared && !canBeOther && !assigned.isNone
                && hasGeneratedAssign(reading, target.type) && !isBlitForRvalue;
            if (isNew)
                return targetOfNew(reading, target, node);
            if (canBeOther && !target.hasAddress)
                reading.notImplemented(
                    node,
                    "an assignment to a member or to elements",
                );
            if (target.isAddressUnknown)
                reading.notImplemented(
                    node,
                    "an assignment to an expression that is no variable",
                );
            if (isFirst)
                return target;
            if (!canChange(reading, target.type, node))
                break;
            if (target.isAddressUnknown)
                reading.notImplemented(node, "an assignment to this place");
            if (!target.hasAddress)
                break;
            return target;
        }
        case parameter, absent, break_, continue_, breakTo, continueTo, goto_,
                gotoDefault, variable, uninitialized, compound, if_, while_,
                do_, for_, switch_, finalSwitch, case_, caseRange, default_,
                gotoCase, label, foreach_, return_, throw_, plainName, with_,
                typeKeyword, templateRecord, importedName, foreachForm,
                variableRecord, alias_, enumConstant, enumType, enumMember,
                successor, aggregate, bases, field, template_,
                templateParameter, aliasAssign, staticVariable, staticIf,
                staticForeach, staticAssert, assert_, attribute, fullImport,
                message,
                expansion, templateMixin, scopeGuard, tryFinally:
        case Node.Kind.expression:
            internalFailure(text(item.kind, " is not an expression"));
    }
    return reading.invalid;
}


private enum assignmentToValue =
    "an assignment to an expression that is no variable";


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
    auto target = reading.settled(kept(reading, value, node));
    target.addressable = Addressable.yes;
    return target;
}


// Whether `assigned` is an lvalue, so a postblit-only struct calls its
// generated `opAssign` rather than blitting.
private bool isAssignedLvalue(Reading)(
    ref Reading reading,
    in NodeIndex assigned,
) {
    import snakebite.frontends.rules.checking: checkingOf;

    if (assigned.isNone)
        return false;
    // `auto`: the rules change it.
    auto checking = checkingOf(*reading.elaboration, reading.source);
    checking.dollar = reading.dollar;
    const rhs = valueOperand(checking, assigned);
    return !checking.isInvalid && rhs.hasAddress;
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
        || item.isIdentifier;
}


// As `targetOf`, for an operator on integers and pointers.
private Value numberTargetOf(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.constructors: canSetFirst;

    const isFirst = canSetFirst(reading, node);
    const target =
        targetOf(reading, node, /*assigned*/ NodeIndex.init, isFirst);
    if (!reading.isInvalid && !target.isNumber && !isPointer(reading, target))
        reading.notImplemented(
            node,
            "an assignment with an operator to a value that is no number",
        );
    // D permits one only through an atomic operation.
    if (target.type.qualifiers & Qualifiers.shared_)
        return reading.invalid;
    return target;
}


// An operator changes `target`, the value of the expression at `node`. For D,
// the first change of a field in a constructor gives the field its first value,
// also when it reads the field: only a later one needs a type that can change.
private void changeNumber(Reading)(
    ref Reading reading,
    in Value target,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.constructors: setsFirst;

    if (reading.isInvalid || !reading.isOfConstructor)
        return;
    if (!setsFirst(reading, node) && !canChange(reading, target.type, node))
        reading.invalid;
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


package Value assignment(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Kept kept,
) {
    import snakebite.frontends.rules.arrays:
        ArrayTarget, hasStructs, isForEachElement, storeArray;
    import snakebite.frontends.rules.constructors: canSetFirst, setsFirst;
    import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
    import snakebite.frontends.rules.lifetimes:
        construct, hasLifetime, replace;
    import snakebite.frontends.rules.returns: builtAt;
    const parts = reading.parts!AssignParts(node);
    if (isLengthOfArray(reading, parts.target))
        return lengthAssignment(reading, node);
    const isFirst = canSetFirst(reading, parts.target);
    if (!isFirst) {
        const called = assignCall(reading, node, parts, kept);
        if (!called.isNull)
            return called.get;
    }
    // A function can take the value, so the target depends on it.
    Value targetFor(ref Reading reading, in NodeIndex targetNode) {
        return targetOf(reading, targetNode, parts.value);
    }
    // `auto`: it gets the target.
    auto timed = isFirst
        ? startFirst(reading, node, kept)
        : startTarget!targetFor(reading, node, kept);
    if (reading.isInvalid)
        return Value.init;
    if (isFirst)
        reading.wanted = Wanted(Wanted.Taker.field, timed.target.place);
    const isInitial = isFirst ? IsInitial.yes : IsInitial.no;
    const value = timed.finish(
        reading,
        valueFor(reading, parts.value, timed.target.type, isInitial),
    );
    // dmd reads the new value before it asks whether the field has one.
    if (setsFirst(reading, parts.target) != isFirst && !reading.isInvalid)
        reading.notImplemented(
            node,
            "an assignment in the value of a field of a constructor",
        );
    if (reading.isInvalid)
        return Value.init;
    const target = timed.target;
    const isArray = Reading.hasCode && !target.type.isBasic
        && reading.elaboration.kindOf(target.type)
            == TypeTable.Kind.staticArray;
    const isCopy = isArray
        && !isForEachElement(reading, parts.value, target.type)
        && !hasLifetime(reading, target.type);
    // This frontend does not know what else has the array then.
    const isUnknown = isFirst && isCopy && (value.isResult
        || hasStructs(reading.elaboration.types, target.type));
    if (isUnknown)
        stopNext(reading, node, StoppedOperation.sharedArray);
    // One value for each element changes the array that is there.
    if (isFirst && (isUnknown || !isCopy))
        construct(
            reading,
            builtAt(reading, value, target.place),
            target.place,
            node,
        );
    else if (isCopy)
        storeArray(
            reading,
            value,
            parts.value,
            ArrayTarget(target.place, parts.target),
        );
    else {
        reading.guardWhole(target);
        replace(reading, target, value, node);
    }
    reading.addAssignment;
    timed.runAgain(reading, kept);
    if (kept == Kept.newValue
            && isForEachElement(reading, parts.value, timed.target.type))
        reading.notImplemented(
            node,
            "the value of an assignment to each element",
        );
    // Not `auto`, which is `const` here: it gets what D knows of the
    // assignment.
    Value result = timed.target;
    result.range = value.range;
    result.assignment = Assignment.itself;
    return result;
}


// The value of `a = b` at `node` when it calls a user-defined `opAssign` of
// `a`, or null when it is a built-in assignment (`visit(AssignExp)` in
// `expressionsem.d` and `opOverloadAssign` in `opover.d` of dmd).
private Nullable!Value assignCall(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in AssignParts parts,
    in Kept kept,
) {
    import snakebite.frontends.rules.aggregates:
        hasIdentityOpAssign, memberOf;
    import snakebite.frontends.rules.checking: checkingOf;
    import snakebite.frontends.rules.meanings: Meaning;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;
    import snakebite.frontends.rules.typetable:
        hasMembers, isClassOrInterface;
    import snakebite.frontends.syntax.identifiers: Identifiers;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const targetType = assignmentTargetType(reading, parts.target, parts.value);
    if (targetType.isNull)
        return Nullable!Value.init;
    // D does not unwrap an enum for `opAssign`.
    const type = targetType.get;
    const kind = elaboration.kindOf(type);
    if (!kind.hasMembers)
        return Nullable!Value.init;
    const member = memberOf(
        *elaboration,
        type,
        Identifiers.WellKnown.opAssign_,
        reading.source,
        node,
    );
    if (member == Meaning.invalid)
        return Nullable!Value(reading.invalid);
    if (!member.isSymbol && !member.isFunction)
        return Nullable!Value.init;

    const isClass = kind.isClassOrInterface;
    if (isClass || !hasIdentityOpAssign(*elaboration, type)) {
        // `auto`: the rules change it.
        auto checking = checkingOf(*elaboration, reading.source);
        checking.dollar = reading.dollar;
        const rhs = valueOperand(checking, parts.value);
        if (!checking.isInvalid) {
            const isBuiltIn = isClass
                ? conversionOf(*elaboration, rhs.type, type) != Match.none
                : elaboration.valuesOf(rhs.type).unqualified
                    == type.unqualified;
            if (isBuiltIn)
                return Nullable!Value.init;
        }
    }
    return Nullable!Value(callAssignOperator(
        reading,
        node,
        parts,
        member,
        kept,
        /*unwrapEnum*/ false,
        /*assigned*/ parts.value,
    ));
}


// `=` keeps an enum receiver whereas `op=` unwraps it, and `kept` decides
// whether the call result stays until the end of the full expression.
private Value callAssignOperator(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in AssignParts parts,
    in imported!"snakebite.frontends.rules.meanings".Meaning member,
    in Kept kept,
    in bool unwrapEnum,
    in NodeIndex assigned,
    in imported!"snakebite.frontends.rules.meanings".Meaning[]
        templateArguments = null,
) {
    import snakebite.frontends.rules.calls: operatorCall;
    import snakebite.frontends.rules.elaboration: CallArgument;
    import snakebite.frontends.rules.lifetimes: keepForEnd = kept;

    const start = reading.mark;
    reading.target = parts.target;
    reading.assigned = assigned;
    const value = valueOperand(reading, parts.target);
    if (reading.isInvalid)
        return Value.init;
    const target = unwrapEnum ? reading.withoutEnum(value) : value;
    const receiver = reading.settled(target);
    const arguments = [parts.value];
    const result = operatorCall(
        reading,
        node,
        member,
        CallArgument(receiver, parts.target),
        start,
        arguments,
        templateArguments,
    );
    return kept == Kept.none ? keepForEnd(reading, result, node) : result;
}


// As `assignment`, when something uses the result. D gives an assignment of one
// value to each element of a static array the type of a slice.
package Value usedAssignment(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    return assignment(reading, node, Kept.newValue);
}


// The target of the assignment at `node`, which gives a field of `this` or a
// part of one its first value. D makes a new struct or array there.
private TimedTarget startFirst(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Kept kept,
) {
    import snakebite.frontends.rules.order: isOrderSeen;

    const parts = reading.parts!AssignParts(node);
    const start = reading.mark;
    const target =
        targetOf(reading, parts.target, parts.value, /*isFirst*/ true);
    if (reading.isInvalid)
        return TimedTarget.init;
    const code = reading.codeSince(start);
    if (code.first == code.end
            || !isOrderSeen(reading, parts.target, parts.value))
        return TimedTarget(target, code);
    const kind = reading.elaboration.kindOf(target.type);
    if (kind.isAggregate || kind == TypeTable.Kind.staticArray)
        reading.notImplemented(
            node,
            "a first value for a part of a field that has an index",
        );
    return timedTarget(reading, node, target, start, kept);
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
    private void runAgain(Reading)(ref Reading reading, in Kept kept) const {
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
    const parts = reading.parts!AssignParts(node);
    const start = reading.mark;
    const target = read(reading, parts.target);
    return reading.isInvalid
        ? TimedTarget.init
        : timedTarget(reading, node, target, start, kept);
}


// `value`, whose code came since `start`, as the target of the assignment at
// `node`.
private TimedTarget timedTarget(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value value,
    in Reading.Mark start,
    in Kept kept,
) {
    import snakebite.frontends.rules.lifetimes: hasGeneratedAssign;
    import snakebite.frontends.rules.order:
        isOrderSeen, placedBefore, withOwnAddress;

    const parts = reading.parts!AssignParts(node);
    // Such an assignment is a call of a function of the target, which returns
    // the target: the program finds it one time, before the value.
    if (hasGeneratedAssign(reading, value.type)) {
        const once = Code(CodeWriter.Part.init, /*runsOnce*/ true);
        return TimedTarget(placedBefore(reading, value, parts.value), once);
    }
    // `auto`: it can get an address of its own.
    auto target = reading.settled(value);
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
    import snakebite.frontends.rules.appends: appendAssignment;
    import snakebite.frontends.rules.floating: floatingAssignment;
    import snakebite.frontends.rules.order:
        canAssign, readsTargetFirst, withOwnPlace;

    const operator = reading.node(node).operator;
    const parts = reading.parts!AssignParts(node);
    const called = compoundCall(reading, node, parts, kept);
    if (!called.isNull)
        return called.get;
    if (operator == Operator.concatenate)
        return appendAssignment(reading, node);
    if (isLengthOfArray(reading, parts.target))
        return lengthCompound(reading, node);
    // `auto`: it gets the target.
    auto timed = startTarget!numberTargetOf(reading, node, kept);
    if (reading.isInvalid)
        return Value.init;
    if (!timed.target.isNumber) {
        const index = timed.finish(reading, lastOperand(reading, parts.value));
        changeNumber(reading, timed.target, parts.target);
        const target = movedTarget(reading, node, timed.target, index);
        timed.runAgain(reading, kept);
        return target;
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
    // dmd reads the operand before it asks whether the field has a value.
    changeNumber(reading, timed.target, parts.target);
    if (reading.isInvalid)
        return Value.init;
    const isStored = reading.hasStackStoreSince(beforeOperand);
    // `auto`: it can get a copy of the target.
    auto before = timed.target;
    const written = timed.target;
    const isReadFirst = canChange
        && readsTargetFirst(operator, type.basicOfValues, operand.basic);
    // `auto`: the code of the target can move.
    auto late = timed;
    if (isReadFirst) {
        // The code of the target is before the one of the operand here. What
        // follows is the rest of it.
        const operandCode = reading.codeSince(beforeOperand);
        timed = TimedTarget(withOwnPlace(reading, written));
        before = reading.owned(timed.target);
        reading.exchange(operandCode.first, operandCode.end);
    }
    // `auto`: it can get a place.
    auto value = timed.finish(reading, operand);
    const target = timed.target;
    if (!isReadFirst)
        late = timed;
    // The value of the assignment is at the place that the code of the target
    // finds again.
    const result = isReadFirst ? written : target;
    if (target.isRealFloating || value.isRealFloating) {
        floatingAssignment(
            reading,
            operator,
            target,
            before,
            value,
            isStored,
        );
        if (reading.isInvalid)
            return Value.init;
        reading.addAssignment;
        late.runAgain(reading, kept);
        return result;
    }

    const operationType = commonType(target.basic, value.basic);
    const rule = differentRule(operator, target, value, operationType);
    if (!rule.isNull)
        value = reading.settled(value);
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
    if (!rule.isNull) {
        const source = Guard.Operand(
            value.isConstant,
            value.isConstant ? value.constant : value.place,
        );
        reading.guardCompound(start, rule.get, target.place, source);
    }
    reading.addAssignment;
    late.runAgain(reading, kept);
    return result;
}


// The value of `a op= b` at `node` when it calls a member of `a`, or null
// when it is a built-in assignment. The type of `a` selects the path before
// the built-in rules choose the order in which the operands run.
private Nullable!Value compoundCall(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in AssignParts parts,
    in Kept kept,
) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.operators: spelling;
    import snakebite.frontends.rules.strings: textMeaning;
    import snakebite.frontends.rules.typetable: hasMembers;
    import snakebite.frontends.syntax.identifiers: Identifiers;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const targetType = assignmentTargetType(reading, parts.target);
    if (targetType.isNull)
        return Nullable!Value.init;
    const type = elaboration.valuesOf(targetType.get);
    if (!elaboration.kindOf(type).hasMembers)
        return Nullable!Value.init;
    const member = memberOf(
        *elaboration,
        type,
        Identifiers.WellKnown.opOpAssign_,
        reading.source,
        node,
    );
    if (!member.isSymbol && !member.isFunction)
        return Nullable!Value.init;
    if (!member.isSymbol)
        return Nullable!Value(reading.invalid);

    const operator = reading.node(node).operator;
    const templateArguments = [textMeaning(*elaboration, operator.spelling)];
    return Nullable!Value(callAssignOperator(
        reading,
        node,
        parts,
        member,
        kept,
        /*unwrapEnum*/ true,
        /*assigned*/ NodeIndex.init,
        templateArguments,
    ));
}


// The type of the target before any of its code is written.
package Nullable!Type assignmentTargetType(Reading)(
    ref Reading reading,
    in NodeIndex target,
    in NodeIndex assigned = NodeIndex.init,
) {
    import snakebite.frontends.rules.checking: checkingOf;
    import snakebite.frontends.rules.order: partType;

    const stored = partType(reading, target);
    if (!stored.isNull)
        return stored;
    // `auto`: the rules change it.
    auto checking = checkingOf(*reading.elaboration, reading.source);
    checking.dollar = reading.dollar;
    checking.target = target;
    checking.assigned = assigned;
    const value = valueOperand(checking, target);
    return checking.isInvalid ? Nullable!Type.init : Nullable!Type(value.type);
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


// Writes the shift of the value `target` by `count` of a compound assignment,
// at the size of `type`.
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
    import snakebite.frontends.rules.floating:
        computedIn, floatingAssignment, floatingConstant;

    const operand = reading.firstChild(node);
    if (isLengthOfArray(reading, operand))
        return lengthStep(reading, node, kept);
    const start = reading.mark;
    const target = reading.settled(numberTargetOf(reading, operand));
    changeNumber(reading, target, operand);
    if (reading.isInvalid)
        return Value.init;
    if (target.basic == BasicType.bool_)
        return reading.invalid;
    // `auto`: finding it again changes its code.
    auto timed = TimedTarget(target, reading.codeSince(start));

    const result = kept == Kept.oldValue ? reading.owned(target) : target;
    if (!target.isNumber) {
        const step = Value.ofConstant(/*constant*/ 1, BasicType.long_);
        movedTarget(reading, node, target, step);
        timed.runAgain(reading, kept);
        return result;
    }
    if (target.isRealFloating) {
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
        if (kept != Kept.oldValue)
            return result;
        // Not `auto`, which is `const` here: the rules say how native code has
        // it.
        Value old = result;
        old.computed = computedIn(target.basic);
        return old;
    }
    const one = Value.ofConstant(/*constant*/ 1, target.basic);
    writeArithmetic(
        reading,
        reading.node(node).operator,
        Operands(target, one),
        destinationOf(target),
    );
    reading.addAssignment;
    timed.runAgain(reading, kept);
    return result;
}
