module snakebite.frontends.rules.statements;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.conditions: branchOn;
import snakebite.frontends.rules.discards: discarded, Use;
import snakebite.frontends.rules.expressions: converted, expression;
import snakebite.frontends.rules.elaboration: Local;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.reading: Loop;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Owner, Truth, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    AssertParts, BasicType, DoParts, DotParts, ForParts, IfParts, Node,
    OperandParts, Operator, Qualifiers, StaticIfParts, VariableParts,
    WhileParts;
import std.typecons: Nullable;


// Where control can go after a statement. A `return` adds nothing: control
// does not come back.
package struct Flow {
    package bool falls;
    package bool breaks;
    package bool continues;

    private void add(in Flow other) @safe @nogc nothrow pure {
        falls = falls || other.falls;
        breaks = breaks || other.breaks;
        continues = continues || other.continues;
    }
}


private enum Flow fallsThrough = { falls: true };


// Reads the statement at `node` and writes its code.
package Flow statement(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.declarations: declareOne;

    if (reading.isInvalid)
        return Flow.init;
    const kind = reading.node(node).kind;
    final switch (kind) with (Node.Kind) {
        case compound:
            return compoundStatement(reading, node);
        case variable, uninitialized:
            declareVariable(reading, node);
            return fallsThrough;
        case assert_:
            return assertStatement(reading, node);
        case staticIf:
            return staticIfStatement(reading, node);
        case alias_, enumConstant, importedName, template_, staticAssert:
            if (!declareOne(reading.elaboration, reading.source, node))
                reading.invalid;
            return fallsThrough;
        case missing:
            reading.elaboration.stopAt(reading.source, node);
        case Node.Kind.expression:
            if (discarded(reading, reading.firstChild(node)).use
                    == Use.useless)
                reading.invalid;
            return fallsThrough;
        case if_:
            return ifStatement(reading, node);
        case while_:
            return whileStatement(reading, node);
        case do_:
            return doStatement(reading, node);
        case for_:
            return forStatement(reading, node);
        case return_:
            returnStatement(reading, node);
            return Flow.init;
        case break_, continue_: {
            if (reading.loop.isNull)
                reading.invalid;
            else if (kind == break_)
                reading.addPending(reading.loop.get.breaks, reading.jump);
            else
                reading.addPending(reading.loop.get.continues, reading.jump);
            const Flow flow = {
                breaks: kind == break_,
                continues: kind == continue_,
            };
            return flow;
        }
        case basicType, name, parameter, integer, boolean, absent, comma,
                assign, conditional, andAnd, orOr, binary, unary, not,
                prefixStep, postfixStep, cast_, call, slot, plainName, null_,
                text, dollar, obsoleteType, typeKeyword, templateRecord,
                functionLiteral, foreachForm, addressOf, dereference,
                moduleScope, dot, instance, index, slice, arrayLiteral,
                qualified, pointer, typeof_, vector, is_, traits, enumType,
                enumMember, aggregate, field, templateParameter, aliasAssign,
                staticForeach:
            internalFailure("this node is not a statement");
    }
}


private Flow compoundStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    // `auto`: the statements change it.
    auto result = fallsThrough;
    // `auto`: the loop takes the children from it.
    auto children = reading.children(node);
    for (; !children.empty && result.falls; children.popFront) {
        result.falls = false;
        result.add(statement(reading, children.front));
    }
    if (!children.empty)
        reading.readUnreachable({
            foreach (child; children)
                statement(reading, child);
        });
    return result;
}


// The statements of the branch that D takes. No rule reads the other one.
private Flow staticIfStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: truthOf;

    const parts = reading.parts!StaticIfParts(node);
    const truth =
        truthOf(reading.elaboration, reading.source, parts.condition);
    if (truth.isNull) {
        reading.invalid;
        return Flow.init;
    }
    const chosen = truth.get ? parts.body_ : parts.else_;
    return reading.isAbsent(chosen)
        ? fallsThrough
        : statement(reading, chosen);
}


private void declareVariable(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: anyOperand;
    import snakebite.frontends.rules.functions: checkType;

    const parts = reading.parts!VariableParts(node);
    // D takes the type of the value when the text has no type.
    const qualifiers = qualifiersOfInferred(reading, parts.type);
    const isInferred = !qualifiers.isNull;
    // `auto`: a value gives it a type.
    auto type = isInferred
        ? Type(BasicType.void_)
        : typeOfVariable(reading, parts.type);
    if (reading.isInvalid)
        return;
    const isInitial = reading.isAbsent(parts.initializer);
    // `auto`: a type gives it a value.
    auto value = Value.init;
    if (isInferred) {
        if (isInitial) {
            reading.invalid;
            return;
        }
        value = anyOperand(reading, parts.initializer);
        type = reading.elaboration.qualified(value.type, qualifiers.get);
        value = value.isUsable ? value.reinterpreted(type) : value;
    } else if (!isInitial)
        value = converted(reading, parts.initializer, type);
    if (reading.isInvalid)
        return;
    checkType(reading.elaboration, reading.source, node, type);
    if (isInitial)
        value = initialOf(reading, type);

    const item = reading.node(node);
    const place = reading.reserveVariable(reading.factsOf(type));
    if (item.kind != Node.Kind.uninitialized)
        reading.store(value, place);
    // `auto`: it can get a value.
    auto declared = Local(type, place, /*isRef*/ false);
    enum fixed = Qualifiers.const_ | Qualifiers.immutable_;
    if (value.isInteger && (type.qualifiers & fixed)
            && item.kind != Node.Kind.uninitialized) {
        declared.range = value.range;
        if (value.isConstant)
            declared.constant = value.constant;
    }
    const local = reading.elaboration.locals.put(declared);
    reading.elaboration
        .bind(reading.source, item.memberSlot, Meaning(local));
}


// The qualifiers at `node` of a variable that has no type in the text, or null
// when it has one.
private Nullable!Qualifiers qualifiersOfInferred(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import std.typecons: nullable;

    const item = reading.node(node);
    if (item.kind == Node.Kind.absent)
        return Qualifiers.none.nullable;
    if (item.kind != Node.Kind.qualified)
        return Nullable!Qualifiers.init;
    const inner =
        qualifiersOfInferred(reading, reading.firstChild(node));
    if (inner.isNull)
        return inner;
    if (inner.get != Qualifiers.none)
        reading.notImplemented(node, "a variable with two qualifiers");
    return item.qualifiers.nullable;
}


private Type typeOfVariable(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: typeAt;

    const type = typeAt(reading.elaboration, reading.source, node);
    if (type.isNull || type.get.isAny(BasicType.void_)) {
        reading.invalid;
        return Type(BasicType.void_);
    }
    return type.get;
}


// The value of a variable of `type` that the text gives none.
private Value initialOf(Reading)(ref Reading reading, in Type type) {
    // `auto`: it gets the qualifiers.
    auto value = type.isBasic
        ? Value.ofConstant(/*constant*/ 0, type.basic)
        : Value.ofInitial(type);
    value.type = type;
    return value;
}


private Flow assertStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: operand;
    import snakebite.frontends.rules.value: Assignment;

    const parts = reading.parts!AssertParts(node);
    const value = operand(reading, parts.condition);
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
                reading.source.source.fileName,
                reading.elaboration.lineOf(reading.source, node),
            );
        }
    const Flow result = { falls: value.truth != Truth.alwaysFalse };
    return result;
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
    if (item.kind == Node.Kind.text) {
        const text = reading.source.plainTextOf(node);
        if (text !is null)
            return text.idup;
    }
    if (item.kind == Node.Kind.dot) {
        const parts = reading.parts!DotParts(node);
        if (reading.source.identifierAt(parts.name)
                == Identifiers.WellKnown.stringof_) {
            const type =
                typeAt(reading.elaboration, reading.source, parts.base);
            if (!type.isNull)
                return nameOf(
                    reading.elaboration,
                    reading.source,
                    node,
                    type.get,
                );
        }
    }
    return stopAtMessage(reading, node);
}


private string stopAtMessage(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    reading.notImplemented(node, "this message of an `assert`");
}


private Flow ifStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const parts = reading.parts!IfParts(node);
    const hasElse = !reading.isAbsent(parts.else_);

    CodeWriter.PendingJumps toElse;
    const truth = branchOn(
        reading,
        parts.condition,
        /*jumpWhen*/ false,
        toElse,
    ).truth;

    Flow result;
    if (truth == Truth.alwaysFalse)
        reading.readUnreachable({ statement(reading, parts.body_); });
    else
        result = statement(reading, parts.body_);

    CodeWriter.PendingJumps toEnd;
    if (hasElse && result.falls && truth == Truth.unknown)
        reading.addPending(toEnd, reading.jump);
    reading.resolveHere(toElse);
    if (truth != Truth.alwaysTrue)
        result.add(hasElse ? statement(reading, parts.else_) : fallsThrough);
    else if (hasElse)
        reading.readUnreachable({ statement(reading, parts.else_); });
    reading.resolveHere(toEnd);
    return result;
}


// Reads the statement at `node`, the body of `loop`, which gets the jumps out
// of it.
private Flow loopBody(Reading)(
    ref Reading reading,
    in NodeIndex node,
    ref Loop loop,
) {
    // `auto`: it goes back into the reading.
    auto outer = reading.loop;
    reading.loop = loop;
    const flow = statement(reading, node);
    loop = reading.loop.get;
    reading.loop = outer;
    return flow;
}


private Flow whileStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const parts = reading.parts!WhileParts(node);
    return loopWithTest(
        reading,
        parts.condition,
        /*increment*/ NodeIndex.init,
        parts.body_,
    );
}


private Flow forStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const parts = reading.parts!ForParts(node);
    if (!reading.isAbsent(parts.initializer)) {
        const flow = statement(reading, parts.initializer);
        if (!reading.isInvalid && !flow.falls)
            reading.notImplemented(
                parts.initializer,
                "a `for` whose first statement does not end",
            );
    }
    const increment = reading.isAbsent(parts.increment)
        ? NodeIndex.init
        : parts.increment;
    return loopWithTest(reading, parts.condition, increment, parts.body_);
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
    Loop loop;
    const start = reading.numInstructions;
    const truth = reading.isAbsent(condition)
        ? Truth.alwaysTrue
        : branchOn(
            reading,
            condition,
            /*jumpWhen*/ false,
            loop.breaks,
        ).truth;

    bool breaks;
    void iterate() {
        const flow = loopBody(reading, body_, loop);
        const isRepeated = flow.falls || flow.continues;
        breaks = flow.breaks;
        reading.resolveHere(loop.continues);
        // D permits an increment that does nothing.
        if (!increment.isNone && isRepeated)
            discarded(reading, increment);
        else if (!increment.isNone)
            reading.readUnreachable({ discarded(reading, increment); });
        if (isRepeated)
            reading.jump(start);
    }
    if (truth == Truth.alwaysFalse)
        reading.readUnreachable(&iterate);
    else
        iterate;
    reading.resolveHere(loop.breaks);
    const Flow result = { falls: truth != Truth.alwaysTrue || breaks };
    return result;
}


private Flow doStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const parts = reading.parts!DoParts(node);

    Loop loop;
    const start = reading.numInstructions;
    const flow = loopBody(reading, parts.body_, loop);
    reading.resolveHere(loop.continues);

    if (!flow.falls && !flow.continues) {
        reading.readUnreachable({
            CodeWriter.PendingJumps unused;
            branchOn(reading, parts.condition, /*jumpWhen*/ true, unused);
        });
        reading.resolveHere(loop.breaks);
        const Flow left = { falls: flow.breaks };
        return left;
    }
    CodeWriter.PendingJumps again;
    const truth = branchOn(
        reading,
        parts.condition,
        /*jumpWhen*/ true,
        again,
    ).truth;
    if (truth == Truth.alwaysTrue)
        reading.jump(start);
    reading.resolve(again, start);
    reading.resolveHere(loop.breaks);
    const Flow result = { falls: truth != Truth.alwaysTrue || flow.breaks };
    return result;
}


private void returnStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: anyOperand;
    import snakebite.frontends.rules.functions: checkType;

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
        reading.returnVoid;
        return;
    }
    if (isVoid) {
        // A function that returns nothing can return a call that gives
        // nothing.
        if (!discarded(reading, operand).value.type.isAny(BasicType.void_))
            reading.invalid;
        reading.returnVoid;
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
            reading.returnVoid;
            return;
        }
        if (Reading.hasCode)
            checkType(reading.elaboration, reading.source, node, type);
        returnValue(reading, node, value);
        return;
    }
    if (reading.returnsPlace)
        return returnValue(reading, node, anyOperand(reading, operand));
    returnValue(
        reading,
        node,
        converted(reading, operand, returned.get),
    );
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
        if (value.points != Owner.other)
            reading.notImplemented(
                node,
                "a function that returns a slice of its parameter",
            );
        reading.returnValue(
            reading.placeOf(value),
            reading.factsOf(type).size,
        );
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
    const address = reading.reserveTemporary(TypeFacts.pointer);
    reading.loadAddress(address, value.place);
    reading.returnValue(address, TypeFacts.pointer.size);
}
