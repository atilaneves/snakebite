module snakebite.frontends.rules.discards;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.assignments: Kept, step;
import snakebite.frontends.rules.conditions:
    assignmentOfChoice, branchOn, branchOnLeft, checkCondition,
    commonOfConditionalArms, Condition, decidingValueOf, joined, logicalStart,
    stopAtAssignmentOfTwoTypes, unreachableLogical;
import snakebite.frontends.rules.expressions:
    assigned, assignmentAfterCast, castOfOther, castTo, expression;
import snakebite.frontends.rules.operators: operatorOnOther;
import snakebite.frontends.rules.pointers: makeCondition;
import snakebite.frontends.rules.reading: callWithNoEffect;
import snakebite.frontends.rules.statements: qualifiersOfInferred;
import snakebite.frontends.rules.typeconversions: castForm, CastForm;
import snakebite.frontends.rules.types: promoted;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: Truth, truthOf, Unused, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, CastParts, ConditionalParts, isIntegerOrVoid, Node,
    OperandParts, Operator;


// What D says of an expression whose value nothing uses.
package enum Use {
    // It changes something itself: an assignment or a call.
    effect,
    // It is a call that dmd can take for one that changes nothing.
    call,
    // It is permitted.
    accepted,
    // It is permitted, also after a cast to another type: see
    // `Unused.ofComma`.
    acceptedInCast,
    // It does nothing, which is an error.
    useless,
}


// An expression whose value nothing uses.
package struct Discarded {
    // Only the value of a constant can be used.
    package Value value;
    package Use use;
}


// Reads the expression at `node`, whose value nothing uses.
package Discarded discarded(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.checking:
        stopAtTemplate, stopAtTemplateIn;
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.lifetimes: kept;
    import snakebite.frontends.rules.mixins: readPart;
    import std.conv: text;

    // Reads the expression as one whose value something uses.
    Discarded dropped(in Use use) {
        const value = expression(reading, node);
        reading.drop(kept(reading, value, node));
        return Discarded(value.withNoUse, use);
    }

    const item = reading.node(node);
    final switch (item.kind) with (Node.Kind) {
        case mixedPart:
            return readPart!discarded(reading, node, Discarded.init);
        case assign: {
            const value = assigned(reading, node, Kept.none);
            reading.drop(value);
            // `a.length = 0` is `a = a[0 .. 0], 0` for dmd.
            const isZero = value.truth != Truth.unknown;
            const use = isZero ? Use.accepted : Use.effect;
            return Discarded(value.withNoUse, use);
        }
        case new_, assert_:
            return dropped(Use.effect);
        case call, name, lateName, slot, dot, moduleScope, instance:
            return discardedValue(reading, node);
        case prefixStep, postfixStep: {
            const value = step(reading, node, Kept.none);
            reading.drop(value);
            // `a.length++` is `old = a.length, a.length = old + 1, old`.
            const isVariable = value.unused == Unused.ofTemporary;
            const use = isVariable ? Use.accepted : Use.effect;
            return Discarded(value.withNoUse, use);
        }
        case comma:
            return discardedComma(reading, node);
        case andAnd, orOr, conditional: {
            const result = item.kind == conditional
                ? discardedConditional(reading, node)
                : discardedLogical(reading, node);
            stopAtTemplateIn(reading, node);
            return result;
        }
        case cast_: {
            const parts = reading.parts!CastParts(node);
            if (!qualifiersOfInferred(reading.source, parts.type).isNull)
                reading.notImplemented(node, "a cast whose value is not used");
            const type =
                typeAt(*reading.elaboration, reading.source, parts.type);
            if (type.isNull) {
                reading.invalid;
                return Discarded.init;
            }
            const start = reading.mark;
            const operand = discarded(reading, parts.operand);
            if (type.get.isAny(BasicType.void_)) {
                // With no code, a null pointer does not end the program.
                if (!reading.isInvalid && !reading.assignsOrCallsSince(start))
                    reading.discardSince(start);
                stopAtTemplate(reading, parts.operand);
                return Discarded(Value.init, Use.accepted);
            }
            if (!isIntegerOrVoid(operand.value)
                    || !type.get.basicOfValues.isIntegerOrVoid)
                reading.notImplemented(node, castOfOther);
            return discardedCast(reading, operand, type.get);
        }
        case unary: {
            if (item.operator != Operator.plus)
                return dropped(Use.useless);
            const operand = discarded(reading, reading.firstChild(node));
            if (!isIntegerOrVoid(operand.value))
                reading.notImplemented(node, operatorOnOther);
            const basic = operand.value.basic;
            const promotedType = basic.promoted;
            const type = basic == promotedType
                ? operand.value.type
                : Type(promotedType);
            return discardedCast(reading, operand, type);
        }
        case index, slice:
            return discardedBracket(reading, node);
        case integer, boolean, binary, not:
        case null_, floating_, string_, dollar, functionLiteral, missing,
                addressOf, dereference, arrayLiteral, is_, traits,
                namedArgument, basicType, obsoleteType, qualified, pointer,
                functionType, parameterType, typeof_, vector, super_, typeid_,
                fileName, lineNumber:
            return dropped(Use.useless);
        case parameter, absent, break_, continue_, breakTo, continueTo, goto_,
                gotoDefault, variable, uninitialized, compound, if_, while_,
                do_, for_, switch_, finalSwitch, case_, caseRange, default_,
                gotoCase, label, foreach_, return_, throw_, plainName, with_,
                typeKeyword, templateRecord, importedName, foreachForm,
                variableRecord, alias_, enumConstant, enumType, enumMember,
                successor, aggregate, bases, field, template_,
                templateParameter, aliasAssign, staticVariable, staticIf,
                staticForeach, staticAssert, attribute, fullImport,
                message,
                expansion, templateMixin, scopeGuard, tryFinally:
        case Node.Kind.expression:
            internalFailure(text(item.kind, " is not an expression"));
    }
}


// When `a` is a sequence of parameters, `a[b]` is a variable that dmd made.
private Discarded discardedBracket(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.lifetimes: kept;

    const start = reading.mark;
    const value = expression(reading, node);
    if (value.unused == Unused.ofCall)
        return discardedCallResult(reading, node, value, start);
    const isVariable = value.unused == Unused.ofTemporary;
    reading.drop(kept(reading, value, node));
    const use = isVariable ? Use.accepted : Use.useless;
    return Discarded(value.withNoUse, use);
}


// As `discarded`, for a name, or an expression that has one. A name can be a
// call of a function, and a call the literal of a struct.
private Discarded discardedValue(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const start = reading.mark;
    const value = expression(reading, node);
    return discardedCallResult(reading, node, value, start);
}


// What D permits when nothing uses `value`, which is or can be from a call.
private Discarded discardedCallResult(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value value,
    in Reading.Mark start,
) {
    import snakebite.frontends.rules.attributes: checkAttributesOfType;
    import snakebite.frontends.rules.lifetimes: isDestroyed, kept;

    if (reading.isInvalid)
        return Discarded.init;
    const unused = value.withNoUse;
    const isNew = !value.isShared && value.isUsable;
    // dmd gives a new value with a destructor a variable, and that has an
    // effect.
    const isVariable = isNew && isDestroyed(reading, value.type);
    // Such as `@mustuse`.
    checkAttributesOfType(
        *reading.elaboration,
        reading.source,
        node,
        value.type,
    );
    reading.drop(kept(reading, value, node));
    if (isVariable)
        return Discarded(unused, Use.effect);
    // A part of a value and a literal have none, whatever the code for them
    // does.
    const isPart = value.isShared && !value.isOfCall;
    final switch (value.unused) with (Unused) {
        case ofProperty:
            return Discarded(unused, Use.useless);
        case ofTemporary:
            return Discarded(unused, Use.accepted);
        case ofComma:
            return Discarded(unused, Use.acceptedInCast);
        case refused, ofCall:
            break;
    }
    if (isPart || value.isLiteral)
        return Discarded(unused, Use.useless);
    if (reading.isPureCall(node))
        return Discarded(unused, Use.call);
    const hasEffect = reading.hasEffectSince(start);
    return Discarded(unused, hasEffect ? Use.effect : Use.useless);
}


private bool isIntegerOrVoid(in Value value) @safe @nogc nothrow pure {
    return value.basic.isIntegerOrVoid;
}


// The result of `operand` after a cast to `type`, which is not `void`.
private imported!"snakebite.frontends.rules.discards".Discarded
discardedCast(Reading)(
    ref Reading reading,
    in ref imported!"snakebite.frontends.rules.discards".Discarded operand,
    in imported!"snakebite.frontends.rules.typetable".Type type,
) {
    if (operand.value.basic == BasicType.void_)
        reading.invalid;
    // `auto`: a cast can add types to the type table.
    auto elaboration = reading.elaboration;
    const isImplicit = false;
    const form = castForm(*elaboration, operand.value.type, type, isImplicit);
    // `auto`: it gets the assignment fact for the converted type.
    auto value = valueOfDiscardedCast(reading, operand.value, type);
    value.assignment = assignmentAfterCast(*elaboration, operand.value, form);
    return Discarded(value, useAfterCast(operand.use, form));
}


private imported!"snakebite.frontends.rules.value".Value
valueOfDiscardedCast(Reading)(
    ref Reading reading,
    in ref imported!"snakebite.frontends.rules.value".Value value,
    in imported!"snakebite.frontends.rules.typetable".Type type,
) {
    if (value.type == type)
        return value;
    const basic = type.basicOfValues;
    const keepsFacts = value.basic == basic || value.isConstant
        || value.isUnreachable;
    const converted = keepsFacts
        ? castTo(reading, value, basic)
        : Value.unusedOf(basic);
    return converted.reinterpreted(type);
}


private imported!"snakebite.frontends.rules.discards".Use useAfterCast(
    in imported!"snakebite.frontends.rules.discards".Use use,
    in imported!"snakebite.frontends.rules.typeconversions".CastForm form,
) @safe @nogc nothrow pure {
    final switch (form) with (CastForm) {
        case unchanged:
            return use;
        case generatedComma:
            return Use.acceptedInCast;
        case removedWhenFolded, retained:
            return use == Use.acceptedInCast ? use : Use.useless;
    }
}


private Discarded discardedComma(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const start = reading.mark;
    // `auto`: a loop goes over it.
    auto chain = reading.leftChain(node);
    // `auto`: each operand takes the place of the one before it.
    auto last = discarded(reading, chain.operand);
    foreach (each; chain) {
        if (last.use == Use.useless)
            reading.invalid;
        // dmd drops a left operand with no side effect, and then the right
        // one is all of the expression. If not, a right operand with no side
        // effect gets no code. A division is no side effect, also when it
        // fails.
        const hasLeft = reading.hasEffectSince(start);
        if (!hasLeft)
            reading.discardSince(start);
        const rightStart = reading.mark;
        last = discarded(reading, reading.parts!OperandParts(each).right);
        if (hasLeft && !reading.hasEffectSince(rightStart))
            reading.discardSince(rightStart);
    }
    const use = last.use == Use.useless ? Use.useless : Use.accepted;
    return Discarded(last.value, use);
}


private Discarded discardedLogical(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.constructors: joinRight;

    scope conditional = reading.startConditional;
    const deciding = decidingValueOf(reading.node(node).kind);
    const rightNode = reading.parts!OperandParts(node).right;

    const start = logicalStart(reading);
    CodeWriter.PendingJumps end;
    const left = branchOnLeft(reading, node, end);
    if (!left.unreachableType.isNull)
        return Discarded(
            unreachableLogical(reading, left, rightNode),
            Use.effect,
        );
    const isRead = left.truth != truthOf(deciding);
    const before = reading.fieldsSet;
    Discarded right;
    if (!isRead)
        reading.readDropped({ right = discarded(reading, rightNode); });
    else
        right = discarded(reading, rightNode);
    joinRight(reading, before, isRead);
    checkCondition(reading, right.value, rightNode);
    if (reading.isInvalid)
        return Discarded.init;
    const use = right.use == Use.useless ? Use.useless : Use.accepted;
    if (right.value.basic == BasicType.void_) {
        reading.resolveHere(end);
        return Discarded(Value.init, use);
    }
    // `auto`: D checks the condition although nothing uses its truth.
    auto conditionValue = right.value.withoutStorage;
    makeCondition(reading, conditionValue, rightNode);
    if (reading.isInvalid)
        return Discarded.init;

    const condition = joined(
        reading,
        start,
        left,
        Condition.of(right.value),
        deciding,
        end,
    );
    reading.resolveHere(end);
    if (!condition.unreachableType.isNull)
        return Discarded(Value.unreachable(condition.unreachableType.get), use);
    const value = condition.isConstant
        ? Value.ofConstant(condition.truth == Truth.alwaysTrue, BasicType.bool_)
        : Value.unusedOf(BasicType.bool_).withTruth(condition.truth);
    return Discarded(value, use);
}


private imported!"snakebite.frontends.rules.discards".Discarded
discardedConditional(Reading)(
    ref Reading reading,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
) {
    import snakebite.frontends.rules.constructors: joinPaths;

    scope conditional = reading.startConditional;
    const parts = reading.parts!ConditionalParts(node);

    const start = reading.mark;
    CodeWriter.PendingJumps toSecond;
    const truth = branchOn(
        reading,
        parts.condition,
        /*jumpWhen*/ false,
        toSecond,
    ).truth;
    // Reads the arm at `arm`, which D chooses when the condition is `chosen`.
    Discarded readArm(in NodeIndex arm, in Truth chosen) {
        Discarded result;
        if (truth == Truth.unknown || truth == chosen)
            result = discarded(reading, arm);
        else
            reading.readDropped({ result = discarded(reading, arm); });
        return result;
    }
    if (truth != Truth.unknown) {
        // dmd drops the condition, also when it has effects.
        reading.discardSince(start);
        toSecond = CodeWriter.PendingJumps.init;
    }
    const beforeArms = reading.fieldsSet;
    const first = readArm(parts.first, Truth.alwaysTrue);
    CodeWriter.PendingJumps end;
    if (truth == Truth.unknown)
        reading.addPending(end, reading.jump);
    reading.resolveHere(toSecond);
    const setInFirst = reading.fieldsSet;
    reading.fieldsSet = beforeArms;
    const second = readArm(parts.second, Truth.alwaysFalse);
    joinPaths(reading, setInFirst);
    reading.resolveHere(end);

    const hasStoppedArm = first.value.isUnreachable || second.value.isUnreachable;
    if (!hasStoppedArm && (!first.value.isIntegerOrVoid
            || !second.value.isIntegerOrVoid))
        reading.notImplemented(
            node,
            "a `?:` with an arm that is not an integer",
        );
    if (!hasStoppedArm)
        stopAtAssignmentOfTwoTypes(reading, first.value, second.value, node);

    const found =
        commonOfConditionalArms(reading, first.value, second.value, node);
    if (found.isNull) {
        reading.invalid;
        return Discarded.init;
    }
    const common = found.get;
    const type = common.type;
    const canFinish = (truth != Truth.alwaysFalse && !first.value.isUnreachable)
        || (truth != Truth.alwaysTrue && !second.value.isUnreachable);
    // `auto`: the result type matters also when it has no storage.
    auto value = canFinish ? Value.init : Value.unreachable(type);
    value.type = type;
    if (type.isAny(BasicType.void_))
        return Discarded(value, Use.accepted);
    const takesSecond = truth == Truth.alwaysFalse;
    const chosen = takesSecond ? second.value : first.value;
    const other = takesSecond ? first.value : second.value;
    if (!hasStoppedArm && truth != Truth.unknown)
        value = valueOfDiscardedCast(reading, chosen, type);
    value.assignment =
        assignmentOfChoice(reading, chosen, other, common, truth);
    // `auto`: the conversion rules can add types to the type table.
    auto elaboration = reading.elaboration;
    const firstForm = common.formOfArm(*elaboration, first.value.type);
    const secondForm = common.formOfArm(*elaboration, second.value.type);
    const firstUse = useAfterCast(first.use, firstForm);
    const secondUse = useAfterCast(second.use, secondForm);
    const use = useOfArms(reading, firstUse, secondUse, node);
    return Discarded(value, use);
}


// D checks the converted arms before it discards one or finds that it stops.
private imported!"snakebite.frontends.rules.discards".Use useOfArms(Reading)(
    ref Reading reading,
    in imported!"snakebite.frontends.rules.discards".Use first,
    in imported!"snakebite.frontends.rules.discards".Use second,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
) {
    const isUseful = first == Use.effect || second == Use.effect
        || (first != Use.useless && second != Use.useless);
    if (!isUseful && (first == Use.call || second == Use.call))
        reading.notImplemented(node, callWithNoEffect);
    return isUseful ? Use.accepted : Use.useless;
}
