module snakebite.frontends.rules.loops;


// The loops that the compiler runs: a `static foreach`, and a `foreach` over a
// sequence.
private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.syntax.numbers: MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation: Node, StaticForeachParts;


// The variables of a loop that the compiler runs.
package struct CompiledVariables {
    package MemberSlot element;
    package MemberSlot index; // can be none
    // Whether the loop goes from the last element to the first one.
    package bool isReverse;
    // The slot after the last one that the loop declares. Those of its body are
    // after its variables.
    package uint slotsEnd;

    private void bind(Lookup)(
        ref Elaboration!Lookup elaboration,
        in Scope scope_,
        in Meaning meaning,
        in size_t position,
    ) const {
        import snakebite.frontends.rules.compiletime: ofSize;

        elaboration.bind(scope_, element, meaning);
        if (!index.isNone)
            elaboration.bind(scope_, index, ofSize(elaboration, position));
    }

    // What the body declared for one element is not there for the next one,
    // but for the slots that `isKept` says yes to.
    package void forgetBody(Lookup, IsKept)(
        ref Elaboration!Lookup elaboration,
        in Scope scope_,
        scope IsKept isKept,
    ) const {
        import std.algorithm.comparison: max;

        const last =
            index.isNone ? element.value : max(element.value, index.value);
        foreach (slot; last + 1 .. slotsEnd)
            if (!isKept(MemberSlot(slot)))
                elaboration.bind(scope_, MemberSlot(slot), Meaning.unset);
    }
}


// The variables of the `static foreach` at `node`.
package CompiledVariables variablesOfStatic(in Scope scope_, in NodeIndex node)
    @safe
{
    const form = scope_.node(scope_.parts!StaticForeachParts(node).form);
    const slot = scope_.node(node).memberSlot;
    return CompiledVariables(
        element: slot,
        index: form.foreachUse.hasIndex
            ? MemberSlot(slot.value + 1)
            : MemberSlot.init,
        isReverse: form.foreachUse.isReverse,
        slotsEnd: form.slotsEnd,
    );
}


// Goes over what the `static foreach` at `node` goes over. For each element it
// gives the variables of the loop their meaning and calls `visit`, which reads
// the body and returns whether to go on. The result says whether the loop is
// valid and each `visit` said yes.
package bool eachOfStatic(Lookup, Visit)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    scope Visit visit,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.evaluation: withValue;

    const parts = scope_.parts!StaticForeachParts(node);
    const variables = variablesOfStatic(scope_, node);
    const meaning = meaningOf(elaboration, scope_, parts.sequence);
    const sequence =
        withValue(elaboration, scope_, meaning, parts.sequence);
    if (!sequence.isValid)
        return false;
    if (!scope_.isAbsent(parts.end))
        return eachNumber(
            elaboration,
            scope_,
            node,
            sequence,
            variables,
            visit,
        );
    if (sequence.isSequence)
        return eachItem(
            elaboration,
            scope_,
            parts.sequence,
            sequence,
            variables,
            visit,
        );
    const length = lengthOf(elaboration, scope_, node, sequence);
    foreach (step; 0 .. length) {
        const index = variables.isReverse ? length - 1 - step : step;
        const element = elementOf(elaboration, scope_, sequence, index);
        variables.bind(elaboration, scope_, element, index);
        if (!visit())
            return false;
    }
    return true;
}


// As above, for `sequence`, which the expression at `node` is.
package bool eachItem(Lookup, Visit)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning sequence,
    in CompiledVariables variables,
    scope Visit visit,
) {
    import snakebite.frontends.rules.compiletime: itemInExpression;

    checkPart(elaboration, scope_, node, sequence);
    const length = elaboration.itemsOf(sequence).length;
    foreach (step; 0 .. length) {
        const index = variables.isReverse ? length - 1 - step : step;
        variables.bind(
            elaboration,
            scope_,
            itemInExpression(elaboration, sequence, index),
            index,
        );
        if (!visit())
            return false;
    }
    return true;
}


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


// As `eachOfStatic`, for the numbers of the range that starts with `first`.
private bool eachNumber(Lookup, Visit)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning first,
    in CompiledVariables variables,
    scope Visit visit,
) {
    import snakebite.frontends.rules.compiletime: oneMeaningOf;
    import snakebite.frontends.rules.types:
        commonTypeOfArms, factsOf, isCharacter, normalised, promoted;
    import snakebite.frontends.rules.typetable: Type;
    import snakebite.frontends.syntax.representation: BasicType;

    const parts = scope_.parts!StaticForeachParts(node);
    const last = oneMeaningOf(elaboration, scope_, parts.end);
    if (!last.isValid)
        return false;
    const areIntegers = isInteger(elaboration, first)
        && isInteger(elaboration, last) && variables.index.isNone;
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
        const bits = variables.isReverse ? to - 1 - step : from + step;
        const value = TypedValue(Type(type), bits.normalised(type));
        const index = 0; // Such a loop has no index.
        variables.bind(elaboration, scope_, elaboration.ofValue(value), index);
        if (!visit())
            return false;
    }
    return true;
}


private bool isInteger(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    return meaning.isValue && elaboration.valueOf(meaning).type.isInteger;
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
