module snakebite.frontends.rules.initials;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: FieldIndex, Meaning;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: TextIndex;
import snakebite.frontends.syntax.representation:
    BasicType, isFloating, isNumberOrVoid;


// Writes the constant `value`, of a type that the rules for functions have, to
// `bytes`. They are zero.
package void writeConstant(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Value value,
    scope ubyte[] bytes,
) {
    if (value.isInteger)
        writeWord(value.constant, bytes);
    else if (value.isFloating)
        writeFloating(elaboration.realOf(value.constant), value.basic, bytes);
    else if (value.isText)
        writeText(elaboration, scope_, value.text, value.type, bytes);
    else {
        // The first member of an enum has the type of the enum, and here it is
        // the initial value of the type below.
        const type = elaboration.valuesOf(value.type);
        writeInitial(elaboration, scope_, type, bytes);
    }
}


// Writes the initial value of `type`, a type that the function of `scope_`
// has, to `bytes`. They are zero.
package void writeInitial(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
    scope ubyte[] bytes,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.layouts: factsOf;
    import snakebite.frontends.rules.checking: valueOfTyped;
    import snakebite.frontends.rules.properties: initialBits, initialValue;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return type.basic.isFloating
                ? writeFloating(real.nan, type.basic, bytes)
                : writeWord(type.initialBits, bytes);
        case pointer, dynamicArray, class_:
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
        case enum_: {
            const first = initialValue(elaboration, type);
            const value = valueOfTyped(elaboration.valueOf(first));
            return writeConstant(elaboration, scope_, value, bytes);
        }
        case associativeArray, functionLiteral, function_, parameter,
                placeholder:
            internalFailure("a function has no value of this type");
    }
}


private void writeFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
    scope ubyte[] bytes,
) {
    foreach (index; elaboration.aggregateOf(type).indices) {
        writeField(elaboration, scope_, type, index, bytes);
        // The first field gives a union its value.
        if (elaboration.kindOf(type) == TypeTable.Kind.union_)
            break;
    }
}


// Writes the initial value of the field `index` of the aggregate `type` to
// `bytes`, which are those of the whole value.
package void writeField(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
    in FieldIndex index,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.aggregates: initialOf;
    import snakebite.frontends.rules.checking: valueOfTyped;

    const field = elaboration.field(index).type;
    const initial = initialOf(elaboration, type, index);
    // `auto`: it gets the value.
    auto own = bytesOfField(elaboration, scope_, index, bytes);
    const text = initialText(elaboration, field, initial);
    const basic = field.basicOfValues;
    if (basic.isNumberOrVoid && initial.isValue) {
        const value = valueOfTyped(elaboration.valueOf(initial));
        writeConstant(elaboration, scope_, value, own);
    } else if (!text.isNone)
        writeText(elaboration, scope_, text, field, own);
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


// The text of `initial`, the initial value of a field of the type `type`, or
// none.
private TextIndex initialText(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in Meaning initial,
) {
    import snakebite.frontends.rules.meanings: textOfBits;

    const basic = type.basicOfValues;
    return initial.isValue && !basic.isNumberOrVoid
        ? textOfBits(elaboration.valueOf(initial).bits)
        : TextIndex.init;
}


// Writes the string constant of `type`, a slice, a static array or an enum of
// one, with the text at `index` to `bytes`, which are zero.
private void writeText(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TextIndex index,
    in Type type,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.layouts: factsOf;
    import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;
    import std.string: representation;

    const text = elaboration.textAt(index);
    const values = elaboration.valuesOf(type);
    if (elaboration.kindOf(values) == TypeTable.Kind.staticArray) {
        bytes[0 .. text.length] = text.representation;
        return;
    }
    const character = elaboration.nextOf(values);
    const size = factsOf(elaboration, scope_, character).size;
    writeWord(text.length / size, wordAt(bytes, arrayLengthOffset));
    const address = addressInData(elaboration, index, character);
    writeWord(address, wordAt(bytes, arrayPointerOffset));
}


// The address that static data has for the text at `index`, whose characters
// are of the type `character`. dmd has one text of `char` for all equal ones,
// but gives each use of a wider one in static data a copy (`visitString` in
// `todt.d`).
package size_t addressInData(Lookup)(
    ref Elaboration!Lookup elaboration,
    in TextIndex index,
    in Type character,
) {
    const address = character.basicOfValues == BasicType.char_
        ? elaboration.addressOfText(index)
        : elaboration.addressOfOwnText(index);
    return address.word;
}


// Writes `value` as one of the floating point type `type` to `bytes`, which are
// zero.
private void writeFloating(
    in real value,
    in BasicType type,
    scope ubyte[] bytes,
) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.floating: withFloating;
    import snakebite.frontends.syntax.reals: RealBits;

    withFloating!((zero) {
        alias T = typeof(zero);
        static if (is(T == real)) {
            const bits = RealBits.of(value);
            writeWord(bits.fraction, bytes[0 .. ulong.sizeof]);
            writeWord(bits.signAndExponent, bytes[ulong.sizeof .. $]);
        } else {
            static if (is(T == float))
                alias Word = uint;
            else
                alias Word = ulong;
            // The same bytes as a value of each type.
            static union Bits {
                private T value;
                private Word word;
            }
            const Bits bits = { value: value };
            writeWord(bits.word, bytes);
        }
    })(type);
}


package ubyte[] wordAt(return scope ubyte[] bytes, in size_t offset)
    @safe @nogc nothrow pure
{
    return bytes[offset .. offset + size_t.sizeof];
}


// Writes the low bytes of `bits` to `bytes`.
package void writeWord(in ulong bits, scope ubyte[] bytes)
    @safe @nogc nothrow pure
{
    enum bitsPerByte = 8;

    foreach (i, ref each; bytes)
        each = cast(ubyte) (bits >> i * bitsPerByte);
}
