module snakebite.frontends.rules.initials;


private:


import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.typetable: Type, TypeTable;


// Writes the initial value of `type`, a type that the rules for functions
// have, to `bytes`. They are zero.
package void writeInitial(Lookup)(
    ref Elaboration!Lookup elaboration,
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
            const size = factsOf(elaboration, element).size;
            // `auto`: the loop makes it shorter.
            for (auto rest = bytes; rest.length != 0; rest = rest[size .. $])
                writeInitial(elaboration, element, rest[0 .. size]);
            return;
        }
        case struct_, union_:
            return writeFields(elaboration, type, bytes);
        case associativeArray, enum_, functionLiteral, placeholder:
            internalFailure("a function has no value of this type");
    }
}


private void writeFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.aggregates: initialOf;
    import snakebite.frontends.rules.layouts: factsOf;

    foreach (index; elaboration.aggregateOf(type).indices) {
        const field = elaboration.fields[index];
        const initial = initialOf(elaboration, type, index);
        const offset = cast(size_t) field.offset;
        const end = offset + factsOf(elaboration, field.type).size;
        if (field.type.isBasic && initial.isValue)
            writeWord(elaboration.valueOf(initial).bits, bytes[offset .. end]);
        else
            writeInitial(elaboration, field.type, bytes[offset .. end]);
        // The first field gives a union its value.
        if (elaboration.kindOf(type) == TypeTable.Kind.union_)
            break;
    }
}


// Writes the low bytes of `bits` to `bytes`.
package void writeWord(in ulong bits, scope ubyte[] bytes)
    @safe @nogc nothrow pure
{
    enum bitsPerByte = 8;

    foreach (i, ref each; bytes)
        each = cast(ubyte) (bits >> i * bitsPerByte);
}
