module snakebite.frontends.rules.entities;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.properties: isOfType;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Addressable, Owner, Value;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, DotParts, IndexParts, Node, SliceParts;
import snakebite.language.call.druntimehook: DruntimeHook;
import std.typecons: nullable, Nullable;


// What an expression is before D asks for its value: `f` can be a function
// that a call follows, and `a.b` a type.
package struct Entity {
    private Nullable!Value _value;
    // It counts only when the expression is not a value.
    package Meaning meaning;

    private this(in Value value) @safe @nogc nothrow pure {
        _value = value;
    }

    private this(in Meaning meaning) @safe @nogc nothrow pure {
        this.meaning = meaning;
    }

    package bool isValue() const @safe @nogc nothrow pure {
        return !_value.isNull;
    }

    package Value value() const @safe @nogc nothrow pure {
        return _value.get;
    }
}


// What the expression at `node` is.
package Entity entityOf(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.expressions: valueAt = expression;

    if (reading.isInvalid)
        return Entity(Value.init);
    final switch (reading.node(node).kind) with (Node.Kind) {
        case dot:
            return member(reading, node);
        case index:
            return indexed(reading, node);
        case slice:
            return sliced(reading, node);
        case dereference:
            return dereferenced(reading, node);
        case addressOf:
            return Entity(address(reading, node));
        case call, dollar, integer, boolean, binary, unary, conditional,
                cast_, andAnd, orOr, not, assign, prefixStep, postfixStep,
                comma:
            return Entity(valueAt(reading, node));
        case name, slot, moduleScope, instance, null_, otherLiteral,
                functionLiteral, missing, arrayLiteral, is_, traits,
                basicType, obsoleteType, qualified, pointer, typeof_, vector:
        // The meaning at compile time stops at each of these.
        case parameter, absent, break_, continue_, variable, uninitialized,
                compound, if_, while_, do_, for_, return_, plainName,
                typeKeyword, templateRecord, importedName, foreachForm,
                alias_, enumConstant, enumType, enumMember, aggregate, field,
                template_, templateParameter, aliasAssign, staticIf,
                staticForeach, staticAssert, assert_:
        case Node.Kind.expression:
            const meaning =
                meaningOf(*reading.elaboration, reading.source, node);
            return meaning.isLocal
                ? Entity(localValue(reading, meaning))
                : Entity(meaning);
    }
}


// The value of the variable or the parameter that `meaning` is.
private Value localValue(Reading)(ref Reading reading, in Meaning meaning) {
    const local = reading.elaboration.locals[meaning.local];
    // A function literal can return a `ref` to a variable of the function
    // around it.
    const ownerOfOwn = local.isRef ? Owner.caller : Owner.function_;
    const owner = reading.isOwn(meaning.local) ? ownerOfOwn : Owner.other;
    if (!local.constant.isNull) {
        // `auto`: it gets what D knows of the variable.
        auto constant =
            Value.ofConstant(local.constant.get, local.type.basic);
        constant.type = local.type;
        constant.addressable = Addressable.yes;
        constant.owner = owner;
        return constant;
    }
    const place = local.isRef
        ? CodeWriter.placeBehind(local.place)
        : local.place;
    // `auto`: it gets what D knows of the variable.
    auto value = Value.ofStorage(place, local.type);
    value.owner = owner;
    if (!local.range.isNull)
        value.range = local.range.get;
    return value;
}


// The value of the expression at `node`, which is `entity`.
package Value valueOf(Reading)(
    ref Reading reading,
    in Entity entity,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.calls: callWithoutParentheses;
    import snakebite.frontends.rules.checking: knownValue;
    import snakebite.frontends.rules.expressions: checkRunnable;

    if (entity.isValue)
        return entity.value;
    const meaning = entity.meaning;
    // It can be the start of a declaration, as in `S* p;`.
    if (meaning.isType)
        reading.notImplemented(node, "a type in an expression");
    if (namesFunction(reading, meaning))
        return callWithoutParentheses(reading, node, meaning);
    const value =
        knownValue(*reading.elaboration, reading.source, meaning, node);
    if (!value.isUsable)
        return reading.invalid;
    checkRunnable(reading, value, node);
    return value;
}


private bool isFunctionSymbol(Reading)(
    ref Reading reading,
    in Meaning meaning,
) {
    if (!meaning.isSymbol)
        return false;
    const symbol = reading.elaboration.symbolOf(meaning);
    return reading.elaboration
        .scopeOf(symbol.module_)
        .template_(symbol.template_)
        .isFunction;
}


// The callee `a.b` of a call: what `b` means, and the value `a` when it is the
// first argument.
package struct Receiver {
    package Meaning callee;
    package Nullable!Value value;
}


// What the callee `a.b` at `node` is.
package Receiver receiverOf(Reading)(ref Reading reading, in NodeIndex node) {
    const parts = reading.parts!DotParts(node);
    const base = entityOf(reading, parts.base);
    if (reading.isInvalid)
        return Receiver(Meaning.invalid);
    if (!isRuntime(reading, base, parts))
        return Receiver(ofMeaning(reading, base.meaning, node));
    const value = valueOf(reading, base, parts.base);
    const name = reading.source.identifierAt(parts.name);
    if (isProperty(reading, value, name, node))
        reading.notImplemented(node, "a call of a property");
    return Receiver(functionFor(reading, parts.name), Nullable!Value(value));
}


private Meaning ofMeaning(Reading)(
    ref Reading reading,
    in Meaning base,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.properties: memberMeaning;

    return memberMeaning(*reading.elaboration, reading.source, node, base);
}


// Whether `a` in `a.b`, whose parts are `parts`, is a value that the program
// makes when it runs, or one whose member `b` D does not know with no code.
private bool isRuntime(Reading)(
    ref Reading reading,
    in Entity base,
    in DotParts parts,
) {
    if (base.isValue || base.meaning.isFunction)
        return true;
    if (isFunctionSymbol(reading, base.meaning))
        return true;
    const name = reading.source.identifierAt(parts.name);
    return base.meaning.isValue && !isOfType(name);
}


// `*a`.
private Entity dereferenced(Reading)(ref Reading reading, in NodeIndex node) {
    static import snakebite.frontends.rules.compiletime;

    const operandNode = reading.firstChild(node);
    const operand = entityOf(reading, operandNode);
    if (reading.isInvalid)
        return Entity(Value.init);
    if (!operand.isValue && !namesFunction(reading, operand.meaning))
        return Entity(snakebite.frontends.rules.compiletime.dereferenced(
            *reading.elaboration,
            reading.source,
            node,
            operand.meaning,
        ));
    const pointer = valueOf(reading, operand, operandNode);
    // D gives `*a` a type also when the type of `a` is the one of `null`.
    const isPointer = pointer.isUsable && (pointer.type.isAny(BasicType.null_)
        || reading.elaboration.kindOf(pointer.type)
            == TypeTable.Kind.pointer);
    return Entity(isPointer ? behind(reading, pointer, node) : reading.invalid);
}


private bool namesFunction(Reading)(ref Reading reading, in Meaning meaning) {
    return meaning.isFunction || isFunctionSymbol(reading, meaning);
}


// What the pointer `pointer`, a part of the expression at `node`, points to.
private Value behind(Reading)(
    ref Reading reading,
    in Value pointer,
    in NodeIndex node,
) {
    if (Reading.hasCode)
        reading.notImplemented(node, "a read through a pointer");
    const type = pointer.type.isAny(BasicType.null_)
        ? Type(BasicType.noreturn_)
        : reading.elaboration.nextOf(pointer.type);
    // `auto`: it gets the owner.
    auto value = Value.ofStorage(/*place*/ 0, type);
    value.owner = pointer.points;
    return value;
}


// `&a`.
private Value address(Reading)(ref Reading reading, in NodeIndex node) {
    const operandNode = reading.firstChild(node);
    const operand = entityOf(reading, operandNode);
    if (reading.isInvalid)
        return Value.init;
    if (!operand.isValue) {
        if (namesFunction(reading, operand.meaning))
            reading.notImplemented(node, "the address of a function");
        if (operand.meaning.isSequence)
            reading.notImplemented(node, "`&` before a sequence");
        // Nothing else that is known at compile time has an address.
        return reading.invalid;
    }
    const value = operand.value;
    if (value.isAddressUnknown)
        reading.notImplemented(node, "the address of this expression");
    if (!value.hasAddress)
        return reading.invalid;
    if (Reading.hasCode)
        reading.notImplemented(node, "a pointer to a variable");
    reading.findings.isSafe = false;
    // `auto`: it gets the owner.
    auto pointer =
        reading.lastResult(reading.elaboration.pointerTo(value.type));
    pointer.points = value.owner;
    return pointer;
}


// `a.b`: a property of a type or a value, or a call of `b` with `a`.
private Entity member(Reading)(ref Reading reading, in NodeIndex node) {
    const parts = reading.parts!DotParts(node);
    if (!isOfType(reading.source.identifierAt(parts.name)))
        return memberAt(reading, node, parts);
    // Only the type of `a` counts, and nothing runs it.
    Entity result;
    reading.readDropped({ result = memberAt(reading, node, parts); });
    return result;
}


private Entity memberAt(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in DotParts parts,
) {
    import snakebite.frontends.rules.calls: callWithoutParentheses;

    const base = entityOf(reading, parts.base);
    if (reading.isInvalid)
        return Entity(Value.init);
    if (!isRuntime(reading, base, parts))
        return Entity(ofMeaning(reading, base.meaning, node));
    const own = valueOf(reading, base, parts.base);
    if (!own.isUsable)
        return Entity(reading.invalid);
    const name = reading.source.identifierAt(parts.name);
    const value = holderOf(reading, own, name, node);
    if (isProperty(reading, value, name, node))
        return property(reading, value, name, node);
    return Entity(callWithoutParentheses(
        reading,
        node,
        functionFor(reading, parts.name),
        Nullable!Value(value),
    ));
}


// The function that `b` in `a.b` is, for a value `a` with no such member: one
// of the module, or of a module that it imports.
private Meaning functionFor(Reading)(
    ref Reading reading,
    in NodeIndex nameNode,
) {
    import snakebite.frontends.rules.names: moduleMeaning;

    const name = reading.node(nameNode).name;
    const identifier = reading.source.identifierOf(name);
    // Not `auto`, which is `const` here: it goes out.
    auto instance = reading.source.instance;
    while (!instance.isNone) {
        const around = reading.elaboration.instance(instance);
        const slot = reading.source.slotOf(around.template_, identifier);
        if (!slot.isNone)
            reading.notImplemented(
                nameNode,
                "a function of a template or a function as a member",
            );
        instance = around.outer;
    }
    return moduleMeaning(*reading.elaboration, reading.source, name, nameNode);
}


// The value that has the member `name` of `value`: D looks through a pointer.
private Value holderOf(Reading)(
    ref Reading reading,
    in Value value,
    in IdentifierNumber name,
    in NodeIndex node,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (elaboration.kindOf(value.type) != TypeTable.Kind.pointer
            || isProperty(reading, value, name, node))
        return value;
    const next = elaboration.nextOf(value.type);
    final switch (elaboration.kindOf(next)) with (TypeTable.Kind) {
        case basic, pointer:
            return value;
        case dynamicArray, staticArray: {
            const pointed = behind(reading, value, node);
            return isProperty(reading, pointed, name, node)
                ? pointed
                : value;
        }
        case associativeArray, enum_, struct_, union_, functionLiteral,
                placeholder:
            reading.notImplemented(node, "a member behind a pointer");
    }
}


// Whether D itself gives `value` the member `name`.
private bool isProperty(Reading)(
    ref Reading reading,
    in Value value,
    in IdentifierNumber name,
    in NodeIndex node,
) {
    alias WellKnown = Identifiers.WellKnown;

    const kind = reading.elaboration.kindOf(value.type);
    const isArray = kind == TypeTable.Kind.dynamicArray
        || kind == TypeTable.Kind.staticArray;
    // The names of the source are not a closed set.
    switch (name.value) with (WellKnown) {
        case length_.value, ptr_.value:
            return isArray;
        case init_.value, sizeof_.value, alignof_.value:
            return true;
        case dup_.value, idup_.value, tupleof_.value, stringof_.value,
                mangleof_.value, offsetof_.value, classinfo_.value,
                keys_.value, values_.value, min_.value, max_.value:
            reading.notImplemented(node, "this property of a value");
        default:
            return false;
    }
}


private Entity property(Reading)(
    ref Reading reading,
    in Value value,
    in IdentifierNumber name,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.properties: ofType;
    import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;

    alias WellKnown = Identifiers.WellKnown;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const isSlice =
        elaboration.kindOf(value.type) == TypeTable.Kind.dynamicArray;
    if (name == WellKnown.length_ && !isSlice)
        return Entity(Value.ofConstant(
            elaboration.lengthOf(value.type),
            BasicType.ulong_,
        ));
    if (name != WellKnown.length_ && name != WellKnown.ptr_)
        return Entity(
            ofType(*elaboration, reading.source, node, value.type, name),
        );
    const isPointer = name == WellKnown.ptr_;
    if (isPointer && !isSlice)
        reading.notImplemented(node, "`.ptr` of a static array");
    if (isPointer)
        reading.findings.isSafe = false;
    const type = isPointer
        ? elaboration.pointerTo(elaboration.nextOf(value.type))
        : Type(BasicType.ulong_);
    const offset = isPointer ? arrayPointerOffset : arrayLengthOffset;
    const place =
        CodeWriter.placeAfter(reading.placeOf(value), offset);
    // `auto`: an assignment to it is one that this frontend does not have.
    auto part = value.isShared
        ? Value.ofStorage(place, type)
        : Value.ofPlace(place, type);
    part.dropAddress;
    part.points = isPointer ? value.points : Owner.other;
    return Entity(part);
}


// `a[b]`: an item of a sequence, the type of an array, or an element.
private Entity indexed(Reading)(ref Reading reading, in NodeIndex node) {
    static import snakebite.frontends.rules.compiletime;

    const parts = reading.parts!IndexParts(node);
    return partOf!(snakebite.frontends.rules.compiletime.indexed)(
        reading,
        node,
        parts.base,
        (in Value array) => element(reading, array, parts.index, node),
    );
}


// `a[b]` or `a[b .. c]` at `node`, where `baseNode` is `a`. `ofMeaning` gives
// it when `a` has a meaning at compile time only, and `ofArray` when `a` is an
// array.
private Entity partOf(alias ofMeaning, Reading, OfArray)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex baseNode,
    scope OfArray ofArray,
) {
    const base = entityOf(reading, baseNode);
    if (reading.isInvalid)
        return Entity(Value.init);
    const isValue = base.isValue || base.meaning.isValue
        || namesFunction(reading, base.meaning);
    if (!isValue)
        return Entity(
            ofMeaning(*reading.elaboration, reading.source, node, base.meaning),
        );
    const array = valueOf(reading, base, baseNode);
    return Entity(
        isArray(reading, array, node) ? ofArray(array) : reading.invalid,
    );
}


// Whether `array`, which the expression at `node` has as its base, is a slice
// or a static array.
private bool isArray(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex node,
) {
    if (reading.isInvalid || !array.isUsable)
        return false;
    final switch (reading.elaboration.kindOf(array.type))
            with (TypeTable.Kind) {
        case dynamicArray, staticArray:
            return true;
        case basic, functionLiteral, placeholder:
            return false;
        case pointer, associativeArray, enum_, struct_, union_:
            reading.notImplemented(node, "an index or a slice of this value");
    }
}


// The element of `array` with the index at `indexNode`.
private Value element(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex indexNode,
    in NodeIndex node,
) {
    import std.range: only;

    const isSlice = reading.elaboration.kindOf(array.type)
        == TypeTable.Kind.dynamicArray;
    if (!isSlice && !array.hasAddress && Reading.hasCode)
        reading.notImplemented(
            node,
            "an element of a static array that is not a variable",
        );
    // Compiled code reads the slice after the index.
    const elements = isSlice ? reading.settled(array) : array;
    const dollar = lengthBefore(reading, elements, only(indexNode));
    const index = boundAt(reading, dollar, indexNode);
    if (reading.isInvalid)
        return Value.init;
    // `auto`: it is a variable only when the array is one.
    auto result = Value.ofStorage(
        elementPlace(reading, elements, index, node),
        reading.elaboration.nextOf(array.type),
    );
    result.addressable =
        isSlice || array.hasAddress ? Addressable.yes : Addressable.no;
    if (!isSlice)
        result.owner = array.owner;
    return result;
}


// The value of `$` in the expressions at `bounds`: the number of elements of
// `array` before the code of them runs.
private Value lengthBefore(Reading, Bounds)(
    ref Reading reading,
    in Value array,
    Bounds bounds,
) {
    import snakebite.frontends.rules.order: canAssign, hasDollar;
    import std.algorithm.searching: any;

    const length = lengthOf(reading, array);
    const isKept = length.isShared
        && bounds.save.any!(node => canAssign(reading, node))
        && bounds.any!(node => hasDollar(reading, node));
    return isKept ? reading.owned(length) : length;
}


// The number of elements of `array`, a slice or a static array.
private Value lengthOf(Reading)(ref Reading reading, in Value array) {
    import snakebite.native.value: arrayLengthOffset;

    const isSlice = reading.elaboration.kindOf(array.type)
        == TypeTable.Kind.dynamicArray;
    if (!isSlice)
        return Value.ofConstant(
            reading.elaboration.lengthOf(array.type),
            BasicType.ulong_,
        );
    const length = Value.ofPlace(
        CodeWriter.placeAfter(reading.placeOf(array), arrayLengthOffset),
        BasicType.ulong_,
    );
    return length.withStorageOf(array);
}


// The value at `node` as an index of an array with `length` elements or as a
// bound of a part of it.
private Value boundAt(Reading)(
    ref Reading reading,
    in Value length,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: converted;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    const outer = reading.dollar.setUntilEnd(length);
    return reading.settled(converted(reading, node, Type(BasicType.ulong_)));
}


// The place of the element `index` of `array`, a slice or a static array. The
// program ends with an error when the array does not have it.
private size_t elementPlace(Reading)(
    ref Reading reading,
    in Value array,
    in Value index,
    in NodeIndex node,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const isSlice =
        elaboration.kindOf(array.type) == TypeTable.Kind.dynamicArray;
    // It is an error only where dmd folds the constants of the expression.
    if (!isSlice && index.isConstant
            && index.constant >= elaboration.lengthOf(array.type))
        reading.notImplemented(
            node,
            "a constant index that a static array does not have",
        );
    static if (!Reading.hasCode)
        return 0;
    else {
        import snakebite.backends.bytecode.vm: IndexBase;
        import snakebite.native.value: TypeFacts;

        const stride =
            reading.factsOf(elaboration.nextOf(array.type)).size;
        if (!isSlice && index.isConstant)
            return CodeWriter
                .placeAfter(array.place, stride * index.constant);
        checkIndex(reading, index, lengthOf(reading, array), node);
        const address = reading.reserveTemporary(TypeFacts.pointer);
        reading.loadElementAddress(
            address,
            isSlice ? IndexBase.slice : IndexBase.staticArray,
            reading.placeOf(array),
            stride,
            reading.placeOf(index),
        );
        return CodeWriter.placeBehind(address);
    }
}


// Ends the program with an error unless `index` is less than `length`.
private void checkIndex(Reading)(
    ref Reading reading,
    in Value index,
    in Value length,
    in NodeIndex node,
) {
    import snakebite.backends.bytecode.vm: CompareKind, Comparison;

    size_t branchTo(Right)(in Right right) {
        return reading.branchOnComparison(
            Comparison.lessThan,
            CompareKind.unsigned,
            /*jumpWhen*/ true,
            reading.placeOf(index),
            right,
            size_t.sizeof,
        );
    }
    CodeWriter.PendingJumps inside;
    const branch = length.isConstant
        ? branchTo(reading.constantOf(length))
        : branchTo(length.place);
    reading.addPending(inside, branch);
    failBounds(
        reading,
        DruntimeHook.indexBounds,
        [reading.placeOf(index), reading.placeOf(length)],
        node,
    );
    reading.resolveHere(inside);
}


// Calls `hook` for the index or the slice at `node`, which an array does not
// have. The hook takes the numbers at `places`, and does not return.
private void failBounds(Reading, size_t numPlaces)(
    ref Reading reading,
    in DruntimeHook hook,
    in size_t[numPlaces] places,
    in NodeIndex node,
) {
    import snakebite.backends.bytecode.vm: Arg;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const fileAndLine = reading.fileAndLine(
        elaboration.fileNameAddress(reading.source.module_),
        elaboration.lineOf(reading.source, node),
    );
    enum numBefore = fileAndLine.length;
    // `auto`: it gets its items.
    auto arguments = elaboration.arguments(numBefore + numPlaces);
    arguments[0 .. numBefore] = fileAndLine[];
    foreach (i, place; places)
        arguments[numBefore + i] = Arg(place, /*offset*/ 0, size_t.sizeof);
    reading.callHook(elaboration.planOf(hook), arguments);
}


// `a[]` or `a[b .. c]`: a part of a sequence, the type of a slice, or a slice.
private Entity sliced(Reading)(ref Reading reading, in NodeIndex node) {
    static import snakebite.frontends.rules.compiletime;

    const parts = reading.parts!SliceParts(node);
    return partOf!(snakebite.frontends.rules.compiletime.sliced)(
        reading,
        node,
        parts.base,
        (in Value array) => slicedArray(reading, array, parts, node),
    );
}


private Value slicedArray(Reading)(
    ref Reading reading,
    in Value array,
    in SliceParts parts,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.order: heldBefore;
    import std.range: only;

    const isSlice = reading.elaboration.kindOf(array.type)
        == TypeTable.Kind.dynamicArray;
    const type = reading.elaboration.arrayOf(
        reading.elaboration.nextOf(array.type),
    );
    const whole = isSlice
        ? array.reinterpreted(type)
        : sliceOfArray(reading, array, node);
    if (reading.isAbsent(parts.first))
        return whole;

    // Compiled code reads the slice after its bounds.
    const slice = reading.settled(whole);
    const length = lengthBefore(
        reading,
        isSlice ? slice : array,
        only(parts.first, parts.end),
    );
    const first = boundAt(reading, length, parts.first);
    const kept = heldBefore(reading, first, parts.end);
    const end = boundAt(reading, length, parts.end);
    if (reading.isInvalid)
        return Value.init;
    // D knows that the length is not more than itself, also when a bound gave
    // the variable another slice.
    const isEndKnown = reading.node(parts.end).kind == Node.Kind.dollar;
    return part(reading, slice, kept, end, isEndKnown, node);
}


// The elements of `slice` from `first` on up to `end`. `isEndKnown` says that
// `slice` has as many elements as that.
private Value part(Reading)(
    ref Reading reading,
    in Value slice,
    in Value first,
    in Value end,
    in bool isEndKnown,
    in NodeIndex node,
) {
    const result = reading.temporary(slice.type);
    static if (Reading.hasCode) {
        import snakebite.backends.bytecode.vm:
            CompareKind, Comparison, IndexBase;
        import snakebite.backends.bytecode.writer:
            Arithmetic, arithmeticHandler, threeAddress;
        import snakebite.native.value:
            arrayLengthOffset, arrayPointerOffset;

        const array = reading.placeOf(slice);
        const low = reading.placeOf(first);
        const high = reading.placeOf(end);
        const length = CodeWriter.placeAfter(array, arrayLengthOffset);
        CodeWriter.PendingJumps outside;
        CodeWriter.PendingJumps inside;
        size_t branch(in size_t left, in size_t right, in bool jumpWhen) {
            return reading.branchOnComparison(
                Comparison.lessOrEqual,
                CompareKind.unsigned,
                jumpWhen,
                left,
                right,
                size_t.sizeof,
            );
        }
        if (isEndKnown)
            reading.addPending(inside, branch(low, high, /*jumpWhen*/ true));
        else {
            reading.addPending(outside, branch(low, high, /*jumpWhen*/ false));
            reading.addPending(inside, branch(high, length, /*jumpWhen*/ true));
        }
        reading.resolveHere(outside);
        failBounds(
            reading,
            DruntimeHook.sliceBounds,
            [low, high, length],
            node,
        );
        reading.resolveHere(inside);
        const element = reading.elaboration.nextOf(slice.type);
        reading.loadElementAddress(
            result + arrayPointerOffset,
            IndexBase.slice,
            array,
            reading.factsOf(element).size,
            low,
        );
        reading.combine(
            threeAddress(
                arithmeticHandler(Arithmetic.subtract, /*unsigned*/ true),
            ),
            result + arrayLengthOffset,
            high,
            low,
            size_t.sizeof,
        );
    }
    // `auto`: it is a part of the same storage.
    auto part = Value.ofPlace(result, slice.type);
    part.points = slice.points;
    return part;
}


// A slice of all elements of the static array `array`.
package Value sliceOfArray(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex node,
) {
    import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (!array.hasAddress && Reading.hasCode)
        reading.notImplemented(
            node,
            "a slice of a static array that is not a variable",
        );
    const type = elaboration.arrayOf(elaboration.nextOf(array.type));
    const place = reading.temporary(type);
    reading.loadWord(
        place + arrayLengthOffset,
        elaboration.lengthOf(array.type),
    );
    reading.loadAddress(place + arrayPointerOffset, reading.placeOf(array));
    // D finds out if such a slice can go to a function in `@safe` code.
    if (array.owner != Owner.other)
        reading.findings.isSafe = false;
    // `auto`: it gets the owner.
    auto slice = Value.ofPlace(place, type);
    // An array with no address is in a temporary of the function.
    slice.points = array.hasAddress ? array.owner : Owner.unknown;
    return slice;
}
