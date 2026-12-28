module snakebite.frontends.rules.arguments;


private:


import snakebite.frontends.rules.deduction:
    checkOnce, Parameters, specialised, typeInProgress;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.functiontypes: hasFunction;
import snakebite.frontends.rules.istests: testOfFunctionType;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning;
import snakebite.frontends.rules.typeconversions: Match;
import snakebite.frontends.rules.typetable: isDeclaredByName, TypeTable;
import snakebite.frontends.syntax.numbers: MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    ParameterUse, TemplateParameterParts;
import std.typecons: nullable, Nullable;


// An argument of a template.
package struct Argument {
    package Meaning meaning;
    package Kind kind;

    // D compares two templates with arguments that stand for all those that a
    // parameter can have.
    package enum Kind : ubyte {
        // An argument in the source, or one that `meaning` stands for.
        one,
        // Each argument that a parameter with no specialisation can have.
        any,
        // Each argument that a parameter with a specialisation can have.
        // `meaning` does not say which.
        specialised,
        // What an argument before it gave the parameter.
        deduced,
    }

    private bool isAny() const @safe @nogc nothrow pure {
        return kind == Kind.any;
    }

    private bool isSpecialised() const @safe @nogc nothrow pure {
        return kind == Kind.specialised;
    }

    private bool isDeduced() const @safe @nogc nothrow pure {
        return kind == Kind.deduced;
    }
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
    return elaboration.meaningIn(scope_, slot) == Meaning.open
        ? Match.none.nullable
        : deducedMatch(elaboration, parameters, node);
}


// How well the parameter at `node` matches the meaning that an argument before
// it gave.
package Nullable!Match deducedMatch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
) {
    const scope_ = parameters.scope_;
    const slot = scope_.node(node).parameterUse.slot;
    const known = elaboration.meaningIn(scope_, slot);
    const argument = Argument(known, Argument.Kind.deduced);
    return argumentMatch(elaboration, parameters, node, argument);
}


// What the default argument of the parameter at `node` means. For an `alias`
// parameter, dmd takes the declaration of an enum, a struct, a union or a class
// and not the type, so the qualifiers of the type are not there
// (`aliasParameterSemantic` in `templatesem.d`).
package Meaning defaultMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: oneMeaningOf;
    import snakebite.frontends.rules.mixins: unmixed;
    import snakebite.frontends.syntax.representation: Node, Qualifiers;
    import std.algorithm.searching: any;

    const default_ = scope_.parts!TemplateParameterParts(node).default_;
    const meaning = oneMeaningOf(elaboration, scope_, default_);
    const isAlias =
        scope_.node(node).parameterUse.kind == ParameterUse.Kind.alias_;
    const written = unmixed(elaboration, scope_, default_);
    if (written.isNone)
        return Meaning.invalid;
    // dmd reads `a.b` as a type here, so it refuses a property such as
    // `a.sizeof`, but not a constant that `a` has.
    const kind = scope_.node(written).kind;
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
    const canBeOfValue = scope_.tree(written).any!(item =>
        item.kind == Node.Kind.typeof_ || item.kind == Node.Kind.mixedPart);
    if (canBeOfValue)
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
    if (parameters.areOfTest)
        return false;
    const scope_ = parameters.scope_;
    foreach (node; parameters.nodes.save) {
        const use = scope_.node(node).parameterUse;
        if (use.slot == slot || use.kind == ParameterUse.Kind.value)
            continue;
        const pattern =
            scope_.parts!TemplateParameterParts(node).specialisation;
        if (!scope_.isAbsent(pattern) && parameters.isIn(slot, pattern))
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
    const pattern = scope_.parts!TemplateParameterParts(node).specialisation;
    if (scope_.isAbsent(pattern)) {
        if (elaboration.meaningIn(scope_, slot) != Meaning.open)
            return boundTo(
                elaboration,
                scope_,
                node,
                argument.meaning,
                Match.exact,
            );
        elaboration.bind(scope_, slot, argument.meaning);
        // A specialisation is better.
        return Match.converts;
    }
    if (argument.isAny)
        return Match.none;
    if (argument.isSpecialised)
        stopAtOrder(scope_, pattern);
    if (hasFunction(elaboration, type))
        scope_.notImplemented(pattern, testOfFunctionType);
    const match = specialised(elaboration, parameters, pattern, type);
    if (match == Match.none)
        return match;
    const known = elaboration.meaningIn(scope_, slot);
    if (known == Meaning.open)
        elaboration.bind(scope_, slot, argument.meaning);
    // `T : T*` gives `T` the type that the pointer points to. When also
    // another parameter has `T` in it, `T` has to be the argument.
    else if (isDependent(parameters, slot)) {
        if (known != argument.meaning)
            return Match.none;
        checkOnce(elaboration, scope_, node, type);
    }
    return match;
}


// Stops where D compares the specialisation at `node` with another one.
private noreturn stopAtOrder(in Scope scope_, in NodeIndex node) @safe {
    scope_.notImplemented(
        node,
        "the order of two templates with such a specialisation",
    );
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
    if (known != Meaning.open) {
        if (known == meaning && meaning.isType)
            checkOnce(elaboration, scope_, node, meaning.type);
        return known == meaning ? match : Match.none;
    }
    elaboration.bind(scope_, slot, meaning);
    return match;
}


private Nullable!Match valueMatch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Argument argument,
) {
    import snakebite.frontends.rules.checking: convertedMeaning;
    import snakebite.frontends.rules.compiletime:
        oneMeaningOf, typeAt, valueOfFunction;
    import snakebite.frontends.rules.variables: ofVariable;

    // An `alias` parameter takes the variable, and this one takes its constant.
    const given = argument.meaning.isVariable
        ? ofVariable(elaboration, scope_, argument.meaning.variable, node)
        : argument.meaning;
    if (!given.isValue) {
        // D calls the function.
        if (isFunction(elaboration, argument))
            scope_.notImplemented(node, valueOfFunction);
        return Match.none.nullable;
    }
    const parts = scope_.parts!TemplateParameterParts(node);
    const type = typeAt(elaboration, scope_, parts.type);
    if (type.isNull)
        return Nullable!Match.init;
    const value = convertedMeaning(
        elaboration,
        scope_,
        given,
        type.get,
        node,
    );
    if (!value.isValue)
        return Match.none.nullable;
    const from = elaboration.valueOf(given).type;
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


// Whether an argument that means `meaning` can be a function: only what it
// declares says if `isFunction` is true for it.
package bool canBeFunction(in Meaning meaning) @safe @nogc nothrow pure {
    return meaning.isFunction || meaning.isSymbol;
}


// Whether `argument` is a function that is no template.
package bool isFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Argument argument,
) {
    import snakebite.frontends.rules.compiletime: isPlainFunction;

    // The meaning of the other arguments names no declaration.
    const isOne = !argument.isAny && !argument.isSpecialised;
    return argument.meaning.isFunction
        || (isOne && isPlainFunction(elaboration, argument.meaning));
}


private Nullable!Match aliasMatch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Argument argument,
) {
    const scope_ = parameters.scope_;
    const meaning = argument.meaning;
    const pattern = scope_.parts!TemplateParameterParts(node).specialisation;
    const match = aliasMatchOf(elaboration, argument);
    if (match == Match.none)
        return Match.none.nullable;
    if (scope_.isAbsent(pattern)) {
        const isBound =
            bindSameObject(elaboration, parameters, node, argument);
        return Nullable!Match(isBound ? match : Match.none);
    }
    if (argument.isAny)
        return Match.none.nullable;

    const isMatch = matchesPattern(elaboration, parameters, pattern, meaning);
    if (isMatch.isNull)
        return Nullable!Match.init;
    if (!isMatch.get)
        return Match.none.nullable;
    // D does not look at what the parameter meant before.
    elaboration
        .bind(scope_, scope_.node(node).parameterUse.slot, meaning);
    return Nullable!Match(match);
}


// Gives the `alias` parameter at `node` the meaning of `argument`. False when
// it has another one: dmd then compares the two objects that it has for them,
// and not what they mean (`matchArgAlias`).
private bool bindSameObject(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex node,
    in Argument argument,
) {
    const scope_ = parameters.scope_;
    const slot = scope_.node(node).parameterUse.slot;
    const meaning = argument.meaning;
    const known = elaboration.meaningIn(scope_, slot);
    if (known == Meaning.open) {
        elaboration.bind(scope_, slot, meaning);
        return true;
    }
    if (known != meaning)
        return false;
    if (meaning.isType) {
        // A pattern gives the parameter the type, and dmd compares that with
        // the declaration of the type.
        if (elaboration.kindOf(meaning.type).isDeclaredByName)
            return false;
        checkOnce(elaboration, scope_, node, meaning.type);
    }
    // Each value in the source is an object, and dmd makes more of them. The
    // rules do not know which ones are the same.
    if (meaning.isValue && !argument.isDeduced)
        scope_.notImplemented(
            node,
            "an `alias` parameter that gets one value from two places",
        );
    return true;
}


// Whether `meaning` matches the specialisation at `pattern` of an `alias`
// parameter. Null when the program is not valid.
private Nullable!bool matchesPattern(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex pattern,
    in Meaning meaning,
) {
    import snakebite.frontends.rules.compiletime: oneMeaningOf;
    import snakebite.frontends.rules.deduction: matchesInstance;
    import snakebite.frontends.rules.typeconversions: conversionOf;
    import snakebite.frontends.syntax.representation: BasicType, Node;

    const scope_ = parameters.scope_;
    const isDeclared = meaning.isType
        && elaboration.kindOf(meaning.type).isDeclaredByName;
    // D takes a constant with a name for a symbol, and other values not.
    const isKnown = meaning.isType || meaning.isSymbol || meaning.isContainer;
    if (!isKnown)
        scope_.notImplemented(
            pattern,
            "a specialisation of an `alias` parameter",
        );
    if (parameters.areIn(pattern)) {
        if (scope_.node(pattern).kind != Node.Kind.instance)
            scope_.notImplemented(
                pattern,
                "a parameter in the specialisation of an `alias` parameter",
            );
        // It converts to each type.
        if (meaning.isType && meaning.type.isAny(BasicType.noreturn_))
            return true.nullable;
        const instance = instanceOf(elaboration, scope_, pattern, meaning);
        // `auto`: `nullable` keeps a `const`.
        auto isMatch = !instance.isNone
            && matchesInstance(elaboration, parameters, pattern, instance);
        return isMatch.nullable;
    }

    const wanted = oneMeaningOf(elaboration, scope_, pattern);
    if (!wanted.isValid)
        return Nullable!bool.init;
    const isWantedDeclared = wanted.isType
        && elaboration.kindOf(wanted.type).isDeclaredByName;
    // D compares the symbols, which have no qualifiers. It accepts the one that
    // the parameter asks for only as a symbol, and not as a type.
    if (isDeclared && isWantedDeclared) {
        const isSame =
            meaning.type.unqualified == wanted.type.unqualified;
        return isSame ? Nullable!bool.init : false.nullable;
    }
    if (isDeclared || !meaning.isType)
        return (meaning == wanted).nullable;
    if (!wanted.isType || isWantedDeclared)
        return Nullable!bool.init;
    const match = conversionOf(elaboration, meaning.type, wanted.type);
    return (match != Match.none).nullable;
}


// The instance of a template that `meaning` is, or that it is the member of
// with the name of the template. None when there is not one.
private InstanceIndex instanceOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning meaning,
) {
    if (meaning.isContainer)
        return meaning.instance;
    const instance = instanceAround(elaboration, meaning);
    if (instance.isNone)
        return instance;
    const result = elaboration.instance(instance).result;
    if (result == Meaning.inProgress)
        scope_.notImplemented(node, typeInProgress);
    const own = meaning.isType ? Meaning(meaning.type.unqualified) : meaning;
    return result == own ? instance : InstanceIndex.init;
}


// The instance that has the declaration of the template, the function or the
// type `meaning`, or none.
package InstanceIndex instanceAround(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    if (meaning.isSymbol)
        return elaboration.symbolOf(meaning).instance;
    const isDeclared = meaning.isType
        && elaboration.kindOf(meaning.type).isDeclaredByName;
    return isDeclared
        ? elaboration.declaredType(meaning.type).instance
        : InstanceIndex.init;
}


// How well an `alias` parameter takes `argument`: D prefers a parameter for a
// type when the argument is one.
private Match aliasMatchOf(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Argument argument,
) {
    // An enum is a symbol for D, and it takes a struct as a type.
    if (!argument.meaning.isType || argument.isAny || argument.isSpecialised)
        return Match.exact;
    final switch (elaboration.kindOf(argument.meaning.type))
            with (TypeTable.Kind) {
        case enum_:
            return Match.exact;
        case placeholder:
            return Match.none;
        case basic, pointer, dynamicArray, staticArray, associativeArray,
                struct_, union_, class_, interface_, functionLiteral, function_,
                delegate_, parameter:
            return Match.converts;
    }
}
