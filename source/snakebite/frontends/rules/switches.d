module snakebite.frontends.rules.switches;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.jumps:
    checkNoCleanup, endTarget, jumping, jumpOn, startTarget, Target;
import snakebite.frontends.rules.lifetimes: beginExpression;
import snakebite.frontends.rules.statements: ending, Flow, flowSince, statement;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.unwinding:
    ControlTransfer, endExit, Jump, leave;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, CaseRangeParts, Node, SwitchParts;
import std.typecons: nullable, Nullable;


// A `switch` whose body the rules are reading.
package struct Switch {
    // Of the value, after D promotes it. The values of the cases have it too.
    package Type type;
    package bool isFinal;
    // The first instruction after `default:`. Null when there is none yet.
    package Nullable!size_t defaultPlace;
    package CodeWriter.PendingJumps toDefault;
    // Of `goto case;`, which goes to the next case.
    package CodeWriter.PendingJumps toNext;
    package bool awaitsNext;
    // The first ones in `Elaboration.cases` and `Elaboration.caseJumps`.
    package uint firstCase;
    package uint firstJump;
    // See `Visible.lastForCase`.
    package uint lastForCase;
    package uint firstLive;
    // The one of the `switch` in `Elaboration.targets`.
    package uint target;
}


package struct Case {
    package ulong value;
    // The first instruction after it.
    package size_t place;
}


// A `goto case value;`.
package struct CaseJump {
    package ulong value;
    // The number of the `switch` whose case it goes to: the innermost one, or
    // one around that after a search for the case.
    package uint switch_;
    // The first instruction of the case. Null before that search.
    package Nullable!size_t place;
    package CodeWriter.PendingJumps jump;
}


// Reads the `switch` at `node`. A case is known only when its text is read, so
// the tests of the value come after the body.
package Flow switchStatement(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.expressions: anyOperand, castTo;
    import snakebite.frontends.rules.lifetimes: endExpression, resultAtEnd;
    import snakebite.frontends.rules.types: promoted;
    import snakebite.language.traversal.expressionend: FullExpressionEnd;

    const parts = reading.parts!SwitchParts(node);
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const start = reading.mark;
    beginExpression(reading);
    const own = anyOperand(reading, parts.condition);
    if (reading.isInvalid)
        return Flow.init;
    if (own.isFloating) {
        reading.invalid;
        return Flow.init;
    }
    if (!own.isInteger || own.type.isAny(BasicType.void_))
        reading.notImplemented(
            parts.condition,
            "a `switch` on a value that is not an integer",
        );
    const type = own.basic.promoted;
    const value = type == own.basic
        ? resultAtEnd(
            reading,
            own,
            FullExpressionEnd.Position.switchOperand,
            parts.condition,
        )
        : castTo(reading, own, type);
    // The cases have this type.
    const valueType = value.foldedType;
    const place = reading.reserveVariable(reading.factsOf(value.type));
    reading.store(value, place);
    endExpression(reading, reading.firstTemporary, node);
    // `auto`: it gets the exits of the body.
    auto result = flowSince(reading, start);

    const isFinal = reading.node(node).kind == Node.Kind.finalSwitch;
    const target = startTarget(reading, Target.Kind.switch_);
    CodeWriter.PendingJumps toTests;
    reading.addPending(toTests, reading.jump);
    const index = elaboration.switches.length;
    const numOuter = elaboration.targets[target].firstLive;
    elaboration.switches.put(Switch(
        type: valueType,
        isFinal: isFinal,
        firstCase: elaboration.cases.length,
        firstJump: elaboration.caseJumps.length,
        lastForCase: reading.visible.lastForCase,
        firstLive: numOuter,
        target: target,
    ));
    // `auto`: a `break` adds to it.
    auto flow = bodyOf(reading, parts.body_);
    if (reading.isInvalid)
        return Flow.init;
    // `auto`: it loses its jumps.
    auto switch_ = &elaboration.switches[index];
    // D refuses a `goto case;` with no case after it, and a `switch` with no
    // `default`.
    if (switch_.awaitsNext || switch_.defaultPlace.isNull != isFinal
            || (isFinal && !hasEachMember(reading, own.type, *switch_))) {
        reading.invalid;
        return Flow.init;
    }
    if (flow.possible.falls)
        breakAtEnd(reading, target);
    const outerJumps = resolveCaseJumps(reading, index);
    if (reading.isInvalid)
        return Flow.init;
    reading.resolveHere(toTests);
    // `auto`: it gets the type.
    auto stored = Value.ofStorage(place, valueType);
    writeTests(reading, stored, *switch_);
    if (isFinal)
        failSwitch(reading, node);
    else
        reading.resolve(switch_.toDefault, switch_.defaultPlace.get);
    elaboration.cases.truncate(switch_.firstCase);
    elaboration.caseJumps.truncate(switch_.firstJump);
    elaboration.switches.truncate(index);
    foreach (jump; outerJumps)
        jumpToOuterCase(reading, jump);

    flow.possible.falls = endTarget(reading, target);
    // For dmd, a `break` with a label does not end the `switch`.
    flow.assumed.falls = flow.assumed.falls || flow.assumed.breaks;
    flow.assumed.breaks = false;
    if (isFinal)
        flow.add(Flow.of(ending));
    result.follow(flow);
    return result;
}


// The body of a `switch`, which D takes for one of a loop.
private Flow bodyOf(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.jumps: statementInScope;

    scope inLoop = reading.startLoop;
    return statementInScope(reading, node);
}


// The last statement of the body goes to the end of the `switch`.
private void breakAtEnd(Reading)(ref Reading reading, in uint target) {
    // `auto`: it gets the jump.
    auto ended = &reading.elaboration.targets[target];
    reading.addPending(ended.breaks, reading.jump);
    ended.isBroken = true;
}


// Whether the `final switch` has a case for each member of the enum `type`.
// Another type has no members.
private bool hasEachMember(Reading)(
    ref Reading reading,
    in Type type,
    in Switch switch_,
) {
    import snakebite.frontends.rules.enums: hasOnly;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (elaboration.kindOf(type) != TypeTable.Kind.enum_)
        return true;
    return hasOnly(*elaboration, type, (in ulong value) {
        foreach (each; switch_.firstCase .. elaboration.cases.length)
            if (elaboration.cases[each].value == value)
                return true;
        return false;
    });
}


// Gives each `goto case value;` of the `switch` at `index` its target. D also
// takes a case that is before it in a `switch` around this one. The result has
// the jumps to such a case that have values to end or a guard to run.
private CaseJump[] resolveCaseJumps(Reading)(
    ref Reading reading,
    in uint index,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const own = elaboration.switches[index];
    CaseJump[] result;
    foreach (each; own.firstJump .. elaboration.caseJumps.length) {
        // `auto`: it loses its jump.
        auto jump = &elaboration.caseJumps[each];
        const found = jump.place.isNull
            ? findCase(reading, jump.value, index)
            : FoundCase(jump.place.get, jump.switch_).nullable;
        if (found.isNull) {
            reading.invalid;
            return null;
        }
        const target = found.get;
        const isAtTarget = jump.switch_ == target.switch_
            || reading.switchAt(target.switch_).firstLive == own.firstLive;
        if (isAtTarget)
            reading.resolve(jump.jump, target.place);
        else
            result ~= CaseJump(
                jump.value,
                target.switch_,
                Nullable!size_t(target.place),
                jump.jump,
            );
    }
    return result;
}


// The jump `jump` out of a `switch` that ended goes on to its case in a
// `switch` around that one. No path comes to the position before it.
private void jumpToOuterCase(Reading)(ref Reading reading, CaseJump jump) {
    reading.resolveHere(jump.jump);
    jump.jump = CodeWriter.PendingJumps.init;
    const number = reading.addCaseJump(jump);
    jumpOn(reading, Jump(Jump.Kind.gotoCase, number));
}


// Where a jump goes: the first instruction of the case, and the number of its
// `switch`.
private struct FoundCase {
    private size_t place;
    private uint switch_;
}


// The case with `value` of the innermost `switch` that has one, from the one
// at `index` on. For D, the values of two types are not the same.
private Nullable!FoundCase findCase(Reading)(
    ref Reading reading,
    in ulong value,
    in uint index,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const type = elaboration.switches[index].type.unqualified;
    // Not `auto`, which is `const` here: it goes to the cases of each `switch`.
    uint end = elaboration.cases.length;
    foreach_reverse (each; reading.firstSwitch .. index + 1) {
        const switch_ = elaboration.switches[each];
        if (switch_.type.unqualified == type)
            foreach (i; switch_.firstCase .. end)
                if (elaboration.cases[i].value == value)
                    return FoundCase(
                        elaboration.cases[i].place,
                        each,
                    ).nullable;
        end = switch_.firstCase;
    }
    return Nullable!FoundCase.init;
}


// Writes the jumps from the value of the `switch`, the variable `value`, to its
// cases, and one to its default.
private void writeTests(Reading)(
    ref Reading reading,
    in Value value,
    ref Switch switch_,
) {
    static if (Reading.hasCode) {
        import snakebite.backends.bytecode.vm: CompareKind, Comparison;

        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        const width = reading.factsOf(value.type).size;
        foreach (index; switch_.firstCase .. elaboration.cases.length) {
            const case_ = elaboration.cases[index];
            const wanted = Value.ofConstant(case_.value, value.basic);
            CodeWriter.PendingJumps toCase;
            reading.addPending(toCase, reading.branchOnComparison(
                Comparison.equal,
                CompareKind.unsigned,
                /*jumpWhen*/ true,
                value.place,
                reading.constantOf(wanted),
                width,
            ));
            reading.resolve(toCase, case_.place);
        }
        if (!switch_.isFinal)
            reading.addPending(switch_.toDefault, reading.jump);
    }
}


// Calls what D calls when no case of the `final switch` at `node` has the
// value.
private void failSwitch(Reading)(ref Reading reading, in NodeIndex node) {
    static if (Reading.hasCode) {
        import snakebite.backends.bytecode.vm: Arg, discardResult;
        import snakebite.language.call.druntimehook: DruntimeHook;
        import snakebite.native.value: TypeFacts;

        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        enum numArguments = 3;
        // `auto`: it gets its items.
        auto arguments = elaboration.arguments(numArguments);
        const length = reading.reserveTemporary(TypeFacts.pointer);
        reading.loadWord(
            length,
            elaboration.fileNameOf(reading.source, node).length,
        );
        const fileName = reading.reserveTemporary(TypeFacts.pointer);
        reading.loadFixedAddress(
            fileName,
            elaboration.fileNameAddress(reading.source, node),
        );
        const line = reading.reserveTemporary(TypeFacts.pointer);
        reading.loadWord(line, elaboration.lineOf(reading.source, node));
        foreach (i, place; [length, fileName, line])
            arguments[i] = Arg(place, /*offset*/ 0, size_t.sizeof);
        reading.callNative(
            elaboration.planOf(DruntimeHook.switchError),
            arguments,
            /*returnWidth*/ 0,
            discardResult,
        );
    }
}


// `case a, b:`, `case a: .. case b:` or `default:`, and the statements after
// it.
package Flow caseStatement(Reading)(ref Reading reading, in NodeIndex node) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (elaboration.switches.length == reading.firstSwitch) {
        checkNoCleanup(reading, node);
        reading.invalid;
        return Flow.init;
    }
    const index = elaboration.switches.length - 1;
    const kind = reading.node(node).kind;
    const switch_ = elaboration.switches[index];
    // D: "`switch` skips declaration of variable".
    if (reading.visible.lastForCase > switch_.lastForCase
            || (switch_.isFinal && kind != Node.Kind.case_)) {
        reading.invalid;
        return Flow.init;
    }
    if (!reading.isReached(switch_.target)
            || reading.numLives != switch_.firstLive)
        reading.notImplemented(
            node,
            "a case that another statement of the `switch` is around",
        );
    foreach (each; switch_.target + 1 .. elaboration.targets.length)
        if (elaboration.targets[each].kind != Target.Kind.loop)
            reading.notImplemented(node, "a case in a loop at compile time");
    const place = reading.targetHere;
    reading.addLabel;
    // `auto`: a loop goes over it.
    auto children = reading.children(node);
    // `auto`: as `children`.
    auto body_ = children.front;
    if (kind == Node.Kind.default_) {
        if (!switch_.defaultPlace.isNull) {
            reading.invalid;
            return Flow.init;
        }
        elaboration.switches[index].defaultPlace = place;
    } else if (kind == Node.Kind.caseRange) {
        const parts = reading.parts!CaseRangeParts(node);
        addRange(reading, parts, switch_, place);
        body_ = parts.body_;
    } else
        for (; !children.empty; children.popFront) {
            body_ = children.front;
            if (reading.node(body_).kind != Node.Kind.compound)
                addCase(reading, valueAt(reading, body_, switch_), place);
        }
    if (reading.isInvalid)
        return Flow.init;
    if (kind != Node.Kind.default_) {
        // `auto`: it loses its jumps.
        auto changed = &elaboration.switches[index];
        reading.resolve(changed.toNext, place);
        changed.awaitsNext = false;
    }
    return statement(reading, body_);
}


// The bits of the value at `node` of a case.
private ulong valueAt(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Switch switch_,
) {
    import snakebite.frontends.rules.checking: convertedMeaningAt;

    if (reading.isInvalid)
        return 0;
    checkConverts(reading, node, switch_.type);
    if (reading.isInvalid)
        return 0;
    const value = convertedMeaningAt(
        *reading.elaboration,
        reading.source,
        node,
        switch_.type,
    );
    if (value.isValue)
        return reading.elaboration.valueOf(value).bits;
    reading.invalid;
    return 0;
}


// Refuses the program when the expression at `node`, the value of a case, does
// not convert to `type` as it is written. dmd converts it before a run gives
// the value, so a value that fits is not enough.
private void checkConverts(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.checking: checkingOf;
    import snakebite.frontends.rules.expressions:
        foldedOperand, implicitlyConverted;

    // Nothing runs for these.
    const kind = reading.node(node).kind;
    const isPlain = kind == Node.Kind.integer || kind == Node.Kind.name
        || kind == Node.Kind.string_ || kind == Node.Kind.boolean;
    if (isPlain)
        return;
    // `auto`: the rules change it.
    auto checking = checkingOf(*reading.elaboration, reading.source);
    const value = foldedOperand(checking, node);
    if (checking.isInvalid)
        return;
    implicitlyConverted(checking, value, type, node);
    if (checking.isInvalid)
        reading.invalid;
}


private void addCase(Reading)(
    ref Reading reading,
    in ulong value,
    in size_t place,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (reading.isInvalid)
        return;
    const innermost = elaboration.switches.length - 1;
    const first = elaboration.switches[innermost].firstCase;
    foreach (index; first .. elaboration.cases.length)
        // D: "duplicate `case`".
        if (elaboration.cases[index].value == value) {
            reading.invalid;
            return;
        }
    elaboration.cases.put(Case(value, place));
}


private void addRange(Reading)(
    ref Reading reading,
    in CaseRangeParts parts,
    in Switch switch_,
    in size_t place,
) {
    import snakebite.frontends.rules.types: factsOf;

    const first = valueAt(reading, parts.first, switch_);
    const last = valueAt(reading, parts.last, switch_);
    const isUnsigned = switch_.type.basicOfValues.factsOf.isUnsigned;
    const isEmpty = isUnsigned
        ? first > last
        : cast(long) first > cast(long) last;
    // The limit is one of dmd.
    enum maxDistance = 256;
    if (reading.isInvalid || isEmpty || last - first > maxDistance) {
        reading.invalid;
        return;
    }
    foreach (distance; 0 .. last - first + 1)
        addCase(reading, first + distance, place);
}


// `goto case;`, `goto case value;` or `goto default;`.
package Flow gotoInSwitch(Reading)(ref Reading reading, in NodeIndex node) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const isDefault = reading.node(node).kind == Node.Kind.gotoDefault;
    if (elaboration.switches.length == reading.firstSwitch) {
        checkNoCleanup(reading, node);
        reading.invalid;
        return Flow.init;
    }
    const index = elaboration.switches.length - 1;
    if (isDefault && elaboration.switches[index].isFinal) {
        reading.invalid;
        return Flow.init;
    }
    if (isDefault) {
        jumpOn(reading, Jump(Jump.Kind.gotoDefault, index));
        return jumping;
    }
    const valueNode = reading.firstChild(node);
    if (reading.isAbsent(valueNode)) {
        elaboration.switches[index].awaitsNext = true;
        jumpOn(reading, Jump(Jump.Kind.gotoNextCase, index));
        return jumping;
    }
    const value = valueAt(reading, valueNode, elaboration.switches[index]);
    const number = reading.addCaseJump(CaseJump(value, index));
    jumpOn(reading, Jump(Jump.Kind.gotoCase, number));
    return jumping;
}


// Control goes to a case or to the default of a `switch`, as `to` says.
package void jumpToCase(Reading)(ref Reading reading, in Jump to) {
    import snakebite.failure.report: internalFailure;

    const isOfValue = to.kind == Jump.Kind.gotoCase;
    const index = isOfValue ? reading.caseJump(to.target).switch_ : to.target;
    const firstLive = reading.switchAt(index).firstLive;
    if (!leave(reading, firstLive, ControlTransfer(to)))
        return;
    const jump = reading.jump;
    endExit(reading);
    // `auto`: it gets the jump.
    auto switch_ = &reading.switchAt(index);
    if (!reading.isReached(switch_.target))
        return;
    final switch (to.kind) with (Jump.Kind) {
        case gotoCase:
            return reading.addPending(reading.caseJump(to.target).jump, jump);
        case gotoDefault:
            return reading.addPending(switch_.toDefault, jump);
        case gotoNextCase:
            return reading.addPending(switch_.toNext, jump);
        case break_, continue_, backward, forward:
            internalFailure("a jump to a label or a statement end in jumpToCase");
    }
}
