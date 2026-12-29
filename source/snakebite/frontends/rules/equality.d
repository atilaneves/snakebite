module snakebite.frontends.rules.equality;


private:


import snakebite.backends.bytecode.guarded: Guard;
import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.aggregates: Aggregate, demandFields;
import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.operators: isIdentity, Operands;
import snakebite.frontends.rules.order: canAssign;
import snakebite.frontends.rules.typeconversions: withNoQualifiers;
import snakebite.frontends.rules.types: factsOf;
import snakebite.frontends.rules.typetable:
    isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, isFloating, Operator;
import snakebite.language.operators.equality: EqualityPlan;
import std.typecons: Nullable;


// The value of the comparison at `node` of `operands`, which are arrays or
// structs.
package Value comparisonOfOthers(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Operands operands,
) {
    const operator = reading.node(node).operator;
    const isIdentity = operator.isIdentity;
    const isOrder = !isIdentity && operator != Operator.equal
        && operator != Operator.notEqual;
    static if (!Reading.hasCode) {
        import snakebite.frontends.rules.operators: typedOnly;

        // A constant has a value that an answer can need.
        const areConstant = operands.left.isConstant
            && operands.right.isConstant;
        if (!areConstant && canCompare(reading, operands, isOrder))
            return typedOnly(reading, Type(BasicType.bool_));
    }
    if (isOrder)
        reading.notImplemented(node, "an order of values that are no numbers");
    if (!isIdentity && operands.left.isText && operands.right.isText
            && operands.left.type == operands.right.type) {
        // dmd folds the comparison.
        const isEqual = operands.left.text == operands.right.text;
        return Value.ofConstant(
            isEqual == (operator == Operator.equal),
            BasicType.bool_,
        );
    }
    const same = sameTypes(reading, node, operands, isIdentity);
    if (reading.isInvalid)
        return Value.init;
    if (same.isUnreachable)
        return Value.unreachable(Type(BasicType.bool_));
    const isKnown = same.left.isConstant || same.right.isConstant;
    const type = same.left.type;
    if (!isKnown && comparesAddresses(*reading.elaboration, type, isIdentity))
        reading.addComparison(node, /*isOfText*/ true);
    // dmd reads the value of an empty struct only for an operand with an
    // effect.
    const isTrivial = !canAssign(reading, node);
    if (Reading.hasCode && hasPointer(*reading.elaboration, same.left.type))
        reading.guardNext(Guard.Kind.valuesWithPointers);
    const place = isIdentity
        ? valuesEqual(reading, same, isTrivial, Nullable!Type(same.left.type))
        : partsEqual(reading, node, same, isTrivial);
    if (operator == Operator.notEqual || operator == Operator.notIdentical)
        reading.reduceToNot(place, bool.sizeof);
    return Value.ofPlace(place, BasicType.bool_);
}


// Whether a comparison of two values of `type`, with `is` or `==`, can compare
// addresses. A `==` of arrays compares only the elements.
private bool comparesAddresses(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in bool isIdentity,
) {
    import snakebite.frontends.rules.layouts: hasPointers;

    const isWhole = isIdentity || elaboration.kindOf(type).isAggregate;
    const compared = isWhole ? type : elaboration.nextOf(type);
    return hasPointers(elaboration, compared);
}


// Whether a value of `type`, with all that it refers to, can have a pointer.
private bool hasPointer(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import std.algorithm.searching: any;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic, functionLiteral, function_, parameter, placeholder:
            return false;
        case pointer, delegate_, class_, interface_:
            return true;
        case dynamicArray, associativeArray: {
            const element = elaboration.nextOf(type);
            // A struct can have a slice of itself.
            return elaboration.kindOf(element).isAggregate
                || hasPointer(elaboration, element);
        }
        case staticArray:
            return hasPointer(elaboration, elaboration.nextOf(type));
        case enum_:
            return hasPointer(elaboration, elaboration.valuesOf(type));
        case struct_, union_:
            return demandFields(elaboration, type).indices
                .any!(index => hasPointer(
                    elaboration,
                    elaboration.field(index).type,
                ));
    }
}


// Whether D compares the operands with no code of the program: both are arrays
// of numbers or characters, or enums of such arrays or of floating point
// numbers. False when the rules do not know it.
private bool canCompare(Reading)(
    ref Reading reading,
    in Operands operands,
    in bool isOrder,
) {
    import snakebite.frontends.rules.typeconversions: isArithmetic;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const left = withNoQualifiers(
        *elaboration,
        elaboration.valuesOf(operands.left.type),
    );
    const right = withNoQualifiers(
        *elaboration,
        elaboration.valuesOf(operands.right.type),
    );
    if (left != right)
        return false;

    bool isNumber(in Type type) {
        return type.isBasic && type.basic.isArithmetic;
    }

    final switch (elaboration.kindOf(left)) with (TypeTable.Kind) {
        case basic:
            return isNumber(left);
        case dynamicArray:
            return isNumber(elaboration.nextOf(left));
        case associativeArray:
            return !isOrder && isNumber(elaboration.nextOf(left))
                && isNumber(elaboration.keyOf(left));
        case pointer, staticArray, enum_, struct_, union_, class_, interface_,
                functionLiteral, function_, delegate_, parameter, placeholder:
            return false;
    }
}


// The operands with one type, but for the qualifiers.
private Operands sameTypes(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Operands operands,
    in bool isIdentity,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const left = operands.left;
    const right = operands.right;
    const leftKind = elaboration.kindOf(left.type);
    const rightKind = elaboration.kindOf(right.type);
    if (leftKind == TypeTable.Kind.dynamicArray
            && right.type.isAny(BasicType.null_))
        return Operands(left, Value.ofInitial(left.type));
    if (rightKind == TypeTable.Kind.dynamicArray
            && left.type.isAny(BasicType.null_))
        return Operands(Value.ofInitial(right.type), right);

    // An array can be compared with a slice.
    const isMixed = (leftKind == TypeTable.Kind.staticArray
            && rightKind == TypeTable.Kind.dynamicArray)
        || (leftKind == TypeTable.Kind.dynamicArray
            && rightKind == TypeTable.Kind.staticArray);
    if (isMixed) {
        const slices = sliced(reading, node, operands);
        return sameTypes(reading, node, slices, isIdentity);
    }
    const isSame = withNoQualifiers(*elaboration, left.type)
        == withNoQualifiers(*elaboration, right.type);
    // `is` compares where two static arrays are.
    if (isSame && isIdentity && leftKind == TypeTable.Kind.staticArray)
        return sliced(reading, node, operands);
    const isKnown = leftKind == TypeTable.Kind.dynamicArray
        || leftKind == TypeTable.Kind.staticArray || leftKind.isAggregate;
    if (!isSame || !isKnown)
        reading.notImplemented(node, "a comparison of these two types");
    return operands;
}


// The operands with a slice in the place of each static array.
private Operands sliced(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Operands operands,
) {
    import snakebite.frontends.rules.entities: sliceOfArray;

    Value slice(in Value value) {
        const isArray = reading.elaboration.kindOf(value.type)
            == TypeTable.Kind.staticArray;
        return isArray ? sliceOfArray(reading, value, node) : value;
    }
    return Operands(slice(operands.left), slice(operands.right));
}


// Compares the bytes of the operands. `isTrivial` says that neither has an
// effect. dmd has another rule for the `is` of two values of `identityType`
// while it compiles. The result is the place of a `bool`.
private size_t valuesEqual(Reading)(
    ref Reading reading,
    in Operands operands,
    in bool isTrivial,
    in Nullable!Type identityType = Nullable!Type.init,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const type = operands.left.type;
    const isStruct = elaboration.kindOf(type).isAggregate;
    const isEmptyStruct = isStruct
        && demandFields(*elaboration, type).isEmpty;
    const plan = EqualityPlan.ofValues(
        reading.factsOf(type).size,
        isEmptyStruct,
        isTrivial,
    );
    // dmd compares the two words of a slice with an instruction.
    if (isStruct && plan.kind != EqualityPlan.Kind.equal)
        reading.addHidden;
    return equalAs(reading, plan, operands, identityType);
}


// Compares the operands as `plan` says. The result is the place of a `bool`.
// `identityType` is as for `valuesEqual`.
private size_t equalAs(Reading)(
    ref Reading reading,
    in EqualityPlan plan,
    in Operands operands,
    in Nullable!Type identityType = Nullable!Type.init,
) {
    size_t compared(in size_t left, in size_t right) {
        reading.compareValues(plan, left, right, /*isNegated*/ false);
        return left;
    }
    final switch (plan.kind) with (EqualityPlan.Kind) {
        case equal, different: {
            const place = reading.temporary(BasicType.bool_);
            return compared(place, place);
        }
        case bytes, elements: {
            // The instruction writes the result to the left operand.
            const left = reading.owned(operands.left).place;
            const right = reading.placeOf(operands.right);
            const start = reading.position;
            compared(left, right);
            if (!identityType.isNull)
                reading.guardIdentity(
                    start,
                    left,
                    right,
                    identityType.get.number,
                );
            return left;
        }
    }
}


// Compares the operands as `==` does. `isTrivial` is as for `valuesEqual`. The
// result is the place of a `bool`.
private size_t partsEqual(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Operands operands,
    in bool isTrivial,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const type = operands.left.type;
    const kind = elaboration.kindOf(type);
    if (kind.isAggregate)
        return needsParts(*elaboration, type)
            ? fieldsEqual(reading, node, operands)
            : valuesEqual(reading, operands, isTrivial);
    const element = elaboration.nextOf(type);
    if (!isMemory(*elaboration, element))
        reading.notImplemented(node, "a comparison of these elements");
    const size = reading.factsOf(type).size;
    const plan = kind == TypeTable.Kind.dynamicArray
        ? EqualityPlan.ofSlices(reading.strideOf(element))
        : EqualityPlan.ofArrays(size, size);
    reading.addHidden;
    return equalAs(reading, plan, operands);
}


// Whether dmd compares arrays with elements of `type` as bytes, and not with a
// function of druntime.
private bool isMemory(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.layouts: innermost;
    import std.algorithm.searching: all;

    const inner = innermost(elaboration.types, type);
    final switch (elaboration.kindOf(inner)) with (TypeTable.Kind) {
        case basic:
            return !inner.basic.isFloating;
        case pointer:
            return true;
        case struct_, union_:
            return demandFields(elaboration, inner).indices.all!(
                index => isMemory(elaboration, elaboration.field(index).type)
            );
        case enum_:
            return isMemory(elaboration, elaboration.nextOf(inner));
        case dynamicArray, staticArray, associativeArray, class_, interface_,
                functionLiteral, function_, delegate_, parameter, placeholder:
            return false;
    }
}


// Whether dmd compares two values of the aggregate `type` field by field, and
// not as bytes.
package bool needsParts(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const aggregate = demandFields(elaboration, type);
    if (elaboration.kindOf(type) == TypeTable.Kind.union_
            && aggregate.numFields != 1)
        return false;
    foreach (index; aggregate.indices)
        if (!isOneValue(elaboration, elaboration.field(index).type))
            return true;
    return false;
}


// Whether two values of the field type `type` are equal exactly when their
// bytes are, as dmd sees it (`needOpEquals` in `clone.d`).
private bool isOneValue(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return !type.basic.isFloating;
        case pointer, functionLiteral, function_, delegate_, parameter,
                placeholder:
            return true;
        case dynamicArray, associativeArray, class_, interface_:
            return false;
        case staticArray, enum_:
            return isOneValue(elaboration, elaboration.nextOf(type));
        case struct_, union_:
            return !needsParts(elaboration, type);
    }
}


// Compares two fields with no parts. The result is as for `valuesEqual`.
private size_t numbersEqual(Reading)(
    ref Reading reading,
    in Operands fields,
    in bool isTrivial,
) {
    import snakebite.frontends.rules.floating: floatingComparison;

    // `0.0` is equal to `-0.0`, and a NaN is not equal to itself.
    return fields.left.isFloating
        ? reading.placeOf(floatingComparison(reading, Operator.equal, fields))
        : valuesEqual(reading, fields, isTrivial);
}


// Compares two fields. The result is as for `valuesEqual`.
private size_t fieldEqual(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Operands fields,
) {
    const isTrivial = true;
    const kind = reading.elaboration.kindOf(fields.left.type);
    final switch (kind) with (TypeTable.Kind) {
        case basic, pointer, enum_, functionLiteral, function_, delegate_,
                parameter, placeholder:
            return numbersEqual(reading, fields, isTrivial);
        case dynamicArray, staticArray, struct_, union_:
            return partsEqual(reading, node, fields, isTrivial);
        case associativeArray:
            reading.notImplemented(
                node,
                "a comparison of two associative arrays",
            );
        case class_, interface_:
            reading.notImplemented(node, "a comparison of two objects");
    }
}


// Compares each field, up to the first two that are not equal. The result is
// the place of a `bool`.
private size_t fieldsEqual(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Operands operands,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const type = operands.left.type;
    const left = reading.placeOf(operands.left);
    const right = reading.placeOf(operands.right);
    const result = reading.reserveVariable(BasicType.bool_.factsOf);
    CodeWriter.PendingJumps end;
    foreach (index; demandFields(*elaboration, type).indices) {
        const field = elaboration.field(index);
        Value fieldAt(in size_t place) {
            return Value.ofStorage(
                CodeWriter.placeAfter(place, cast(size_t) field.offset),
                field.type,
            );
        }
        const each = Operands(fieldAt(left), fieldAt(right));
        const place = fieldEqual(reading, node, each);
        reading.copyValue(result, place, bool.sizeof);
        const isEqual = true;
        reading.addPending(end, reading.branch(!isEqual, result, bool.sizeof));
    }
    reading.resolveHere(end);
    return result;
}
