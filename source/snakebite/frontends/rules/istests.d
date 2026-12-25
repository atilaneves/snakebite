module snakebite.frontends.rules.istests;


private:


import snakebite.frontends.rules.deduction: deduced, Parameters;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.typeconversions: conversionOf, Match;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.numbers: MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    IsParts, Node, Operator, Qualifiers, TemplateParameterParts, TypeKeyword;


// The answer of the `is()` at `node`. The names that it declares get their
// meaning when the answer is yes.
package Meaning isMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf, typeAt;

    const parts = scope_.parts!IsParts(node);
    const meaning = meaningOf(elaboration, scope_, parts.type);
    const tested = elaboration.ofOne(meaning);
    if (meaning.isSequence && !tested.isValid)
        return ofSequence(elaboration, scope_, node, meaning);
    if (!tested.isType)
        return Meaning.ofBool(false);
    const type = tested.type;
    // Then the test only asks if there is a type.
    if (scope_.isAbsent(parts.pattern)) {
        if (!scope_.isAbsent(parts.name)) {
            const slot = scope_.node(parts.name).slotUse.slot;
            elaboration.bind(scope_, slot, tested);
        }
        return Meaning.ofBool(true);
    }

    if (elaboration.kindOf(type) == TypeTable.Kind.functionLiteral)
        scope_.notImplemented(node, "a test of the type of a function");
    const isEqual = scope_.node(node).operator == Operator.equal;
    const pattern = scope_.node(parts.pattern);
    if (pattern.kind == Node.Kind.typeKeyword) {
        const keyword = pattern.typeKeyword;
        const isYes = isOfKind(elaboration, type, keyword);
        if (isYes && !scope_.isAbsent(parts.name)) {
            const slot = scope_.node(parts.name).slotUse.slot;
            const named = keyword == TypeKeyword.enum_
                ? elaboration.nextOf(type)
                : type;
            elaboration.bind(scope_, slot, Meaning(named));
        }
        return Meaning.ofBool(isYes);
    }
    const parameters = Parameters(
        scope_,
        scope_.childrenAfter(node, parts.pattern),
    );
    if (!scope_.isAbsent(parts.name) || !parameters.isEmpty)
        return Meaning.ofBool(
            matches(elaboration, parts, parameters, isEqual, type),
        );

    const target = typeAt(elaboration, scope_, parts.pattern);
    if (target.isNull)
        // Unlike an error in the tested type, this one is an error of the
        // program.
        return Meaning.invalid;
    return Meaning.ofBool(
        isEqual
            ? type == target.get
            : conversionOf(elaboration, type, target.get) != Match.none,
    );
}


private Meaning ofSequence(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning sequence,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import std.algorithm.searching: all;

    const parts = scope_.parts!IsParts(node);
    const isOnlyEqual = scope_.isAbsent(parts.name)
        && scope_.node(node).operator == Operator.equal
        && scope_.childrenAfter(node, parts.pattern).empty
        && scope_.node(parts.pattern).kind != Node.Kind.typeKeyword;
    if (!isOnlyEqual)
        scope_.notImplemented(node, "this `is()` of a sequence");
    if (!elaboration.itemsOf(sequence).all!(item => item.isType))
        return Meaning.ofBool(false);
    return Meaning.ofBool(
        meaningOf(elaboration, scope_, parts.pattern) == sequence,
    );
}


// Whether `type` matches the pattern of an `is()` with the parts `parts`. The
// name and the parameters get their meaning only when it does.
private bool matches(Lookup)(
    ref Elaboration!Lookup elaboration,
    in IsParts parts,
    in Parameters parameters,
    in bool isEqual,
    in Type type,
) {
    const scope_ = parameters.scope_;
    const nameSlot = scope_.isAbsent(parts.name)
        ? MemberSlot.init
        : scope_.node(parts.name).slotUse.slot;

    // The slots keep what they mean now for the answer no: another `is()` can
    // have the same names.
    const outer = elaboration.numHeld;
    scope(exit) elaboration.releaseFrom(outer);
    if (!nameSlot.isNone)
        open(elaboration, scope_, nameSlot);
    foreach (parameter; parameters.nodes.save)
        open(elaboration, scope_, slotAt(scope_, parameter));

    const match =
        deduced(elaboration, parameters, parts.pattern, type);
    bool isMatch = match == Match.exact || (match != Match.none && !isEqual);
    foreach (parameter; parameters.nodes.save) {
        const declared = scope_.parts!TemplateParameterParts(parameter);
        if (!scope_.isAbsent(declared.specialisation))
            scope_.notImplemented(
                parameter,
                "a specialisation of a parameter of an `is()`",
            );
        const meaning =
            elaboration.meaningIn(scope_, slotAt(scope_, parameter));
        isMatch = isMatch && meaning != Meaning.open;
    }
    if (isMatch) {
        if (!nameSlot.isNone
                && elaboration.meaningIn(scope_, nameSlot) == Meaning.open)
            elaboration.bind(scope_, nameSlot, Meaning(type));
        return true;
    }

    const saved = elaboration.heldFrom(outer);
    size_t numDone;
    if (!nameSlot.isNone)
        elaboration.bind(scope_, nameSlot, saved[numDone++]);
    foreach (parameter; parameters.nodes.save)
        elaboration.bind(
            scope_,
            slotAt(scope_, parameter),
            saved[numDone++],
        );
    return false;
}


private MemberSlot slotAt(in Scope scope_, in NodeIndex parameter)
    @safe @nogc nothrow pure
{
    return scope_.node(parameter).parameterUse.slot;
}


// Makes `slot` open, and holds what it meant.
private void open(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in MemberSlot slot,
) {
    elaboration.hold(elaboration.meaningIn(scope_, slot));
    elaboration.bind(scope_, slot, Meaning.open);
}


// Whether `type` is of the kind that `keyword` says.
private bool isOfKind(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Type type,
    in TypeKeyword keyword,
) {
    const kind = elaboration.kindOf(type);
    final switch (keyword) with (TypeKeyword) {
        case struct_:
            return kind == TypeTable.Kind.struct_;
        case union_:
            return kind == TypeTable.Kind.union_;
        case enum_:
            return kind == TypeTable.Kind.enum_;
        case const_:
            return (type.qualifiers & Qualifiers.const_) != 0;
        case immutable_:
            return (type.qualifiers & Qualifiers.immutable_) != 0;
        case shared_:
            return (type.qualifiers & Qualifiers.shared_) != 0;
        case inout_:
            return (type.qualifiers & Qualifiers.inout_) != 0;
        // This frontend stops at the type of a function, at the declaration
        // of a class, and at a type that is a vector. A type is no module.
        case function_, delegate_, return_, parameters, class_, interface_,
                super_, module_, package_, vector:
            return false;
    }
}
