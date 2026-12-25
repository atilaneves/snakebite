module snakebite.frontends.rules.contexts;


// The context of a value: a struct in a function that has a member function
// gives each of its values the address of the frame of the function around it.
private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;


// Whether a value of `type` has a context in it.
package bool hasContext(Reading)(ref Reading reading, in Type type) {
    import snakebite.frontends.rules.aggregates: demandFields;
    import snakebite.frontends.rules.layouts: innermost, measure;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const inner = innermost(elaboration.types, type);
    if (!Reading.hasCode || !elaboration.kindOf(inner).isAggregate)
        return false;
    demandFields(*elaboration, inner);
    measure(*elaboration, inner);
    return elaboration.aggregateOf(inner).hasContext;
}


// Gives the new value of `type` at `place`, which has the initial value of the
// type, each context in it.
package void giveContexts(Reading)(
    ref Reading reading,
    in Type type,
    in size_t place,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.lifetimes: eachElement, Order;

    if (reading.isInvalid || !hasContext(reading, type))
        return;
    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    if (elaboration.kindOf(type) == TypeTable.Kind.staticArray)
        return eachElement!giveContexts(
            reading,
            type,
            place,
            node,
            Order.first,
        );
    giveContext(reading, type, place, node);
    foreach (index; elaboration.aggregateOf(type).indices) {
        const field = elaboration.fields[index];
        const fieldPlace =
            CodeWriter.placeAfter(place, cast(size_t) field.offset);
        giveContexts(reading, field.type, fieldPlace, node);
    }
}


// Gives the value of the struct `type` at `place` its own context, if it has
// one.
package void giveContext(Reading)(
    ref Reading reading,
    in Type type,
    in size_t place,
    in NodeIndex node,
) {
    if (reading.isInvalid || !hasContext(reading, type))
        return;
    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const aggregate = elaboration.aggregateOf(type);
    if (aggregate.contextFunction.isNone)
        return;
    const target = CodeWriter.placeAfter(
        place,
        cast(size_t) aggregate.contextOffset,
    );
    const context = contextFor(reading, type, node);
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
    auto elaboration = reading.elaborationPointer;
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
