module snakebite.frontends.rules.hiddenfunctions;


// The functions of a base class that a class hides: it declares something with
// their name, and does not replace them. dmd refuses a class with such a
// function when a call could mean that function or another one of the virtual
// table (`finishVtbl` in `toobj.d`).
private:


import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.functions: DeclaredFunction;
import snakebite.frontends.rules.meanings: FunctionIndex;
import snakebite.frontends.rules.typetable: Type;


// Stops at the class `type` when it hides a function that dmd can refuse to
// hide. The virtual table of the class has `functions`, and the one of its base
// class has `ofBase`.
package void checkHiddenFunctions(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in FunctionIndex[] ofBase,
    in FunctionIndex[] functions,
) {
    import snakebite.frontends.rules.aggregates: declares;
    import snakebite.frontends.rules.classes: isFuture;
    import snakebite.frontends.rules.functions: isWithoutBody;

    auto nameOf(in FunctionIndex index) {
        const instance = elaboration.functionAt(index).instance;
        const scope_ = elaboration.scopeOf(instance);
        return scope_.identifierOf(elaboration.templateOf(instance).name);
    }
    foreach (i, inherited; ofBase) {
        if (functions[i] != inherited || isFuture(elaboration, inherited))
            continue;
        const name = nameOf(inherited);
        if (!declares(elaboration, type, name))
            continue;
        const function_ = elaboration.functionAt(inherited);
        if (isWithoutBody(elaboration, function_))
            continue;
        foreach (j, other; functions) {
            const canBeEither = j != i && nameOf(other) == name
                && !isFuture(elaboration, other)
                && canOverlap(
                    elaboration,
                    function_,
                    elaboration.functionAt(other),
                );
            if (canBeEither)
                elaboration.notImplementedAt(
                    type,
                    "a class that hides a function of a base class",
                );
        }
    }
}


// Whether a call can match both functions. dmd gives each of them the initial
// values of the parameters of the other one (`leastAsSpecialized` in
// `funcsem.d`). True also when that depends on such a value.
private bool canOverlap(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction one,
    in DeclaredFunction other,
) {
    return canTake(elaboration, one, other)
        || canTake(elaboration, other, one);
}


// Whether `taker` can have arguments of the types of the parameters of
// `giver`.
private bool canTake(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction taker,
    in DeclaredFunction giver,
) {
    import snakebite.frontends.syntax.representation: Template;
    import std.algorithm.searching: all;
    import std.range: zip;

    const takes = elaboration.templateOf(taker.instance).extraArguments;
    const gives = elaboration.templateOf(giver.instance).extraArguments;
    enum none = Template.ExtraArguments.none;
    if (takes != none || gives != none)
        return true;
    // The first parameter of a virtual function is `this`.
    enum numThis = 1;
    const to = elaboration.parametersOf(taker)[numThis .. $];
    const from = elaboration.parametersOf(giver)[numThis .. $];
    if (from.length > to.length)
        return false;
    const scope_ = elaboration.scopeOf(taker.instance);
    return to[from.length .. $].all!(each => !scope_.isAbsent(each.default_))
        && zip(from, to)
            .all!(pair => canGive(elaboration, pair[0].type, pair[1].type));
}


// Whether the initial value of `from` can convert to `to`. A number can fit a
// type to which its own type does not convert, and a null value has fewer
// limits than another one.
private bool canGive(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type from,
    in Type to,
) {
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;
    import snakebite.frontends.rules.typetable: TypeTable;

    if (conversionOf(elaboration, from, to) != Match.none)
        return true;
    const kind = elaboration.kindOf(to);
    final switch (elaboration.kindOf(from)) with (TypeTable.Kind) {
        case basic, enum_:
            return kind == basic;
        case pointer, delegate_, dynamicArray, associativeArray:
            return kind == elaboration.kindOf(from);
        case staticArray:
            return kind == staticArray || kind == dynamicArray;
        case struct_, union_, class_, interface_:
            return false;
        case functionLiteral, function_, parameter, placeholder:
            return true;
    }
}
