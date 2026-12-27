module snakebite.frontends.rules.initials;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: TypedValue;
import snakebite.frontends.rules.typetable: Type, TypeTable;


// Writes the image of `value`, whose type the function of `scope_` has, to
// `bytes`. They are zero.
package void writeImage(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TypedValue value,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.images: numElementsOf, wordAt;
    import snakebite.frontends.rules.meanings: textOfBits;
    import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;

    if (value.type.isBasic)
        return writeWord(value.bits, bytes);
    const text = textOfBits(value.bits);
    if (text.isNone)
        return writeInitial(elaboration, scope_, value.type, bytes);
    const content = elaboration.textAt(text);
    if (elaboration.kindOf(value.type) != TypeTable.Kind.dynamicArray)
        return writeText(content, bytes);
    const element = elaboration.nextOf(value.type);
    const length = numElementsOf(elaboration, scope_, text, element);
    writeWord(length, wordAt(bytes, arrayLengthOffset));
    writeWord(value.bits, wordAt(bytes, arrayPointerOffset));
}


// As above, for the initial value of `type`.
package void writeInitial(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
    scope ubyte[] bytes,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.images: noValueOf;
    import snakebite.frontends.rules.layouts: factsOf;
    import snakebite.frontends.rules.properties: initialBits;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return writeWord(type.initialBits, bytes);
        case pointer, dynamicArray, class_, interface_:
            return;
        case staticArray: {
            const element = elaboration.nextOf(type);
            const size = factsOf(elaboration, scope_, element).size;
            // `auto`: the loop makes it shorter.
            for (auto rest = bytes; rest.length != 0; rest = rest[size .. $])
                writeInitial(elaboration, scope_, element, rest[0 .. size]);
            return;
        }
        case struct_, union_:
            return writeFields(elaboration, scope_, type, bytes);
        case associativeArray, enum_, functionLiteral, placeholder:
            internalFailure(noValueOf(elaboration.kindOf(type)));
    }
}


// Writes the initial values of the fields that the declaration of `type` itself
// has to `bytes`, which are those of a whole value or object.
package void writeFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.aggregates: initialOf;
    import snakebite.frontends.rules.layouts: factsOf;

    foreach (index; elaboration.aggregateOf(type).indices) {
        const field = elaboration.field(index);
        const initial = initialOf(elaboration, type, index);
        const offset = cast(size_t) field.offset;
        const end = offset + factsOf(elaboration, scope_, field.type).size;
        if (initial.isValue)
            writeImage(
                elaboration,
                scope_,
                TypedValue(field.type, elaboration.valueOf(initial).bits),
                bytes[offset .. end],
            );
        else
            writeInitial(elaboration, scope_, field.type, bytes[offset .. end]);
        // The first field gives a union its value.
        if (elaboration.kindOf(type) == TypeTable.Kind.union_)
            break;
    }
}


// Writes `text` to the start of `bytes`, which are zero.
private void writeText(in char[] text, scope ubyte[] bytes)
    @safe @nogc nothrow pure
{
    import std.string: representation;

    bytes[0 .. text.length] = text.representation;
}


// Writes the low bytes of `bits` to `bytes`.
package void writeWord(in ulong bits, scope ubyte[] bytes)
    @safe @nogc nothrow pure
{
    enum bitsPerByte = 8;

    foreach (i, ref each; bytes)
        each = cast(ubyte) (bits >> i * bitsPerByte);
}
