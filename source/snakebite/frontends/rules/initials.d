module snakebite.frontends.rules.initials;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: FieldIndex, TypedValue;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.representation: isNumberOrVoid;


// Writes the image of `value`, whose type the function of `scope_` has, to
// `bytes`. They are zero.
package void writeImage(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TypedValue value,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.images: numberSize, numElementsOf, wordAt;
    import snakebite.frontends.rules.meanings: textOfBits;
    import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;

    if (value.type.basicOfValues.isNumberOrVoid)
        return writeWord(value.bits, bytes[0 .. numberSize(bytes)]);
    const type = elaboration.valuesOf(value.type);
    const text = textOfBits(value.bits);
    if (text.isNone)
        return writeInitial(elaboration, scope_, type, bytes);
    const content = elaboration.textAt(text);
    if (elaboration.kindOf(type) != TypeTable.Kind.dynamicArray)
        return writeText(content, bytes);
    const element = elaboration.nextOf(type);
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
    import snakebite.frontends.rules.images: noValueOf, numberSize;
    import snakebite.frontends.rules.layouts: factsOf;
    import snakebite.frontends.rules.properties: initialBits, initialValue;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return writeWord(type.initialBits, bytes[0 .. numberSize(bytes)]);
        case pointer, delegate_, dynamicArray, associativeArray, class_,
                interface_:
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
        case enum_:
            return writeImage(
                elaboration,
                scope_,
                elaboration.valueOf(initialValue(elaboration, type)),
                bytes,
            );
        case functionLiteral, function_, parameter, placeholder:
            internalFailure(noValueOf(elaboration.kindOf(type)));
    }
}


private void writeFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
    scope ubyte[] bytes,
) {
    foreach (index; elaboration.aggregateOf(type).declared) {
        writeField(elaboration, scope_, type, index, bytes);
        // The first field gives a union its value.
        if (elaboration.kindOf(type) == TypeTable.Kind.union_)
            break;
    }
}


// As above, for the field `index` of the aggregate `type`. `bytes` are those of
// the whole value.
package void writeField(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
    in FieldIndex index,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.aggregates: initialOf;

    const field = elaboration.field(index).type;
    const initial = initialOf(elaboration, type, index);
    // `auto`: it gets the value.
    auto own = bytesOfField(elaboration, scope_, index, bytes);
    if (initial.isValue)
        writeImage(
            elaboration,
            scope_,
            TypedValue(field, elaboration.valueOf(initial).bits),
            own,
        );
    else
        writeInitial(elaboration, scope_, field, own);
}


// The bytes of the field `index` in `bytes`, a value of its aggregate.
package ubyte[] bytesOfField(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in FieldIndex index,
    return scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.layouts: factsOf;

    const field = elaboration.field(index);
    const start = cast(size_t) field.offset;
    const size = factsOf(elaboration, scope_, field.type).size;
    return bytes[start .. start + size];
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
