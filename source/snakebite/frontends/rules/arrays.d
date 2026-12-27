module snakebite.frontends.rules.arrays;


private:


import snakebite.backends.bytecode.guarded: Guard;
import snakebite.failure.report: internalFailure;
import snakebite.frontends.rules.assignments: Kept;
import snakebite.frontends.rules.entities: AssignedSlice;
import snakebite.frontends.rules.evaluation:
    refuseNext, stopNext, StoppedOperation;
import snakebite.frontends.rules.expressions: implicitlyConverted;
import snakebite.frontends.rules.mixins: unmixed;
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
    in Kept kept,
) {
    import snakebite.frontends.rules.assignments: canChange;
    import snakebite.frontends.rules.constructors: setsFirst;
    import snakebite.frontends.rules.lifetimes: hasLifetime;
    import snakebite.frontends.rules.value: Assignment;

    const parts = reading.parts!AssignParts(node);
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // `auto`: the value can decide when the slice comes.
    auto target = startElements(reading, node);
    if (reading.isInvalid)
        return Value.init;
    if (elaboration.kindOf(target.slice.type) != TypeTable.Kind.dynamicArray)
        reading.notImplemented(node, "an assignment to this slice");
    const element = elaboration.nextOf(target.slice.type);
    if (!setsFirst(reading, parts.target)
            && !canChange(reading, element, node))
        return reading.invalid;

    if (hasLifetime(reading, element))
        reading.notImplemented(
            node,
            "an assignment to elements that have a destructor or a postblit",
        );
    assignElements(reading, target, parts.value, node, kept);
    if (reading.isInvalid)
        return Value.init;
    reading.addAssignment;
    // `auto`: it gets what D knows of the assignment.
    auto result = target.slice.reinterpreted(target.slice.type);
    result.assignment = Assignment.itself;
    return result;
}


// The slice whose elements an assignment changes. Compiled code finds it before
// or after it makes the new value (`visitAssign`).
private struct ElementsTarget {
    // Before the value is there, only the type is right.
    private Value slice;
    // Only when the order of the parts of the assignment can count.
    private Nullable!AssignedSlice _assigned;

    // The code of the new value is there. `isFill` says that each element gets
    // it.
    private void finish(Reading)(ref Reading reading, in bool isFill) {
        if (_assigned.isNull)
            return;
        scope safety = reading.keepSafety;
        slice = isFill
            ? _assigned.get.forFill(reading)
            : _assigned.get.forCopy(reading);
    }
}


// Reads the target of the assignment at `node`.
private ElementsTarget startElements(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: assignedSlice;
    import snakebite.frontends.rules.order: isOrderSeen;

    const parts = reading.parts!AssignParts(node);
    const target = sliceOf(reading, parts.target);
    const isSeen = isOrderSeen(reading, target, parts.value)
        || changesFirst(reading, target)
        || reading.node(reading.firstChild(target)).kind == Node.Kind.assign;
    if (!isSeen) {
        const start = reading.mark;
        const slice = reading.settled(sliceToAssign(reading, target));
        // As for `assignedSlice`.
        if (reading.runsOnceSince(start))
            stopNext(reading, node, StoppedOperation.targetWithEffect);
        return ElementsTarget(slice);
    }
    scope safety = reading.keepSafety;
    // `auto`: the target keeps it and changes it.
    auto assigned = assignedSlice(reading, target);
    return ElementsTarget(assigned.slice, assigned.nullable);
}


// The slice that dmd assigns to for the one at `node`: it drops the last `[]`
// of `a[b .. c][]`.
private NodeIndex sliceOf(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.entities: hasBounds;

    if (hasBounds(reading, node))
        return node;
    const base = reading.firstChild(node);
    return reading.node(base).kind == Node.Kind.slice
        ? sliceOf(reading, base)
        : node;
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
    in Kept kept,
) {
    import snakebite.frontends.rules.expressions: anyOperand;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const element = elaboration.nextOf(target.slice.type);
    const targetNode = reading.parts!AssignParts(node).target;
    void copy(in Value source, in bool isLiteral) {
        const isFill = false;
        const from = reading.settled(source);
        target.finish(reading, isFill);
        if (reading.isInvalid)
            return;
        // dmd accepts some strings with another length than their target.
        if (from.isText && !target.slice.canHaveLengthOf(from))
            reading.notImplemented(node, "a string with another length");
        // dmd makes the elements that are arrays the ones of the source.
        const isOfArrays =
            elaboration.kindOf(element) == TypeTable.Kind.staticArray;
        const areStructs = hasStructs(*elaboration, element);
        if (isOfArrays && !areStructs)
            stopNext(reading, node, StoppedOperation.sharedArray);
        const isUsed = kept != Kept.none;
        // The place is that of a variable, and not of the value alone.
        if (isUsed && target.slice.isShared)
            stopNext(reading, node, StoppedOperation.copiedElements);
        // dmd gives the structs on the right as the value, and new elements for
        // each other type.
        const isSource = areStructs && !isLiteral;
        const result = !isUsed
            ? Guard.Result.none
            : isSource ? Guard.Result.source : Guard.Result.copy;
        const reference = wholeReference(reading, targetNode);
        const start = reading.position;
        copyElements(reading, target.slice, from, node, result);
        if (!reference.isNull && !reading.isInvalid)
            guardWholeReference(reading, reference.get, from, start);
    }

    if (reading.node(valueNode).kind == Node.Kind.arrayLiteral) {
        const literal = literalAsElements(reading, element, valueNode);
        if (!reading.isInvalid)
            copy(literal, /*isLiteral*/ true);
        return;
    }
    const value = reading.settled(anyOperand(reading, valueNode));
    if (reading.isInvalid)
        return;
    const isNull = value.type.isAny(BasicType.null_)
        && conversionOf(*elaboration, value.type, element) == Match.none;
    if (isNull) {
        // It is a slice with no elements. D compares the lengths when the
        // assignment runs.
        const type = elaboration.arrayOf(element);
        const empty = reading.owned(Value.ofInitial(type));
        copy(Value.ofPlace(empty.place, type), /*isLiteral*/ false);
        return;
    }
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
        if (!wholeReference(reading, targetNode).isNull)
            refuseNext(reading);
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
    copy(source, /*isLiteral*/ false);
}


// The `ref` variable with a static array that the slice at `node`, the target
// of an assignment, is all of, or null. While dmd compiles, it drops the `[]`
// there: a copy makes the variable refer to the array on the right, and one
// value for all the elements gives an unknown error.
private Nullable!(imported!"snakebite.frontends.rules.meanings".LocalIndex)
    wholeReference(Reading)(ref Reading reading, in NodeIndex written)
{
    import snakebite.frontends.rules.entities: hasBounds;
    import snakebite.frontends.rules.meanings: LocalIndex;
    import snakebite.frontends.rules.order: variableAt;

    static if (!Reading.hasCode)
        return Nullable!LocalIndex.init;
    else {
        const node = unmixed(reading, written);
        if (hasBounds(reading, node))
            return Nullable!LocalIndex.init;
        const local = variableAt(reading, reading.firstChild(node));
        if (local.isNull)
            return local;
        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        const variable = elaboration.locals[local.get];
        const isWhole = variable.isRef && elaboration.kindOf(variable.type)
            == TypeTable.Kind.staticArray;
        return isWhole ? local : Nullable!LocalIndex.init;
    }
}


// The code since `start` copies the elements of the slice `source` to those of
// the `ref` variable `index`.
private void guardWholeReference(Reading, LocalIndex, Position)(
    ref Reading reading,
    in LocalIndex index,
    in Value source,
    in Position start,
) {
    static if (Reading.hasCode) {
        import snakebite.backends.bytecode.writer: CodeWriter;

        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        const local = elaboration.locals[index];
        const isVariable = false;
        const isTargetVariable = true;
        reading.guardShared(
            start,
            Guard.Array(
                Guard.Source.slice,
                hasStructs(*elaboration, local.type),
                isVariable,
                isTargetVariable,
            ),
            CodeWriter.placeBehind(local.place),
            reading.placeOf(source),
            reading.factsOf(local.type).size,
            elaboration.lengthOf(local.type),
        );
    }
}


// Whether D gives each element of a variable of `type` the value at `node`,
// which is known to be valid for it.
package bool isForEachElement(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.expressions: anyOperand;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (elaboration.kindOf(type) != TypeTable.Kind.staticArray
            || reading.node(node).kind == Node.Kind.arrayLiteral)
        return false;
    // Nothing runs it a second time. `Value.init` is never read.
    Value value;
    reading.readDropped({ value = anyOperand(reading, node); });
    return isElement(reading, value, elaboration.nextOf(type));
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
// an error when they do not have one length, or have common memory. `result`
// says what the slice at `target` is after the copy while the program compiles,
// if the program uses the value of the assignment at `node`.
private void copyElements(Reading)(
    ref Reading reading,
    in Value target,
    in Value source,
    in NodeIndex node,
    in Guard.Result result,
) {
    if (!target.canHaveLengthOf(source)) {
        reading.invalid;
        return;
    }
    static if (Reading.hasCode) {
        import snakebite.backends.bytecode.writer: CodeWriter;
        import snakebite.frontends.rules.entities: failBounds;
        import snakebite.frontends.rules.layouts: innermost;
        import snakebite.language.call.druntimehook: DruntimeHook;

        const element = reading.elaboration.nextOf(target.type);
        const size = reading.factsOf(element).size;
        const to = reading.placeOf(target);
        const from = reading.placeOf(source);
        const conforms = reading.temporary(target.type);
        if (result != Guard.Result.none)
            reading.stopIfEmpty(
                to,
                node.value,
                StoppedOperation.emptyTarget,
            );
        const start = reading.position;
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
        reading.skipIfEmpty(start, to);
        // dmd copies structs one by one while it compiles, in the order that
        // reads each one before it changes.
        const inner = innermost(reading.elaboration.types, element);
        const isOfStructs = reading.elaboration.kindOf(inner).isAggregate;
        if (isOfStructs || result != Guard.Result.none)
            reading.guardMove(start, to, from, size, isOfStructs, result);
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

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (type.isBasic)
        return converted(reading, node, type);
    if (isInitial && elaboration.kindOf(type).isAggregate)
        return structFor(reading, node, type);
    if (elaboration.kindOf(type) != TypeTable.Kind.staticArray
            || reading.node(node).kind == Node.Kind.arrayLiteral)
        return converted(reading, node, type);
    // The value can be the one of each element.
    reading.takeWanted;
    const value = reading.readFolded(node, () => anyOperand(reading, node));
    if (reading.isInvalid)
        return Value.init;
    // Such a value can be a slice.
    const kind = elaboration.kindOf(value.type);
    const canBeSlice = value.type.isAny(BasicType.null_)
        || (kind == TypeTable.Kind.enum_
            && !elaboration.valuesOf(value.type).isBasic);
    if (canBeSlice && value.type != type
            && value.type != elaboration.nextOf(type))
        reading.notImplemented(node, "this value for a static array");
    const filled = filledElement(reading, value, type, isInitial, node);
    if (filled.isNull) {
        const isSlice = !value.isText
            && elaboration.kindOf(value.type) == TypeTable.Kind.dynamicArray;
        // An assignment also has to find out if the two have common memory.
        return isSlice && isInitial
            ? arrayOfSlice(reading, value, type, node)
            : implicitlyConverted(reading, value, type, node);
    }
    const element = filled.get;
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
        // D copies the value to each element, also when it is `S.init`.
        finishCopy(reading, StoredValue(type, array.place, node));
    }
    addUnowned(reading, array, node);
    return array;
}


// The type of the elements of the static array `type` that D gives the whole
// `value`, which is at `node`, or null when the array gets the value itself.
package Nullable!Type filledElement(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in IsInitial isInitial,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // `auto`: in a new array of arrays, each inner element can get the value.
    auto element = elaboration.nextOf(type);
    while (isInitial
            && elaboration.kindOf(element) == TypeTable.Kind.staticArray
            && isElement(reading, value, element)
            && conversionOf(*elaboration, value.type, element) == Match.none)
        element = elaboration.nextOf(element);
    if (!isElement(reading, value, element))
        return Nullable!Type.init;
    // Not each version of dmd accepts it.
    const isUncertain = value.type.isAny(BasicType.null_)
        && conversionOf(*elaboration, value.type, element) == Match.none;
    if (isUncertain)
        reading.notImplemented(node, "`null` as a static array");
    return element.nullable;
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
    const isThere = value.isNew
        && ((wanted.taker == Wanted.Taker.returnedVariable
                && value.isAt(reading.returnPlace))
            || (wanted.taker == Wanted.Taker.field
                && value.isAt(wanted.place)));
    if (isThere)
        reading.notImplemented(
            node,
            "a variable or a field that a constructor makes from a struct",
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


// Whether dmd knows the length of the slice that the expression at `node` is
// and makes a static array of it: the array is then the elements. If not, it
// copies them. The next instruction stops a run when this frontend does not
// know what dmd does.
private bool isStaticSlice(Reading)(
    ref Reading reading,
    in NodeIndex written,
) {
    import snakebite.frontends.rules.entities: hasBounds;
    import snakebite.frontends.rules.expressions: anyOperand;

    const node = unmixed(reading, written);
    if (reading.node(node).kind != Node.Kind.slice)
        return false;
    const parts = reading.parts!SliceParts(node);
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    Type base;
    // Only its type counts, and nothing runs it a second time.
    reading.readDropped({ base = anyOperand(reading, parts.base).type; });
    const isOfArray =
        elaboration.kindOf(base) == TypeTable.Kind.staticArray;
    if (!hasBounds(reading, node))
        return isOfArray;
    bool isFixed(in NodeIndex bound) {
        const kind = reading.node(unmixed(reading, bound)).kind;
        return kind == Node.Kind.integer
            || (isOfArray && kind == Node.Kind.dollar);
    }
    if (isFixed(parts.first) && isFixed(parts.end))
        return true;
    stopNext(reading, node, StoppedOperation.sharedArray);
    return false;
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
    const elements = wholeSlice(reading, array, type, node);
    const start = reading.position;
    copyElements(reading, elements, source, node, Guard.Result.none);
    if (reading.isInvalid)
        return Value.init;
    // dmd copies structs to a new variable.
    if (Reading.hasCode && !hasStructs(*elaboration, type)
            && isStaticSlice(reading, node))
        shareElements(reading, start, array, source);
    if (hasLifetime(reading, type))
        finishCopy(reading, StoredValue(type, array.place, node));
    addUnowned(reading, array, node);
    return array;
}


// The code from `start` on copies the elements of the slice `source` to the new
// static array `array`, which has the same elements in dmd while it compiles.
private void shareElements(Reading)(
    ref Reading reading,
    in imported!"snakebite.backends.bytecode.writer".CodeWriter.Position start,
    in Value array,
    in Value source,
) {
    const isVariable = false;
    const isTargetVariable = true;
    const shared_ = Guard.Array(
        Guard.Source.slice,
        /*hasStructs*/ false,
        isVariable,
        isTargetVariable,
    );
    reading.guardShared(
        start,
        shared_,
        array.place,
        source.place,
        reading.factsOf(array.type).size,
        reading.elaboration.lengthOf(array.type),
    );
}


// Whether the elements of the innermost array of `type` are structs.
package bool hasStructs(ref TypeTable types, in Type type) @safe nothrow pure {
    import snakebite.frontends.rules.layouts: innermost;

    return types.kindOf(innermost(types, type)).isAggregate;
}


// Where the static array `value` of the expression at `node` is, for a copy of
// it while the program compiles. Null, and the next instruction stops a run,
// when this frontend does not know what else has the array.
private Nullable!(Guard.Array) arrayAt(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.order: isStorage, variableAt;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const structs = hasStructs(*elaboration, value.type);
    if (value.isConstant || value.isNew)
        return Guard.Array(Guard.Source.new_, structs).nullable;
    const kind = reading.node(unmixed(reading, node)).kind;
    // An array and its only element are at one address.
    const inner = elaboration.nextOf(value.type);
    const isAmbiguous = elaboration.lengthOf(value.type) == 1
        && elaboration.kindOf(inner) == TypeTable.Kind.staticArray;
    const isResult = kind == Node.Kind.call && !value.hasAddress;
    // The temporary of a result is as a variable.
    if (isResult && !isAmbiguous) {
        const source =
            value.isResult ? Guard.Source.call : Guard.Source.place;
        const isVariable = true;
        return Guard.Array(source, structs, isVariable).nullable;
    }
    const isKnown = value.hasAddress && isStorage(reading, node);
    if (isKnown && !isAmbiguous) {
        const isVariable = !variableAt(reading, node).isNull;
        return Guard.Array(Guard.Source.place, structs, isVariable).nullable;
    }
    stopNext(reading, node, StoppedOperation.sharedArray);
    return Nullable!(Guard.Array).init;
}


// The storage at `place` of the expression at `node` has a part in a copy of a
// static array. If it is in a variable, the function has to know which one.
private void noteHolderOf(Reading)(
    ref Reading reading,
    in size_t place,
    in NodeIndex node,
) {
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.rules.order: holderOf;

    if (!CodeWriter.isInFrame(place) && !reading.isInReturnPlace(place))
        return;
    const holder = holderOf(reading, node);
    if (holder.isNull) {
        // It can be a field of the subject of a `with`.
        stopNext(reading, node, StoppedOperation.sharedArray);
        return;
    }
    const local = reading.elaboration.locals[holder.get];
    reading.noteHolder(local.place, reading.factsOf(local.type).size);
}


// What a copy of a static array changes.
package struct ArrayTarget {
    package size_t place;
    // The expression that is the target, or none for a new variable and for an
    // argument.
    package NodeIndex node;
    // Whether the target is a new variable, which gets a copy of an array of
    // structs. An argument does not.
    package bool isInitial;
}


// Copies the static array `value` of the expression at `valueNode` to `target`.
// The two are one array in dmd while it compiles.
package void storeArray(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex valueNode,
    in ArrayTarget target,
) {
    static if (!Reading.hasCode)
        reading.store(value, target.place);
    else {
        import snakebite.frontends.rules.order: isStorage, variableAt;

        // Nothing else has either of the two arrays.
        if (target.node.isNone && (value.isConstant || value.isNew)) {
            reading.store(value, target.place);
            return;
        }
        const isNamed = !target.node.isNone
            && !variableAt(reading, target.node).isNull;
        const isPointee = !target.node.isNone
            && reading.node(unmixed(reading, target.node)).kind
                == Node.Kind.dereference;
        const isStruct = hasStructs(reading.elaboration.types, value.type);
        // dmd copies the elements for these.
        if ((target.isInitial && isStruct) || (isPointee && !isStruct)) {
            reading.store(value, target.place);
            return;
        }
        if (target.isInitial && value.isResult) {
            reading.storeNew(value, target.place);
            return;
        }
        const isKnown = target.node.isNone
            || (!isPointee && isStorage(reading, target.node));
        if (!isKnown)
            stopNext(reading, target.node, StoppedOperation.sharedArray);
        const settled = reading.settled(value);
        // `auto`: it gets what the target is.
        auto array = arrayAt(reading, settled, valueNode);
        const start = reading.position;
        reading.store(settled, target.place);
        const isNew = !array.isNull && array.get.source == Guard.Source.new_;
        if (array.isNull || reading.position == start)
            return;
        array.get.isTargetVariable = target.isInitial || isNamed;
        if (!isNew && !array.get.isVariable)
            noteHolderOf(reading, settled.place, valueNode);
        if (!target.node.isNone && !isNamed)
            noteHolderOf(reading, target.place, target.node);
        reading.guardShared(
            start,
            array.get,
            target.place,
            isNew ? 0 : settled.place,
            reading.factsOf(value.type).size,
            /*numElements*/ 0,
        );
    }
}


// The function returns the static array `value` of the expression at `node`
// next.
package void noteReturnedArray(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    static if (Reading.hasCode) {
        const array = arrayAt(reading, value, node);
        if (array.isNull)
            return;
        const size = reading.factsOf(value.type).size;
        final switch (array.get.source) with (Guard.Source) {
            case new_:
                return;
            case call:
                reading.guardReturnedResult(value.instruction, size);
                return;
            case place:
                reading.guardReturned(array.get, value.place, size);
                return;
            case slice:
                internalFailure("a slice is no static array");
        }
    }
}
