module snakebite.frontends.rules.pointermaps;


private:


import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.representation: BasicType;


private enum numWordBits = 8 * size_t.sizeof;


// The value of `__traits(getPointerBitmap)` for the class `type`: the size of
// an object, and then a bit for each word of it that can refer to memory. This
// is `getTypePointerBitmap` in `traits.d` of dmd. The words before the fields
// have no bit.
package size_t[] pointerBitmapOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.classes: classesOf;
    import snakebite.frontends.rules.layouts: layoutOfObject;

    const size = cast(size_t) layoutOfObject(elaboration, type).size;
    const numWords = numPartsOf(size, size_t.sizeof);
    // `auto`: it gets the bits after the size.
    auto bitmap = new size_t[1 + numPartsOf(numWords, numWordBits)];
    bitmap[0] = size;
    // `auto`: it changes the bits.
    auto marker = Marker!Lookup(&elaboration, bitmap[1 .. $]);
    foreach (each; classesOf(elaboration, type))
        marker.markFields(each, /*start*/ 0);
    return bitmap;
}


// How many parts of `size` things hold `num` things.
private size_t numPartsOf(in size_t num, in size_t size)
    @safe @nogc nothrow pure
{
    return (num + size - 1) / size;
}


// Sets the bits of the words that can refer to memory.
private struct Marker(Lookup) {
    private Elaboration!Lookup* _elaboration;
    private size_t[] _bits;

    // Those of the fields that the declaration of `type` itself has. What has
    // the fields is at the byte `start`.
    private void markFields(in Type type, in size_t start) {
        foreach (index; _elaboration.aggregateOf(type).indices) {
            const field = _elaboration.field(index);
            markValue(field.type, start + cast(size_t) field.offset);
        }
    }

    private void markValue(in Type type, in size_t start) {
        import snakebite.failure.report: internalFailure;
        import snakebite.native.value: arrayPointerOffset, delegateContextOffset;

        final switch (_elaboration.kindOf(type)) with (TypeTable.Kind) {
            case basic:
                if (type.isAny(BasicType.void_))
                    mark(start);
                return;
            case pointer:
                // The collector owns no code.
                if (!_elaboration.isFunctionPointer(type))
                    mark(start);
                return;
            case associativeArray, class_, interface_:
                return mark(start);
            // The collector owns the context, but no code.
            case delegate_:
                return mark(start + delegateContextOffset);
            case dynamicArray:
                return mark(start + arrayPointerOffset);
            case enum_:
                return markValue(_elaboration.valuesOf(type), start);
            case staticArray:
                return markElements(type, start);
            case struct_, union_:
                return markFields(type, start);
            case functionLiteral, function_, parameter, placeholder:
                internalFailure("a field has a type that no value has");
        }
    }

    private void markElements(in Type type, in size_t start) {
        import snakebite.frontends.rules.layouts: hasPointers, sizeOf;

        if (!hasPointers(*_elaboration, type))
            return;
        const element = _elaboration.nextOf(type);
        const size = sizeOf(*_elaboration, element);
        foreach (i; 0 .. cast(size_t) _elaboration.lengthOf(type))
            markValue(element, start + i * size);
    }

    private void mark(in size_t offset) @safe @nogc nothrow pure {
        const word = offset / size_t.sizeof;
        _bits[word / numWordBits] |= size_t(1) << word % numWordBits;
    }
}
