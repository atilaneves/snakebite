module snakebite.frontends.rules.objects;


// The expressions that make an object of a class, that name one as an object of
// another class, or that ask for its class.
private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.typetable: isClass, Type, TypeTable;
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
                struct_, union_, functionLiteral, placeholder:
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
        construct(
            reading,
            node,
            Value.ofPlace(place, own),
            constructors,
            hasArguments ? HasArguments.yes : HasArguments.no,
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
        import snakebite.native.value: TypeFacts;

        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        const info = reading.reserveTemporary(TypeFacts.pointer);
        reading.loadFixedAddress(info, elaboration.classInfoOf(type));
        // `auto`: the code keeps it.
        auto arguments = elaboration.arguments(/*numArguments*/ 1);
        arguments[0] = Arg(info, /*calleeOffset*/ 0, size_t.sizeof);
        reading.callNative(
            elaboration.planOf(DruntimeHook.newClass),
            arguments,
            size_t.sizeof,
            place,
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
    if (isType && elaboration.kindOf(entity.meaning.type)
            == TypeTable.Kind.class_)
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
    loadInfo(reading, reading.placeOf(object), place);
    return Value.ofPlace(place, type);
}


// Writes the address of the class information of the object that the reference
// at `object` refers to into the frame at `place`.
private void loadInfo(Reading)(
    ref Reading reading,
    in size_t object,
    in size_t place,
) {
    // The first word of the object has the address of its virtual table, and
    // the first word of the table the one of the class information.
    reading.copyValue(place, object, size_t.sizeof);
    foreach (i; 0 .. 2)
        reading.copyValue(
            place,
            CodeWriter.placeBehind(place),
            size_t.sizeof,
        );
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
        canQualify, conversionOf, Match;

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
    if (!from.isClass || !to.isClass) {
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
        import snakebite.backends.bytecode.vm: Arg;
        import snakebite.native.value: TypeFacts;

        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        const place = reading.temporary(type);
        reading.store(value, place);
        CodeWriter.PendingJumps isDone;
        reading.addPending(
            isDone,
            reading.branch(/*jumpWhen*/ false, place, size_t.sizeof),
        );
        const own = reading.reserveTemporary(TypeFacts.pointer);
        loadInfo(reading, place, own);
        const target = reading.reserveTemporary(TypeFacts.pointer);
        reading.loadFixedAddress(target, elaboration.classInfoOf(type));
        // `auto`: the code keeps them.
        auto arguments = elaboration.arguments(/*numArguments*/ 2);
        arguments[0] = Arg(own, /*calleeOffset*/ 0, size_t.sizeof);
        arguments[1] = Arg(target, /*calleeOffset*/ 0, size_t.sizeof);
        // It says whether the second class is the first one or a base of it.
        reading.callNative(
            elaboration.planOf(DruntimeHook.isBaseOf),
            arguments,
            int.sizeof,
            own,
        );
        reading.addPending(
            isDone,
            reading.branch(/*jumpWhen*/ true, own, int.sizeof),
        );
        reading.loadWord(place, /*null*/ 0);
        reading.resolveHere(isDone);
        return Value.ofPlace(place, type);
    }
}
