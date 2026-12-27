module snakebite.frontends.rules.expressions;


private:


import snakebite.frontends.rules.arrays: elementsAssignment, literalOf;
import snakebite.frontends.rules.assignments:
    assignment, compoundAssignment, Kept, step, usedAssignment;
import snakebite.frontends.rules.calls: callValue;
import snakebite.frontends.rules.conditions:
    conditionalValue, logical, negation;
import snakebite.frontends.rules.conversions: conversionsAfterCast;
import snakebite.frontends.rules.entities: entityOf, sliceOfArray, valueOf;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
import snakebite.frontends.rules.mixins: unmixed;
import snakebite.frontends.rules.operators:
    binaryValue, operatorOnOther, typedOnly, unaryValue;
import snakebite.frontends.rules.reading: unplaced;
import snakebite.frontends.rules.types: factsOf;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: doubted, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, CastParts, isOfFunctions, Node, Operator, Qualifiers;


package enum literalInExpression = "an array literal in an expression";


// Reads the expression at `node` and writes its code. The result is where the
// value is.
package Value expression(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.checking: stopAtTemplateIn;
    import snakebite.frontends.rules.mixins: readPart;
    import snakebite.frontends.rules.objects:
        newValue, superValue, typeidValue;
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
        case new_:
            return newValue(reading, node);
        case super_:
            return superValue(reading, node);
        case typeid_:
            return typeidValue(reading, node);
        case comma:
            // D does not permit the use of the value of a comma expression.
            return reading.invalid;

        case dollar:
            return reading.dollar.isUsable
                ? reading.dollar
                : knownAt(reading, node);
        case name, lateName, slot, dot, index, slice, moduleScope, instance,
                addressOf, dereference, traits:
            return valueOf(reading, entityOf(reading, node), node);
        case arrayLiteral:
            reading.notImplemented(node, literalInExpression);
        case null_, otherLiteral, string_, functionLiteral, missing, is_,
                basicType, obsoleteType, qualified, namedArgument, pointer,
                typeof_, vector:
            return knownAt(reading, node);

        case parameter, absent, break_, continue_, variable, uninitialized,
                compound, if_, while_, do_, for_, return_, plainName, with_,
                typeKeyword, templateRecord, importedName, fullImport, message,
                foreachForm, alias_, enumConstant, enumType, enumMember,
                aggregate, bases, field, template_,
                templateParameter, aliasAssign, staticIf, staticForeach,
                staticAssert, assert_, expansion, templateMixin:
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
    if (reading.node(node).operator != Operator.none)
        return compoundAssignment(reading, node, kept);
    const target = reading.node(reading.firstChild(node));
    if (target.kind == Node.Kind.slice)
        return elementsAssignment(reading, node, kept);
    return kept == Kept.none
        ? assignment(reading, node, kept)
        : usedAssignment(reading, node);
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


// Stops when the constant `value` of the expression at `node` is one that a
// program cannot use as a whole yet.
package void checkConstant(Reading)(
    ref Reading reading,
    in Value value,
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
        case basic, pointer, associativeArray, enum_, class_, interface_,
                functionLiteral, placeholder:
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


// As `expression`, for an operand: an expression with no value is an error.
package Value anyOperand(Reading)(ref Reading reading, in NodeIndex node) {
    const value = expression(reading, node);
    return value.isUsable ? value : reading.invalid;
}


// As `anyOperand`, where D refuses a type. Some operators take one as a value
// of that type.
package Value valueOperand(Reading)(ref Reading reading, in NodeIndex node) {
    if (!reading.node(node).canBeType)
        return anyOperand(reading, node);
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
    return value.isUsable ? value : reading.invalid;
}


// As `anyOperand`, for an operand of an operator on integers.
package Value operand(Reading)(ref Reading reading, in NodeIndex node) {
    const value = anyOperand(reading, node);
    if (!reading.isInvalid && !value.isInteger)
        reading.notImplemented(node, operatorOnOther);
    return value;
}


// Reads the operand at `node`, whose value has a place that stays when more
// code is written.
package Value lastOperand(Reading)(ref Reading reading, in NodeIndex node) {
    return reading.settled(operand(reading, node));
}


// Reads the expression at `node` and converts it to `type` as D does with no
// cast.
package Value converted(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.mixins: readPart;

    const kind = reading.node(node).kind;
    if (kind == Node.Kind.mixedPart)
        return readPart!converted(reading, node, Value.init, type);
    if (kind == Node.Kind.arrayLiteral) {
        const literal = literalOf(reading, node, type);
        if (!literal.isNull)
            return literal.get;
    }
    return implicitlyConverted(
        reading,
        foldedOperand(reading, node),
        type,
        node,
    );
}


// Reads the expression at `node` as D does when it converts the value.
package Value foldedOperand(Reading)(ref Reading reading, in NodeIndex node) {
    return reading.readFolded(node, () => valueOperand(reading, node));
}


// The value `value` of the expression at `node`, converted to `type` as D does
// with no cast.
package Value implicitlyConverted(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.conversions: implicitConversion;
    import snakebite.frontends.rules.value: Targets;

    if (reading.isInvalid)
        return Value.init;
    if (value.type == type)
        return value;
    const isInteger = type.isNumber;
    // D knows the value of a constant of an enum, as of any other constant.
    if (isInteger && value.isConstant && !value.type.isBasic) {
        const values = reading.elaboration.valuesOf(value.type);
        if (values.isNumber) {
            if (value.isChoice)
                reading.notImplemented(node, otherConversion);
            return implicitlyConverted(
                reading,
                Value.ofConstant(value.constant, values.basic),
                type,
                node,
            );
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


// As above, when `value` or the result is not an integer.
private Value otherConverted(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.classes: isSameOrBase;
    import snakebite.frontends.rules.strings: convertedText;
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
    const from = elaboration.kindOf(value.type);
    const to = elaboration.kindOf(type);
    const match = conversionOf(*elaboration, value.type, type);
    if (match == Match.none) {
        // A new value can become `immutable`, a constant can become an enum,
        // and a slice with a known length a static array. D converts each arm
        // of a `?:` that has string literals.
        // A variable that can change is none of these.
        const isVariable = value.hasAddress && !value.isConstant
            && value.type.qualifiers == Qualifiers.none;
        const isChoice = from == TypeTable.Kind.dynamicArray
            && reading.node(unmixed(reading, node)).kind
                == Node.Kind.conditional;
        // An assignment to a static array takes each array.
        const isOfBase = from.isClassOrInterface && to.isClassOrInterface
            && isSameOrBase(*elaboration, type, value.type);
        const isUnknown = to == TypeTable.Kind.staticArray || isChoice
            || (!isVariable && (to == TypeTable.Kind.enum_ || isOfBase
            || (from == to
                && withNoQualifiers(*elaboration, value.type)
                    == withNoQualifiers(*elaboration, type))
            || (from == TypeTable.Kind.staticArray && !value.hasAddress)));
        if (isUnknown && !value.type.isAny(BasicType.void_))
            reading.notImplemented(node, otherConversion);
        return reading.invalid;
    }
    if (Reading.hasCode && !elaboration.isOfFunctions(type))
        reading.notImplemented(node, "a conversion to this type");
    if (value.type.isAny(BasicType.null_))
        return Value.ofInitial(type);
    if (from == TypeTable.Kind.staticArray
            && to == TypeTable.Kind.dynamicArray) {
        if (elaboration.nextOf(type).isAny(BasicType.void_))
            reading.notImplemented(node, "a conversion to `void[]`");
        return sliceOfArray(reading, value, node).reinterpreted(type);
    }
    static if (!Reading.hasCode)
        if (!value.isConstant)
            return typedOnly(reading, type);
    if (from != to || (to == TypeTable.Kind.dynamicArray
            && elaboration.nextOf(type).isAny(BasicType.void_)))
        reading.notImplemented(node, otherConversion);
    return value.reinterpreted(type);
}


private enum otherConversion = "this conversion of a value";


// The value `value` as one of `type`, which is not `void`.
package Value castTo(Reading)(
    ref Reading reading,
    in Value value,
    in BasicType type,
) {
    import snakebite.language.operators.integral: integralCast;
    import snakebite.native.value: CastKind;

    if (!value.isUsable || value.basic == type)
        return value;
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
    import snakebite.frontends.rules.checking: stopAtTemplate;
    import snakebite.frontends.rules.discards: discarded;
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.pointers:
        asWord, isPointerOrNull, isSafeCast;
    import snakebite.frontends.rules.objects: classCast;
    import snakebite.frontends.rules.typetable: isClassOrInterface;

    const parts = reading.parts!CastParts(node);
    const type = typeAt(*reading.elaboration, reading.source, parts.type);
    if (type.isNull)
        return reading.invalid;
    if (type.get.isAny(BasicType.void_)) {
        discarded(reading, parts.operand);
        stopAtTemplate(reading, parts.operand);
        return Value.init;
    }
    const value = valueOperand(reading, parts.operand);
    if (reading.isInvalid)
        return Value.init;
    if (value.type == type.get) {
        // `auto`: it gets what the rules know of the address.
        auto same = value.reinterpreted(type.get);
        same.addressable = value.addressable.doubted;
        return same;
    }
    const from = reading.elaboration.kindOf(value.type);
    const isOfClass = from.isClassOrInterface
        || reading.elaboration.kindOf(type.get).isClassOrInterface;
    const isCondition = type.get.isAny(BasicType.bool_)
        && isPointerOrNull(reading, value);
    if (isCondition)
        return castTo(reading, value.asWord, BasicType.bool_);
    if (isOfClass)
        return classCast(reading, node, value, type.get);
    if (isPointerOrNull(reading, value) && reading.elaboration
            .kindOf(type.get) == TypeTable.Kind.pointer) {
        if (!isSafeCast(reading, value.type, type.get))
            reading.findings.safe = Finding.broken;
        stopNext(reading, node, StoppedOperation.pointerCast);
        return value.reinterpreted(type.get);
    }
    const isInteger = type.get.isBasic && type.get.basic.isOfFunctions;
    if (!value.isInteger || !isInteger)
        reading.notImplemented(node, castOfOther);
    // `auto`: it gets the qualifiers.
    auto result = castTo(reading, value, type.get.basic);
    result.type = type.get;
    result.addressable = value.addressable.doubted;
    return result;
}


package enum castOfOther = "a cast that is not one of integers";
