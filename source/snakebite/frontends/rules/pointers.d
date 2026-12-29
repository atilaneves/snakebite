module snakebite.frontends.rules.pointers;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.expressions: castTo;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.operators:
    Operands, operatorOnOther, writeArithmetic, writeCombination;
import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.reading: unplaced;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Operator;
import snakebite.native.value: arrayLengthOffset;
import std.typecons: nullable, Nullable;


package bool isPointer(Reading)(ref Reading reading, in Value value) {
    return (value.isUsable || value.isUnreachable)
        && reading.elaboration.kindOf(value.type) == TypeTable.Kind.pointer;
}


package bool isPointerOrNull(Reading)(ref Reading reading, in Value value) {
    return value.type.isAny(BasicType.null_) || isPointer(reading, value);
}


// Whether `value` is the address of something: a pointer, a reference to an
// object, or `null`.
package bool isAddress(Reading)(ref Reading reading, in Value value) {
    import snakebite.frontends.rules.typetable: isClassOrInterface;

    return isPointerOrNull(reading, value) || (value.isTypedOperand
        && reading.elaboration.kindOf(value.type).isClassOrInterface);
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
    if (!isMove && !canBeOperand(reading, operands))
        return reading.invalid;
    if (!isMove)
        reading.notImplemented(node, operatorOnOther);
    return isLeft
        ? moved(reading, node, operator, operands.left, operands.right)
        : moved(reading, node, operator, operands.right, operands.left);
}


// Whether D can have an arithmetic operator for the operands. It has none for
// arrays with an address and no `[]`, and a struct has one only when it
// declares it.
private bool canBeOperand(Reading)(ref Reading reading, in Operands operands) {
    import snakebite.frontends.rules.aggregates: demandFields;

    bool isOperand(in Value value) {
        const type = value.type;
        final switch (reading.elaboration.kindOf(type)) with (TypeTable.Kind) {
            case dynamicArray, staticArray:
                return !value.hasAddress;
            case associativeArray:
                return false;
            case struct_, union_:
                // It stops at a member that is not a field.
                demandFields(*reading.elaboration, type);
                return false;
            case basic, pointer, delegate_, enum_, class_, interface_,
                    functionLiteral, function_, parameter, placeholder:
                return true;
        }
    }

    // The other operand can be a struct that declares the operator.
    const isLeft = isOperand(operands.left);
    const isRight = isOperand(operands.right);
    return isLeft && isRight;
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
    if (pointer.isUnreachable || index.isUnreachable)
        return pointer.withoutStorage.reinterpreted(pointer.type);
    stopNext(reading, node, StoppedOperation.pointerArithmetic);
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
        reading.notImplemented(node, pointerDifference);
    const stride = strideOf(reading, node, operands.left.type);
    const type = Type(BasicType.long_);
    if (stride == 0)
        reading.notImplemented(node, pointerDifference);
    if (operands.isUnreachable)
        return Value.unreachable(type);
    reading.addComparison(
        node,
        canPointToText(*reading.elaboration, operands.left.type),
    );
    stopNext(reading, node, StoppedOperation.pointerArithmetic);
    writeArithmetic(
        reading,
        Operator.subtract,
        Operands(operands.left.asWord, operands.right.asWord),
        unplaced,
    );
    if (stride == 1)
        return reading.lastResult(type);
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


private enum pointerDifference = "a difference of these pointers";


// Whether D takes a value of `type`, which is neither an integer nor a pointer,
// as a condition. Null when the rules do not know it.
private Nullable!bool canBeCondition(Reading)(
    ref Reading reading,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: demandFields;
    import snakebite.frontends.rules.typeconversions: isArithmetic;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return type.basic.isArithmetic
                ? true.nullable
                : Nullable!bool.init;
        case enum_:
            return canBeCondition(reading, elaboration.valuesOf(type));
        case dynamicArray, associativeArray, pointer, delegate_, class_,
                interface_:
            return true.nullable;
        case staticArray:
            return false.nullable;
        case struct_, union_:
            // It stops at a member that can say what the condition is.
            demandFields(*elaboration, type);
            return false.nullable;
        case functionLiteral, function_, parameter, placeholder:
            return Nullable!bool.init;
    }
}


// Makes `value` a condition: an address is true when it is not null, and a slice
// when it is not all zero. An integer is itself. Almost each condition is an
// integer, so the change is in its place, with no copy.
package void makeCondition(Reading)(
    ref Reading reading,
    ref Value value,
    in NodeIndex node,
) {
    if (!reading.isInvalid && !value.isInteger
            && !value.type.isAny(BasicType.noreturn_))
        value = otherAsCondition(reading, value, node);
}


// The condition that `value` is, for a value that is no integer: see
// `makeCondition`. It is seldom one, and its code would only make that of each
// condition larger.
pragma(inline, false)
private Value otherAsCondition(Reading)(
    ref Reading reading,
    Value value,
    in NodeIndex node,
) {
    import snakebite.backends.bytecode.writer: Arithmetic, arithmeticHandler;
    import snakebite.frontends.rules.floating: isZeroInType;
    import snakebite.native.value: TypeFacts;

    if (reading.elaboration.kindOf(value.type).isAggregate)
        followConditionAlias(reading, value, node);
    if (reading.isInvalid)
        return Value.init;
    if (value.isInteger)
        return value;
    if (value.isFloating) {
        // dmd folds a condition in an expression with the number that it has
        // while it compiles. The one of a statement or of an `assert` has the
        // number after it is rounded.
        if (value.isConstant && isZeroInType(*reading.elaboration, value))
            reading.notImplemented(node, "a condition that rounds to zero");
        reading.unrounded = node;
        // `auto`: it gets what D knows of the expression.
        auto truth = castTo(reading, value, BasicType.bool_);
        truth.assignment = value.assignment;
        return truth;
    }
    if (isAddress(reading, value))
        return value.asWord;
    const allowed = canBeCondition(reading, value.type);
    if (!allowed.isNull && !allowed.get)
        return reading.invalid;
    if (allowed.isNull)
        reading.notImplemented(node, "a condition of this type");
    if (value.isUnreachable)
        return value.asWord;
    const values = reading.elaboration.valuesOf(value.type);
    if (reading.elaboration.kindOf(values) != TypeTable.Kind.dynamicArray)
        reading.notImplemented(node, "a condition of this type");
    if (value.isConstant)
        return value.asWord;
    // dmd can test the slice after it destroys the values.
    if (reading.hasTemporaries)
        reading.notImplemented(
            node,
            "a slice as a condition with values to destroy",
        );
    // The result of a call gets its place here, one time.
    const place = reading.placeOf(value);
    Value wordAt(in size_t offset) {
        return Value.ofPlace(
            CodeWriter.placeAfter(place, offset),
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


// D checks and reads the aliased field when it takes a struct as a condition.
private void followConditionAlias(Reading)(
    ref Reading reading,
    ref Value value,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: AliasUse, eachAliasThisField;
    import snakebite.frontends.rules.entities: fieldValue;
    import snakebite.frontends.rules.meanings: FieldIndex;

    eachAliasThisField(
        *reading.elaboration,
        value.type,
        AliasUse.conversion,
        (in Type type, in FieldIndex[] path) {
            value = fieldValue(reading, value, path[$ - 1], node);
            return !reading.isInvalid
                && reading.elaboration.kindOf(type).isAggregate;
        },
    );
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
