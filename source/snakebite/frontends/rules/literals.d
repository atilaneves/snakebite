module snakebite.frontends.rules.literals;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.meanings: FieldIndex, Meaning;
import snakebite.frontends.rules.reading: FieldsSet, Wanted;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: joined, Origin, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: NamedArgumentParts, Node;


// The value of `S(a, b)` at `node`, where `callee` is the node of `S`, the
// struct or the union `type`: each argument gives a field its value, and the
// fields after them get their initial values. `wanted` says where the value
// goes.
package Value structLiteral(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex callee,
    in Type type,
    in Wanted wanted,
) {
    import snakebite.frontends.rules.aggregates:
        canBeAbsent, checkInitial, demandFields, hasDefault, memberOf;
    import snakebite.frontends.rules.completeness: demandComplete;
    import snakebite.frontends.rules.contexts:
        giveContext, giveDefaultFieldContext, hasContext;
    import snakebite.frontends.rules.expressions: checkRunnable;
    import snakebite.frontends.rules.lifetimes: StoredValue;
    import snakebite.frontends.rules.returns: IsConstructed, placeForNew;
    import snakebite.frontends.rules.typetable: TypeTable;
    import std.algorithm.searching: any;
    import std.range: walkLength;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const aggregate = demandFields(*elaboration, type);
    // `auto`: a loop goes over it.
    auto arguments = reading.source.childrenAfter(node, callee);
    const numArguments = arguments.save.walkLength;
    if (numArguments > aggregate.numFields)
        return reading.invalid;
    // `auto`: it gets the value of the field.
    auto use = reading.fieldOfLiteral;
    const isUsed = use.literal == node;
    const usedField = isUsed
        ? memberOf(*elaboration, type, use.name, reading.source, node)
        : Meaning.unset;
    checkRunnable(reading, Value.ofInitial(type), node);
    if (numArguments < aggregate.numFields)
        checkInitial(*elaboration, reading.source, node, type);
    else
        demandComplete(*elaboration, reading.source, node, type);
    if (numArguments == 0 && !hasDefault(*elaboration, type))
        return reading.invalid;
    const hasNestedContext = hasContext(reading, type);
    if (numArguments == 0 && !hasNestedContext)
        return Value.ofInitial(type);
    const isUnion = elaboration.kindOf(type) == TypeTable.Kind.union_;
    if (isUnion && numArguments > 1)
        reading.notImplemented(node, "a union with a value for two fields");

    const isNamed = arguments.save
        .any!(each => reading.node(each).kind == Node.Kind.namedArgument);
    const place = placeForNew(reading, wanted, type, IsConstructed.no);
    const stored = StoredValue(type, place, node);
    if (isNamed || !isFilled(reading, type, numArguments))
        reading.store(Value.ofInitial(type), place);
    giveContext(reading, stored);
    // `auto`: it gets the owner of what the fields refer to.
    auto result = Value.ofNew(place, type);
    result.origin = Origin.structLiteral;
    if (isNamed) {
        storeNamed(reading, stored, arguments, result);
        return reading.isInvalid ? Value.init : result;
    }
    foreach (rest; aggregate.declared[numArguments .. $]) {
        if (!canBeAbsent(*elaboration, type, rest))
            return reading.invalid;
        if (hasNestedContext)
            giveDefaultFieldContext(reading, stored, rest);
    }
    // Not `auto`, which is `const` here: it goes from each field to the next.
    uint index = aggregate.first.value;
    foreach (argument; arguments) {
        const field = FieldIndex(index++);
        const value = storeField(reading, type, field, argument, place);
        if (reading.isInvalid)
            return Value.init;
        result.points = result.points.joined(value.points);
        if (value.isConstant && usedField == Meaning(field))
            use.value = value;
    }
    if (isUsed) {
        use.isRead = true;
        reading.fieldOfLiteral = use;
    }
    return result;
}


// Writes the values of a literal, some of which have the name of a field, to
// `result`, a value of the struct `type`. D evaluates them in the order of the
// fields.
private void storeNamed(Reading)(
    ref Reading reading,
    in imported!"snakebite.frontends.rules.lifetimes".StoredValue stored,
    imported!"snakebite.frontends.syntax.representation".Children arguments,
    ref Value result,
) {
    import snakebite.frontends.rules.aggregates: canBeAbsent, memberOf;
    import snakebite.frontends.rules.contexts:
        giveDefaultFieldContext, hasContext;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const type = stored.type;
    const aggregate = elaboration.aggregateOf(type);
    const hasNestedContext = hasContext(reading, type);
    // The node of the value of each field that has one.
    enum maxNumFields = FieldsSet.maxNumFields;
    NodeIndex[maxNumFields] values;
    if (aggregate.numFields > maxNumFields)
        reading.notImplemented(arguments.front, "so many named fields");
    // A value with no name is for the field after the one before it.
    size_t number;
    foreach (argument; arguments) {
        // `auto`: a name takes the place of the whole argument.
        auto valueNode = argument;
        if (reading.node(argument).kind == Node.Kind.namedArgument) {
            const parts = reading.parts!NamedArgumentParts(argument);
            const name = reading.source.identifierAt(parts.name);
            const member =
                memberOf(*elaboration, type, name, reading.source, argument);
            if (!member.isField) {
                reading.invalid;
                return;
            }
            number = member.field.value - aggregate.first.value;
            valueNode = parts.value;
        }
        // D refuses two values for a field.
        if (number == aggregate.numFields || !values[number].isNone) {
            reading.invalid;
            return;
        }
        values[number++] = valueNode;
    }
    foreach (i, value; values[0 .. aggregate.numFields]) {
        if (value.isNone) {
            const absent = FieldIndex(cast(uint) (aggregate.first.value + i));
            if (!canBeAbsent(*elaboration, type, absent)) {
                reading.invalid;
                return;
            }
            if (hasNestedContext)
                giveDefaultFieldContext(reading, stored, absent);
            continue;
        }
        const field = FieldIndex(cast(uint) (aggregate.first.value + i));
        const fieldValue = storeField(reading, type, field, value, stored.place);
        if (reading.isInvalid)
            return;
        result.points = result.points.joined(fieldValue.points);
    }
}


// Whether the first `numGiven` fields of `type` have each byte of it. D makes
// the other bytes zero.
private bool isFilled(Reading)(
    ref Reading reading,
    in Type type,
    in size_t numGiven,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const aggregate = elaboration.aggregateOf(type);
    size_t numBytes;
    foreach (index; aggregate.declared[0 .. numGiven])
        numBytes += reading.factsOf(elaboration.field(index).type).size;
    return numBytes == aggregate.layout.size;
}


// Writes the value at `argument` to the field `index` of the value of `type`
// at `place`. The result is the value.
private Value storeField(Reading)(
    ref Reading reading,
    in Type type,
    in FieldIndex index,
    in NodeIndex argument,
    in size_t place,
) {
    import snakebite.frontends.rules.lifetimes: constructPart;
    import snakebite.frontends.rules.expressions: converted;

    const field = reading.elaboration.field(index);
    const target = CodeWriter.placeAfter(place, cast(size_t) field.offset);
    const fieldType =
        reading.elaboration.qualified(field.type, type.qualifiers);
    reading.wanted = Wanted(Wanted.Taker.part, target);
    const value = converted(reading, argument, fieldType);
    if (reading.isInvalid)
        return Value.init;
    constructPart(reading, value, target, argument);
    return value;
}
