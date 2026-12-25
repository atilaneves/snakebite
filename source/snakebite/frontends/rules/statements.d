module snakebite.frontends.rules.statements;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.conditions: branchOn, ConditionOf;
import snakebite.frontends.rules.discards: discarded, Use;
import snakebite.frontends.rules.elaboration: Elaboration, Local, Scope;
import snakebite.frontends.rules.expressions: converted, expression;
import snakebite.frontends.rules.lifetimes: begin, construct, endExpression,
    endScope, hasLifetime, isReturnedVariable, leave;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Owner, Truth, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    AssertParts, BasicType, DoParts, DotParts, ForParts, IfParts, isFloating,
    Node, OperandParts, Operator, Qualifiers, StaticIfParts, VariableParts,
    WhileParts;
import std.typecons: Nullable;


// The ways that control can take out of a statement.
package struct Exits {
    // To the statement after it.
    package bool falls;
    package bool breaks;
    package bool continues;
    // Out of the function, with a `return` or an exception, or out of the
    // program.
    package bool leaves;
    // To a label or a case. It is for dmd only, and says nothing of where the
    // path goes.
    package bool jumps;

    package void add(in Exits other) @safe @nogc nothrow pure {
        falls = falls || other.falls;
        breaks = breaks || other.breaks;
        continues = continues || other.continues;
        leaves = leaves || other.leaves;
        jumps = jumps || other.jumps;
    }

    // These are the exits of the statements up to now. Another one, with the
    // exits `next`, comes after them.
    package void follow(in Exits next) @safe @nogc nothrow pure {
        if (!falls)
            return;
        falls = false;
        add(next);
    }

    // The exits of a loop that tests its condition first, whose truth is
    // `truth`. These are the exits of its body.
    package Exits ofLoop(in Truth truth) const @safe @nogc nothrow pure {
        return Exits(
            // dmd does not look where a jump goes.
            falls: truth != Truth.alwaysTrue || breaks || jumps,
            leaves: leaves,
            jumps: jumps,
        );
    }
}


// Where control goes after a statement.
package struct Flow {
    // The exits that a path of the code has.
    package Exits possible;
    // The exits that dmd finds. They decide if a program is valid, and some
    // of the possible ones can be missing: see `exitsOfDo`.
    package Exits assumed;

    package static Flow of(in Exits exits) @safe @nogc nothrow pure {
        return Flow(exits, exits);
    }

    private void add(in Flow other) @safe @nogc nothrow pure {
        possible.add(other.possible);
        assumed.add(other.assumed);
    }

    package void follow(in Flow next) @safe @nogc nothrow pure {
        possible.follow(next.possible);
        assumed.follow(next.assumed);
    }

    // An expression of the statement can throw.
    private void addThrow() @safe @nogc nothrow pure {
        possible.leaves = true;
        assumed.leaves = true;
    }
}


private enum Exits falling = { falls: true };


// The flow of a statement that has only the expressions whose code came since
// `start`.
package Flow flowSince(Reading)(
    ref const Reading reading,
    in Reading.Mark start,
) {
    // `auto`: it gets the exceptions.
    auto flow = Flow.of(falling);
    if (reading.canThrowSince(start))
        flow.addThrow;
    return flow;
}


// Reads the statement at `node` and writes its code.
package Flow statement(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.declarations: declareOne;
    import snakebite.frontends.rules.jumps:
        endBlock, gotoStatement, labelStatement, leaveTarget;
    import snakebite.frontends.rules.switches: caseStatement, gotoInSwitch;
    import snakebite.frontends.rules.withs: withStatement;
    import std.conv: text;

    if (reading.isInvalid)
        return Flow.init;
    const start = reading.mark;
    const kind = reading.node(node).kind;
    final switch (kind) with (Node.Kind) {
        case compound: {
            const first = reading.elaboration.lives.length;
            const visible = reading.visible;
            const flow = compoundStatement(reading, node);
            endScope(reading, first, flow.possible.falls);
            endBlock(reading, visible);
            return flow;
        }
        case variable, uninitialized:
            declareVariable(reading, node);
            return flowSince(reading, start);
        case assert_:
            return assertStatement(reading, node);
        case staticIf:
            return staticIfStatement(reading, node);
        case alias_, enumConstant, enumType, importedName, template_, aggregate,
                staticVariable, staticAssert:
            if (!declareOne(*reading.elaboration, reading.source, node))
                reading.invalid;
            // D permits a `goto` to skip the last one of these.
            if (kind == staticVariable || kind == enumConstant)
                reading.visible.last = 0;
            return Flow.of(falling);
        case missing:
            reading.elaboration.stopAt(reading.source, node);
        case Node.Kind.expression:
            beginExpression(reading);
            if (discarded(reading, reading.firstChild(node)).use == Use.useless)
                reading.invalid;
            endExpression(reading, reading.firstTemporary, node);
            return flowSince(reading, start);
        case with_:
            return withStatement(reading, node);
        case if_, while_, do_, for_, switch_, finalSwitch, foreach_,
                foreachReverse: {
            ++reading.numBranches;
            scope(exit) --reading.numBranches;
            return branchingStatement(reading, node, kind);
        }
        case return_:
            returnStatement(reading, node);
            enum leaving = Exits(leaves: true);
            return Flow.of(leaving);
        case break_, continue_, breakTo, continueTo:
            return leaveTarget(reading, node);
        case goto_:
            return gotoStatement(reading, node);
        case label:
            return labelStatement(reading, node);
        case case_, caseRange, default_:
            return caseStatement(reading, node);
        case gotoCase, gotoDefault:
            return gotoInSwitch(reading, node);
        case basicType, name, parameter, integer, boolean, absent, comma,
                assign, conditional, andAnd, orOr, binary, unary, not,
                prefixStep, postfixStep, cast_, call, slot, plainName, null_,
                floating_, string_, dollar, obsoleteType, typeKeyword,
                templateRecord, functionLiteral, foreachForm, variableRecord,
                addressOf, dereference, moduleScope, dot, instance, index,
                slice, arrayLiteral, qualified, pointer, typeof_, vector, is_,
                traits, namedArgument, enumMember, field, templateParameter,
                aliasAssign, staticForeach:
            internalFailure(text(kind, " is not a statement"));
    }
}


// A statement with parts that the program can skip.
private Flow branchingStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Node.Kind kind,
) {
    import snakebite.frontends.rules.loops: foreachStatement;
    import snakebite.frontends.rules.switches: switchStatement;

    if (kind == Node.Kind.if_)
        return ifStatement(reading, node);
    if (kind == Node.Kind.switch_ || kind == Node.Kind.finalSwitch)
        return switchStatement(reading, node);
    if (kind == Node.Kind.foreach_ || kind == Node.Kind.foreachReverse)
        return foreachStatement(reading, node);
    if (kind == Node.Kind.while_)
        return whileStatement(reading, node);
    return kind == Node.Kind.do_
        ? doStatement(reading, node)
        : forStatement(reading, node);
}


// A full expression starts: what it makes and has to destroy comes after what
// the function has to destroy now.
package void beginExpression(Reading)(ref Reading reading) {
    reading.firstTemporary = reading.elaboration.lives.length;
}


// The statements in the block at `node`, in the scope that is around it.
private Flow compoundStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.jumps: hasEntry;

    // `auto`: the statements change it.
    auto result = Flow.of(falling);
    // `auto`: each statement is the one before the next one.
    auto before = NodeIndex.init;
    foreach (child; reading.children(node)) {
        if (!before.isNone && result.assumed.falls)
            checkFallThrough(reading, before, child);
        before = child;
        const isEntered = (!result.possible.falls || !result.assumed.falls)
            && hasEntry(reading, child);
        if (isEntered) {
            result.possible.falls = true;
            result.assumed.falls = true;
        }
        Flow next;
        if (result.possible.falls)
            next = statement(reading, child);
        else {
            reading.readUnreachable({ next = statement(reading, child); });
            next.possible = Exits.init;
        }
        result.follow(next);
    }
    return result;
}


// D refuses a path from a case with statements to the next one. `before` and
// `next` are statements in a block, and a path goes from the first one to the
// second one.
private void checkFallThrough(Reading)(
    ref Reading reading,
    in NodeIndex before,
    in NodeIndex next,
) {
    if (!isCase(reading.node(next).kind))
        return;
    // Not `auto`, which is `const` here: it goes to the last statement in each
    // block.
    NodeIndex last = before;
    while (reading.node(last).kind == Node.Kind.compound) {
        // `auto`: a loop goes over it.
        auto children = reading.children(last);
        if (children.empty)
            return;
        foreach (child; children)
            last = child;
    }
    if (!isCase(reading.node(last).kind))
        return;
    foreach (child; reading.children(last))
        if (reading.node(child).kind == Node.Kind.compound
                && hasCode(reading, child))
            reading.invalid;
}


private bool isCase(in Node.Kind kind) @safe @nogc nothrow pure {
    return kind == Node.Kind.case_ || kind == Node.Kind.caseRange
        || kind == Node.Kind.default_;
}


// Whether dmd says that the statement at `node` does something.
private bool hasCode(Reading)(ref Reading reading, in NodeIndex node) {
    import std.algorithm.searching: any;

    const kind = reading.node(node).kind;
    if (isCase(kind)) {
        // Its values do nothing.
        // Not `auto`, which is `const` here: the loop changes it.
        NodeIndex body_;
        foreach (child; reading.children(node))
            body_ = child;
        return hasCode(reading, body_);
    }
    const isBlock =
        kind == Node.Kind.compound || kind == Node.Kind.label;
    if (kind == Node.Kind.plainName)
        // The name of a label.
        return false;
    if (isBlock)
        return reading.children(node)
            .any!(child => hasCode(reading, child));
    with (Node.Kind)
        return kind != alias_ && kind != enumConstant && kind != enumType
            && kind != importedName && kind != template_ && kind != aggregate
            && kind != staticVariable;
}


// The statements of the branch that D takes. No rule reads the other one.
private Flow staticIfStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: staticCondition;

    const parts = reading.parts!StaticIfParts(node);
    const truth =
        staticCondition(*reading.elaboration, reading.source, parts.condition);
    if (truth.isNull) {
        reading.invalid;
        return Flow.init;
    }
    const chosen = truth.get ? parts.body_ : parts.else_;
    return reading.isAbsent(chosen)
        ? Flow.of(falling)
        : inSameScope(reading, chosen);
}


// Reads the statement at `node`. Its block is no scope: what comes after it
// uses its variables.
private Flow inSameScope(Reading)(ref Reading reading, in NodeIndex node) {
    return reading.node(node).kind == Node.Kind.compound
        ? compoundStatement(reading, node)
        : statement(reading, node);
}


private void declareVariable(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.arrays: IsInitial, valueFor;
    import snakebite.frontends.rules.contexts: giveContexts;
    import snakebite.frontends.rules.expressions: anyOperand;
    import snakebite.frontends.rules.functions: checkType, hasInoutParameter;

    const parts = reading.parts!VariableParts(node);
    // D takes the type of the value when the text has no type.
    const qualifiers = qualifiersOfInferred(reading.source, parts.type);
    const isInferred = !qualifiers.isNull;
    // `auto`: a value gives it a type.
    auto type = isInferred
        ? Type(BasicType.void_)
        : typeOfVariable(reading, parts.type);
    if (reading.isInvalid)
        return;
    const isInitial = reading.isAbsent(parts.initializer);
    const isBraced = reading.node(parts.initializer).kind == Node.Kind.call
        && reading.isAbsent(reading.firstChild(parts.initializer));
    beginExpression(reading);
    // `auto`: a type gives it a value.
    auto value = Value.init;
    if (isInferred) {
        if (isInitial) {
            reading.invalid;
            return;
        }
        if (isBraced)
            reading.notImplemented(node, "`{ a: b }` with no type");
        value = anyOperand(reading, parts.initializer);
        type = reading.elaboration.qualified(value.type, qualifiers.get);
        value = value.isUsable ? value.reinterpreted(type) : value;
    } else if (isBraced)
        value = bracedValue(reading, parts.initializer, type);
    else if (!isInitial)
        value = valueFor(reading, parts.initializer, type, IsInitial.yes);
    if (reading.isInvalid)
        return;
    checkType(*reading.elaboration, reading.source, node, type);
    if (reading.elaboration.hasInout(type)) {
        if (reading.function_.isNone)
            reading.notImplemented(node, "an `inout` variable");
        if (!hasInoutParameter(*reading.elaboration, reading.function_)) {
            reading.invalid;
            return;
        }
    }
    const item = reading.node(node);
    if (isInitial) {
        if (item.kind != Node.Kind.uninitialized
                && !hasInitial(*reading.elaboration, type)) {
            reading.invalid;
            return;
        }
        value = initialOf(reading, type);
    }

    const place = value.isNew
        ? value.place
        : reading.reserveVariable(reading.factsOf(type));
    if (item.kind != Node.Kind.uninitialized)
        construct(reading, value, place, node);
    if (isInitial && item.kind != Node.Kind.uninitialized)
        giveContexts(reading, type, place, node);
    endExpression(reading, reading.firstTemporary, node);
    if (!hasLifetime(reading, type)
            || !isReturnedVariable(reading, item.memberSlot, type))
        begin(reading, type, place, node);
    // `auto`: it can get a value.
    auto declared = Local(type, place, /*isRef*/ false);
    enum fixed = Qualifiers.const_ | Qualifiers.immutable_;
    if (value.isNumber && (type.qualifiers & fixed)
            && item.kind != Node.Kind.uninitialized) {
        if (value.isInteger)
            declared.range = value.range;
        if (value.isConstant)
            declared.constant = value.constant;
    }
    const local = reading.elaboration.addLocal(declared);
    reading.elaboration
        .bind(reading.source, item.memberSlot, Meaning(local));
    const hasValue = item.kind != Node.Kind.uninitialized;
    reading.addVariable(/*canCaseSkip*/ !hasValue);
}


// The value `{ a: b }` at `node` for a variable of `type`.
private Value bracedValue(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: declares;
    import snakebite.frontends.rules.lifetimes: made;
    import snakebite.frontends.rules.literals: structLiteral;
    import snakebite.frontends.rules.reading: unplaced;
    import snakebite.frontends.rules.typetable: isAggregate;
    import snakebite.frontends.syntax.identifiers: Identifiers;

    const isOfFields = reading.elaboration.kindOf(type).isAggregate
        && !declares(
            *reading.elaboration,
            type,
            Identifiers.WellKnown.__ctor_,
        );
    if (!isOfFields)
        reading.notImplemented(node, "`{ a: b }` for this type");
    const literal = structLiteral(
        reading,
        node,
        reading.firstChild(node),
        type,
        unplaced,
    );
    return made(reading, literal);
}


// The qualifiers at `node` of a variable that has no type in the text, or null
// when it has one.
package Nullable!Qualifiers qualifiersOfInferred(
    in Scope scope_,
    in NodeIndex node,
) @safe {
    import std.typecons: nullable;

    const item = scope_.node(node);
    if (item.kind == Node.Kind.absent)
        return Qualifiers.none.nullable;
    if (item.kind != Node.Kind.qualified)
        return Nullable!Qualifiers.init;
    const inner =
        qualifiersOfInferred(scope_, scope_.firstChild(node));
    if (inner.isNull)
        return inner;
    if (inner.get != Qualifiers.none)
        scope_.notImplemented(node, "a variable with two qualifiers");
    return item.qualifiers.nullable;
}


private Type typeOfVariable(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: typeAt;

    const type = typeAt(*reading.elaboration, reading.source, node);
    if (type.isNull || type.get.isAny(BasicType.void_)) {
        reading.invalid;
        return Type(BasicType.void_);
    }
    return type.get;
}


// Whether a variable of `type` can have no value in the text.
package bool hasInitial(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: hasDefault;
    import snakebite.frontends.rules.layouts: innermost;
    import snakebite.frontends.rules.typetable: isAggregate;

    const inner = innermost(elaboration.types, type);
    return !elaboration.kindOf(inner).isAggregate
        || hasDefault(elaboration, inner);
}


// The value of a variable of `type` that the text gives none.
private Value initialOf(Reading)(ref Reading reading, in Type type) {
    import snakebite.frontends.rules.checking: valueOfTyped;
    import snakebite.frontends.rules.properties: initialBits, initialValue;

    if (reading.elaboration.kindOf(type) == TypeTable.Kind.enum_) {
        const first = initialValue(*reading.elaboration, type);
        return first.isValue
            ? valueOfTyped(reading.elaboration.valueOf(first))
            : reading.invalid;
    }
    // `auto`: it gets the qualifiers.
    auto value = type.isBasic && !type.basic.isFloating
        ? Value.ofConstant(type.initialBits, type.basic)
        : Value.ofInitial(type);
    value.type = type;
    return value;
}


private Flow assertStatement(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.conditions: conditionAt;
    import snakebite.frontends.rules.value: Assignment;

    const parts = reading.parts!AssertParts(node);
    const start = reading.mark;
    beginExpression(reading);
    const value = conditionAt(reading, parts.condition);
    if (reading.isInvalid)
        return Flow.init;
    if (value.assignment != Assignment.none)
        reading.notImplemented(node, "an `assert` of an assignment");
    const message = reading.isAbsent(parts.message)
        ? "Assertion failure"
        : messageAt(reading, parts.message);
    if (reading.isInvalid)
        return Flow.init;
    static if (Reading.hasCode)
        if (value.truth != Truth.alwaysTrue) {
            const settled = reading.settled(value);
            reading.checkAssertion(
                reading.placeOf(settled),
                reading.factsOf(settled.type).size,
                message,
                reading.elaboration.fileNameOf(reading.source),
                reading.elaboration.lineOf(reading.source, node),
            );
        }
    endExpression(reading, reading.firstTemporary, node);
    // One that always fails ends the program.
    enum leaving = Exits(leaves: true);
    return value.truth == Truth.alwaysFalse
        ? Flow.of(leaving)
        : flowSince(reading, start);
}


// The text that the message at `node` of an `assert` is when the program
// compiles.
private string messageAt(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.typenames: nameOf;
    import snakebite.frontends.syntax.identifiers: Identifiers;

    const item = reading.node(node);
    if (item.kind == Node.Kind.binary
            && item.operator == Operator.concatenate) {
        const parts = reading.parts!OperandParts(node);
        const left = messageAt(reading, parts.left);
        return left ~ messageAt(reading, parts.right);
    }
    if (item.kind == Node.Kind.string_)
        return reading.source.stringOf(item).idup;
    if (item.kind == Node.Kind.dot) {
        const parts = reading.parts!DotParts(node);
        if (reading.source.identifierAt(parts.name)
                == Identifiers.WellKnown.stringof_) {
            const type =
                typeAt(*reading.elaboration, reading.source, parts.base);
            if (!type.isNull)
                return nameOf(
                    *reading.elaboration,
                    reading.source,
                    node,
                    type.get,
                );
        }
    }
    return stopAtMessage(reading, node);
}


private string stopAtMessage(Reading)(ref Reading reading, in NodeIndex node) {
    reading.notImplemented(node, "this message of an `assert`");
}


private Flow ifStatement(Reading)(ref Reading reading, in NodeIndex node) {
    const parts = reading.parts!IfParts(node);
    const hasElse = !reading.isAbsent(parts.else_);

    const start = reading.mark;
    CodeWriter.PendingJumps toElse;
    beginExpression(reading);
    const truth = branchOn(
        reading,
        parts.condition,
        /*jumpWhen*/ false,
        toElse,
    ).truth;
    const canThrow = reading.canThrowSince(start);

    Flow result;
    if (truth == Truth.alwaysFalse)
        reading.readUnreachable({ statement(reading, parts.body_); });
    else
        result = statement(reading, parts.body_);

    CodeWriter.PendingJumps toEnd;
    if (hasElse && result.possible.falls && truth == Truth.unknown)
        reading.addPending(toEnd, reading.jump);
    reading.resolveHere(toElse);
    if (truth != Truth.alwaysTrue)
        result.add(
            hasElse ? statement(reading, parts.else_) : Flow.of(falling),
        );
    else if (hasElse)
        reading.readUnreachable({ statement(reading, parts.else_); });
    reading.resolveHere(toEnd);
    if (canThrow)
        result.addThrow;
    return result;
}


private Flow whileStatement(Reading)(ref Reading reading, in NodeIndex node) {
    const parts = reading.parts!WhileParts(node);
    return loopWithTest(
        reading,
        parts.condition,
        /*increment*/ NodeIndex.init,
        parts.body_,
    );
}


private Flow forStatement(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.jumps: endBlock;

    const parts = reading.parts!ForParts(node);
    const firstLive = reading.elaboration.lives.length;
    const visible = reading.visible;
    const label = reading.takeLabel;
    // `auto`: the loop comes after it.
    auto result = Flow.of(falling);
    if (!reading.isAbsent(parts.initializer)) {
        result = inSameScope(reading, parts.initializer);
        if (!reading.isInvalid && !result.possible.falls)
            reading.notImplemented(
                parts.initializer,
                "a `for` whose first statement does not end",
            );
    }
    reading.label = label;
    const increment = reading.isAbsent(parts.increment)
        ? NodeIndex.init
        : parts.increment;
    result.follow(
        loopWithTest(reading, parts.condition, increment, parts.body_),
    );
    endScope(reading, firstLive, result.possible.falls);
    endBlock(reading, visible);
    return result;
}


// A loop that tests its condition before each iteration. The condition can be
// absent. `increment` is the expression that runs after each iteration, or
// none.
private Flow loopWithTest(Reading)(
    ref Reading reading,
    in NodeIndex condition,
    in NodeIndex increment,
    in NodeIndex body_,
) {
    import snakebite.frontends.rules.jumps:
        endTarget, resolveContinues, startTarget;

    const target = startTarget(reading, /*isLoop*/ true);
    const start = reading.numInstructions;
    const beforeCondition = reading.mark;
    CodeWriter.PendingJumps toEnd;
    beginExpression(reading);
    const truth = reading.isAbsent(condition)
        ? Truth.alwaysTrue
        : branchOn(
            reading,
            condition,
            /*jumpWhen*/ false,
            toEnd,
            ConditionOf.loop,
        ).truth;
    // `auto`: the parts of the loop add to it.
    auto result = flowSince(reading, beforeCondition);

    Flow flow;
    // Reads the increment; dmd counts what it throws also when no path
    // reaches it.
    void readIncrement() {
        const beforeIncrement = reading.mark;
        beginExpression(reading);
        discarded(reading, increment);
        endExpression(reading, reading.firstTemporary, increment);
        if (reading.canThrowSince(beforeIncrement))
            flow.addThrow;
    }
    void iterate() {
        flow = statement(reading, body_);
        const isContinued = resolveContinues(reading, target);
        const isRepeated = flow.possible.falls || isContinued;
        // D permits an increment that does nothing.
        if (!increment.isNone && isRepeated)
            readIncrement;
        else if (!increment.isNone)
            reading.readUnreachable(&readIncrement);
        if (isRepeated)
            reading.jump(start);
    }
    if (truth == Truth.alwaysFalse)
        reading.readUnreachable(&iterate);
    else
        iterate;
    reading.resolveHere(toEnd);
    flow.possible.breaks = endTarget(reading, target);
    if (truth == Truth.alwaysFalse)
        return result;
    const loopFlow = Flow(
        flow.possible.ofLoop(truth),
        flow.assumed.ofLoop(truth),
    );
    result.follow(loopFlow);
    return result;
}


private Flow doStatement(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.jumps:
        endTarget, resolveContinues, startTarget;

    const parts = reading.parts!DoParts(node);

    const target = startTarget(reading, /*isLoop*/ true);
    const start = reading.numInstructions;
    const flow = statement(reading, parts.body_);
    const isContinued = resolveContinues(reading, target);

    CodeWriter.PendingJumps again;
    Truth truth;
    bool canThrow;
    void readCondition() {
        const beforeCondition = reading.mark;
        beginExpression(reading);
        truth = branchOn(
            reading,
            parts.condition,
            /*jumpWhen*/ true,
            again,
            ConditionOf.loop,
        ).truth;
        canThrow = reading.canThrowSince(beforeCondition);
    }
    const isTested = flow.possible.falls || isContinued;
    if (isTested)
        readCondition;
    else {
        reading.readUnreachable(&readCondition);
        again = CodeWriter.PendingJumps.init;
    }
    if (isTested && truth == Truth.alwaysTrue)
        reading.jump(start);
    reading.resolve(again, start);
    const isBroken = endTarget(reading, target);
    const possible = Exits(
        falls: isBroken || (isTested && truth != Truth.alwaysTrue),
        leaves: flow.possible.leaves || (isTested && canThrow),
    );
    return Flow(possible, exitsOfDo(flow.assumed, truth, canThrow));
}


// The exits that dmd finds for a `do` whose body has the exits `body_`.
// `truth` is of the condition, and `canThrow` says whether that can throw.
//
// dmd forgets the `break` of a body that can also leave the function and that
// never gets to the condition, as in `do { f(); break; } while (true);`. It
// then accepts a function with no `return` after the loop, and does not count
// a statement after the loop.
private Exits exitsOfDo(in Exits body_, in Truth truth, in bool canThrow)
    @safe @nogc nothrow pure
{
    enum onlyBreaking = Exits(breaks: true);

    if (body_ == onlyBreaking)
        return falling;
    const isTested = body_.falls || body_.continues;
    return Exits(
        falls: isTested && (truth != Truth.alwaysTrue || body_.breaks),
        leaves: body_.leaves || (isTested && canThrow),
        jumps: body_.jumps,
    );
}


private void returnStatement(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.expressions: anyOperand;
    import snakebite.frontends.rules.functions: checkType;

    beginExpression(reading);
    const operand = reading.firstChild(node);
    const isAbsent = reading.isAbsent(operand);
    // `auto`: the first `return` of a function can give the type.
    auto returned = reading.findings.returnType;
    const isInferred = returned.isNull || reading.infersType;
    const isVoid = !returned.isNull && returned.get.isAny(BasicType.void_);
    if (isAbsent) {
        if (!returned.isNull && !isVoid)
            reading.invalid;
        reading.findings.returnType = Type(BasicType.void_);
        returnNothing(reading, node);
        return;
    }
    if (isVoid) {
        // A function that returns nothing can return an expression that gives
        // nothing. The value of a comma expression is used here, and D does
        // not permit that.
        const isComma = reading.node(operand).kind == Node.Kind.comma;
        const type = discarded(reading, operand).value.type;
        if (isComma || !type.isAny(BasicType.void_))
            reading.invalid;
        returnNothing(reading, node);
        return;
    }
    if (isInferred) {
        const value = expression(reading, operand);
        if (reading.isInvalid)
            return;
        const type = value.type;
        if (returned.isNull) {
            reading.infersType = true;
            returned = type;
            reading.findings.returnType = returned;
        }
        // D can find one type for two others.
        if (type != returned.get)
            reading.notImplemented(node, "the type of this function");
        if (type.isAny(BasicType.void_)) {
            returnNothing(reading, node);
            return;
        }
        if (Reading.hasCode)
            checkType(*reading.elaboration, reading.source, node, type);
        returnValue(reading, node, value);
        return;
    }
    if (reading.returnsPlace)
        return returnValue(reading, node, anyOperand(reading, operand));
    returnValue(reading, node, converted(reading, operand, returned.get));
}


private void returnNothing(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    endExpression(reading, reading.firstTemporary, node);
    leave(reading, reading.firstLive);
    reading.returnVoid;
}


// Returns `value`, or its address from a function that returns `ref`.
private void returnValue(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value value,
) {
    import snakebite.native.value: TypeFacts;

    if (reading.isInvalid)
        return;
    const type = value.type;
    if (!reading.returnsPlace) {
        const isSlice = reading.elaboration.kindOf(type)
            == TypeTable.Kind.dynamicArray;
        if (value.points == Owner.function_ && isSlice) {
            reading.invalid;
            return;
        }
        // A pointer to what the caller has can go back to it.
        const isOfCaller = value.points == Owner.caller
            && reading.elaboration.kindOf(type) == TypeTable.Kind.pointer;
        if (value.points != Owner.other && !isOfCaller)
            reading.notImplemented(
                node,
                "a function that returns a slice of its parameter",
            );
        const returned = valueReturned(reading, node, value);
        endExpression(reading, reading.firstTemporary, node);
        leave(reading, reading.firstLive);
        reading.returnValue(returned);
        return;
    }
    if (value.isAddressUnknown)
        reading.notImplemented(node, "a `ref` to this expression");
    if (!value.hasAddress || value.owner == Owner.function_) {
        reading.invalid;
        return;
    }
    if (value.owner == Owner.unknown)
        reading.notImplemented(
            node,
            "a `ref` to what a call of another function returns",
        );
    // D permits it in a function that is not `@safe`.
    if (value.owner == Owner.caller)
        reading.findings.isSafe = false;
    if (type != reading.findings.returnType.get)
        reading.notImplemented(node, "a `ref` to a value of another type");
    const address = reading.addressOf(value.place);
    endExpression(reading, reading.firstTemporary, node);
    leave(reading, reading.firstLive);
    reading.returnLast(address, TypeFacts.pointer.size);
}


// `value`, which the `return` at `node` returns, as it is after the function
// destroyed its variables.
private Value valueReturned(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value value,
) {
    if (hasLifetime(reading, value.type)) {
        const operand = reading.node(reading.firstChild(node));
        const isMoved = operand.kind == Node.Kind.slot
            && operand.slotUse.depth == 0 && value.owner == Owner.function_
            && isReturnedVariable(reading, operand.slotUse.slot, value.type)
            && !isParameter(reading, value);
        if (isMoved)
            return value;
        const place = reading.temporary(value.type);
        construct(reading, value, place, node);
        return Value.ofPlace(place, value.type);
    }
    // A destructor can change what the value is a part of.
    const canChange =
        reading.elaboration.lives.length != reading.firstLive;
    return canChange ? reading.owned(value) : value;
}


private bool isParameter(Reading)(ref Reading reading, in Value value) {
    import std.algorithm.searching: any;

    const function_ = reading.elaboration.functionAt(reading.function_);
    const first = function_.firstParameter;
    return reading.elaboration.parameters
        .items[first .. first + function_.numParameters]
        .any!(parameter => parameter.offset == value.place);
}
