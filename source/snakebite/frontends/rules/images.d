module snakebite.frontends.rules.images;


// An image is the bytes of a value that is known at compile time, in the layout
// that the program has. Where the value has the address of characters or of
// other elements, the image has what `bitsOf` gives for the text that holds
// them. A floating point number is there as its bits in a constant, which
// `Meanings.bitsOf` gives, because dmd does not round it to its type. So two
// equal values have equal images.
private:


import snakebite.backends.bytecode.guarded: Run;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: textOfBits, TypedValue;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.numbers: NodeIndex, TextIndex;
import snakebite.frontends.syntax.representation:
    BasicType, isIntegerOrVoid, isNumberOrVoid, isRealFloating;
import snakebite.native.value:
    arrayLengthOffset, arrayPointerOffset, loadUnsigned;


// The value of `type` that `run` left in `bytes`. The expression at `node` gave
// it.
package TypedValue valueOfBytes(Lookup)(
    ref Elaboration!Lookup elaboration,
    ref const Run run,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in ubyte[] bytes,
) {
    if (type.basicOfValues.isIntegerOrVoid)
        return ofImage(elaboration, scope_, type, bytes);
    // `auto`: it gets its bytes.
    auto image = new ubyte[bytes.length];
    copyImage(elaboration, run, scope_, node, type, bytes, image);
    return ofImage(elaboration, scope_, type, image);
}


// Writes the image of the value of `type` in `bytes` to `image`, whose bytes
// are zero. What is between two fields stays zero.
private void copyImage(Lookup)(
    ref Elaboration!Lookup elaboration,
    ref const Run run,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in ubyte[] bytes,
    scope ubyte[] image,
) {
    import snakebite.frontends.rules.layouts: factsOf;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            if (type.basic.isRealFloating)
                writeNumber(
                    ofNative(elaboration, type.basic, bytes),
                    image,
                );
            else
                image[] = bytes;
            return;
        case enum_:
            return copyImage(
                elaboration,
                run,
                scope_,
                node,
                elaboration.valuesOf(type),
                bytes,
                image,
            );
        case delegate_:
            import std.algorithm.searching: any;

            if (bytes.any!(each => each != 0))
                scope_.notImplemented(node, "a delegate in this initializer");
            return;
        case pointer, associativeArray, class_, interface_:
            if (loadUnsigned(bytes.ptr, size_t.sizeof) != 0)
                scope_.notImplemented(
                    node,
                    "an address that a function gives at compile time",
                );
            return;
        case dynamicArray: {
            import snakebite.frontends.rules.initials: writeWord;
            import snakebite.frontends.rules.meanings: bitsOf;
            import snakebite.frontends.rules.strings: isCharacter;

            const start = bytes.ptr;
            const address =
                loadUnsigned(start + arrayPointerOffset, size_t.sizeof);
            if (address == 0)
                return;
            const length =
                loadUnsigned(start + arrayLengthOffset, size_t.sizeof);
            const element = elaboration.nextOf(type);
            const size = factsOf(elaboration, scope_, element).size;
            const text = textOf(
                elaboration,
                run,
                scope_,
                node,
                element,
                run.bytesAt(address, length * size),
            );
            // It is no literal for D when it comes from a slice.
            if (element.isCharacter)
                elaboration.addKept(text);
            writeWord(length, wordAt(image, arrayLengthOffset));
            writeWord(bitsOf(text), wordAt(image, arrayPointerOffset));
            return;
        }
        case staticArray: {
            const element = elaboration.nextOf(type);
            return writeElements(
                elaboration,
                run,
                scope_,
                node,
                element,
                bytes,
                image,
            );
        }
        case struct_:
            foreach (index; elaboration.aggregateOf(type).indices) {
                const field = elaboration.field(index);
                const start = cast(size_t) field.offset;
                const size = factsOf(elaboration, scope_, field.type).size;
                const end = start + size;
                copyImage(
                    elaboration,
                    run,
                    scope_,
                    node,
                    field.type,
                    bytes[start .. end],
                    image[start .. end],
                );
            }
            return;
        case union_:
            // Nothing says which field the bytes are of.
            scope_.notImplemented(
                node,
                "a `union` that a function gives at compile time",
            );
        case functionLiteral, function_, parameter, placeholder:
            import snakebite.failure.report: internalFailure;

            internalFailure(noValueOf(elaboration.kindOf(type)));
    }
}


// The bits in a constant of the number of `type` that the program has as
// `bytes`.
private ulong ofNative(Lookup)(
    ref Elaboration!Lookup elaboration,
    in BasicType type,
    in ubyte[] bytes,
) {
    import snakebite.frontends.syntax.reals: RealBits;

    // `auto`: `withNative` writes to it.
    auto own = new ubyte[bytes.length];
    own[] = bytes;
    // Not `auto`: `withNative` gives it its value.
    real value;
    withNative!((number) { value = *number; })(type, own);
    return elaboration.bitsOf(RealBits.of(value));
}


// Writes `bits`, which are of a floating point number, to its place in an
// image.
private void writeNumber(in ulong bits, scope ubyte[] image)
    @safe @nogc nothrow pure
{
    import snakebite.frontends.rules.initials: writeWord;

    writeWord(bits, image[0 .. numberSize(image)]);
}


private ulong numberAt(in ubyte[] image) @trusted @nogc nothrow {
    return loadUnsigned(image.ptr, numberSize(image));
}


// A `real` is larger than its bits in a constant.
package size_t numberSize(in ubyte[] image) @safe @nogc nothrow pure {
    import std.algorithm.comparison: min;

    return min(image.length, ulong.sizeof);
}


// Gives `run` a pointer to the number of the floating point type `type` in
// `bytes`.
private void withNative(alias run)(in BasicType type, scope ubyte[] bytes)
    @trusted
{
    import snakebite.frontends.rules.floating: withFloating;

    withFloating!((zero) { run(cast(typeof(zero)*) bytes.ptr); })(type);
}


package string noValueOf(in TypeTable.Kind kind) @safe pure {
    import std.conv: text;

    return text("a function has no value of the kind ", kind);
}


// The number of elements of the type `element` in the array that `text` holds.
package size_t numElementsOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TextIndex text,
    in Type element,
) {
    import snakebite.frontends.rules.layouts: factsOf;

    const size = factsOf(elaboration, scope_, element).size;
    return elaboration.textAt(text).length / size;
}


package inout(ubyte)[] wordAt(
    return scope inout(ubyte)[] image,
    in size_t start,
) @safe @nogc nothrow pure {
    return image[start .. start + size_t.sizeof];
}


// As `copyImage`, for each element of the type `element`.
private void writeElements(Lookup)(
    ref Elaboration!Lookup elaboration,
    ref const Run run,
    in Scope scope_,
    in NodeIndex node,
    in Type element,
    in ubyte[] bytes,
    scope ubyte[] image,
) {
    import snakebite.frontends.rules.layouts: factsOf;

    if (element.basicOfValues.isIntegerOrVoid) {
        image[] = bytes;
        return;
    }
    const size = factsOf(elaboration, scope_, element).size;
    for (size_t start = 0; start != bytes.length; start += size)
        copyImage(
            elaboration,
            run,
            scope_,
            node,
            element,
            bytes[start .. start + size],
            image[start .. start + size],
        );
}


// The text that holds the elements of the type `element` in `bytes`.
private TextIndex textOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    ref const Run run,
    in Scope scope_,
    in NodeIndex node,
    in Type element,
    in ubyte[] bytes,
) {
    if (element.basicOfValues.isIntegerOrVoid)
        return elaboration.ofText(cast(const(char)[]) bytes);
    // `auto`: it gets its bytes.
    auto image = new ubyte[bytes.length];
    writeElements(elaboration, run, scope_, node, element, bytes, image);
    return elaboration.ofText(cast(const(char)[]) image);
}


// The array of `type` whose elements have the images in `image`.
package TypedValue ofElements(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
    in ubyte[] image,
) {
    import snakebite.frontends.rules.meanings: bitsOf;
    import snakebite.frontends.rules.strings: isCharacter;

    const values = elaboration.valuesOf(type);
    if (elaboration.kindOf(values) == TypeTable.Kind.staticArray)
        return ofImage(elaboration, scope_, type, image);
    // An empty literal is `null`.
    if (image.length == 0)
        return TypedValue(type);
    const text = elaboration.ofText(cast(const(char)[]) image);
    if (elaboration.nextOf(values).isCharacter)
        elaboration.addLiteral(text);
    return TypedValue(type, bitsOf(text));
}


// The value of `type` whose image is `image`.
private TypedValue ofImage(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
    in ubyte[] image,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.meanings: bitsOf;
    import snakebite.frontends.rules.types: normalised;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic: {
            if (type.basic.isRealFloating)
                return TypedValue(type, numberAt(image));
            const word = loadUnsigned(image.ptr, image.length);
            return TypedValue(type, word.normalised(type.basic));
        }
        case pointer, delegate_, associativeArray, class_, interface_:
            return TypedValue(type);
        case dynamicArray: {
            const word =
                loadUnsigned(image.ptr + arrayPointerOffset, size_t.sizeof);
            return TypedValue(type, word);
        }
        case staticArray, struct_, union_: {
            // A value has only one form.
            const text = isInitial(elaboration, scope_, type, image)
                ? TextIndex.init
                : elaboration.ofText(cast(const(char)[]) image);
            return TypedValue(type, bitsOf(text));
        }
        case enum_: {
            const values = elaboration.valuesOf(type);
            const value = ofImage(elaboration, scope_, values, image);
            return TypedValue(type, value.bits);
        }
        case functionLiteral, function_, parameter, placeholder:
            internalFailure(noValueOf(elaboration.kindOf(type)));
            return TypedValue.init;
    }
}


private bool isInitial(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
    in ubyte[] image,
) {
    import snakebite.frontends.rules.initials: writeInitial;

    // `auto`: it gets its bytes.
    auto initial = new ubyte[image.length];
    writeInitial(elaboration, scope_, type, initial);
    return image == initial;
}


// The part of the constant `whole` that has the type `type` and starts at the
// byte `start`: a field or an element.
package TypedValue partOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TypedValue whole,
    in Type type,
    in size_t start,
) {
    import snakebite.frontends.rules.initials: writeImage;
    import snakebite.frontends.rules.layouts: factsOf;

    const end = start + factsOf(elaboration, scope_, type).size;
    const isSlice = elaboration.kindOf(elaboration.valuesOf(whole.type))
        == TypeTable.Kind.dynamicArray;
    if (isSlice) {
        const image = cast(const(ubyte)[])
            elaboration.textAt(textOfBits(whole.bits))[start .. end];
        // A new text can move the others.
        const own = type.basicOfValues.isNumberOrVoid ? image : image.dup;
        return ofImage(elaboration, scope_, type, own);
    }
    // `auto`: it gets its bytes.
    auto image = new ubyte[factsOf(elaboration, scope_, whole.type).size];
    writeImage(elaboration, scope_, whole, image);
    return ofImage(elaboration, scope_, type, image[start .. end]);
}


// Writes the texts that the value of `type` with the image `image` refers to,
// to that value at `place`. A constant has no address of another one in it.
package void storeTexts(Reading)(
    ref Reading reading,
    in Type type,
    in ubyte[] image,
    in size_t place,
) {
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.rules.layouts: innermost;
    import snakebite.frontends.rules.value: Value;
    import std.algorithm.searching: all;

    // An initial value has no text most of the time. `type` can refer to
    // memory, so it has the alignment of an address.
    if ((cast(const(size_t)[]) image).all!(word => word == 0))
        return;
    void storeText(in Type part, in size_t start) {
        if (part.isBasic)
            return;
        const text = textIn(image[start .. $]);
        if (text.isNone)
            return;
        const element = reading.elaboration.nextOf(part);
        // The text has the image of each element, and not what a program has.
        if (hasOwnForm(*reading.elaboration, reading.source, element))
            reading.elaboration.notImplementedAt(
                innermost(reading.elaboration.types, type),
                "a field that starts with an array of such elements",
            );
        reading.store(
            Value.ofText(text, part),
            CodeWriter.placeAfter(place, start),
        );
    }
    eachPart(
        *reading.elaboration,
        reading.source,
        type,
        /*start*/ 0,
        &storeText,
    );
}


// Whether a value of `type` has a part that an image has in a form of its own.
package bool hasOwnForm(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
) {
    bool isFound;
    void find(in Type part, in size_t start) {
        isFound = true;
    }
    eachPart(elaboration, scope_, type, /*start*/ 0, &find);
    return isFound;
}


// The text of the slice whose image `image` starts with.
private TextIndex textIn(in ubyte[] image) @trusted @nogc nothrow {
    return textOfBits(
        loadUnsigned(image.ptr + arrayPointerOffset, size_t.sizeof),
    );
}


// Calls `visit` with the type and the place of each part of a value of `type`
// that an image has in a form of its own: a slice or a floating point number.
// A complex number has two floating point parts. The value is at `start`.
private void eachPart(Lookup, Visit)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
    in size_t start,
    scope Visit visit,
) {
    import snakebite.frontends.rules.layouts: layoutFacts = factsOf;
    import snakebite.frontends.rules.types: basicFacts = factsOf, realPartOf;
    import snakebite.frontends.syntax.representation: isComplex, isFloating;

    const basic = type.basicOfValues;
    if (basic.isFloating) {
        const part = basic.realPartOf;
        visit(Type(part), start);
        if (basic.isComplex)
            visit(Type(part), start + part.basicFacts.size);
        return;
    }
    if (basic.isIntegerOrVoid)
        return;
    const values = elaboration.valuesOf(type);
    const kind = elaboration.kindOf(values);
    final switch (kind) with (TypeTable.Kind) {
        case basic, pointer, delegate_, associativeArray, enum_, class_,
                interface_, functionLiteral, function_, parameter,
                placeholder:
            return;
        case dynamicArray:
            return visit(values, start);
        case staticArray: {
            const element = elaboration.nextOf(values);
            if (element.basicOfValues.isIntegerOrVoid)
                return;
            const size = layoutFacts(elaboration, scope_, element).size;
            foreach (i; 0 .. cast(size_t) elaboration.lengthOf(values))
                eachPart(
                    elaboration,
                    scope_,
                    element,
                    start + i * size,
                    visit,
                );
            return;
        }
        case struct_, union_:
            foreach (index; elaboration.aggregateOf(values).indices) {
                const field = elaboration.field(index);
                const place = start + cast(size_t) field.offset;
                eachPart(elaboration, scope_, field.type, place, visit);
                // The first field gives a union its value.
                if (kind == union_)
                    break;
            }
            return;
    }
}


// Changes each floating point number of `bytes`, the image of a value of
// `type`, to what the program has. Returns whether each of them keeps its
// value.
package bool makeNative(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
    scope ubyte[] bytes,
) {
    bool isExact = true;
    void convert(in Type part, in size_t start) {
        if (part.isBasic && !writeNative(elaboration, part, bytes[start .. $]))
            isExact = false;
    }
    eachPart(elaboration, scope_, type, /*start*/ 0, &convert);
    return isExact;
}


// As above, for the floating point number that `bytes` start with.
private bool writeNative(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.types: factsOf;
    import std.math.traits: isNaN;

    // `auto`: it gets the number.
    auto own = bytes[0 .. type.basic.factsOf.size];
    const value = elaboration.realOf(numberAt(own));
    // The bytes after a `real` are zero.
    own[] = 0;
    bool isExact;
    withNative!((number) {
        *number = value;
        const real written = *number;
        isExact = written == value || value.isNaN;
    })(type.basic, own);
    return isExact;
}


// As `makeNative`, for the start value of a variable that is not in a frame.
// Its slices get the addresses of their elements.
package void placeInData(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
    scope ubyte[] bytes,
) {
    void place(in Type part, in size_t start) {
        import snakebite.frontends.rules.initials: writeWord;

        if (part.isBasic) {
            writeNative(elaboration, part, bytes[start .. $]);
            return;
        }
        const text = textIn(bytes[start .. $]);
        if (text.isNone)
            return;
        const element = elaboration.nextOf(part);
        const address = addressInData(elaboration, scope_, text, element);
        writeWord(address, wordAt(bytes, start + arrayPointerOffset));
    }
    eachPart(elaboration, scope_, type, /*start*/ 0, &place);
}


// Writes `value` to `bytes`, a part of the start value of a variable that is
// not in a frame. They are zero.
package void writeToData(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TypedValue value,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.initials: writeImage;

    writeImage(elaboration, scope_, value, bytes);
    placeInData(elaboration, scope_, value.type, bytes);
}


// The address that static data has for the elements in `text`, which are of the
// type `element`. dmd has one text of `char` for all equal ones, but gives each
// use of another array in static data a copy (`visitString` and
// `visitArrayLiteral` in `todt.d`).
package size_t addressInData(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TextIndex text,
    in Type element,
) {
    import snakebite.frontends.rules.layouts: factsOf;
    import snakebite.frontends.rules.types: isCharacter;
    import snakebite.native.value: TypeFacts;

    const basic = element.basicOfValues;
    if (basic == BasicType.char_)
        return elaboration.addressOfText(text).word;
    if (basic.isCharacter)
        return elaboration.addressOfOwnText(text).word;
    const facts = factsOf(elaboration, scope_, element);
    const TypeFacts storageFacts = {
        size: elaboration.textAt(text).length,
        alignment: facts.alignment,
        canHoldAddress: facts.canHoldAddress,
    };
    // `auto`: it gets the elements.
    auto elements = cast(ubyte[]) elaboration.staticData(storageFacts).bytes;
    elements[] = cast(const(ubyte)[]) elaboration.textAt(text);
    foreach (i; 0 .. elements.length / facts.size) {
        const start = i * facts.size;
        const end = start + facts.size;
        placeInData(elaboration, scope_, element, elements[start .. end]);
    }
    return cast(size_t) elements.ptr;
}
