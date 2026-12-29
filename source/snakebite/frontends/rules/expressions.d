module snakebite.frontends.rules.expressions;


private:


import snakebite.frontends.rules.arrayliterals: literalOf, literalValue;
import snakebite.frontends.rules.arrays: elementsAssignment;
import snakebite.frontends.rules.assignments:
    assignment, assignmentTargetType, compoundAssignment, Kept, step,
    usedAssignment;
import snakebite.frontends.rules.calls: callValue;
import snakebite.frontends.rules.conditions:
    conditionalValue, logical, negation;
import snakebite.frontends.rules.conversions: conversionsAfterCast;
import snakebite.frontends.rules.entities:
    entityOf, sliceOfArray, slotValue, valueOf;
import snakebite.frontends.rules.floating:
    canBeInteger, floatingCast, isLossless;
import snakebite.frontends.rules.news: convertsAsNew, newValue;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
import snakebite.frontends.rules.mixins: unmixed;
import snakebite.frontends.rules.operators:
    binaryValue, operatorOnOther, typedOnly, unaryValue;
import snakebite.frontends.rules.reading: unplaced;
import snakebite.frontends.rules.structinfos: initialSymbol, isInitialSymbol;
import snakebite.frontends.rules.typeids: typeidValue;
import snakebite.frontends.rules.types: factsOf;
import snakebite.frontends.rules.typetable: isArray, Type, TypeTable;
import snakebite.frontends.rules.value:
    Addressable, Assignment, EnumTarget, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, CastParts, isFloating, isIntegerOrVoid, isNumberOrVoid, Node,
    Operator, Qualifiers;
import std.typecons: nullable, Nullable;


// Reads the expression at `node` and writes its code. The result is where the
// value is.
package Value expression(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.checking: stopAtTemplateIn;
    import snakebite.frontends.rules.mixins: readPart;
    import snakebite.frontends.rules.objects: superValue;
    import std.conv: text;

    const wanted = reading.takeWanted;
    const item = reading.node(node);
    final switch (item.kind) with (Node.Kind) {
        case mixedPart:
            // The part is in the place of the mixin.
            reading.wanted = wanted;
            return readPart!(.expression)(reading, node, Value.init);
        case integer:
            return Value.ofConstant(reading.literalOf(item), item.type);
        case boolean:
            return Value.ofConstant(item.truth, BasicType.bool_);
        case assign:
            return assigned(reading, node, Kept.newValue);
        case conditional, andAnd, orOr: {
            const value = item.kind == conditional
                ? conditionalValue(reading, node, wanted)
                : logical(reading, node);
            stopAtTemplateIn(reading, node);
            return value;
        }
        case binary:
            return binaryValue(reading, node);
        case unary:
            return unaryValue(reading, node);
        case not:
            return negation(reading, node);
        case prefixStep:
            return step(reading, node, Kept.newValue);
        case postfixStep:
            return step(reading, node, Kept.oldValue);
        case cast_:
            return explicitCast(reading, node);
        case call:
            return callValue(reading, node, wanted);
        case super_:
            return superValue(reading, node);
        case comma:
            // D does not permit the use of the value of a comma expression.
            return reading.invalid;

        case fileName, lineNumber:
            return knownAt(reading, node);
        case typeid_:
            return typeidValue(reading, node);
        case traits:
            return isInitialSymbol(reading, node)
                ? initialSymbol(reading, node)
                : valueOf(reading, entityOf(reading, node), node);
        case new_:
            return newValue(reading, node);
        case assert_:
            return assertion(reading, node);
        case dollar:
            return reading.dollar.isUsable
                ? reading.dollar
                : knownAt(reading, node);
        case slot:
            return slotValue(reading, node);
        case name, lateName, dot, index, slice, moduleScope, instance,
                addressOf, dereference:
            return valueOf(reading, entityOf(reading, node), node);
        case arrayLiteral:
            return literalValue(reading, node);
        case null_, floating_, string_, functionLiteral, missing, is_,
                basicType, obsoleteType, qualified, namedArgument, pointer,
                functionType, parameterType, typeof_, vector:
            return knownAt(reading, node);

        case parameter, absent, break_, continue_, breakTo, continueTo, goto_,
                gotoDefault, variable, uninitialized, compound, if_, while_,
                do_, for_, switch_, finalSwitch, case_, caseRange, default_,
                gotoCase, label, foreach_, return_, throw_, plainName, with_,
                typeKeyword, templateRecord, importedName, foreachForm,
                variableRecord, alias_, enumConstant, enumType, enumMember,
                successor, aggregate, bases, field, template_,
                templateParameter, aliasAssign, staticVariable, staticIf,
                staticForeach, staticAssert, attribute, fullImport,
                message,
                expansion, templateMixin, scopeGuard, tryFinally:
        case Node.Kind.expression:
            internalFailure(text(item.kind, " is not an expression"));
    }
}


// The condition runs before the message, and success skips the message.
private Value assertion(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.pointers: makeCondition;
    import snakebite.frontends.rules.typetable: isClassOrInterface;
    import snakebite.frontends.rules.value: Truth;
    import snakebite.frontends.syntax.representation: AssertParts;
    import snakebite.language.call.druntimehook: defaultAssertMessage;

    const parts = reading.parts!AssertParts(node);
    // `auto`: it becomes a condition.
    auto condition = anyOperand(reading, parts.condition, AllowsNoreturn.yes);
    if (reading.elaboration.kindOf(condition.type).isClassOrInterface)
        reading.notImplemented(node, "an `assert` of an object");
    makeCondition(reading, condition, parts.condition);
    reading.settle(condition);
    if (reading.isInvalid)
        return Value.init;
    // DMD folds an assertion condition before checking for an assignment.
    if (condition.assignment == Assignment.itself)
        return reading.invalid;
    if (condition.assignment == Assignment.belowCastAndDropped)
        reading.notImplemented(node, "an `assert` of an assignment");
    reading.addEffect;
    const noMessage = reading.isAbsent(parts.message);
    const neverContinues = condition.isUnreachable;
    if (noMessage) {
        static if (Reading.hasCode)
            if (!neverContinues && condition.truth != Truth.alwaysTrue)
                reading.checkAssertion(
                    reading.placeOf(condition),
                    reading.factsOf(condition.type).size,
                    defaultAssertMessage(isInUnittest(reading)),
                    reading.elaboration.fileNameOf(reading.source, node),
                    reading.elaboration.lineOf(reading.source, node),
                );
    } else if (neverContinues || condition.truth == Truth.alwaysTrue) {
        reading.uncoded({ assertionMessage(reading, node, parts.message); });
    } else {
        import snakebite.backends.bytecode.writer: CodeWriter;

        CodeWriter.PendingJumps success;
        if (condition.truth == Truth.unknown)
            reading.addPending(
                success,
                reading.branch(
                    /*jumpWhen*/ true,
                    reading.placeOf(condition),
                    reading.factsOf(condition.type).size,
                ),
            );
        assertionMessage(reading, node, parts.message);
        reading.resolveHere(success);
    }
    if (condition.truth == Truth.alwaysFalse)
        return Value.unreachable;
    return neverContinues ? Value.unreachable(Type(BasicType.void_)) : Value.init;
}


// Whether the source of the reading is directly in a `unittest` block.
private bool isInUnittest(Reading)(ref Reading reading) {
    import snakebite.start.data: StartRole;

    const instance = reading.source.instance;
    if (instance.isNone)
        return false;
    const role = reading.elaboration.templateOf(instance).startRole;
    return !role.isNull && role.get == StartRole.unitTest;
}


// The runtime hook takes the message after its temporaries end.
private void assertionMessage(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex message,
) {
    import snakebite.frontends.rules.lifetimes: resultAtEnd;
    import snakebite.frontends.syntax.restored: setUntilEnd;
    import snakebite.language.call.druntimehook: DruntimeHook;
    import snakebite.language.traversal.expressionend: FullExpressionEnd;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const character =
        elaboration.qualified(Type(BasicType.char_), Qualifiers.const_);
    const text = elaboration.arrayOf(character);
    const first = reading.firstTemporary.setUntilEnd(reading.numLives);
    const convertedMessage = converted(reading, message, text);
    if (convertedMessage.isUnreachable)
        return;
    const result = resultAtEnd(
        reading, convertedMessage, FullExpressionEnd.Position.assertMessage,
        message,
    );
    static if (Reading.hasCode)
        if (!reading.isInvalid)
            reading.raiseAssertion(
                elaboration.planOf(DruntimeHook.assertMessage),
                reading.placeOf(reading.owned(result)),
                elaboration.fileNameOf(reading.source, node).length,
                elaboration.fileNameAddress(reading.source, node),
                elaboration.lineOf(reading.source, node),
            );
}


// Writes the assignment at `node` and gives the value that `kept` says.
package Value assigned(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Kept kept,
) {
    const operator = reading.node(node).operator;
    if (operator != Operator.none)
        return compoundAssignment(reading, node, kept);
    const target = reading.firstChild(node);
    if (reading.node(target).kind == Node.Kind.slice
            && targetsElements(reading, target))
        return elementsAssignment(reading, node, kept);
    return kept == Kept.none
        ? assignment(reading, node, kept)
        : usedAssignment(reading, node);
}


// When the brackets at `node` call a member, an assignment changes the
// place that the function returns. For an array it changes the elements.
private bool targetsElements(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.typetable: hasMembers;

    const type = assignmentTargetType(reading, reading.firstChild(node));
    if (type.isNull)
        return true;
    // `auto`: a base type can add qualifiers to the type table.
    auto elaboration = reading.elaboration;
    return !elaboration.kindOf(elaboration.valuesOf(type.get)).hasMembers;
}


// The value of the expression at `node`, which only its meaning at compile time
// gives.
private Value knownAt(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.checking: knownValue;
    import snakebite.frontends.rules.compiletime: checkOperand, meaningOf;

    const meaning = meaningOf(*reading.elaboration, reading.source, node);
    checkOperand(reading.source, meaning, node);
    const value = knownValue(
        *reading.elaboration,
        reading.source,
        meaning,
        node,
    );
    if (!value.isUsable)
        return reading.invalid;
    checkRunnable(reading, value, node);
    checkConstant(reading, value, node);
    return value;
}


// Stops at the expression at `node` when no function can have its value.
package void checkRunnable(Reading)(
    ref Reading reading,
    auto ref in Value value,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.layouts: missingFor;

    if (Reading.hasCode && !value.type.isAny(BasicType.null_)
            && !reading.elaboration.isOfFunctions(value.type))
        reading.notImplemented(
            node,
            missingFor(*reading.elaboration, value.type),
        );
}


// Stops when the constant `value` of the expression at `node` is one that a
// program cannot use as a whole yet.
package void checkConstant(Reading)(
    ref Reading reading,
    auto ref in Value value,
    in NodeIndex node,
) {
    if (Reading.hasCode && value.isText && !staysInPlace(reading, value.type))
        reading.notImplemented(node, "an array constant that a program uses");
}


// Whether a constant of `type` can stay in one place while the program runs. D
// makes a new array each time for one whose elements are no characters or can
// change.
private bool staysInPlace(Reading)(ref Reading reading, in Type type) {
    import snakebite.frontends.rules.strings: isCharacter;
    import std.algorithm.searching: all;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case enum_:
            return staysInPlace(reading, elaboration.valuesOf(type));
        case basic, pointer, associativeArray, class_, interface_,
                functionLiteral, function_, delegate_, parameter, placeholder:
            return true;
        case dynamicArray: {
            const next = elaboration.nextOf(type);
            return next.isCharacter && next.isFixed;
        }
        case staticArray:
            return staysInPlace(reading, elaboration.nextOf(type));
        case struct_, union_:
            return elaboration.aggregateOf(type).indices.all!(index =>
                staysInPlace(reading, elaboration.field(index).type)
            );
    }
}


// Whether D accepts an operand whose type is `noreturn`.
package enum AllowsNoreturn : bool {
    no,
    yes,
}


// As `expression`, for an operand. A typed use can also accept `noreturn`.
package Value anyOperand(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in AllowsNoreturn allowsNoreturn = AllowsNoreturn.no,
) {
    const value = expression(reading, node);
    return checkedOperand(reading, value, allowsNoreturn);
}


private Value checkedOperand(Reading)(
    ref Reading reading,
    in ref Value value,
    in AllowsNoreturn allowsNoreturn,
) {
    const hasOperand = value.isTypedOperand
        || (allowsNoreturn && value.type.isAny(BasicType.noreturn_));
    return hasOperand ? value : reading.invalid;
}


// As `anyOperand`, where D refuses a type. Some operators take one as a value
// of that type.
package Value valueOperand(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in AllowsNoreturn allowsNoreturn = AllowsNoreturn.no,
) {
    if (!reading.node(node).canBeType)
        return anyOperand(reading, node, allowsNoreturn);
    // It is for this expression only, which is no literal.
    reading.takeWanted;
    const entity = entityOf(reading, node);
    if (reading.isInvalid)
        return Value.init;
    const isType = !entity.isValue && entity.meaning.isType;
    // D takes a type that has no values in more places than another one.
    if (isType && !entity.meaning.type.isAny(BasicType.noreturn_))
        return reading.invalid;
    const value = valueOf(reading, entity, node);
    return checkedOperand(reading, value, allowsNoreturn);
}


// As `anyOperand`, for an operand of an operator on integers.
package Value operand(Reading)(ref Reading reading, in NodeIndex node) {
    const value = anyOperand(reading, node);
    if (!reading.isInvalid && !value.basic.isIntegerOrVoid)
        reading.notImplemented(node, operatorOnOther);
    return value;
}


// Reads the operand at `node`, whose value has a place that stays when more
// code is written.
package Value lastOperand(Reading)(ref Reading reading, in NodeIndex node) {
    return reading.settled(operand(reading, node));
}


// As `lastOperand`, for an operand that is a number.
package Value lastNumber(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in AllowsNoreturn allowsNoreturn = AllowsNoreturn.no,
) {
    import snakebite.frontends.rules.typetable: hasMembers;

    const value = anyOperand(reading, node, allowsNoreturn);
    if (!reading.isInvalid && !value.type.isNumber
            && !value.type.isAny(BasicType.noreturn_)) {
        if (value.isUnreachable && !reading.elaboration.kindOf(value.type).hasMembers)
            return reading.invalid;
        reading.notImplemented(
            node,
            "an operator on a value that is not a number",
        );
    }
    return reading.settled(value);
}


// Whether a value is the result of a function.
package enum IsReturned : bool {
    no,
    yes,
}


// Reads the expression at `node` and converts it to `type` as D does with no
// cast.
package Value converted(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
    in IsReturned isReturned = IsReturned.no,
) {
    import snakebite.frontends.rules.conversions: asResult;
    import snakebite.frontends.rules.mixins: readPart;

    const kind = reading.node(node).kind;
    if (kind == Node.Kind.mixedPart)
        return readPart!converted(reading, node, Value.init, type, isReturned);
    if (kind == Node.Kind.arrayLiteral) {
        const literal = literalOf(reading, node, type);
        if (!literal.isNull)
            return literal.get;
    }
    // `auto`: a result gets more conversions.
    auto value = foldedOperand(reading, node, AllowsNoreturn.yes);
    // When the value of a result does not convert, dmd tries a cast to the
    // `immutable` form of its type. For a cast the type is enough.
    if (isReturned && value.type.isAny(BasicType.noreturn_))
        return value;
    if (isReturned && value.isInteger)
        value = asResult(value);
    return implicitlyConverted(reading, value, type, node);
}


// Reads the expression at `node` as D does when it converts the value.
package Value foldedOperand(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in AllowsNoreturn allowsNoreturn = AllowsNoreturn.no,
) {
    return reading.readFolded(
        node,
        () => valueOperand(reading, node, allowsNoreturn),
    );
}


// The value `value` of the expression at `node`, converted to `type` as D does
// with no cast. Most values have the type already.
pragma(inline, true)
package Value implicitlyConverted(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    return value.type == type && !reading.isInvalid
        ? value
        : convertedToOther(reading, value, type, node);
}


// As above, when the type of `value` is not `type`.
private Value convertedToOther(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.conversions: implicitConversion;
    import snakebite.frontends.rules.value: Targets;

    if (reading.isInvalid)
        return Value.init;
    if (value.type.isAny(BasicType.noreturn_))
        return convertedFromNoreturn(reading, type);
    const isInteger = type.isInteger;
    // D knows the value of a constant of an enum, as of any other constant.
    if (isInteger && value.isConstant && !value.type.isBasic) {
        const values = reading.elaboration.valuesOf(value.type);
        if (values.isInteger) {
            if (value.isChoice)
                reading.notImplemented(node, otherConversion);
            // `auto`: it gets what a cast shows.
            auto plain = Value.ofConstant(value.constant, values.basic);
            plain.conversions = value.conversions;
            return implicitlyConverted(reading, plain, type, node);
        }
    }
    if (!value.isInteger || !isInteger)
        return otherConverted(reading, value, type, node);
    final switch (implicitConversion(value, type.basic))
            with (Targets.Answer) {
        case refused:
            return reading.invalid;
        case undecided:
            reading.notImplemented(
                node,
                "the range of the values of this expression",
            );
        case permitted: {
            // `auto`: it gets the qualifiers.
            auto result = castTo(reading, value, type.basic);
            result.type = type;
            result.dropAddress;
            return result;
        }
    }
}


// D uses the destination's initial value for conversion and range checks.
private Value convertedFromNoreturn(Reading)(ref Reading reading, in Type type) {
    import snakebite.frontends.rules.properties: initialValue;
    import snakebite.frontends.rules.ranges: Range;

    // `auto`: the destination may give a single value for the range.
    auto result = Value.unreachable(type);
    const basic = type.basicOfValues;
    if (basic.isIntegerOrVoid && basic != BasicType.void_) {
        const initial = initialValue(*reading.elaboration, type);
        if (initial.isValue) {
            const bits = reading.elaboration.valueOf(initial).bits;
            result.range = Range.ofConstant(bits, basic);
        }
    }
    return result;
}


// Whether `type` is an integer type and no enum.
private bool isPlainInteger(in Type type) @safe @nogc nothrow pure {
    return type.isBasic && type.basic.isIntegerOrVoid
        && !type.isAny(BasicType.void_);
}


// As above, when `value` or the result is not an integer.
private Value otherConverted(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.classes: isSameOrBase;
    import snakebite.frontends.rules.downcasts: asObjectOf;
    import snakebite.frontends.rules.pointers: sliceOfBytes;
    import snakebite.frontends.rules.strings: convertedText;
    import snakebite.frontends.rules.value: Conversions, Targets;
    import snakebite.frontends.rules.typeconversions:
        conversionOf, Match, withNoQualifiers;
    import snakebite.frontends.rules.typetable: isClassOrInterface;

    if (value.isText) {
        const text = convertedText(reading, value, type, node);
        if (!text.isNull)
            return text.get;
    }
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (value.isInteger && value.type.isBasic
            && convertsToEnum(reading, value, type, node)) {
        // `auto`: it gets the type.
        auto member = castTo(reading, value, type.basicOfValues);
        member.type = type;
        member.conversions = Conversions.init;
        member.dropAddress;
        return member;
    }
    const from = elaboration.kindOf(value.type);
    const to = elaboration.kindOf(type);
    const match = conversionOf(*elaboration, value.type, type);
    if (match != Match.none && from == TypeTable.Kind.enum_
            && value.type.unqualified != type.unqualified) {
        const values = elaboration.nextOf(value.type);
        const plain = value.reinterpreted(values);
        const isSlice =
            elaboration.kindOf(values) == TypeTable.Kind.dynamicArray;
        // A string of an enum is no literal for D.
        const converted = isSlice ? plain.withKeptType : plain;
        return implicitlyConverted(reading, converted, type, node);
    }
    if (match == Match.none && value.isFloating && isPlainInteger(type)) {
        if (value.isConstant
                && canBeInteger(*elaboration, value.type, value.constant))
            reading.notImplemented(node, "a zero of an enum as an integer");
        // D looks through a cast, as in `int i = cast(float) 7;`.
        final switch (value.conversions.asWritten.answerFor(type.basic))
                with (Targets.Answer) {
            case permitted:
                // `auto`: it gets the qualifiers.
                auto number = castTo(reading, value, type.basic);
                number.type = type;
                return number;
            case undecided:
                reading.notImplemented(
                    node,
                    "the range of the values of this expression",
                );
            case refused:
                break;
        }
        if (reading.node(unmixed(reading, node)).kind == Node.Kind.conditional)
            reading.notImplemented(node, "the arms of a `?:` as an integer");
    }
    const written = match == Match.none ? unmixed(reading, node) : node;
    const item = reading.node(written);
    const isNew = item.kind == Node.Kind.new_;
    if (match == Match.none
            && !(isNew && convertsAsNew(reading, value.type, type, node))) {
        // A new value can become `immutable`, dmd looks for an enum in the
        // operands of an expression, and a slice with a known length can become
        // a static array. D converts each arm of a `?:` that has string
        // literals.
        // A variable that can change is none of these.
        const isVariable = value.hasAddress && !value.isConstant
            && value.type.qualifiers == Qualifiers.none;
        const isChoice = from == TypeTable.Kind.dynamicArray
            && item.kind == Node.Kind.conditional;
        const canBeEnum = to == TypeTable.Kind.enum_ && !value.isInteger
            && canHaveEnum(item);
        const isOfBase = from.isClassOrInterface && to.isClassOrInterface
            && isSameOrBase(*elaboration, type, value.type);
        const isUnclear = isChoice || canBeUnique(reading, value, type, written)
            || isSliceOfLiteral(reading, value, type, written)
            || (!isVariable && (canBeEnum || isOfBase
            || (from == to
                && withNoQualifiers(*elaboration, value.type)
                    == withNoQualifiers(*elaboration, type))
            || (from == TypeTable.Kind.staticArray && !value.hasAddress)));
        // An assignment to a static array takes each array.
        const isUnknown =
            to == TypeTable.Kind.staticArray || (!isNew && isUnclear);
        if (isUnknown && !value.type.isAny(BasicType.void_))
            reading.notImplemented(node, otherConversion);
        return reading.invalid;
    }
    if (Reading.hasCode && !elaboration.isOfFunctions(type))
        reading.notImplemented(node, "a conversion to this type");
    if (value.isNumber && type.basicOfValues.isFloating) {
        const isRefused = value.isInteger && (value.isConstant
            ? !value.isOfCast && !isLossless(value, type.basicOfValues)
            : value.rounded.isInexactIn(type.basicOfValues));
        if (isRefused && value.rounded.isCast)
            reading.notImplemented(node, "the arms of a `?:` after a cast");
        if (isRefused)
            return reading.invalid;
        // `auto`: it gets the qualifiers.
        auto number = castTo(reading, value, type.basicOfValues);
        number.type = type;
        number.addressable = Addressable.no;
        return number;
    }
    if (value.isUnreachable)
        return value.reinterpreted(type);
    if (value.type.isAny(BasicType.null_))
        return Value.ofInitial(type);
    if (from == TypeTable.Kind.staticArray
            && to == TypeTable.Kind.dynamicArray) {
        const slice = sliceOfArray(reading, value, node);
        reading.refersTo(slice.points);
        return elaboration.nextOf(type).isAny(BasicType.void_)
            ? sliceOfBytes(reading, slice, type, node)
            : slice.reinterpreted(type);
    }
    static if (!Reading.hasCode)
        if (!value.isConstant)
            return typedOnly(reading, type);
    if (from == to && to == TypeTable.Kind.dynamicArray
            && elaboration.nextOf(type).isAny(BasicType.void_))
        return sliceOfBytes(reading, value, type, node);
    if (from != to)
        reading.notImplemented(node, otherConversion);
    return from.isClassOrInterface
        ? asObjectOf(reading, value, type, node)
        : value.reinterpreted(type);
}


private enum otherConversion = "this conversion of a value";


// Whether dmd can convert `value`, a pointer or a slice of the expression at
// `node`, to `type`, which has other qualifiers: nothing else can refer to what
// a pure call gives, and dmd looks into a cast.
private bool canBeUnique(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: isOfVariable;
    import snakebite.frontends.rules.typeconversions:
        conversionOf, Match, withNoQualifiers;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const kind = elaboration.kindOf(value.type);
    const isReference = kind == TypeTable.Kind.pointer
        || kind == TypeTable.Kind.dynamicArray;
    if (!isReference || value.isText || isOfVariable(reading, value, node))
        return false;
    return conversionOf(
        *elaboration,
        withNoQualifiers(*elaboration, value.type),
        withNoQualifiers(*elaboration, type),
    ) != Match.none;
}


// Whether the expression at `node` is a part of a string literal and `type` a
// pointer to characters. dmd converts it in an assignment, and not where it
// folds the slice first.
private bool isSliceOfLiteral(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.strings: canBePartOfLiteral, isCharacter;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    return elaboration.kindOf(type) == TypeTable.Kind.pointer
        && elaboration.nextOf(type).isCharacter
        && elaboration.kindOf(value.type) == TypeTable.Kind.dynamicArray
        && elaboration.nextOf(value.type).isCharacter
        && canBePartOfLiteral(reading, node);
}


// Whether D converts `value`, the integer of the expression at `node`, to the
// enum `type` because of what the expression is made of.
private bool convertsToEnum(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    const target = value.conversions.enum_;
    if (target.isNone || reading.elaboration.kindOf(type)
            != TypeTable.Kind.enum_)
        return false;
    if (conversionOf(*reading.elaboration, target.type, type) == Match.none)
        return false;
    final switch (target.match) with (EnumTarget.Match) {
        case none, undecided:
            reading.notImplemented(node, "this conversion of a value");
        case converts, exact:
            // dmd folds a constant in some places before it converts it.
            if (value.isConstant)
                reading.notImplemented(node, "this conversion of a value");
            return true;
        case folded:
            return true;
    }
}


// Whether dmd can convert the expression `item`, which has not the type of an
// enum, to one because of its operands, as in `E e = cast(int) E.a;`.
private bool canHaveEnum(in Node item) @safe pure {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.operators: isBitwise;
    import std.conv: text;

    final switch (item.kind) with (Node.Kind) {
        case integer, boolean, slot, name, lateName, dot, call, index, string_,
                null_, floating_, fileName, lineNumber, typeid_, new_:
            return false;
        case binary:
            return item.operator.isBitwise;
        case unary, conditional, cast_, comma, assign, prefixStep, postfixStep,
                not, andAnd, orOr, addressOf, dereference, moduleScope,
                instance, slice, arrayLiteral, dollar, functionLiteral, missing,
                is_, traits, namedArgument, basicType, obsoleteType, qualified,
                pointer, functionType, parameterType, typeof_, vector, super_,
                mixedPart:
            return true;
        case parameter, absent, break_, continue_, breakTo, continueTo, goto_,
                gotoDefault, variable, uninitialized, compound, if_, while_,
                do_, for_, switch_, finalSwitch, case_, caseRange, default_,
                gotoCase, label, foreach_, return_, throw_, plainName, with_,
                typeKeyword, templateRecord, importedName, foreachForm,
                variableRecord, alias_, enumConstant, enumType, enumMember,
                successor, aggregate, bases, field, template_,
                templateParameter, aliasAssign, staticVariable, staticIf,
                staticForeach, staticAssert, assert_, attribute, fullImport,
                message,
                expansion, templateMixin, scopeGuard, tryFinally:
        case Node.Kind.expression:
            internalFailure(text(item.kind, " is not an expression"));
    }
}


// The value `value` as one of `type`, which is not `void`. Most values have the
// type already, so there is no call for them.
pragma(inline, true)
package Value castTo(Reading)(
    ref Reading reading,
    auto ref in Value value,
    in BasicType type,
) {
    return needsCast(value, type)
        ? castWithChange(reading, value, type)
        : value;
}


private bool needsCast(in ref Value value, in BasicType type)
    @safe @nogc nothrow pure
{
    return (value.isUsable || value.isUnreachable) && !value.type.isAny(type);
}


// Makes `value` what `castTo` gives, with no copy of a value that has the type.
pragma(inline, true)
package void castInPlace(Reading)(
    ref Reading reading,
    ref Value value,
    in BasicType type,
) {
    if (needsCast(value, type))
        value = castWithChange(reading, value, type);
}


// As `castTo`, for a value that does not have the type.
private Value castWithChange(Reading)(
    ref Reading reading,
    in ref Value value,
    in BasicType type,
) {
    import snakebite.language.operators.integral: integralCast;
    import snakebite.native.value: CastKind;

    if (value.type.isAny(BasicType.noreturn_))
        return convertedFromNoreturn(reading, Type(type));
    if (value.basic == type)
        return withoutType(value);
    if (value.basic.isFloating || type.isFloating)
        return floatingCast(reading, value, type);
    if (value.isConstant) {
        // `auto`: it gets what D knows of `value`.
        auto constant = Value.ofConstant(value.constant, type);
        constant.isChoice = value.isChoice;
        constant.conversions = conversionsAfterCast(value, constant);
        return constant;
    }

    const range = castRange(value, type);
    const from = value.basic.factsOf;
    const to = type.factsOf;
    const kind = integralCast(from, to);
    // Nothing that D knows of the expression itself stays but its arms.
    Value ofCast(in Value source) {
        // `auto`: it gets what D knows of `value`.
        auto result = source.reinterpreted(Type(type));
        result.range = range;
        result.isChoice = value.isChoice;
        result.assignment = Value.init.assignment;
        result.conversions = conversionsAfterCast(value, result);
        result.rounded = value.rounded;
        result.rounded.isCast = true;
        return result;
    }
    if (value.isUnreachable)
        return ofCast(value);
    if (type == BasicType.bool_) {
        const truth = reading.owned(value);
        reading.reduceToBool(truth.place, from.size);
        return ofCast(truth);
    }
    // After `CastKind.copy`, the same bytes are a value of each type.
    if (kind == CastKind.copy)
        return ofCast(value);
    const source = reading.settled(value).place;
    reading.convert(kind, unplaced, source, to.size, from.size);
    return ofCast(reading.lastResult(type, range));
}


// `value`, which is of an enum, as one of the type that the values of the enum
// have.
private Value withoutType(in ref Value value) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.conversions: enumTargetAfterCast;

    // `auto`: it gets the enum.
    auto result = value.reinterpreted(value.type.plain);
    if (!value.basic.isFloating)
        result.conversions.enum_ =
            enumTargetAfterCast(value, Type(value.basic));
    return result;
}


// The range of `value` after a cast to `type`.
package imported!"snakebite.frontends.rules.ranges".Range castRange(
    in ref Value value,
    in BasicType type,
) @safe @nogc nothrow pure {
    // `auto`: it can get `isExact`.
    auto range = value.range.castTo(type);
    // The union of the arms of a `?:` does not say what each arm gives after a
    // cast that changes a value.
    if (value.isChoice && !value.range.fits(type))
        range.isExact = false;
    return range;
}


private Value explicitCast(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.checking: stopAtTemplate;
    import snakebite.frontends.rules.discards: discarded;
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.statements: qualifiersOfInferred;

    const parts = reading.parts!CastParts(node);
    const qualifiers = qualifiersOfInferred(reading.source, parts.type);
    // `auto`: with no type in the text, the value gives it.
    auto type = qualifiers.isNull
        ? typeAt(*reading.elaboration, reading.source, parts.type)
        : Nullable!Type.init;
    if (type.isNull && qualifiers.isNull)
        return reading.invalid;
    if (!type.isNull && type.get.isAny(BasicType.void_)) {
        const operand = discarded(reading, parts.operand);
        stopAtTemplate(reading, parts.operand);
        return operand.value.isUnreachable
            ? Value.unreachable(type.get)
            : Value.init;
    }
    const value = valueOperand(reading, parts.operand, AllowsNoreturn.yes);
    if (reading.isInvalid)
        return Value.init;
    // `cast()` takes each qualifier of the value itself away.
    if (!qualifiers.isNull)
        type = reading.elaboration.qualified(
            value.type.unqualified,
            castQualifiers(reading, value.type, qualifiers.get),
        ).nullable;
    if (value.type.isAny(BasicType.noreturn_))
        return implicitlyConverted(reading, value, type.get, parts.operand);
    // `auto`: it gets what D knows of the expression.
    auto result = castOf(reading, node, value, type.get, parts.operand);
    result.assignment = assignmentAfterCast(reading, value, type.get);
    return result;
}


// Whether D still sees `value` as an assignment after a cast to `type`: it does
// when dmd gives the expression the type and makes no cast of it (`castTo` of
// `dcast.d`).
package Assignment assignmentAfterCast(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
) {
    import snakebite.frontends.rules.typeconversions: isConstForm;
    import snakebite.frontends.rules.typetable:
        isAggregate, isClassOrInterface;

    if (value.assignment == Assignment.none)
        return Assignment.none;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const kind = elaboration.kindOf(value.type);
    // A struct is no condition. While the program compiles, the rules must
    // know that it is the value of an assignment.
    if (kind.isAggregate)
        return value.assignment;
    const isSame =
        elaboration.valuesOf(type) == elaboration.valuesOf(value.type);
    const isConst = !kind.isClassOrInterface
        && isConstForm(*elaboration, value.type, type);
    if (isSame || isConst)
        return value.assignment;
    // `visitCast` of `optimize.d` takes a cast away that changes only the
    // qualifiers, and one to a base class.
    const areClasses = kind.isClassOrInterface
        && elaboration.kindOf(type).isClassOrInterface;
    const isTakenAway = areClasses
        || elaboration.valuesOf(type).unqualified
            == elaboration.valuesOf(value.type).unqualified;
    return isTakenAway && value.assignment != Assignment.inDroppedArm
        ? Assignment.belowCast
        : Assignment.none;
}


// `value` after the cast at `node` to `type`, which is not `void`.
private Value castOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value value,
    in Type type,
    in NodeIndex operand,
) {
    import snakebite.frontends.rules.conversions: enumTargetAfterCast;
    import snakebite.frontends.rules.objects: classCast;
    import snakebite.frontends.rules.pointers:
        asWord, isPointerOrNull, isSafeCast;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;
    import snakebite.frontends.rules.typetable: isClassOrInterface;

    // It is the same variable, if it is one: see `castExpIsLvalue` of dmd.
    if (value.type.unqualified == type.unqualified) {
        const converts =
            conversionOf(*reading.elaboration, value.type, type) != Match.none;
        if (!converts)
            reading.findings.safe = Finding.broken;
        // Not `auto`, which is `const` here: it gets the type.
        Value same = value.withKeptType;
        if (value.isInteger)
            same.conversions.enum_ = enumTargetAfterCast(value, type);
        same.type = type;
        reading.fixedSlice.follow(operand, node);
        return same;
    }
    const from = reading.elaboration.kindOf(value.type);
    const isOfClass = from.isClassOrInterface
        || reading.elaboration.kindOf(type).isClassOrInterface;
    const isCondition = type.isAny(BasicType.bool_)
        && isPointerOrNull(reading, value);
    if (isCondition)
        return castTo(reading, value.asWord, BasicType.bool_);
    if (isOfClass)
        return classCast(reading, node, value, type);
    if (isPointerOrNull(reading, value) && reading.elaboration
            .kindOf(type) == TypeTable.Kind.pointer) {
        if (!isSafeCast(reading, value.type, type))
            reading.findings.safe = Finding.broken;
        addPointerCast(reading, value.type, type, node);
        stopNext(reading, node, StoppedOperation.pointerCast);
        return value.reinterpreted(type);
    }
    if (reading.elaboration.kindOf(type) == TypeTable.Kind.dynamicArray)
        return castToSlice(reading, value, type, operand, node);
    if (from.isArray && reading.elaboration.kindOf(type)
            == TypeTable.Kind.pointer)
        return elementsAsPointer(reading, value, type, node);
    const basic = type.basicOfValues;
    if (!value.basic.isNumberOrVoid || !basic.isNumberOrVoid)
        reading.notImplemented(node, castOfOther);
    if (value.basic.isFloating || basic.isFloating)
        reading.unrounded = node;
    // `auto`: it gets the qualifiers.
    auto result = castTo(reading, value, basic);
    result.type = type;
    result.addressable = Addressable.no;
    if (value.isInteger && result.isInteger)
        result.conversions.enum_ = enumTargetAfterCast(value, type);
    return result;
}


package enum castOfOther = "a cast that is not one of numbers";


// The code casts a pointer of the type `from`, which can be the one of `null`,
// to one of the type `to`. After it, the address of a text can have another
// type, and code can read one behind the pointer as a number.
private void addPointerCast(Reading)(
    ref Reading reading,
    in Type from,
    in Type to,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.layouts: hasPointers;
    import snakebite.frontends.rules.pointers: canPointToText;

    if (from.isAny(BasicType.null_))
        return;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const source = elaboration.nextOf(from);
    const target = elaboration.nextOf(to);
    if (source.unqualified == target.unqualified)
        return;
    const canHaveAddress = source.isAny(BasicType.void_)
        || hasPointers(*elaboration, source);
    if (canHaveAddress || canPointToText(*elaboration, from))
        elaboration.hasCastOfText = true;
    if (canHaveAddress && !target.isAny(BasicType.void_)
            && !hasPointers(*elaboration, target))
        reading.addComparison(node, /*isOfText*/ true);
}


// The cast of `array`, a slice or a static array, to the pointer `type` at
// `node`.
private Value elementsAsPointer(Reading)(
    ref Reading reading,
    in Value array,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.entities: pointerToElements;

    if (array.isConstant)
        reading.notImplemented(node, "a cast of a constant to a pointer");
    if (!reading.elaboration.nextOf(type).isAny(BasicType.void_))
        reading.findings.safe = Finding.broken;
    const pointer = pointerToElements(reading, array, node);
    addPointerCast(reading, pointer.type, type, node);
    stopNext(reading, node, StoppedOperation.pointerCast);
    return pointer.reinterpreted(type);
}


// The qualifiers of a value of the type `from` after a cast to only the
// qualifiers `written`. The elements of a static array keep some of their own
// (`castMod` in `typesem.d`), and those are the ones of the array too.
private Qualifiers castQualifiers(Reading)(
    ref Reading reading,
    in Type from,
    in Qualifiers written,
) {
    const own = from.qualifiers;
    if (own == Qualifiers.none
            || reading.elaboration.kindOf(from) != TypeTable.Kind.staticArray)
        return written;
    if ((own & Qualifiers.immutable_) && (written & Qualifiers.const_))
        return Qualifiers.immutable_;
    if ((own & Qualifiers.shared_) && !(written & Qualifiers.immutable_))
        return cast(Qualifiers) (written | Qualifiers.shared_);
    return written;
}


// The cast of `value`, the expression at `operand`, to the slice `type` at
// `node`.
private Value castToSlice(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex operand,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.pointers: isSafeCast;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // A later conversion of the text itself follows other rules after a cast.
    if (value.isConstant && !value.type.isAny(BasicType.null_))
        reading.notImplemented(node, "a cast of a constant to a slice");
    reading.fixedSlice.isCast |= reading.fixedSlice.node == operand;
    reading.fixedSlice.follow(operand, node);
    if (conversionOf(*elaboration, value.type, type) != Match.none)
        return implicitlyConverted(reading, value, type, node);
    const kind = elaboration.kindOf(value.type);
    const isStatic = kind == TypeTable.Kind.staticArray;
    const isArray = isStatic || kind == TypeTable.Kind.dynamicArray;
    const from = isArray ? elaboration.nextOf(value.type) : Type.init;
    const to = elaboration.nextOf(type);
    if (!isArray || from.unqualified != to.unqualified)
        reading.notImplemented(node, "a cast to a slice of other elements");
    const isSafe = isSafeCast(
        reading,
        elaboration.pointerTo(from),
        elaboration.pointerTo(to),
    );
    if (!isSafe)
        reading.findings.safe = Finding.broken;
    if (!isStatic)
        return value.reinterpreted(type);
    const own = elaboration.arrayOf(from);
    return implicitlyConverted(reading, value, own, node).reinterpreted(type);
}
