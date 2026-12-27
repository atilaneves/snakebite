module snakebite.frontends.rules.parametertypes;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: LocalIndex, Meaning;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.syntax.numbers: NodeIndex, TemplateIndex;
import std.typecons: nullable, Nullable;


// The types that the text of one parameter of a function gives: when the type
// in it is a sequence, D has a parameter for each item, and all of them have
// the one name.
package struct ParameterTypes {
    private Meaning _meaning;
    package uint length;

    // One type that no rule read.
    package static ParameterTypes unread() @safe @nogc nothrow pure {
        return ParameterTypes(Meaning.unset, /*length*/ 1);
    }

    package bool isSequence() const @safe @nogc nothrow pure {
        return _meaning.isSequence;
    }

    // Whether the text gives no valid type.
    package bool isInvalid() const @safe @nogc nothrow pure {
        return _meaning == Meaning.invalid;
    }

    // Whether each item is a type.
    package bool areTypes(Lookup)(
        ref const Elaboration!Lookup elaboration,
    ) const {
        import std.algorithm.searching: all;

        return !isSequence
            || elaboration.itemsOf(_meaning).all!(item => item.isType);
    }

    // The type of the parameter `index` of these, or null when it is not a
    // valid one.
    pragma(inline, true)
    package Nullable!Type at(Lookup)(
        ref const Elaboration!Lookup elaboration,
        in uint index,
    ) const {
        const item = isSequence
            ? elaboration.itemsOf(_meaning)[index]
            : _meaning;
        return item.isType ? item.type.nullable : Nullable!Type.init;
    }
}


// The types of the parameters that the type at `node` gives.
pragma(inline, true)
package ParameterTypes parameterTypesAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf, typeOfMeaning;

    const meaning = meaningOf(elaboration, scope_, node);
    if (meaning.isSequence)
        return ParameterTypes(
            meaning,
            cast(uint) elaboration.itemsOf(meaning).length,
        );
    const type = typeOfMeaning(elaboration, scope_, meaning, node);
    return ParameterTypes(
        type.isNull ? Meaning.invalid : Meaning(type.get),
        /*length*/ 1,
    );
}


// Lets the name of each parameter of the function template `index` whose type
// is a sequence mean the parameters that it stands for. The first parameter is
// the local `first`, and the other ones come after it.
package void bindSequences(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TemplateIndex index,
    in LocalIndex first,
) {
    import snakebite.frontends.syntax.representation: ParameterParts;

    // Not `auto`, which is `const` here: it goes to the next one.
    uint number = first.value;
    foreach (node; scope_.calledWith(index)) {
        const type = scope_.parts!ParameterParts(node).type;
        const types = parameterTypesAt(elaboration, scope_, type);
        const start = number;
        number += types.length;
        if (!types.isSequence)
            continue;
        scope held = elaboration.startHolding;
        foreach (local; start .. number)
            elaboration.hold(Meaning(LocalIndex(local)));
        elaboration.bind(
            scope_,
            scope_.node(node).memberSlot,
            elaboration.ofSequence(elaboration.heldFrom(held.first)),
        );
    }
}
