module snakebite.frontends.rules.news;


private:


import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.reading: Wanted;
import snakebite.frontends.rules.typetable: isClassOrInterface, Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Children, IndexParts, Node, Qualifiers;
import snakebite.language.call.druntimehook: ObjectMember;


// `new T`, `new T(a)` or `new T[a]` at `node`.
package Value newValue(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.objects: newObject;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const typeNode = reading.firstChild(node);
    // `new const int[3]` is a new `const(int)[]`.
    auto qualifiers = Qualifiers.none;
    // Not `auto`, which is `const` here: it goes to the type without them.
    NodeIndex plainNode = typeNode;
    while (reading.node(plainNode).kind == Node.Kind.qualified) {
        qualifiers |= reading.node(plainNode).qualifiers;
        plainNode = reading.firstChild(plainNode);
    }
    if (reading.node(plainNode).kind == Node.Kind.index) {
        // D reads `new int[2](3)` as a call of the array.
        if (!reading.source.childrenAfter(node, typeNode).empty)
            return reading.invalid;
        const parts = reading.parts!IndexParts(plainNode);
        if (isType(reading, parts.index))
            reading.notImplemented(node, "a new associative array");
        const element = typeAt(*elaboration, reading.source, parts.base);
        if (element.isNull)
            return reading.invalid;
        const type =
            elaboration.arrayOf(elaboration.qualified(element.get, qualifiers));
        return newArray(reading, node, type, parts.index);
    }
    const type = typeAt(*elaboration, reading.source, typeNode);
    if (type.isNull)
        return reading.invalid;
    // `auto`: a loop goes over it.
    auto arguments = reading.source.childrenAfter(node, typeNode);
    foreach (argument; arguments.save)
        if (reading.node(argument).kind == Node.Kind.namedArgument)
            reading.notImplemented(node, "a `new` with a named argument");
    final switch (elaboration.kindOf(type.get)) with (TypeTable.Kind) {
        case basic:
            // These have no values.
            if (type.get.isAny(BasicType.void_))
                return reading.invalid;
            if (type.get.isAny(BasicType.noreturn_))
                reading.notImplemented(node, "a new `noreturn`");
            return newScalar(reading, node, type.get, arguments);
        case pointer, enum_:
            return newScalar(reading, node, type.get, arguments);
        case struct_, union_:
            return newStruct(reading, node, typeNode, type.get);
        case dynamicArray:
            return newArrayWith(reading, node, type.get, arguments);
        case class_:
            return newObject(reading, node, typeNode, type.get);
        case associativeArray:
            reading.notImplemented(node, "a new associative array");
        case staticArray, function_, interface_:
            return reading.invalid;
        case functionLiteral, delegate_, parameter, placeholder:
            reading.notImplemented(node, "a `new` of this type");
    }
}


// Whether D converts the `new` at `node`, of the type `from`, to `type` because
// nothing else refers to what is new: only the qualifiers are different
// (`visitNew` of `dcast.d` of dmd). No conversion of the types alone applies.
package bool convertsAsNew(Reading)(
    ref Reading reading,
    in Type from,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.layouts: hasPointers;
    import snakebite.frontends.rules.traits: startsAsZero;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const match = conversionOf(
        *elaboration,
        elaboration.qualified(from, Qualifiers.immutable_),
        elaboration.qualified(type, Qualifiers.immutable_),
    );
    if (match == Match.none)
        return false;
    // The constructor and the initial value of each field decide.
    if (elaboration.kindOf(from).isClassOrInterface)
        reading.notImplemented(node, "this conversion of a value");
    if (elaboration.nextOf(type).qualifiers & Qualifiers.inout_)
        return false;
    const item = elaboration.nextOf(from);
    // The initial value and the arguments have to convert too. Without a
    // pointer in them, they do.
    if (!hasPointers(*elaboration, item))
        return true;
    const isArray =
        elaboration.kindOf(from) == TypeTable.Kind.dynamicArray;
    const typeNode = reading.firstChild(node);
    const isInitial =
        isArray || reading.source.childrenAfter(node, typeNode).empty;
    if (!isInitial || !startsAsZero(*elaboration, reading.source, node, item))
        reading.notImplemented(node, "this conversion of a value");
    return true;
}


// Whether the expression at `node` is a type and no value.
private bool isType(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    final switch (reading.node(node).kind) with (Node.Kind) {
        case basicType, obsoleteType, qualified, pointer, functionType,
                parameterType, typeof_, vector:
            return true;
        case name, lateName, slot, moduleScope, dot, instance, index, slice,
                traits, mixedPart:
            return meaningOf(*reading.elaboration, reading.source, node).isType;
        case integer, boolean, null_, floating_, string_, dollar,
                functionLiteral, binary, unary, conditional, cast_, andAnd,
                orOr, not, assign, prefixStep, postfixStep, comma, call,
                addressOf, dereference, arrayLiteral, is_, typeid_, fileName,
                lineNumber, new_, super_, missing, namedArgument:
        // None of these is an expression.
        case parameter, absent, break_, continue_, variable, uninitialized,
                compound, if_, while_, do_, for_, with_, return_, throw_,
                plainName,
                typeKeyword, templateRecord, importedName, attribute,
                fullImport, message, foreachForm, variableRecord, breakTo,
                continueTo, goto_, gotoDefault, switch_, finalSwitch, case_,
                caseRange, default_, gotoCase, label, foreach_, staticVariable,
                alias_, enumConstant, enumType, enumMember, successor,
                aggregate, field, template_, templateParameter, aliasAssign,
                staticIf, staticForeach, staticAssert, assert_, expansion,
                templateMixin, bases,
                scopeGuard, tryFinally:
        case Node.Kind.expression:
            return false;
    }
}


// `new T[](a)`, where `type` is `T[]`.
private Value newArrayWith(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
    Children lengths,
) {
    import std.range: walkLength;

    if (lengths.empty)
        return reading.invalid;
    const element = reading.elaboration.nextOf(type);
    if (lengths.save.walkLength == 1)
        return newArray(reading, node, type, lengths.front);
    if (reading.elaboration.kindOf(element) != TypeTable.Kind.dynamicArray)
        return reading.invalid;
    reading.notImplemented(node, "a new array of arrays with their lengths");
}


// An array of the type `type`, with the length that the expression at
// `lengthNode` is.
private Value newArray(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
    in NodeIndex lengthNode,
) {
    import snakebite.frontends.rules.aggregates: hasDefault;
    import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
    import snakebite.frontends.rules.expressions: checkRunnable, converted;

    stopNext(reading, node, StoppedOperation.druntimeFunction);
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const element = elaboration.nextOf(type);
    checkRunnable(reading, Value.ofInitial(type), node);
    if (!hasDefault(*elaboration, element))
        return reading.invalid;
    const length = converted(reading, lengthNode, Type(BasicType.ulong_));
    if (reading.isInvalid)
        return Value.init;
    // dmd refuses a negative one.
    if (length.isConstant && cast(long) length.constant < 0)
        return reading.invalid;
    if (element.unqualified == Type(BasicType.void_))
        reading.notImplemented(node, "a new array of `void`");
    reading.findings.nogc = Finding.broken;
    reading.addEffect;
    if (length.isUnreachable)
        return Value.unreachable(type);
    const place = reading.temporary(type);
    static if (Reading.hasCode) {
        import snakebite.backends.bytecode.vm: Arg;
        import snakebite.frontends.rules.traits: startsAsZero;
        import snakebite.frontends.rules.typeconversions: withNoQualifiers;
        import snakebite.frontends.rules.typeids: typeInfoOf;
        import snakebite.language.call.druntimehook: newArrayHook;
        import snakebite.native.value: TypeFacts;

        // The array has the type of the hook, which D gives elements with no
        // qualifier.
        const plain = withNoQualifiers(*elaboration, element);
        const isZero =
            startsAsZero(*elaboration, reading.source, node, plain);
        const settled = reading.placeOf(reading.settled(length));
        const info = reading.reserveTemporary(TypeFacts.pointer);
        reading.loadFixedAddress(
            info,
            typeInfoOf(
                *elaboration,
                reading.source,
                node,
                elaboration.arrayOf(plain),
            ),
        );
        // `auto`: it gets its items.
        auto arguments = elaboration.arguments(/*numArguments*/ 2);
        enum offset = 0;
        arguments[0] = Arg(info, offset, size_t.sizeof);
        arguments[1] = Arg(settled, offset, size_t.sizeof);
        reading.callNative(
            elaboration.planOf(newArrayHook(isZero)),
            arguments,
            (void[]).sizeof,
            place,
        );
    }
    return Value.ofPlace(place, type);
}


// `new T(a)`, where `T` is `type`: a number, a pointer, or an enum.
private Value newScalar(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
    Children arguments,
) {
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.rules.expressions: converted;
    import std.range: walkLength;

    if (arguments.save.walkLength > 1)
        return reading.invalid;
    if (!isScalar(reading, type))
        reading.notImplemented(node, "a `new` of an enum of such values");
    const pointer = allocated(reading, node, type);
    if (reading.isInvalid || arguments.empty)
        return pointer;
    // The value of an enum can be any of its base type here.
    const value = converted(
        reading,
        arguments.front,
        reading.elaboration.valuesOf(type),
    );
    if (!reading.isInvalid)
        reading.store(value, CodeWriter.placeBehind(pointer.place));
    return pointer;
}


private bool isScalar(Reading)(ref Reading reading, in Type type) {
    const values = reading.elaboration.valuesOf(type);
    return values.isBasic
        || reading.elaboration.kindOf(values) == TypeTable.Kind.pointer;
}


// `new S(a, b)` at `node`, where `S`, at `typeNode`, is the struct `type`.
private Value newStruct(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex typeNode,
    in Type type,
) {
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.rules.aggregates: hasDefault;
    import snakebite.frontends.rules.calls: aggregateValue;
    import snakebite.frontends.rules.contexts: hasContext;
    import snakebite.frontends.rules.lifetimes: hasLifetime;

    if (hasContext(reading, type))
        reading.notImplemented(
            node,
            "a `new` of a struct that uses variables of a function",
        );
    if (hasLifetime(reading, type))
        reading.notImplemented(
            node,
            "a `new` of a struct with a destructor or a postblit",
        );
    const isEmpty = reading.source.childrenAfter(node, typeNode).empty;
    if (isEmpty && !hasDefault(*reading.elaboration, type))
        return reading.invalid;
    const pointer = allocated(reading, node, type);
    if (reading.isInvalid || isEmpty)
        return pointer;
    const place = CodeWriter.placeBehind(pointer.place);
    const value = aggregateValue(
        reading,
        node,
        typeNode,
        type,
        Wanted(Wanted.Taker.allocated, place),
    );
    if (!reading.isInvalid && !value.isAt(place))
        reading.store(value, place);
    return pointer;
}


// A pointer to new memory with the initial value of `type`.
private Value allocated(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.calls: callOfObject;
    import snakebite.frontends.rules.typeconversions: withNoQualifiers;

    // dmd makes one instance for a type with and without qualifiers.
    const Type[1] types = [withNoQualifiers(*reading.elaboration, type)];
    const Value[0] none;
    const memory = callOfObject(
        reading,
        node,
        ObjectMember._d_newitemT,
        types,
        none,
    );
    if (reading.isInvalid)
        return Value.init;
    reading.findings.nogc = Finding.broken;
    reading.addEffect;
    return reading
        .settled(memory)
        .reinterpreted(reading.elaboration.pointerTo(type));
}
