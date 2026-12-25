module snakebite.frontends.rules.strings;


private:


import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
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
        elaboration.ofText(text),
    ));
}


// The bits of a string constant with the characters of `text`, which is in
// UTF-8, as characters of the type `element`: see `Meanings.ofText`. Null when
// they are not characters, which has an effect only for the wide types.
package Nullable!uint transcoded(Lookup)(
    ref Elaboration!Lookup elaboration,
    in char[] text,
    in BasicType element,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.syntax.textliterals: isUtf8;
    import std.conv: to;

    // The rules get the text from a literal, which can have any bytes.
    Nullable!uint as(Wide)() {
        return text.isUtf8
            ? elaboration.ofText(cast(const(char)[]) text.to!Wide).nullable
            : Nullable!uint.init;
    }

    final switch (element) with (BasicType) {
        case char_:
            return elaboration.ofText(text).nullable;
        case wchar_:
            return as!wstring;
        case dchar_:
            return as!dstring;
        case void_, bool_, byte_, ubyte_, short_, ushort_, int_, uint_, long_,
                ulong_, float_, double_, real_, null_, noreturn_:
            internalFailure("a string has no elements of this type");
            return Nullable!uint.init;
    }
}


package bool isCharacter(in Type type) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.types: isCharacter;

    return type.isBasic && isCharacter(type.basic);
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
        || kind == TypeTable.Kind.staticArray
        || kind == TypeTable.Kind.pointer;
    if (!isTarget
            || elaboration.kindOf(value.type) != TypeTable.Kind.dynamicArray)
        return Nullable!Value.init;
    const element = elaboration.nextOf(type);
    if (!element.isCharacter)
        return Nullable!Value.init;

    const isArray = kind == TypeTable.Kind.staticArray;
    const canChange = (element.qualifiers
        & (Qualifiers.const_ | Qualifiers.immutable_)) == 0;
    if (canChange && !isArray)
        return Nullable!Value.init;
    // `auto`: a literal can get other characters.
    auto bits = value.constant;
    if (elaboration.nextOf(value.type).basic != element.basic) {
        const item = reading.node(node);
        if (item.kind != Node.Kind.string_)
            reading.notImplemented(node, "a conversion of this string");
        if (reading.source.postfixOf(item) != BasicType.void_)
            return reading.invalid.nullable;
        const other = transcoded(
            *elaboration,
            reading.source.stringOf(item),
            element.basic,
        );
        if (other.isNull)
            return reading.invalid.nullable;
        bits = other.get;
    }
    const text =
        Value.ofText(bits, elaboration.arrayOf(element));
    if (isArray) {
        const isLonger =
            reading.lengthOfText(text) > elaboration.lengthOf(type);
        // dmd accepts it in some places.
        if (isLonger)
            reading.notImplemented(
                node,
                "a string that is longer than its static array",
            );
        return Value.ofText(bits, type).nullable;
    }
    return kind == TypeTable.Kind.pointer
        ? pointerTo(reading, text, type).nullable
        : Value.ofText(bits, type).nullable;
}


// The address of the first character of the string constant `text`, as a
// pointer of the type `type`.
private Value pointerTo(Reading)(
    ref Reading reading,
    in Value text,
    in Type type,
) {
    const place = reading.temporary(type);
    static if (Reading.hasCode)
        reading
            .loadFixedAddress(place, reading.elaboration.addressOfText(text));
    return Value.ofPlace(place, type);
}


// The character `index` of the string constant `text`, which has it.
package Value characterOf(Reading)(
    ref Reading reading,
    in Value text,
    in ulong index,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const type = elaboration.nextOf(text.type);
    const size = reading.factsOf(type).size;
    const start = cast(size_t) index * size;
    ulong bits;
    enum bitsPerByte = 8;
    foreach (i, unit; elaboration.textOf(text.constant)[start .. start + size])
        bits |= ulong(unit) << i * bitsPerByte;
    // `auto`: it gets the qualifiers.
    auto character = Value.ofConstant(bits, type.basic);
    character.type = type;
    return character;
}
