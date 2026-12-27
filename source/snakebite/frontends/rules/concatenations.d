module snakebite.frontends.rules.concatenations;


// `a ~ b`. The operands of all the operators of `a ~ b ~ c` go to one call of a
// template of druntime.
private:


import snakebite.frontends.rules.expressions: implicitlyConverted, valueOperand;
import snakebite.frontends.rules.mixins: unmixed;
import snakebite.frontends.rules.reading: FixedSlice;
import snakebite.frontends.rules.typetable:
    isAggregate, isArray, Type, TypeTable;
import snakebite.frontends.rules.value: Addressable, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, DotParts, IndexParts, LeftChain, Node, OperandParts, Operator,
    Qualifiers, SliceParts;
import std.typecons: nullable, Nullable;


private enum ofConstant = "a `~` of an array that D can know";


// What is on the left of a `~`.
private struct Left {
    // Null when it is the result of a `~` that has no code yet: the arguments
    // of the innermost call are then its operands.
    private Nullable!Value _value;
    private Type _type;
    // Whether D knows the elements of each operand: see `isFixed`.
    private bool _isFixed;
}


// What D makes of the operands of a `~`.
private struct Joining {
    // The type of the result.
    private Type _type;
    // The types that the operands convert to.
    private Type _left;
    private Type _right;
    // Whether one of the operands is an element of the result.
    private bool _hasElement;
}


private enum Side {
    left,
    right,
}


// The value of the operators `~` that are at the front of `chain`, one after
// the other. The range goes past them. `first` is the operand on the left of
// the first one, or null when nothing read it.
package Value concatenated(Reading)(
    ref Reading reading,
    ref LeftChain chain,
    in Nullable!Value first,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const firstCalled = elaboration.callArguments.length;
    const truncated = elaboration.startCallArguments;
    // `auto`: each operator is on the left of the next one.
    auto left = first.isNull
        ? Nullable!Left.init
        : Nullable!Left(Left(first, first.get.type));
    // `auto`: it goes to the last one.
    auto node = NodeIndex.init;
    do {
        node = chain.front;
        chain.popFront;
        left = afterOperator(reading, node, left, firstCalled);
    } while (!reading.isInvalid && !chain.empty
        && reading.node(chain.front).operator == Operator.concatenate);
    if (reading.isInvalid)
        return Value.init;
    if (!left.get._value.isNull)
        return left.get._value.get;
    const type = left.get._type;
    const value = druntimeCall(reading, node, type, firstCalled);
    if (left.get._isFixed && isCharacter(elaboration.nextOf(type)))
        reading.fixedSlice = FixedSlice.ofJoined(node);
    return value;
}


// The value of the call that joins the arguments of the innermost call from
// `firstCalled` on to an array of the type `type`.
private Value druntimeCall(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
    in uint firstCalled,
) {
    import snakebite.frontends.rules.aggregates: hasDisabledPostblit;
    import snakebite.frontends.rules.calls: callOfObject;
    import snakebite.frontends.rules.functions: Finding;
    import snakebite.frontends.rules.lifetimes: hasLifetime;
    import snakebite.language.call.druntimehook: ObjectMember;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const element = elaboration.nextOf(type);
    if (hasDisabledPostblit(*elaboration, element))
        return reading.invalid;
    if (hasLifetime(reading, element))
        foreach (argument; elaboration.callArgumentsFrom(firstCalled))
            if (argument.value.type.unqualified == element.unqualified
                    && !argument.value.hasAddress)
                reading.notImplemented(
                    argument.node,
                    "a `~` of a new value that the program destroys",
                );
    const Type[1] types = [type];
    const value = callOfObject(
        reading,
        node,
        ObjectMember._d_arraycatnTX,
        types,
        firstCalled,
    );
    reading.findings.nogc = Finding.broken;
    return value;
}


// What is on the left of the next `~` after the one at `node`. Reads the right
// operand of that one, and the left one when `before` is null. The operands of
// the result become arguments of the innermost call, which has its own from
// `firstCalled` on.
private Left afterOperator(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Nullable!Left before,
    in uint firstCalled,
) {
    const parts = reading.parts!OperandParts(node);
    const leftNode = unmixed(reading, parts.left);
    const rightNode = unmixed(reading, parts.right);
    if (reading.isInvalid)
        return Left.init;
    const isLeftLiteral = before.isNull && isLiteral(reading, leftNode);
    const isRightLiteral = isLiteral(reading, rightNode);
    // dmd takes the operands of such a `~` for those of this one.
    if (rightNode != parts.right && reading.node(rightNode).kind
            == Node.Kind.binary
            && reading.node(rightNode).operator == Operator.concatenate)
        reading.notImplemented(node, "a `~` before a mixin with a `~`");
    if (isLeftLiteral && isRightLiteral)
        reading.notImplemented(node, "a `~` of two array literals");

    void checkBesideLiteral(in Value value) {
        // dmd makes one literal of these two, which can still get another type.
        if (value.isText || value.isConstant)
            reading.notImplemented(node, "a `~` of a literal and a constant");
    }

    // Not `auto`, which is `const` here: it gets the operand.
    Left left = before.get(Left.init);
    if (before.isNull && !isLeftLiteral) {
        const value = operandAt(reading, leftNode);
        checkKnown(reading, value, leftNode);
        const isKnown = isFixed(reading, value, leftNode);
        left = Left(Nullable!Value(value), value.type, isKnown);
    }
    if (reading.isInvalid)
        return Left.init;
    if (!isLeftLiteral) {
        checkOperand(reading, left._type, leftNode);
        hold(reading, left, leftNode, rightNode, firstCalled);
    }

    const beforeRight = reading.mark;
    // `auto`: the literal can be on the left.
    auto right = isRightLiteral
        ? Value.init
        : reading.settled(operandAt(reading, rightNode));
    if (!reading.isInvalid && !isRightLiteral) {
        checkKnown(reading, right, rightNode);
        checkOperand(reading, right.type, rightNode);
    }
    if (reading.isInvalid)
        return Left.init;
    const areFixed = left._isFixed && !isRightLiteral
        && isFixed(reading, right, rightNode);
    // `auto`: a literal on the right adds to it.
    auto rightCode = reading.codeSince(beforeRight);
    // `auto`: a literal gives it.
    auto joining = Joining.init;
    if (isLeftLiteral) {
        checkBesideLiteral(right);
        const value = literalFor(
            reading,
            leftNode,
            right.type,
            Side.left,
            joining,
        );
        left = Left(Nullable!Value(value), value.type);
    } else if (isRightLiteral) {
        checkBesideLiteral(left._value.get(Value.init));
        right = literalFor(
            reading,
            rightNode,
            left._type,
            Side.right,
            joining,
        );
        rightCode = reading.codeSince(beforeRight);
    } else
        joining = joiningOf(reading, node, left, right);
    if (reading.isInvalid)
        return Left.init;

    const text = constantOf(reading, node, left, right, joining);
    if (!text.isNull)
        return Left(text, text.get.type, /*_isFixed*/ true);
    addLeft(reading, node, left, joining, firstCalled);
    // The left operand runs first, but some of its code comes after the code of
    // the right one: the type of that one decides what it is.
    if (rightCode.hasCode && !reading.isInvalid
            && reading.codeSince(beforeRight).end != rightCode.end)
        reading.exchange(rightCode.first, rightCode.end);
    if (reading.isInvalid)
        return Left.init;
    const converted =
        implicitlyConverted(reading, right, joining._right, rightNode);
    if (reading.isInvalid)
        return Left.init;
    addOperand(reading, asOperand(right, converted), rightNode);
    return Left(Nullable!Value.init, joining._type, areFixed);
}


// Whether D knows the elements of `value`, the operand at `node`: it is a
// constant, or a slice that cannot change.
private bool isFixed(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    if (value.isConstant || value.isText)
        return true;
    // Not `auto`, which is `const` here: it goes to what the slices are of.
    NodeIndex base = node;
    while (reading.node(base).kind == Node.Kind.slice)
        base = reading.parts!SliceParts(base).base;
    return !reading.fixedSlice.node.isNone && reading.fixedSlice.node == base;
}


// Stops when `value`, the operand at `node`, is an array that D can know, and
// that is no string. dmd makes an array literal of such an array and an element
// (`Cat` of `constfold.d`), also when the element is a variable. A literal has
// the types that its elements can convert to, so the type of the next `~`
// depends on each of them. No rule here has the elements of such a literal.
private void checkKnown(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: withoutCasts;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const kind = elaboration.kindOf(value.type);
    const isSlice = kind == TypeTable.Kind.dynamicArray;
    // `null` has rules of its own.
    const isNull = isSlice && value.isConstant && !value.isText;
    if (reading.isInvalid || value.isShared || isNull || !kind.isArray)
        return;
    const isString = value.isText && isSlice
        && isCharacter(elaboration.nextOf(value.type));
    const isKnown = value.isText || value.isConstant;
    // A cast of an array literal of characters makes no string of it.
    const isOfLiteral = isLiteral(reading, withoutCasts(reading, node));
    if (isOfLiteral
            || (!isString && (isKnown || !isMadeAtRunTime(reading, node))))
        reading.notImplemented(node, ofConstant);
}


// Whether D cannot know the array that the expression at `node` gives, whose
// value is no constant and no variable. D knows only what a literal in the
// source, a `?:` or a type gives (`expandVar` in `optimize.d`): it does not
// look at the value of a variable, also when the variable cannot change.
private bool isMadeAtRunTime(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.entities: withoutCasts;

    const array = withoutCasts(reading, node);
    // Not `auto`, which is `const` here: it goes to what has the elements.
    NodeIndex base = array;
    while (true) {
        const item = reading.node(base);
        if (item.kind == Node.Kind.dot)
            base = unmixed(reading, reading.parts!DotParts(base).base);
        else if (item.kind == Node.Kind.index)
            base = unmixed(reading, reading.parts!IndexParts(base).base);
        else
            break;
    }
    const item = reading.node(base);
    // A call can be a literal of a struct, whose fields D knows.
    const isResult = base == array && (item.kind == Node.Kind.call
        || item.kind == Node.Kind.new_
        || item.kind == Node.Kind.assign
        || (item.kind == Node.Kind.binary
            && item.operator == Operator.concatenate));
    const isName = item.kind == Node.Kind.slot || item.kind == Node.Kind.name
        || item.kind == Node.Kind.lateName
        || item.kind == Node.Kind.importedName
        || item.kind == Node.Kind.moduleScope;
    return isResult || isName || item.kind == Node.Kind.slice
        || item.kind == Node.Kind.dereference;
}


private bool isLiteral(Reading)(ref Reading reading, in NodeIndex node) {
    return reading.node(node).kind == Node.Kind.arrayLiteral;
}


private Value operandAt(Reading)(ref Reading reading, in NodeIndex node) {
    return reading.readFolded(node, () => valueOperand(reading, node));
}


// Stops when the rules do not know what D makes of an operand of the type
// `type`.
private void checkOperand(Reading)(
    ref Reading reading,
    in Type type,
    in NodeIndex node,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    void stop() {
        reading.notImplemented(node, "a `~` with an operand of this type");
    }
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            if (type.isAny(BasicType.noreturn_))
                stop;
            return;
        case dynamicArray, staticArray: {
            enum other = Qualifiers.shared_ | Qualifiers.inout_;
            const next = elaboration.nextOf(type);
            if (next.isAny(BasicType.void_) || (next.qualifiers & other))
                stop;
            return;
        }
        case struct_, union_:
            if (hasOperator(reading, type, node))
                reading.notImplemented(node, "`~` of a struct that has it");
            return;
        case enum_:
            // D uses its values where they are arrays.
            if (!elaboration.nextOf(type).isBasic)
                stop;
            return;
        case pointer, associativeArray:
            return;
        case class_, functionLiteral, function_, parameter, placeholder:
            stop;
    }
}


private bool hasOperator(Reading)(
    ref Reading reading,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.meanings: Meaning;
    import snakebite.frontends.syntax.identifiers: Identifiers;

    static immutable names = [
        Identifiers.WellKnown.opBinary_,
        Identifiers.WellKnown.opBinaryRight_,
    ];
    foreach (name; names) {
        const member =
            memberOf(*reading.elaboration, type, name, reading.source, node);
        if (member != Meaning.unset)
            return true;
    }
    return false;
}


// Keeps what the operands on the left are when the code of the expression at
// `later` can change it. druntime gets the address of an operand that has one,
// so its value then does not count yet.
private void hold(Reading)(
    ref Reading reading,
    ref Left left,
    in NodeIndex node,
    in NodeIndex later,
    in uint firstCalled,
) {
    import snakebite.frontends.rules.order: canAssign, withOwnPlace;

    const canChange = Reading.hasCode && canAssign(reading, later);
    Value held(in Value value) {
        if (!canChange)
            return reading.settled(value);
        if (value.isAddressUnknown)
            reading.notImplemented(node, "this operand of a `~`");
        if (value.hasAddress)
            return withOwnPlace(reading, value);
        return value.isShared ? reading.owned(value) : reading.settled(value);
    }
    if (!left._value.isNull) {
        left._value = held(left._value.get);
        return;
    }
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    foreach (ref argument; elaboration.callArgumentsFrom(firstCalled))
        argument.value = held(argument.value);
}


// The value of the array literal at `node`, which is on the side `side` of a
// `~`. The other operand has the type `other`. `joining` gets what D makes of
// the two.
private Value literalFor(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type other,
    in Side side,
    out Joining joining,
) {
    import snakebite.frontends.rules.arrayliterals: literalAndType;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (!elaboration.kindOf(other).isArray)
        reading.notImplemented(node, "a `~` of a literal and an element");
    const next = elaboration.nextOf(other);
    const whole = elaboration.arrayOf(next);
    const literal = literalAndType(reading, node, [whole, next]);
    if (reading.isInvalid)
        return Value.init;
    const type = literal.value.type;
    if (type == next) {
        const isLeft = side == Side.left;
        const first = isLeft ? next : other;
        const second = isLeft ? other : next;
        joining = Joining(whole, first, second, /*hasElement*/ true);
        return literal.value;
    }
    const isEmpty = reading.children(node).empty;
    // D makes an array of static arrays of these two.
    if (isEmpty && type != other
            && elaboration.kindOf(other) == TypeTable.Kind.staticArray)
        reading.notImplemented(node, "a `~` of `[]` and a static array");
    // D does not convert the elements of the literal to those of the other
    // operand here. A `[]` has none.
    const own = isEmpty ? next.unqualified : elaboration.nextOf(literal.own);
    if (own.unqualified != next.unqualified) {
        if (!own.isBasic || !next.isBasic || own.isAny(BasicType.null_))
            reading.notImplemented(
                node,
                "a `~` of an array literal and other elements",
            );
        return reading.invalid;
    }
    const written = elaboration.arrayOf(own);
    joining = side == Side.left
        ? ofArrays(reading, written, other)
        : ofArrays(reading, other, written);
    return literal.value;
}


// What D makes of `left` and `right`, the operands of the `~` at `node`: it
// first looks for two arrays of the same elements, then for an element on the
// right, and then for one on the left (`visit(CatExp)` of `expressionsem.d`).
private Joining joiningOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Left left,
    in Value right,
) {
    import snakebite.frontends.rules.reading: canConvert;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const parts = reading.parts!OperandParts(node);
    const isLeftArray = elaboration.kindOf(left._type).isArray;
    const isRightArray = elaboration.kindOf(right.type).isArray;
    Type nextOf(in Type type) {
        return elaboration.nextOf(type);
    }
    bool isSlice(in Type type) {
        return elaboration.kindOf(type) == TypeTable.Kind.dynamicArray;
    }
    if (isLeftArray && isRightArray) {
        const from = nextOf(left._type);
        const to = nextOf(right.type);
        const isOfOneType =
            conversionOf(*elaboration, from, to) >= Match.qualifies
            || conversionOf(*elaboration, to, from) >= Match.qualifies;
        if (isOfOneType && from.unqualified != to.unqualified)
            reading.notImplemented(node, "a `~` of arrays of these two types");
        if (isOfOneType)
            return ofArrays(reading, left._type, right.type);
    }
    if (isLeftArray && !right.type.isAny(BasicType.void_)) {
        const element = nextOf(left._type);
        if (canConvert(reading, right, element, parts.right))
            return Joining(
                elaboration.arrayOf(element),
                left._type,
                element,
                /*hasElement*/ true,
            );
    }
    if (isRightArray && !left._type.isAny(BasicType.void_)) {
        const element = nextOf(right.type);
        const converts = left._value.isNull
            ? conversionOf(*elaboration, left._type, element) != Match.none
            : canConvert(reading, left._value.get, element, parts.left);
        if (converts)
            return Joining(
                elaboration.arrayOf(element),
                element,
                right.type,
                /*hasElement*/ true,
            );
    }
    // `null` is an array of the type of the other one, without the qualifiers
    // of the array itself.
    if (isSlice(left._type) && right.type.isAny(BasicType.null_)) {
        const type = elaboration.arrayOf(nextOf(left._type));
        return Joining(type, type, type);
    }
    if (isSlice(right.type) && left._type.isAny(BasicType.null_)) {
        const type = elaboration.arrayOf(nextOf(right.type));
        return Joining(type, type, type);
    }
    if (!isLeftArray || !isRightArray) {
        reading.invalid;
        return Joining.init;
    }
    // A string literal can get the characters of the other operand.
    const isLeftText = !left._value.isNull && isFreeText(left._value.get);
    const next = nextOf(left._type);
    const other = nextOf(right.type);
    const areCharacters = isCharacter(next) && isCharacter(other);
    if (areCharacters && isLeftText != isFreeText(right)) {
        const kept = isLeftText ? other : next;
        const converted = isLeftText ? next : other;
        const type = isLeftText ? right.type : left._type;
        // dmd converts the string to the static array.
        if (kept.qualifiers == converted.qualifiers && !isSlice(type))
            reading.notImplemented(
                node,
                "a `~` of a string and a static array of other characters",
            );
        const written = elaboration.arrayOf(
            elaboration.qualified(kept.unqualified, converted.qualifiers),
        );
        return isLeftText
            ? ofArrays(reading, written, right.type)
            : ofArrays(reading, left._type, written);
    }
    if (areCharacters || !next.isBasic || !other.isBasic)
        reading.notImplemented(node, "a `~` of arrays of these two types");
    reading.invalid;
    return Joining.init;
}


private bool isCharacter(in Type type) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.types: isCharacter;

    return type.isBasic && type.basic.isCharacter;
}


// Whether D can still change the type of the characters of `value`.
private bool isFreeText(in Value value) @safe @nogc nothrow pure {
    return value.isText && !value.keepsType;
}


// The `~` of an array of the type `left` and one of the type `right`, whose
// elements differ only in their qualifiers. dmd first gives the two one type:
// that of both when they are equal, or else a slice of elements that are
// `const` when their qualifiers differ. Then the array itself loses its
// qualifiers (`toHeadMutable`). Those of a static array are the ones of its
// elements too. When the qualifiers of the elements differ, the elements then
// lose the `const` again, if they are not structs or unions.
private Joining ofArrays(Reading)(
    ref Reading reading,
    in Type left,
    in Type right,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const next = elaboration.nextOf(left);
    const other = elaboration.nextOf(right);
    const ofMutable = elaboration.arrayOf(next.unqualified);
    if (next.qualifiers != other.qualifiers) {
        const element =
            elaboration.qualified(next.unqualified, Qualifiers.const_);
        const type = elaboration.arrayOf(element);
        const isKept = elaboration.kindOf(element).isAggregate;
        const whole = isKept ? type : ofMutable;
        return Joining(whole, type, type);
    }
    const whole = elaboration.arrayOf(next);
    if (left != right)
        return Joining(whole, whole, whole);
    const isStatic = elaboration.kindOf(left) == TypeTable.Kind.staticArray;
    const result = isStatic ? ofMutable : whole;
    return Joining(result, left, right);
}


// The result of the `~` at `node` when it is a constant, or null: one of the
// operands is a string or `null`, and the other one is a constant too (`Cat` of
// `constfold.d`).
private Nullable!Value constantOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Left left,
    in Value right,
    in Joining joining,
) {
    if (left._value.isNull)
        return Nullable!Value.init;
    const first = left._value.get;
    if (joining._hasElement) {
        const next = reading.elaboration.nextOf(joining._type);
        const isAfter = joining._right == next;
        const element = isAfter ? right : first;
        const whole = isAfter ? first : right;
        const isWhole = isConstantArray(reading, whole);
        const isKnown = element.isConstant && element.isInteger;
        // See `checkKnown`. dmd makes a string of a constant character.
        if (isWhole && !whole.isText && (!isKnown || !isCharacter(next)))
            reading.notImplemented(node, ofConstant);
        return isWhole && isKnown
            ? ofElement(reading, node, whole, element, joining).nullable
            : Nullable!Value.init;
    }
    if (!isConstantArray(reading, first) || !isConstantArray(reading, right))
        return Nullable!Value.init;
    if (!first.isText && !right.isText)
        reading.notImplemented(node, ofConstant);
    if (first.isText && right.isText) {
        if (first.type != right.type)
            reading.notImplemented(node, "a `~` of strings of two types");
        const text = reading.elaboration.joined(first.text, right.text);
        const value = Value.ofText(text, joining._type);
        const isKept = first.keepsType || right.keepsType;
        return Nullable!Value(isKept ? value.withKeptType : value);
    }
    // D casts the string to the type of the result when it has another one.
    const string_ = first.isText ? first : right;
    // It converts a literal with mutable elements to a `string`, but not the
    // value of a variable.
    const element = reading.elaboration.nextOf(joining._type);
    if (string_.addressable == Addressable.yes
            && element.qualifiers == Qualifiers.none)
        reading.notImplemented(node, "a `~` of `null` and a variable");
    const own = reading.elaboration.nextOf(string_.type);
    if (own.unqualified != element.unqualified)
        reading.notImplemented(node, "a `~` of strings of two types");
    const value = Value.ofText(string_.text, joining._type);
    const isKept = string_.keepsType || string_.type != joining._type;
    return Nullable!Value(isKept ? value.withKeptType : value);
}


// Whether `value` is a constant with elements, or a `null` that is an array.
private bool isConstantArray(Reading)(ref Reading reading, in Value value) {
    // A constant of a struct has a text too.
    if (value.isText)
        return !reading.elaboration.kindOf(value.type).isAggregate;
    if (!value.isConstant)
        return false;
    return value.type.isAny(BasicType.null_)
        || reading.elaboration.kindOf(value.type)
            == TypeTable.Kind.dynamicArray;
}


// The constant that the `~` at `node` gives of `whole`, a constant array, and
// the constant `element`.
private Value ofElement(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value whole,
    in Value element,
    in Joining joining,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const next = elaboration.nextOf(joining._type);
    const size = reading.factsOf(next).size;
    const own = elaboration.ofText(bytesOf(element.constant)[0 .. size]);
    if (!whole.isText)
        return Value.ofText(own, joining._type).withKeptType;
    const isAfter = joining._right == next;
    const text = isAfter
        ? elaboration.joined(whole.text, own)
        : elaboration.joined(own, whole.text);
    const value = Value.ofText(text, joining._type);
    return whole.keepsType ? value.withKeptType : value;
}


// The bytes that a target of dmd has for `bits`, from the lowest one on.
private char[ulong.sizeof] bytesOf(in ulong bits) @safe @nogc nothrow pure {
    import core.stdc.limits: CHAR_BIT;

    char[ulong.sizeof] result;
    foreach (i, ref byte_; result)
        byte_ = cast(char) (bits >> i * CHAR_BIT);
    return result;
}


// Makes `left` an operand of the `~` at `node`. The operands of a `~` on the
// left stay operands of the call when it has the type of the result with no
// conversion, as dmd does it (`lowerToArrayCat` in `expressionsem.d`).
private void addLeft(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Left left,
    in Joining joining,
    in uint firstCalled,
) {
    import snakebite.frontends.rules.order: canAssign;

    const parts = reading.parts!OperandParts(node);
    const isWhole =
        left._type == joining._type && left._type == joining._left;
    if (left._value.isNull && isWhole)
        return;
    // Not `auto`, which is `const` here: a `~` gives it.
    Value value = left._value.get(Value.init);
    if (left._value.isNull) {
        value = reading.settled(
            druntimeCall(reading, parts.left, left._type, firstCalled),
        );
        reading.elaboration.dropCallArguments(firstCalled);
    }
    const converted = asOperand(value, implicitlyConverted(
        reading,
        value,
        joining._left,
        parts.left,
    ));
    if (reading.isInvalid)
        return;
    // The code of the other operand ran when druntime gets this one.
    const isCopied = Reading.hasCode && converted.isShared
        && !converted.hasAddress && canAssign(reading, parts.right);
    const operand = isCopied ? reading.owned(converted) : converted;
    addOperand(reading, operand, parts.left);
}


// `converted`, the operand `value` after its conversion. A variable is still
// the variable after one that only changes the qualifiers, and a slice of
// another type is a new one for D.
private Value asOperand(in Value value, in Value converted)
    @safe @nogc nothrow pure
{
    const isSame = value.type.unqualified == converted.type.unqualified;
    // Not `auto`, which is `const` here: it can change.
    Value result = isSame && value.hasAddress ? value : converted;
    result.type = converted.type;
    if (!isSame)
        result.dropAddress;
    return result;
}


private void addOperand(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.elaboration: CallArgument;

    reading.elaboration
        .addCallArgument(CallArgument(reading.settled(value), node));
}
