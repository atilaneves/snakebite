module snakebite.frontends.rules.strings;


private:


import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.meanings: bitsOf, Meaning, TypedValue;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex, TextIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Node, Qualifiers;
import std.typecons: nullable, Nullable;


// The type of a string literal whose characters are of the type `element`.
package Type stringTypeOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in BasicType element,
) {
    const character =
        elaboration.qualified(Type(element), Qualifiers.immutable_);
    return elaboration.arrayOf(character);
}


// The string with the characters of `text`, as the literal of it is.
package Meaning textMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in char[] text,
) {
    return elaboration.ofValue(TypedValue(
        stringTypeOf(elaboration, BasicType.char_),
        bitsOf(elaboration.ofText(text)),
    ));
}


// The place of the text with the characters of `text`, which is in UTF-8, as
// characters of the type `element`. None when they are not characters, which
// has an effect only for the wide types.
package TextIndex transcoded(Lookup)(
    ref Elaboration!Lookup elaboration,
    in char[] text,
    in BasicType element,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.syntax.textliterals: isUtf8;
    import std.conv: to;

    // The rules get the text from a literal, which can have any bytes.
    TextIndex as(Wide)() {
        return text.isUtf8
            ? elaboration.ofText(cast(const(char)[]) text.to!Wide)
            : TextIndex.init;
    }

    final switch (element) with (BasicType) {
        case char_:
            return elaboration.ofText(text);
        case wchar_:
            return as!wstring;
        case dchar_:
            return as!dstring;
        case void_, bool_, byte_, ubyte_, short_, ushort_, int_, uint_, long_,
                ulong_, float_, double_, real_, ifloat_, idouble_, ireal_,
                cfloat_, cdouble_, creal_, null_, noreturn_:
            internalFailure("a string has no elements of this type");
            return TextIndex.init;
    }
}


package bool isCharacter(in Type type) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.types: isCharacter;

    return type.isBasic && type.basic.isCharacter;
}


// Whether the expression at `node` can be a slice with bounds of a string
// literal, which dmd replaces with a literal of its own.
package bool canBePartOfLiteral(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: isVariable;
    import snakebite.frontends.syntax.representation: SliceParts;

    // Not `auto`, which is `const` here: it goes to the base of each slice.
    NodeIndex base = node;
    while (reading.node(base).kind == Node.Kind.slice)
        base = reading.parts!SliceParts(base).base;
    return base != node && !isVariable(reading, base);
}


// The string constant `value` of the expression at `node` as one of `type`, or
// null when only the types say if D converts it. D gives a literal the type of
// characters that its use needs.
package Nullable!Value convertedText(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const kind = elaboration.kindOf(type);
    const isTarget = kind == TypeTable.Kind.dynamicArray
        || kind == TypeTable.Kind.staticArray || kind == TypeTable.Kind.pointer;
    if (!isTarget
            || elaboration.kindOf(value.type) != TypeTable.Kind.dynamicArray)
        return Nullable!Value.init;
    const element = elaboration.nextOf(type);
    if (!element.isCharacter) {
        const isOfArray = kind == TypeTable.Kind.staticArray
            && !elaboration.nextOf(value.type).isCharacter;
        if (isOfArray)
            reading.notImplemented(
                node,
                "this array constant as a static array",
            );
        return Nullable!Value.init;
    }

    const isArray = kind == TypeTable.Kind.staticArray;
    const canChange = (element.qualifiers
        & (Qualifiers.const_ | Qualifiers.immutable_)) == 0;
    if (canChange && !isArray)
        return Nullable!Value.init;
    // For D the value of a variable is not the literal that it comes from.
    const isNoLiteral = value.keepsType || value.hasAddress;
    // `auto`: a literal can get other characters.
    auto text = value.text;
    if (elaboration.nextOf(value.type).basic != element.basic) {
        if (isNoLiteral)
            return reading.invalid.nullable;
        const item = reading.node(node);
        if (item.kind != Node.Kind.string_)
            reading.notImplemented(node, "a conversion of this string");
        text = transcoded(
            *elaboration,
            reading.source.stringOf(item),
            element.basic,
        );
        if (text.isNone)
            return reading.invalid.nullable;
    }
    Value ofType(in Type type) {
        const converted = Value.ofText(text, type);
        return value.keepsType ? converted.withKeptType : converted;
    }
    const slice = ofType(elaboration.arrayOf(element));
    if (isArray) {
        const isLonger =
            reading.lengthOfText(slice) > elaboration.lengthOf(type);
        // dmd accepts it in some places.
        if (isLonger)
            reading.notImplemented(
                node,
                "a string that is longer than its static array",
            );
        return ofType(type).nullable;
    }
    if (kind != TypeTable.Kind.pointer)
        return ofType(type).nullable;
    if (isNoLiteral)
        return reading.invalid.nullable;
    if (reading.node(node).kind != Node.Kind.string_
            && elaboration.canKeepType(value.text))
        reading.notImplemented(node, "a pointer to this string");
    return pointerTo(reading, slice, type).nullable;
}


// The address of the first character of the string constant `text`, as a
// pointer of the type `type`.
package Value pointerTo(Reading)(
    ref Reading reading,
    in Value text,
    in Type type,
) {
    const place = reading.temporary(type);
    static if (Reading.hasCode)
        reading.loadFixedAddress(
            place,
            reading.elaboration.addressOfPointedText(text.text),
        );
    return Value.ofPlace(place, type);
}
