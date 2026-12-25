module snakebite.frontends.rules.contexts;


// The context of a value: a struct in a function that has a member function
// gives each of its values the address of the frame of the function around it.
private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.lifetimes: StoredValue;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;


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
    reading.copyValue(target, context, size_t.sizeof);
}


// The place of the context that a new value of the struct `type` gets.
private size_t contextFor(Reading)(
    ref Reading reading,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: thisValue;
    import snakebite.frontends.syntax.representation: BasicType;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const aggregate = elaboration.aggregateOf(type);
    if (reading.source.instance == aggregate.contextFunction) {
        const place = reading.temporary(Type(BasicType.ulong_));
        const frame = 0;
        reading.loadAddress(place, frame);
        return place;
    }
    // A member function gives it the context of the value that it is called on,
    // which can be of another struct of the same function.
    const this_ = thisValue(reading);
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
    );
}
