module snakebite.frontends.rules.foreachloops;


// `foreach`. The program runs one over an array or over a range of numbers.
private:


import snakebite.backends.bytecode.vm: IndexBase;
import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.bound: Bound;
import snakebite.frontends.rules.elaboration: Local;
import snakebite.frontends.rules.entities: Entity;
import snakebite.frontends.rules.jumps:
    endBlock, endTarget, resolveContinues, startTarget, Target;
import snakebite.frontends.rules.lifetimes:
    begin, beginExpression, construct, endExpression, StoredValue;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.operators: Operands, writeArithmetic;
import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.statements:
    exitsOfLoop, Flow, flowSince, overSequence, qualifiersOfInferred, statement;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Addressable, Truth, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, ForeachParts, isIntegerOrVoid, Operator, ParameterParts,
    Qualifiers;
import std.typecons: Nullable, nullable;


package Flow foreachStatement(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const parts = reading.parts!ForeachParts(node);
    const firstLive = reading.numLives;
    const visible = reading.visible;
    // `auto`: the end of the scope is after it.
    auto result = reading.isAbsent(parts.end)
        ? overItems(reading, node, parts)
        : overNumbers(reading, node, parts);
    if (reading.isInvalid)
        return Flow.init;
    result.endScope(reading, firstLive);
    endBlock(reading, visible);
    return result;
}


// What the counter of a loop does. As dmd, the loop from the last value to the
// first one takes one from the counter in the test.
private struct Counter {
    // The counter exists when evaluation of the bounds can finish.
    private Value value;
    // The variable that the counter goes to, or null when the loop goes down to
    // zero.
    private Nullable!Value limit;
    private bool isReverse;
}


// Writes a loop with `counter`. `declareVariables` gives the variables of the
// loop their values, before the statement at `body_`. `flow` has the exits of
// what is before the loop, and the result those of the loop too.
private Flow counted(Reading, Declare)(
    ref Reading reading,
    in Counter counter,
    in NodeIndex body_,
    Flow flow,
    scope Declare declareVariables,
) {
    // D has no `++` for a `bool`.
    if (counter.value.basic == BasicType.bool_) {
        reading.invalid;
        return Flow.init;
    }
    scope inLoop = reading.startLoop;
    const target = startTarget(reading, Target.Kind.loop);
    const start = reading.numInstructions;
    CodeWriter.PendingJumps toEnd;
    const one = Value.ofConstant(/*constant*/ 1, counter.value.basic);
    const isDown = counter.isReverse;
    const hasBounds = !counter.value.isUnreachable;
    if (hasBounds && isDown && counter.limit.isNull) {
        reading.addPending(toEnd, reading.branch(
            /*jumpWhen*/ false,
            counter.value.place,
            reading.factsOf(counter.value.type).size,
        ));
    } else if (hasBounds)
        testCounter(reading, counter, toEnd);
    void step(in Operator operator) {
        writeArithmetic(
            reading,
            operator,
            Operands(counter.value, one),
            CodeWriter.Destination(counter.value.place),
        );
    }
    if (hasBounds && isDown)
        step(Operator.subtract);

    const outer = reading.visible;
    const firstLive = reading.numLives;
    const beforeVariables = reading.mark;
    declareVariables();
    if (reading.isInvalid)
        return Flow.init;
    // `auto`: the end of the loop changes it.
    auto inside = flowSince(reading, beforeVariables);
    inside.follow(statement(reading, body_));
    inside.endScope(reading, firstLive);
    endBlock(reading, outer);
    const isContinued = resolveContinues(reading, target);
    if (hasBounds && (inside.possible.falls || isContinued)) {
        if (!isDown)
            step(Operator.add);
        reading.jump(start);
    }
    reading.resolveHere(toEnd);
    inside.possible.breaks = endTarget(reading, target);
    flow.follow(Flow(
        exitsOfLoop(inside.possible, Truth.unknown),
        exitsOfLoop(inside.assumed, Truth.unknown),
    ));
    return flow;
}


// Writes the jump that ends the loop.
private void testCounter(Reading)(
    ref Reading reading,
    in Counter counter,
    ref CodeWriter.PendingJumps toEnd,
) {
    static if (Reading.hasCode) {
        import snakebite.backends.bytecode.vm: CompareKind, Comparison;
        import snakebite.frontends.rules.types: factsOf;

        const facts = counter.value.basic.factsOf;
        reading.addPending(toEnd, reading.branchOnComparison(
            counter.isReverse ? Comparison.greaterThan : Comparison.lessThan,
            facts.isUnsigned ? CompareKind.unsigned : CompareKind.signed,
            /*jumpWhen*/ false,
            counter.value.place,
            counter.limit.get.place,
            facts.size,
        ));
    }
}


// A new variable of the frame with `value`, which no name of the source is of.
private Value hidden(Reading)(ref Reading reading, in Value value) {
    if (value.isUnreachable)
        return value;
    const place = reading.reserveVariable(reading.factsOf(value.type));
    reading.store(value, place);
    // `auto`: it gets what it refers to.
    auto variable = Value.ofStorage(place, value.type);
    variable.points = value.points;
    return variable;
}


// `foreach (a; first .. end)`.
private Flow overNumbers(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in ForeachParts parts,
) {
    import snakebite.frontends.rules.conversions: folded;
    import snakebite.frontends.rules.expressions: anyOperand;

    const start = reading.mark;
    beginExpression(reading);
    // `auto`: it can become a value of the type of the variable.
    auto first = anyOperand(reading, parts.subject);
    if (reading.isInvalid)
        return Flow.init;
    // The end can change what the first value is of.
    if (!first.isConstant)
        first = reading.owned(reading.settled(first));
    // `auto`: as `first`.
    auto end = anyOperand(reading, parts.end);
    if (reading.isInvalid)
        return Flow.init;
    if (!first.basic.isIntegerOrVoid || !end.basic.isIntegerOrVoid)
        reading.notImplemented(
            node,
            "a `foreach` over a range of values that are not integers",
        );
    // dmd folds the two before it converts them.
    first = folded(first);
    end = folded(end);
    const type = typeOfNumbers(reading, parts, first, end);
    if (reading.isInvalid)
        return Flow.init;

    const isReverse = reading.node(parts.form).foreachUse.isReverse;
    Counter counter;
    counter.isReverse = isReverse;
    const range = rangeOfNumbers(first, end);
    const initial = isReverse ? end : first;
    const limit = isReverse ? first : end;
    if (initial.isUnreachable || limit.isUnreachable) {
        reading.drop(initial);
        reading.drop(limit);
        counter.value = initial.withoutStorage;
        counter.limit = limit.withoutStorage;
    } else {
        counter.value = hidden(reading, initial);
        counter.limit = hidden(reading, limit);
    }
    endExpression(reading, reading.firstTemporary, node);
    const before = flowSince(reading, start);

    const isRef = reading.node(parts.variable).passedAs.isRef;
    return counted(reading, counter, parts.body_, before, {
        // dmd takes it as a temporary there.
        reading.addVariable(/*canCaseSkip*/ true);
        if (isRef && type != counter.value.type)
            reading.notImplemented(
                parts.variable,
                "this `ref` variable of a `foreach`",
            );
        else
            declareCounter(
                reading,
                parts.variable,
                type,
                counter.value,
                range,
                /*isTemporary*/ true,
            );
    });
}


// What dmd knows of the values from `first` up to the one before `end`, or
// null.
private Nullable!Range rangeOfNumbers(in Value first, in Value end)
    @safe @nogc nothrow pure
{
    const least = first.range.least;
    const greatest = end.range.greatest;
    return least <= greatest
        ? Range(
            least,
            greatest - Bound.notNegative(1),
            first.range.isExact && end.range.isExact,
        ).nullable
        : Nullable!Range.init;
}


// The type of the variable of the loop. `first` and `end` get the type that
// the counter has.
private Type typeOfNumbers(Reading)(
    ref Reading reading,
    in ForeachParts parts,
    ref Value first,
    ref Value end,
) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.expressions: castTo, implicitlyConverted;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const typeNode = reading.parts!ParameterParts(parts.variable).type;
    const qualifiers = qualifiersOfInferred(reading.source, typeNode);
    if (!qualifiers.isNull) {
        const type = commonNumbers(reading, first, end, parts.subject);
        return elaboration.qualified(type, qualifiers.get);
    }
    const type = typeAt(*elaboration, reading.source, typeNode);
    if (type.isNull || !type.get.basicOfValues.isIntegerOrVoid
            || type.get.isAny(BasicType.void_)) {
        if (!type.isNull)
            reading.notImplemented(typeNode, "this type of a loop variable");
        reading.invalid;
        return Type(BasicType.void_);
    }
    first = implicitlyConverted(reading, first, type.get, parts.subject);
    if (reading.isInvalid)
        return type.get;
    if (isPastLast(reading, end, type.get, parts.end))
        first = castTo(reading, first, end.basic);
    else
        end = implicitlyConverted(reading, end, type.get, parts.end);
    return type.get;
}


// The common type of `first` and `end`, the bounds of a range with a variable
// that has no type in the text. `node` is the one of `first`. dmd gives the
// counter the type of the end, and `first` gets that type too.
private Type commonNumbers(Reading)(
    ref Reading reading,
    ref Value first,
    ref Value end,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.conversions: isKeptBeside;
    import snakebite.frontends.rules.expressions: castTo, implicitlyConverted;
    import snakebite.frontends.rules.operators: BoolOperands, unified;
    import snakebite.frontends.rules.commontypes: withMerged;

    if (first.type == end.type)
        return first.type;
    if (!end.type.isBasic && isKeptBeside(end.type, first.type)) {
        const isOneEnum = first.type.unqualified == end.type.unqualified;
        const type = isOneEnum
            ? withMerged(first.type, end.type)
            : end.type.plain;
        const counted = end.type.unqualified;
        const start = isOneEnum || isKeptBeside(first.type, end.type)
            ? first
            : castTo(reading, first, end.basic);
        first = implicitlyConverted(reading, start, counted, node);
        end = end.reinterpreted(counted);
        return type;
    }
    const both =
        unified(reading, Operands(first, end), BoolOperands.promoted);
    const common = Type(both.left.basic);
    first = both.left.reinterpreted(common);
    end = both.right.reinterpreted(common);
    return common;
}


// Whether `end` is no value of `type`, but the one before it is: the last value
// of the variable is before the end. The counter then has the type of `end`.
private bool isPastLast(Reading)(
    ref Reading reading,
    in Value end,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.conversions: implicitConversion;
    import snakebite.frontends.rules.value: Targets;

    alias refused = Targets.Answer.refused;

    const basic = type.basicOfValues;
    if (!type.isBasic || end.basic == basic
            || implicitConversion(end, basic) != refused)
        return false;
    if (!end.isConstant)
        reading.notImplemented(
            node,
            "the end of a range that is not of the type of the variable",
        );
    const last = Value.ofConstant(end.constant - 1, end.basic);
    return implicitConversion(last, basic) != refused;
}


// Binds the source variable to the counter for `ref` or declares a copy.
private void declareCounter(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
    in Value counter,
    in Nullable!Range range,
    in bool isTemporary,
) {
    if (reading.node(node).passedAs.isRef && counter.isUsable)
        declareLocal(reading, node,
            Local(type, counter.place, Local.Reference.none, isTemporary),
        );
    else
        declareNumber(reading, node, type, counter, range, isTemporary);
}


// Declares the variable at `node` with the value of the counter as one of
// `type`. `range` is what is known of that value, or null. `isTemporary` is as
// in `Local`.
private void declareNumber(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
    in Value counter,
    in Nullable!Range range,
    in bool isTemporary,
) {
    import snakebite.frontends.rules.expressions: castTo;
    import snakebite.frontends.rules.functions: checkInout;

    enum fixed =
        Qualifiers.const_ | Qualifiers.immutable_ | Qualifiers.inout_;

    checkInout(reading, type, node);
    if (reading.isInvalid)
        return;
    const value = castTo(reading, counter, type.basicOfValues);
    const place = reading.reserveVariable(reading.factsOf(type));
    reading.store(value, place);
    // `auto`: it gets its range.
    auto local = Local(type, place, Local.Reference.none, isTemporary);
    // dmd uses the range only of a variable that cannot change.
    if (type.qualifiers & fixed)
        local.range = range;
    declareLocal(reading, node, local);
}


// The variable of the loop at `node` is a value of `type` at `place`.
private void declareAt(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
    in size_t place,
    in bool isRef = false,
) {
    const reference = isRef ? Local.Reference.ref_ : Local.Reference.none;
    declareLocal(reading, node, Local(type, place, reference));
}


private void declareLocal(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Local local,
) {
    const slot = reading.node(node).memberSlot;
    reading.elaboration.addLocal(reading.source, slot, local);
}


// `foreach (a; b)` or `foreach (index, a; b)`, where `b` is an array or a
// sequence.
private Flow overItems(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in ForeachParts parts,
) {
    import snakebite.frontends.rules.entities: lengthOf, valueOf;
    import snakebite.frontends.rules.expressions: castTo;
    import snakebite.frontends.rules.functions: checkInout;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const start = reading.mark;
    beginExpression(reading);
    const entity = itemsOf(reading, parts);
    if (reading.isInvalid)
        return Flow.init;
    if (!entity.isValue && entity.meaning.isSequence)
        return overSequence(reading, node, parts, entity.meaning);
    const own = valueOf(reading, entity, parts.subject);
    if (!own.isTypedOperand)
        reading.invalid;
    if (!reading.isInvalid)
        checkInout(reading, own.type, node);
    if (reading.isInvalid)
        return Flow.init;
    const subject = reading.withoutEnum(own);
    const kind = elaboration.kindOf(subject.type);
    const isArray = kind == TypeTable.Kind.staticArray;
    if (!isArray && kind != TypeTable.Kind.dynamicArray)
        reading.notImplemented(node, "a `foreach` over a value of this type");
    const slice = hidden(
        reading,
        isArray ? sliceOf(reading, subject, node) : subject,
    );
    if (reading.isInvalid)
        return Flow.init;
    endExpression(reading, reading.firstTemporary, node);

    const isReverse = reading.node(parts.form).foreachUse.isReverse;
    const hasIndex = !reading.isAbsent(parts.second);
    const indexType = hasIndex
        ? typeOfIndex(reading, parts.variable, subject.type)
        : Type(BasicType.ulong_);
    if (reading.isInvalid)
        return Flow.init;
    const size = lengthOf(reading, slice);
    // As in dmd, the counter has the type of the index, and so has the length:
    // `ubyte` counts no element of an array with 256 of them.
    const length = indexType.isAny(BasicType.ulong_)
        ? size
        : hidden(reading, castTo(reading, size, indexType.basicOfValues));
    Counter counter;
    counter.isReverse = isReverse;
    const initial = isReverse || length.isUnreachable
        ? length
        : Value.ofConstant(/*constant*/ 0, length.basic);
    counter.value = hidden(reading, initial);
    if (!isReverse)
        counter.limit = length;
    const before = flowSince(reading, start);

    const variable = hasIndex ? parts.second : parts.variable;
    return counted(reading, counter, parts.body_, before, {
        declareElement(reading, variable, slice, counter.value);
        reading.addVariable(/*canCaseSkip*/ false);
        if (hasIndex && !reading.isInvalid)
            declareIndex(
                reading,
                parts.variable,
                indexType,
                subject.type,
                counter.value,
            );
    });
}


// What the `foreach` with `parts` goes over. The elements of an array literal
// get the type of the variable when the text has one.
private Entity itemsOf(Reading)(ref Reading reading, in ForeachParts parts) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.entities: entityOf;
    import snakebite.frontends.rules.expressions: converted;
    import snakebite.frontends.rules.mixins: unmixed;
    import snakebite.frontends.syntax.representation: Node;
    import std.range: walkLength;

    const subject = unmixed(reading, parts.subject);
    if (reading.node(subject).kind != Node.Kind.arrayLiteral)
        return entityOf(reading, subject);
    const variable =
        reading.isAbsent(parts.second) ? parts.variable : parts.second;
    const typeNode = reading.parts!ParameterParts(variable).type;
    const hasType = qualifiersOfInferred(reading.source, typeNode).isNull;
    if (reading.node(variable).passedAs.isRef || !hasType)
        return entityOf(reading, subject);
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const element = typeAt(*elaboration, reading.source, typeNode);
    if (element.isNull)
        return Entity(reading.invalid);
    const length = reading.children(subject).walkLength;
    // The type of an array with no element has no effect.
    const type = length == 0
        ? elaboration.arrayOf(element.get)
        : elaboration.staticArrayOf(element.get, length);
    return Entity(converted(reading, subject, type));
}


// The static array `array` of the expression at `node` as a slice.
private Value sliceOf(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: sliceOfArray;

    // A value with no place gets one for the time of the loop.
    // Not `auto`, which is `const` here: it gets an address.
    Value kept = array.hasAddress && !array.isConstant
        ? array
        : hidden(reading, array);
    kept.addressable = Addressable.yes;
    return sliceOfArray(reading, kept, node);
}


// Declares the variable at `node` for the element `index` of `slice`.
private void declareElement(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value slice,
    in Value index,
) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.expressions: castTo;
    import snakebite.frontends.rules.functions: checkInout, checkType;
    import snakebite.frontends.rules.types: isCharacter;
    import snakebite.native.value: TypeFacts;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const element = elaboration.nextOf(slice.type);
    const typeNode = reading.parts!ParameterParts(node).type;
    const qualifiers = qualifiersOfInferred(reading.source, typeNode);
    // Not `auto`, which is `const` here: the text can have another one.
    Type type = qualifiers.isNull
        ? element
        : elaboration.qualified(element, qualifiers.get);
    if (qualifiers.isNull) {
        const given = typeAt(*elaboration, reading.source, typeNode);
        if (given.isNull) {
            reading.invalid;
            return;
        }
        type = given.get;
    }
    checkType(*elaboration, reading.source, node, type);
    checkInout(reading, type, node);
    if (reading.isInvalid)
        return;
    const from = element.basicOfValues;
    const to = type.basicOfValues;
    if (from != to && from.isCharacter && to.isCharacter)
        reading.notImplemented(node, "a `foreach` that decodes characters");

    const isRef = reading.node(node).passedAs.isRef;
    const counter = reading.settled(castTo(reading, index, BasicType.ulong_));
    const canFind = !slice.isUnreachable && !counter.isUnreachable;
    if (isRef) {
        if (type.unqualified != element.unqualified)
            reading.notImplemented(
                node,
                "this `ref` variable of a `foreach`",
            );
        if (elaboration.qualified(type, element.qualifiers) != type) {
            reading.invalid;
            return;
        }
        const address = reading.reserveVariable(TypeFacts.pointer);
        if (canFind)
            storeElementAddress(reading, address, slice, counter, element);
        declareAt(reading, node, type, address, /*isRef*/ true);
        return;
    }
    beginExpression(reading);
    // `auto`: it gets what it refers to.
    auto own = Value.unreachableStorage(element);
    if (canFind) {
        const address = reading.reserveTemporary(TypeFacts.pointer);
        storeElementAddress(reading, address, slice, counter, element);
        own = Value.ofStorage(CodeWriter.placeBehind(address), element);
    }
    own.points = slice.points;
    declareCopy(reading, node, own, type);
}


private void storeElementAddress(Reading)(
    ref Reading reading,
    in size_t address,
    in Value slice,
    in Value counter,
    in Type element,
) {
    reading.loadElementAddress(
        address,
        IndexBase.slice,
        slice.place,
        reading.factsOf(element).size,
        counter.place,
    );
}


// Declares the variable at `node`, of the type `type`, with a copy of `own` as
// its value.
private void declareCopy(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value own,
    in Type type,
) {
    import snakebite.frontends.rules.arrays: hasStructs;
    import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
    import snakebite.frontends.rules.expressions: implicitlyConverted;
    import snakebite.frontends.rules.lifetimes:
        destroy, finishCopy, isCopied, isDestroyed;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const value = implicitlyConverted(reading, own, type, node);
    if (reading.isInvalid)
        return;
    const place = reading.reserveVariable(reading.factsOf(type));
    const variable = StoredValue(type, place, node);
    // While dmd compiles, the variable and the element are one array.
    const isShared = elaboration.kindOf(type) == TypeTable.Kind.staticArray
        && !hasStructs(elaboration.types, type);
    if (isShared)
        stopNext(reading, node, StoppedOperation.sharedArray);
    if (value.isUnreachable) {
        // D checks the copy and end of the variable even in this loop.
        reading.uncoded({
            if (isCopied(reading, type))
                finishCopy(reading, variable);
            if (isDestroyed(reading, type))
                destroy(reading, variable);
        });
    } else
        construct(reading, value, place, node);
    endExpression(reading, reading.firstTemporary, node);
    if (!value.isUnreachable)
        begin(reading, variable);
    declareAt(reading, node, type, place);
}


// Declares the variable at `node` of a loop over a sequence for `item`, an item
// of the sequence. The name of the variable means the item before that: it is
// another name for something that has no value and for a constant.
package void declareItem(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Meaning item,
) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.entities: itemValue;
    import snakebite.frontends.rules.functions: checkInout, checkType;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const typeNode = reading.parts!ParameterParts(node).type;
    const isRef = reading.node(node).passedAs.isRef;
    if (!item.isLocal && !item.isVariable) {
        if (item.isField || item.isRuntime)
            reading.notImplemented(node, "a loop over such a sequence");
        // D has no reference to what has no place.
        if (isRef)
            reading.invalid;
        else if (!reading.isAbsent(typeNode))
            reading.notImplemented(
                node,
                "a type for a constant or a name in a sequence",
            );
        return;
    }
    const qualifiers = qualifiersOfInferred(reading.source, typeNode);
    if (isRef) {
        if (qualifiers.isNull || qualifiers.get != Qualifiers.none)
            reading.notImplemented(node, "a `ref` to an item with a type");
        if (!item.isLocal)
            reading.notImplemented(node, "a `ref` to a variable of a module");
        // `auto`: it is a second variable at the same place.
        auto local = elaboration.locals[item.local];
        local.isTemporary = false;
        declareLocal(reading, node, local);
        return;
    }
    beginExpression(reading);
    const own = itemValue(reading, item, node);
    if (!own.isUsable)
        reading.invalid;
    if (reading.isInvalid)
        return;
    const type = qualifiers.isNull
        ? typeAt(*elaboration, reading.source, typeNode)
        : elaboration.qualified(own.type, qualifiers.get).nullable;
    if (type.isNull) {
        reading.invalid;
        return;
    }
    checkType(*elaboration, reading.source, node, type.get);
    checkInout(reading, type.get, node);
    if (reading.isInvalid)
        return;
    declareCopy(reading, node, own, type.get);
    reading.addVariable(/*canCaseSkip*/ false);
}


// The type of the index of an element of a value of the type `subject`, which
// the variable at `node` gets.
private Type typeOfIndex(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type subject,
) {
    import snakebite.frontends.rules.compiletime: typeAt;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const typeNode = reading.parts!ParameterParts(node).type;
    const qualifiers = qualifiersOfInferred(reading.source, typeNode);
    if (!qualifiers.isNull)
        return elaboration
            .qualified(Type(BasicType.ulong_), qualifiers.get);
    const type = typeAt(*elaboration, reading.source, typeNode);
    if (type.isNull || !type.get.basicOfValues.isIntegerOrVoid
            || type.get.isAny(BasicType.void_)) {
        reading.invalid;
        return Type(BasicType.void_);
    }
    const isCovered = elaboration.kindOf(subject)
            != TypeTable.Kind.staticArray
        || rangeOfIndex(reading, subject).fits(type.get.basicOfValues);
    if (!isCovered)
        reading.invalid;
    return type.get;
}


// What dmd knows of the index of an element of a value of the static array
// `subject`. For an array with no elements the greatest one is that of `ulong`.
private Range rangeOfIndex(Reading)(
    ref Reading reading,
    in Type subject,
) {
    return Range(
        Bound.zero,
        Bound.notNegative(reading.elaboration.lengthOf(subject) - 1),
    );
}


// Declares the variable at `node` for the index `index` of an element of a
// value of the type `subject`.
private void declareIndex(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
    in Type subject,
    in Value index,
) {
    const isKnown = reading.elaboration.kindOf(subject)
        == TypeTable.Kind.staticArray;
    declareCounter(
        reading,
        node,
        type,
        index,
        isKnown
            ? rangeOfIndex(reading, subject).nullable
            : Nullable!Range.init,
        /*isTemporary*/ false,
    );
}
