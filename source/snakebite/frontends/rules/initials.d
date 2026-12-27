module snakebite.frontends.rules.initials;


private:


import snakebite.failure.report: internalFailure;
import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.meanings: TypedValue;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.representation: BasicType;


// Writes the image of `value` to `bytes`, which are zero.
package void writeImage(Lookup)(
    ref Elaboration!Lookup elaboration,
    in TypedValue value,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.images: numElementsOf, wordAt;
    import snakebite.frontends.rules.meanings: textOfBits;
    import snakebite.frontends.rules.typeconversions: isFloating;
    import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;

    if (value.type.isBasic) {
        // The rules know no other floating point value at compile time.
        return value.type.basic.isFloating
            ? writeNaN(value.type.basic, bytes)
            : writeWord(value.bits, bytes);
    }
    if (elaboration.kindOf(value.type) == TypeTable.Kind.enum_) {
        const values = elaboration.valuesOf(value.type);
        return writeImage(elaboration, TypedValue(values, value.bits), bytes);
    }
    const text = textOfBits(value.bits);
    if (text.isNone)
        return writeInitial(elaboration, value.type, bytes);
    const content = elaboration.textAt(text);
    if (elaboration.kindOf(value.type) != TypeTable.Kind.dynamicArray)
        return writeText(content, bytes);
    const element = elaboration.nextOf(value.type);
    const length = numElementsOf(elaboration, text, element);
    writeWord(length, wordAt(bytes, arrayLengthOffset));
    writeWord(value.bits, wordAt(bytes, arrayPointerOffset));
}


// As above, for the initial value of `type`.
package void writeInitial(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.enums: firstValueOf;
    import snakebite.frontends.rules.images: noValueOf;
    import snakebite.frontends.rules.layouts: sizeOf;
    import snakebite.frontends.rules.properties: initialBits;
    import snakebite.frontends.rules.typeconversions: isFloating;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return type.basic.isFloating
                ? writeNaN(type.basic, bytes)
                : writeWord(type.initialBits, bytes);
        case pointer, dynamicArray, associativeArray, class_, interface_:
            return;
        case enum_: {
            const first = firstValueOf(elaboration, type);
            // The rules checked the members of the enum.
            if (!first.isValue)
                internalFailure("an enum has no first value");
            const value = TypedValue(type, elaboration.valueOf(first).bits);
            return writeImage(elaboration, value, bytes);
        }
        case staticArray: {
            const element = elaboration.nextOf(type);
            const size = sizeOf(elaboration, element);
            // `auto`: the loop makes it shorter.
            for (auto rest = bytes; rest.length != 0; rest = rest[size .. $])
                writeInitial(elaboration, element, rest[0 .. size]);
            return;
        }
        case struct_, union_:
            return writeFields(elaboration, type, bytes);
        case functionLiteral, placeholder:
            internalFailure(noValueOf(elaboration.kindOf(type)));
    }
}


// Writes the initial value of `type`, a type of floating point numbers.
private void writeNaN(in BasicType type, scope ubyte[] bytes)
    @safe nothrow pure
{
    with (BasicType) switch (type) {
        case float_:
            return writeNaNOf!float(bytes);
        case double_:
            return writeNaNOf!double(bytes);
        case real_:
            return writeNaNOf!real(bytes);
        default:
            internalFailure("the type has no NaN");
    }
}


private void writeNaNOf(T)(scope ubyte[] bytes) @trusted @nogc nothrow pure {
    import std.traits: isFloatingPoint;

    // The rest of a `real` is zero.
    enum numBytes = T.mant_dig == 64 ? 10 : T.sizeof;
    static assert(isFloatingPoint!T);
    static immutable T[1] initial = T.init;
    bytes[0 .. numBytes] =
        (cast(const(ubyte)*) initial.ptr)[0 .. numBytes];
}


// Writes the initial values of the fields that the declaration of `type` itself
// has to `bytes`, which are those of a whole value or object.
package void writeFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.aggregates: initialOf;
    import snakebite.frontends.rules.layouts: sizeOf;

    foreach (index; elaboration.aggregateOf(type).indices) {
        const field = elaboration.field(index);
        const initial = initialOf(elaboration, type, index);
        const offset = cast(size_t) field.offset;
        const end = offset + sizeOf(elaboration, field.type);
        if (initial.isValue)
            writeImage(
                elaboration,
                TypedValue(field.type, elaboration.valueOf(initial).bits),
                bytes[offset .. end],
            );
        else
            writeInitial(elaboration, field.type, bytes[offset .. end]);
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
