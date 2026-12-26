module snakebite.frontends.rules.statements;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.conditions: branchOn, ConditionOf;
import snakebite.frontends.rules.discards: discarded, Use;
import snakebite.frontends.rules.elaboration: Local, Scope;
import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
import snakebite.frontends.rules.expressions: converted, expression;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.reading: Loop;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Owner, Truth, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    AssertParts, BasicType, DoParts, DotParts, ForParts, IfParts, Node,
    OperandParts, Operator, Qualifiers, ForeachParts, StaticIfParts,
    VariableParts, WhileParts;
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

    private void add(in Exits other) @safe @nogc nothrow pure {
        falls = falls || other.falls;
        breaks = breaks || other.breaks;
        continues = continues || other.continues;
        leaves = leaves || other.leaves;
    }

    // These are the exits of the statements up to now. Another one, with the
    // exits `next`, comes after them.
    private void follow(in Exits next) @safe @nogc nothrow pure {
        if (!falls)
            return;
        falls = false;
        add(next);
    }

    // The exits of a loop that tests its condition first, whose truth is
    // `truth`. These are the exits of its body.
    private Exits ofLoop(in Truth truth) const @safe @nogc nothrow pure {
        return Exits(
            falls: truth != Truth.alwaysTrue || breaks,
            leaves: leaves,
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

    private static Flow of(in Exits exits) @safe @nogc nothrow pure {
        return Flow(exits, exits);
    }

    private void add(in Flow other) @safe @nogc nothrow pure {
        possible.add(other.possible);
        assumed.add(other.assumed);
    }

    private void follow(in Flow next) @safe @nogc nothrow pure {
        possible.follow(next.possible);
        assumed.follow(next.assumed);
    }

    // These are the exits of the body of a loop over a sequence for one
    // element: a `continue` goes to the next one.
    private void endIteration() @safe @nogc nothrow pure {
        foreach (exits; [&possible, &assumed]) {
            exits.falls = exits.falls || exits.continues;
            exits.continues = false;
        }
    }

    // These are the exits of the bodies of such a loop for all elements: a
    // `break` goes to the end of the loop. dmd finds that control does not get
    // there when the body for one element, whichever it is, always leaves the
    // function: `isAnyLast` says whether there is one.
    private void endLoop(in bool isAnyLast) @safe @nogc nothrow pure {
        foreach (exits; [&possible, &assumed]) {
            exits.falls = exits.falls || exits.breaks;
            exits.breaks = false;
        }
        assumed.falls = !isAnyLast;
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
private Flow flowSince(Reading)(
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
    import snakebite.frontends.rules.mixins: isSecondDeclaration;
    import std.conv: text;

    if (reading.isInvalid)
        return Flow.init;
    const start = reading.mark;
    const kind = reading.node(node).kind;
    final switch (kind) with (Node.Kind) {
        case compound:
            return compoundStatement(reading, node);
        case variable, uninitialized:
            if (isSecondDeclaration(
                *reading.elaboration,
                reading.source,
                node,
            ))
                reading.invalid;
            else
                declareVariable(reading, node);
            return flowSince(reading, start);
        case assert_:
            return assertStatement(reading, node);
        case staticIf:
            return staticIfStatement(reading, node);
        case staticForeach:
            return foreachStatement(reading, node);
        case alias_, enumConstant, importedName, template_, aggregate,
                staticAssert, enumType, aliasAssign:
            // The block of a mixin of a template has an order in a function too.
            if (reading.elaboration.isInnermost(reading.source.instance))
                reading.elaboration.reach(node);
            if (!declareOne(*reading.elaboration, reading.source, node))
                reading.invalid;
            return Flow.of(falling);
        case expansion:
            return mixedStatements(reading, node);
        case templateMixin:
            if (!isSecondDeclaration(
                *reading.elaboration,
                reading.source,
                node,
            ))
                return mixedStatements(reading, node);
            reading.invalid;
            return Flow.init;
        case missing:
            reading.elaboration.stopAt(reading.source, node);
        case Node.Kind.expression:
            if (discarded(reading, reading.firstChild(node)).use == Use.useless)
                reading.invalid;
            return flowSince(reading, start);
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
            enum leaving = Exits(leaves: true);
            return Flow.of(leaving);
        case break_, continue_: {
            if (reading.loop.isNull)
                reading.invalid;
            else if (kind == break_)
                reading.addPending(reading.loop.get.breaks, reading.jump);
            else
                reading.addPending(reading.loop.get.continues, reading.jump);
            const exits = Exits(
                breaks: kind == break_,
                continues: kind == continue_,
            );
            return Flow.of(exits);
        }
        case basicType, name, parameter, integer, boolean, absent, comma,
                assign, conditional, andAnd, orOr, binary, unary, not,
                prefixStep, postfixStep, cast_, call, slot, plainName, null_,
                otherLiteral, string_, dollar, obsoleteType, typeKeyword,
                templateRecord, functionLiteral, foreachForm, addressOf,
                dereference, moduleScope, dot, instance, index, slice,
                arrayLiteral, qualified, pointer, typeof_, vector, is_, traits,
                enumMember, field, templateParameter, lateName, mixedPart:
            internalFailure(text(kind, notStatement));
    }
}


// The statements of the mixin at `node`. They are in the block that
// the mixin is in.
private Flow mixedStatements(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.mixins: hasOwnNames, mixedInstance;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const instance = mixedInstance(*elaboration, reading.source, node);
    if (instance.isNone || !hasOwnNames(*elaboration, instance)) {
        reading.invalid;
        return Flow.init;
    }
    const hasBlock = reading.node(node).kind == Node.Kind.templateMixin;
    const outer =
        reading.source.setUntilEnd(elaboration.scopeOf(instance));
    const template_ = elaboration.instance(instance).template_;
    const body_ = reading.source.bodyOf(template_);
    if (!hasBlock)
        return statement(reading, body_);
    // The mixin of a template has a block of declarations in a function too.
    const open = elaboration.openBlock(elaboration.scopeOf(instance));
    elaboration.reach(body_);
    return statement(reading, body_);
}


private Flow compoundStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    // `auto`: the statements change it.
    auto result = Flow.of(falling);
    // `auto`: the loop takes the children from it.
    auto children = reading.children(node);
    for (; !children.empty && result.possible.falls; children.popFront)
        result.follow(statement(reading, children.front));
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
        : statement(reading, chosen);
}


// The statements of a loop that the compiler runs, for each element.
private Flow foreachStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.loops: eachElement, firstSlotOfBody;
    import snakebite.frontends.syntax.numbers: MemberSlot;

    const source = reading.source;
    const parts = reading.parts!ForeachParts(node);
    const form = reading.node(parts.form);
    const isStatic = form.foreachUse.isStatic;
    const firstSlot = firstSlotOfBody(reading.node(node), form.foreachUse);
    // `auto`: it goes back into the reading.
    auto outer = reading.loop;
    CodeWriter.PendingJumps breaks;
    // `auto`: the elements change it.
    auto result = Flow.of(falling);
    size_t numDone;
    // Whether the body for one of them always leaves the function.
    bool isAnyLast;
    bool readElement() {
        if (numDone == 1)
            checkNames(reading, node, isStatic);
        if (numDone++ != 0)
            foreach (value; firstSlot .. form.slotsEnd) {
                const slot = MemberSlot(value);
                // The code after a `static foreach` can use the names of each
                // of its mixins.
                const isKept = isStatic
                    && reading.elaboration.meaningIn(source, slot).isContainer
                    && isMixinOf(source, parts.body_, slot);
                if (!isKept)
                    reading.elaboration.bind(source, slot, Meaning.unset);
            }
        // A `break` in a `static foreach` needs a label.
        reading.loop = isStatic
            ? Nullable!Loop.init
            : Nullable!Loop(Loop(breaks));
        Flow flow;
        if (result.possible.falls)
            flow = statement(reading, parts.body_);
        else
            reading.readUnreachable({
                flow = statement(reading, parts.body_);
            });
        if (!isStatic && !reading.isInvalid) {
            const exits = flow.assumed;
            isAnyLast = isAnyLast
                || !(exits.falls || exits.breaks || exits.continues);
            // `auto`: its jumps get their targets.
            auto jumps = reading.loop.get;
            reading.resolveHere(jumps.continues);
            breaks = jumps.breaks;
            flow.endIteration;
        }
        result.follow(flow);
        return !reading.isInvalid;
    }
    const isValid = eachElement(
        *reading.elaboration,
        source,
        node,
        &readElement,
    );
    reading.loop = outer;
    if (!isValid)
        reading.invalid;
    if (reading.isInvalid)
        return Flow.init;
    reading.resolveHere(breaks);
    if (!isStatic)
        result.endLoop(isAnyLast);
    return result;
}


// Whether `slot` is the one of a mixin whose names the code after `body_`, the
// body of a `static foreach`, can use.
private bool isMixinOf(
    in Scope source,
    in NodeIndex body_,
    in imported!"snakebite.frontends.syntax.numbers".MemberSlot slot,
) @safe {
    import std.algorithm.searching: any;

    return source.children(body_).any!((child) {
        const item = source.node(child);
        if (item.kind == Node.Kind.expansion
                || item.kind == Node.Kind.templateMixin)
            return item.memberSlot == slot;
        if (item.kind == Node.Kind.staticForeach)
            return isMixinOf(
                source,
                source.parts!ForeachParts(child).body_,
                slot,
            );
        if (item.kind != Node.Kind.staticIf)
            return false;
        const parts = source.parts!StaticIfParts(child);
        return isMixinOf(source, parts.body_, slot)
            || (!source.isAbsent(parts.else_)
                && isMixinOf(source, parts.else_, slot));
    });
}


// Checks that the body of the loop at `node` can declare its names again for
// another element. The statements after a `static foreach` can use them, so D
// permits only one element to declare such a name.
private void checkNames(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in bool isStatic,
) {
    const body_ = reading.parts!ForeachParts(node).body_;
    if (isStatic)
        checkVisibleNames(reading, body_);
    // The rules can ask for a part of such a declaration later, when the
    // names in it mean something else.
    foreach (item; reading.source.tree(body_))
        if (item.kind == Node.Kind.template_
                || item.kind == Node.Kind.aggregate
                || item.kind == Node.Kind.enumType)
            reading.notImplemented(
                node,
                "a loop at compile time that declares a type or a template",
            );
}


// Marks the code as not valid when the statements in `body_`, for the element
// of a `static foreach` that was read last, declared a name that the code after
// the loop can use: the next element declares it too.
private void checkVisibleNames(Reading)(
    ref Reading reading,
    in NodeIndex body_,
) {
    foreach (child; reading.children(body_)) {
        final switch (visibilityOf(reading.source, child)) with (Visible) {
            case no:
                break;
            case name:
                checkOverloadOfAlias(reading, child);
                reading.invalid;
                break;
            case ofSomeElements:
                reading.notImplemented(
                    child,
                    "a declaration for some elements of a `static foreach` in "
                        ~ "a function",
                );
            case template_:
                reading.notImplemented(
                    child,
                    "a function or a template in a `static foreach` in a "
                        ~ "function",
                );
        }
    }
}


// Stops at the alias at `node` of a function or a template in the block of a
// mixin: for D, it adds to the overloads of its name, and the one for the next
// element can do so too.
private void checkOverloadOfAlias(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const source = reading.source;
    const item = reading.node(node);
    if (item.kind != Node.Kind.alias_ || source.instance.isNone)
        return;
    const block = reading.elaboration.instance(source.instance).template_;
    const isOverload = !source.template_(block).isFunction
        && reading.elaboration.meaningIn(source, item.memberSlot).isSymbol;
    if (isOverload)
        reading.notImplemented(node, "overloads that a loop declares");
}


// Whether the statements after a statement in the same block can use a name
// that it declares.
private enum Visible {
    no,
    name,
    // Only some elements can have the declaration.
    ofSomeElements,
    // Another element can declare an overload.
    template_,
}


private enum notStatement = " is not a statement";


private Visible visibilityOf(in Scope source, in NodeIndex node) @safe {
    import snakebite.failure.report: internalFailure;
    import std.algorithm.searching: any;
    import std.conv: text;

    bool isAnyVisible(in NodeIndex block) {
        return source.children(block).any!(child =>
            visibilityOf(source, child) != Visible.no
        );
    }

    final switch (source.node(node).kind) with (Node.Kind) {
        case variable, uninitialized, alias_, enumConstant, aggregate,
                enumType:
            return Visible.name;
        case staticIf: {
            const parts = source.parts!StaticIfParts(node);
            const isAny = isAnyVisible(parts.body_)
                || (!source.isAbsent(parts.else_) && isAnyVisible(parts.else_));
            return isAny ? Visible.ofSomeElements : Visible.no;
        }
        case staticForeach: {
            const body_ = source.parts!ForeachParts(node).body_;
            return isAnyVisible(body_) ? Visible.ofSomeElements : Visible.no;
        }
        case template_:
            return Visible.template_;
        // The next element checks the names that its text declares.
        case expansion, templateMixin, compound, expression, if_, while_,
                do_, for_, return_, break_, continue_, assert_, staticAssert,
                importedName, missing:
            return Visible.no;
        case basicType, name, parameter, integer, boolean, absent, comma,
                assign, conditional, andAnd, orOr, binary, unary, not,
                prefixStep, postfixStep, cast_, call, slot, plainName, null_,
                otherLiteral, string_, dollar, obsoleteType, typeKeyword,
                templateRecord, functionLiteral, foreachForm, addressOf,
                dereference, moduleScope, dot, instance, index, slice,
                arrayLiteral, qualified, pointer, typeof_, vector, is_, traits,
                enumMember, field, templateParameter, aliasAssign, lateName,
                mixedPart:
            internalFailure(text(source.node(node).kind, notStatement));
    }
}


private void declareVariable(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.arrays:
        IsInitial, stopIfShared, valueFor;
    import snakebite.frontends.rules.expressions: anyOperand;
    import snakebite.frontends.rules.functions: checkType, hasInoutParameter;

    const start = reading.position;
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
        if (!type.isBasic && reading.elaboration.kindOf(type)
                == TypeTable.Kind.staticArray)
            stopIfShared(reading, value, parts.initializer);
        value = value.isUsable ? value.reinterpreted(type) : value;
    } else if (!isInitial)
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
    if (isInitial)
        value = initialOf(reading, type);

    const item = reading.node(node);
    // D permits it in `@safe` code only when each value of the memory is a
    // value of the type.
    if (item.kind == Node.Kind.uninitialized
            && !isArithmeticOnly(*reading.elaboration, type))
        reading.findings.isSafe = false;
    const place = value.isNew
        ? value.place
        : reading.reserveVariable(reading.factsOf(type));
    if (item.kind == Node.Kind.uninitialized)
        // D refuses a read of it at compile time.
        stopNext(reading, node, StoppedOperation.uninitializedVariable);
    else
        reading.store(value, place);
    // dmd makes a new one each time that a run comes here. The storage is the
    // same, so an address that is still there shows it.
    bool isObject() {
        const kind = reading.elaboration.kindOf(type);
        return kind.isAggregate || kind == TypeTable.Kind.staticArray;
    }
    if (!reading.loop.isNull && isObject)
        reading.guardAddresses(
            place,
            reading.factsOf(type).size,
            node.value,
            StoppedOperation.variableOfLoop,
        );
    // `auto`: it can get a value.
    auto declared = Local(type, place, /*isRef*/ false);
    declared.declaration = CodeWriter.Part(start, reading.position);
    enum fixed = Qualifiers.const_ | Qualifiers.immutable_;
    if (value.isInteger && (type.qualifiers & fixed)
            && item.kind != Node.Kind.uninitialized) {
        declared.range = value.range;
        if (value.isConstant)
            declared.constant = value.constant;
        else {
            declared.initializer = parts.initializer;
            declared.instance = reading.source.instance;
        }
    }
    const local = reading.elaboration.addLocal(declared);
    reading.elaboration
        .bind(reading.source, item.memberSlot, Meaning(local));
}


// Whether `type` is a number, or an array of static size of numbers.
private bool isArithmeticOnly(ref TypeTable types, in Type type)
    @safe nothrow pure
{
    import snakebite.frontends.rules.typeconversions: isArithmetic;

    // Not `auto`, which is `const` here: the loop goes to the elements.
    Type element = type;
    while (types.kindOf(element) == TypeTable.Kind.staticArray)
        element = types.nextOf(element);
    return element.isBasic && element.basic.isArithmetic
        && element.basic != BasicType.bool_;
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
    const inner = qualifiersOfInferred(reading, reading.firstChild(node));
    if (inner.isNull)
        return inner;
    if (inner.get != Qualifiers.none)
        reading.notImplemented(node, "a variable with two qualifiers");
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


// The value of a variable of `type` that the text gives none.
private Value initialOf(Reading)(ref Reading reading, in Type type) {
    import snakebite.frontends.rules.properties: initialBits;

    // `auto`: it gets the qualifiers.
    auto value = type.isBasic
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
                reading.elaboration.fileNameOf(reading.source, node),
                reading.elaboration.lineOf(reading.source, node),
            );
        }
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
    const parts = reading.parts!ForParts(node);
    // `auto`: the loop comes after it.
    auto result = Flow.of(falling);
    if (!reading.isAbsent(parts.initializer)) {
        result = statement(reading, parts.initializer);
        if (!reading.isInvalid && !result.possible.falls)
            reading.notImplemented(
                parts.initializer,
                "a `for` whose first statement does not end",
            );
    }
    const increment = reading.isAbsent(parts.increment)
        ? NodeIndex.init
        : parts.increment;
    result.follow(
        loopWithTest(reading, parts.condition, increment, parts.body_),
    );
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
    import snakebite.frontends.rules.checking: stopAtTemplate;

    Loop loop;
    const start = reading.numInstructions;
    const beforeCondition = reading.mark;
    const truth = reading.isAbsent(condition)
        ? Truth.alwaysTrue
        : branchOn(
            reading,
            condition,
            /*jumpWhen*/ false,
            loop.breaks,
            ConditionOf.loop,
        ).truth;
    // `auto`: the parts of the loop add to it.
    auto result = flowSince(reading, beforeCondition);

    Flow flow;
    // Reads the increment; dmd counts what it throws also when no path
    // reaches it.
    void readIncrement() {
        const beforeIncrement = reading.mark;
        discarded(reading, increment);
        stopAtTemplate(reading, increment);
        if (reading.canThrowSince(beforeIncrement))
            flow.addThrow;
    }
    void iterate() {
        flow = loopBody(reading, body_, loop);
        const isRepeated = flow.possible.falls || flow.possible.continues;
        reading.resolveHere(loop.continues);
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
    reading.resolveHere(loop.breaks);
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
    const parts = reading.parts!DoParts(node);

    Loop loop;
    const start = reading.numInstructions;
    const flow = loopBody(reading, parts.body_, loop);
    reading.resolveHere(loop.continues);

    CodeWriter.PendingJumps again;
    Truth truth;
    bool canThrow;
    void readCondition() {
        const beforeCondition = reading.mark;
        truth = branchOn(
            reading,
            parts.condition,
            /*jumpWhen*/ true,
            again,
            ConditionOf.loop,
        ).truth;
        canThrow = reading.canThrowSince(beforeCondition);
    }
    const isTested = flow.possible.falls || flow.possible.continues;
    if (isTested)
        readCondition;
    else {
        reading.readUnreachable(&readCondition);
        again = CodeWriter.PendingJumps.init;
    }
    if (isTested && truth == Truth.alwaysTrue)
        reading.jump(start);
    reading.resolve(again, start);
    reading.resolveHere(loop.breaks);
    const possible = Exits(
        falls: flow.possible.breaks || (isTested && truth != Truth.alwaysTrue),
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
    );
}


private void returnStatement(Reading)(ref Reading reading, in NodeIndex node) {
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
        // A function that returns nothing can return an expression that gives
        // nothing. The value of a comma expression is used here, and D does
        // not permit that.
        const isComma = reading.node(operand).kind == Node.Kind.comma;
        const type = discarded(reading, operand).value.type;
        if (isComma || !type.isAny(BasicType.void_))
            reading.invalid;
        reading.returnVoid;
        return;
    }
    if (isInferred) {
        // `auto`: it gets the type of the function.
        auto value = expression(reading, operand);
        if (reading.isInvalid)
            return;
        if (!returned.isNull && value.type != returned.get)
            value = asReturned(reading, node, value, returned.get);
        const type = value.type;
        if (returned.isNull) {
            reading.infersType = true;
            returned = type;
            reading.findings.returnType = returned;
        }
        if (type.isAny(BasicType.void_)) {
            reading.returnVoid;
            return;
        }
        if (Reading.hasCode)
            checkType(*reading.elaboration, reading.source, node, type);
        stopIfReturnShared(reading, value, operand);
        returnValue(reading, node, value);
        return;
    }
    if (reading.returnsPlace)
        return returnValue(reading, node, anyOperand(reading, operand));
    const value = converted(reading, operand, returned.get);
    if (reading.isInvalid)
        return;
    stopIfReturnShared(reading, value, operand);
    returnValue(reading, node, value);
}


// Stops a run that comes to the `return` of `value`, the one of the expression
// at `node`, if it is an array that something else can use after the call: see
// `stopIfShared`. Nothing uses a variable of the function then.
private void stopIfReturnShared(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.arrays: stopIfShared;

    const isOwn = value.isVariable
        && reading.node(node).kind == Node.Kind.slot;
    const isArray = !value.type.isBasic
        && reading.elaboration.kindOf(value.type)
            == TypeTable.Kind.staticArray;
    if (isArray && !isOwn)
        stopIfShared(reading, value, node);
}


// `value`, which the `return` at `node` has, as one of `returned`: the type
// that the `return` statements before it gave the function.
private Value asReturned(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value value,
    in Type returned,
) {
    import snakebite.frontends.rules.expressions: implicitlyConverted;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    const isKept = value.type.isNumber && returned.isNumber
        && conversionOf(*reading.elaboration, value.type, returned)
            != Match.none;
    // D can give the function the type of the later value: the code before this
    // has the first type.
    if (!isKept)
        reading.notImplemented(node, "the type of this function");
    return implicitlyConverted(reading, value, returned, node);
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
        final switch (value.points) with (Owner) {
            case function_:
                reading.invalid;
                return;
            case unknown:
                reading.notImplemented(
                    node,
                    "a function that returns the address of what a call gives",
                );
            case caller:
                if (reading.isWrittenSafe) {
                    reading.invalid;
                    return;
                }
                // D infers that the parameter is a `return` one, so the
                // function can still be `@safe`.
                reading.findings.givesArgument = true;
                break;
            case other:
                break;
        }
        reading.returnValue(value);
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
    reading.noteReturned(value);
    reading.returnLast(address, TypeFacts.pointer.size);
}
