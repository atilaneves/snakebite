module snakebite.frontends.rules.arrays;


private:


import snakebite.frontends.rules.entities: FilledSlice;
import snakebite.frontends.rules.expressions: implicitlyConverted;
import snakebite.frontends.rules.typeconversions: withNoQualifiers;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Access, Addressable, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    AssignParts, BasicType, Node, Qualifiers, SliceParts;
import std.typecons: Flag, nullable, Nullable;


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
    import snakebite.frontends.rules.lifetimes: addUnowned, constructPart;
    import snakebite.frontends.rules.reading: Wanted;
    import snakebite.frontends.rules.returns: IsConstructed, placeForNew;
    import snakebite.frontends.rules.value: joined;
    import std.range: walkLength;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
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
    const place = placeForNew(reading, wanted, type, IsConstructed.no);
    // `auto`: it gets the owner of what the elements refer to.
    auto result = Value.ofNew(place, type);
    size_t offset;
    foreach (child; reading.children(node)) {
        const target = CodeWriter.placeAfter(place, offset);
        reading.wanted = Wanted(Wanted.Taker.part, target);
        const value = converted(reading, child, element);
        if (reading.isInvalid)
            return Value.init.nullable;
        constructPart(reading, value, target, child);
        result.points = result.points.joined(value.points);
        offset += size;
    }
    addUnowned(reading, result, node);
    return result.nullable;
}


// `a[] = b` and `a[c .. d] = b`, at `node`: each element of the target gets the
// value, or the element of the value with its index.
package Value elementsAssignment(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.assignments: canChange;
    import snakebite.frontends.rules.lifetimes: hasLifetime;
    import snakebite.frontends.rules.value: Assignment;

    const parts = reading.parts!AssignParts(node);
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // `auto`: the rules can read the target again.
    auto target = startElements(reading, node);
    if (reading.isInvalid)
        return Value.init;
    if (elaboration.kindOf(target.slice.type) != TypeTable.Kind.dynamicArray)
        reading.notImplemented(node, "an assignment to this slice");
    const element = elaboration.nextOf(target.slice.type);
    if (!canChange(reading, element, node))
        return reading.invalid;

    if (hasLifetime(reading, element))
        reading.notImplemented(
            node,
            "an assignment to elements that have a destructor or a postblit",
        );
    assignElements(reading, target, parts.value, node);
    if (reading.isInvalid)
        return Value.init;
    reading.addEffect;
    // `auto`: it gets what D knows of the assignment.
    auto result = target.slice.reinterpreted(target.slice.type);
    result.assignment = Assignment.itself;
    return result;
}


// The slice whose elements an assignment changes. Compiled code finds it before
// or after it makes the new value (`visitAssign`).
private struct ElementsTarget {
    private Value slice;
    private NodeIndex _node;
    // Whether the slice has an effect, so that a copy finds it first.
    private bool _isOnce;
    // Only when the order of the slice and the new value can count.
    private Nullable!FilledSlice _filled;

    // The new value is there. `isFill` says that each element gets it.
    private void finish(Reading)(ref Reading reading, in bool isFill) {
        if (_filled.isNull)
            return;
        scope safety = reading.keepSafety;
        if (isFill)
            slice = _filled.get.afterValue(reading, _node);
        else if (!_isOnce)
            slice = reading.settled(sliceToAssign(reading, _node));
    }
}


// Reads the target of the assignment at `node`.
private ElementsTarget startElements(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: filledSlice;
    import snakebite.frontends.rules.order: isOrderSeen;

    const parts = reading.parts!AssignParts(node);
    const target = sliceOf(reading, parts.target);
    const isFill = changesFirst(reading, target)
        && isFillOf(reading, target, parts.value);
    if (reading.isInvalid)
        return ElementsTarget.init;
    if (!isFill && !isOrderSeen(reading, target, parts.value)) {
        const slice = reading.settled(sliceToAssign(reading, target));
        return ElementsTarget(slice, target);
    }
    const start = reading.mark;
    scope safety = reading.keepSafety;
    // `auto`: the target keeps it and changes it.
    auto filled = filledSlice(reading, target, isFill);
    return ElementsTarget(
        filled.slice,
        target,
        reading.runsOnceSince(start),
        filled.nullable,
    );
}


// The slice that dmd assigns to for the one at `node`: it drops the last `[]`
// of `a[b .. c][]` and of `(a = b)[]`.
private NodeIndex sliceOf(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.entities: hasBounds;

    if (hasBounds(reading, node))
        return node;
    const base = reading.firstChild(node);
    const kind = reading.node(base).kind;
    if (kind == Node.Kind.slice)
        return sliceOf(reading, base);
    if (kind == Node.Kind.assign && isSlice(reading, base))
        reading.notImplemented(
            node,
            "an assignment to an expression that is no variable",
        );
    return node;
}


// Whether the expression at `node` is a slice. It gets no code.
private bool isSlice(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.expressions: anyOperand;

    const start = reading.mark;
    const value = anyOperand(reading, node);
    reading.discardSince(start);
    return !reading.isInvalid && reading.elaboration.kindOf(value.type)
        == TypeTable.Kind.dynamicArray;
}


// Whether the second bound of the slice at `node` can change the first one.
private bool changesFirst(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.entities: hasBounds;
    import snakebite.frontends.rules.order: canAssign;

    if (!Reading.hasCode || !hasBounds(reading, node))
        return false;
    const parts = reading.parts!SliceParts(node);
    return reading.node(parts.first).kind != Node.Kind.integer
        && canAssign(reading, parts.end);
}


// Whether each element of the slice at `targetNode` gets the whole value at
// `valueNode`. The two get no code.
private bool isFillOf(Reading)(
    ref Reading reading,
    in NodeIndex targetNode,
    in NodeIndex valueNode,
) {
    import snakebite.frontends.rules.expressions: anyOperand;

    if (reading.node(valueNode).kind == Node.Kind.arrayLiteral)
        return false;
    const start = reading.mark;
    const target = sliceToAssign(reading, targetNode);
    if (reading.isInvalid)
        return false;
    const value = anyOperand(reading, valueNode);
    reading.discardSince(start);
    return !reading.isInvalid && isElement(
        reading,
        value,
        reading.elaboration.nextOf(target.type),
    );
}


// The slice at `node` whose elements get a value. It does not leave the
// expression.
private Value sliceToAssign(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.expressions: anyOperand;

    scope safety = reading.keepSafety;
    return anyOperand(reading, node);
}


// Gives the elements of `target` the value at `valueNode`.
private void assignElements(Reading)(
    ref Reading reading,
    ref ElementsTarget target,
    in NodeIndex valueNode,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: anyOperand;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const element = elaboration.nextOf(target.slice.type);
    void copy(in Value source) {
        const isFill = false;
        target.finish(reading, isFill);
        if (!reading.isInvalid)
            copyElements(reading, target.slice, source, node);
    }

    if (reading.node(valueNode).kind == Node.Kind.arrayLiteral) {
        const literal = literalAsElements(reading, element, valueNode);
        if (!reading.isInvalid)
            copy(literal);
        return;
    }
    const value = reading.settled(anyOperand(reading, valueNode));
    if (reading.isInvalid)
        return;
    if (isElement(reading, value, element)) {
        const each = reading.settled(
            implicitlyConverted(reading, value, element, valueNode),
        );
        if (reading.isInvalid)
            return;
        // A load through a null pointer fails also when there is no element.
        const loaded =
            each.access == Access.direct ? each : reading.owned(each);
        const isFill = true;
        target.finish(reading, isFill);
        if (reading.isInvalid)
            return;
        reading.fillElements(
            reading.placeOf(target.slice),
            reading.placeOf(loaded),
            reading.factsOf(element).size,
        );
        return;
    }

    const kind = elaboration.kindOf(value.type);
    const source = kind == TypeTable.Kind.staticArray
        ? innerSlice(reading, value, valueNode)
        : asElements(reading, value, element, valueNode);
    if (reading.isInvalid)
        return;
    const from = elaboration.nextOf(source.type);
    const isSame = withNoQualifiers(*elaboration, from)
        == withNoQualifiers(*elaboration, element);
    if (!isSame || !canCopy(reading, source, element))
        reading.notImplemented(node, "this assignment of elements");
    // dmd accepts some strings with another length than their target.
    if (source.isText && !target.slice.canHaveLengthOf(source))
        reading.notImplemented(node, "a string with another length");
    copy(source);
}


// Whether D gives each element of the type `element` the whole `value`.
private bool isElement(Reading)(
    ref Reading reading,
    in Value value,
    in Type element,
) {
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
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
    auto elaboration = reading.elaboration;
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
    auto elaboration = reading.elaboration;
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
    import std.range: walkLength;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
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
    literal.addressable = Addressable.yes;
    return innerSlice(reading, literal, node);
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
        import snakebite.backends.bytecode.writer: CodeWriter;
        import snakebite.frontends.rules.entities: failBounds;
        import snakebite.language.call.druntimehook: DruntimeHook;

        const size =
            reading.factsOf(reading.elaboration.nextOf(target.type)).size;
        const to = reading.placeOf(target);
        const from = reading.placeOf(source);
        const conforms = reading.temporary(target.type);
        reading.copyConformingElements(to, from, size, conforms, () {
            CodeWriter.PendingJumps valid;
            const isWhenValid = true;
            reading.addPending(
                valid,
                reading.branch(isWhenValid, conforms, bool.sizeof),
            );
            const size_t[0] noPlaces;
            failBounds(reading, DruntimeHook.rangeError, noPlaces, node);
            reading.resolveHere(valid);
        });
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
    import snakebite.frontends.rules.lifetimes:
        addUnowned, finishCopy, hasLifetime, StoredValue;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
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
    // Not each version of dmd accepts it.
    const isUncertain = value.type.isAny(BasicType.null_)
        && conversionOf(*elaboration, value.type, element) == Match.none;
    if (isUncertain)
        reading.notImplemented(node, "`null` as a static array");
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
            finishCopy(reading, StoredValue(type, array.place, node));
    }
    addUnowned(reading, array, node);
    return array;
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
    import snakebite.frontends.rules.reading: Wanted;
    import snakebite.frontends.syntax.identifiers: Identifiers;

    const wanted = reading.wanted;
    const value = anyOperand(reading, node);
    if (reading.isInvalid)
        return Value.init;
    const constructor = value.type.unqualified == type.unqualified
        ? Meaning.unset
        : memberOf(
            *reading.elaboration,
            type,
            Identifiers.WellKnown.__ctor_,
            reading.source,
            node,
        );
    if (constructor == Meaning.unset)
        return implicitlyConverted(reading, value, type, node);
    if (wanted.taker == Wanted.Taker.returnedVariable && value.isNew
            && value.isAt(reading.returnPlace))
        reading.notImplemented(
            node,
            "a returned variable that a constructor makes from a struct",
        );
    return constructedFrom(reading, node, type, constructor, value, wanted);
}


// The new array `array` as a slice. `type` is the static array that the memory
// is read as.
private Value wholeSlice(Reading)(
    ref Reading reading,
    in Value array,
    in Type type,
    in NodeIndex node,
) {
    // `auto`: it gets an address.
    auto target = array.reinterpreted(type);
    target.addressable = Addressable.yes;
    return innerSlice(reading, target, node);
}


// The static array `array` of the expression at `node` as a slice that does not
// leave the expression.
package Value innerSlice(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: sliceOfArray;

    scope safety = reading.keepSafety;
    return sliceOfArray(reading, array, node);
}


// A new static array of the type `type` with the elements of the slice `value`.
private Value arrayOfSlice(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.lifetimes:
        addUnowned, finishCopy, hasLifetime, StoredValue;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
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
    if (reading.isInvalid)
        return Value.init;
    if (hasLifetime(reading, type))
        finishCopy(reading, StoredValue(type, array.place, node));
    addUnowned(reading, array, node);
    return array;
}
