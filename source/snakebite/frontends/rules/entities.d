module snakebite.frontends.rules.entities;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.meanings: FieldIndex, FunctionIndex, Meaning;
import snakebite.frontends.rules.overloads: HasReceiver;
import snakebite.frontends.rules.plainfunctions: isFunctionSymbol;
import snakebite.frontends.rules.properties: isOfNumber, isOfType;
import snakebite.frontends.rules.reading: Code, FieldOfLiteral;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value:
    Access, Addressable, Owner, Unused, Value;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, DotParts, IndexParts, Node, Operator, Qualifiers, Safety,
    SliceParts;
import snakebite.language.call.druntimehook: DruntimeHook;
import std.typecons: Flag, nullable, Nullable;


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


// The value of the name at `node` that the parser gave a slot. Most operands
// are a variable of the function, so no `Entity` is made for one.
package Value slotValue(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    const meaning = meaningOf(*reading.elaboration, reading.source, node);
    if (meaning.isLocal)
        return readValue(reading, localValue(reading, meaning), node);
    const entity = entityWith(reading, meaning, node);
    return valueOf(reading, withValue(reading, entity, node), node);
}


// What the expression at `node` is. A variable is its value.
package Entity entityOf(Reading)(ref Reading reading, in NodeIndex node) {
    return withValue(reading, namedEntity(reading, node), node);
}


// `entity`, or its value when it is a variable that is not in the frame.
private Entity withValue(Reading)(
    ref Reading reading,
    Entity entity,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.variables: variableValue;
    import snakebite.frontends.rules.withs: isOfSubject;

    if (!entity.isValue && entity.meaning.isVariable) {
        // `auto`: it gets what D says when nothing uses it.
        auto value = variableValue(reading, entity.meaning.variable, node);
        if (isOfSubject(reading, entity.meaning, node))
            value.unused = Unused.ofComma;
        entity = Entity(value);
    }
    return entity;
}


// As `entityOf`, but a variable that is not in the frame is the variable itself.
package Entity namedEntity(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.calls: calledInstance, isOneOfProperties;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.expressions: valueAt = expression;
    import snakebite.frontends.rules.requests: instanceMeaning, templateAt;

    if (reading.isInvalid)
        return Entity(Value.init);
    final switch (reading.node(node).kind) with (Node.Kind) {
        case dot:
            return member(reading, node);
        case index:
            return indexed(reading, node);
        case slice:
            return sliced(reading, node, IsInner.no);
        case dereference:
            return dereferenced(reading, node);
        case addressOf:
            return Entity(address(reading, node));
        case call, dollar, integer, boolean, binary, unary, conditional, cast_,
                andAnd, orOr, not, assign, prefixStep, postfixStep, comma,
                arrayLiteral, typeid_, new_:
            return Entity(valueAt(reading, node));
        case instance: {
            const template_ = reading.firstChild(node);
            const isMember = reading.node(template_).kind == Node.Kind.dot;
            const symbol = isMember
                ? Meaning.unset
                : templateAt(*reading.elaboration, reading.source, template_);
            if (isMember || isOneOfProperties(*reading.elaboration, symbol)) {
                const call = calledInstance(reading, node);
                if (!call.isNull)
                    return Entity(call.get);
                goto case;
            }
            const meaning = instanceMeaning(
                *reading.elaboration,
                reading.source,
                node,
                symbol,
            );
            return entityWith(reading, meaning, node);
        }
        case name, slot, moduleScope, null_, floating_, string_,
                functionLiteral, missing, fileName, lineNumber, is_, traits,
                basicType, obsoleteType, qualified, pointer, functionType,
                parameterType, typeof_, vector, namedArgument:
        // The meaning at compile time stops at each of these.
        case parameter, absent, break_, continue_, breakTo, continueTo, goto_,
                gotoDefault, variable, uninitialized, compound, if_, while_,
                do_, for_, switch_, finalSwitch, case_, caseRange, default_,
                gotoCase, label, foreach_, foreachReverse, return_, with_,
                plainName, typeKeyword, templateRecord, importedName,
                localImport, foreachForm, variableRecord, alias_, enumConstant,
                enumType, enumMember, successor, aggregate, field, template_,
                templateParameter, aliasAssign, staticVariable, staticIf,
                staticForeach, staticAssert, assert_:
        case Node.Kind.expression:
            const meaning =
                meaningOf(*reading.elaboration, reading.source, node);
            return entityWith(reading, meaning, node);
    }
}


// The entity that the source at `node` names, which has `meaning`.
pragma(inline, true)
private Entity entityWith(Reading)(
    ref Reading reading,
    in Meaning meaning,
    in NodeIndex node,
) {
    if (meaning.isRuntime)
        return Entity(compilingFlag(reading));
    if (meaning.isLocal)
        return Entity(localValue(reading, meaning));
    return meaning.isField
        ? ofField(reading, meaning, node)
        : Entity(meaning);
}


// The value of `__ctfe`, the one name of a value that the compiler has. The
// code runs in the program, and D does not know the value before that.
private Value compilingFlag(Reading)(ref Reading reading) {
    // D has it in functions only.
    if (Reading.hasCode && reading.function_.isNone)
        return reading.invalid;
    const place = reading.temporary(BasicType.bool_);
    const isAtCompileTime = false;
    reading.store(Value.ofConstant(isAtCompileTime, BasicType.bool_), place);
    return Value.ofPlace(place, BasicType.bool_);
}


// What `meaning`, which the expression at `node` has, is: a field is one of
// `this`.
private Entity ofField(Reading)(
    ref Reading reading,
    in Meaning meaning,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.withs: subjectFor;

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
    // Its type has properties, such as `S.a.sizeof`.
    return Entity(meaning);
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
    auto elaboration = reading.elaboration;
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
    const this_ = elaboration.meaningIn(elaboration.scopeOf(instance), slot);
    return this_.isLocal
        ? localValue(reading, this_).nullable
        : Nullable!Value.init;
}


// The value of the variable or the parameter that `meaning` is. It is the
// value of most operands, so there is no call for it.
pragma(inline, true)
private Value localValue(Reading)(ref Reading reading, in Meaning meaning) {
    import snakebite.frontends.rules.checking: valueOfTyped;
    import snakebite.frontends.rules.meanings: TypedValue;

    const local = &reading.elaboration.locals[meaning.local];
    // A function literal can return a `ref` to a variable of the function
    // around it.
    const ownerOfOwn = local.isRef ? Owner.caller : Owner.function_;
    const owner = reading.isOwn(meaning.local) ? ownerOfOwn : Owner.other;
    if (!local.constant.isNull) {
        // `auto`: it gets what D knows of the variable.
        auto constant =
            valueOfTyped(TypedValue(local.type, local.constant.get));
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
    value.access = local.isRef ? Access.behindPointer : Access.direct;
    if (!local.range.isNull)
        value.range = local.range.get;
    if (local.isTemporary)
        value.unused = Unused.ofTemporary;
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
        return readValue(reading, entity.value, node);
    const meaning = entity.meaning;
    if (meaning.isField) {
        if (!Reading.hasCode || isInContext(reading))
            reading.notImplemented(node, "a field with no `this`");
        return reading.invalid;
    }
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


// `value`, which the code reads for the expression at `node`.
private Value readValue(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    if (isSharedRead(value) && node != reading.target) {
        const kind = reading.elaboration.kindOf(value.type);
        // Code reads parts of an array or a struct, and not the whole.
        if (!kind.isAggregate && kind != TypeTable.Kind.staticArray)
            reading.addHidden;
    }
    return value;
}


// Whether `value` is of a `shared` variable. dmd takes a read of one as an
// operation with an effect (`el_sideeffect`).
private bool isSharedRead(in Value value) @safe @nogc nothrow pure {
    return value.isShared && value.type.qualifiers & Qualifiers.shared_;
}


// The first of the templates that `symbol` stands for.
private ref templateOf(Reading)(ref Reading reading, in Meaning symbol) {
    const set = reading.elaboration.symbolOf(symbol);
    return reading.elaboration.scopeOf(set.module_).template_(set.template_);
}


// The callee `a.b` of a call: what `b` means, and the value `a` when it is the
// first argument.
package struct Receiver {
    package Meaning callee;
    package Nullable!Value value;
    // Whether the callee is a member of the struct that `a` is.
    package HasReceiver isMember;
    // The callee when it is a field, whose value is a pointer to a function.
    package Nullable!Value pointer;
}


// What the callee `a.b` at `node` is.
package Receiver receiverOf(Reading)(ref Reading reading, in NodeIndex node) {
    const parts = reading.parts!DotParts(node);
    const name = reading.source.identifierAt(parts.name);
    reading.fieldOfLiteral = FieldOfLiteral(parts.base, name);
    const base = entityOf(reading, parts.base);
    if (reading.isInvalid)
        return Receiver(Meaning.invalid);
    if (!isRuntime(reading, base, parts))
        return Receiver(ofMeaning(reading, base.meaning, node));
    const own = valueOf(reading, base, parts.base);
    if (!own.isUsable)
        return Receiver(Meaning.invalid);
    const value = holderOf(reading, own, name, node);
    const member = memberIn(reading, value.type, name, node);
    if (member.isField)
        return Receiver(
            pointer: fieldValue(reading, value, member.field, node).nullable,
        );
    if (namesFunction(reading, member))
        return Receiver(
            member,
            reading.settled(value).nullable,
            HasReceiver.yes,
        );
    if (member != Meaning.unset)
        return Receiver(member);
    checkHasMembers(reading, value, node);
    if (isProperty(reading, value, name, node))
        reading.notImplemented(node, "a call of a property");
    return Receiver(functionFor(reading, parts.name), Nullable!Value(value));
}


// As `functionOf`, for a function that D does not call in a `typeof` or in a
// `__traits(compiles)`: it calls a `@property`.
package Meaning uncalledMember(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const member = functionOf(reading, node);
    const isCalled = member != Meaning.unset
        && templateOf(reading, member).attributes.isProperty;
    return isCalled ? Meaning.unset : member;
}


// The function that `a.b` at `node` names when it is a member of the value `a`,
// or `Meaning.unset`.
private Meaning functionOf(Reading)(ref Reading reading, in NodeIndex node) {
    const parts = reading.parts!DotParts(node);
    const base = entityOf(reading, parts.base);
    if (reading.isInvalid || !isRuntime(reading, base, parts))
        return Meaning.unset;
    const own = valueOf(reading, base, parts.base);
    if (!own.isUsable)
        return Meaning.unset;
    const name = reading.source.identifierAt(parts.name);
    const value = holderOf(reading, own, name, node);
    const member = memberIn(reading, value.type, name, node);
    return isFunctionSymbol(*reading.elaboration, member)
        ? member
        : Meaning.unset;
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
    if (base.isValue)
        return true;
    const name = reading.source.identifierAt(parts.name);
    // It says something of the function, which does not run.
    if (name == Identifiers.WellKnown.mangleof_)
        return base.meaning.isValue;
    if (namesFunction(reading, base.meaning))
        return true;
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
    return meaning.isFunction
        || isFunctionSymbol(*reading.elaboration, meaning);
}


// What the pointer `pointer`, a part of the expression at `node`, points to.
package Value behind(Reading)(
    ref Reading reading,
    in Value pointer,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: checkRunnable;

    if (reading.elaboration.isFunctionPointer(pointer.type))
        reading.notImplemented(node, "a function behind a pointer, as a value");
    const type = pointer.type.isAny(BasicType.null_)
        ? Type(BasicType.noreturn_)
        : reading.elaboration.nextOf(pointer.type);
    // An address in other storage goes to the frame.
    const isInFrame = !pointer.isShared || CodeWriter.isInFrame(pointer.place);
    const slot = isInFrame
        ? reading.placeOf(pointer)
        : reading.owned(pointer).place;
    // `auto`: it gets the owner.
    auto value = Value.ofStorage(CodeWriter.placeBehind(slot), type);
    value.owner = pointer.points;
    value.access = pointer.isShared && isInFrame
        ? Access.behindVariable
        : Access.behindPointer;
    if (value.type.isAny(BasicType.void_))
        reading.notImplemented(node, "a value behind a pointer to `void`");
    checkRunnable(reading, value, node);
    return value;
}


// `&a`.
private Value address(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.constructors: addAddressed;
    import snakebite.frontends.rules.variables: storedVariable;

    const operandNode = reading.firstChild(node);
    if (reading.node(operandNode).kind == Node.Kind.dot)
        reading.addressedMember = operandNode;
    const operand = namedEntity(reading, operandNode);
    if (reading.isInvalid)
        return Value.init;
    if (!operand.isValue && operand.meaning.isVariable) {
        const variable =
            storedVariable(reading, operand.meaning.variable, operandNode);
        return addressAs(
            reading,
            variable,
            reading.elaboration.pointerTo(variable.type),
        );
    }
    if (!operand.isValue) {
        if (namesFunction(reading, operand.meaning))
            return addressOfFunction(reading, node, operand.meaning);
        if (operand.meaning.isSequence)
            reading.notImplemented(node, "`&` before a sequence");
        if (isPartOfConstant(reading, operandNode))
            reading.notImplemented(node, "the address of a part of a constant");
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
    addAddressed(reading, operandNode);
    // dmd permits the address of a field and of an element in `@safe` code.
    // With `-preview=dip1000` it permits that of a variable too.
    if (isVariable(reading, operandNode)
            && !reading.elaboration.hasDip1000)
        reading.findings.safe = Finding.broken;
    return addressAs(reading, value, reading.elaboration.pointerTo(value.type));
}


// Whether the expression at `node`, which is known at compile time, is `a[b]`
// where `a` is a constant. An item of a sequence is no part of one: it is what
// the program gave, such as the type `T[0]`.
private bool isPartOfConstant(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    if (reading.node(node).kind != Node.Kind.index)
        return false;
    const base = reading.firstChild(node);
    return !meaningOf(*reading.elaboration, reading.source, base).isSequence;
}


// `&f`, where `callee` is what `f` means.
private Value addressOfFunction(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Meaning callee,
) {
    import snakebite.frontends.rules.nativecalls: addressOf;

    const pointed = pointedFunction(reading, node, callee);
    if (reading.isInvalid)
        return Value.init;
    const index = pointed.function_;
    const place = reading.temporary(pointed.type);
    static if (Reading.hasCode)
        reading.loadFixedAddress(place, addressOf(*reading.elaboration, index));
    return Value.ofPlace(place, pointed.type);
}


// A function whose address the source takes.
package struct PointedFunction {
    package FunctionIndex function_;
    // Of the pointer to it.
    package Type type;
}


// The function in the `&f` at `node`, where `callee` is what `f` means.
package PointedFunction pointedFunction(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Meaning callee,
) {
    import snakebite.frontends.rules.calls: isKnown;
    import snakebite.frontends.rules.functiontypes: typeOfFunction;
    import snakebite.frontends.rules.plainfunctions: isOneFunction;
    import snakebite.frontends.rules.requests: plainFunction;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // `auto`: it gets the function that the name means.
    auto function_ = Meaning.init;
    if (callee.isFunction)
        function_ = callee;
    else {
        const set = elaboration.symbolOf(callee);
        if (!isOneFunction(*elaboration, set))
            reading.notImplemented(
                node,
                "the address of one of more functions or of a template",
            );
        function_ = plainFunction(
            *elaboration,
            reading.source,
            node,
            set,
            set.template_,
        );
    }
    if (!function_.isFunction) {
        reading.invalid;
        return PointedFunction.init;
    }
    const index = function_.function_;
    if (!elaboration.functionAt(index).notRunnable.isNone)
        reading.notImplemented(node, "the address of this function");
    if (!isKnown(reading, node, index, /*needsAttributes*/ true)) {
        reading.invalid;
        return PointedFunction.init;
    }
    const type = elaboration.pointerTo(
        typeOfFunction(*elaboration, reading.source, node, index),
    );
    return PointedFunction(index, type);
}


// Stops at the member at `node` of `value` when that is an object of a class.
private void checkHasMembers(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    if (reading.elaboration.kindOf(value.type) == TypeTable.Kind.class_)
        reading.notImplemented(node, "a member of a class");
}


// Whether `value`, that of the expression at `node`, is what a variable holds,
// or all or a part of the array in one.
package bool isOfVariable(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    final switch (reading.node(node).kind) with (Node.Kind) {
        case name, slot, dot, moduleScope, index, dereference:
            return value.isShared && !value.isOfCall;
        case slice:
            return isVariable(reading, reading.parts!SliceParts(node).base);
        case integer, boolean, null_, floating_, string_, dollar,
                functionLiteral, binary, unary, conditional, cast_, andAnd,
                orOr, not, assign, prefixStep, postfixStep, comma, call,
                addressOf, instance, arrayLiteral, is_, traits, typeid_,
                fileName, lineNumber, new_, missing, namedArgument, basicType,
                obsoleteType, qualified, pointer, functionType, parameterType,
                typeof_, vector:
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
            return false;
    }
}


// Whether the expression at `node` is the name of a variable or a parameter. In
// D, `this` is not one.
package bool isVariable(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.constructors: isThis;

    const kind = reading.node(node).kind;
    return (kind == Node.Kind.name || kind == Node.Kind.slot)
        && !isThis(reading, node)
        && meaningOf(*reading.elaboration, reading.source, node).isLocal;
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
    reading.refersTo(value.owner);
    pointer.points = value.owner;
    return pointer;
}


// `a.b`: a property of a type or a value, or a call of `b` with `a`.
private Entity member(Reading)(ref Reading reading, in NodeIndex node) {
    const parts = reading.parts!DotParts(node);
    const name = reading.source.identifierAt(parts.name);
    if (name == Identifiers.WellKnown.offsetof_)
        return Entity(offsetOf(reading, parts.base));
    if (!isOfType(name))
        return memberAt(reading, node, parts);
    // Only the type of `a` counts, and nothing runs it.
    Entity result;
    reading.readDropped({ result = memberAt(reading, node, parts); });
    return result;
}


// The offset of the field that the expression at `node` names, in the struct
// or the union that has it: of a value, of what a pointer points to, or of a
// type.
private Value offsetOf(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.layouts: layoutOf;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (reading.node(node).kind != Node.Kind.dot)
        reading.notImplemented(node, "`.offsetof` of this expression");
    const parts = reading.parts!DotParts(node);
    Entity base;
    // Only the type of the base counts, and nothing runs it.
    reading.readDropped({ base = entityOf(reading, parts.base); });
    if (reading.isInvalid)
        return Value.init;
    if (!base.isValue && !base.meaning.isType)
        reading.notImplemented(node, "`.offsetof` of this expression");
    const type = base.isValue ? base.value.type : base.meaning.type;
    const isBehind = base.isValue
        && elaboration.kindOf(type) == TypeTable.Kind.pointer;
    const holder = isBehind ? elaboration.nextOf(type) : type;
    const name = reading.source.identifierAt(parts.name);
    const field = memberIn(reading, holder, name, node);
    if (!field.isField)
        reading.notImplemented(node, "`.offsetof` of what is not a field");
    // The offset is that of a field in the layout.
    layoutOf(*elaboration, reading.source, node, holder);
    return Value.ofConstant(
        elaboration.field(field.field).offset,
        BasicType.ulong_,
    );
}


private Entity memberAt(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in DotParts parts,
) {
    import snakebite.frontends.rules.arrayliterals: hasEffects;
    import snakebite.frontends.rules.calls: callWithoutParentheses;
    import snakebite.frontends.rules.properties: ofType;
    import snakebite.frontends.rules.variables: variableValue;

    const start = reading.mark;
    const name = reading.source.identifierAt(parts.name);
    if (name == Identifiers.WellKnown.length_) {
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
    reading.fieldOfLiteral = FieldOfLiteral(parts.base, name);
    const base = entityOf(reading, parts.base);
    if (reading.isInvalid)
        return Entity(Value.init);
    if (!isRuntime(reading, base, parts)) {
        const meaning = ofMeaning(reading, base.meaning, node);
        return meaning.isField
            ? ofField(reading, meaning, node)
            : Entity(meaning);
    }
    const own = valueOf(reading, base, parts.base);
    if (!own.isUsable)
        return Entity(reading.invalid);
    const value = holderOf(reading, own, name, node);
    const member = memberIn(reading, value.type, name, node);
    if (member.isField) {
        import snakebite.frontends.rules.layouts: hasPointers;

        // Another field can have the bytes of an address.
        const isUnion = reading.elaboration.kindOf(value.type)
            == TypeTable.Kind.union_;
        if (isUnion && hasPointers(*reading.elaboration, value.type))
            reading.addComparison(node, /*isOfText*/ true);
        // `auto`: it loses what D says when nothing uses the value itself.
        auto field = fieldValue(reading, value, member.field, node);
        field.unused = Unused.refused;
        return Entity(field);
    }
    if (isFunctionSymbol(*reading.elaboration, member)
            && node == reading.addressedMember)
        reading.notImplemented(node, "the address of a member function");
    if (namesFunction(reading, member))
        return Entity(callWithoutParentheses(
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
        if (!member.isVariable)
            return Entity(member);
        // `auto`: it gets what D says when nothing uses it.
        auto variable = variableValue(reading, member.variable, node);
        variable.unused = Unused.ofComma;
        return Entity(variable);
    }
    const isNumber = reading.elaboration.valuesOf(value.type).isBasic;
    if (isOfType(name) || (isNumber && isOfNumber(name))) {
        // Nothing runs the value: only its type counts.
        reading.discardSince(start);
        return Entity(ofType(
            *reading.elaboration,
            reading.source,
            node,
            value.type,
            name,
        ));
    }
    checkHasMembers(reading, value, node);
    // dmd often, but not always, takes the length of a literal and drops the
    // effects of its elements.
    if (name == Identifiers.WellKnown.length_
            && reading.node(parts.base).kind == Node.Kind.arrayLiteral
            && hasEffects(reading, parts.base))
        reading.notImplemented(
            node,
            "the length of an array literal with a side effect",
        );
    if (isProperty(reading, value, name, node)) {
        // The type gives the length of a static array, and D drops the array.
        const isLength = name == Identifiers.WellKnown.length_;
        const subject = reading.withoutEnum(value);
        // dmd takes the pointer in each arm, where a string constant has
        // another address then.
        const isOfChoice = name == Identifiers.WellKnown.ptr_
            && hasChoice(reading, parts.base) && isSliceValue(reading, subject);
        if (isOfChoice)
            reading.notImplemented(node, "`.ptr` of a `?:`");
        if (isLength && !isSliceValue(reading, subject))
            reading.discardSince(start);
        return property(reading, subject, name, node);
    }
    return Entity(callWithoutParentheses(
        reading,
        node,
        functionFor(reading, parts.name),
        Nullable!Value(value),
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
    import snakebite.frontends.rules.enums: memberOfEnum = memberOf;

    const kind = reading.elaboration.kindOf(type);
    if (kind == TypeTable.Kind.enum_)
        return memberOfEnum(*reading.elaboration, type, name);
    return kind.isAggregate
        ? memberOf(*reading.elaboration, type, name, reading.source, node)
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
    import snakebite.frontends.rules.lifetimes: isPlainLiteral, kept;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (value.isLiteral || value.isConstant) {
        const constant = constantField(reading, value, index, node);
        if (reading.isInvalid || !constant.isNull)
            return constant.get(Value.init);
    }
    const holder = kept(reading, value, node);
    if (reading.isInvalid)
        return Value.init;
    // The offset is that of a field in the layout.
    layoutOf(*elaboration, reading.source, node, value.type);
    const field = elaboration.field(index);
    if (elaboration.kindOf(value.type) == TypeTable.Kind.union_)
        stopAtUnsafeField(reading, value.type, field.type, node);
    // `auto`: it gets the owner.
    auto part = Value.ofStorage(
        CodeWriter.placeAfter(
            reading.placeOf(holder),
            cast(size_t) field.offset,
        ),
        elaboration.qualified(field.type, value.type.qualifiers),
    );
    part.access = value.access;
    part.addressable = isPlainLiteral(reading, value)
        ? Addressable.no
        : Addressable.yes;
    // D permits a `ref` to a field of what a call gives.
    part.owner = value.hasAddress ? value.owner : Owner.unknown;
    if (!part.type.isBasic)
        part.points = value.points;
    checkRunnable(reading, part, node);
    return part;
}


// Stops where dmd can refuse the access at `node`, to a field of the type
// `field` of the union `type`, in `@safe` code. Each field of a union has the
// storage of the others.
private void stopAtUnsafeField(Reading)(
    ref Reading reading,
    in Type type,
    in Type field,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.layouts: hasPointers;

    // dmd refuses it only where the text says `@safe`: a function that has no
    // such attribute gets it all the same.
    if (reading.promises.safety == Safety.safe
            && hasPointers(*reading.elaboration, field))
        reading.notImplemented(node, "a pointer of a union in `@safe` code");
    if (!reading.needsAttributes)
        return;
    const aggregate = reading.elaboration.aggregateOf(type);
    foreach (i; 0 .. aggregate.numFields) {
        const other = reading.elaboration
            .field(FieldIndex(aggregate.first.value + i));
        // A write to one of them can change a `const` value.
        if (other.type.qualifiers != field.qualifiers)
            reading.notImplemented(
                node,
                "a union whose fields have different qualifiers",
            );
    }
}


// The field `index` of `value`, a literal or a constant, which the expression
// at `node` names, when it is a constant in the text or an initial value, or
// null: dmd folds it.
private Nullable!Value constantField(Reading)(
    ref Reading reading,
    in Value value,
    in FieldIndex index,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: initialOf;
    import snakebite.frontends.rules.checking: knownValue;
    import snakebite.frontends.rules.lifetimes: hasLifetime, isDestroyed;
    import snakebite.frontends.rules.order: canBeSeen;
    import std.range: drop;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (value.isConstant && hasLifetime(reading, value.type))
        reading.notImplemented(node, "a field of an initial value");
    if (isDestroyed(reading, value.type)) {
        // dmd gives the literal a variable, and does not fold its fields.
        return Nullable!Value.init;
    }
    const type = elaboration
        .qualified(elaboration.field(index).type, value.type.qualifiers);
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
    // dmd puts the value of the field in the place of the expression, and the
    // code of the other fields is gone (`visitDotVar` in `optimize.d`).
    // Not `auto`, which is `const` here: it goes from each field to the next.
    uint other = first.value;
    foreach (argument; arguments.save)
        if (other++ != index.value && canBeSeen(reading, argument))
            reading.notImplemented(node, "a field of a literal with effects");
    if (hasLifetime(reading, value.type))
        reading.notImplemented(node, "a field of a literal with a postblit");
    if (arguments.drop(index.value - first.value).empty)
        return initial;
    const use = reading.fieldOfLiteral;
    if (use.literal != base || !use.isRead)
        reading.notImplemented(node, "a field of a literal");
    return use.value;
}


// The function that `b` in `a.b` is, for a value `a` with no such member: one
// of the module, or of a module that it imports.
private Meaning functionFor(Reading)(
    ref Reading reading,
    in NodeIndex nameNode,
) {
    import snakebite.frontends.rules.names: outerMeaning;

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
    return outerMeaning(*reading.elaboration, reading.source, name, nameNode);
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
        case struct_, union_:
            return memberIn(reading, next, name, node) == Meaning.unset
                ? value
                : behind(reading, value, node);
        case associativeArray, enum_, class_, functionLiteral, function_,
                parameter, placeholder:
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

    const kind = reading.elaboration
        .kindOf(reading.elaboration.valuesOf(value.type));
    const isArray = kind == TypeTable.Kind.dynamicArray
        || kind == TypeTable.Kind.staticArray;
    // The names of the source are not a closed set.
    switch (name.value) with (WellKnown) {
        case length_.value, ptr_.value:
            return isArray;
        case init_.value, sizeof_.value, alignof_.value:
            return true;
        // These are functions of druntime.
        case dup_.value, idup_.value:
            return false;
        case tupleof_.value, stringof_.value,
                mangleof_.value, offsetof_.value, classinfo_.value,
                keys_.value, values_.value, min_.value, max_.value, re_.value,
                im_.value:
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
    import snakebite.frontends.rules.strings: pointerTo;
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
    if (name == WellKnown.length_ && value.isText)
        return Entity(
            Value.ofConstant(reading.lengthOfText(value), BasicType.ulong_),
        );
    const isPointer = name == WellKnown.ptr_;
    // Nothing is at the address when the array is empty.
    if (isPointer
            && (isSlice || elaboration.lengthOf(value.type) == 0))
        reading.findings.safe = Finding.broken;
    if (isPointer && value.isText) {
        const next = elaboration.nextOf(value.type);
        // `auto`: it gets what D says when nothing uses it.
        auto address =
            pointerTo(reading, value, elaboration.pointerTo(next));
        address.unused = Unused.ofProperty;
        return Entity(address);
    }
    if (isPointer && !isSlice) {
        if (!value.hasAddress || value.isConstant)
            reading.notImplemented(node, "`.ptr` of this static array");
        const next = elaboration.nextOf(value.type);
        // `auto`: it gets what D says when nothing uses it.
        auto address = addressAs(reading, value, elaboration.pointerTo(next));
        address.unused = Unused.ofProperty;
        return Entity(address);
    }
    const type = isPointer
        ? elaboration.pointerTo(elaboration.nextOf(value.type))
        : Type(BasicType.ulong_);
    const offset = isPointer ? arrayPointerOffset : arrayLengthOffset;
    const place = CodeWriter.placeAfter(reading.placeOf(value), offset);
    // `auto`: it gets the owner. An assignment to it is one that this frontend
    // does not have, so it has no address.
    auto part = Value.ofPlace(place, type).withStorageOf(value);
    part.points = isPointer ? value.points : Owner.other;
    part.unused = Unused.ofProperty;
    return Entity(part);
}


// The value `a` when the expression at `node` is `a.tupleof`, the fields of a
// value of a struct, or null.
private Nullable!Value valueOfTupleof(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: demandFields;

    if (reading.node(node).kind != Node.Kind.dot)
        return Nullable!Value.init;
    const parts = reading.parts!DotParts(node);
    if (reading.source.identifierAt(parts.name)
            != Identifiers.WellKnown.tupleof_)
        return Nullable!Value.init;
    const start = reading.mark;
    const base = entityOf(reading, parts.base);
    const isValue = !reading.isInvalid && (base.isValue
        || base.meaning.isValue || namesFunction(reading, base.meaning));
    if (!isValue) {
        reading.discardSince(start);
        return Nullable!Value.init;
    }
    const value = valueOf(reading, base, parts.base);
    if (reading.isInvalid)
        return Nullable!Value(value);
    // dmd has the context of a value as a field here.
    const isKnown = reading.elaboration.kindOf(value.type).isAggregate
        && demandFields(*reading.elaboration, value.type)
            .contextFunction.isNone;
    if (!isKnown)
        reading.notImplemented(node, "`.tupleof` of what is no plain struct");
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
    import snakebite.frontends.rules.order: canAssign, isOrderSeen;

    const parts = reading.parts!IndexParts(node);
    const fields = valueOfTupleof(reading, parts.base);
    if (reading.isInvalid)
        return Entity(Value.init);
    if (!fields.isNull)
        return Entity(fieldAt(reading, fields.get, parts.index, node));
    const isIndexVariable = reading.node(parts.index).kind == Node.Kind.slot;
    const isSeen = isOrderSeen(reading, parts.base, parts.index)
        || isOrderSeen(reading, parts.index, parts.base)
        || (isIndexVariable && canAssign(reading, parts.base));
    const isMarked = isSeen || canAssign(reading, parts.base);
    const start = isMarked ? reading.mark : Reading.Mark.init;
    return partOf!(snakebite.frontends.rules.compiletime.indexed)(
        reading,
        node,
        parts.base,
        (in Value array) => elementOf(reading, array, node, isSeen, start),
    );
}


// The element of `base`, an array or a pointer, of the index at `node`.
// `isSeen` says whether the order of the base and the index can count. The code
// of the base starts at `start` when it can, or when the base can have an
// effect.
private Value elementOf(Reading)(
    ref Reading reading,
    in Value base,
    in NodeIndex node,
    in bool isSeen,
    in Reading.Mark start,
) {
    import snakebite.frontends.rules.expressions: lastOperand;
    import snakebite.frontends.rules.order: Division, heldBefore;
    import snakebite.frontends.rules.pointers: isPointer, moved;

    if (!isPointer(reading, base)) {
        if (!isArray(reading, base, node))
            return reading.invalid;
        // The index of a static array that is a variable reads the variable.
        if (isSharedRead(base) && base.access == Access.direct
                && !isSliceValue(reading, base))
            reading.addHidden;
        const operands = isSeen
            ? elementOperandsInOrder(reading, base, node, start)
            : elementOperands(reading, base, node, start);
        // dmd puts the element in the place of the expression before it
        // converts the value.
        const baseNode = reading.parts!IndexParts(node).base;
        if (!reading.isInvalid && operands.index.isConstant
                && reading.node(baseNode).kind == Node.Kind.arrayLiteral)
            reading.notImplemented(node, "an element of an array literal");
        return reading.isInvalid
            ? Value.init
            : element(reading, operands, node);
    }
    const indexNode = reading.parts!IndexParts(node).index;
    const pointer = heldBefore(reading, base, indexNode, Division.first);
    const index = lastOperand(reading, indexNode);
    if (reading.isInvalid)
        return Value.init;
    const target = moved(reading, node, Operator.add, pointer, index);
    // `auto`: it gets the owner.
    auto result = behind(reading, reading.settled(target), node);
    // dmd does not look through the index of a pointer (`visitIndex` in
    // `escape.d`).
    result.owner = Owner.other;
    return result;
}


// `a[b]` or `a[b .. c]` at `node`, where `baseNode` is `a`. `ofMeaning` gives
// it when `a` has a meaning at compile time only, and `ofBase` when `a` has a
// value.
private Entity partOf(alias ofMeaning, Reading, OfBase)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex baseNode,
    scope OfBase ofBase,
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
    return Entity(ofBase(valueOf(reading, base, baseNode)));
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
        case basic, functionLiteral, function_, parameter, placeholder:
            return false;
        case pointer, associativeArray, enum_, struct_, union_, class_:
            reading.notImplemented(node, "an index or a slice of this value");
    }
}


// What an index of an array needs.
private struct ElementOperands {
    private Value array;
    private Value index;
    // Whether the code has the check of the index already. dmd does not check
    // the value that an index gets when it runs again.
    private bool isChecked;
    // The code of a slice with an effect. dmd gives the length to the function
    // that reports a bad index as the same expression, so it runs again there.
    private CodeWriter.Part repeated;
}


// The operands of the index at `node` of `array`, whose code is there. It
// starts at `start` when it can have an effect.
private ElementOperands elementOperands(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex node,
    in Reading.Mark start,
) {
    import snakebite.frontends.rules.order: canAssign, hasDollar;
    import std.range: only;

    const parts = reading.parts!IndexParts(node);
    const indexNode = parts.index;
    ElementOperands operands;
    operands.array = reading.settled(array);
    // With a `$`, the expression of the length is a variable.
    const isRepeated = isSliceValue(reading, array)
        && canAssign(reading, parts.base) && !hasDollar(reading, indexNode);
    if (isRepeated)
        operands.repeated = reading.codeSince(start);
    const length = lengthBefore(reading, operands.array, only(indexNode));
    operands.index = boundAt(reading, length, indexNode);
    return operands;
}


// As above, when the order of the array and the index can count. The code of
// the array starts at `start`.
private ElementOperands elementOperandsInOrder(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex node,
    in Reading.Mark start,
) {
    import snakebite.frontends.rules.order:
        canAssign, hasDollar, heldBefore, placedBefore;

    const parts = reading.parts!IndexParts(node);
    const isSlice = isSliceValue(reading, array);
    const isLengthFirst = isSlice && hasDollar(reading, parts.index);
    const isOnce = reading.runsOnceSince(start);
    // `auto`: only some arrays are held.
    auto elements = reading.settled(array);
    if (!isSlice)
        elements = placedBefore(reading, elements, parts.index);
    else if (isLengthFirst && isOnce)
        elements = heldBefore(reading, elements, parts.index);
    const arrayCode = reading.codeSince(start);
    const indexStart = reading.mark;
    // `auto`: the index can change.
    auto operands = elementOperands(reading, elements, node, start);
    if (reading.isInvalid)
        return operands;
    if (isLengthFirst) {
        // The length comes first, and with it an array with an effect.
        if (!isOnce && canAssign(reading, parts.index))
            reading.repeat(arrayCode);
        return operands;
    }
    // An index that is always valid has no check, so the address of the array
    // comes first.
    if (!isSlice && isInside(reading, array, operands.index))
        return operands;

    // `auto`: the code can move.
    auto indexCode = reading.codeSince(indexStart);
    const runsAgain = canAssign(reading, parts.base) && !indexCode.runsOnce;
    const checked = runsAgain
        ? reading.owned(operands.index)
        : heldBefore(reading, operands.index, parts.base);
    if (!runsAgain)
        operands.index = checked;
    // The check needs a slice, but not a static array.
    if (!isSlice)
        checkElement(reading, operands, checked, node);
    const boundary = reading.exchange(arrayCode.first, arrayCode.end);
    if (operands.repeated != CodeWriter.Part.init)
        operands.repeated = CodeWriter.Part(boundary, reading.position);
    if (isSlice && runsAgain)
        checkElement(reading, operands, checked, node);
    operands.isChecked = !isSlice || runsAgain;
    // An index with no effect runs again, for the address of the element.
    if (runsAgain) {
        indexCode.place = indexCode.without(arrayCode);
        reading.repeat(indexCode);
    }
    return operands;
}


private void checkElement(Reading)(
    ref Reading reading,
    in ElementOperands operands,
    in Value index,
    in NodeIndex node,
) {
    static if (Reading.hasCode)
        checkIndex(
            reading,
            index,
            lengthOf(reading, operands.array),
            node,
            operands.repeated,
        );
}


private bool isSliceValue(Reading)(ref Reading reading, in Value array) {
    return reading.elaboration.kindOf(array.type)
        == TypeTable.Kind.dynamicArray;
}


// Whether D knows that the static array `array` has the element `index`.
private bool isInside(Reading)(
    ref Reading reading,
    in Value array,
    in Value index,
) {
    import snakebite.frontends.rules.ranges: Range;

    const length = reading.elaboration.lengthOf(array.type);
    return index.range.greatest < Range
        .ofConstant(length, BasicType.ulong_)
        .least;
}


// The element that `operands` give, for the expression at `node`.
private Value element(Reading)(
    ref Reading reading,
    in ElementOperands operands,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: checkRunnable;
    import snakebite.frontends.rules.strings: characterOf;

    const array = operands.array;
    const index = operands.index;
    const isSlice = isSliceValue(reading, array);
    if (!isSlice && !array.hasAddress && Reading.hasCode)
        reading.notImplemented(
            node,
            "an element of a static array that is not a variable",
        );
    if (array.isText && isSlice && index.isConstant) {
        // dmd refuses the index when it folds the constants.
        if (index.constant >= reading.lengthOfText(array))
            return reading.invalid;
        // `auto`: D has an address for it.
        auto character = characterOf(reading, array, index.constant);
        character.addressable = Addressable.unknown;
        return character;
    }

    const type = reading.elaboration.nextOf(array.type);
    const place = elementPlace(reading, operands, node);
    // `auto`: it gets the owner. It is a variable only when the array is one.
    auto result = Value.ofStorage(place, type);
    checkRunnable(reading, result, node);
    if (isSlice) {
        result.owner = array.points;
        return result;
    }
    result.addressable = array.addressable;
    result.owner = array.owner;
    if (!type.isBasic)
        result.points = array.points;
    // With an index that is no constant, a temporary has the address.
    const isInArray = array.access == Access.direct || index.isConstant;
    result.access = isInArray ? array.access : Access.behindPointer;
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
package Value lengthOf(Reading)(ref Reading reading, in Value array) {
    import snakebite.native.value: arrayLengthOffset;

    const isSlice = reading.elaboration.kindOf(array.type)
        == TypeTable.Kind.dynamicArray;
    if (!isSlice)
        return Value.ofConstant(
            reading.elaboration.lengthOf(array.type),
            BasicType.ulong_,
        );
    if (array.isText)
        return Value.ofConstant(reading.lengthOfText(array), BasicType.ulong_);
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


// The place of the element that `operands` give. The program ends with an error
// when the array does not have it.
private size_t elementPlace(Reading)(
    ref Reading reading,
    in ElementOperands operands,
    in NodeIndex node,
) {
    const array = operands.array;
    const index = operands.index;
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
        import snakebite.frontends.rules.order: hasDollar;
        import snakebite.native.value: TypeFacts;

        const stride = reading.strideOf(elaboration.nextOf(array.type));
        // dmd sets a variable for a `$`, also when the length is a constant.
        if (isSlice || !isInside(reading, array, index)
                || hasDollar(reading, reading.parts!IndexParts(node).index))
            reading.addHidden;
        if (!isSlice && index.isConstant)
            return CodeWriter
                .placeAfter(array.place, stride * index.constant);
        // D knows that the static array has the element.
        if (!operands.isChecked
                && (isSlice || !isInside(reading, array, index)))
            checkIndex(
                reading,
                index,
                lengthOf(reading, array),
                node,
                operands.repeated,
            );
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


// Ends the program with an error unless `index` is less than `length`. The code
// of `repeated` runs a second time before the error.
private void checkIndex(Reading)(
    ref Reading reading,
    in Value index,
    in Value length,
    in NodeIndex node,
    in CodeWriter.Part repeated,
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
    reading.addStackStore;
    CodeWriter.PendingJumps inside;
    const branch = length.isConstant
        ? branchTo(reading.constantOf(length))
        : branchTo(length.place);
    reading.addPending(inside, branch);
    reading.repeatForReport(repeated);
    failBounds(
        reading,
        DruntimeHook.indexBounds,
        [reading.placeOf(index), reading.placeOf(length)],
        node,
    );
    reading.resolveHere(inside);
}


// Calls `hook` for an operation at `node` whose index or length is not valid.
// The hook takes the numbers at `places`, and does not return.
package void failBounds(Reading, size_t numPlaces)(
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


// Whether a slice does not leave the expression that it is a part of.
private alias IsInner = Flag!"IsInner";


// The slice at `node` whose elements get a value.
package Value sliceToAssign(Reading)(ref Reading reading, in NodeIndex node) {
    return valueOf(reading, sliced(reading, node, IsInner.yes), node);
}


// `a[]` or `a[b .. c]`: a part of a sequence, the type of a slice, or a slice.
private Entity sliced(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in IsInner isInner,
) {
    static import snakebite.frontends.rules.compiletime;
    import snakebite.frontends.rules.order: isOrderSeen;
    import snakebite.frontends.rules.pointers: isPointer;

    const parts = reading.parts!SliceParts(node);
    const isSeen = !reading.isAbsent(parts.first)
        && (isOrderSeen(reading, parts.base, parts.first)
            || isOrderSeen(reading, parts.base, parts.end));
    const start = reading.mark;
    return partOf!(snakebite.frontends.rules.compiletime.sliced)(
        reading,
        node,
        parts.base,
        (in Value array) {
            const slice = slicedArray(reading, array, node, isSeen, start);
            const isOfArray = !reading.isInvalid && !isPointer(reading, array)
                && !isSliceValue(reading, array);
            if (isOfArray && !isInner)
                reading.refersTo(slice.points);
            return slice;
        },
    );
}


// Whether the expression at `node`, below its casts, is a `?:`.
private bool hasChoice(Reading)(ref Reading reading, NodeIndex node) {
    import snakebite.frontends.syntax.representation: CastParts;

    while (reading.node(node).kind == Node.Kind.cast_)
        node = reading.parts!CastParts(node).operand;
    return reading.node(node).kind == Node.Kind.conditional;
}


// The slice at `node` of `array`, whose code starts at `start`. `isSeen` says
// whether the order of the array and the bounds can count.
private Value slicedArray(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex node,
    in bool isSeen,
    in Reading.Mark start,
) {
    const hasBounds = !reading.isAbsent(reading.parts!SliceParts(node).first);
    if (!canBeSliced(reading, array, node))
        return reading.invalid;
    if (!hasBounds) {
        const whole = wholeOf(reading, array, node);
        // As in `partOfText`.
        return whole.isText ? reading.owned(whole) : whole;
    }
    const operands =
        sliceOperands(reading, array, node, isSeen, start, /*repeated*/ null);
    if (reading.isInvalid)
        return Value.init;
    return isPartOfText(reading, operands)
        ? partOfText(reading, operands)
        : part(reading, operands, node);
}


// Whether D knows all of `operands`, and they are of a part of a string
// constant.
private bool isPartOfText(Reading)(
    ref Reading reading,
    in SliceOperands operands,
) {
    const slice = operands.slice;
    const first = operands.first;
    const end = operands.end;
    return slice.isText && isSliceValue(reading, slice)
        && first.isConstant && end.isConstant
        && first.constant <= end.constant
        && end.constant <= reading.lengthOfText(slice);
}


// That part. dmd makes a string literal of it, which has a place of its own,
// and does so after it finds the type of an expression around it: so it is no
// constant for that one.
private Value partOfText(Reading)(
    ref Reading reading,
    in SliceOperands operands,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const type = operands.slice.type;
    const size = reading.factsOf(elaboration.nextOf(type)).size;
    const first = cast(size_t) operands.first.constant;
    const end = cast(size_t) operands.end.constant;
    // A new text can move the others.
    const characters = elaboration.textAt(operands.slice.text)
        [first * size .. end * size].idup;
    const text = Value.ofText(elaboration.ofText(characters), type);
    return reading.owned(text).withLength(end - first);
}


// Whether D permits the slice at `node` of `array`, which can be a pointer.
private bool canBeSliced(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.pointers: isPointer;

    // Its elements convert to another type as those of the literal do, also when
    // D looks for the function that a call means.
    const base = reading.parts!SliceParts(node).base;
    if (reading.node(base).kind == Node.Kind.arrayLiteral)
        reading.notImplemented(node, "a slice of an array literal");
    if (!isPointer(reading, array))
        return isArray(reading, array, node);
    // Nothing says how many elements are behind a pointer.
    reading.findings.safe = Finding.broken;
    const element = reading.elaboration.nextOf(array.type);
    return hasBounds(reading, node)
        && reading.elaboration.kindOf(element) != TypeTable.Kind.function_;
}


// The slice at `node`, whose elements get a value. A bound or the value can
// change what the slice depends on. A copy finds the slice before the value
// when the slice has an effect, and after it when it has none. A fill
// (`visitAssign`, `cdmemsetn` of `cod2.d`) finds the number of elements before
// it makes the value. It finds the first element after that, and runs again
// each part of it that has no effect.
package struct AssignedSlice {
    private NodeIndex _node;
    private SliceOperands _operands;
    private RepeatedParts _repeated;
    // Where the code of the slice and the code of the value start.
    private CodeWriter.Position _start;
    private CodeWriter.Position _valueStart;
    // Whether the slice has an effect.
    private bool _isOnce;

    // What the slice is a part of. Before the value is there, only the type of
    // its elements is right.
    package Value slice() const @safe @nogc nothrow pure {
        return _operands.slice;
    }

    // Gives the slice for a copy. The code of the value is complete.
    package Value forCopy(Reading)(ref Reading reading) {
        if (!_isOnce) {
            reading.exchange(_start, _valueStart);
            return found(reading);
        }
        const valueEnd = reading.position;
        const result = kept(reading, found(reading));
        reading.exchange(_valueStart, valueEnd);
        return result;
    }

    // Gives the slice for a fill. The code of the value is complete.
    package Value forFill(Reading)(ref Reading reading) {
        import snakebite.frontends.rules.order: canAssign;

        const hasBounds = hasBounds(reading, _node);
        const valueEnd = reading.position;
        // The check of the bounds also runs the first bound again.
        if (hasBounds && !_repeated.firstCode.runsOnce
                && canAssign(reading, reading.parts!SliceParts(_node).end))
            runFirstAgain(reading);
        const before = kept(reading, found(reading));
        if (_repeated.arrayCode.runsOnce)
            _operands.slice = kept(reading, _operands.slice);
        if (_repeated.firstCode.runsOnce)
            _operands.first = kept(reading, _operands.first);
        reading.exchange(_valueStart, valueEnd);

        if (!_repeated.arrayCode.runsOnce) {
            reading.repeat(_repeated.arrayCode);
            _operands.slice = wholeOf(reading, _repeated.array, _node);
        }
        if (hasBounds && !_repeated.firstCode.runsOnce)
            runFirstAgain(reading);
        return withLengthOf(reading, before);
    }

    private void runFirstAgain(Reading)(ref Reading reading) {
        reading.repeat(_repeated.firstCode);
        _operands.first = _repeated.first;
    }

    private Value found(Reading)(ref Reading reading) {
        return hasBounds(reading, _node)
            ? part(reading, _operands, _node)
            : _operands.slice;
    }

    // As many elements as `before` has, from the first one on.
    private Value withLengthOf(Reading)(ref Reading reading, in Value before) {
        const element = reading.elaboration.nextOf(_operands.slice.type);
        const type = reading.elaboration.arrayOf(element);
        const result = reading.temporary(type);
        static if (Reading.hasCode) {
            import snakebite.backends.bytecode.vm: IndexBase;
            import snakebite.frontends.rules.pointers: isPointer;
            import snakebite.native.value:
                arrayLengthOffset, arrayPointerOffset;

            const isOfPointer = isPointer(reading, _operands.slice);
            reading.loadElementAddress(
                result + arrayPointerOffset,
                isOfPointer ? IndexBase.pointer : IndexBase.slice,
                reading.placeOf(_operands.slice),
                reading.strideOf(element),
                reading.placeOf(_operands.first),
            );
            reading.copyValue(
                result + arrayLengthOffset,
                CodeWriter.placeAfter(
                    reading.placeOf(before),
                    arrayLengthOffset,
                ),
                size_t.sizeof,
            );
        }
        // `auto`: it is a part of the same storage.
        auto filled = Value.ofPlace(result, type);
        filled.points = before.points;
        return filled;
    }
}


// Reads the slice at `node`, before the value.
package AssignedSlice assignedSlice(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const start = reading.mark;
    const base = reading.parts!SliceParts(node).base;
    const array = valueOf(reading, entityOf(reading, base), base);
    if (!canBeSliced(reading, array, node)) {
        reading.invalid;
        return AssignedSlice.init;
    }
    AssignedSlice result;
    result._node = node;
    result._start = reading.codeSince(start).first;
    if (hasBounds(reading, node)) {
        const isSeen = true;
        result._operands = sliceOperands(
            reading,
            array,
            node,
            isSeen,
            start,
            &result._repeated,
        );
        if (reading.isInvalid)
            return AssignedSlice.init;
        result._isOnce = hasCheck(reading, result._operands, node);
    } else {
        // dmd drops the `[]` and assigns to the left operand.
        if (reading.node(base).kind == Node.Kind.assign
                && isSliceValue(reading, array))
            reading.notImplemented(
                node,
                "an assignment to an expression that is no variable",
            );
        const elements = reading.settled(array);
        result._repeated.array = elements;
        result._repeated.arrayCode = reading.codeSince(start);
        result._operands.slice =
            reading.settled(wholeOf(reading, elements, node));
        result._operands.first = Value.ofConstant(0, BasicType.ulong_);
    }
    result._isOnce = result._isOnce || reading.runsOnceSince(start);
    result._valueStart = reading.position;
    return result;
}


// `value` where no other expression can change it.
private Value kept(Reading)(ref Reading reading, in Value value) {
    return value.isShared ? reading.owned(value) : reading.settled(value);
}


// All elements of `array`, for the expression at `node`. A pointer stays one.
private Value wholeOf(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.pointers: isPointer;

    if (isPointer(reading, array))
        return array;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    return isSliceValue(reading, array)
        ? array.reinterpreted(
            elaboration.arrayOf(elaboration.nextOf(array.type)),
        ).withKeptType
        : sliceOfArray(reading, array, node);
}


// What a slice of an array or a pointer with two bounds needs.
private struct SliceOperands {
    // It can be the pointer.
    private Value slice;
    // The number of elements that the check of the end uses. It is 0 for a
    // pointer, whose end has no check.
    private Value length;
    private Value first;
    private Value end;
    // The place of the new slice when its length is there already.
    private Nullable!size_t started;
}


// The array and the first bound of a slice whose elements get a value: a fill
// runs the code of each again when it has no effect.
private struct RepeatedParts {
    // Where their code leaves them.
    private Value array;
    private Value first;
    private Code arrayCode;
    private Code firstCode;
}


// The operands of the slice at `node` of `array`, whose code starts at `start`.
// `isSeen` says whether the order of the array and the bounds can count.
// `repeated` gets the parts that can run again. It is null for a slice whose
// elements get no value.
private SliceOperands sliceOperands(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex node,
    in bool isSeen,
    in Reading.Mark start,
    scope RepeatedParts* repeated,
) {
    import snakebite.frontends.rules.order:
        canAssign, heldBefore, placedBefore;
    import snakebite.frontends.rules.pointers: isPointer;
    import std.range: only;

    const parts = reading.parts!SliceParts(node);
    const isOfPointer = isPointer(reading, array);
    const isSlice = isOfPointer || isSliceValue(reading, array);
    const isAssigned = repeated !is null;
    const isWithEffect = reading.runsOnceSince(start);
    // With a `$`, dmd knows the length of a static array with no code for the
    // array, so the array comes last.
    const isLast = !isSlice && isWithEffect && hasLength(reading, node);
    const isOnce = isSeen && isWithEffect && (!isLast || isAssigned);
    const isLate = isSeen && !isWithEffect;
    // `auto`: only an array with an effect is held.
    auto elements = reading.settled(array);
    if (isOnce)
        foreach (bound; only(parts.first, parts.end))
            elements = isSlice
                ? heldBefore(reading, elements, bound)
                : placedBefore(reading, elements, bound);
    // `auto`: the code can move.
    auto arrayCode =
        isSeen || isLast ? reading.codeSince(start) : Code.init;

    // The `$` of a pointer is the one of an expression around the slice.
    const needsLength = !isOfPointer
        && (isLate || isAssigned || canChange(reading, node))
        && hasLength(reading, node);
    SliceOperands operands;
    if (isOfPointer)
        operands.length = Value.ofConstant(/*constant*/ 0, BasicType.ulong_);
    else if (isAssigned && needsLength)
        operands.length = kept(reading, lengthOf(reading, elements));
    else
        operands.length =
            lengthBefore(reading, elements, only(parts.first, parts.end));
    const dollar = isOfPointer ? reading.dollar : operands.length;
    const firstStart = isAssigned ? reading.mark : Reading.Mark.init;
    const first = boundAt(reading, dollar, parts.first);
    if (isAssigned) {
        repeated.array = elements;
        repeated.first = first;
        repeated.firstCode = reading.codeSince(firstStart);
    }
    operands.first = heldBefore(reading, first, parts.end);
    operands.end = boundAt(reading, dollar, parts.end);
    if (reading.isInvalid)
        return operands;
    if (isLast && isAssigned) {
        const isOrderSeen =
            canChange(reading, node) || canFail(reading, operands, node);
        if (isOrderSeen)
            reading.notImplemented(
                node,
                "an assignment to a slice with `$` of such a static array",
            );
    } else if (isLast) {
        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        const type = elaboration.arrayOf(elaboration.nextOf(array.type));
        operands.started = startPart(reading, operands, type, node);
        reading.exchange(arrayCode.first, arrayCode.end);
    }
    if (isLate && needsLength) {
        if (canChange(reading, node))
            reading.repeat(arrayCode);
    } else if (isLate) {
        // The array comes after the bounds.
        const boundary = reading.exchange(arrayCode.first, arrayCode.end);
        if (isAssigned)
            repeated.firstCode.place = repeated.firstCode.without(arrayCode);
        arrayCode.place = CodeWriter.Part(boundary, reading.position);
    }
    if (isAssigned)
        repeated.arrayCode = arrayCode;
    if (!needsLength && !isOfPointer)
        operands.length = lengthOf(reading, elements);
    operands.slice = reading.settled(wholeOf(reading, elements, node));
    return operands;
}


// Whether a bound of the slice at `node` can change a variable.
private bool canChange(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.order: canAssign;

    const parts = reading.parts!SliceParts(node);
    return canAssign(reading, parts.first) || canAssign(reading, parts.end);
}


// Whether the expression at `node` is a slice with two bounds.
package bool hasBounds(Reading)(ref Reading reading, in NodeIndex node) {
    return reading.node(node).kind == Node.Kind.slice
        && !reading.isAbsent(reading.parts!SliceParts(node).first);
}


// Whether the bounds of the slice at `node` have a `$`.
private bool hasLength(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.order: hasDollar;

    const parts = reading.parts!SliceParts(node);
    return hasDollar(reading, parts.first) || hasDollar(reading, parts.end);
}


// Whether the slice at `node` with `operands` has an effect of its own.
private bool hasCheck(Reading)(
    ref Reading reading,
    in SliceOperands operands,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.pointers: isPointer;

    // dmd sets a variable for a `$`, also when the length is a constant.
    return canFail(reading, operands, node)
        || (!isPointer(reading, operands.slice) && hasLength(reading, node));
}


// Whether D does not know that the bounds of the slice at `node` are valid.
private bool canFail(Reading)(
    ref Reading reading,
    in SliceOperands operands,
    in NodeIndex node,
) {
    return !operands.length.isConstant
        || !isEndInside(reading, operands, node)
        || operands.first.range.greatest > operands.end.range.least;
}


// Whether D knows that the end of the slice at `node` is not after the end of
// the array. A pointer has no end.
private bool isEndInside(Reading)(
    ref Reading reading,
    in SliceOperands operands,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.pointers: isPointer;

    return isPointer(reading, operands.slice) || isEndTheLength(reading, node)
        || (operands.length.isConstant
            && operands.end.range.greatest <= operands.length.range.least);
}


private bool isEndTheLength(Reading)(ref Reading reading, in NodeIndex node) {
    const end = reading.parts!SliceParts(node).end;
    return reading.node(end).kind == Node.Kind.dollar;
}


// The elements of `operands.slice`, a slice or a pointer, from
// `operands.first` on up to `operands.end`.
private Value part(Reading)(
    ref Reading reading,
    in SliceOperands operands,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.pointers: isPointer;

    const slice = operands.slice;
    const first = operands.first;
    const end = operands.end;
    const isOfPointer = isPointer(reading, slice);
    const element = reading.elaboration.nextOf(slice.type);
    const type =
        isOfPointer ? reading.elaboration.arrayOf(element) : slice.type;
    const result = operands.started.isNull
        ? startPart(reading, operands, type, node)
        : operands.started.get;
    static if (Reading.hasCode) {
        import snakebite.backends.bytecode.vm: IndexBase;
        import snakebite.native.value: arrayPointerOffset;

        reading.loadElementAddress(
            result + arrayPointerOffset,
            isOfPointer ? IndexBase.pointer : IndexBase.slice,
            reading.placeOf(slice),
            reading.strideOf(element),
            reading.placeOf(first),
        );
    }
    // `auto`: it is a part of the same storage.
    auto part = Value.ofPlace(result, type);
    part.points = slice.points;
    return first.isConstant && end.isConstant
        ? part.withLength(end.constant - first.constant)
        : part;
}


// Checks the bounds of `operands` and writes the length of the part of an array
// that they give, a slice of `type`. The result is the place of the slice, which
// has no pointer yet.
private size_t startPart(Reading)(
    ref Reading reading,
    in SliceOperands operands,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.pointers: isPointer;

    const result = reading.temporary(type);
    const needsCheck = hasCheck(reading, operands, node);
    if (needsCheck)
        reading.addHidden;
    static if (Reading.hasCode) {
        import snakebite.backends.bytecode.writer:
            Arithmetic, arithmeticHandler, threeAddress;
        import snakebite.native.value: arrayLengthOffset;

        const low = reading.placeOf(operands.first);
        const high = reading.placeOf(operands.end);
        if (canFail(reading, operands, node))
            reading.addStackStore;
        if (needsCheck)
            checkBounds(reading, operands, node);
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
    return result;
}


// Ends the program with an error unless the bounds in `operands` are of a part
// of the array. A pointer has no end that they can be after.
private void checkBounds(Reading)(
    ref Reading reading,
    in SliceOperands operands,
    in NodeIndex node,
) {
    import snakebite.backends.bytecode.vm: CompareKind, Comparison;
    import snakebite.frontends.rules.pointers: isPointer;

    const low = reading.placeOf(operands.first);
    const high = reading.placeOf(operands.end);
    const length = reading.placeOf(operands.length);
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
    // D knows that the length is not more than itself.
    const isEndValid = isPointer(reading, operands.slice)
        || isEndTheLength(reading, node);
    if (isEndValid)
        reading.addPending(inside, branch(low, high, /*jumpWhen*/ true));
    else {
        reading.addPending(outside, branch(low, high, /*jumpWhen*/ false));
        reading.addPending(inside, branch(high, length, /*jumpWhen*/ true));
    }
    reading.resolveHere(outside);
    failBounds(reading, DruntimeHook.sliceBounds, [low, high, length], node);
    reading.resolveHere(inside);
}


// A slice of all elements of the static array `array`, which the source does
// not have to ask for. When the slice can leave its expression, the caller says
// what it refers to (`refersTo`). Without `-preview=dip1000`, dmd permits it in
// `@safe` code also for a variable of the function.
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
    // `auto`: it gets the owner.
    auto slice = Value.ofPlace(place, type);
    // An array with no address is in a temporary of the function.
    slice.points = array.hasAddress ? array.owner : Owner.unknown;
    return slice.withLength(elaboration.lengthOf(array.type));
}
