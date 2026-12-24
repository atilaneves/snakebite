module snakebite.frontends.rules.istests;


private:


import snakebite.frontends.rules.deduction: deduced, hasOpen, Parameters;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.typeconversions: conversionOf, Match;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.representation:
    Node, Operator, ParameterUse, Qualifiers, TypeKeyword;


// The answer of the `is()` at `node`. The names that it declares get their
// meaning when the answer is yes.
package Meaning isMeaning(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    const nameNode = scope_.after(node + 1);
    const wanted = nameNode + 1;
    const hasName = !scope_.isAbsent(nameNode);
    const isEqual = scope_.node(node).operator == Operator.equal;

    // `auto`: a sequence of one type is that type.
    auto tested = meaningOf(elaboration, scope_, node + 1);
    if (tested.isSequence) {
        if (elaboration.meanings.itemsOf(tested).length != 1)
            return ofSequence(elaboration, scope_, node, tested);
        tested = elaboration.meanings.itemsOf(tested)[0];
    }
    if (!tested.isType)
        return Meaning.ofBool(false);
    const type = tested.type;

    const item = scope_.node(wanted);
    if (item.kind == Node.Kind.absent || item.kind == Node.Kind.typeKeyword) {
        // The type is explicit: `isKind` changes a copy of `type`.
        Type named = type;
        if (item.kind == Node.Kind.typeKeyword && !isKind(elaboration, scope_,
                wanted, cast(TypeKeyword) item.small, type, named))
            return Meaning.ofBool(false);
        if (hasName)
            elaboration.bind(
                scope_, scope_.node(nameNode).small, Meaning(named));
        return Meaning.ofBool(true);
    }
    const end = scope_.after(node);
    if (hasName || scope_.after(wanted) != end)
        return Meaning.ofBool(
            matches(elaboration, scope_, nameNode, end, isEqual, type));

    import snakebite.frontends.rules.compiletime: ofOne;

    const target = meaningOf(elaboration, scope_, wanted).ofOne(elaboration);
    if (!target.isType)
        // Unlike an error in the tested type, this one is an error of the
        // program.
        return Meaning.invalid;
    return Meaning.ofBool(isEqual
        ? type == target.type
        : conversionOf(elaboration, type, target.type) != Match.none);
}


private Meaning ofSequence(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
    in Meaning sequence,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import std.algorithm.searching: all;

    const nameNode = scope_.after(node + 1);
    const wanted = nameNode + 1;
    const isOnlyEqual = scope_.isAbsent(nameNode)
        && scope_.node(node).operator == Operator.equal
        && scope_.after(wanted) == scope_.after(node)
        && scope_.node(wanted).kind != Node.Kind.typeKeyword;
    if (!isOnlyEqual)
        scope_.syntax.notImplemented(node, "this `is()` of a sequence");
    if (!elaboration.meanings.itemsOf(sequence).all!(item => item.isType))
        return Meaning.ofBool(false);
    return Meaning.ofBool(
        meaningOf(elaboration, scope_, wanted) == sequence);
}


// Whether `type` matches the pattern after the name at `nameNode`, with the
// parameters up to `end`. The name and the parameters get their meaning only
// when it does.
private bool matches(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint nameNode,
    in uint end, in bool isEqual, in Type type,
) {
    const pattern = nameNode + 1;
    const first = scope_.after(pattern);
    const hasName = !scope_.isAbsent(nameNode);
    const nameSlot = scope_.node(nameNode).small;

    // What the slots mean now: another `is()` can have the same names.
    const outer = elaboration.arguments.length;
    scope(exit) elaboration.arguments.truncate(outer);
    void open(in uint slot) {
        elaboration.arguments.put(elaboration.meaningIn(scope_, slot));
        elaboration.bind(scope_, slot, Meaning.open);
    }
    if (hasName)
        open(nameSlot);
    for (uint node = first; node != end; node = scope_.after(node))
        open(ParameterUse(scope_.node(node)).slot);

    const match = deduced(
        elaboration, Parameters(scope_, first, end), pattern, type);
    bool isMatch = match == Match.exact || (match != Match.none && !isEqual);
    for (uint node = first; node != end; node = scope_.after(node)) {
        const slot = ParameterUse(scope_.node(node)).slot;
        if (scope_.after(node) != node + 4
                && !scope_.isAbsent(scope_.after(node + 1)))
            scope_.syntax.notImplemented(
                node, "a specialisation of a parameter of an `is()`");
        isMatch = isMatch
            && elaboration.meaningIn(scope_, slot) != Meaning.open;
    }
    if (isMatch) {
        if (hasName && elaboration.meaningIn(scope_, nameSlot)
                == Meaning.open)
            elaboration.bind(scope_, nameSlot, Meaning(type));
        return true;
    }

    uint saved = outer;
    if (hasName)
        elaboration.bind(scope_, nameSlot, elaboration.arguments[saved++]);
    for (uint node = first; node != end; node = scope_.after(node))
        elaboration.bind(scope_, ParameterUse(scope_.node(node)).slot,
            elaboration.arguments[saved++]);
    return false;
}


// Whether `type` is of the kind that `keyword` says. `named` is then what a
// name in the `is()` means.
private bool isKind(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
    in TypeKeyword keyword, in Type type, ref Type named,
) {
    const kind = elaboration.meanings.types.kindOf(type);
    final switch (keyword) with (TypeKeyword) {
        case struct_:
            return kind == TypeTable.Kind.struct_;
        case union_:
            return kind == TypeTable.Kind.union_;
        case enum_:
            if (kind != TypeTable.Kind.enum_)
                return false;
            named = elaboration.meanings.types.nextOf(type);
            return true;
        case const_:
            return (type.qualifiers & Qualifiers.const_) != 0;
        case immutable_:
            return (type.qualifiers & Qualifiers.immutable_) != 0;
        case shared_:
            return (type.qualifiers & Qualifiers.shared_) != 0;
        case inout_:
            return (type.qualifiers & Qualifiers.inout_) != 0;
        case function_, delegate_, return_, parameters:
            if (kind == TypeTable.Kind.functionLiteral)
                scope_.syntax.notImplemented(
                    node, "an `is()` that asks for the parts of a function");
            return false;
        // This frontend stops at the declaration of a class, and at a type
        // that is a vector. A type is no module.
        case class_, interface_, super_, module_, package_, vector:
            return false;
    }
}
