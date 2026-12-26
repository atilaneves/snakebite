module snakebite.frontends.rules.traits;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Reads, Scope;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.typeconversions: isArithmetic;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Children, isFloating;
import std.typecons: nullable, Nullable;


// The answer of the `__traits` at `node`.
package Meaning traitsMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.layouts: aggregateIn, layoutOf;
    import snakebite.frontends.rules.membertraits: hasMember;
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
            const meaning = onlyOf(elaboration, scope_, arguments);
            return meaning.isValid ? Meaning.ofBool(meaning.isSymbol) : meaning;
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
        case hasMember_.value: {
            scope held = elaboration.startHolding;
            const first = held.first;
            if (!holdArguments(elaboration, scope_, arguments))
                return Meaning.invalid;
            enum numArguments = 2;
            const items = elaboration.heldFrom(first);
            return items.length == numArguments
                ? hasMember(elaboration, scope_, node, items[0], items[1])
                : Meaning.invalid;
        }
        case needsDestruction_.value: {
            const meaning = onlyOf(elaboration, scope_, arguments);
            if (!meaning.isType)
                return Meaning.invalid;
            const type = meaning.type;
            const aggregate = aggregateIn(elaboration, type);
            // dmd says no for a static array with no elements.
            return Meaning.ofBool(aggregate !is null
                && aggregate.hasDestructor
                && layoutOf(elaboration, scope_, node, type).size != 0);
        }
        case hasCopyConstructor_.value, hasPostblit_.value, isPOD_.value: {
            const meaning = onlyOf(elaboration, scope_, arguments);
            if (!meaning.isType)
                return Meaning.invalid;
            const aggregate = aggregateIn(elaboration, meaning.type);
            const isPlain = name == Identifiers.WellKnown.isPOD_;
            if (aggregate is null)
                return Meaning.ofBool(isPlain);
            if (name == Identifiers.WellKnown.hasPostblit_)
                return Meaning.ofBool(aggregate.hasPostblit);
            // A function has no struct with a copy constructor.
            if (!aggregate.isOfFunctions)
                scope_.notImplemented(node, "this trait of such a struct");
            return Meaning.ofBool(isPlain && !aggregate.hasContext
                && !aggregate.hasDestructor && !aggregate.hasPostblit);
        }
        case isZeroInit_.value: {
            const meaning = onlyOf(elaboration, scope_, arguments);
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
    import snakebite.frontends.rules.checking: uncalledMeaning;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    const outer = elaboration.numTests.setUntilEnd(elaboration.numTests + 1);
    const inside = scope_.reading(Reads.all);
    foreach (argument; arguments.save) {
        const isValid = uncalledMeaning(elaboration, inside, argument)
                != Meaning.unset
            || meaningOf(elaboration, inside, argument).isValid;
        if (!isValid)
            return Meaning.ofBool(false);
    }
    return Meaning.ofBool(!arguments.empty);
}


// What the argument means of a trait that has one, or `Meaning.invalid`. A
// sequence is as many arguments as it has items.
private Meaning onlyOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    scope held = elaboration.startHolding;
    const first = held.first;
    if (!holdArguments(elaboration, scope_, arguments))
        return Meaning.invalid;
    const items = elaboration.heldFrom(first);
    return items.length == 1 ? items[0] : Meaning.invalid;
}


private Meaning namedMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Children arguments,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    if (arguments.empty
            || !meaningOf(elaboration, scope_, arguments.front).isValid)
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
    scope held = elaboration.startHolding;
    const first = held.first;
    if (!holdArguments(elaboration, scope_, arguments))
        return Meaning.invalid;
    const numArguments = elaboration.heldFrom(first).length;
    foreach (i; 0 .. numArguments) {
        const meaning = elaboration.heldFrom(first)[i];
        const own = typeOfArgument(elaboration, meaning);
        if (own.isNull)
            return Meaning.ofBool(false);
        if (!isOne(elaboration, elaboration.valuesOf(own.get)))
            return Meaning.ofBool(false);
    }
    return Meaning.ofBool(numArguments != 0);
}


// The type that a trait of a type asks about: `meaning` itself or the type of
// the value that it is. Null when it is neither.
private Nullable!Type typeOfArgument(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    final switch (meaning.kind) with (Meaning.Kind) {
        case type:
            return meaning.type.nullable;
        case value:
            return elaboration.valueOf(meaning).type.nullable;
        case local:
            return elaboration.locals[meaning.local].type.nullable;
        case runtime:
            return meaning.runtimeType.nullable;
        case field:
            return Nullable!Type(elaboration.field(meaning.field).type);
        case variable:
            return Nullable!Type(
                elaboration.variableAt(meaning.variable).type,
            );
        case none, symbol, sequence, function_, module_, runtimeOfEnum:
            return Nullable!Type.init;
    }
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
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.samevalues: areSameValues;
    import std.algorithm.searching: any;

    // `auto`: it goes to the second argument and past it.
    auto nodes = arguments.save;
    if (nodes.empty)
        return Meaning.invalid;
    const firstNode = nodes.front;
    nodes.popFront;
    if (nodes.empty)
        return Meaning.invalid;
    const secondNode = nodes.front;
    nodes.popFront;
    if (!nodes.empty)
        return Meaning.invalid;

    const first = meaningOf(elaboration, scope_, firstNode);
    const second = meaningOf(elaboration, scope_, secondNode);
    if (!first.isValid || !second.isValid)
        return Meaning.invalid;
    if (first != second)
        // D compares the items of a sequence, so one item is the sequence.
        return Meaning.ofBool(
            isOnlyItem(elaboration, scope_, first, second, secondNode)
                || isOnlyItem(elaboration, scope_, second, first, firstNode),
        );
    if (first.isSequence
            && elaboration.itemsOf(first).any!(item => item.isValue))
        scope_.notImplemented(
            secondNode,
            "`__traits(isSame)` of two sequences with a value",
        );
    return Meaning.ofBool(
        !first.isValue
            || areSameValues(elaboration, scope_, firstNode, secondNode),
    );
}


// Whether `item`, which `node` means, is the only item of `sequence`.
private bool isOnlyItem(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning sequence,
    in Meaning item,
    in NodeIndex node,
) {
    if (!sequence.isSequence || item.isSequence)
        return false;
    const items = elaboration.itemsOf(sequence);
    if (items.length != 1 || items[0] != item)
        return false;
    if (item.isValue)
        scope_.notImplemented(
            node,
            "`__traits(isSame)` of a sequence and a value",
        );
    return true;
}


private Meaning aliasThis(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    import snakebite.frontends.rules.aggregates: demandFields;

    const meaning = onlyOf(elaboration, scope_, arguments);
    if (!meaning.isValid)
        return meaning;
    if (meaning.isType) {
        // An `alias this` is a member that is not a field.
        if (elaboration.kindOf(meaning.type).isAggregate)
            demandFields(elaboration, meaning.type);
    }
    return elaboration.ofSequence(/*items*/ null);
}


// Whether each byte of the initial value of `type` is zero.
package bool startsAsZero(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.enums: firstValueOf;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            // dmd says no for the types of `null` and of no value too.
            return !type.basic.isFloating && type.basic != BasicType.char_
                && type.basic != BasicType.wchar_
                && type.basic != BasicType.dchar_
                && type.basic != BasicType.null_
                && type.basic != BasicType.noreturn_;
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
            if (!first.isValue || !base.isBasic)
                scope_.notImplemented(node, "the initial value of this enum");
            // dmd asks for the truth of the value, so -0.0 is zero here.
            const bits = elaboration.valueOf(first).bits;
            return base.basic.isFloating
                ? elaboration.realOf(bits) == 0
                : bits == 0;
        }
        case struct_, union_:
            return hasZeroFields(elaboration, scope_, node, type);
        case class_, functionLiteral, function_, parameter,
                placeholder:
            scope_.notImplemented(node, "the initial value of this type");
    }
}


// As `startsAsZero`, for the struct or the union `type`: `zeroInit` of dmd.
private bool hasZeroFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: demandFields, initialOf;
    import snakebite.frontends.syntax.representation: isIntegerOrVoid;
    import std.math.traits: isIdentical;

    const own = elaboration.scopeOfMembers(type);
    foreach (index; demandFields(elaboration, type).indices) {
        const field = elaboration.field(index);
        // Not `const`: each kind of value decides it.
        auto isZero = false;
        if (own.isAbsent(field.initializer))
            isZero = startsAsZero(elaboration, scope_, node, field.type);
        else {
            const initial = initialOf(elaboration, type, index);
            const basic = field.type.basicOfValues;
            const isInteger = basic.isIntegerOrVoid;
            if (!initial.isValue || !(isInteger || basic.isFloating))
                scope_.notImplemented(
                    node,
                    "whether this value of a field is zero",
                );
            const bits = elaboration.valueOf(initial).bits;
            isZero = isInteger
                ? bits == 0
                : isIdentical(elaboration.realOf(bits), 0.0L);
        }
        if (!isZero)
            return false;
    }
    return true;
}
