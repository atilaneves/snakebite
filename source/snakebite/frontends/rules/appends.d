module snakebite.frontends.rules.appends;


private:


import snakebite.frontends.rules.assignments: targetOf;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.order: withOwnPlace;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    AssignParts, BasicType, Node;
import snakebite.language.call.druntimehook: dcharAppendHook, ObjectMember;


// `a ~= b` at `node`.
package Value appendAssignment(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const parts = reading.parts!AssignParts(node);
    const target = reading.node(parts.target);
    if (target.kind == Node.Kind.slice)
        reading.notImplemented(node, "an append to a slice of an array");
    const result = appended(reading, node);
    reading.addEffect;
    return reading.isInvalid ? Value.init : result;
}


private Value appended(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.entities: isNamedVariable;
    import snakebite.frontends.rules.order: canAssign;
    import snakebite.frontends.rules.value: Access;

    const parts = reading.parts!AssignParts(node);
    const start = reading.mark;
    // `auto`: it can get a place of its own.
    auto target = targetOf(reading, parts.target);
    if (reading.isInvalid)
        return Value.init;
    const hasTargetEffect = reading.canChangeSince(start.turn);
    const type = target.type;
    const kind = reading.elaboration.kindOf(type);
    if (kind != TypeTable.Kind.dynamicArray) {
        if (kind == TypeTable.Kind.basic)
            return reading.invalid;
        reading.notImplemented(node, "an append to this type");
    }
    // The type of the operand says which of the two dmd evaluates first.
    const settled = reading.settled(target);
    const targetCode = reading.codeSince(start);
    const isSeen = Reading.hasCode
        && (targetCode.hasCode || target.access != Access.direct
            && canAssign(reading, parts.value));
    const beforeOperand = reading.mark;
    // `auto`: it can get a place of its own.
    auto operand = operandOf(reading, parts.value, type);
    if (reading.isInvalid)
        return Value.init;
    target = settled;
    const isElement = operand._kind == Operand.Kind.element;
    // dmd puts the element in a variable that a `goto` can skip, and so an
    // array whose expression has an effect.
    if (isElement && (hasTargetEffect || (!operand._value.isConstant
            && !isNamedVariable(reading, parts.value))))
        reading.addOutsideVariable;
    if (isElement)
        operand._value = beforeGrowth(reading, operand._value, parts.value);
    if (isSeen) {
        operand._value = reading.settled(operand._value);
        const operandCode = reading.codeSince(beforeOperand);
        if (isElement)
            reading.exchange(targetCode.first, targetCode.end);
        target = withOwnPlace(reading, target);
        if (!isElement)
            reading.exchange(operandCode.first, operandCode.end);
    }
    final switch (operand._kind) with (Operand.Kind) {
        case array:
            addArray(reading, node, target, operand._value);
            return target;
        case element:
            addElement(reading, node, target, operand._value);
            return target;
        case character:
            addCharacter(reading, target, operand._value);
            return target;
        case none:
            return reading.invalid;
    }
}


// The element `value`, the expression at `node`, for use after the array has
// the place for it. dmd takes the value before that, as in `a ~= a.length`. For
// an expression with an address it takes the address, and a variable stays the
// variable.
private Value beforeGrowth(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: isVariable;
    import snakebite.frontends.rules.lifetimes: hasLifetime;

    if (!value.isShared || isVariable(reading, node))
        return value;
    return value.hasAddress || hasLifetime(reading, value.type)
        ? withOwnPlace(reading, value)
        : reading.owned(value);
}


// What an append adds to an array.
private struct Operand {
    private enum Kind {
        // Each element of another array.
        array,
        element,
        // A `dchar`, which can be more than one element of a string.
        character,
        // D does not permit it.
        none,
    }

    private Kind _kind;
    // After its conversion.
    private Value _value;
}


// Reads the expression at `written`, which an append adds to an array of the type
// `type`.
private Operand operandOf(Reading)(
    ref Reading reading,
    in NodeIndex written,
    in Type type,
) {
    import snakebite.frontends.rules.arrayliterals: literalAsOneOf;
    import snakebite.frontends.rules.expressions: anyOperand,
        implicitlyConverted;
    import snakebite.frontends.rules.mixins: unmixed;
    import snakebite.frontends.rules.reading: canConvert;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    const node = unmixed(reading, written);
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const element = elaboration.nextOf(type);
    if (reading.node(node).kind == Node.Kind.arrayLiteral) {
        const literal = literalAsOneOf(reading, node, [type, element]);
        if (reading.isInvalid)
            return Operand.init;
        if (literal.type == type)
            return Operand(Operand.Kind.array, literal);
        return literal.type == element
            ? Operand(Operand.Kind.element, literal)
            : literalByType(reading, node, literal, type);
    }
    const value = reading.readFolded(node, () => anyOperand(reading, node));
    if (reading.isInvalid)
        return Operand.init;
    Value as(in Type wanted) {
        return implicitlyConverted(reading, value, wanted, node);
    }
    const kind = elaboration.kindOf(value.type);
    if (kind == TypeTable.Kind.dynamicArray
            || kind == TypeTable.Kind.staticArray) {
        const from = elaboration.nextOf(value.type);
        // dmd also takes an array whose elements it can copy.
        const isOther = from.unqualified != element.unqualified;
        const isCopied = !(value.isText && isOther)
            && !from.isAny(BasicType.void_) && !element.isAny(BasicType.void_)
            && conversionOf(*elaboration, value.type, type) == Match.none
            && conversionOf(*elaboration, from, element) != Match.none
            && reading.factsOf(from).size == reading.factsOf(element).size;
        if (isCopied) {
            const own = kind == TypeTable.Kind.staticArray
                ? as(elaboration.arrayOf(from))
                : value;
            // A string constant is no value of a type with other elements.
            const slice = own.isText ? inFrame(reading, own) : own;
            return Operand(Operand.Kind.array, slice.reinterpreted(type));
        }
        if (canConvert(reading, value, type, node))
            return Operand(Operand.Kind.array, as(type));
    }
    if (canConvert(reading, value, element, node))
        return Operand(Operand.Kind.element, as(element));
    const isText = element.isBasic
        && (element.basic == BasicType.char_
            || element.basic == BasicType.wchar_);
    const dchar_ = Type(BasicType.dchar_);
    return isText && canConvert(reading, value, dchar_, node)
        ? Operand(Operand.Kind.character, as(dchar_))
        : Operand(Operand.Kind.none);
}


// `value`, a constant, in a place of the frame.
private Value inFrame(Reading)(ref Reading reading, in Value value) {
    const place = reading.temporary(value.type);
    reading.store(value, place);
    return Value.ofPlace(place, value.type);
}


// The code of the operand is there, and `target` gets its elements.
private void addArray(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value target,
    in Value operand,
) {
    import snakebite.frontends.rules.calls: callOfObject;

    const Value[2] arguments = [target, reading.settled(operand)];
    callOfObject(reading, node, ObjectMember._d_arrayappendT, arguments);
}


// As above, for one element. The code takes the value of a variable when the
// array has the place for it.
private void addElement(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value target,
    in Value operand,
) {
    import snakebite.frontends.rules.calls: callOfObject;
    import snakebite.frontends.rules.lifetimes: construct;

    const element = reading.settled(operand);
    const Value[2] arguments =
        [target, Value.ofConstant(/*constant*/ 1, BasicType.ulong_)];
    callOfObject(reading, node, ObjectMember._d_arrayappendcTX, arguments);
    if (!reading.isInvalid)
        construct(
            reading,
            element,
            lastElement(reading, target, element.type),
            reading.parts!AssignParts(node).value,
        );
}


// The place of the last element of `array`, a slice with elements of the type
// `type`.
private size_t lastElement(Reading)(
    ref Reading reading,
    in Value array,
    in Type type,
) {
    static if (!Reading.hasCode)
        return 0;
    else {
        import snakebite.backends.bytecode.vm: IndexBase;
        import snakebite.backends.bytecode.writer: CodeWriter;
        import snakebite.frontends.rules.entities: lengthOf;
        import snakebite.frontends.rules.operators: Operands, writeArithmetic;
        import snakebite.frontends.rules.reading: unplaced;
        import snakebite.frontends.syntax.representation: Operator;
        import snakebite.native.value: TypeFacts;

        const one = Value.ofConstant(/*constant*/ 1, BasicType.ulong_);
        writeArithmetic(
            reading,
            Operator.subtract,
            Operands(lengthOf(reading, array), one),
            unplaced,
        );
        const index =
            reading.settled(reading.lastResult(Type(BasicType.ulong_)));
        const address = reading.reserveTemporary(TypeFacts.pointer);
        reading.loadElementAddress(
            address,
            IndexBase.slice,
            reading.placeOf(array),
            reading.factsOf(type).size,
            reading.placeOf(index),
        );
        return CodeWriter.placeBehind(address);
    }
}


// Appends the `dchar` `character` to `target`, an array of `char` or `wchar`.
private void addCharacter(Reading)(
    ref Reading reading,
    in Value target,
    in Value character,
) {
    reading.findings.nogc = Finding.broken;
    static if (Reading.hasCode) {
        import snakebite.backends.bytecode.vm: Arg;
        import snakebite.native.value: TypeFacts;

        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        const element = elaboration.nextOf(target.type);
        const hook = dcharAppendHook(reading.factsOf(element).size);
        const value = reading.placeOf(reading.settled(character));
        const address = reading.reserveTemporary(TypeFacts.pointer);
        reading.loadAddress(address, target.place);
        // `auto`: it gets its items.
        auto arguments = elaboration.arguments(/*numArguments*/ 2);
        enum offset = 0;
        arguments[0] = Arg(address, offset, (void*).sizeof);
        arguments[1] = Arg(value, offset, dchar.sizeof);
        reading.callHook(elaboration.planOf(hook), arguments);
    }
}


// The array literal at `node` with the value `literal`, which has an element
// that does not convert to the one of the array `type`. dmd still takes it when
// the type of its elements converts, whatever their values are, and the size is
// the same.
private Operand literalByType(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value literal,
    in Type type,
) {
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;
    import snakebite.frontends.syntax.representation: isFloating;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const element = elaboration.nextOf(type);
    const from = elaboration.nextOf(literal.type);
    const converts = !from.isAny(BasicType.void_)
        && conversionOf(*elaboration, from, element) != Match.none;
    const areBasic = from.isBasic && element.isBasic;
    // A cast of a constant to the type of all the elements can make it fit.
    if (converts && areBasic && element.basic.isFloating)
        stopAtElements(reading, node);
    if (!converts
            || reading.factsOf(from).size != reading.factsOf(element).size)
        return Operand(Operand.Kind.none);
    if (!areBasic)
        stopAtElements(reading, node);
    return Operand(Operand.Kind.array, literal.reinterpreted(type));
}


private noreturn stopAtElements(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    reading.notImplemented(
        node,
        "an append of an array literal whose elements do not fit",
    );
}
