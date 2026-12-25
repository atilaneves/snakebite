module snakebite.frontends.rules.literals;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: joined, Owner, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: NamedArgumentParts, Node;


// The value of `S(a, b)` at `node`, where `callee` is the node of `S`, the
// struct or the union `type`: each argument gives a field its value, and the
// fields after them get their initial values. The code makes the value at
// `wanted` if that is a place.
package Value structLiteral(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex callee,
    in Type type,
    in CodeWriter.Destination wanted,
) {
    import snakebite.frontends.rules.aggregates: demandFields, memberOf;
    import snakebite.frontends.rules.expressions: checkRunnable;
    import snakebite.frontends.rules.reading: FieldsSet;
    import snakebite.frontends.rules.typetable: TypeTable;
    import std.algorithm.searching: any;
    import std.range: walkLength;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const aggregate = demandFields(*elaboration, type);
    // `auto`: a loop goes over it.
    auto arguments = reading.source.childrenAfter(node, callee);
    const numArguments = arguments.save.walkLength;
    if (numArguments > aggregate.numFields)
        return reading.invalid;
    checkRunnable(reading, Value.ofInitial(type), node);
    if (numArguments == 0)
        return Value.ofInitial(type);
    const isUnion =
        elaboration.kindOf(type) == TypeTable.Kind.union_;
    if (isUnion && numArguments > 1)
        reading.notImplemented(node, "a union with a value for two fields");

    const isNamed = arguments.save
        .any!(each => reading.node(each).kind == Node.Kind.namedArgument);
    const start = reading.mark;
    const place = wanted.isNull
        ? reading.reserveVariable(reading.factsOf(type))
        : wanted.get;
    if (isNamed || !isFilled(reading, type, numArguments))
        reading.store(Value.ofInitial(type), place);
    // `auto`: it gets the owner of what the fields refer to.
    auto result = Value.ofNew(place, type);
    result.isLiteral = true;
    // Not `auto`, which is `const` here: it goes from each field to the next.
    uint index = aggregate.first.value;
    const end = index + aggregate.numFields;
    FieldsSet given;
    bool isInOrder = true;
    foreach (argument; arguments) {
        // `auto`: a name takes the place of the whole argument.
        auto valueNode = argument;
        if (reading.node(argument).kind == Node.Kind.namedArgument) {
            const parts = reading.parts!NamedArgumentParts(argument);
            const name = reading.source.identifierAt(parts.name);
            const member =
                memberOf(*elaboration, type, name, reading.source, argument);
            if (!member.isField)
                return reading.invalid;
            const field = member.field;
            isInOrder = isInOrder && field.value >= index;
            index = field.value;
            valueNode = parts.value;
        }
        if (index == end)
            return reading.invalid;
        if (isNamed) {
            const number = index - aggregate.first.value;
            if (number >= FieldsSet.maxNumFields)
                reading.notImplemented(argument, "so many named fields");
            // D refuses two values for a field.
            if (given.hasSome(number))
                return reading.invalid;
            given.add(number, /*isCertain*/ true);
        }
        const points = storeField(reading, type, index++, valueNode, place);
        if (reading.isInvalid)
            return Value.init;
        result.points = result.points.joined(points);
    }
    // D evaluates them in the order of the fields.
    if (!isInOrder && reading.hasEffectSince(start))
        reading.notImplemented(node, "named fields in another order");
    return result;
}


// Whether the first `numGiven` fields of `type` have each byte of it. D makes
// the other bytes zero.
private bool isFilled(Reading)(
    ref Reading reading,
    in Type type,
    in size_t numGiven,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const aggregate = elaboration.aggregateOf(type);
    size_t numBytes;
    foreach (index; aggregate.indices[0 .. numGiven])
        numBytes += reading.factsOf(elaboration.fields[index].type).size;
    return numBytes == aggregate.layout.size;
}


// Writes the value at `argument` to the field `index` of the value of `type`
// at `place`. The result is the owner of what it refers to.
private Owner storeField(Reading)(
    ref Reading reading,
    in Type type,
    in uint index,
    in NodeIndex argument,
    in size_t place,
) {
    import snakebite.frontends.rules.lifetimes: construct;
    import snakebite.frontends.rules.meanings: FieldIndex;
    import snakebite.frontends.rules.expressions: converted;
    import snakebite.frontends.rules.reading: placeAt;

    const field = reading.elaboration.fields[FieldIndex(index)];
    const target =
        CodeWriter.placeAfter(place, cast(size_t) field.offset);
    const fieldType =
        reading.elaboration.qualified(field.type, type.qualifiers);
    reading.wanted = placeAt(target);
    const value = converted(reading, argument, fieldType);
    if (reading.isInvalid)
        return Owner.other;
    construct(reading, value, target, argument);
    return value.points;
}
