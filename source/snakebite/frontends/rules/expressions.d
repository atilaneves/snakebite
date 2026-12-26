module snakebite.frontends.rules.expressions;


private:


import snakebite.frontends.rules.appends: appendAssignment;
import snakebite.frontends.rules.arrayliterals: literalOf, literalValue;
import snakebite.frontends.rules.arrays: elementsAssignment;
import snakebite.frontends.rules.assignments:
    assignment, compoundAssignment, Kept, step;
import snakebite.frontends.rules.calls: callValue;
import snakebite.frontends.rules.conditions:
    conditionalValue, logical, negation;
import snakebite.frontends.rules.conversions: conversionsAfterCast;
import snakebite.frontends.rules.entities:
    entityOf, sliceOfArray, slotValue, valueOf;
import snakebite.frontends.rules.floating: floatingCast, isLossless;
import snakebite.frontends.rules.news: convertsAsNew, newValue;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.operators: binaryValue, unaryValue;
import snakebite.frontends.rules.reading: unplaced;
import snakebite.frontends.rules.structinfos: initialSymbol, isInitialSymbol;
import snakebite.frontends.rules.typeids: typeidValue;
import snakebite.frontends.rules.types: factsOf;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value:
    Addressable, doubted, EnumTarget, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, CastParts, isFloating, isIntegerOrVoid, isNumberOrVoid, Node,
    Operator;
import std.typecons: nullable, Nullable;


// Reads the expression at `node` and writes its code. The result is where the
// value is.
package Value expression(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.failure.report: internalFailure;
    import std.conv: text;

    if (reading.isInvalid)
        return Value.init;
    const wanted = reading.takeWanted;
    const item = reading.node(node);
    final switch (item.kind) with (Node.Kind) {
        case integer:
            return Value.ofConstant(reading.literalOf(item), item.type);
        case boolean:
            return Value.ofConstant(item.truth, BasicType.bool_);
        case assign:
            return assigned(reading, node, Kept.newValue);
        case conditional:
            return conditionalValue(reading, node, wanted);
        case andAnd, orOr:
            return logical(reading, node);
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
                : knownAt(reading, node);
        case new_:
            return newValue(reading, node);
        case dollar:
            return reading.dollar.isUsable
                ? reading.dollar
                : knownAt(reading, node);
        case slot:
            return slotValue(reading, node);
        case name, dot, index, slice, moduleScope, instance, addressOf,
                dereference:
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
                gotoCase, label, foreach_, foreachReverse, return_, plainName,
                with_, typeKeyword, templateRecord, importedName, localImport,
                foreachForm, variableRecord, alias_, enumConstant, enumType,
                enumMember, successor, aggregate, field, template_,
                templateParameter, aliasAssign, staticVariable, staticIf,
                staticForeach, staticAssert, assert_:
        case Node.Kind.expression:
            internalFailure(text(item.kind, " is not an expression"));
    }
}


// Writes the assignment at `node` and gives the value that `kept` says.
package Value assigned(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Kept kept,
) {
    const operator = reading.node(node).operator;
    if (operator == Operator.concatenate)
        return appendAssignment(reading, node);
    if (operator != Operator.none)
        return compoundAssignment(reading, node, kept);
    const target = reading.node(reading.firstChild(node));
    return target.kind == Node.Kind.slice
        ? elementsAssignment(reading, node)
        : assignment(reading, node, kept);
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
    return value;
}


// Stops at the expression at `node` when no function can have its value.
package void checkRunnable(Reading)(
    ref Reading reading,
    in Value value,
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


// As `expression`, for an operand: an expression with no value is an error.
package Value anyOperand(Reading)(ref Reading reading, in NodeIndex node) {
    const value = expression(reading, node);
    return value.isUsable ? value : reading.invalid;
}


// As `anyOperand`, for an operand of an operator on integers.
package Value operand(Reading)(ref Reading reading, in NodeIndex node) {
    const value = anyOperand(reading, node);
    if (!reading.isInvalid && !value.isInteger)
        reading.notImplemented(
            node,
            "an operator on a value that is not an integer",
        );
    return value;
}


// Reads the operand at `node`, whose value has a place that stays when more
// code is written.
package Value lastOperand(Reading)(ref Reading reading, in NodeIndex node) {
    return reading.settled(operand(reading, node));
}


// As `lastOperand`, for an operand that is a number.
package Value lastNumber(Reading)(ref Reading reading, in NodeIndex node) {
    const value = anyOperand(reading, node);
    if (!reading.isInvalid && !value.isNumber)
        reading.notImplemented(
            node,
            "an operator on a value that is not a number",
        );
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

    if (reading.node(node).kind == Node.Kind.arrayLiteral) {
        const literal = literalOf(reading, node, type);
        if (!literal.isNull)
            return literal.get;
    }
    // `auto`: a result gets more conversions.
    auto value = reading.readFolded(node, () => anyOperand(reading, node));
    // When the value of a result does not convert, dmd tries a cast to the
    // `immutable` form of its type. For a cast the type is enough.
    if (isReturned && value.isInteger)
        value = asResult(value);
    return implicitlyConverted(reading, value, type, node);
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
    const isInteger = isPlainInteger(type);
    if (isInteger && value.isConstant && reading.elaboration
            .kindOf(value.type) == TypeTable.Kind.enum_) {
        if (value.isChoice)
            reading.notImplemented(node, "this conversion of a value");
        // The value of the constant decides, as for one with no enum.
        const values = reading.elaboration.valuesOf(value.type);
        if (isPlainInteger(values)) {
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
    import snakebite.frontends.rules.pointers: sliceOfBytes;
    import snakebite.frontends.rules.strings: convertedText;
    import snakebite.frontends.rules.value: Conversions, Targets;
    import snakebite.frontends.rules.typeconversions:
        conversionOf, Match, withNoQualifiers;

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
        const plain =
            value.reinterpreted(elaboration.nextOf(value.type));
        return implicitlyConverted(reading, plain, type, node);
    }
    if (match == Match.none && value.isFloating && isPlainInteger(type)) {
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
        if (reading.node(node).kind == Node.Kind.conditional)
            reading.notImplemented(node, "the arms of a `?:` as an integer");
    }
    const isNew = reading.node(node).kind == Node.Kind.new_;
    if (match == Match.none
            && !(isNew && convertsAsNew(reading, value.type, type, node))) {
        // A new value can become `immutable`, dmd looks for an enum in the
        // operands of an expression, and a slice with a known length can become
        // a static array. D converts each arm of a `?:` that has string
        // literals.
        const isUnclear = (to == TypeTable.Kind.enum_ && !value.isInteger
                && canHaveEnum(reading.node(node)))
            || (from == TypeTable.Kind.dynamicArray
                && reading.node(node).kind == Node.Kind.conditional)
            || (from == to
                && withNoQualifiers(*elaboration, value.type)
                    == withNoQualifiers(*elaboration, type))
            || (from == TypeTable.Kind.staticArray && !value.hasAddress)
            || canBeUnique(reading, value, type, node)
            || isSliceOfLiteral(reading, value, type, node);
        const isUnknown =
            to == TypeTable.Kind.staticArray || (!isNew && isUnclear);
        if (isUnknown && !value.type.isAny(BasicType.void_))
            reading.notImplemented(node, "this conversion of a value");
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
    if (from == to && to == TypeTable.Kind.dynamicArray
            && elaboration.nextOf(type).isAny(BasicType.void_))
        return sliceOfBytes(reading, value, type, node);
    if (from != to)
        reading.notImplemented(node, "this conversion of a value");
    return value.reinterpreted(type);
}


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
        case integer, boolean, slot, name, dot, call, index, string_, null_,
                floating_, fileName, lineNumber, typeid_, new_:
            return false;
        case binary:
            return item.operator.isBitwise;
        case unary, conditional, cast_, comma, assign, prefixStep, postfixStep,
                not, andAnd, orOr, addressOf, dereference, moduleScope,
                instance, slice, arrayLiteral, dollar, functionLiteral, missing,
                is_, traits, namedArgument, basicType, obsoleteType, qualified,
                pointer, functionType, parameterType, typeof_, vector:
            return true;
        case parameter, absent, break_, continue_, breakTo, continueTo, goto_,
                gotoDefault, variable, uninitialized, compound, if_, while_,
                do_, for_, switch_, finalSwitch, case_, caseRange, default_,
                gotoCase, label, foreach_, foreachReverse, return_, plainName,
                with_, typeKeyword, templateRecord, importedName, localImport,
                foreachForm, variableRecord, alias_, enumConstant, enumType,
                enumMember, successor, aggregate, field, template_,
                templateParameter, aliasAssign, staticVariable, staticIf,
                staticForeach, staticAssert, assert_:
        case Node.Kind.expression:
            internalFailure(text(item.kind, " is not an expression"));
    }
}


// The value `value` as one of `type`, which is not `void`.
package Value castTo(Reading)(
    ref Reading reading,
    in Value value,
    in BasicType type,
) {
    import snakebite.language.operators.integral: integralCast;
    import snakebite.native.value: CastKind;

    if (!value.isUsable)
        return value;
    if (value.basic == type)
        return value.type.isBasic ? value : withoutType(value);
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
private Value withoutType(in Value value) @safe @nogc nothrow pure {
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
    in Value value,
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
    import snakebite.frontends.rules.conversions: enumTargetAfterCast;
    import snakebite.frontends.rules.discards: discarded;
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.pointers:
        asWord, isPointerOrNull, isSafeCast;
    import snakebite.frontends.rules.statements: qualifiersOfInferred;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    const parts = reading.parts!CastParts(node);
    const qualifiers = qualifiersOfInferred(reading.source, parts.type);
    // `auto`: with no type in the text, the value gives it.
    auto type = qualifiers.isNull
        ? typeAt(*reading.elaboration, reading.source, parts.type)
        : Nullable!Type.init;
    if (type.isNull && qualifiers.isNull)
        return reading.invalid;
    if (!type.isNull && type.get.isAny(BasicType.void_)) {
        discarded(reading, parts.operand);
        return Value.init;
    }
    const value = anyOperand(reading, parts.operand);
    if (reading.isInvalid)
        return Value.init;
    // `cast()` takes each qualifier of the value itself away.
    if (!qualifiers.isNull)
        type = reading.elaboration
            .qualified(value.type.unqualified, qualifiers.get).nullable;
    // It is the same variable, if it is one: see `castExpIsLvalue` of dmd.
    if (value.type.unqualified == type.get.unqualified) {
        const converts = conversionOf(
            *reading.elaboration,
            value.type,
            type.get,
        ) != Match.none;
        if (!converts)
            reading.findings.safe = Finding.broken;
        // Not `auto`, which is `const` here: it gets the type.
        Value same = value.withKeptType;
        if (value.isInteger)
            same.conversions.enum_ = enumTargetAfterCast(value, type.get);
        same.type = type.get;
        return same;
    }
    if (type.get.isAny(BasicType.bool_) && isPointerOrNull(reading, value))
        return castTo(reading, value.asWord, BasicType.bool_);
    if (isPointerOrNull(reading, value) && reading.elaboration
            .kindOf(type.get) == TypeTable.Kind.pointer) {
        if (!isSafeCast(reading, value.type, type.get))
            reading.findings.safe = Finding.broken;
        addPointerCast(reading, value.type, type.get, node);
        return value.reinterpreted(type.get);
    }
    if (reading.elaboration.kindOf(type.get) == TypeTable.Kind.dynamicArray)
        return castToSlice(reading, value, type.get, node);
    const basic = type.get.basicOfValues;
    if (!value.isNumber || !basic.isNumberOrVoid)
        reading.notImplemented(node, "a cast that is not one of numbers");
    if (value.isFloating || basic.isFloating)
        reading.unrounded = node;
    // `auto`: it gets the qualifiers.
    auto result = castTo(reading, value, basic);
    result.type = type.get;
    result.addressable = Addressable.no;
    if (value.isInteger && result.isInteger)
        result.conversions.enum_ = enumTargetAfterCast(value, type.get);
    return result;
}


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


// The cast of `value` to the slice `type` at `node`.
private Value castToSlice(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.pointers: isSafeCast;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // A later conversion of the text itself follows other rules after a cast.
    if (value.isConstant && !value.type.isAny(BasicType.null_))
        reading.notImplemented(node, "a cast of a constant to a slice");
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
