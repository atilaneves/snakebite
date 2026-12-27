module snakebite.frontends.rules.contexts;


// The context of a value: a struct in a function that has a member function
// gives each of its values a word for what the function around it has.
private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
import snakebite.frontends.rules.lifetimes: StoredValue;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import std.typecons: nullable, Nullable;


// Whether a value of `type` has a context in it.
package bool hasContext(Reading)(ref Reading reading, in Type type) {
    import snakebite.frontends.rules.layouts: aggregateIn;

    if (!Reading.hasCode)
        return false;
    const aggregate = aggregateIn(*reading.elaboration, type);
    return aggregate !is null && aggregate.hasContext;
}


// Gives the new value `value`, which has the initial value of its type, each
// context in it.
package void giveContexts(Reading)(ref Reading reading, in StoredValue value) {
    import snakebite.frontends.rules.lifetimes: eachElement, Order;

    if (reading.isInvalid || !hasContext(reading, value.type))
        return;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (elaboration.kindOf(value.type) == TypeTable.Kind.staticArray)
        return eachElement!giveContexts(reading, value, Order.first);
    giveContext(reading, value);
    foreach (index; elaboration.aggregateOf(value.type).indices)
        giveContexts(reading, value.ofField(elaboration.field(index)));
}


// Gives the struct `value` its own context, if it has one.
package void giveContext(Reading)(ref Reading reading, in StoredValue value) {
    if (reading.isInvalid || !hasContext(reading, value.type))
        return;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const aggregate = elaboration.aggregateOf(value.type);
    if (aggregate.contextFunction.isNone)
        return;
    const target = CodeWriter.placeAfter(
        value.place,
        cast(size_t) aggregate.contextOffset,
    );
    const context = contextFor(reading, value.type, value.node);
    // The word of an initial value is null.
    if (context.isNull)
        return;
    // dmd gives another context while it compiles.
    stopNext(reading, value.node, StoppedOperation.context);
    reading.copyValue(target, context.get, size_t.sizeof);
}


// The place of the context that a new value of the struct `type` gets, or null
// when the context is null. dmd gives a value the frame of the function around
// the struct only when a function in it uses a variable of the frame, at which
// `slotMeaning` stops. Without that, the context is what the function around it
// has as its own: its `this`, or null (`getEthis` in `toir.d`).
private Nullable!size_t contextFor(Reading)(
    ref Reading reading,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: thisValue;
    import snakebite.frontends.rules.mixins: outsideMixins;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const aggregate = elaboration.aggregateOf(type);
    const this_ = thisValue(reading, node);
    if (outsideMixins(*elaboration, reading.source.instance)
            == aggregate.contextFunction)
        return this_.isNull
            ? Nullable!size_t.init
            : reading.addressOf(this_.get.place).nullable;
    // A member function gives it the context of the value that it is called on,
    // which can be of another struct of the same function.
    const hasSame = !this_.isNull && elaboration
        .aggregateOf(this_.get.type).contextFunction
            == aggregate.contextFunction;
    if (!hasSame)
        reading.notImplemented(
            node,
            "a new value of a struct of another function",
        );
    return CodeWriter.placeAfter(
        this_.get.place,
        cast(size_t) elaboration.aggregateOf(this_.get.type).contextOffset,
    ).nullable;
}
