module snakebite.frontends.rules.traits;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.typeconversions: isArithmetic, isFloating;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.representation: BasicType, Node;


// The answer of the `__traits` at `node`.
package Meaning traitsMeaning(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    const first = node + 2; // after its name
    const end = scope_.after(node);
    switch (scope_.identifierAt(node + 1)) with (Identifiers.WellKnown) {
        case compiles_: {
            for (uint argument = first; argument != end;
                    argument = scope_.after(argument))
                if (!meaningOf(elaboration, scope_, argument).isValid)
                    return Meaning.ofBool(false);
            return Meaning.ofBool(first != end);
        }
        case isSame_:
            return areSame(elaboration, scope_, node);
        case isTemplate_: {
            const meaning = argumentAt(elaboration, scope_, node);
            return Meaning.ofBool(meaning.isSymbol);
        }
        case getAliasThis_:
            return aliasThis(elaboration, scope_, node);
        case getMember_: {
            const base = argumentAt(elaboration, scope_, node);
            const name = scope_.after(first);
            if (!base.isValid || name == end
                    || !meaningOf(elaboration, scope_, name).isValid)
                return Meaning.invalid;
            return scope_.syntax.notImplemented(node,
                "a member whose name is a value at compile time");
        }
        case isArithmetic_:
            return each(elaboration, scope_, node, (in Type type) =>
                type.isBasic && type.basic.isArithmetic);
        case isFloating_:
            return each(elaboration, scope_, node, (in Type type) =>
                type.isBasic && type.basic.isFloating);
        case isIntegral_:
            return each(elaboration, scope_, node, (in Type type) =>
                type.isBasic && type.basic.isArithmetic
                    && !type.basic.isFloating);
        case isUnsigned_:
            return each(elaboration, scope_, node, (in Type type) =>
                type.isBasic && type.basic.isArithmetic
                    && !type.basic.isFloating
                    && type.basic.hasNoSign);
        case isScalar_:
            return each(elaboration, scope_, node, (in Type type) =>
                (type.isBasic && type.basic.isArithmetic)
                    || elaboration.meanings.types.kindOf(type)
                        == TypeTable.Kind.pointer);
        case isStaticArray_:
            return each(elaboration, scope_, node, (in Type type) =>
                elaboration.meanings.types.kindOf(type)
                    == TypeTable.Kind.staticArray);
        case isAssociativeArray_:
            return each(elaboration, scope_, node, (in Type type) =>
                elaboration.meanings.types.kindOf(type)
                    == TypeTable.Kind.associativeArray);
        case isZeroInit_: {
            const meaning = argumentAt(elaboration, scope_, node);
            return meaning.isType
                ? Meaning.ofBool(startsAsZero(
                    elaboration, scope_, node, meaning.type))
                : Meaning.invalid;
        }
        default:
            import std.conv: text;

            return scope_.syntax.notImplemented(node, text("`__traits(",
                elaboration.host.spellingOf(scope_.identifierAt(node + 1)),
                ")`"));
    }
}


// What the first argument means.
private Meaning argumentAt(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf, ofOne;

    const first = node + 2;
    return first == scope_.after(node) ? Meaning.invalid
        : meaningOf(elaboration, scope_, first).ofOne(elaboration);
}


// Whether `isOne` says yes to the type of each argument. An enum is asked
// about as the type of its values. With no arguments the answer is no.
private Meaning each(Host, IsOne)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
    scope IsOne isOne,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    const end = scope_.after(node);
    bool hasArgument;
    bool isEach = true;

    // False for an argument that has no type.
    bool ask(in Meaning meaning) {
        hasArgument = true;
        if (!meaning.isType && !meaning.isValue)
            return false;
        // `auto`: an enum becomes the type of its values.
        auto type = meaning.isType
            ? meaning.type : elaboration.meanings.valueOf(meaning).type;
        while (elaboration.meanings.types.kindOf(type)
                == TypeTable.Kind.enum_)
            type = elaboration.meanings.types.nextOf(type);
        isEach = isEach && isOne(type);
        return true;
    }

    for (uint argument = node + 2; argument != end;
            argument = scope_.after(argument)) {
        const meaning = meaningOf(elaboration, scope_, argument);
        if (!meaning.isValid)
            return Meaning.invalid;
        if (meaning.isSequence) {
            foreach (index; 0 .. elaboration.meanings.itemsOf(meaning).length)
                if (!ask(elaboration.meanings.itemsOf(meaning)[index]))
                    return Meaning.ofBool(false);
        } else if (!ask(meaning))
            return Meaning.ofBool(false);
    }
    return Meaning.ofBool(hasArgument && isEach);
}


private bool hasNoSign(in BasicType type) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.types: factsOf;

    return type.factsOf.isUnsigned;
}


private Meaning areSame(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    // The arguments, with each sequence as its items.
    const first = elaboration.arguments.length;
    scope(exit) elaboration.arguments.truncate(first);
    const end = scope_.after(node);
    for (uint argument = node + 2; argument != end;
            argument = scope_.after(argument)) {
        const meaning = meaningOf(elaboration, scope_, argument);
        if (!meaning.isValid)
            return meaning;
        if (meaning.isSequence)
            foreach (item; elaboration.meanings.itemsOf(meaning))
                elaboration.arguments.put(item);
        else
            elaboration.arguments.put(meaning);
    }
    enum numCompared = 2;
    if (elaboration.arguments.length - first != numCompared)
        return Meaning.invalid;
    return Meaning.ofBool(elaboration.arguments[first]
        == elaboration.arguments[first + 1]);
}


private Meaning aliasThis(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    import snakebite.frontends.rules.aggregates: fieldTypes;

    const meaning = argumentAt(elaboration, scope_, node);
    if (!meaning.isValid)
        return meaning;
    if (meaning.isType)
        with (TypeTable.Kind)
            switch (elaboration.meanings.types.kindOf(meaning.type)) {
                case struct_, union_:
                    // The walk stops at a member that is not a field, such as
                    // an `alias this`.
                    fieldTypes(elaboration, meaning.type);
                    break;
                default:
            }
    return elaboration.meanings.ofSequence(null);
}


// Whether each byte of the initial value of `type` is zero.
private bool startsAsZero(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
    in Type type,
) {
    import snakebite.frontends.rules.enums: firstValueOf;

    auto types = &elaboration.meanings.types;
    final switch (types.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            // dmd says no for the type of `null` too.
            return !type.basic.isFloating && type.basic != BasicType.char_
                && type.basic != BasicType.wchar_
                && type.basic != BasicType.dchar_
                && type.basic != BasicType.null_;
        case pointer, dynamicArray, associativeArray:
            return true;
        case staticArray: {
            // dmd reads an enum in an array as the type of its values, also
            // when the first member of the enum is not zero.
            // `auto`: the loop goes to the innermost element.
            auto element = types.nextOf(type);
            while (types.kindOf(element) == staticArray
                    || types.kindOf(element) == enum_)
                element = types.nextOf(element);
            return startsAsZero(elaboration, scope_, node, element);
        }
        case enum_: {
            const first = firstValueOf(elaboration, type);
            const base = types.nextOf(type);
            if (!first.isValue || !base.isBasic || base.basic.isFloating)
                scope_.syntax.notImplemented(
                    node, "the initial value of this enum");
            return elaboration.meanings.valueOf(first).bits == 0;
        }
        case struct_, union_, functionLiteral:
            scope_.syntax.notImplemented(
                node, "the initial value of this type");
    }
}
