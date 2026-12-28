module snakebite.frontends.rules.lifetimes;


// When the code copies a value of a struct and when it destroys one. The owner
// of a value destroys it: a variable at the end of its scope, a parameter at
// the end of the function that has it, and a value that no variable gets at the
// end of the full expression that makes it.
private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.functions: Finding, isBroken;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Addressable, Value;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, ConditionalParts;
import snakebite.language.control.protection: EndFlag;
import snakebite.language.traversal.expressionend: FullExpressionEnd;
import std.typecons: Flag, Nullable;


// A value in storage. `node` is of the code that makes it, for an error.
package struct StoredValue {
    package Type type;
    package size_t place;
    package NodeIndex node;

    // The value of the field `field` of this struct.
    package StoredValue ofField(Field)(in Field field) const
        @safe @nogc nothrow pure
    {
        const offset = cast(size_t) field.offset;
        return StoredValue(
            field.type,
            CodeWriter.placeAfter(place, offset),
            node,
        );
    }
}


// An arm of a `?:` for the end of a value that is made in it.
package struct Arm {
    // The frame slot, one byte, that keeps the condition of the `?:`: see
    // `snakebite.language.control.protection.isConditionKept`.
    package size_t condition;
    // Whether it is the arm for a condition that is true.
    package bool isFirst;
}


// A value that the function has to destroy, or the statement of a guard that it
// has to run at the end of the scope.
package struct Live {
    package enum State : ubyte {
        // It ends with the scope or with the full expression that has it.
        owned,
        // The full expression made it, and nothing took it yet.
        unowned,
        // What took it destroys it: a variable, or a function that got it as
        // an argument.
        moved,
    }

    package StoredValue value;
    package State state;
    // Whether this is the variable that is the result of the function: the
    // caller destroys it, and the function only for an exception.
    package bool isResult;
    // The number of the guard in the function, or null for a value.
    package Nullable!uint guard;
    // An exception from this instruction on ends the value. Null while the code
    // did not make the whole value.
    package Nullable!size_t firstProtected;
    // An exception from this instruction on does not, for a value that is an
    // argument of a call.
    package Nullable!size_t endProtected;
    // The arms that the value is made in, the outermost first. Empty for a
    // value that each path of the full expression makes.
    package const(Arm)[] arms;
    // The frame slot with the `EndFlag` of the value, or null when the
    // expression has no `?:` around the value.
    package Nullable!size_t endFlag;
    // The frame slot that says whether the program came to `endProtected`: dmd
    // has a variable for it, `__gate`. It is null when `endFlag` is.
    package Nullable!size_t isPassed;
    // The instruction that makes the value while it has no place.
    private Nullable!size_t _instruction;

    // Whether this is `other`, a value that nothing took yet.
    package bool isNewOne(in Value other) const @safe @nogc nothrow pure {
        if (state != State.unowned)
            return false;
        return _instruction.isNull
            ? other.isAt(value.place)
            : other.isResult && other.instruction == _instruction.get;
    }

    // Whether dmd has a variable for the value that the full expression
    // destroys.
    package bool isVariable() const @safe @nogc nothrow pure {
        return state != State.moved || !endProtected.isNull;
    }

    // The value gets the place `place`.
    package void moveTo(in size_t place) @safe @nogc nothrow pure {
        value.place = place;
        _instruction.nullify;
    }
}


// What the values of a type do when they are copied and when they end.
private struct Lifetime {
    private bool isCopied;
    private bool isDestroyed;

    private bool isPlain() const @safe @nogc nothrow pure {
        return !isCopied && !isDestroyed;
    }
}


private Lifetime lifetimeOf(Reading)(ref Reading reading, in Type type) {
    import snakebite.frontends.rules.layouts: aggregateIn;

    const aggregate = aggregateIn(*reading.elaboration, type);
    return aggregate is null
        ? Lifetime.init
        : Lifetime(aggregate.hasPostblit, aggregate.hasDestructor);
}


// Whether a copy or the end of a value of `type` runs code.
package bool hasLifetime(Reading)(ref Reading reading, in Type type) {
    return !lifetimeOf(reading, type).isPlain;
}


// Whether a copy of a value of `type` runs code.
package bool isCopied(Reading)(ref Reading reading, in Type type) {
    return lifetimeOf(reading, type).isCopied;
}


// Whether `value` is a literal that D gives no address: dmd gives a variable to
// one with a destructor.
package bool isPlainLiteral(Reading)(ref Reading reading, in Value value) {
    return value.isLiteral && !isDestroyed(reading, value.type);
}


// Whether the end of a value of `type` runs code.
package bool isDestroyed(Reading)(ref Reading reading, in Type type) {
    return lifetimeOf(reading, type).isDestroyed;
}


// Whether the code up to here made the whole value.
package alias IsComplete = Flag!"IsComplete";


// The code at `node` made `value`, which nothing has yet. dmd destroys the
// values of a full expression in the opposite order of these calls. Its
// semantic pass (`addDtorHook` in `expressionsem.d`) gives each value a
// temporary, and its glue code (`Dsymbol_toElem` in `e2ir.d`) adds the
// temporary to the values to destroy after the code of its initial value. So a
// literal comes after what is in it. The temporary for a constructor starts
// with the initial value of the type, so it comes before the arguments of the
// constructor. The value needs no end before the code up to
// `Reading.startProtection` made it.
package void addUnowned(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
    in IsComplete isComplete = IsComplete.yes,
) {
    if (reading.isInvalid || value.isShared || value.isConstant
            || !isDestroyed(reading, value.type))
        return;
    // `auto`: it can get an instruction.
    auto live = Live(
        StoredValue(value.type, /*place*/ 0, node),
        Live.State.unowned,
    );
    if (isComplete)
        live.firstProtected = reading.numInstructions;
    if (value.isResult)
        live._instruction = value.instruction;
    else
        live.value.place = value.place;
    if (reading.isConditional) {
        live.endFlag = reading.temporary(BasicType.ubyte_);
        write(reading, EndFlag.waiting, live.endFlag.get);
        live.isPassed = reading.temporary(BasicType.bool_);
        reading.loadFlag(live.isPassed.get, false);
    }
    reading.addLive(live);
}


// Writes `flag` to the frame at `place`.
private void write(Reading)(
    ref Reading reading,
    in EndFlag flag,
    in size_t place,
) {
    reading.store(Value.ofConstant(flag, BasicType.ubyte_), place);
}


// `value`, which the full expression made, gets the state `state`.
private void take(Reading)(
    ref Reading reading,
    in Value value,
    in Live.State state,
    in NodeIndex node,
) {
    if (!reading.setState(value, state))
        stopAtUse(reading, node);
}


private noreturn stopAtUse(Reading)(ref Reading reading, in NodeIndex node) {
    reading.notImplemented(
        node,
        "a value with a destructor or a postblit in this place",
    );
}


// Makes the value at `place`, which gets an owner, from `value`: a copy when
// `value` is one of a variable, and `value` itself when it has no owner.
package void construct(Reading)(
    ref Reading reading,
    in Value value,
    in size_t place,
    in NodeIndex node,
) {
    if (reading.isInvalid)
        return;
    if (!value.isAt(place))
        reading.store(value, place);
    const lifetime = lifetimeOf(reading, value.type);
    if (lifetime.isPlain || value.isConstant)
        return;
    if (value.isShared) {
        if (lifetime.isCopied)
            finishCopy(reading, StoredValue(value.type, place, node));
    } else if (lifetime.isDestroyed)
        take(reading, value, Live.State.moved, node);
}


// As `construct`, for a field or an element of a new value.
package void constructPart(Reading)(
    ref Reading reading,
    in Value value,
    in size_t place,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.returns: isReturnedInMemory;

    // dmd copies what a function made in the storage of its caller.
    const isCopy = value.isResult && isReturnedInMemory(reading, value.type);
    const part = isCopy ? reading.settled(value) : value;
    // D gives a copy that runs code a variable, and moves that to its place
    // (`callCpCtor` in `expressionsem.d` of dmd): the postblit has the address
    // of the variable.
    const hasVariable =
        !reading.isInvalid && value.isShared && isCopied(reading, value.type);
    if (!hasVariable)
        return construct(reading, part, place, node);
    const variable = reading.temporary(value.type);
    construct(reading, part, variable, node);
    reading.copyValue(place, variable, reading.factsOf(value.type).size);
}


// `value` as the argument of a parameter that the function gets by value. The
// function destroys it.
package Value argumentOf(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    if (reading.isInvalid || value.isConstant
            || !hasLifetime(reading, value.type))
        return value;
    if (value.isShared) {
        const place = reading.temporary(value.type);
        construct(reading, value, place, node);
        return Value.ofPlace(place, value.type);
    }
    const settled = reading.settled(value);
    if (isDestroyed(reading, value.type))
        take(reading, settled, Live.State.moved, node);
    return Value.ofPlace(settled.place, value.type);
}


// `value`, in a place that stays until the end of the full expression. The
// function destroys it there if it has no owner.
package Value kept(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    if (reading.isInvalid || value.isShared || !value.isUsable)
        return value;
    const lifetime = lifetimeOf(reading, value.type);
    if (lifetime.isPlain)
        return value;
    if (value.isConstant)
        reading.notImplemented(node, "a temporary with the initial value");
    const settled = reading.settled(value);
    if (lifetime.isDestroyed) {
        take(reading, settled, Live.State.owned, node);
        reading.addDestroyedVariable;
    }
    // `auto`: something has the storage now, but the value has no address.
    auto result = Value.ofStorage(settled.place, value.type);
    result.addressable = Addressable.no;
    result.points = value.points;
    return result;
}


// Gives the variable at `target` the new value `value`. D makes the new value,
// then puts it in the place of the old one, and then destroys the old one.
package void replace(Reading)(
    ref Reading reading,
    in Value target,
    in Value value,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.returns: isReturnedInMemory;

    const lifetime = lifetimeOf(reading, target.type);
    if (lifetime.isPlain) {
        // The function that makes the value can read the old one while it
        // writes the place of its result.
        const isInMemory =
            value.isResult && isReturnedInMemory(reading, value.type);
        return isInMemory
            ? reading.store(reading.settled(value), target.place)
            : reading.store(value, target.place);
    }
    if (reading.elaboration.kindOf(target.type) == TypeTable.Kind.staticArray)
        reading.notImplemented(
            node,
            "an assignment of an array whose elements have a destructor",
        );
    const width = reading.factsOf(target.type).size;
    const next = reading.temporary(target.type);
    construct(reading, value, next, node);
    if (reading.isInvalid)
        return;
    const old = reading.temporary(target.type);
    reading.copyValue(old, target.place, width);
    reading.copyValue(target.place, next, width);
    if (lifetime.isDestroyed)
        destroy(reading, StoredValue(target.type, old, node));
}


// A full expression starts: what it makes and has to destroy comes after what
// the function has to destroy now.
package void beginExpression(Reading)(ref Reading reading) {
    reading.firstTemporary = reading.numLives;
    reading.startThrowing;
}


// The full expression ends whose first value to destroy has the number `first`.
pragma(inline, true)
package void endExpression(Reading)(
    ref Reading reading,
    in uint first,
    in NodeIndex node,
) {
    // Most expressions make nothing that has a destructor.
    if (reading.numLives != first && !reading.isInvalid)
        endMade(reading, first, node);
}


private void endMade(Reading)(
    ref Reading reading,
    in uint first,
    in NodeIndex node,
) {
    foreach (i; first .. reading.numLives)
        if (reading.live(i).state == Live.State.unowned)
            stopAtUse(reading, node);
    const start = reading.position;
    endTemporaries(reading, first, node);
    // The code for this comes from the glue code of dmd, so dmd does not
    // destroy the values of an expression while it compiles.
    reading.skipWhileCompiling(start);
}


// Destroys the values from the one with the number `first` on, the last one
// first. An exception in the expression at `node` destroys those that it made
// before.
private void endTemporaries(Reading)(
    ref Reading reading,
    in uint first,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.unwinding: IsEnding, protectTemporary;

    const numHandlers =
        reading.hasUnwinding ? reading.unwinding.numHandlers : 0;
    static if (Reading.hasCode)
        orderProtection(reading, first);
    foreach_reverse (i; first .. reading.numLives) {
        if (reading.isInvalid)
            return;
        const live = reading.live(i);
        if (live.arms.length != 0) {
            if (live.isVariable)
                endInArm(reading, live);
            continue;
        }
        const isTaken = live.state == Live.State.moved;
        const end = isTaken
            ? live.endProtected
            : Nullable!size_t(reading.numInstructions);
        if (!isTaken)
            destroy(reading, live.value);
        static if (Reading.hasCode)
            if (!end.isNull)
                protectTemporary(
                    reading,
                    live,
                    end.get,
                    isTaken ? IsEnding.no : IsEnding.yes,
                );
    }
    reading.dropLives(first);
    if (!reading.hasUnwinding || reading.unwinding.numHandlers == numHandlers)
        return;
    // dmd protects the values only when the expression has a call that can
    // throw (`toElemDtor` in `e2ir.d`): a check of an index does not count.
    if (!isBroken(reading, node, reading.throwingOfExpression))
        reading.unwinding.truncateHandlers(numHandlers);
}


// Ends `live`, a value that is made in an arm of a `?:`: destroys it if the
// program took the arm and no function that got it destroys it. An exception
// runs this code too, also one that comes after the other arm.
private void endInArm(Reading)(ref Reading reading, in Live live) {
    import snakebite.frontends.rules.unwinding: protectInArm;

    const end = reading.numInstructions;
    write(reading, EndFlag.ended, live.endFlag.get);
    const first = reading.numInstructions;
    CodeWriter.PendingJumps over;
    void skipWhen(in bool value, in size_t place) {
        reading.addPending(
            over,
            reading.branch(/*jumpWhen*/ value, place, bool.sizeof),
        );
    }
    foreach (arm; live.arms)
        skipWhen(!arm.isFirst, arm.condition);
    if (live.state == Live.State.moved)
        skipWhen(true, live.isPassed.get);
    destroy(reading, live.value);
    reading.resolveHere(over);
    static if (Reading.hasCode)
        protectInArm(reading, live, end, first);
}


// The place in the code of the arms of a `?:`, and what they make.
package struct Arms {
    // Where the code of the `?:` starts.
    private CodeWriter.Position _start;
    // Where the code of the second arm starts.
    private CodeWriter.Position _second;
    // The number of the first value to destroy that each arm makes.
    private uint _firstLive;
    private uint _secondLive;
    // The slot that keeps the condition, or null when no value needs it.
    private Nullable!size_t _condition;

    // `start` is where the code of the `?:` starts. The next instruction is the
    // first one of the first arm.
    package static Arms at(Reading)(
        ref const Reading reading,
        in CodeWriter.Position start,
    ) {
        return Arms(start, _firstLive: reading.numLives);
    }

    // The second arm starts here.
    package void startSecond(Reading)(ref const Reading reading) {
        _second = reading.position;
        _secondLive = reading.numLives;
    }

    // The code that gives the second arm its value is complete, and no result
    // in it waits for a place.
    package void endSecond(Reading)(ref Reading reading) {
        // Most arms make nothing that has a destructor.
        if (reading.numLives != _firstLive && !reading.isInvalid
                && hasVariableFrom(reading, _firstLive)) {
            _condition = reading.temporary(BasicType.bool_);
            writeAt(reading, _second, /*truth*/ false);
        }
    }

    // The code of the `?:` is complete.
    package void end(Reading)(ref Reading reading) {
        if (_condition.isNull || reading.isInvalid)
            return;
        writeAt(reading, _start, /*truth*/ true);
        foreach (i; _firstLive .. reading.numLives)
            reading.putInArm(i, Arm(_condition.get, i < _secondLive));
    }

    // dmd writes the condition one time, before both arms. Only the end of
    // their values reads it, so this code writes the condition of the first
    // arm before the `?:` and that of the second one where that starts.
    private void writeAt(Reading)(
        ref Reading reading,
        in CodeWriter.Position place,
        in bool truth,
    ) {
        const end = reading.position;
        reading.loadFlag(_condition.get, truth);
        reading.exchange(place, end);
    }
}


// Whether dmd has a variable for one of the values to destroy from the one with
// the number `first` on.
private bool hasVariableFrom(Reading)(
    ref const Reading reading,
    in uint first,
) {
    import std.algorithm.searching: any;
    import std.range: iota;

    return iota(first, reading.numLives)
        .any!(i => reading.live(i).isVariable);
}


// Whether an arm of the `?:` with the parts `parts` makes a value that the full
// expression destroys. This reads the arms one time more, so the caller asks
// only for a condition whose truth is known and that has effects.
package bool isValueInArm(Reading)(
    ref Reading reading,
    in ConditionalParts parts,
) {
    import snakebite.frontends.rules.expressions: expression;

    const before = reading.fieldsSet;
    const numBefore = reading.numDestroyedVariables;
    foreach (arm; [parts.first, parts.second])
        reading.readDropped({ expression(reading, arm); });
    reading.fieldsSet = before;
    return reading.numDestroyedVariables != numBefore;
}


// Whether dmd destroys the value for an exception: see `Live.endProtected`.
private bool isEndedByThrow(in Live live) @safe @nogc nothrow pure {
    return !live.firstProtected.isNull
        && (live.state != Live.State.moved || !live.endProtected.isNull);
}


// Gives each value from the one with the number `first` on the instruction from
// which on an exception ends it: see `endedByThrow`.
private void orderProtection(Reading)(ref Reading reading, in uint first) {
    import snakebite.language.control.protection: endedByThrow;
    import std.algorithm.iteration: filter, map;
    import std.algorithm.sorting: isSorted;
    import std.array: array;
    import std.range: iota;

    // `auto`: a range is mutable.
    auto ended = iota(first, reading.numLives)
        .filter!(i => reading.live(i).isEndedByThrow);
    auto completions = ended.map!(
        // The numbers change in an array of their own.
        i => cast(size_t) reading.live(i).firstProtected.get,
    );
    // Few expressions have a constructor with a value to destroy in it.
    if (completions.save.isSorted)
        return;
    auto starts = completions.array;
    starts.endedByThrow;
    foreach (start; starts) {
        reading.protectFrom(ended.front, start);
        ended.popFront;
    }
}


// Ends the full expression whose result, at `node`, is `value`. The result is
// the value as it is after that: D reads some results after the destructors.
package Value resultAtEnd(Reading)(
    ref Reading reading,
    in Value value,
    in FullExpressionEnd.Position position,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.lvalues: lvalueOf;
    import snakebite.frontends.rules.order: withOwnPlace;

    if (reading.isInvalid)
        return value;
    if (!reading.hasTemporaries) {
        // A function can have got the values that the expression made.
        endExpression(reading, reading.firstTemporary, node);
        return value;
    }
    const lvalue = lvalueOf(reading, value, node, reading.lastRead);
    // Not `auto`, which is `const` here: it can get another place.
    Value result = lvalue.isNull ? value : lvalue.get;
    const facts = FullExpressionEnd.Result(
        isLvalue: !lvalue.isNull,
        hasDestructors: true,
    );
    if (!result.isUsable && value.isUsable)
        reading.notImplemented(
            node,
            "a `?:` whose arms are places, with this type and values to "
                ~ "destroy",
        );
    if (FullExpressionEnd.readsResultAfter(position, facts))
        result = withOwnPlace(reading, result);
    else if (!value.isConstant)
        result = reading.owned(value);
    endExpression(reading, reading.firstTemporary, node);
    return result;
}


// The function has the parameter or the variable `value` from here on.
package void begin(Reading)(
    ref Reading reading,
    in StoredValue value,
    in IsResult isResult = IsResult.no,
) {
    if (reading.isInvalid || !isDestroyed(reading, value.type))
        return;
    const Live live = {
        value: value,
        isResult: isResult,
        firstProtected: Nullable!size_t(reading.numInstructions),
    };
    reading.addLive(live);
}


// Whether a variable is the result of the function: see `Live.isResult`.
package alias IsResult = Flag!"IsResult";


// After the bytes of a copy are in `copy`, runs what D runs for a copy: the
// postblits of the fields, the first one first, and then the one of the struct
// itself.
package void finishCopy(Reading)(ref Reading reading, in StoredValue copy) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (elaboration.kindOf(copy.type) == TypeTable.Kind.staticArray)
        return eachElement!finishCopy(reading, copy, Order.first);
    CopiedFields copied;
    foreach (index; elaboration.aggregateOf(copy.type).indices) {
        const field = elaboration.field(index);
        const lifetime = lifetimeOf(reading, field.type);
        if (!lifetime.isCopied)
            continue;
        const part = copy.ofField(field);
        static if (Reading.hasCode)
            copied.protectFrom(reading, part);
        finishCopy(reading, part);
        if (lifetime.isDestroyed)
            copied.add(part);
    }
    static if (Reading.hasCode)
        copied.end(reading);
    callOwn(reading, copy, Identifiers.WellKnown.__postblit_);
}


// The fields of a copy whose postblits ran. When the one of a later field
// throws, D destroys them (`buildPostBlit` in `clone.d` of dmd).
private struct CopiedFields {
    // The fields that an exception from the instruction `first` on destroys.
    private static struct Protected {
        private StoredValue[] fields;
        private size_t first;
    }

    // Those that an exception does not destroy yet.
    private StoredValue[] _waiting;
    private Protected[] _protected;

    private void add(in StoredValue field) @safe nothrow pure {
        _waiting ~= field;
    }

    // The postblit of `next` comes. dmd looks at its attributes only: when it
    // is `nothrow`, an `Error` from it destroys nothing.
    private void protectFrom(Reading)(
        ref Reading reading,
        in StoredValue next,
    ) {
        if (_waiting.length == 0 || !canCopyThrow(reading, next))
            return;
        _protected ~= Protected(_waiting, reading.numInstructions);
        _waiting = null;
    }

    // The postblits of all the fields ran.
    private void end(Reading)(ref Reading reading) {
        import snakebite.frontends.rules.unwinding: writePostblitCatch;

        if (_protected.length == 0)
            return;
        reading.writeAside(/*isReached*/ true, {
            foreach_reverse (each; _protected)
                writePostblitCatch(reading, each.first, {
                    foreach_reverse (field; each.fields)
                        destroy(reading, field);
                });
        });
    }
}


// Whether dmd takes the postblit of `value` as one that can throw. One that dmd
// makes for the fields has the attributes of their destructors too.
private bool canCopyThrow(Reading)(ref Reading reading, in StoredValue value) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (elaboration.kindOf(value.type) == TypeTable.Kind.staticArray)
        return canCopyThrow(
            reading,
            StoredValue(
                elaboration.nextOf(value.type),
                value.place,
                value.node,
            ),
        );
    const findings = reading.findings;
    const throwing = reading.throwingIn({
        finishCopy(reading, value);
        foreach (index; elaboration.aggregateOf(value.type).indices) {
            const field = elaboration.field(index);
            const lifetime = lifetimeOf(reading, field.type);
            if (lifetime.isCopied && lifetime.isDestroyed)
                destroy(reading, value.ofField(field));
        }
    });
    reading.findings = findings;
    return isBroken(reading, value.node, throwing);
}


// Runs the destructor of the struct `value`, and then those of its fields, the
// last one first.
package void destroy(Reading)(ref Reading reading, in StoredValue value) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (elaboration.kindOf(value.type) == TypeTable.Kind.staticArray)
        return eachElement!destroy(reading, value, Order.last);
    callOwn(reading, value, Identifiers.WellKnown.__dtor_);
    foreach_reverse (index; elaboration.aggregateOf(value.type).indices) {
        const field = elaboration.field(index);
        if (isDestroyed(reading, field.type))
            destroy(reading, value.ofField(field));
    }
}


// Whether dmd takes the end of `value` as code that can throw.
package Finding throwingOfEnd(Reading)(
    ref Reading reading,
    in StoredValue value,
) {
    // Only the question whether it can throw counts here.
    const findings = reading.findings;
    const result = reading.throwingIn({ destroy(reading, value); });
    reading.findings = findings;
    return result;
}


// The code has the end of `value` on a path that the rules know the program
// never takes: dmd checks the attributes of the function for it also then.
package void checkEnd(Reading)(ref Reading reading, in StoredValue value) {
    if (!reading.isInvalid && isDestroyed(reading, value.type))
        reading.readUnreachable({ destroy(reading, value); });
}


// Calls the function `name`, which has no parameters, on the struct `value`, if
// the struct itself has such a function.
private void callOwn(Reading)(
    ref Reading reading,
    in StoredValue value,
    in IdentifierNumber name,
) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.calls: callWithoutParentheses;
    import snakebite.frontends.rules.meanings: Meaning;
    import snakebite.frontends.rules.overloads: HasReceiver;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // D runs it whatever module the code is in, also for a `const` value.
    const own = elaboration.scopeOfMembers(value.type);
    const function_ = memberOf(*elaboration, value.type, name, own, value.node);
    if (function_ == Meaning.unset)
        return;
    const receiver = Value.ofStorage(value.place, value.type.unqualified);
    callWithoutParentheses(
        reading,
        value.node,
        function_,
        Nullable!Value(receiver),
        HasReceiver.yes,
    );
}


// Which element of an array is the first one that something is done to.
package enum Order {
    first,
    last,
}


// Does `each` to each element of the static array `array`.
package void eachElement(alias each, Reading)(
    ref Reading reading,
    in StoredValue array,
    in Order order,
) {
    import snakebite.backends.bytecode.writer:
        Arithmetic, arithmeticHandler, threeAddress;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const element = elaboration.nextOf(array.type);
    const numElements = cast(size_t) elaboration.lengthOf(array.type);
    const size = reading.factsOf(element).size;
    // Changes the word at `counter`.
    void change(in Arithmetic operation, in size_t counter, in size_t amount) {
        const by = Value.ofConstant(amount, BasicType.ulong_);
        reading.combine(
            threeAddress(arithmeticHandler(operation, /*unsigned*/ true)),
            counter,
            counter,
            reading.constantOf(by),
            size_t.sizeof,
        );
    }

    const address = reading.temporary(BasicType.ulong_);
    // The address is one in the array also for the last element: a run at
    // compile time finds the array through it.
    const start = order == Order.first ? 0 : (numElements - 1) * size;
    reading.loadAddress(address, CodeWriter.placeAfter(array.place, start));
    const numLeft = reading.temporary(BasicType.ulong_);
    reading.loadWord(numLeft, numElements);
    const again = reading.numInstructions;
    const value =
        StoredValue(element, CodeWriter.placeBehind(address), array.node);
    each(reading, value);
    const toNextElement =
        order == Order.first ? Arithmetic.add : Arithmetic.subtract;
    change(toNextElement, address, size);
    change(Arithmetic.subtract, numLeft, /*amount*/ 1);
    CodeWriter.PendingJumps toNext;
    const whileSomeLeft = true;
    reading.addPending(
        toNext,
        reading.branch(whileSomeLeft, numLeft, size_t.sizeof),
    );
    reading.resolve(toNext, again);
}
