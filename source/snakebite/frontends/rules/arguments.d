module snakebite.frontends.rules.arguments;


private:


import snakebite.frontends.rules.deduction:
    checkOnce, Parameters, specialised, typeInProgress;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.istests: testOfFunctionType;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning;
import snakebite.frontends.rules.typeconversions: Match;
import snakebite.frontends.rules.typetable: isDeclaredByName, TypeTable;
import snakebite.frontends.syntax.numbers: MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    ParameterUse, Template, TemplateParameterParts;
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
    }

    private bool isAny() const @safe @nogc nothrow pure {
        return kind == Kind.any;
    }

    private bool isSpecialised() const @safe @nogc nothrow pure {
        return kind == Kind.specialised;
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
    import snakebite.frontends.rules.compiletime: writtenMeaningOf;

    const scope_ = parameters.scope_;
    const default_ = scope_.parts!TemplateParameterParts(node).default_;
    if (!scope_.isAbsent(default_)) {
        const meaning = writtenMeaningOf(elaboration, scope_, default_);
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
    if (argument.isSpecialised)
        stopAtOrder(scope_, pattern);
    if (elaboration.kindOf(type) == TypeTable.Kind.functionLiteral)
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


// Whether what the symbol `meaning` starts with is a function that is no
// template.
private bool isPlainFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    const symbol = elaboration.symbolOf(meaning);
    const template_ =
        elaboration.scopeOf(symbol.module_).template_(symbol.template_);
    return template_.isFunction
        && template_.form != Template.Form.functionTemplate;
}


private Nullable!Match valueMatch(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Argument argument,
) {
    import snakebite.frontends.rules.checking: convertedMeaning;
    import snakebite.frontends.rules.compiletime: typeAt, writtenMeaningOf;

    // D calls it, if it needs no argument.
    const isCallable = argument.meaning.isFunction
        || (argument.meaning.isSymbol
            && isPlainFunction(elaboration, argument.meaning));
    if (isCallable)
        scope_.notImplemented(node, "a function as the argument for a value");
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
        writtenMeaningOf(elaboration, scope_, parts.specialisation),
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
    const scope_ = parameters.scope_;
    const meaning = argument.meaning;
    const pattern = scope_.parts!TemplateParameterParts(node).specialisation;
    const match = aliasMatchOf(elaboration, argument);
    if (match == Match.none)
        return Match.none.nullable;
    if (scope_.isAbsent(pattern))
        return boundTo(elaboration, scope_, node, meaning, match).nullable;
    if (argument.isAny)
        return Match.none.nullable;

    const isMatch = matchesPattern(elaboration, parameters, pattern, meaning);
    if (isMatch.isNull)
        return Nullable!Match.init;
    return isMatch.get
        ? boundTo(elaboration, scope_, node, meaning, match).nullable
        : Match.none.nullable;
}


// Whether `meaning` matches the specialisation at `pattern` of an `alias`
// parameter. Null when the program is not valid.
private Nullable!bool matchesPattern(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in NodeIndex pattern,
    in Meaning meaning,
) {
    import snakebite.frontends.rules.compiletime: writtenMeaningOf;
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

    const wanted = writtenMeaningOf(elaboration, scope_, pattern);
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
    if (!argument.meaning.isType || argument.kind != Argument.Kind.one)
        return Match.exact;
    final switch (elaboration.kindOf(argument.meaning.type))
            with (TypeTable.Kind) {
        case enum_:
            return Match.exact;
        case placeholder:
            return Match.none;
        case basic, pointer, dynamicArray, staticArray, associativeArray,
                struct_, union_, functionLiteral:
            return Match.converts;
    }
}
