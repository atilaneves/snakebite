module snakebite.frontends.rules.deduction;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.typeconversions: conversionOf, Match;
import snakebite.frontends.rules.typetable: combined, Type, TypeTable;
import snakebite.frontends.syntax.representation:
    BasicType, Node, ParameterUse, Qualifiers, SlotUse;


// The parameters of a template or of an `is()`, whose slots are open until a
// type gives them a meaning.
package struct Parameters {
    private Scope _scope;
    private uint _first;
    private uint _end;

    // `first` is the node of the first one, and `end` the node after the last
    // one.
    package this(in Scope scope_, in uint first, in uint end)
        @safe @nogc nothrow pure
    {
        _scope = scope_;
        _first = first;
        _end = end;
    }

    // The node of the parameter with the slot `slot`, or `Node.noName`.
    private uint at(in uint slot) const @safe @nogc nothrow pure {
        for (uint node = _first; node != _end; node = _scope.after(node))
            if (ParameterUse(_scope.node(node)).slot == slot)
                return node;
        return Node.noName;
    }
}


// How well `type` matches the pattern at `node`, which is a type with open
// parameters in it. The parameters that the pattern has get their meaning.
package Match deduced(Host)(
    ref Elaboration!Host elaboration, in Parameters parameters, in uint node,
    in Type type,
) {
    return deduced(
        elaboration, parameters, node, Qualifiers.none, type);
}


// As above, for a pattern in a type that has the qualifiers `outer`.
private Match deduced(Host)(
    ref Elaboration!Host elaboration, in Parameters parameters, in uint node,
    in Qualifiers outer, in Type type,
) {
    const scope_ = parameters._scope;
    const item = scope_.node(node);
    if (item.kind == Node.Kind.qualified)
        return deduced(elaboration, parameters, node + 1,
            combined(outer, cast(Qualifiers) item.small), type);

    // D compares a type that the source writes in the `is()` part by part,
    // also when it has no open parameter.
    auto types = &elaboration.meanings.types;
    const kind = types.kindOf(type);
    if ((item.kind == Node.Kind.pointer && kind == TypeTable.Kind.pointer)
            || (item.kind == Node.Kind.slice
                && kind == TypeTable.Kind.dynamicArray))
        return deduced(elaboration, parameters, node + 1, outer,
            types.nextOf(type));
    if (item.kind == Node.Kind.index && (kind == TypeTable.Kind.staticArray
            || kind == TypeTable.Kind.associativeArray))
        return ofIndex(elaboration, parameters, node, outer, type);

    if (!hasOpen(elaboration, scope_, node))
        return ofClosed(elaboration, scope_, node, outer, type);
    if (item.kind == Node.Kind.slot)
        return ofParameter(elaboration, parameters, node, outer, type);
    if (type.unqualified == Type(BasicType.null_))
        // `null` converts to each pointer, array and table, so it matches
        // them, but it gives no parameter in them a meaning.
        return ofNull(elaboration, scope_, node);
    if (kind == TypeTable.Kind.enum_)
        // The values of the enum are what can match.
        return deduced(elaboration, parameters, node, outer,
                types.nextOf(type)) == Match.none
            ? Match.none : Match.converts;
    switch (item.kind) with (Node.Kind) {
        case slice:
            if (kind != TypeTable.Kind.staticArray)
                return Match.none;
            return deduced(elaboration, parameters, node + 1, outer,
                    types.nextOf(type)) >= Match.qualifies
                ? Match.converts : Match.none;
        case pointer, index:
        // No type that this frontend has is an instance or a vector.
        case instance, vector:
            return Match.none;
        default:
            scope_.syntax.notImplemented(
                node, "a parameter in this part of a type");
    }
}


private Match ofNull(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    import snakebite.frontends.rules.compiletime: typeAt;

    with (Node.Kind) switch (scope_.node(node).kind) {
        case pointer, slice:
            return Match.converts;
        case index: {
            // Without a type for its keys it is a static array.
            const indexNode = scope_.after(node + 1);
            const isTable = hasOpen(elaboration, scope_, indexNode)
                || !typeAt(elaboration, scope_, indexNode).isNull;
            return isTable ? Match.converts : Match.none;
        }
        default:
            return Match.none;
    }
}


// Whether the source at `node` uses a parameter that is open.
package bool hasOpen(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    foreach (index; node .. scope_.after(node)) {
        const item = scope_.node(index);
        if (item.kind != Node.Kind.slot)
            continue;
        const use = SlotUse(item);
        if (use.depth == 0
                && elaboration.meaningIn(scope_, use.slot) == Meaning.open)
            return true;
    }
    return false;
}


private Match ofClosed(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
    in Qualifiers outer, in Type type,
) {
    import snakebite.frontends.rules.compiletime: typeAt;

    const wanted = typeAt(elaboration, scope_, node);
    if (wanted.isNull)
        return Match.none;
    const target = elaboration.meanings.types.qualified(wanted.get, outer);
    // D does not compare the qualifiers of two basic types here.
    if (type.isBasic && type.unqualified == target.unqualified)
        return Match.exact;
    return conversionOf(elaboration, type, target);
}


private Match ofParameter(Host)(
    ref Elaboration!Host elaboration, in Parameters parameters, in uint node,
    in Qualifiers outer, in Type type,
) {
    const slot = SlotUse(parameters._scope.node(node)).slot;
    const parameter = parameters.at(slot);
    if (parameter != Node.noName) {
        const kind = ParameterUse(parameters._scope.node(parameter)).kind;
        if (kind == ParameterUse.Kind.value)
            return Match.none;
        if (kind != ParameterUse.Kind.type)
            parameters._scope.syntax.notImplemented(
                node, "a parameter that is not a type as a part of a type");
    }
    Qualifiers rest;
    const match = without(outer, type.qualifiers, rest);
    if (match == Match.none)
        return match;
    const bound = elaboration.meanings.types.qualified(
        type.unqualified, rest);
    elaboration.bind(parameters._scope, slot, Meaning(bound));
    return match;
}


// Matches a type with the qualifiers `own` with a parameter that has the
// qualifiers `asked`. `rest` is what the parameter gets.
private Match without(
    in Qualifiers asked, in Qualifiers own, out Qualifiers rest,
) @safe @nogc nothrow pure {
    with (Qualifiers) {
        enum readOnlyInout = const_ | inout_;
        if (asked == none) {
            rest = own;
            return Match.exact;
        }
        if (asked == own)
            return Match.exact;
        if (own == (asked | shared_) && !(asked & shared_)) {
            rest = shared_;
            return Match.exact;
        }
        if (asked == shared_ && own & shared_) {
            rest = cast(Qualifiers) (own & ~shared_);
            return Match.exact;
        }
        if (asked == const_) {
            rest = cast(Qualifiers) (own & shared_);
            return Match.qualifies;
        }
        if (asked == (shared_ | const_))
            return own & shared_ || own == immutable_
                ? Match.qualifies : Match.none;
        if (asked == readOnlyInout)
            return own == immutable_ ? Match.qualifies : Match.none;
        if (asked == (shared_ | readOnlyInout))
            return own == immutable_ || own == (shared_ | inout_)
                ? Match.qualifies : Match.none;
        return Match.none;
    }
}


// The pattern `a[b]` is a static array or an associative one.
private Match ofIndex(Host)(
    ref Elaboration!Host elaboration, in Parameters parameters, in uint node,
    in Qualifiers outer, in Type type,
) {
    import snakebite.frontends.rules.compiletime: meaningOf, ofOne, ofSize;
    import std.algorithm.comparison: min;

    const scope_ = parameters._scope;
    const indexNode = scope_.after(node + 1);
    auto types = &elaboration.meanings.types;
    if (types.kindOf(type) == TypeTable.Kind.staticArray) {
        const length = ofSize(elaboration, types.lengthOf(type));
        const match = hasOpen(elaboration, scope_, indexNode)
            ? ofValue(elaboration, parameters, indexNode, length)
            : meaningOf(elaboration, scope_, indexNode).isLength(
                elaboration, scope_, indexNode, length);
        // dmd takes an array of another length for a pattern with a parameter
        // in the element: `int[1]` matches `T[3]`.
        if (match == Match.none && !hasOpen(elaboration, scope_, node + 1))
            return match;
        return deduced(elaboration, parameters, node + 1, outer,
            types.nextOf(type));
    }
    if (!hasOpen(elaboration, scope_, indexNode)
            && !meaningOf(elaboration, scope_, indexNode)
                .ofOne(elaboration).isType)
        return Match.none;
    const keys = deduced(elaboration, parameters, indexNode, Qualifiers.none,
        types.keyOf(type));
    if (keys == Match.none)
        return keys;
    return min(keys, deduced(elaboration, parameters, node + 1, outer,
        types.nextOf(type)));
}


private Match isLength(Host)(
    in Meaning meaning, ref Elaboration!Host elaboration, in Scope scope_,
    in uint node, in Meaning length,
) {
    import snakebite.frontends.rules.compiletime: ofOne, ofSize, sizeOf;

    const size =
        sizeOf(elaboration, scope_, meaning.ofOne(elaboration), node);
    return !size.isNull && ofSize(elaboration, size.get) == length
        ? Match.exact : Match.none;
}


// Binds the parameter for a value at `node` to `value`.
private Match ofValue(Host)(
    ref Elaboration!Host elaboration, in Parameters parameters, in uint node,
    in Meaning value,
) {
    import snakebite.frontends.rules.checking: convertedMeaning;
    import snakebite.frontends.rules.compiletime: typeAt;

    const scope_ = parameters._scope;
    if (scope_.node(node).kind != Node.Kind.slot)
        return Match.none;
    const slot = SlotUse(scope_.node(node)).slot;
    const parameter = parameters.at(slot);
    if (parameter == Node.noName || ParameterUse(scope_.node(parameter)).kind
            != ParameterUse.Kind.value)
        return Match.none;
    const type = typeAt(elaboration, scope_, parameter + 1);
    if (type.isNull)
        return Match.none;
    const converted =
        convertedMeaning(elaboration, scope_, value, type.get, node);
    if (!converted.isValue)
        return Match.none;
    elaboration.bind(scope_, slot, converted);
    return Match.exact;
}
