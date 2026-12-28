module snakebite.frontends.rules.objects;


// The expressions that make an object of a class, that name one as an object of
// another class, or that ask for its class.
private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.typetable: isClassOrInterface, Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Qualifiers;
import snakebite.language.call.druntimehook: DruntimeHook, ObjectMember;


// The value of the `new` at `node`, whose type, at `typeNode`, is the class
// `type`.
package Value newObject(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex typeNode,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.calls:
        callOfObject, construct, typeOfConstructed;
    import snakebite.frontends.rules.classes: classWithConstructor, isAbstract;
    import snakebite.frontends.rules.completeness: demandDeclared;
    import snakebite.frontends.rules.constructors:
        HasArguments, stopAtQualified;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    demandDeclared(*elaboration, reading.source, node, type);
    if (isAbstract(*elaboration, type))
        return reading.invalid;
    const hasArguments =
        !reading.source.childrenAfter(node, typeNode).empty;
    const maker = classWithConstructor(*elaboration, type);
    const isOwn = !maker.isNull && maker.get == type.unqualified;
    // The constructor that D makes has no parameters.
    if (hasArguments && !isOwn)
        return reading.invalid;

    stopNext(reading, node, StoppedOperation.newObject);
    // dmd makes one instance for a class with and without qualifiers.
    const Type[1] types = [type.unqualified];
    const Value[0] none;
    const object =
        callOfObject(reading, node, ObjectMember._d_newclassT, types, none);
    if (reading.isInvalid)
        return Value.init;
    const place = reading.owned(object).place;
    reading.findings.nogc = Finding.broken;
    if (!maker.isNull) {
        stopAtQualified(reading, maker.get, node);
        const constructors = memberOf(
            *elaboration,
            maker.get,
            Identifiers.WellKnown.__ctor_,
            reading.source,
            node,
        );
        const own = typeOfConstructed(reading, node, type, constructors);
        const given = hasArguments ? HasArguments.yes : HasArguments.no;
        construct(
            reading,
            node,
            Value.ofPlace(place, own),
            constructors,
            given,
        );
    }
    reading.addEffect;
    return reading.isInvalid ? Value.init : Value.ofPlace(place, type);
}


// The value of `super` at `node`: `this` as an object of the base class.
package Value superValue(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.classes: baseOf;
    import snakebite.frontends.rules.entities: thisValue;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const this_ = thisValue(reading, node);
    if (this_.isNull)
        return reading.invalid;
    const own = this_.get.type;
    if (elaboration.kindOf(own) != TypeTable.Kind.class_)
        return reading.invalid;
    const base = baseOf(*elaboration, own);
    return base.isNull
        ? reading.invalid
        : this_.get.reinterpreted(
            elaboration.qualified(base.get, own.qualifiers),
        );
}


// The class information of the class `type`, which the expression at `node`
// names.
package Value infoOfClass(Reading)(
    ref Reading reading,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.classes: stopAtInterface;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (elaboration.kindOf(type) == TypeTable.Kind.interface_)
        stopAtInterface(*elaboration, type);
    const result = typeOfInfo(reading, node);
    const place = reading.temporary(result);
    stopNext(reading, node, StoppedOperation.objectMember);
    static if (Reading.hasCode)
        reading.loadFixedAddress(place, elaboration.classInfoOf(type));
    return Value.ofPlace(place, result);
}


// The class information that the object `object` has. The expression at `node`
// asks for it.
package Value classOfObject(Reading)(
    ref Reading reading,
    in Value object,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.classes: stopAtInterface;
    import snakebite.frontends.rules.downcasts: isOfRemoved;
    import snakebite.frontends.rules.value: Addressable;

    if (reading.elaboration.kindOf(object.type) == TypeTable.Kind.interface_)
        stopAtInterface(*reading.elaboration, object.type);
    if (object.isDowncast.isOfRemoved)
        reading.notImplemented(node, "the class of an object after two casts");
    const type = typeOfInfo(reading, node);
    const place = reading.temporary(type);
    stopNext(reading, node, StoppedOperation.objectMember);
    static if (Reading.hasCode) {
        reading.copyValue(place, reading.placeOf(object), size_t.sizeof);
        reading.loadClassInfo(place, place);
    }
    // `auto`: it gets what the rules know of it.
    auto result = Value.ofPlace(place, type);
    // For dmd it is a variable in the virtual table.
    result.addressable = Addressable.unknown;
    return result;
}


// The type of class information. The expression at `node` needs it.
private Type typeOfInfo(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.classes: classOfObjectModule;

    const type = classOfObjectModule(
        *reading.elaboration,
        Identifiers.WellKnown.TypeInfo_Class_,
    );
    if (type.isNull)
        reading.notImplemented(
            node,
            "class information when the module `object` has no type for it",
        );
    return type.get;
}


// The value of a cast at `node` of `value` to `type`, one of which is a class.
package Value classCast(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value value,
    in Type type,
) {
    import snakebite.frontends.rules.classes: isSameOrBase, stopAtInterface;
    import snakebite.frontends.rules.downcasts:
        asObjectOf, asPointer, isCastOfArms;
    import snakebite.frontends.rules.typeconversions:
        canQualify, conversionOf, isArithmetic, Match;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const from = elaboration.kindOf(value.type);
    const to = elaboration.kindOf(type);
    if (from == TypeTable.Kind.interface_)
        stopAtInterface(*elaboration, value.type);
    if (to == TypeTable.Kind.interface_)
        stopAtInterface(*elaboration, type);
    if (value.type.isAny(BasicType.null_))
        return Value.ofInitial(type);
    // D takes an object as a condition, but it has no cast to a number.
    if (type.isBasic && type.basic.isArithmetic)
        return reading.invalid;
    if (!from.isClassOrInterface || !to.isClassOrInterface) {
        const isPointer = from == TypeTable.Kind.pointer
            || to == TypeTable.Kind.pointer;
        if (!isPointer)
            reading.notImplemented(node, "this cast of a class");
        reading.findings.safe = Finding.broken;
        stopNext(reading, node, StoppedOperation.pointerCast);
        // `auto`: it gets what the rules know of it.
        auto result = value.reinterpreted(type);
        result.isDowncast = value.isDowncast.asPointer;
        return result;
    }
    if (conversionOf(*elaboration, value.type, type) != Match.none)
        return asObjectOf(reading, value, type, node);
    if (!canQualify(value.type.qualifiers, type.qualifiers))
        reading.findings.safe = Finding.broken;
    if (isSameOrBase(*elaboration, type, value.type))
        return asObjectOf(reading, value, type, node);
    if (isCastOfArms(reading, node))
        return value.reinterpreted(type);
    if (!isSameOrBase(*elaboration, value.type, type))
        reading.notImplemented(node, "a cast between classes that share none");
    stopNext(reading, node, StoppedOperation.objectMember);
    return checkedCast(reading, value, type);
}


// `value` as a reference to an object of the class `type`, which derives from
// the class of `value`, or `null` when the object is not one of that class.
private Value checkedCast(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
) {
    // It is a call of druntime.
    reading.addHidden;
    static if (!Reading.hasCode)
        return Value.ofPlace(reading.temporary(type), type);
    else {
        import snakebite.frontends.rules.classes: isFinalClass;
        import snakebite.frontends.rules.downcasts: Downcast, IsDowncast;
        import snakebite.native.value: TypeFacts;

        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        const operand = reading.owned(value);
        const place = reading.temporary(type);
        reading.store(operand, place);
        const CodeWriter.ClassTest test = {
            object: place,
            objectInfo: reading.reserveTemporary(TypeFacts.pointer),
            targetInfo: reading.reserveTemporary(TypeFacts.pointer),
            result: reading.reserveTemporary(TypeFacts.pointer),
            target: elaboration.classInfoOf(type),
            isFinal: isFinalClass(*elaboration, type),
        };
        reading.castObject(test, elaboration.planOf(DruntimeHook.isBaseOf));
        reading.downcasts ~= Downcast(place, operand);
        // `auto`: it gets what the rules know of it.
        auto result = Value.ofPlace(place, type);
        result.isDowncast = IsDowncast.yes;
        return result;
    }
}
