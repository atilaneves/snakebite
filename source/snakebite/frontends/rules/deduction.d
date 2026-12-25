module snakebite.frontends.rules.deduction;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.typeconversions: conversionOf, Match;
import snakebite.frontends.rules.typetable: combined, Type, TypeTable;
import snakebite.frontends.syntax.numbers: MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Children, IndexParts, Node, ParameterUse, Qualifiers,
    TemplateParameterParts;


// The parameters of a template or of an `is()`, whose slots are open until a
// type gives them a meaning.
package struct Parameters {
    package Scope scope_;
    package Children nodes;

    package bool isEmpty() const @safe @nogc nothrow pure {
        return nodes.empty;
    }

    // The node of the parameter with `slot`, or none.
    private NodeIndex at(in MemberSlot slot) const @safe @nogc nothrow pure {
        foreach (node; nodes.save)
            if (scope_.node(node).parameterUse.slot == slot)
                return node;
        return NodeIndex.init;
    }
}


// How well `type` matches the pattern at `node`, which is a type with open
// parameters in it. The parameters that the pattern has get their meaning.
package Match deduced(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Type type,
) {
    return deduced(elaboration, parameters, node, Qualifiers.none, type);
}


// As above, for a pattern in a type that has the qualifiers `outer`.
private Match deduced(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Qualifiers outer,
    in Type type,
) {
    const scope_ = parameters.scope_;
    const item = scope_.node(node);
    if (item.kind == Node.Kind.qualified)
        return deduced(
            elaboration,
            parameters,
            scope_.firstChild(node),
            combined(outer, item.qualifiers),
            type,
        );

    // D compares a type that the source writes in the `is()` part by part,
    // also when it has no open parameter.
    const kind = elaboration.kindOf(type);
    if ((item.kind == Node.Kind.pointer && kind == TypeTable.Kind.pointer)
            || (item.kind == Node.Kind.slice
                && kind == TypeTable.Kind.dynamicArray))
        return ofNext(elaboration, parameters, node, outer, type);
    if (item.kind == Node.Kind.index && (kind == TypeTable.Kind.staticArray
            || kind == TypeTable.Kind.associativeArray))
        return ofIndex(elaboration, parameters, node, outer, type);

    if (!hasOpen(elaboration, scope_, node))
        return ofClosed(elaboration, scope_, node, outer, type);
    if (item.kind == Node.Kind.slot)
        return ofParameter(elaboration, parameters, node, outer, type);
    if (type.isAny(BasicType.null_))
        // `null` converts to each pointer, array and table, so it matches
        // them, but it gives no parameter in them a meaning.
        return ofNull(elaboration, scope_, node);
    if (kind == TypeTable.Kind.enum_) {
        // The values of the enum are what can match.
        const base = elaboration.nextOf(type);
        const match = deduced(elaboration, parameters, node, outer, base);
        return match == Match.none ? Match.none : Match.converts;
    }
    if (item.kind == Node.Kind.slice) {
        if (kind != TypeTable.Kind.staticArray)
            return Match.none;
        const match = ofNext(elaboration, parameters, node, outer, type);
        return match >= Match.qualifies ? Match.converts : Match.none;
    }
    // No type that this frontend has is an instance or a vector.
    if (item.kind == Node.Kind.pointer || item.kind == Node.Kind.index
            || item.kind == Node.Kind.instance
            || item.kind == Node.Kind.vector)
        return Match.none;
    scope_.notImplemented(node, "a parameter in this part of a type");
}


// Matches the elements of `type`, or what it points to, with the first child
// of the pattern at `node`.
private Match ofNext(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Qualifiers outer,
    in Type type,
) {
    return deduced(
        elaboration,
        parameters,
        parameters.scope_.firstChild(node),
        outer,
        elaboration.nextOf(type),
    );
}


private Match ofNull(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: typeAt;

    const kind = scope_.node(node).kind;
    if (kind == Node.Kind.pointer || kind == Node.Kind.slice)
        return Match.converts;
    if (kind != Node.Kind.index)
        return Match.none;
    // Without a type for its keys it is a static array.
    const key = scope_.parts!IndexParts(node).index;
    const isTable = hasOpen(elaboration, scope_, key)
        || !typeAt(elaboration, scope_, key).isNull;
    return isTable ? Match.converts : Match.none;
}


// Whether the source at `node` uses a parameter that is open.
package bool hasOpen(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    foreach (item; scope_.tree(node)) {
        if (item.kind != Node.Kind.slot)
            continue;
        const use = item.slotUse;
        if (use.depth == 0
                && elaboration.meaningIn(scope_, use.slot) == Meaning.open)
            return true;
    }
    return false;
}


private Match ofClosed(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Qualifiers outer,
    in Type type,
) {
    import snakebite.frontends.rules.compiletime: typeAt;

    const wanted = typeAt(elaboration, scope_, node);
    if (wanted.isNull)
        return Match.none;
    const target = elaboration.qualified(wanted.get, outer);
    // D does not compare the qualifiers of two basic types here.
    if (type.isBasic && type.unqualified == target.unqualified)
        return Match.exact;
    return conversionOf(elaboration, type, target);
}


private Match ofParameter(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Qualifiers outer,
    in Type type,
) {
    const scope_ = parameters.scope_;
    const slot = scope_.node(node).slotUse.slot;
    const parameter = parameters.at(slot);
    // The name of an `is()` is not one of its parameters.
    if (!parameter.isNone) {
        const kind = scope_.node(parameter).parameterUse.kind;
        if (kind == ParameterUse.Kind.value)
            return Match.none;
        if (kind != ParameterUse.Kind.type)
            scope_.notImplemented(
                node,
                "a parameter that is not a type as a part of a type",
            );
    }
    // `auto`: a static array changes the qualifiers that stay.
    auto own = without(outer, type.qualifiers);
    if (own.match == Match.none)
        return own.match;
    // dmd does not take `shared` from the elements of a static array.
    if (elaboration.kindOf(type) == TypeTable.Kind.staticArray)
        own.rest = combined(
            own.rest,
            cast(Qualifiers) (type.qualifiers & Qualifiers.shared_),
        );
    const bound = elaboration.qualified(type.unqualified, own.rest);
    elaboration.bind(scope_, slot, Meaning(bound));
    return own.match;
}


// How a type matches a parameter that has qualifiers in the pattern, and the
// qualifiers that the type of the parameter gets.
private struct Unwrapped {
    private Match match;
    private Qualifiers rest;
}


// Matches a type with the qualifiers `own` with a parameter that has the
// qualifiers `asked`.
private Unwrapped without(in Qualifiers asked, in Qualifiers own)
    @safe @nogc nothrow pure
{
    with (Qualifiers) {
        enum readOnlyInout = const_ | inout_;
        if (asked == none)
            return Unwrapped(Match.exact, own);
        if (asked == own)
            return Unwrapped(Match.exact);
        if (own == (asked | shared_) && !(asked & shared_))
            return Unwrapped(Match.exact, shared_);
        if (asked == shared_ && own & shared_)
            return Unwrapped(
                Match.exact,
                cast(Qualifiers) (own & ~shared_),
            );
        if (asked == const_)
            return Unwrapped(
                Match.qualifies,
                cast(Qualifiers) (own & shared_),
            );
        const isMatch = asked == (shared_ | const_)
            ? own & shared_ || own == immutable_
            : (asked == readOnlyInout && own == immutable_)
                || (asked == (shared_ | readOnlyInout)
                    && (own == immutable_ || own == (shared_ | inout_)));
        return Unwrapped(isMatch ? Match.qualifies : Match.none);
    }
}


// The pattern `a[b]` is a static array or an associative one.
private Match ofIndex(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Qualifiers outer,
    in Type type,
) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import std.algorithm.comparison: min;

    const scope_ = parameters.scope_;
    const parts = scope_.parts!IndexParts(node);
    if (elaboration.kindOf(type) == TypeTable.Kind.staticArray) {
        const match = ofLength(
            elaboration,
            parameters,
            parts.index,
            elaboration.lengthOf(type),
        );
        // dmd takes an array of another length for a pattern with a parameter
        // in the element: `int[1]` matches `T[3]`.
        if (match == Match.none && !hasOpen(elaboration, scope_, parts.base))
            return match;
        return ofNext(elaboration, parameters, node, outer, type);
    }
    if (!hasOpen(elaboration, scope_, parts.index)
            && typeAt(elaboration, scope_, parts.index).isNull)
        return Match.none;
    const keys = deduced(
        elaboration,
        parameters,
        parts.index,
        Qualifiers.none,
        elaboration.keyOf(type),
    );
    if (keys == Match.none)
        return keys;
    const values = ofNext(elaboration, parameters, node, outer, type);
    return min(keys, values);
}


// Matches the length of a static array with the pattern at `node`.
private Match ofLength(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in ulong length,
) {
    import snakebite.frontends.rules.compiletime:
        ofSize, oneMeaningOf, sizeOf;

    const scope_ = parameters.scope_;
    if (hasOpen(elaboration, scope_, node)) {
        const value = ofSize(elaboration, length);
        return ofValue(elaboration, parameters, node, value);
    }
    const wanted = oneMeaningOf(elaboration, scope_, node);
    const size = sizeOf(elaboration, scope_, wanted, node);
    return !size.isNull && size.get == length ? Match.exact : Match.none;
}


// Binds the parameter for a value at `node` to `value`.
private Match ofValue(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Meaning value,
) {
    import snakebite.frontends.rules.checking: convertedMeaning;
    import snakebite.frontends.rules.compiletime: typeAt;

    const scope_ = parameters.scope_;
    if (scope_.node(node).kind != Node.Kind.slot)
        return Match.none;
    const slot = scope_.node(node).slotUse.slot;
    const parameter = parameters.at(slot);
    if (parameter.isNone || scope_.node(parameter).parameterUse.kind
            != ParameterUse.Kind.value)
        return Match.none;
    const typeNode = scope_.parts!TemplateParameterParts(parameter).type;
    const type = typeAt(elaboration, scope_, typeNode);
    if (type.isNull)
        return Match.none;
    const converted =
        convertedMeaning(elaboration, scope_, value, type.get, node);
    if (!converted.isValue)
        return Match.none;
    elaboration.bind(scope_, slot, converted);
    return Match.exact;
}
