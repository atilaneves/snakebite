module snakebite.frontends.rules.arrayliterals;


private:


import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Owner, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Node, Qualifiers;
import std.typecons: nullable, Nullable;


// The value of the array literal at `node` as one of the array `type`, or null
// when `type` is no array.
package Nullable!Value literalOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.expressions:
        checkRunnable, implicitlyConverted;
    import snakebite.frontends.rules.lifetimes: addUnowned;
    import snakebite.frontends.rules.returns: IsConstructed, placeForNew;
    import std.range: walkLength;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const wanted = reading.takeWanted;
    if (elaboration.kindOf(type) == TypeTable.Kind.dynamicArray) {
        if (!elaboration.nextOf(type).unqualified.isAny(BasicType.void_)
                || reading.children(node).empty)
            return sliceLiteral(reading, node, type).nullable;
        // No element has this type: the slice gets it after the literal.
        const own = literalValue(reading, node);
        return implicitlyConverted(reading, own, type, node).nullable;
    }
    if (elaboration.kindOf(type) != TypeTable.Kind.staticArray)
        return Nullable!Value.init;
    if (reading.children(node).walkLength != elaboration.lengthOf(type))
        reading.notImplemented(
            node,
            "an array literal with another length than its static array",
        );
    checkRunnable(reading, Value.ofInitial(type), node);
    const element = elaboration.nextOf(type);
    const place = placeForNew(reading, wanted, type, IsConstructed.no);
    // `auto`: it gets the owner of what the elements refer to.
    auto result = Value.ofNew(place, type);
    result.points = writeElements(reading, node, element, place);
    if (reading.isInvalid)
        return Value.init.nullable;
    addUnowned(reading, result, node);
    return result.nullable;
}


// Writes the elements of the array literal at `node`, which get the type
// `element`, to `place` and what follows it. The result is the owner of what
// they refer to.
private Owner writeElements(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type element,
    in size_t place,
) {
    const start = reading.mark;
    // `auto`: the elements change it.
    auto conversions = ElementConversions.init;
    const points = writeEach(reading, node, element, place, conversions);
    if (reading.isInvalid || !conversions.isMixed)
        return points;
    // The type of all the elements is known only after the last one.
    reading.discardSince(start);
    conversions = ElementConversions(commonElement(reading, node));
    if (reading.isInvalid)
        return points;
    return writeEach(reading, node, element, place, conversions);
}


// As above, with `conversions` before the conversion to `element`.
private Owner writeEach(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type element,
    in size_t place,
    ref ElementConversions conversions,
) {
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.rules.expressions:
        anyOperand, converted;
    import snakebite.frontends.rules.lifetimes: constructPart;
    import snakebite.frontends.rules.reading: Wanted;
    import snakebite.frontends.rules.value: joined;

    const size = reading.factsOf(element).size;
    const isNumber = element.isNumber;
    // `auto`: each element can change it.
    auto points = Owner.other;
    bool hasLiteral;
    size_t offset;
    foreach (child; reading.children(node)) {
        const target = CodeWriter.placeAfter(place, offset);
        // `auto`: it gets the conversions.
        auto value = Value.init;
        if (!isNumber)
            reading.wanted = Wanted(Wanted.Taker.part, target);
        if (reading.node(child).kind == Node.Kind.arrayLiteral) {
            hasLiteral = true;
            value = converted(reading, child, element);
        } else {
            value =
                reading.readFolded(child, () => anyOperand(reading, child));
            value = conversions.applied(reading, value, child);
            const own =
                conversions.convertedTo(reading, value, element, child);
            if (own.isNull) {
                // The type of all the elements can make a constant fit.
                if (conversions.isKnown)
                    reading.invalid;
                conversions.isMixed = true;
                return points;
            }
            value = own.get;
        }
        if (reading.isInvalid)
            return points;
        constructPart(reading, value, target, child);
        points = points.joined(value.points);
        offset += size;
    }
    if (hasLiteral && !areOfOneInteger(reading, node))
        checkLiterals(reading, node, element);
    return points;
}


// Stops when D can refuse the array literals in the one at `node`, which each
// convert to `element`.
private void checkLiterals(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type element,
) {
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;
    import std.algorithm.searching: any;

    const common = commonElement(reading, node);
    // D gives `[]` the type of the others, and then it is no literal that
    // converts to another type.
    const hasEmpty = reading.children(node)
        .any!(child => reading.children(child).empty);
    if (!reading.isInvalid && hasEmpty
            && common != reading.elaboration.arrayOf(Type(BasicType.void_))
            && conversionOf(*reading.elaboration, common, element)
                == Match.none)
        reading.notImplemented(
            node,
            "`[]` in an array literal that D converts",
        );
}


// Whether all the elements of the array literals in the one at `node` are
// integer literals of one type, so that these literals have one type.
private bool areOfOneInteger(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    Nullable!BasicType known;
    foreach (literal; reading.children(node)) {
        if (reading.node(literal).kind != Node.Kind.arrayLiteral
                || reading.children(literal).empty)
            return false;
        foreach (child; reading.children(literal)) {
            const item = reading.node(child);
            if (item.kind != Node.Kind.integer)
                return false;
            if (!known.isNull && known.get != item.type)
                return false;
            known = item.type;
        }
    }
    return true;
}


// The conversions of the numbers of one array literal before the one to the
// type that the use of the literal needs. D converts each element to the type
// of a `?:` with the elements before it, and then to the type of a `?:` with
// all of them. So the -1 in `[4u, -1, 3L]` is 4294967295.
private struct ElementConversions {
    // The type of all the elements when they have more than one type.
    private Nullable!Type _common;
    // The type of the elements that `applied` got.
    private Nullable!Type _merged;
    // Whether `applied` got elements of more than one type.
    private bool isMixed;
    // Whether `applied` changed the type of the last element.
    private bool _isCast;

    private this(in Type common) @safe @nogc nothrow pure {
        _common = common;
    }

    // Whether the type of all the elements is known.
    private bool isKnown() const @safe @nogc nothrow pure {
        return !_common.isNull;
    }

    // `value`, the next element at `node`, after these conversions.
    private Value applied(Reading)(
        ref Reading reading,
        in Value value,
        in NodeIndex node,
    ) {
        import snakebite.frontends.rules.expressions:
            castTo, implicitlyConverted;

        _isCast = false;
        if (reading.isInvalid)
            return value;
        // Not `auto`, which is `const` here: it gets the conversions.
        Value result = value;
        if (_merged.isNull || _merged.get == value.type)
            _merged = value.type;
        else {
            isMixed = true;
            _merged = mergedType(reading, _merged.get, value, node);
            _isCast = _merged.get.basic != value.basic;
            result = castTo(reading, value, _merged.get.basic);
        }
        if (_common.isNull || !_common.get.isNumber
                || _common.get.basicOfValues == result.basic)
            return result;
        result = _isCast
            ? castTo(reading, result, _common.get.basic)
            : implicitlyConverted(reading, result, _common.get, node);
        _isCast = true;
        return result;
    }

    // `value`, which `applied` gave for the element at `node`, as one of the
    // type `element`, or null when it does not convert to it.
    private Nullable!Value convertedTo(Reading)(
        ref Reading reading,
        in Value value,
        in Type element,
        in NodeIndex node,
    ) {
        import snakebite.frontends.rules.expressions:
            castTo, implicitlyConverted;
        import snakebite.frontends.rules.reading: canConvert;
        import snakebite.frontends.syntax.representation: isFloating;

        if (reading.isInvalid || value.type == element)
            return Nullable!Value(value);
        // D looks at the value of a constant, but not of a cast of one.
        if (_isCast && value.isInteger && element.isBasic
                && element.basic.isFloating) {
            // `auto`: it gets the qualifiers.
            auto number = castTo(reading, value, element.basic);
            number.type = element;
            return number.nullable;
        }
        return value.isNumber && !canConvert(reading, value, element, node)
            ? Nullable!Value.init
            : implicitlyConverted(reading, value, element, node).nullable;
    }
}


// The type of a `?:` with a value of the type `before` and `value`, which has
// another type.
private Type mergedType(Reading)(
    ref Reading reading,
    in Type before,
    in Value value,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.conditions: choiceType;
    import snakebite.frontends.rules.types: commonType;

    if (!before.isNumber || !value.isNumber)
        reading.notImplemented(
            node,
            "an array literal with elements of two types",
        );
    const known = Value.ofPlace(/*place*/ 0, before);
    return known.isInteger && value.isInteger
        ? choiceType(reading, known, value, node)
        : Type(commonType(known.basic, value.basic));
}


// The value of the array literal at `node`, whose use does not say its type.
package Value literalValue(Reading)(ref Reading reading, in NodeIndex node) {
    // `auto`: the reading can lose it.
    auto isOnStack = reading.isLiteralOnStack;
    const element = commonElement(reading, node);
    if (reading.isInvalid)
        return Value.init;
    reading.isLiteralOnStack = isOnStack;
    return sliceLiteral(reading, node, reading.elaboration.arrayOf(element));
}


// The array literal at `node` as a slice of the type `type`.
private Value sliceLiteral(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.rules.calls: callOfObject;
    import snakebite.frontends.rules.expressions: checkRunnable;
    import snakebite.frontends.rules.lifetimes: hasLifetime;
    import snakebite.language.call.druntimehook: ObjectMember;
    import snakebite.language.layout.arraystorage: ArrayStorage, arrayStorage;
    import snakebite.native.value:
        arrayLengthOffset, arrayPointerOffset, TypeFacts;
    import std.range: walkLength;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const isOnStack = reading.isLiteralOnStack;
    reading.isLiteralOnStack = false;
    const numElements = reading.children(node).walkLength;
    const element = elaboration.nextOf(type);
    if (numElements != 0)
        checkRunnable(reading, Value.ofInitial(type), node);
    final switch (arrayStorage(numElements, isOnStack)) with (ArrayStorage) {
        case empty:
            return Value.ofInitial(type);
        case temporary: {
            import snakebite.frontends.rules.arrays: innerSlice;
            import snakebite.frontends.rules.value: Addressable;

            if (hasLifetime(reading, element))
                reading.notImplemented(
                    node,
                    "an array literal of such elements in a comparison",
                );
            const array = elaboration.staticArrayOf(element, numElements);
            // `auto`: it gets an address.
            auto elements = literalOf(reading, node, array).get;
            if (reading.isInvalid)
                return Value.init;
            elements.addressable = Addressable.yes;
            return innerSlice(reading, elements, node).reinterpreted(type);
        }
        case lowering:
            break;
    }
    const Type[1] types = [element.unqualified];
    const Value[1] arguments =
        [Value.ofConstant(numElements, BasicType.ulong_)];
    const memory = callOfObject(
        reading,
        node,
        ObjectMember._d_arrayliteralTX,
        types,
        arguments,
    );
    if (reading.isInvalid)
        return Value.init;
    reading.findings.isNogc = false;
    const place = reading.temporary(type);
    reading.loadWord(place + arrayLengthOffset, numElements);
    const pointer = place + arrayPointerOffset;
    const settled = reading.settled(memory);
    reading.copyValue(pointer, settled.place, TypeFacts.pointer.size);
    const points = writeElements(
        reading,
        node,
        element,
        CodeWriter.placeBehind(pointer),
    );
    if (reading.isInvalid)
        return Value.init;
    // `auto`: it gets the owner of what the elements refer to.
    auto result = Value.ofPlace(place, type);
    result.points = points;
    return result.withLength(numElements);
}


// The type that D gives the elements of the array literal at `node`: the one of
// a `?:` with all of them. The elements get no code.
private Type commonElement(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.expressions: anyOperand;

    Nullable!Type known;
    bool hasEmpty;
    foreach (child; reading.children(node)) {
        // `[]` takes the type of the other elements.
        if (reading.node(child).kind == Node.Kind.arrayLiteral
                && reading.children(child).empty) {
            hasEmpty = true;
            continue;
        }
        const start = reading.mark;
        const value = anyOperand(reading, child);
        reading.discardSince(start);
        if (reading.isInvalid)
            return Type.init;
        if (known.isNull) {
            known = value.type;
            continue;
        }
        if (known.get != value.type)
            known = mergedType(reading, known.get, value, child);
    }
    if (!known.isNull)
        return known.get;
    const none = Type(BasicType.void_);
    return hasEmpty ? reading.elaboration.arrayOf(none) : none;
}


// Whether an element of the array literal at `node` has a side effect. The
// elements get no code.
package bool hasEffects(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.expressions: anyOperand;

    foreach (child; reading.children(node)) {
        // The memory of a literal is not an effect.
        if (reading.node(child).kind == Node.Kind.arrayLiteral) {
            if (hasEffects(reading, child))
                return true;
            continue;
        }
        const start = reading.mark;
        anyOperand(reading, child);
        const hasEffect = reading.hasEffectSince(start);
        reading.discardSince(start);
        if (hasEffect)
            return true;
    }
    return false;
}


// Whether D converts the array literal at `node` to `type`: each element
// converts to the one of `type`. The literal gets no code.
package bool canBeLiteral(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.expressions: anyOperand;
    import snakebite.frontends.rules.reading: canConvert;
    import std.range: walkLength;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const kind = elaboration.kindOf(type);
    const isStatic = kind == TypeTable.Kind.staticArray;
    if (!isStatic && kind != TypeTable.Kind.dynamicArray)
        return false;
    if (isStatic && reading.children(node).walkLength
            != elaboration.lengthOf(type))
        return false;
    const element = elaboration.nextOf(type);
    if (!isStatic && element.unqualified.isAny(BasicType.void_))
        return true;
    foreach (child; reading.children(node)) {
        if (reading.node(child).kind == Node.Kind.arrayLiteral) {
            if (!canBeLiteral(reading, child, element))
                return false;
            continue;
        }
        const start = reading.mark;
        const value = anyOperand(reading, child);
        reading.discardSince(start);
        if (reading.isInvalid || !canConvert(reading, value, element, child))
            return false;
    }
    return true;
}
