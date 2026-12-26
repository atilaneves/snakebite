module snakebite.frontends.rules.arguments;


private:


import snakebite.frontends.rules.deduction: Parameters, specialised;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.functiontypes: hasFunction;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.typeconversions: Match;
import snakebite.frontends.rules.typetable: isDeclaredByName, TypeTable;
import snakebite.frontends.syntax.numbers: MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    ParameterUse, TemplateParameterParts;
import std.typecons: nullable, Nullable;


// An argument of a template.
package struct Argument {
    package Meaning meaning;
    // Whether it stands for each argument that a parameter with no
    // specialisation can have. D compares two templates with such arguments.
    package bool isAny;
}


// How well the parameter at `node` matches when it has no argument: a default
// comes first, and then the meaning that an argument before it gave. The
// result is null when the program is not valid.
package Nullable!Match defaultMatch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
) {
    const scope_ = parameters.scope_;
    const default_ = scope_.parts!TemplateParameterParts(node).default_;
    if (!scope_.isAbsent(default_)) {
        const meaning = defaultMeaning(elaboration, scope_, node);
        return meaning.isValid
            ? argumentMatch(elaboration, parameters, node, Argument(meaning))
            : Nullable!Match.init;
    }
    const slot = scope_.node(node).parameterUse.slot;
    const known = elaboration.meaningIn(scope_, slot);
    return known == Meaning.open
        ? Match.none.nullable
        : argumentMatch(elaboration, parameters, node, Argument(known));
}


// What the default argument of the parameter at `node` means. For an `alias`
// parameter, dmd takes the declaration of an enum, a struct or a union and not
// the type, so the qualifiers of the type are not there
// (`aliasParameterSemantic` in `templatesem.d`).
package Meaning defaultMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: oneMeaningOf;
    import snakebite.frontends.syntax.representation: Node, Qualifiers;
    import std.algorithm.searching: any;

    const default_ = scope_.parts!TemplateParameterParts(node).default_;
    const meaning = oneMeaningOf(elaboration, scope_, default_);
    const isAlias =
        scope_.node(node).parameterUse.kind == ParameterUse.Kind.alias_;
    // dmd reads `a.b` as a type here, so it refuses a property such as
    // `a.sizeof`, but not a constant that `a` has.
    const kind = scope_.node(default_).kind;
    const isReadAsType = kind == Node.Kind.dot || kind == Node.Kind.index
        || kind == Node.Kind.slice;
    if (isAlias && isReadAsType && meaning.isValue)
        scope_.notImplemented(
            default_,
            "a value that dmd reads as a type",
        );
    const isDeclaration = isAlias
        && meaning.isType
        && elaboration.kindOf(meaning.type).isDeclaredByName;
    if (!isDeclaration || meaning.type.qualifiers == Qualifiers.none)
        return meaning;
    if (scope_.tree(default_).any!(item => item.kind == Node.Kind.typeof_))
        scope_.notImplemented(
            default_,
            "a qualified `typeof` as the default of an `alias` parameter",
        );
    return Meaning(meaning.type.unqualified);
}


// How well `argument` matches the parameter at `node`, which gets its meaning.
// The result is null when the program is not valid.
package Nullable!Match argumentMatch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Argument argument,
) {
    const scope_ = parameters.scope_;
    const use = scope_.node(node).parameterUse;
    const match = ownMatch(elaboration, parameters, node, use.kind, argument);
    // How well it matches is then in the match of the other parameter.
    const isMatch = !match.isNull && match.get != Match.none;
    return isMatch && isDependent(parameters, use.slot)
        ? Match.exact.nullable
        : match;
}


private Nullable!Match ownMatch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in ParameterUse.Kind kind,
    in Argument argument,
) {
    final switch (kind) with (ParameterUse.Kind) {
        case type:
            return typeMatch(elaboration, parameters, node, argument).nullable;
        case value:
            return valueMatch(elaboration, parameters.scope_, node, argument);
        case alias_:
            return aliasMatch(elaboration, parameters, node, argument);
        // It takes a sequence, and one argument is not one.
        case sequence:
            return Match.none.nullable;
    }
}


// Whether the specialisation of another parameter has the one with `slot` in
// it.
package bool isDependent(in Parameters parameters, in MemberSlot slot)
    @safe @nogc nothrow pure
{
    const scope_ = parameters.scope_;
    foreach (node; parameters.nodes.save) {
        const use = scope_.node(node).parameterUse;
        if (use.slot == slot || use.kind == ParameterUse.Kind.value)
            continue;
        const special =
            scope_.parts!TemplateParameterParts(node).specialisation;
        if (!scope_.isAbsent(special) && parameters.isIn(slot, special))
            return true;
    }
    return false;
}


private Match typeMatch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Argument argument,
) {
    if (!argument.meaning.isType)
        return Match.none;
    const scope_ = parameters.scope_;
    const slot = scope_.node(node).parameterUse.slot;
    const type = argument.meaning.type;
    const special = scope_.parts!TemplateParameterParts(node).specialisation;
    if (scope_.isAbsent(special)) {
        // A specialisation is better.
        const isKnown = elaboration.meaningIn(scope_, slot) != Meaning.open;
        return boundTo(
            elaboration,
            scope_,
            node,
            argument.meaning,
            isKnown ? Match.exact : Match.converts,
        );
    }
    if (argument.isAny)
        return Match.none;
    if (hasFunction(elaboration, type))
        scope_.notImplemented(special, "a test of the type of a function");
    const match = specialised(elaboration, parameters, special, type);
    if (match == Match.none)
        return match;
    const known = elaboration.meaningIn(scope_, slot);
    if (known == Meaning.open)
        elaboration.bind(scope_, slot, argument.meaning);
    // `T : T*` gives `T` the type that the pointer points to. When also
    // another parameter has `T` in it, `T` has to be the argument.
    else if (known != argument.meaning && isDependent(parameters, slot))
        return Match.none;
    return match;
}


// Gives the parameter at `node` the meaning `meaning`, unless it has another
// one. Returns `match`, or that there is none.
private Match boundTo(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning meaning,
    in Match match,
) {
    const slot = scope_.node(node).parameterUse.slot;
    const known = elaboration.meaningIn(scope_, slot);
    if (known != Meaning.open)
        return known == meaning ? match : Match.none;
    elaboration.bind(scope_, slot, meaning);
    return match;
}


private Nullable!Match valueMatch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Argument argument,
) {
    import snakebite.frontends.rules.checking:
        convertedMeaning, stopAtFunction;
    import snakebite.frontends.rules.compiletime: oneMeaningOf, typeAt;

    stopAtFunction(elaboration, scope_, argument.meaning, node);
    if (!argument.meaning.isValue)
        return Match.none.nullable;
    const parts = scope_.parts!TemplateParameterParts(node);
    const type = typeAt(elaboration, scope_, parts.type);
    if (type.isNull)
        return Nullable!Match.init;
    const value = convertedMeaning(
        elaboration,
        scope_,
        argument.meaning,
        type.get,
        node,
    );
    if (!value.isValue)
        return Match.none.nullable;
    const from = elaboration.valueOf(argument.meaning).type;
    const sameButQualifiers = from.unqualified == type.get.unqualified
        ? Match.qualifies
        : Match.converts;
    const match = from == type.get ? Match.exact : sameButQualifiers;
    if (scope_.isAbsent(parts.specialisation))
        return boundTo(elaboration, scope_, node, value, match).nullable;

    if (argument.isAny)
        return Match.none.nullable;
    const wanted = convertedMeaning(
        elaboration,
        scope_,
        oneMeaningOf(elaboration, scope_, parts.specialisation),
        type.get,
        parts.specialisation,
    );
    if (!wanted.isValue)
        return Nullable!Match.init;
    return wanted == value
        ? boundTo(elaboration, scope_, node, value, match).nullable
        : Match.none.nullable;
}


private Nullable!Match aliasMatch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Argument argument,
) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.typeconversions: conversionOf;

    const scope_ = parameters.scope_;
    const meaning = argument.meaning;
    const special = scope_.parts!TemplateParameterParts(node).specialisation;
    const match = aliasMatchOf(elaboration, argument);
    if (match == Match.none)
        return Match.none.nullable;
    if (scope_.isAbsent(special))
        return boundTo(elaboration, scope_, node, meaning, match).nullable;
    if (argument.isAny)
        return Match.none.nullable;

    const isDeclared = meaning.isType
        && elaboration.kindOf(meaning.type).isDeclaredByName;
    if (!meaning.isType || isDeclared)
        scope_.notImplemented(
            special,
            "a specialisation of an `alias` parameter",
        );
    // dmd does not deduce a parameter from it.
    if (parameters.areIn(special))
        scope_.notImplemented(
            special,
            "a parameter in the specialisation of an `alias` parameter",
        );
    const wanted = typeAt(elaboration, scope_, special);
    if (wanted.isNull)
        return Nullable!Match.init;
    const converts =
        conversionOf(elaboration, meaning.type, wanted.get) != Match.none;
    return converts
        ? boundTo(elaboration, scope_, node, meaning, match).nullable
        : Match.none.nullable;
}


// How well an `alias` parameter takes `argument`: D prefers a parameter for a
// type when the argument is one.
private Match aliasMatchOf(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Argument argument,
) {
    // An enum is a symbol for D, and it takes a struct as a type.
    if (!argument.meaning.isType || argument.isAny)
        return Match.exact;
    final switch (elaboration.kindOf(argument.meaning.type))
            with (TypeTable.Kind) {
        case enum_:
            return Match.exact;
        case placeholder:
            return Match.none;
        case basic, pointer, dynamicArray, staticArray, associativeArray,
                struct_, union_, functionLiteral, function_, parameter:
            return Match.converts;
    }
}
