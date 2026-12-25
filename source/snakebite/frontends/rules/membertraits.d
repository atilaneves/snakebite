module snakebite.frontends.rules.membertraits;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation: BasicType;
import std.typecons: nullable, Nullable;


// The member of `base` with the name that `name` is at compile time. The node
// `node` asks for it.
package Meaning memberWithName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning base,
    in Meaning name,
) {
    import snakebite.frontends.rules.properties: memberNamed;

    const identifier = identifierOf(elaboration, scope_, node, name);
    if (identifier.isNull)
        return Meaning.invalid;
    if (base.isLocal || base.isRuntime || base.isFunction)
        scope_.notImplemented(node, "a member of a value that runs");
    return memberNamed(elaboration, scope_, node, base, identifier.get);
}


// Whether `base` has a member with the name that `name` is at compile time, or
// a property with it. The node `node` asks for it.
package Meaning hasMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning base,
    in Meaning name,
) {
    import snakebite.frontends.rules.properties: memberNamed;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    const identifier = identifierOf(elaboration, scope_, node, name);
    if (identifier.isNull)
        return Meaning.invalid;
    // D can also call a function with a value.
    if (!base.isType && !base.isContainer)
        scope_.notImplemented(node, "whether this has a member");
    // An error in the member is an answer.
    const outer = elaboration.numTests.setUntilEnd(elaboration.numTests + 1);
    const member =
        memberNamed(elaboration, scope_, node, base, identifier.get);
    return Meaning.ofBool(member.isValid);
}


// The identifier that the string `name` is, or null when it is not one that D
// takes for the name of a member.
private Nullable!IdentifierNumber identifierOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning name,
) {
    if (!name.isValue)
        return Nullable!IdentifierNumber.init;
    const value = elaboration.valueOf(name);
    const type = elaboration.valuesOf(value.type);
    if (elaboration.kindOf(type) != TypeTable.Kind.dynamicArray || !value.bits)
        return Nullable!IdentifierNumber.init;
    if (!elaboration.nextOf(type).isAny(BasicType.char_))
        scope_.notImplemented(node, "a name in characters of this type");
    const spelling = elaboration.textOf(value.bits);
    return spelling.length == 0
        ? Nullable!IdentifierNumber.init
        : elaboration.numberOf(spelling).nullable;
}


// The names of the members of `meaning`, as strings.
package Meaning memberNames(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning meaning,
) {
    import snakebite.frontends.rules.aggregates: demandFields;
    import snakebite.frontends.rules.enums: namesOf;

    // D refuses a template, and each type that no declaration makes.
    if (meaning.isSymbol || meaning.isFunction || meaning.isField)
        return Meaning.invalid;
    if (!meaning.isType)
        scope_.notImplemented(node, "the members of this");
    const type = meaning.type;
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case struct_, union_: {
            scope held = elaboration.startHolding;
            foreach (index; demandFields(elaboration, type).indices)
                elaboration.hold(
                    nameMeaning(elaboration, elaboration.field(index).name),
                );
            return elaboration.ofSequence(elaboration.heldFrom(held.first));
        }
        case enum_: {
            scope held = elaboration.startHolding;
            foreach (name; namesOf(elaboration, type))
                elaboration.hold(nameMeaning(elaboration, name));
            return elaboration.ofSequence(elaboration.heldFrom(held.first));
        }
        case basic, pointer, dynamicArray, staticArray, associativeArray:
            return Meaning.invalid;
        case functionLiteral, placeholder:
            scope_.notImplemented(node, "the members of this type");
    }
}


// The name of the declaration that `meaning` is, as a string.
package Meaning declaredName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning meaning,
) {
    import snakebite.frontends.syntax.representation:
        AggregateParts, EnumTypeParts;

    final switch (meaning.kind) with (Meaning.Kind) {
        case none:
            return Meaning.invalid;
        case field:
            return nameMeaning(
                elaboration,
                elaboration.field(meaning.field).name,
            );
        case symbol: {
            const symbol = elaboration.symbolOf(meaning);
            const own = elaboration.scopeOf(symbol.module_);
            const name = own.template_(symbol.template_).name;
            return nameMeaning(elaboration, own.identifierOf(name));
        }
        case type: {
            const type = meaning.type;
            const kind = elaboration.kindOf(type);
            if (kind != TypeTable.Kind.enum_ && !kind.isAggregate) {
                const isKnown = kind != TypeTable.Kind.functionLiteral
                    && kind != TypeTable.Kind.placeholder;
                if (!isKnown)
                    scope_.notImplemented(node, "the name of this type");
                return Meaning.invalid;
            }
            const own = elaboration.scopeOfDeclared(type);
            const declaration = elaboration.declaredType(type).node;
            const name = kind.isAggregate
                ? own.parts!AggregateParts(declaration).name
                : own.parts!EnumTypeParts(declaration).name;
            return nameMeaning(elaboration, own.identifierAt(name));
        }
        case value, sequence, function_, local, runtime, container:
            scope_.notImplemented(node, "the name of this");
    }
}


// The declaration that has `meaning` as a member.
package Meaning parentOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning meaning,
) {
    if (!meaning.isValid)
        return meaning;
    if (!meaning.isField)
        scope_.notImplemented(node, "the declaration around this");
    return Meaning(elaboration.field(meaning.field).owner);
}


private Meaning nameMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in IdentifierNumber name,
) {
    import snakebite.frontends.rules.strings: stringTypeOf;

    const bits = elaboration.ofText(elaboration.spellingOf(name));
    const type = stringTypeOf(elaboration, BasicType.char_);
    return elaboration.ofValue(TypedValue(type, bits));
}
