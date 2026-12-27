module snakebite.frontends.rules.loops;


// The loops that the compiler runs: a `static foreach`, and a `foreach` over a
// sequence.
private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.syntax.numbers: MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    ForeachParts, ForeachUse, Node;


// Goes over what the loop at `node` goes over. For each element it gives the
// variables of the loop their meaning and calls `visit`, which reads the body
// and returns whether to go on. The result says whether the loop is valid and
// each `visit` said yes.
package bool eachElement(Lookup, Visit)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    scope Visit visit,
) {
    import snakebite.frontends.rules.compiletime:
        itemInExpression, meaningOf, ofSize;
    import snakebite.frontends.rules.evaluation: withValue;

    const parts = scope_.parts!ForeachParts(node);
    const form = scope_.node(parts.form);
    const use = form.foreachUse;
    const isRange = !scope_.isAbsent(parts.end);
    if (isRange && !use.isStatic)
        scope_.notImplemented(node, runtimeLoop);
    const meaning = meaningOf(elaboration, scope_, parts.sequence);
    if (!meaning.isSequence && !use.isStatic)
        scope_.notImplemented(node, runtimeLoop);
    const sequence =
        withValue(elaboration, scope_, meaning, parts.sequence);
    if (!sequence.isValid)
        return false;

    const slot = scope_.node(node).memberSlot;
    const indexSlot = MemberSlot(slot.value + 1);
    bool visitElement(in Meaning element, in size_t index) {
        elaboration.bind(scope_, slot, element);
        if (use.hasIndex)
            elaboration.bind(scope_, indexSlot, ofSize(elaboration, index));
        return visit();
    }

    if (isRange)
        return eachNumber(
            elaboration,
            scope_,
            node,
            sequence,
            (in Meaning element) => visitElement(element, /*index*/ 0),
        );
    const isOfSequence = sequence.isSequence;
    if (isOfSequence)
        checkPart(elaboration, scope_, parts.sequence, sequence);
    const length = isOfSequence
        ? elaboration.itemsOf(sequence).length
        : lengthOf(elaboration, scope_, node, sequence);
    foreach (step; 0 .. length) {
        const index = use.isReverse ? length - 1 - step : step;
        const element = isOfSequence
            ? itemInExpression(elaboration, sequence, index)
            : elementOf(elaboration, scope_, sequence, index);
        if (!visitElement(element, index))
            return false;
    }
    return true;
}


// The first slot of the body of the loop at `node`, which has the form `use`.
// The slots of its variables are before it.
package uint firstSlotOfBody(in Node node, in ForeachUse use)
    @safe @nogc nothrow pure
{
    const numVariables = use.hasIndex ? 2 : 1;
    return node.memberSlot.value + numVariables;
}


private enum runtimeLoop =
    "a `foreach` over something that is not a sequence";


// The number of elements of `array`, which the loop at `node` goes over.
private size_t lengthOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning array,
) {
    import snakebite.frontends.rules.images: numElementsOf;
    import snakebite.frontends.rules.meanings: textOfBits;
    import snakebite.frontends.rules.typetable: TypeTable;

    if (array.isValue) {
        const value = elaboration.valueOf(array);
        const kind = elaboration.kindOf(value.type);
        if (kind == TypeTable.Kind.staticArray)
            return cast(size_t) elaboration.lengthOf(value.type);
        if (kind == TypeTable.Kind.dynamicArray) {
            const text = textOfBits(value.bits);
            const next = elaboration.nextOf(value.type);
            return text.isNone
                ? 0
                : numElementsOf(elaboration, scope_, text, next);
        }
    }
    scope_.notImplemented(
        node,
        "a `static foreach` over something that is not a sequence or an array",
    );
}


private Meaning elementOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning array,
    in size_t index,
) {
    import snakebite.frontends.rules.images: partOf;
    import snakebite.frontends.rules.layouts: factsOf;

    const value = elaboration.valueOf(array);
    const type = elaboration.nextOf(value.type);
    const start = index * factsOf(elaboration, scope_, type).size;
    return elaboration.ofValue(partOf(elaboration, scope_, value, type, start));
}


// Calls `visit` with each number of the range that starts with `first`, which
// the loop at `node` goes over.
private bool eachNumber(Lookup, Visit)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning first,
    scope Visit visit,
) {
    import snakebite.frontends.rules.compiletime: oneMeaningOf;
    import snakebite.frontends.rules.types:
        commonTypeOfArms, factsOf, isCharacter, normalised, promoted;
    import snakebite.frontends.rules.typetable: Type;
    import snakebite.frontends.syntax.representation: BasicType;

    const parts = scope_.parts!ForeachParts(node);
    const last = oneMeaningOf(elaboration, scope_, parts.end);
    if (!last.isValid)
        return false;
    const form = scope_.node(parts.form).foreachUse;
    const areIntegers = isInteger(elaboration, first)
        && isInteger(elaboration, last) && !form.hasIndex;
    if (!areIntegers)
        scope_.notImplemented(
            parts.end,
            "a `static foreach` over this range",
        );
    const start = elaboration.valueOf(first);
    const end = elaboration.valueOf(last);
    const isOneType = start.type.basic == end.type.basic;
    // D has no next value for a `bool`.
    if (isOneType && start.type.basic == BasicType.bool_)
        return false;
    const own = start.type.basic.isCharacter
        ? start.type.basic
        : start.type.basic.promoted;
    const type = isOneType
        ? own
        : commonTypeOfArms(start.type.basic, end.type.basic);
    const from = start.bits.normalised(type);
    const to = end.bits.normalised(type);
    const isEmpty = type.factsOf.isUnsigned
        ? from >= to
        : cast(long) from >= cast(long) to;
    const length = isEmpty ? 0 : to - from;
    // dmd makes an array of all the numbers first. If it can do so depends on
    // the memory of the machine.
    enum maxNumbers = 1 << 24;
    if (length > maxNumbers)
        scope_.notImplemented(
            parts.end,
            "a `static foreach` over so many numbers",
        );
    foreach (step; 0 .. length) {
        const bits = form.isReverse ? to - 1 - step : from + step;
        const value = TypedValue(Type(type), bits.normalised(type));
        if (!visit(elaboration.ofValue(value)))
            return false;
    }
    return true;
}


private bool isInteger(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    return meaning.isValue && elaboration.valueOf(meaning).type.isNumber;
}


// Stops when `sequence`, which the expression at `node` is, is a part of a
// sequence and dmd reads an item of it in another manner than as an item of
// `sequence`: see `itemInExpression`.
private void checkPart(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning sequence,
) {
    import snakebite.frontends.rules.typetable: isDeclaredByName;
    import snakebite.frontends.syntax.representation: Qualifiers;
    import std.algorithm.searching: all, any;

    if (scope_.node(node).kind != Node.Kind.slice)
        return;
    const hasQualified = elaboration.itemsOf(sequence).any!(
        item => item.isType && item.type.qualifiers != Qualifiers.none
            && elaboration.kindOf(item.type).isDeclaredByName
    );
    if (!hasQualified)
        return;
    import snakebite.frontends.rules.compiletime: meaningOf;

    const whole = meaningOf(elaboration, scope_, scope_.firstChild(node));
    const isOfTypes = whole.isSequence
        && elaboration.itemsOf(whole).all!(item => item.isType);
    if (!isOfTypes)
        scope_.notImplemented(node, "a part of a sequence with a value");
}
