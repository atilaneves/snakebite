module snakebite.frontends.rules.contexts;


// The context of a value: a struct in a function that has a member function
// gives each of its values a word for what the function around it has.
private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.lifetimes: StoredValue;
import snakebite.frontends.rules.meanings: FieldIndex;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;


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
    if (!reading.isInvalid && hasContext(reading, value.type))
        giveLiteralContexts(reading, value);
}


private void giveLiteralContexts(Reading)(
    ref Reading reading,
    in StoredValue value,
) {
    import snakebite.frontends.rules.layouts: innermost;
    import snakebite.frontends.rules.lifetimes: eachElement, Order;

    if (reading.isInvalid)
        return;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const inner = innermost(elaboration.types, value.type);
    if (!elaboration.kindOf(inner).isAggregate)
        return;
    if (elaboration.kindOf(value.type) == TypeTable.Kind.staticArray)
        return eachElement!giveLiteralContexts(reading, value, Order.first);
    giveContext(reading, value);
    foreach (index; elaboration.aggregateOf(value.type).declared)
        giveDefaultFieldContext(reading, value, index);
}


// A field omitted from a struct literal or from the initialization of a
// nested struct uses its default initializer. DMD can make a new array from
// that compile-time value each time it constructs the struct.
package void giveDefaultFieldContext(Reading)(
    ref Reading reading,
    in StoredValue value,
    in FieldIndex index,
) {
    import snakebite.frontends.rules.layouts: innermost;
    import snakebite.frontends.syntax.representation: Node;

    if (reading.isInvalid)
        return;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const field = elaboration.field(index);
    const inner = innermost(elaboration.types, field.type);
    if (elaboration.kindOf(inner) == TypeTable.Kind.dynamicArray) {
        const scope_ = elaboration.scopeOfMembers(value.type);
        const initializer = field.initializer;
        if (!scope_.isAbsent(initializer)) {
            const kind = scope_.node(initializer).kind;
            const isEmpty = kind == Node.Kind.arrayLiteral
                && scope_.children(initializer).empty;
            if (kind != Node.Kind.null_ && kind != Node.Kind.string_ && !isEmpty)
                scope_.notImplemented(
                    initializer,
                    "a fresh array from a nested struct's default initializer",
                );
        }
    }
    giveLiteralContexts(reading, value.ofField(field));
}


// Gives the struct `value` its own context, if it has one.
package void giveContext(Reading)(ref Reading reading, in StoredValue value) {
    import snakebite.frontends.rules.closures:
        hasFrame, reachesFunction, storeContext;

    if (reading.isInvalid || !hasContext(reading, value.type))
        return;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const aggregate = elaboration.aggregateOf(value.type);
    if (aggregate.contextFunction.isNone)
        return;
    const target = CodeWriter.placeAfter(
        value.place,
        cast(size_t) elaboration.field(aggregate.context).offset,
    );
    // An expression that runs while the program compiles is in no function that
    // runs. The word of an initial value is null.
    if (!hasFrame(reading))
        return;
    if (!reachesFunction(reading, aggregate.contextFunction, value.node)) {
        reading.invalid;
        return;
    }
    storeContext(reading, aggregate.contextFunction, target, value.node);
}
