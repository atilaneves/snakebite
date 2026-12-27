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
import snakebite.language.call.druntimehook: DruntimeHook;


// The value of `new C(a, b)` at `node`.
package Value newValue(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.calls: construct, typeOfConstructed;
    import snakebite.frontends.rules.classes: classWithConstructor, isAbstract;
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.completeness: demandDeclared;
    import snakebite.frontends.rules.constructors: HasArguments;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const typeNode = reading.firstChild(node);
    const written = typeAt(*elaboration, reading.source, typeNode);
    if (written.isNull)
        return reading.invalid;
    const type = written.get;
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case class_:
            break;
        case interface_:
            return reading.invalid;
        case basic, pointer, dynamicArray, staticArray, associativeArray, enum_,
                struct_, union_, functionLiteral, function_, parameter,
                placeholder:
            reading.notImplemented(node, "a `new` of what is no class");
    }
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

    const place = reading.temporary(type);
    stopNext(reading, node, StoppedOperation.newObject);
    writeNewObject(reading, type, place);
    reading.findings.nogc = Finding.broken;
    if (!maker.isNull) {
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


// Writes the code that makes an object of the class `type` with the initial
// value of each field. The frame gets the reference at `place`.
private void writeNewObject(Reading)(
    ref Reading reading,
    in Type type,
    in size_t place,
) {
    static if (Reading.hasCode) {
        import snakebite.backends.bytecode.vm: Arg;
        import snakebite.frontends.rules.classes: hasDestructor;
        import snakebite.frontends.rules.layouts: layoutOfObject;
        import snakebite.language.call.druntimehook:
            initialImageOffset, memoryAttributesOf;
        import snakebite.native.value: TypeFacts;

        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        const layout = layoutOfObject(*elaboration, type);
        const size = reading.reserveTemporary(TypeFacts.pointer);
        reading.loadWord(size, layout.size);
        const attributes = reading.reserveTemporary(TypeFacts.pointer);
        const isDestroyed = hasDestructor(*elaboration, type);
        reading.loadWord(attributes, memoryAttributesOf(isDestroyed));
        const info = reading.reserveTemporary(TypeFacts.pointer);
        reading.loadFixedAddress(info, elaboration.classInfoOf(type));
        enum numArguments = 3;
        // `auto`: the code keeps it.
        auto arguments = elaboration.arguments(numArguments);
        arguments[0] = Arg(size, /*calleeOffset*/ 0, size_t.sizeof);
        arguments[1] = Arg(attributes, /*calleeOffset*/ 0, uint.sizeof);
        arguments[2] = Arg(info, /*calleeOffset*/ 0, size_t.sizeof);
        reading.callNative(
            elaboration.planOf(DruntimeHook.gcMalloc),
            arguments,
            size_t.sizeof,
            place,
        );
        const imageAddress = CodeWriter
            .placeAfter(CodeWriter.placeBehind(info), initialImageOffset);
        reading.copyValue(info, imageAddress, size_t.sizeof);
        reading.copyValue(
            CodeWriter.placeBehind(place),
            CodeWriter.placeBehind(info),
            cast(size_t) layout.size,
        );
    }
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


// The value of the `typeid` at `node`.
package Value typeidValue(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.entities: entityOf, valueOf;

    const operand = reading.firstChild(node);
    const entity = entityOf(reading, operand);
    if (reading.isInvalid)
        return Value.init;
    const isType = !entity.isValue && entity.meaning.isType;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // A type with a qualifier has type information of its own.
    const isClass = isType
        && entity.meaning.type.qualifiers == Qualifiers.none
        && elaboration.kindOf(entity.meaning.type) == TypeTable.Kind.class_;
    if (isClass)
        return infoOfClass(reading, entity.meaning.type, node);
    if (isType)
        reading.notImplemented(node, typeidOfOther);
    const value = valueOf(reading, entity, operand);
    if (reading.isInvalid)
        return Value.init;
    if (elaboration.kindOf(value.type) != TypeTable.Kind.class_)
        reading.notImplemented(node, typeidOfOther);
    return classOfObject(reading, value, node);
}


private enum typeidOfOther = "a `typeid` of what is no class";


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

    if (reading.elaboration.kindOf(object.type) == TypeTable.Kind.interface_)
        stopAtInterface(*reading.elaboration, object.type);
    const type = typeOfInfo(reading, node);
    const place = reading.temporary(type);
    stopNext(reading, node, StoppedOperation.objectMember);
    static if (Reading.hasCode) {
        reading.copyValue(place, reading.placeOf(object), size_t.sizeof);
        reading.loadClassInfo(place, place);
    }
    return Value.ofPlace(place, type);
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
        return value.reinterpreted(type);
    }
    if (conversionOf(*elaboration, value.type, type) != Match.none)
        return value.reinterpreted(type);
    if (!canQualify(value.type.qualifiers, type.qualifiers))
        reading.findings.safe = Finding.broken;
    if (isSameOrBase(*elaboration, type, value.type))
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
    static if (!Reading.hasCode)
        return Value.ofPlace(reading.temporary(type), type);
    else {
        import snakebite.frontends.rules.classes: isFinalClass;
        import snakebite.native.value: TypeFacts;

        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        const place = reading.temporary(type);
        reading.store(value, place);
        const CodeWriter.ClassTest test = {
            object: place,
            objectInfo: reading.reserveTemporary(TypeFacts.pointer),
            targetInfo: reading.reserveTemporary(TypeFacts.pointer),
            result: reading.reserveTemporary(TypeFacts.pointer),
            target: elaboration.classInfoOf(type),
            isFinal: isFinalClass(*elaboration, type),
        };
        reading.castObject(test, elaboration.planOf(DruntimeHook.isBaseOf));
        return Value.ofPlace(place, type);
    }
}
