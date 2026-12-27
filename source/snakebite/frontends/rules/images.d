module snakebite.frontends.rules.images;


// An image is the bytes of a value that is known at compile time, in the layout
// that the program has. Where the value has the address of characters or of
// other elements, the image has what `bitsOf` gives for the text that holds
// them. So two equal values have equal images.
private:


import snakebite.backends.bytecode.guarded: Run;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: textOfBits, TypedValue;
import snakebite.frontends.rules.typetable: isClass, Type, TypeTable;
import snakebite.frontends.syntax.numbers: NodeIndex, TextIndex;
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
    if (type.isBasic)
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
            image[] = bytes;
            return;
        case pointer:
            if (loadUnsigned(bytes.ptr, size_t.sizeof) != 0)
                scope_.notImplemented(
                    node,
                    "an address that a function gives at compile time",
                );
            return;
        case dynamicArray: {
            import snakebite.frontends.rules.initials: writeWord;
            import snakebite.frontends.rules.meanings: bitsOf;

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
        case associativeArray, enum_, class_, interface_, functionLiteral,
                placeholder:
            import snakebite.failure.report: internalFailure;

            internalFailure(noValueOf(elaboration.kindOf(type)));
    }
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

    if (element.isBasic) {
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
    if (element.isBasic)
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

    if (elaboration.kindOf(type) == TypeTable.Kind.staticArray)
        return ofImage(elaboration, scope_, type, image);
    // An empty literal is `null`.
    if (image.length == 0)
        return TypedValue(type);
    const text = elaboration.ofText(cast(const(char)[]) image);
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
            const word = loadUnsigned(image.ptr, image.length);
            return TypedValue(type, word.normalised(type.basic));
        }
        case pointer, class_, interface_:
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
        case associativeArray, enum_, functionLiteral, placeholder:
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
    const isSlice =
        elaboration.kindOf(whole.type) == TypeTable.Kind.dynamicArray;
    if (isSlice) {
        const image = cast(const(ubyte)[])
            elaboration.textAt(textOfBits(whole.bits))[start .. end];
        // A new text can move the others.
        const own = type.isBasic ? image : image.dup;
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
    import snakebite.frontends.rules.value: Value;

    eachText(
        *reading.elaboration,
        reading.source,
        type,
        image,
        /*start*/ 0,
        (in Type part, in TextIndex text, in size_t start) {
            reading.store(
                Value.ofText(text, part),
                CodeWriter.placeAfter(place, start),
            );
        },
    );
}


// Calls `visit` with each slice in the value of `type` that has a text: its
// type, the text and its place. The value starts at the byte `start`, and its
// image is `image`.
package void eachText(Lookup, Visit)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
    in ubyte[] image,
    in size_t start,
    scope Visit visit,
) {
    import snakebite.frontends.rules.layouts: factsOf;
    import std.algorithm.searching: all;

    // An initial value has no text most of the time. `type` can refer to
    // memory, so it has the alignment of an address. The object of a class can
    // end after a part of a word.
    const words = image[0 .. $ - $ % size_t.sizeof];
    if ((cast(const(size_t)[]) words).all!(word => word == 0))
        return;
    const kind = elaboration.kindOf(type);
    void visitPart(in Type part, in size_t offset) {
        if (part.isBasic || elaboration.kindOf(part).isClass)
            return;
        const facts = factsOf(elaboration, scope_, part);
        if (!facts.isDynamicArray && !facts.canHoldAddress)
            return;
        eachText(
            elaboration,
            scope_,
            part,
            image[offset .. offset + facts.size],
            start + offset,
            visit,
        );
    }
    final switch (kind) with (TypeTable.Kind) {
        case basic, pointer, associativeArray, enum_, interface_,
                functionLiteral, placeholder:
            return;
        case dynamicArray: {
            const text = textOfBits(
                loadUnsigned(image.ptr + arrayPointerOffset, size_t.sizeof),
            );
            if (!text.isNone)
                visit(type, text, start);
            return;
        }
        case staticArray: {
            const element = elaboration.nextOf(type);
            const size = factsOf(elaboration, scope_, element).size;
            foreach (i; 0 .. cast(size_t) elaboration.lengthOf(type))
                visitPart(element, i * size);
            return;
        }
        // The image of a class is here the one of an object.
        case struct_, union_, class_:
            foreach (index; elaboration.aggregateOf(type).indices) {
                const field = elaboration.field(index);
                visitPart(field.type, cast(size_t) field.offset);
                // The first field gives a union its value.
                if (kind == union_)
                    break;
            }
            return;
    }
}
