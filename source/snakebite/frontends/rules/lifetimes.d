module snakebite.frontends.rules.lifetimes;


// When the code copies a value of a struct and when it destroys one. The owner
// of a value destroys it: a variable at the end of its scope, a parameter at
// the end of the function that has it, and a value that no variable gets at the
// end of the full expression that makes it.
private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.functions: Finding, isBroken;
import snakebite.frontends.rules.mixins: unmixed;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Addressable, Value;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, ModuleIndex, NodeIndex;
import snakebite.frontends.syntax.representation: Node;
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


// Whether D generates an `opAssign` function for `type`: because of a
// destructor, a postblit, or a struct field with an identity `opAssign`.
package bool hasGeneratedAssign(Reading)(ref Reading reading, in Type type) {
    import snakebite.frontends.rules.aggregates: hasFieldOpAssign;

    return hasLifetime(reading, type)
        || (reading.elaboration.kindOf(type) == TypeTable.Kind.struct_
            && hasFieldOpAssign(*reading.elaboration, type));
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
    reading.addLive(live);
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
    if (reading.isConditional)
        reading.notImplemented(
            node,
            "a value to destroy in a part of an expression that can be skipped",
        );
    const settled = reading.settled(value);
    if (lifetime.isDestroyed)
        take(reading, settled, Live.State.owned, node);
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
    import snakebite.frontends.rules.aggregates:
        hasDisabledOpAssign, hasFieldOpAssign;
    import snakebite.frontends.rules.returns: isReturnedInMemory;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (elaboration.kindOf(target.type) == TypeTable.Kind.struct_
            && hasDisabledOpAssign(*elaboration, target.type)) {
        reading.invalid;
        return;
    }
    const lifetime = lifetimeOf(reading, target.type);
    if (lifetime.isPlain) {
        if (elaboration.kindOf(target.type) == TypeTable.Kind.struct_
                && hasFieldOpAssign(*elaboration, target.type))
            return replaceFields(reading, target, value, node);
        // The function that makes the value can read the old one while it
        // writes the place of its result.
        const isInMemory =
            value.isResult && isReturnedInMemory(reading, value.type);
        return isInMemory
            ? reading.store(reading.settled(value), target.place)
            : reading.store(value, target.place);
    }
    if (elaboration.kindOf(target.type) == TypeTable.Kind.staticArray)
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


// Memberwise assignment for a struct with no destructor or postblit whose
// field has an identity `opAssign` (`buildOpAssign` in `clone.d` of dmd).
private void replaceFields(Reading)(
    ref Reading reading,
    in Value target,
    in Value value,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates:
        hasFieldOpAssign, hasIdentityOpAssign;
    import snakebite.frontends.rules.calls: callMemberWithArgument;
    import snakebite.frontends.rules.meanings: Meaning;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const ownerModule =
        elaboration.declaredType(target.type.unqualified).module_;
    // Copy the source first so self-assignment matches a by-value parameter.
    const rhsPlace = reading.temporary(target.type);
    reading.store(reading.settled(value), rhsPlace);
    const targetStored = StoredValue(target.type, target.place, node);
    const rhsStored = StoredValue(target.type, rhsPlace, node);
    foreach (index; elaboration.aggregateOf(target.type).indices) {
        const field = elaboration.field(index);
        const dest = targetStored.ofField(field);
        const source = rhsStored.ofField(field);
        const kind = elaboration.kindOf(field.type);
        if (kind.isAggregate && hasIdentityOpAssign(*elaboration, field.type)) {
            const destValue = Value.ofStorage(dest.place, field.type);
            const sourceValue = Value.ofStorage(source.place, field.type);
            const assigned = resolveFieldOpAssign(
                *elaboration,
                field.type,
                ownerModule,
                destValue,
                sourceValue,
            );
            if (assigned.isNone) {
                reading.invalid;
                return;
            }
            const result = callMemberWithArgument(
                reading,
                node,
                Meaning(assigned),
                destValue,
                sourceValue,
            );
            reading.drop(kept(reading, result, node));
            if (reading.isInvalid)
                return;
        } else if (kind == TypeTable.Kind.struct_
                && hasFieldOpAssign(*elaboration, field.type)) {
            replaceFields(
                reading,
                Value.ofStorage(dest.place, field.type),
                Value.ofStorage(source.place, field.type),
                node,
            );
            if (reading.isInvalid)
                return;
        } else {
            reading.copyValue(
                dest.place,
                source.place,
                reading.factsOf(field.type).size,
            );
        }
    }
}


// The `opAssign` function that the generated `opAssign` of a struct in
// `ownerModule` calls for a field of `fieldType`, or none when none matches or
// the chosen function is not visible from `ownerModule`.
private imported!"snakebite.frontends.rules.meanings".FunctionIndex
resolveFieldOpAssign(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type fieldType,
    in ModuleIndex ownerModule,
    in Value receiver,
    in Value argument,
) {
    import snakebite.frontends.rules.aggregates:
        isVisibleFunction, memberOf, resolveMemberCall;
    import snakebite.frontends.rules.elaboration: CallArgument;
    import snakebite.frontends.rules.meanings: FunctionIndex;

    const own = elaboration.scopeOfMembers(fieldType);
    const fieldNode = elaboration.declaredType(fieldType.unqualified).node;
    const member = memberOf(
        elaboration,
        fieldType,
        Identifiers.WellKnown.opAssign_,
        own,
        fieldNode,
    );
    if (!member.isSymbol && !member.isFunction)
        return FunctionIndex.init;
    const resolved = resolveMemberCall(
        elaboration,
        own,
        fieldNode,
        member,
        CallArgument(receiver, fieldNode),
        CallArgument(argument, fieldNode),
    );
    if (!resolved.isFunction)
        return FunctionIndex.init;
    return isVisibleFunction(elaboration, ownerModule, resolved.function_)
        ? resolved.function_
        : FunctionIndex.init;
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
    auto completions = ended.map!(i => reading.live(i).firstProtected.get);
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
    import snakebite.frontends.rules.order: withOwnPlace;

    if (reading.isInvalid)
        return value;
    const hasDestructors = reading.hasTemporaries;
    const facts = FullExpressionEnd.Result(
        isLvalue: value.isShared && !value.isOfCall,
        hasDestructors: hasDestructors,
    );
    const isConditional = reading.node(unmixed(reading, node)).kind
        == Node.Kind.conditional;
    if (hasDestructors && isConditional)
        reading.notImplemented(
            node,
            "a `?:` with values to destroy as the result of an expression",
        );
    // Not `auto`, which is `const` here: it can get another place.
    Value result = value;
    if (FullExpressionEnd.readsResultAfter(position, facts))
        result = withOwnPlace(reading, value);
    else if (hasDestructors && !value.isConstant)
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
        CodeWriter.PendingJumps over;
        reading.addPending(over, reading.jump);
        foreach_reverse (each; _protected)
            writePostblitCatch(reading, each.first, {
                foreach_reverse (field; each.fields)
                    destroy(reading, field);
            });
        reading.resolveHere(over);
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
    import snakebite.frontends.syntax.representation: BasicType;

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
