module snakebite.frontends.rules.traits;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.typeconversions: isArithmetic, isFloating;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Children;


// The answer of the `__traits` at `node`.
package Meaning traitsMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import std.conv: text;

    const nameNode = scope_.firstChild(node);
    const name = scope_.identifierAt(nameNode);
    const arguments = scope_.childrenAfter(node, nameNode);
    // The names of the source are not a closed set.
    switch (name.value) with (Identifiers.WellKnown) {
        case compiles_.value:
            return compiles(elaboration, scope_, arguments);
        case isSame_.value:
            return areSame(elaboration, scope_, arguments);
        case isTemplate_.value: {
            const meaning = firstOf(elaboration, scope_, arguments);
            return Meaning.ofBool(meaning.isSymbol);
        }
        case getAliasThis_.value:
            return aliasThis(elaboration, scope_, arguments);
        case getMember_.value:
            return namedMember(elaboration, scope_, node, arguments);
        case isArithmetic_.value:
            return each!isArithmeticType(elaboration, scope_, arguments);
        case isFloating_.value:
            return each!isFloatingType(elaboration, scope_, arguments);
        case isIntegral_.value:
            return each!isIntegralType(elaboration, scope_, arguments);
        case isUnsigned_.value:
            return each!isUnsignedType(elaboration, scope_, arguments);
        case isScalar_.value:
            return each!isScalarType(elaboration, scope_, arguments);
        case isStaticArray_.value:
            return each!isStaticArray(elaboration, scope_, arguments);
        case isAssociativeArray_.value:
            return each!isAssociativeArray(elaboration, scope_, arguments);
        case isZeroInit_.value: {
            const meaning = firstOf(elaboration, scope_, arguments);
            if (!meaning.isType)
                return Meaning.invalid;
            return Meaning.ofBool(
                startsAsZero(elaboration, scope_, node, meaning.type),
            );
        }
        default:
            scope_.notImplemented(
                node,
                text("`__traits(", elaboration.spellingOf(name), ")`"),
            );
    }
}


private Meaning compiles(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    foreach (argument; arguments.save)
        if (!meaningOf(elaboration, scope_, argument).isValid)
            return Meaning.ofBool(false);
    return Meaning.ofBool(!arguments.empty);
}


// What the first argument means.
private Meaning firstOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    import snakebite.frontends.rules.compiletime: oneMeaningOf;

    return arguments.empty
        ? Meaning.invalid
        : oneMeaningOf(elaboration, scope_, arguments.front);
}


private Meaning namedMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Children arguments,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    if (!firstOf(elaboration, scope_, arguments).isValid)
        return Meaning.invalid;
    const names = scope_.childrenAfter(node, arguments.front);
    if (names.empty || !meaningOf(elaboration, scope_, names.front).isValid)
        return Meaning.invalid;
    scope_.notImplemented(
        node,
        "a member whose name is a value at compile time",
    );
}


private bool isArithmeticType(ref const TypeTable types, in Type type)
    @safe @nogc nothrow pure
{
    return type.isBasic && type.basic.isArithmetic;
}


private bool isFloatingType(ref const TypeTable types, in Type type)
    @safe @nogc nothrow pure
{
    return type.isBasic && type.basic.isFloating;
}


private bool isIntegralType(ref const TypeTable types, in Type type)
    @safe @nogc nothrow pure
{
    return isArithmeticType(types, type) && !type.basic.isFloating;
}


private bool isUnsignedType(ref const TypeTable types, in Type type)
    @safe @nogc nothrow pure
{
    import snakebite.frontends.rules.types: factsOf;

    return isIntegralType(types, type) && type.basic.factsOf.isUnsigned;
}


private bool isScalarType(ref const TypeTable types, in Type type)
    @safe @nogc nothrow pure
{
    return isArithmeticType(types, type)
        || types.kindOf(type) == TypeTable.Kind.pointer;
}


private bool isStaticArray(ref const TypeTable types, in Type type)
    @safe @nogc nothrow pure
{
    return types.kindOf(type) == TypeTable.Kind.staticArray;
}


private bool isAssociativeArray(ref const TypeTable types, in Type type)
    @safe @nogc nothrow pure
{
    return types.kindOf(type) == TypeTable.Kind.associativeArray;
}


// Whether `isOne` says yes to the type of each argument. An enum is asked
// about as the type of its values. With no arguments the answer is no.
private Meaning each(alias isOne, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    const first = elaboration.numHeld;
    scope(exit) elaboration.releaseFrom(first);
    if (!holdArguments(elaboration, scope_, arguments))
        return Meaning.invalid;
    const numArguments = elaboration.heldFrom(first).length;
    foreach (i; 0 .. numArguments) {
        const meaning = elaboration.heldFrom(first)[i];
        if (!meaning.isType && !meaning.isValue)
            return Meaning.ofBool(false);
        // Not `auto`, which is `const` here: an enum becomes the type of its
        // values.
        Type type = meaning.isType
            ? meaning.type
            : elaboration.valueOf(meaning).type;
        while (elaboration.kindOf(type) == TypeTable.Kind.enum_)
            type = elaboration.nextOf(type);
        if (!isOne(elaboration, type))
            return Meaning.ofBool(false);
    }
    return Meaning.ofBool(numArguments != 0);
}


// Holds what the arguments mean, with each sequence as its items. The result
// says whether they are valid.
private bool holdArguments(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    foreach (argument; arguments.save) {
        const meaning = meaningOf(elaboration, scope_, argument);
        if (!meaning.isValid)
            return false;
        elaboration.holdEach(meaning);
    }
    return true;
}


private Meaning areSame(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    enum numCompared = 2;

    const first = elaboration.numHeld;
    scope(exit) elaboration.releaseFrom(first);
    if (!holdArguments(elaboration, scope_, arguments))
        return Meaning.invalid;
    const compared = elaboration.heldFrom(first);
    return compared.length == numCompared
        ? Meaning.ofBool(compared[0] == compared[1])
        : Meaning.invalid;
}


private Meaning aliasThis(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    import snakebite.frontends.rules.aggregates: checkFields;

    const meaning = firstOf(elaboration, scope_, arguments);
    if (!meaning.isValid)
        return meaning;
    if (meaning.isType) {
        const kind = elaboration.kindOf(meaning.type);
        // An `alias this` is a member that is not a field.
        if (kind == TypeTable.Kind.struct_ || kind == TypeTable.Kind.union_)
            checkFields(elaboration, meaning.type);
    }
    return elaboration.ofSequence(/*items*/ null);
}


// Whether each byte of the initial value of `type` is zero.
private bool startsAsZero(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.enums: firstValueOf;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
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
            // Not `auto`, which is `const` here: the loop goes to the
            // innermost element.
            Type element = elaboration.nextOf(type);
            while (elaboration.kindOf(element) == staticArray
                    || elaboration.kindOf(element) == enum_)
                element = elaboration.nextOf(element);
            return startsAsZero(elaboration, scope_, node, element);
        }
        case enum_: {
            const first = firstValueOf(elaboration, type);
            const base = elaboration.nextOf(type);
            if (!first.isValue || !base.isBasic || base.basic.isFloating)
                scope_.notImplemented(node, "the initial value of this enum");
            return elaboration.valueOf(first).bits == 0;
        }
        case struct_, union_, functionLiteral:
            scope_.notImplemented(node, "the initial value of this type");
    }
}
