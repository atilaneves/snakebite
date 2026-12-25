module snakebite.frontends.rules.entities;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.meanings: FieldIndex, Meaning;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Owner, Value;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, DotParts, IndexParts, Node, Operator, SliceParts;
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
    import snakebite.frontends.rules.calls: calledInstance;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.expressions: expression;

    if (reading.isInvalid)
        return Entity(Value.init);
    const kind = reading.node(node).kind;
    if (kind == Node.Kind.dot)
        return member(reading, node);
    if (kind == Node.Kind.index)
        return indexed(reading, node);
    if (kind == Node.Kind.slice)
        return sliced(reading, node);
    if (kind == Node.Kind.dereference)
        return dereferenced(reading, node);
    if (kind == Node.Kind.addressOf)
        return Entity(address(reading, node));
    const isOther = kind == Node.Kind.call || kind == Node.Kind.dollar
        || kind == Node.Kind.integer || kind == Node.Kind.boolean
        || reading.node(node).isOperator || kind == Node.Kind.assign
        || kind == Node.Kind.prefixStep || kind == Node.Kind.postfixStep
        || kind == Node.Kind.andAnd || kind == Node.Kind.orOr
        || kind == Node.Kind.not || kind == Node.Kind.comma;
    if (isOther)
        return Entity(expression(reading, node));
    if (kind == Node.Kind.instance) {
        const call = calledInstance(reading, node);
        if (!call.isNull)
            return Entity(call.get);
    }
    const meaning = meaningOf(reading.elaboration, reading.source, node);
    return meaning.isLocal
        ? Entity(localValue(reading, meaning))
        : ofMember(reading, meaning, node);
}


// What `meaning`, which the expression at `node` has, is: a field is one of
// `this`.
private Entity ofMember(Reading)(
    ref Reading reading,
    in Meaning meaning,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.typetable: isAggregate;
    import snakebite.frontends.rules.withs: subjectFor;

    if (!meaning.isField)
        return Entity(meaning);
    const subject = subjectFor(
        reading,
        node,
        (in Type type) => reading.elaboration.kindOf(type).isAggregate
            && reading.elaboration.aggregateOf(type).has(meaning.field),
    );
    const value = subject.isNull ? thisValue(reading) : subject;
    const isOwn = !value.isNull && reading.elaboration
        .aggregateOf(value.get.type).has(meaning.field);
    if (isOwn)
        return Entity(fieldValue(reading, value.get, meaning.field, node));
    if (!Reading.hasCode || isInContext(reading))
        reading.notImplemented(node, "a field with no `this`");
    return Entity(reading.invalid);
}


// Whether the source of the reading is in a function of a struct whose values
// have a context: it can use what is around the struct.
package bool isInContext(Reading)(ref Reading reading) {
    const this_ = thisValue(reading);
    return !this_.isNull && !reading.elaboration
        .aggregateOf(this_.get.type).contextFunction.isNone;
}


// The value of `this` where the source of the reading is, or null.
package Nullable!Value thisValue(Reading)(ref Reading reading) {
    import snakebite.frontends.syntax.representation: Template;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    // `auto`: it goes out of the function literals.
    auto instance = reading.source.instance;
    while (!instance.isNone && elaboration.templateOf(instance).form
            == Template.Form.literal)
        instance = elaboration.instance(instance).outer;
    if (instance.isNone)
        return Nullable!Value.init;
    const slot = elaboration.templateOf(instance).thisSlot;
    if (slot.isNone)
        return Nullable!Value.init;
    const this_ =
        elaboration.meaningIn(elaboration.scopeOf(instance), slot);
    return localValue(reading, this_).nullable;
}


// The value of the variable or the parameter that `meaning` is.
private Value localValue(Reading)(ref Reading reading, in Meaning meaning) {
    const local = reading.elaboration.locals[meaning.local];
    if (!local.constant.isNull) {
        // `auto`: it gets what D knows of the variable.
        auto constant =
            Value.ofConstant(local.constant.get, local.type.basic);
        constant.type = local.type;
        constant.hasAddress = true;
        constant.owner = Owner.function_;
        return constant;
    }
    const place = local.isRef
        ? CodeWriter.placeBehind(local.place)
        : local.place;
    // `auto`: it gets what D knows of the variable.
    auto value = Value.ofStorage(place, local.type);
    value.owner = local.isRef ? Owner.caller : Owner.function_;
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
    import snakebite.frontends.rules.calls: callWithout;
    import snakebite.frontends.rules.checking: knownValue;
    import snakebite.frontends.rules.expressions: checkRunnable;

    if (entity.isValue)
        return entity.value;
    const meaning = entity.meaning;
    // It can be the start of a declaration, as in `S* p;`.
    if (meaning.isType)
        reading.notImplemented(node, "a type in an expression");
    if (meaning.isFunction || isFunctionSymbol(reading, meaning))
        return callWithout(reading, node, meaning);
    const value =
        knownValue(reading.elaboration, reading.source, meaning, node);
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
    // Whether the callee is a member of the struct that `a` is.
    package bool isMember;
}


// What the callee `a.b` at `node` is.
package Receiver receiverOf(Reading)(ref Reading reading, in NodeIndex node) {
    const parts = reading.parts!DotParts(node);
    const base = entityOf(reading, parts.base);
    if (reading.isInvalid)
        return Receiver(Meaning.invalid);
    if (!isRuntime(reading, base, parts))
        return Receiver(ofMeaning(reading, base.meaning, node));
    const own = valueOf(reading, base, parts.base);
    if (!own.isUsable)
        return Receiver(Meaning.invalid);
    const name = reading.source.identifierAt(parts.name);
    const value = holderOf(reading, own, name, node);
    const member = memberIn(reading, value.type, name, node);
    if (member.isField)
        reading.notImplemented(node, "a call of a field");
    if (member != Meaning.unset)
        return isFunction(reading, member)
            ? Receiver(member, reading.settled(value).nullable, true)
            : Receiver(member);
    if (isProperty(reading, value, name, node))
        reading.notImplemented(node, "a call of a property");
    return Receiver(
        functionFor(reading, parts.name),
        reading.settled(value).nullable,
    );
}


private Meaning ofMeaning(Reading)(
    ref Reading reading,
    in Meaning base,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.properties: memberMeaning;

    return memberMeaning(reading.elaboration, reading.source, node, base);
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
    return base.meaning.isValue
        && !isOfType(reading.source.identifierAt(parts.name));
}


// Whether the property `name` of a value is one of its type alone.
private bool isOfType(in IdentifierNumber name) @safe @nogc nothrow pure {
    alias WellKnown = Identifiers.WellKnown;

    return name == WellKnown.sizeof_ || name == WellKnown.alignof_
        || name == WellKnown.init_;
}


// `*a`.
private Entity dereferenced(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    static import snakebite.frontends.rules.compiletime;

    const operandNode = reading.firstChild(node);
    const operand = entityOf(reading, operandNode);
    if (reading.isInvalid)
        return Entity(Value.init);
    if (!operand.isValue && !isFunction(reading, operand.meaning))
        return Entity(snakebite.frontends.rules.compiletime.dereferenced(
            reading.elaboration,
            reading.source,
            node,
            operand.meaning,
        ));
    const pointer = valueOf(reading, operand, operandNode);
    const isPointer = pointer.isUsable && reading.elaboration
        .kindOf(pointer.type) == TypeTable.Kind.pointer;
    return Entity(
        isPointer ? behind(reading, pointer, node) : reading.invalid,
    );
}


private bool isFunction(Reading)(ref Reading reading, in Meaning meaning) {
    return meaning.isFunction || isFunctionSymbol(reading, meaning);
}


// What the pointer `pointer`, a part of the expression at `node`, points to.
package Value behind(Reading)(
    ref Reading reading,
    in Value pointer,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: checkRunnable;

    // An address in other storage goes to the frame.
    const isInFrame =
        !pointer.isShared || CodeWriter.isInFrame(pointer.place);
    const slot = isInFrame
        ? reading.placeOf(pointer)
        : reading.owned(pointer).place;
    // `auto`: it gets the owner.
    auto value = Value.ofStorage(
        CodeWriter.placeBehind(slot),
        reading.elaboration.nextOf(pointer.type),
    );
    value.owner = pointer.points;
    if (value.type.isAny(BasicType.void_))
        reading.notImplemented(node, "a value behind a pointer to `void`");
    checkRunnable(reading, value, node);
    return value;
}


// `&a`.
private Value address(Reading)(ref Reading reading, in NodeIndex node) {
    const operandNode = reading.firstChild(node);
    const operand = entityOf(reading, operandNode);
    if (reading.isInvalid)
        return Value.init;
    if (!operand.isValue) {
        if (isFunction(reading, operand.meaning))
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
    // The rules keep the value and not the variable.
    if (value.isConstant)
        reading.notImplemented(node, "the address of a constant variable");
    reading.findings.isSafe = false;
    return addressAs(
        reading,
        value,
        reading.elaboration.pointerTo(value.type),
    );
}


// The address of `value`, which has one, as a pointer of the type `type`.
package Value addressAs(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
) {
    const place = reading.temporary(type);
    reading.loadAddress(place, value.place);
    // `auto`: it gets the owner.
    auto pointer = Value.ofPlace(place, type);
    pointer.points = value.owner;
    return pointer;
}


// `a.b`: a property of a type or a value, or a call of `b` with `a`.
private Entity member(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.calls: callWithout, HasReceiver;
    import snakebite.frontends.rules.properties: ofType;

    const parts = reading.parts!DotParts(node);
    const start = reading.mark;
    if (reading.source.identifierAt(parts.name)
            == Identifiers.WellKnown.length_) {
        const fields = valueOfTupleof(reading, parts.base);
        if (reading.isInvalid)
            return Entity(Value.init);
        if (!fields.isNull) {
            // Nothing runs the value: only its type counts.
            reading.discardSince(start);
            return Entity(Value.ofConstant(
                reading.elaboration.aggregateOf(fields.get.type).numFields,
                BasicType.ulong_,
            ));
        }
    }
    if (reading.source.identifierAt(parts.name)
            == Identifiers.WellKnown.offsetof_) {
        const offset = offsetOf(reading, parts.base);
        if (!offset.isNull)
            return Entity(offset.get);
    }
    const base = entityOf(reading, parts.base);
    if (reading.isInvalid)
        return Entity(Value.init);
    if (!isRuntime(reading, base, parts))
        return ofMember(
            reading,
            ofMeaning(reading, base.meaning, node),
            node,
        );
    const own = valueOf(reading, base, parts.base);
    if (!own.isUsable)
        return Entity(reading.invalid);
    const name = reading.source.identifierAt(parts.name);
    const value = holderOf(reading, own, name, node);
    const member = memberIn(reading, value.type, name, node);
    if (member.isField)
        return Entity(fieldValue(reading, value, member.field, node));
    if (isFunction(reading, member))
        return Entity(callWithout(
            reading,
            node,
            member,
            reading.settled(value).nullable,
            HasReceiver.yes,
        ));
    if (member != Meaning.unset) {
        if (reading.hasEffectSince(start))
            reading.notImplemented(
                node,
                "a member of a type, of a value with a side effect",
            );
        reading.discardSince(start);
        return Entity(member);
    }
    if (isOfType(name)) {
        // Nothing runs the value: only its type counts.
        reading.discardSince(start);
        return Entity(ofType(
            reading.elaboration,
            reading.source,
            node,
            value.type,
            name,
        ));
    }
    if (isProperty(reading, value, name, node))
        return property(reading, value, name, node);
    return Entity(callWithout(
        reading,
        node,
        functionFor(reading, parts.name),
        reading.settled(value).nullable,
    ));
}


// What the member `name` of `type`, which the expression at `node` uses, means,
// or `Meaning.unset` when the source declares none.
private Meaning memberIn(Reading)(
    ref Reading reading,
    in Type type,
    in IdentifierNumber name,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.typetable: isAggregate;

    return reading.elaboration.kindOf(type).isAggregate
        ? memberOf(reading.elaboration, type, name, reading.source, node)
        : Meaning.unset;
}


// The field `index` of `value`, which the expression at `node` names.
private Value fieldValue(Reading)(
    ref Reading reading,
    in Value value,
    in FieldIndex index,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: checkRunnable;
    import snakebite.frontends.rules.layouts: layoutOf;
    import snakebite.frontends.rules.lifetimes: kept;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const constant = constantField(reading, value, index, node);
    if (reading.isInvalid || !constant.isNull)
        return constant.get(Value.init);
    const holder = kept(reading, value, node);
    if (reading.isInvalid)
        return Value.init;
    // The offset is that of a field in the layout.
    layoutOf(*elaboration, reading.source, node, value.type);
    const field = elaboration.fields[index];
    // D does not permit each access to a pointer that has the storage of
    // another field in `@safe` code.
    if (elaboration.kindOf(value.type) == TypeTable.Kind.union_)
        reading.findings.isSafe = false;
    // `auto`: it gets the owner.
    auto part = Value.ofStorage(
        CodeWriter.placeAfter(
            reading.placeOf(holder),
            cast(size_t) field.offset,
        ),
        elaboration.qualified(field.type, value.type.qualifiers),
    );
    // D permits a `ref` to a field of what a call gives.
    part.owner = value.hasAddress ? value.owner : Owner.unknown;
    if (!part.type.isBasic)
        part.points = value.points;
    checkRunnable(reading, part, node);
    return part;
}


// The field `index` of `value`, which the expression at `node` names, when it
// is a constant in the text or an initial value, or null: dmd folds it.
private Nullable!Value constantField(Reading)(
    ref Reading reading,
    in Value value,
    in FieldIndex index,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: initialOf;
    import snakebite.frontends.rules.checking: knownValue;
    import snakebite.frontends.rules.expressions: converted;
    import snakebite.frontends.rules.lifetimes: hasLifetime;
    import std.range: drop;

    if (!value.isLiteral && !value.isConstant)
        return Nullable!Value.init;
    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    if (hasLifetime(reading, value.type)) {
        if (value.isConstant)
            reading.notImplemented(node, "a field of an initial value");
        // dmd gives the literal a variable, and does not fold its fields.
        return Nullable!Value.init;
    }
    const type = elaboration
        .qualified(elaboration.fields[index].type, value.type.qualifiers);
    // The value of a field that the text does not have.
    Nullable!Value initial() {
        const known = knownValue(
            *elaboration,
            elaboration.scopeOfMembers(value.type),
            initialOf(*elaboration, value.type, index),
            node,
        );
        return known.isUsable
            ? known.reinterpreted(type).nullable
            : reading.invalid.nullable;
    }
    if (value.isConstant)
        return initial;
    // The literal can also be in the base in another way.
    const base = reading.node(node).kind == Node.Kind.dot
        ? reading.parts!DotParts(node).base
        : NodeIndex.init;
    if (base.isNone || reading.node(base).kind != Node.Kind.call)
        reading.notImplemented(node, "a field of a literal");
    // `auto`: a loop goes over it.
    auto arguments = reading.source
        .childrenAfter(base, reading.firstChild(base));
    foreach (argument; arguments.save)
        if (reading.node(argument).kind == Node.Kind.namedArgument)
            reading.notImplemented(node, "a field of a literal with names");
    const first = elaboration.aggregateOf(value.type).first;
    arguments = arguments.drop(index.value - first.value);
    if (arguments.empty)
        return initial;
    const start = reading.mark;
    const read = converted(reading, arguments.front, type);
    reading.discardSince(start);
    return read.isConstant
        ? Nullable!Value(read)
        : Nullable!Value.init;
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
    return moduleMeaning(
        reading.elaboration,
        reading.source,
        name,
        nameNode,
    );
}


// The value that has the member `name` of `value`: D looks through a pointer.
private Value holderOf(Reading)(
    ref Reading reading,
    in Value value,
    in IdentifierNumber name,
    in NodeIndex node,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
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
        case struct_, union_:
            return memberIn(reading, next, name, node) == Meaning.unset
                ? value
                : behind(reading, value, node);
        case associativeArray, enum_, functionLiteral, placeholder:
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
    import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;

    alias WellKnown = Identifiers.WellKnown;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
    const isSlice =
        elaboration.kindOf(value.type) == TypeTable.Kind.dynamicArray;
    if (name == WellKnown.length_ && !isSlice)
        return Entity(Value.ofConstant(
            elaboration.lengthOf(value.type),
            BasicType.ulong_,
        ));
    if (name == WellKnown.length_ && value.isText)
        return Entity(
            Value.ofConstant(reading.lengthOfText(value), BasicType.ulong_),
        );
    const isPointer = name == WellKnown.ptr_;
    if (isPointer)
        reading.findings.isSafe = false;
    if (isPointer && !isSlice) {
        if (!value.hasAddress || value.isConstant)
            reading.notImplemented(node, "`.ptr` of this static array");
        const next = elaboration.nextOf(value.type);
        return Entity(addressAs(reading, value, elaboration.pointerTo(next)));
    }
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
    part.hasAddress = false;
    part.points = isPointer ? value.points : Owner.other;
    return Entity(part);
}


// The offset of the field `a.b` that the expression at `node` is, where `a` is a
// type or a value, or null.
private Nullable!Value offsetOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.layouts: layoutOf;
    import snakebite.frontends.rules.typetable: isAggregate;

    if (reading.node(node).kind != Node.Kind.dot)
        return Nullable!Value.init;
    const parts = reading.parts!DotParts(node);
    const start = reading.mark;
    const base = entityOf(reading, parts.base);
    // Nothing runs it: only its type counts.
    reading.discardSince(start);
    if (reading.isInvalid)
        return Nullable!Value.init;
    const type = base.isValue ? base.value.type : base.meaning.type;
    const isKnown = (base.isValue || base.meaning.isType)
        && reading.elaboration.kindOf(type).isAggregate;
    if (!isKnown)
        return Nullable!Value.init;
    const name = reading.source.identifierAt(parts.name);
    const field = memberIn(reading, type, name, node);
    if (!field.isField)
        return Nullable!Value.init;
    layoutOf(reading.elaboration, reading.source, node, type);
    return Nullable!Value(Value.ofConstant(
        reading.elaboration.fields[field.field].offset,
        BasicType.ulong_,
    ));
}


// The value `a` when the expression at `node` is `a.tupleof`, the fields of a
// value of a struct, or null.
private Nullable!Value valueOfTupleof(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: demandFields;
    import snakebite.frontends.rules.typetable: isAggregate;

    if (reading.node(node).kind != Node.Kind.dot)
        return Nullable!Value.init;
    const parts = reading.parts!DotParts(node);
    if (reading.source.identifierAt(parts.name)
            != Identifiers.WellKnown.tupleof_)
        return Nullable!Value.init;
    const start = reading.mark;
    const base = entityOf(reading, parts.base);
    const isValue = !reading.isInvalid && (base.isValue
        || base.meaning.isValue || isFunction(reading, base.meaning));
    if (!isValue) {
        reading.discardSince(start);
        return Nullable!Value.init;
    }
    const value = valueOf(reading, base, parts.base);
    if (reading.isInvalid)
        return Nullable!Value(value);
    // dmd has the context of a value as a field here.
    const isKnown = reading.elaboration.kindOf(value.type).isAggregate
        && demandFields(reading.elaboration, value.type)
            .contextFunction.isNone;
    if (!isKnown)
        reading.notImplemented(node, "`.tupleof` of this value");
    return Nullable!Value(value);
}


// The field of `value` with the number that the expression at `indexNode` is.
private Value fieldAt(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex indexNode,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: operand;

    const index = operand(reading, indexNode);
    if (reading.isInvalid)
        return Value.init;
    const aggregate = reading.elaboration.aggregateOf(value.type);
    if (!index.isConstant || index.constant >= aggregate.numFields)
        return reading.invalid;
    const field = cast(uint) (aggregate.first.value + index.constant);
    return fieldValue(reading, value, FieldIndex(field), node);
}


// `a[b]`: an item of a sequence, the type of an array, or an element.
private Entity indexed(Reading)(ref Reading reading, in NodeIndex node) {
    static import snakebite.frontends.rules.compiletime;
    import snakebite.frontends.rules.expressions: keptBefore, lastOperand;
    import snakebite.frontends.rules.pointers: isPointer, moved;

    const parts = reading.parts!IndexParts(node);
    const fields = valueOfTupleof(reading, parts.base);
    if (reading.isInvalid)
        return Entity(Value.init);
    if (!fields.isNull)
        return Entity(fieldAt(reading, fields.get, parts.index, node));
    const base = entityOf(reading, parts.base);
    if (reading.isInvalid)
        return Entity(Value.init);
    const isValue = base.isValue || base.meaning.isValue
        || isFunction(reading, base.meaning);
    if (!isValue)
        return Entity(snakebite.frontends.rules.compiletime.indexed(
            reading.elaboration,
            reading.source,
            node,
            base.meaning,
        ));

    const array = valueOf(reading, base, parts.base);
    if (isPointer(reading, array)) {
        const pointer = keptBefore(reading, array, parts.index);
        const index = lastOperand(reading, parts.index);
        if (reading.isInvalid)
            return Entity(Value.init);
        const target =
            moved(reading, node, Operator.add, pointer, index);
        return Entity(behind(reading, reading.settled(target), node));
    }
    if (!isArray(reading, array, node))
        return Entity(reading.invalid);
    return Entity(element(reading, array, parts.index, node));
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
    const kind = reading.elaboration.kindOf(array.type);
    const isOther = kind == TypeTable.Kind.pointer
        || kind == TypeTable.Kind.associativeArray
        || kind == TypeTable.Kind.enum_ || kind == TypeTable.Kind.struct_
        || kind == TypeTable.Kind.union_;
    if (isOther)
        reading.notImplemented(node, "an index or a slice of this value");
    return kind == TypeTable.Kind.dynamicArray
        || kind == TypeTable.Kind.staticArray;
}


// The element of `array` with the index at `indexNode`.
private Value element(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex indexNode,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: checkRunnable, keptBefore;
    import snakebite.frontends.rules.strings: characterOf;

    const isSlice = reading.elaboration.kindOf(array.type)
        == TypeTable.Kind.dynamicArray;
    // `auto`: a static array becomes a slice of itself.
    auto slice = isSlice
        ? keptBefore(reading, array, indexNode)
        : sliceOfArray(reading, array, node);
    const index = boundAt(reading, lengthOf(reading, array, slice), indexNode);
    if (reading.isInvalid)
        return Value.init;
    if (array.isText && isSlice && index.isConstant) {
        // dmd refuses the index when it folds the constants.
        if (index.constant >= reading.lengthOfText(array))
            return reading.invalid;
        return characterOf(reading, array, index.constant);
    }
    // It is an error only where dmd folds the constants of the expression.
    if (!isSlice && index.isConstant
            && index.constant >= reading.elaboration.lengthOf(array.type))
        reading.notImplemented(
            indexNode,
            "a constant index that a static array does not have",
        );

    const type = reading.elaboration.nextOf(array.type);
    const place = elementPlace(
        reading,
        reading.placeOf(slice),
        reading.placeOf(index),
        reading.factsOf(type).size,
        node,
    );
    // `auto`: it is a variable only when the array is one.
    auto result = Value.ofStorage(place, type);
    checkRunnable(reading, result, node);
    result.hasAddress = isSlice || array.hasAddress;
    if (!isSlice)
        result.owner = array.owner;
    return result;
}


// The number of elements of `array`, whose elements `slice` has.
private Value lengthOf(Reading)(
    ref Reading reading,
    in Value array,
    in Value slice,
) {
    import snakebite.native.value: arrayLengthOffset;

    const isSlice = reading.elaboration.kindOf(array.type)
        == TypeTable.Kind.dynamicArray;
    if (!isSlice)
        return Value.ofConstant(
            reading.elaboration.lengthOf(array.type),
            BasicType.ulong_,
        );
    if (array.isText)
        return Value.ofConstant(
            reading.lengthOfText(array),
            BasicType.ulong_,
        );
    const length = Value.ofPlace(
        CodeWriter.placeAfter(reading.placeOf(slice), arrayLengthOffset),
        BasicType.ulong_,
    );
    return length.withStorageOf(slice);
}


// The value at `node` as an index of an array with `length` elements or as a
// bound of a part of it.
private Value boundAt(Reading)(
    ref Reading reading,
    in Value length,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: converted;

    const outer = reading.dollar;
    reading.dollar = length;
    const bound = reading.settled(
        converted(reading, node, Type(BasicType.ulong_)),
    );
    reading.dollar = outer;
    return bound;
}


// The place of the element `index` of the slice at `array`. The program ends
// with an error when the slice does not have it.
private size_t elementPlace(Reading)(
    ref Reading reading,
    in size_t array,
    in size_t index,
    in size_t stride,
    in NodeIndex node,
) {
    static if (!Reading.hasCode)
        return 0;
    else {
        import snakebite.backends.bytecode.vm:
            Arg, CompareKind, Comparison;
        import snakebite.language.call.druntimehook: DruntimeHook;
        import snakebite.native.value: arrayLengthOffset, TypeFacts;

        const length = CodeWriter.placeAfter(array, arrayLengthOffset);
        CodeWriter.PendingJumps inside;
        reading.addPending(inside, reading.branchOnComparison(
            Comparison.lessThan,
            CompareKind.unsigned,
            /*jumpWhen*/ true,
            index,
            length,
            size_t.sizeof,
        ));
        reading.callFileLineHook(
            reading.elaboration.planOf(DruntimeHook.indexBounds),
            [
                Arg(index, /*offset*/ 0, size_t.sizeof),
                Arg(length, /*offset*/ 0, size_t.sizeof),
            ],
            reading.elaboration.fileNameAddress(reading.source.module_),
            reading.elaboration.lineOf(reading.source, node),
        );
        reading.resolveHere(inside);
        const address = reading.reserveTemporary(TypeFacts.pointer);
        reading.loadElementAddress(address, array, stride, index);
        return CodeWriter.placeBehind(address);
    }
}


// `a[]` or `a[b .. c]`: a part of a sequence, the type of a slice, or a slice.
private Entity sliced(Reading)(ref Reading reading, in NodeIndex node) {
    static import snakebite.frontends.rules.compiletime;

    const parts = reading.parts!SliceParts(node);
    const base = entityOf(reading, parts.base);
    if (reading.isInvalid)
        return Entity(Value.init);
    const isValue = base.isValue || base.meaning.isValue
        || isFunction(reading, base.meaning);
    if (!isValue)
        return Entity(snakebite.frontends.rules.compiletime.sliced(
            reading.elaboration,
            reading.source,
            node,
            base.meaning,
        ));

    const array = valueOf(reading, base, parts.base);
    if (!isArray(reading, array, node))
        return Entity(reading.invalid);
    const isSlice = reading.elaboration.kindOf(array.type)
        == TypeTable.Kind.dynamicArray;
    const type = reading.elaboration.arrayOf(
        reading.elaboration.nextOf(array.type),
    );
    const whole = isSlice
        ? array.reinterpreted(type)
        : sliceOfArray(reading, array, node);
    if (reading.isAbsent(parts.first))
        return Entity(whole);

    const slice = keptBefore(reading, whole, parts);
    const length = lengthOf(reading, array, slice);
    const first = boundAt(reading, length, parts.first);
    const kept = reading.node(parts.end).assigns
        ? reading.owned(first)
        : first;
    const end = boundAt(reading, length, parts.end);
    if (reading.isInvalid)
        return Entity(Value.init);
    return Entity(part(reading, slice, kept, end, node));
}


private Value keptBefore(Reading)(
    ref Reading reading,
    in Value slice,
    in SliceParts parts,
) {
    const isChanged = reading.node(parts.first).assigns
        || reading.node(parts.end).assigns;
    return isChanged ? reading.owned(slice) : reading.settled(slice);
}


// The elements of `slice` from `first` on up to `end`.
private Value part(Reading)(
    ref Reading reading,
    in Value slice,
    in Value first,
    in Value end,
    in NodeIndex node,
) {
    const result = reading.temporary(slice.type);
    static if (Reading.hasCode) {
        import snakebite.backends.bytecode.vm:
            Arg, CompareKind, Comparison;
        import snakebite.backends.bytecode.writer:
            Arithmetic, arithmeticHandler, threeAddress;
        import snakebite.language.call.druntimehook: DruntimeHook;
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
        reading.addPending(outside, branch(low, high, /*jumpWhen*/ false));
        reading.addPending(inside, branch(high, length, /*jumpWhen*/ true));
        reading.resolveHere(outside);
        reading.callFileLineHook(
            reading.elaboration.planOf(DruntimeHook.sliceBounds),
            [
                Arg(low, /*offset*/ 0, size_t.sizeof),
                Arg(high, /*offset*/ 0, size_t.sizeof),
                Arg(length, /*offset*/ 0, size_t.sizeof),
            ],
            reading.elaboration.fileNameAddress(reading.source.module_),
            reading.elaboration.lineOf(reading.source, node),
        );
        reading.resolveHere(inside);
        const element = reading.elaboration.nextOf(slice.type);
        reading.loadElementAddress(
            result + arrayPointerOffset,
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
    return first.isConstant && end.isConstant
        ? part.withLength(end.constant - first.constant)
        : part;
}


// A slice of all elements of the static array `array`.
package Value sliceOfArray(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex node,
) {
    import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;

    // `auto`: the rules change it.
    auto elaboration = reading.elaborationPointer;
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
    return slice.withLength(elaboration.lengthOf(array.type));
}
