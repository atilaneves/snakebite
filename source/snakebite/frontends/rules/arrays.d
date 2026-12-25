module snakebite.frontends.rules.arrays;


private:


import snakebite.frontends.rules.expressions: implicitlyConverted;
import snakebite.frontends.rules.typeconversions: withNoQualifiers;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    AssignParts, BasicType, Node, Qualifiers;
import std.typecons: Flag;


// Whether a value is the first one of a variable.
package alias IsInitial = Flag!"IsInitial";


// The value of the array literal at `node` as one of the static array `type`,
// or null when another rule has to say what the literal is.
package imported!"std.typecons".Nullable!Value literalOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.rules.expressions: checkRunnable, converted;
    import snakebite.frontends.rules.lifetimes: construct, made;
    import snakebite.frontends.rules.reading: placeAt;
    import snakebite.frontends.rules.value: joined;
    import std.range: walkLength;
    import std.typecons: nullable, Nullable;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const wanted = reading.takeWanted;
    if (elaboration.kindOf(type) != TypeTable.Kind.staticArray)
        return Nullable!Value.init;
    if (reading.children(node).walkLength != elaboration.lengthOf(type))
        reading.notImplemented(
            node,
            "an array literal with another length than its static array",
        );
    checkRunnable(reading, Value.ofInitial(type), node);
    const element = elaboration.nextOf(type);
    const size = reading.factsOf(element).size;
    const place = wanted.isNull
        ? reading.reserveVariable(reading.factsOf(type))
        : wanted.get;
    // `auto`: it gets the owner of what the elements refer to.
    auto result = Value.ofNew(place, type);
    size_t offset;
    foreach (child; reading.children(node)) {
        const target = CodeWriter.placeAfter(place, offset);
        reading.wanted = placeAt(target);
        const value = converted(reading, child, element);
        if (reading.isInvalid)
            return Value.init.nullable;
        construct(reading, value, target, child);
        result.points = result.points.joined(value.points);
        offset += size;
    }
    return made(reading, result).nullable;
}


// `a[] = b` and `a[c .. d] = b`, at `node`: each element of the target gets the
// value, or the element of the value with its index.
package Value elementsAssignment(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: hasFixedField;
    import snakebite.frontends.rules.expressions: anyOperand, keptBefore;
    import snakebite.frontends.rules.lifetimes: hasLifetime;
    import snakebite.frontends.rules.value: Assignment;

    const parts = reading.parts!AssignParts(node);
    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    // The slice of the target does not leave the expression.
    const isSafe = reading.findings.isSafe;
    const target = anyOperand(reading, parts.target);
    reading.findings.isSafe = isSafe;
    if (reading.isInvalid)
        return Value.init;
    if (elaboration.kindOf(target.type) != TypeTable.Kind.dynamicArray)
        reading.notImplemented(node, "an assignment to this slice");
    const element = elaboration.nextOf(target.type);
    enum constant = Qualifiers.const_ | Qualifiers.immutable_
        | Qualifiers.inout_;
    if (element.qualifiers & constant)
        return reading.invalid;
    if (hasFixedField(*elaboration, element))
        reading.notImplemented(
            node,
            "an assignment to a value with a field that is `const`",
        );

    if (hasLifetime(reading, element))
        reading.notImplemented(
            node,
            "an assignment to elements that have a destructor or a postblit",
        );
    const slice = keptBefore(reading, target, parts.value);
    assignElements(reading, slice, parts.value, node);
    if (reading.isInvalid)
        return Value.init;
    reading.addEffect;
    // `auto`: it gets what D knows of the assignment.
    auto result = slice.reinterpreted(slice.type);
    result.assignment = Assignment.itself;
    return result;
}


// Gives the elements of `slice` the value at `valueNode`.
private void assignElements(Reading)(
    ref Reading reading,
    in Value slice,
    in NodeIndex valueNode,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: sliceOfArray;
    import snakebite.frontends.rules.expressions: anyOperand;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const element = elaboration.nextOf(slice.type);
    if (reading.node(valueNode).kind == Node.Kind.arrayLiteral) {
        const literal = literalAsElements(reading, element, valueNode);
        if (!reading.isInvalid)
            copyElements(reading, slice, literal, node);
        return;
    }
    const value = reading.settled(anyOperand(reading, valueNode));
    if (reading.isInvalid)
        return;
    if (isElement(reading, value, element)) {
        const each = reading.settled(
            implicitlyConverted(reading, value, element, valueNode),
        );
        if (!reading.isInvalid)
            reading.fillElements(
                reading.placeOf(slice),
                reading.placeOf(each),
                reading.factsOf(element).size,
            );
        return;
    }

    const isSafe = reading.findings.isSafe;
    const source =
        elaboration.kindOf(value.type) == TypeTable.Kind.staticArray
            ? sliceOfArray(reading, value, valueNode)
            : asElements(reading, value, element, valueNode);
    reading.findings.isSafe = isSafe;
    if (reading.isInvalid)
        return;
    const from = elaboration.nextOf(source.type);
    const isSame = withNoQualifiers(*elaboration, from)
        == withNoQualifiers(*elaboration, element);
    if (!isSame || !canCopy(reading, source, element))
        reading.notImplemented(node, "this assignment of elements");
    // dmd accepts some strings with another length than their target.
    if (source.isText && !slice.canHaveLengthOf(source))
        reading.notImplemented(node, "a string with another length");
    copyElements(reading, slice, source, node);
}


// Whether D gives each element of the type `element` the whole `value`.
private bool isElement(Reading)(
    ref Reading reading,
    in Value value,
    in Type element,
) {
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const kind = elaboration.kindOf(value.type);
    const isArray = kind == TypeTable.Kind.dynamicArray
        || kind == TypeTable.Kind.staticArray;
    return !isArray
        || conversionOf(*elaboration, value.type, element) != Match.none;
}


// Whether an element of `source` can be copied to one of the type `element`.
private bool canCopy(Reading)(
    ref Reading reading,
    in Value source,
    in Type element,
) {
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const from = elaboration.nextOf(source.type);
    return from == element
        || conversionOf(*elaboration, from, element) != Match.none;
}


// `value`, a slice, whose elements an assignment copies to elements of the type
// `element`. A string literal can get another type of characters.
private Value asElements(Reading)(
    ref Reading reading,
    in Value value,
    in Type element,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.strings: convertedText;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    if (!value.isText)
        return value;
    const fixed = elaboration
        .arrayOf(elaboration.qualified(element, Qualifiers.const_));
    const text = convertedText(reading, value, fixed, node);
    if (text.isNull)
        return value;
    return reading.isInvalid
        ? Value.init
        : text.get.withLength(reading.lengthOfText(text.get));
}


// The array literal at `node` as a slice of elements of the type `element`.
private Value literalAsElements(Reading)(
    ref Reading reading,
    in Type element,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: sliceOfArray;
    import std.range: walkLength;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const kind = elaboration.kindOf(element);
    if (kind == TypeTable.Kind.dynamicArray
            || kind == TypeTable.Kind.staticArray)
        reading.notImplemented(node, "an array literal for each element");
    const type = elaboration
        .staticArrayOf(element, reading.children(node).walkLength);
    // `auto`: it gets an address.
    auto literal = literalOf(reading, node, type).get;
    if (reading.isInvalid)
        return Value.init;
    literal.hasAddress = true;
    const isSafe = reading.findings.isSafe;
    const slice = sliceOfArray(reading, literal, node);
    reading.findings.isSafe = isSafe;
    return slice;
}


// Copies the elements of `source` to those of `target`. The program ends with
// an error when they do not have one length, or have common memory.
private void copyElements(Reading)(
    ref Reading reading,
    in Value target,
    in Value source,
    in NodeIndex node,
) {
    if (!target.canHaveLengthOf(source)) {
        reading.invalid;
        return;
    }
    static if (Reading.hasCode) {
        import snakebite.backends.bytecode.vm: Arg;
        import snakebite.backends.bytecode.writer: CodeWriter;
        import snakebite.language.call.druntimehook: DruntimeHook;

        const size =
            reading.factsOf(reading.elaboration.nextOf(target.type)).size;
        const to = reading.placeOf(target);
        const from = reading.placeOf(source);
        const conforms = reading.temporary(target.type);
        reading.store(target, conforms);
        reading.compareSlices(conforms, from, size);
        CodeWriter.PendingJumps valid;
        const isWhenValid = true;
        reading.addPending(
            valid,
            reading.branch(isWhenValid, conforms, bool.sizeof),
        );
        Arg[] noArguments;
        reading.callFileLineHook(
            reading.elaboration.planOf(DruntimeHook.rangeError),
            noArguments,
            reading.elaboration.fileNameAddress(reading.source.module_),
            reading.elaboration.lineOf(reading.source, node),
        );
        reading.resolveHere(valid);
        reading.copyElements(to, from, size);
    }
}


// The value at `node` as the initial or the new value of a variable of `type`.
// Each element of a static array can get one value, or the element of a slice
// with its index.
package Value valueFor(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
    in IsInitial isInitial,
) {
    import snakebite.frontends.rules.expressions: anyOperand, converted;
    import snakebite.frontends.rules.lifetimes: finishCopy, hasLifetime, made;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    if (isInitial && elaboration.kindOf(type).isAggregate)
        return structFor(reading, node, type);
    if (elaboration.kindOf(type) != TypeTable.Kind.staticArray
            || reading.node(node).kind == Node.Kind.arrayLiteral)
        return converted(reading, node, type);
    const value = reading.readFolded(node, () => anyOperand(reading, node));
    if (reading.isInvalid)
        return Value.init;
    // `auto`: in a new array of arrays, each inner element can get the value.
    auto element = elaboration.nextOf(type);
    while (isInitial
            && elaboration.kindOf(element) == TypeTable.Kind.staticArray
            && isElement(reading, value, element)
            && conversionOf(*elaboration, value.type, element) == Match.none)
        element = elaboration.nextOf(element);
    if (!isElement(reading, value, element)) {
        const isSlice = !value.isText
            && elaboration.kindOf(value.type) == TypeTable.Kind.dynamicArray;
        // An assignment also has to find out if the two have common memory.
        return isSlice && isInitial
            ? arrayOfSlice(reading, value, type, node)
            : implicitlyConverted(reading, value, type, node);
    }
    const each = reading.settled(
        implicitlyConverted(reading, value, element, node),
    );
    if (reading.isInvalid)
        return Value.init;
    const facts = reading.factsOf(type);
    // `auto`: it gets the owner of what the elements refer to.
    auto array = Value.ofNew(reading.reserveVariable(facts), type);
    array.points = each.points;
    const elementSize = reading.factsOf(element).size;
    const flat = elementSize == 0
        ? type
        : elaboration.staticArrayOf(element, facts.size / elementSize);
    reading.fillElements(
        reading.placeOf(wholeSlice(reading, array, flat, node)),
        reading.placeOf(each),
        elementSize,
    );
    if (hasLifetime(reading, type)) {
        if (!each.isShared && !each.isConstant)
            reading.notImplemented(
                node,
                "an array whose elements are copies of a new value",
            );
        if (each.isShared)
            finishCopy(reading, type, array.place, node);
    }
    return made(reading, array);
}


// The value at `node` as the initial one of a variable of the struct `type`. D
// gives a value of another type to a constructor.
private Value structFor(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.calls: constructedFrom;
    import snakebite.frontends.rules.expressions: anyOperand;
    import snakebite.frontends.rules.meanings: Meaning;
    import snakebite.frontends.syntax.identifiers: Identifiers;

    const value = anyOperand(reading, node);
    if (reading.isInvalid)
        return Value.init;
    const constructor = value.type.unqualified == type.unqualified
        ? Meaning.unset
        : memberOf(
            reading.elaboration,
            type,
            Identifiers.WellKnown.__ctor_,
            reading.source,
            node,
        );
    return constructor == Meaning.unset
        ? implicitlyConverted(reading, value, type, node)
        : constructedFrom(reading, node, type, constructor, value);
}


// The new array `array` as a slice. `type` is the static array that the memory
// is read as.
private Value wholeSlice(Reading)(
    ref Reading reading,
    in Value array,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: sliceOfArray;

    // `auto`: it gets an address.
    auto target = array.reinterpreted(type);
    target.hasAddress = true;
    const isSafe = reading.findings.isSafe;
    const slice = sliceOfArray(reading, target, node);
    // The slice does not leave the expression.
    reading.findings.isSafe = isSafe;
    return slice;
}


// A new static array of the type `type` with the elements of the slice `value`.
private Value arrayOfSlice(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.lifetimes: finishCopy, hasLifetime, made;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const element = elaboration.nextOf(type);
    const from = elaboration.nextOf(value.type);
    const isSame = withNoQualifiers(*elaboration, from)
        == withNoQualifiers(*elaboration, element);
    if (!isSame || !canCopy(reading, value, element))
        reading.notImplemented(node, "this static array from a slice");
    const source = reading.settled(value);
    // `auto`: it gets the owner of what the elements refer to.
    auto array =
        Value.ofNew(reading.reserveVariable(reading.factsOf(type)), type);
    array.points = source.points;
    copyElements(reading, wholeSlice(reading, array, type, node), source, node);
    if (!reading.isInvalid && hasLifetime(reading, type))
        finishCopy(reading, type, array.place, node);
    return reading.isInvalid ? Value.init : made(reading, array);
}
