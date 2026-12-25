module snakebite.frontends.rules.initials;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.numbers: TextIndex;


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
    import snakebite.frontends.rules.properties: initialBits;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return writeWord(type.initialBits, bytes);
        case pointer, dynamicArray:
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
            internalFailure("a function has no value of this type");
    }
}


private void writeFields(Lookup)(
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
        if (field.type.isBasic && initial.isValue)
            writeWord(elaboration.valueOf(initial).bits, bytes[offset .. end]);
        else
            writeInitial(elaboration, scope_, field.type, bytes[offset .. end]);
        // The first field gives a union its value.
        if (elaboration.kindOf(type) == TypeTable.Kind.union_)
            break;
    }
}


// Writes the strings that the fields of the initial value of `type` have to
// that value at `place`. A constant has no address of another one in it.
package void storeFieldTexts(Reading)(
    ref Reading reading,
    in Type type,
    in size_t place,
) {
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.rules.aggregates: initialOf;
    import snakebite.frontends.rules.typetable: isAggregate;
    import snakebite.frontends.rules.value: Value;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const kind = elaboration.kindOf(type);
    if (kind == TypeTable.Kind.staticArray) {
        const element = elaboration.nextOf(type);
        const size = reading.factsOf(element).size;
        if (hasFieldText(*elaboration, element))
            foreach (i; 0 .. cast(size_t) elaboration.lengthOf(type))
                storeFieldTexts(
                    reading,
                    element,
                    CodeWriter.placeAfter(place, i * size),
                );
    }
    if (!kind.isAggregate)
        return;
    foreach (index; elaboration.aggregateOf(type).indices) {
        const field = elaboration.field(index);
        const initial = initialOf(*elaboration, type, index);
        const target = CodeWriter.placeAfter(place, cast(size_t) field.offset);
        const text = initialText(*elaboration, field.type, initial);
        if (!text.isNone)
            reading.store(Value.ofText(text, field.type), target);
        else
            storeFieldTexts(reading, field.type, target);
        // The first field gives a union its value.
        if (kind == TypeTable.Kind.union_)
            break;
    }
}


// Whether a field of the initial value of `type` has a string.
private bool hasFieldText(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: initialOf;
    import snakebite.frontends.rules.layouts: innermost;
    import snakebite.frontends.rules.typetable: isAggregate;
    import std.algorithm.searching: any;

    const inner = innermost(elaboration.types, type);
    return elaboration.kindOf(inner).isAggregate
        && elaboration.aggregateOf(inner).indices.any!((index) {
            const field = elaboration.field(index).type;
            const initial = initialOf(elaboration, inner, index);
            return !initialText(elaboration, field, initial).isNone
                || hasFieldText(elaboration, field);
        });
}


// The text of `initial`, the initial value of a field of the type `type`, or
// none.
private TextIndex initialText(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in Meaning initial,
) {
    import snakebite.frontends.rules.meanings: textOfBits;

    return initial.isValue && !type.isBasic
        ? textOfBits(elaboration.valueOf(initial).bits)
        : TextIndex.init;
}


// Writes `text` to the start of `bytes`, which are zero.
package void writeText(in char[] text, scope ubyte[] bytes)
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
