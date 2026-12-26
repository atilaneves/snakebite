module snakebite.frontends.rules.pointers;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.expressions: castTo;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.operators:
    Operands, writeArithmetic, writeCombination;
import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.reading: unplaced;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Operator;
import snakebite.native.value: arrayLengthOffset;


package bool isPointer(Reading)(ref Reading reading, in Value value) {
    return value.isUsable
        && reading.elaboration.kindOf(value.type) == TypeTable.Kind.pointer;
}


package bool isPointerOrNull(Reading)(ref Reading reading, in Value value) {
    return value.type.isAny(BasicType.null_) || isPointer(reading, value);
}


// The address that the pointer `value` is, as an integer. For a constant it is
// 0 only when the value is `null`.
package Value asWord(in Value value) @safe @nogc nothrow pure {
    if (value.isConstant)
        return Value.ofConstant(value.constant, BasicType.ulong_);
    // `auto`: it gets the range.
    auto word = value.reinterpreted(Type(BasicType.ulong_));
    word.range = Range.of(BasicType.ulong_);
    return word;
}


// `p + i`, `i + p`, `p - i` or `p - q`, at `node`.
package Value pointerArithmetic(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Operands operands,
) {
    const operator = reading.node(node).operator;
    const isLeft = isPointer(reading, operands.left);
    const isRight = isPointer(reading, operands.right);
    if (isLeft && isRight && operator == Operator.subtract)
        return difference(reading, node, operands);
    const isMove = operator == Operator.add
        ? (isLeft && operands.right.isInteger)
            || (isRight && operands.left.isInteger)
        : operator == Operator.subtract && isLeft && operands.right.isInteger;
    if (!isMove)
        reading.notImplemented(
            node,
            "an operator on a value that is not an integer",
        );
    return isLeft
        ? moved(reading, node, operator, operands.left, operands.right)
        : moved(reading, node, operator, operands.right, operands.left);
}


// The pointer `pointer` after the `operator`, `add` or `subtract`, with
// `index`: it goes over that number of values.
package Value moved(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Operator operator,
    in Value pointer,
    in Value index,
) {
    // `@safe` code cannot go to memory that nothing says the size of.
    const isMoved = !index.isConstant || index.constant != 0;
    if (isMoved)
        reading.findings.safe = Finding.broken;
    const offset = byteOffset(
        reading,
        index,
        strideOf(reading, node, pointer.type),
    );
    writeArithmetic(
        reading,
        operator,
        Operands(pointer.asWord, offset),
        unplaced,
    );
    // `auto`: it gets the owner.
    auto result = reading.lastResult(pointer.type);
    result.points = pointer.points;
    return result;
}


// The size of what a pointer of the type `type` points to, as D counts it:
// one byte for `void`.
private ulong strideOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.layouts: layoutOf;

    return layoutOf(
        *reading.elaboration,
        reading.source,
        node,
        reading.elaboration.nextOf(type),
    ).size;
}


// The number of bytes of `index` values with `stride` bytes.
private Value byteOffset(Reading)(
    ref Reading reading,
    in Value index,
    in ulong stride,
) {
    const number = reading.settled(castTo(reading, index, BasicType.long_));
    if (number.isConstant)
        return Value.ofConstant(number.constant * stride, BasicType.ulong_);
    // Not `auto`, which is `const` here: a multiplication changes it.
    Value offset = number;
    if (stride != 1) {
        const size = Value.ofConstant(stride, BasicType.long_);
        const factors = Operands(number, size);
        writeArithmetic(reading, Operator.multiply, factors, unplaced);
        offset = reading.settled(reading.lastResult(Type(BasicType.long_)));
    }
    return offset.reinterpreted(Type(BasicType.ulong_));
}


// The slice `value` of the expression at `node` as one of `type`, a `void[]`:
// its length is a number of bytes.
package Value sliceOfBytes(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: lengthOf;

    const pointer = reading.elaboration
        .pointerTo(reading.elaboration.nextOf(value.type));
    const stride = strideOf(reading, node, pointer);
    if (stride == 1 && !value.isConstant)
        return value.reinterpreted(type);
    if (value.isText)
        reading.notImplemented(node, "a conversion of a string to `void[]`");
    // `auto`: it is the same slice with another length.
    auto result = reading.owned(value).reinterpreted(type);
    result.range = Range.of(BasicType.ulong_);
    const length = byteOffset(reading, lengthOf(reading, result), stride);
    reading.store(
        length,
        CodeWriter.placeAfter(result.place, arrayLengthOffset),
    );
    return result;
}


private Value difference(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Operands operands,
) {
    if (operands.left.type.unqualified != operands.right.type.unqualified
            || operands.areConstant)
        reading.notImplemented(node, "a difference of these pointers");
    reading.addComparison(
        node,
        canPointToText(*reading.elaboration, operands.left.type),
    );
    writeArithmetic(
        reading,
        Operator.subtract,
        Operands(operands.left.asWord, operands.right.asWord),
        unplaced,
    );
    const stride = strideOf(reading, node, operands.left.type);
    const type = Type(BasicType.long_);
    if (stride == 1)
        return reading.lastResult(type);
    if (stride == 0)
        reading.notImplemented(node, "a difference of these pointers");
    writeArithmetic(
        reading,
        Operator.divide,
        Operands(
            reading.settled(reading.lastResult(type)),
            Value.ofConstant(stride, BasicType.long_),
        ),
        unplaced,
    );
    return reading.lastResult(type);
}


// The value `value` as a condition: a pointer is true when it is not null, and
// a slice when it is not all zero. An integer is itself.
package Value asCondition(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    import snakebite.backends.bytecode.writer: Arithmetic, arithmeticHandler;
    import snakebite.native.value: TypeFacts;

    if (reading.isInvalid || value.isInteger)
        return value;
    if (value.isFloating) {
        // `auto`: it gets what D knows of the expression.
        auto truth = castTo(reading, value, BasicType.bool_);
        truth.assignment = value.assignment;
        return truth;
    }
    const isObject =
        reading.elaboration.kindOf(value.type) == TypeTable.Kind.class_;
    if (isPointerOrNull(reading, value) || isObject)
        return value.asWord;
    stopWithoutTruth(reading, value.type, node);
    if (value.isConstant)
        return value.asWord;
    // dmd can test the slice after it destroys the values.
    if (reading.hasTemporaries)
        reading.notImplemented(
            node,
            "a slice as a condition with values to destroy",
        );
    const slice = reading.placeOf(value);
    Value wordAt(in size_t offset) {
        return Value.ofPlace(
            CodeWriter.placeAfter(slice, offset),
            BasicType.ulong_,
        );
    }
    const truth = TypeFacts.Truth.ofArray;
    const words = Operands(wordAt(truth.offset), wordAt(truth.secondOffset));
    const isUnsigned = true;
    writeCombination(
        reading,
        arithmeticHandler(Arithmetic.bitOr, isUnsigned),
        words,
        unplaced,
    );
    // `auto`: it gets what D knows of the expression.
    auto result = reading.lastResult(Type(BasicType.ulong_));
    result.assignment = value.assignment;
    return result;
}


// Stops when the rules do not have a value of `type`, that of the expression at
// `node`, as a condition.
package void stopWithoutTruth(Reading)(
    ref Reading reading,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.syntax.representation: isNumberOrVoid;

    const values = reading.elaboration.valuesOf(type);
    const kind = reading.elaboration.kindOf(values);
    const hasTruth = values.basicOfValues.isNumberOrVoid
        || values.isAny(BasicType.null_) || kind == TypeTable.Kind.pointer
        || kind == TypeTable.Kind.dynamicArray
        || kind == TypeTable.Kind.class_;
    if (!hasTruth)
        reading.notImplemented(node, "a condition of this type");
}


// Whether a pointer of `type` can have the address of a text with no cast.
package bool canPointToText(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.strings: isCharacter;

    const target = elaboration.nextOf(type);
    return target.isAny(BasicType.void_) || target.isCharacter;
}


// Whether a cast of a pointer of the type `from`, or of `null`, to the pointer
// type `to` can be in `@safe` code: `isSafeCast` of dmd.
package bool isSafeCast(Reading)(
    ref Reading reading,
    in Type from,
    in Type to,
) {
    import snakebite.frontends.rules.layouts: hasPointers;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;
    import snakebite.frontends.syntax.representation: BasicType, Qualifiers;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (conversionOf(*elaboration, from, to) != Match.none)
        return true;
    const target = elaboration.nextOf(to);
    if (target.isAny(BasicType.void_))
        return true;
    const source = elaboration.nextOf(from);
    enum fixed = Qualifiers.const_ | Qualifiers.immutable_
        | Qualifiers.inout_;
    const isMutable = (target.qualifiers & fixed) == Qualifiers.none;
    const isOfVoid = source.isAny(BasicType.void_);
    // What the pointer points to can be a pointer, and the program could then
    // write an integer to it or read one from it.
    if (hasPointers(*elaboration, target)
            || (isMutable && (isOfVoid || hasPointers(*elaboration, source))))
        return false;
    // `void` has the size of one byte.
    const size = isOfVoid ? byte.sizeof : reading.factsOf(source).size;
    const qualified = elaboration.pointerTo(
        elaboration.qualified(target.unqualified, source.qualifiers),
    );
    return reading.factsOf(target).size <= size
        && conversionOf(*elaboration, qualified, to) != Match.none;
}
