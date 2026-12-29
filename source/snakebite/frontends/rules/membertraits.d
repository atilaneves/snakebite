module snakebite.frontends.rules.membertraits;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, textOfBits;
import snakebite.frontends.rules.typenames: nameOfOtherType;
import snakebite.frontends.rules.typetable:
    hasMembers, isClassOrInterface, Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation: BasicType;
import std.typecons: nullable, Nullable;


// Whether `base` has a member with the name that `name` is at compile time, or
// a property with it. The node `node` asks for it.
package Meaning hasMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning base,
    in Meaning name,
) {
    import snakebite.frontends.rules.names: memberOfModule, QualifiedRead;
    import snakebite.frontends.rules.plainfunctions: isFunctionSymbol;
    import snakebite.frontends.rules.properties: memberNamed;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    const identifier = identifierOf(elaboration, scope_, node, name);
    if (identifier.isNull)
        return Meaning.invalid;
    // D can also call a function with a value.
    const isPlain = base.isType || base.isContainer || base.isModule
        || (base.isSymbol && !isFunctionSymbol(elaboration, base));
    if (!isPlain)
        scope_.notImplemented(node, "whether this has a member");
    if (base.isType && elaboration.kindOf(base.type).isClassOrInterface) {
        const known = hasOfObject(elaboration, base.type, identifier.get);
        if (!known.isNull)
            return Meaning.ofBool(known.get);
    }
    // An error in the member is an answer.
    const outer = elaboration.numTests.setUntilEnd(elaboration.numTests + 1);
    const member = base.isModule
        ? memberOfModule(
            elaboration, scope_, node, base, identifier.get, null,
            QualifiedRead.testMember,
        )
        : memberNamed(elaboration, scope_, node, base, identifier.get);
    const result = elaboration.selectionResult(member);
    return result == Meaning.pendingSelection
        ? result
        : Meaning.ofBool(result.isValid);
}


// Whether the class or the interface `type` has the member `identifier` that
// dmd finds by its own rule: a word that each object starts with, or a
// function that makes or ends an object, which a base class can also have.
// Null for another name.
private Nullable!bool hasOfObject(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in IdentifierNumber identifier,
) {
    import snakebite.frontends.rules.aggregates: declares;
    import snakebite.frontends.rules.classes: firstOfClasses;

    bool isDeclared(in IdentifierNumber name) {
        return !elaboration
            .firstOfClasses!(each => declares(elaboration, each, name))(type)
            .isNull;
    }

    with (Identifiers.WellKnown) switch (identifier.value) {
        case __vptr_.value, __monitor_.value:
            return true.nullable;
        case __ctor_.value, __dtor_.value:
            return isDeclared(identifier).nullable;
        // The one that ends an object with all its fields.
        case __xdtor_.value:
            return isDeclared(__dtor_).nullable;
        default:
            return Nullable!bool.init;
    }
}


// The identifier that the string `name` is, or null when it is not one that D
// takes for the name of a member.
package Nullable!IdentifierNumber identifierOf(Lookup)(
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
    const spelling = elaboration.textAt(textOfBits(value.bits));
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
    import snakebite.frontends.rules.aggregates: holdNames;
    import snakebite.frontends.rules.completeness: demandDeclared;
    import snakebite.frontends.rules.enums: namesOf;

    // D refuses a template, and each type that no declaration makes.
    if (meaning.isSymbol || meaning.isFunction || meaning.isField)
        return Meaning.invalid;
    if (!meaning.isType)
        scope_.notImplemented(node, "the members of this");
    const type = meaning.type;
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case struct_, union_: {
            demandDeclared(elaboration, scope_, node, type);
            scope held = elaboration.startHolding;
            holdNames(
                elaboration,
                scope_,
                node,
                type,
                (in IdentifierNumber name) => nameMeaning(elaboration, name),
            );
            return elaboration.ofSequence(elaboration.heldFrom(held.first));
        }
        case enum_: {
            scope held = elaboration.startHolding;
            foreach (name; namesOf(elaboration, type))
                elaboration.hold(nameMeaning(elaboration, name));
            return elaboration.ofSequence(elaboration.heldFrom(held.first));
        }
        case basic, pointer, delegate_, dynamicArray, staticArray,
                associativeArray:
            return Meaning.invalid;
        case class_, interface_, functionLiteral, function_, parameter,
                placeholder:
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
    import snakebite.frontends.rules.typenames: nameOfDeclared;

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
            if (kind != TypeTable.Kind.enum_ && !kind.hasMembers) {
                const isKnown = kind != TypeTable.Kind.functionLiteral
                    && kind != TypeTable.Kind.function_
                    && kind != TypeTable.Kind.placeholder;
                if (!isKnown)
                    scope_.notImplemented(node, nameOfOtherType);
                return Meaning.invalid;
            }
            return nameMeaning(elaboration, nameOfDeclared(elaboration, type));
        }
        case variable: {
            const own = elaboration.variableAt(meaning.variable);
            return nameMeaning(elaboration, own.name);
        }
        case value, constantWithFoldablePlace, sequence, function_, local, runtime,
                runtimeWithFoldablePlace, runtimeSlice,
                runtimeOfEnum,
                container, module_:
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
    import snakebite.frontends.rules.strings: textMeaning;

    return textMeaning(elaboration, elaboration.spellingOf(name));
}
