module snakebite.frontends.rules.lifetimes;


// When the code copies a value of a struct and when it destroys one. The owner of a value destroys it: a variable at the end of its scope, a
// parameter at the end of the function that has it, and a value that no
// variable gets at the end of the full expression that makes it.
private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation: Node, SlotUse;


// Storage with a value that the function has to destroy.
package struct Live {
    package Type type;
    package size_t place;
    // The code that makes the value, for an error.
    package NodeIndex node;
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
    import snakebite.frontends.rules.aggregates: demandFields;
    import snakebite.frontends.rules.layouts: innermost, measure;

    if (type.isBasic)
        return Lifetime.init;
    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const inner = innermost(elaboration.types, type);
    if (!elaboration.kindOf(inner).isAggregate)
        return Lifetime.init;
    demandFields(*elaboration, inner);
    measure(*elaboration, inner);
    const aggregate = elaboration.aggregateOf(inner);
    return Lifetime(aggregate.hasPostblit, aggregate.hasDestructor);
}


// Whether a copy or the end of a value of `type` runs code.
package bool hasLifetime(Reading)(ref Reading reading, in Type type) {
    return !lifetimeOf(reading, type).isPlain;
}


// Whether `value` is one that no variable has and that runs code when it ends
// or is copied.
private bool isUnowned(Reading)(ref Reading reading, in Value value) {
    return !value.isShared && !value.isConstant
        && hasLifetime(reading, value.type);
}


// The code made `value`, which has no owner yet.
package Value made(Reading)(ref Reading reading, in Value value) {
    if (isUnowned(reading, value))
        ++reading.numUnowned;
    return value;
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
    reading.store(value, place);
    const lifetime = lifetimeOf(reading, value.type);
    if (lifetime.isPlain || value.isConstant)
        return;
    if (!value.isShared)
        --reading.numUnowned;
    else if (lifetime.isCopied)
        finishCopy(reading, value.type, place, node);
}


// `value` as the argument of a parameter that the function gets by value. The
// function destroys it.
package Value argumentOf(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    if (reading.isInvalid || !hasLifetime(reading, value.type)
            || value.isConstant)
        return value;
    const place = reading.temporary(value.type);
    construct(reading, value, place, node);
    return Value.ofPlace(place, value.type);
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
    --reading.numUnowned;
    const place = reading.placeOf(value);
    if (lifetime.isDestroyed)
        reading.elaboration.lives.put(Live(value.type, place, node));
    // `auto`: something has the storage now, but the value has no address.
    auto result = Value.ofStorage(place, value.type);
    result.hasAddress = false;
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
    const lifetime = lifetimeOf(reading, target.type);
    if (lifetime.isPlain)
        return reading.store(value, target.place);
    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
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
        destroy(reading, target.type, old, node);
}


// The full expression ends whose first value to destroy is `first` in
// `Elaboration.lives`.
package void endExpression(Reading)(
    ref Reading reading,
    in uint first,
    in NodeIndex node,
) {
    if (reading.isInvalid)
        return;
    if (reading.numUnowned != 0)
        reading.notImplemented(
            node,
            "this use of a value that has a destructor or a postblit",
        );
    // Most expressions make nothing that has a destructor.
    if (reading.elaboration.lives.length != first)
        endScope(reading, first, /*isReached*/ true);
}


// The scope ends whose first variable to destroy is `first` in
// `Elaboration.lives`. `isReached` says whether control gets there.
package void endScope(Reading)(
    ref Reading reading,
    in uint first,
    in bool isReached,
) {
    if (isReached)
        leave(reading, first);
    reading.elaboration.lives.truncate(first);
}


// Control leaves each scope whose variables are from `first` on in
// `Elaboration.lives`: the code destroys them, the last one first. They stay
// for the code after it.
package void leave(Reading)(ref Reading reading, in uint first) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    foreach_reverse (i; first .. elaboration.lives.length) {
        if (reading.isInvalid)
            return;
        const live = elaboration.lives[i];
        destroy(reading, live.type, live.place, live.node);
    }
}


// The function has a parameter of `type` at `place`, or a variable from here on.
package void begin(Reading)(
    ref Reading reading,
    in Type type,
    in size_t place,
    in NodeIndex node,
) {
    if (!reading.isInvalid && lifetimeOf(reading, type).isDestroyed)
        reading.elaboration.lives.put(Live(type, place, node));
}


// After the bytes of a value of `type` are at `place`, runs what D runs for a
// copy: the postblits of the fields, the first one first, and then the one of
// the struct itself.
package void finishCopy(Reading)(
    ref Reading reading,
    in Type type,
    in size_t place,
    in NodeIndex node,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    if (elaboration.kindOf(type) == TypeTable.Kind.staticArray)
        return eachElement!finishCopy(reading, type, place, node, Order.first);
    foreach (index; elaboration.aggregateOf(type).indices) {
        const field = elaboration.fields[index];
        if (lifetimeOf(reading, field.type).isCopied)
            finishCopy(reading, field.type, placeOf(field, place), node);
    }
    callOwn(reading, type, place, Identifiers.WellKnown.__postblit_, node);
}


// Runs the destructor of the struct `type` for the value at `place`, and then
// those of its fields, the last one first.
private void destroy(Reading)(
    ref Reading reading,
    in Type type,
    in size_t place,
    in NodeIndex node,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    if (elaboration.kindOf(type) == TypeTable.Kind.staticArray)
        return eachElement!destroy(reading, type, place, node, Order.last);
    callOwn(reading, type, place, Identifiers.WellKnown.__dtor_, node);
    foreach_reverse (index; elaboration.aggregateOf(type).indices) {
        const field = elaboration.fields[index];
        if (lifetimeOf(reading, field.type).isDestroyed)
            destroy(reading, field.type, placeOf(field, place), node);
    }
}


private size_t placeOf(Field)(in Field field, in size_t place)
    @safe @nogc nothrow pure
{
    return CodeWriter.placeAfter(place, cast(size_t) field.offset);
}


// Calls the function `name`, which has no parameters, on the value of the
// struct `type` at `place`, if the struct itself has such a function.
private void callOwn(Reading)(
    ref Reading reading,
    in Type type,
    in size_t place,
    in IdentifierNumber name,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.calls: callWithout, HasReceiver;
    import snakebite.frontends.rules.meanings: Meaning;
    import std.typecons: Nullable;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    // D runs it whatever module the code is in, also for a `const` value.
    const own = elaboration.scopeOfMembers(type);
    const function_ = memberOf(*elaboration, type, name, own, node);
    if (function_ == Meaning.unset)
        return;
    const value = Value.ofStorage(place, type.unqualified);
    callWithout(
        reading,
        node,
        function_,
        Nullable!Value(value),
        HasReceiver.yes,
    );
}


// Which element of an array is the first one that something is done to.
package enum Order {
    first,
    last,
}


// Does `each` to each element of the static array of `type` at `place`.
package void eachElement(alias each, Reading)(
    ref Reading reading,
    in Type type,
    in size_t place,
    in NodeIndex node,
    in Order order,
) {
    import snakebite.backends.bytecode.writer:
        Arithmetic, arithmeticHandler, threeAddress;
    import snakebite.frontends.syntax.representation: BasicType;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const element = elaboration.nextOf(type);
    const numElements = cast(size_t) elaboration.lengthOf(type);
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
    const start = order == Order.first ? 0 : numElements * size;
    reading.loadAddress(address, CodeWriter.placeAfter(place, start));
    const numLeft = reading.temporary(BasicType.ulong_);
    reading.loadWord(numLeft, numElements);
    const again = reading.numInstructions;
    if (order == Order.last)
        change(Arithmetic.subtract, address, size);
    each(reading, element, CodeWriter.placeBehind(address), node);
    if (order == Order.first)
        change(Arithmetic.add, address, size);
    change(Arithmetic.subtract, numLeft, /*amount*/ 1);
    CodeWriter.PendingJumps toNext;
    const whileSomeLeft = true;
    reading.addPending(
        toNext,
        reading.branch(whileSomeLeft, numLeft, size_t.sizeof),
    );
    reading.resolve(toNext, again);
}


// Whether each `return` of the function returns the variable of the slot
// `slot`. D makes such a variable in the storage of the result, so nothing
// copies it and the function does not destroy it.
package bool isReturnedVariable(Reading)(
    ref Reading reading,
    in MemberSlot slot,
    in Type type,
) {
    const returned = reading.findings.returnType;
    if (reading.body_.isNone || reading.returnsPlace
            || (!returned.isNull && returned.get.unqualified
                != type.unqualified))
        return false;
    Returns returns;
    readReturns(reading, reading.body_, slot, /*canBeDropped*/ false, returns);
    if (returns.hasSame && returns.hasOther && returns.isInStaticIf)
        reading.notImplemented(
            reading.body_,
            "a struct that a function with a `static if` returns",
        );
    return returns.hasSame && !returns.hasOther;
}


// What the `return` statements of a function return.
private struct Returns {
    private bool hasSame;
    private bool hasOther;
    private bool isInStaticIf;
}


// Adds the `return` statements in the statement at `parent` to `returns`. A
// `static if` can drop some of them: `canBeDropped`.
private void readReturns(Reading)(
    ref Reading reading,
    in NodeIndex parent,
    in MemberSlot slot,
    in bool canBeDropped,
    ref Returns returns,
) {
    foreach (child; reading.children(parent)) {
        const node = reading.node(child);
        if (node.kind == Node.Kind.return_) {
            const operand = reading.node(reading.firstChild(child));
            const isSame = operand.kind == Node.Kind.slot
                && operand.slotUse == SlotUse(/*depth*/ 0, slot);
            returns.hasSame = returns.hasSame || isSame;
            returns.hasOther = returns.hasOther || !isSame;
            returns.isInStaticIf = returns.isInStaticIf || canBeDropped;
            continue;
        }
        // The other statements have none.
        const isAround = node.kind == Node.Kind.compound
            || node.kind == Node.Kind.if_ || node.kind == Node.Kind.while_
            || node.kind == Node.Kind.do_ || node.kind == Node.Kind.for_
            || node.kind == Node.Kind.staticIf;
        if (isAround)
            readReturns(
                reading,
                child,
                slot,
                canBeDropped || node.kind == Node.Kind.staticIf,
                returns,
            );
    }
}
