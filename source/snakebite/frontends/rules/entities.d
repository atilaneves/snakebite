module snakebite.frontends.rules.entities;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.elaboration: Elaboration, Local, Scope;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
import snakebite.frontends.rules.meanings:
    FieldIndex, FunctionIndex, Meaning, VariableIndex;
import snakebite.frontends.rules.mixins: unmixed;
import snakebite.frontends.rules.overloads: HasReceiver;
import snakebite.frontends.rules.plainfunctions: isFunctionSymbol;
import snakebite.frontends.rules.properties: isOfNumber, isOfType, isTextOf;
import snakebite.frontends.rules.reading:
    Code, CodeTurn, FieldOfLiteral, FixedSlice;
import snakebite.frontends.rules.typetable:
    hasMembers, isAggregate, isClassOrInterface, Type, TypeTable;
import snakebite.frontends.rules.value:
    Access, Addressable, Assignment, Owner, Path, Unused, Value;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, DotParts, IndexParts, Node, Operator, Qualifiers, Safety,
    SliceParts;
import snakebite.language.call.druntimehook: DruntimeHook;
import std.typecons: Flag, nullable, Nullable;


private alias WellKnown = Identifiers.WellKnown;


// What an expression is before D asks for its value: `f` can be a function
// that a call follows, and `a.b` a type.
package struct Entity {
    private Nullable!Value _value;
    // It counts only when the expression is not a value.
    package Meaning meaning;

    package this(in Value value) @safe @nogc nothrow pure {
        _value = value;
    }

    // It is one store in a large value: a call also copies the value.
    pragma(inline, true)
    private this(in Meaning meaning) @safe @nogc nothrow pure {
        this.meaning = meaning;
    }

    package bool isValue() const @safe @nogc nothrow pure {
        return !_value.isNull;
    }

    package ref const(Value) value() const return @safe @nogc nothrow pure {
        return _value.get;
    }
}


// The value of the name at `node` that the parser gave a slot. Most operands
// are a variable of the function, so no `Entity` is made for one.
package Value slotValue(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    const meaning = meaningOf(*reading.elaboration, reading.source, node);
    return itemValue(reading, meaning, node);
}


// The value of `meaning`, which the source at `node` or an item of a sequence
// there means.
pragma(inline, true)
package Value itemValue(Reading)(
    ref Reading reading,
    in Meaning meaning,
    in NodeIndex node,
) {
    if (meaning.isLocal)
        return readValue(reading, localValue(reading, meaning, node), node);
    const entity = entityWith(reading, meaning, node);
    return valueOf(reading, withValue(reading, entity, node), node);
}


// The sequence that the source at `node` names, or `Meaning.unset` when it does
// not name one: D has an expression for each item in the place of one, such as
// an argument of a call.
pragma(inline, true)
package Meaning sequenceAt(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    const kind = reading.node(node).kind;
    if (kind == Node.Kind.slice)
        return sliceOfSequence(reading, node);
    if (kind != Node.Kind.slot)
        return Meaning.unset;
    const meaning = meaningOf(*reading.elaboration, reading.source, node);
    return meaning.isSequence ? meaning : Meaning.unset;
}


// As `sequenceAt`, for a slice.
private Meaning sliceOfSequence(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    // Not `auto`, which is `const` here: it goes to what the slices are of.
    NodeIndex base = node;
    while (reading.node(base).kind == Node.Kind.slice)
        base = reading.parts!SliceParts(base).base;
    if (reading.node(base).kind != Node.Kind.slot)
        return Meaning.unset;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (!meaningOf(*elaboration, reading.source, base).isSequence)
        return Meaning.unset;
    const entity = entityOf(reading, node);
    return entity.isValue ? Meaning.unset : entity.meaning;
}


// What the expression at `node` is. A variable is its value.
// It has no work of its own, so it is in line.
pragma(inline, true)
package Entity entityOf(Reading)(ref Reading reading, in NodeIndex node) {
    return withValue(reading, namedEntity(reading, node), node);
}


// `entity`, or its value when it is a variable that is not in the frame. Most
// expressions are none, so the test is in line and needs no call.
pragma(inline, true)
private Entity withValue(Reading)(
    ref Reading reading,
    auto ref in Entity entity,
    in NodeIndex node,
) {
    return entity.isValue || !entity.meaning.isVariable
        ? entity
        : entityOfVariable(reading, entity.meaning, node);
}


// The value of the variable that is not in the frame and that `meaning`, which
// is that of the expression at `node`, stands for.
// Most expressions are no such variable, so its code stays out of its caller.
pragma(inline, false)
private Entity entityOfVariable(Reading)(
    ref Reading reading,
    in Meaning meaning,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.variables: variableValue;
    import snakebite.frontends.rules.withs: isOfSubject;

    // `auto`: it gets what D says when nothing uses it.
    auto value = variableValue(reading, meaning.variable, node);
    if (isOfSubject(reading, meaning, node))
        value.unused = Unused.ofComma;
    return Entity(value);
}


// As `entityOf`, but a variable that is not in the frame is the variable itself.
package Entity namedEntity(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.calls: calledInstance, isOneOfProperties;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.expressions: valueAt = expression;
    import snakebite.frontends.rules.mixins: readPart;
    import snakebite.frontends.rules.requests: instanceMeaning, templateAt;

    final switch (reading.node(node).kind) with (Node.Kind) {
        case mixedPart:
            return readPart!entityOf(reading, node, Entity(Value.init));
        case dot:
            return member(reading, node, memberAtDot(reading, node));
        case traits: {
            if (!isGetMember(reading.source, node))
                return Entity(
                    meaningOf(*reading.elaboration, reading.source, node),
                );
            const named = namedByTrait(reading, node);
            return named.isNull
                ? Entity(Meaning.invalid)
                : member(reading, node, named.get);
        }
        case index:
            return indexed(reading, node);
        case slice:
            return sliced(reading, node, IsInner.no);
        case dereference:
            return dereferenced(reading, node);
        case addressOf:
            return Entity(address(reading, node));
        case call, dollar, integer, boolean, binary, unary, conditional, cast_,
                andAnd, orOr, not, assign, prefixStep, postfixStep, comma, new_,
                super_, typeid_, arrayLiteral, assert_:
            return Entity(valueAt(reading, node));
        case instance: {
            const template_ = reading.firstChild(node);
            const isOfValue = isMember(reading.source, template_);
            const symbol = isOfValue
                ? Meaning.unset
                : templateAt(*reading.elaboration, reading.source, template_);
            if (isOfValue || isOneOfProperties(*reading.elaboration, symbol)) {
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
                functionLiteral, missing, is_, basicType, obsoleteType,
                qualified, pointer, functionType, parameterType, typeof_,
                vector, namedArgument, lateName, fileName, lineNumber:
        // The meaning at compile time stops at each of these.
        case parameter, absent, break_, continue_, breakTo, continueTo, goto_,
                gotoDefault, variable, uninitialized, compound, if_, while_,
                do_, for_, switch_, finalSwitch, case_, caseRange, default_,
                gotoCase, label, foreach_, return_, throw_, with_, plainName,
                typeKeyword, templateRecord, importedName, foreachForm,
                variableRecord, alias_, enumConstant, enumType, enumMember,
                successor, aggregate, bases, field, template_,
                templateParameter, aliasAssign, staticVariable, staticIf,
                staticForeach, staticAssert, attribute, fullImport,
                message,
                expansion, templateMixin, scopeGuard, tryFinally:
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
        return Entity(localValue(reading, meaning, node));
    return meaning.isField
        ? ofField(reading, meaning, node)
        : Entity(meaning);
}


// The source `a.b`, or `__traits(getMember, a, "b")`.
package struct NamedMember {
    package NodeIndex base;
    package IdentifierNumber name;
    // The node of the name, or none when a string has it.
    private NodeIndex nameNode;
}


// Whether the expression at `node` is `a.b` or a `__traits(getMember)`, which D
// reads as `a.b`. It is a short read, see `CONTEXT.md`.
pragma(inline, true)
package bool isMember(in Scope scope_, in NodeIndex node)
    @safe @nogc nothrow pure
{
    const kind = scope_.node(node).kind;
    return kind == Node.Kind.dot
        || (kind == Node.Kind.traits && isGetMember(scope_, node));
}


private bool isGetMember(in Scope scope_, in NodeIndex trait)
    @safe @nogc nothrow pure
{
    return scope_.identifierAt(scope_.firstChild(trait))
        == Identifiers.WellKnown.getMember_;
}


// The member that the expression at `node`, for which `isMember` is true,
// stands for, or null when D refuses it.
private Nullable!NamedMember namedAt(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    return reading.node(node).kind == Node.Kind.dot
        ? Nullable!NamedMember(memberAtDot(reading, node))
        : namedByTrait(reading, node);
}


// As above, for a source that nothing runs.
package Nullable!NamedMember memberAsked(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.checking: checkingOf;

    // `auto`: the rules change it.
    auto reading = checkingOf(elaboration, scope_);
    return namedAt(reading, node);
}


private NamedMember memberAtDot(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    const parts = reading.parts!DotParts(node);
    const NamedMember result = {
        base: parts.base,
        name: reading.source.identifierAt(parts.name),
        nameNode: parts.name,
    };
    return result;
}


// The member that the `__traits(getMember)` at `node` stands for, or null when
// D refuses it.
private Nullable!NamedMember namedByTrait(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.membertraits: identifierOf;
    import std.range: walkLength;

    // `auto`: it goes to the second argument.
    auto arguments =
        reading.source.childrenAfter(node, reading.firstChild(node));
    enum numArguments = 2;
    if (arguments.save.walkLength != numArguments)
        return Nullable!NamedMember.init;
    const base = arguments.front;
    arguments.popFront;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const name =
        meaningOf(*elaboration, reading.source, arguments.front);
    const identifier =
        identifierOf(*elaboration, reading.source, node, name);
    return identifier.isNull
        ? Nullable!NamedMember.init
        : Nullable!NamedMember(NamedMember(base, identifier.get));
}


// The value of `__ctfe`, the one name of a value that the compiler has.
private Value compilingFlag(Reading)(ref Reading reading) {
    // D has it in functions only.
    if (Reading.hasCode && reading.function_.isNone)
        return reading.invalid;
    const place = reading.temporary(BasicType.bool_);
    reading.loadIsCompiling(place);
    return Value.ofPlace(place, BasicType.bool_);
}


// What `meaning`, which the expression at `node` has, is: a field is one of
// `this`.
private Entity ofField(Reading)(
    ref Reading reading,
    in Meaning meaning,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.classes: hasField;
    import snakebite.frontends.rules.withs: subjectFor;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const subject = subjectFor(
        reading,
        node,
        (in Type type) => elaboration.kindOf(type).hasMembers
            && hasField(*elaboration, type, meaning.field),
    );
    const value = subject.isNull ? thisValue(reading, node) : subject;
    if (reading.isInvalid)
        return Entity(Value.init);
    const isOwn = !value.isNull
        && hasField(*elaboration, value.get.type, meaning.field);
    if (isOwn)
        return Entity(fieldValue(reading, value.get, meaning.field, node));
    // Its type has properties, such as `S.a.sizeof`.
    return Entity(meaning);
}


// Whether the source of the reading is in a function of a struct whose values
// have a context: it can use what is around the struct.
package bool isInContext(Reading)(ref Reading reading, in NodeIndex node) {
    const this_ = thisValue(reading, node);
    return !this_.isNull && !reading.elaboration
        .aggregateOf(this_.get.type).contextFunction.isNone;
}


// Whether the source of the reading is in the declaration of a struct or a
// union, and in no function that this declares. D permits a use of a member
// with no value there, also in a function literal (`isNeedThisScope` in
// `expressionsem.d`).
package bool isAmongMembers(Reading)(ref Reading reading) {
    import snakebite.frontends.syntax.representation: Template;

    // `auto`: the elaboration gives no `const` access to it.
    auto elaboration = reading.elaboration;
    bool isInFunction;
    // `auto`: it goes to the scopes around this one.
    auto instance = reading.source.instance;
    while (!instance.isNone) {
        final switch (elaboration.templateOf(instance).form)
                with (Template.Form) {
            case members, classMembers:
                return !isInFunction;
            case functionTemplate, function_:
                isInFunction = true;
                break;
            // A function in a literal is no member.
            case literal:
                isInFunction = false;
                break;
            case block, constant, alias_, struct_, union_, class_, interface_,
                    mixinTemplate, mixedStatements, mixedDeclarations:
                break;
        }
        instance = elaboration.instance(instance).outer;
    }
    return false;
}


// The value of `this` where the source of the reading is, or null. The
// expression at `node` uses it.
package Nullable!Value thisValue(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.mixins: outsideMixins;
    import snakebite.frontends.syntax.representation: Template;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // `auto`: it goes out of the mixins and of the functions that have no
    // `this` of their own.
    auto instance = outsideMixins(*elaboration, reading.source.instance);
    while (!instance.isNone && isThisOutside(reading, instance))
        instance = outsideMixins(
            *elaboration,
            elaboration.instance(instance).outer,
        );
    if (instance.isNone)
        return Nullable!Value.init;
    const slot = elaboration.templateOf(instance).thisSlot;
    if (slot.isNone)
        return Nullable!Value.init;
    const this_ = elaboration.meaningIn(elaboration.scopeOf(instance), slot);
    return this_.isLocal
        ? localValue(reading, this_, node).nullable
        : Nullable!Value.init;
}


// Whether `this` in the function `instance` is the one of what is around it.
private bool isThisOutside(Reading)(
    ref Reading reading,
    in imported!"snakebite.frontends.rules.meanings".InstanceIndex instance,
) {
    import snakebite.frontends.rules.closures: isNested;
    import snakebite.frontends.syntax.representation: Template;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const template_ = &elaboration.templateOf(instance);
    return template_.form == Template.Form.literal
        || (template_.isFunction && template_.thisSlot.isNone
            && isNested(*elaboration, instance));
}


// The value of the variable or the parameter that `meaning` is, which `node`
// names. It is the value of most operands, so there is no call for it.
pragma(inline, true)
private Value localValue(Reading)(
    ref Reading reading,
    in Meaning meaning,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.checking: valueOfTyped;
    import snakebite.frontends.rules.closures: hasFrame, usesOuter;
    import snakebite.frontends.rules.meanings: TypedValue;

    const local = &reading.elaboration.locals[meaning.local];
    // A function literal can return a `ref` to a variable of the function
    // around it.
    const ownerOfOwn = local.isRef ? Owner.caller : Owner.function_;
    const isOuter = !reading.isOwn(meaning.local);
    const owner = isOuter ? Owner.other : ownerOfOwn;
    const readsOuterFrame = isOuter && hasFrame(reading);
    // Numeric operands can need folding for checks such as static array bounds.
    // A compile-time expression can read the initial value outside its frame.
    const usesConstant = (isOuter && !readsOuterFrame) || local.type.isNumber;
    if (usesConstant && !local.constant.isNull) {
        if (readsOuterFrame && !usesOuter(reading, *local, node))
            return reading.invalid;
        // `auto`: it gets what D knows of the variable.
        auto constant =
            valueOfTyped(TypedValue(local.type, local.constant.get));
        constant.addressable = Addressable.yes;
        constant.owner = owner;
        return constant;
    }
    if (readsOuterFrame)
        return outerValue(reading, meaning, node);
    // Only the type of a part that D drops counts.
    if (Reading.hasCode && isOuter && !reading.isDropped) {
        if (!local.initializer.isNone) {
            import snakebite.frontends.rules.checking: knownValue, ofLocal;

            // `auto`: the rules change it.
            auto elaboration = reading.elaboration;
            const known =
                ofLocal(*elaboration, reading.source, meaning, node);
            const value =
                knownValue(*elaboration, reading.source, known, node);
            return value.isUsable ? value : reading.invalid;
        }
        // The code runs while the program compiles, and only a variable that
        // cannot change can have a value then.
        // A static array has a length that its type gives.
        const isArray = reading.elaboration.kindOf(local.type)
            == TypeTable.Kind.staticArray;
        // Some members of `this` have a value at compile time.
        if (isArray || local.type.isFixed || local.isThis)
            reading.notImplemented(
                node,
                "a value that is known only when the program runs",
            );
        return reading.invalid;
    }
    const place = local.isRef
        ? CodeWriter.placeBehind(local.place)
        : local.place;
    return valueAt(reading, *local, place, owner, node);
}


// The value of `meaning`, a variable or a parameter of a function around the
// one of `reading`.
private Value outerValue(Reading)(
    ref Reading reading,
    in Meaning meaning,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.closures: placeOfOuter, usesOuter;
    import snakebite.frontends.rules.elaboration: Local;

    // Not `auto`, which is a reference to an item that can move.
    const Local local = reading.elaboration.locals[meaning.local];
    if (!usesOuter(reading, local, node))
        return reading.invalid;
    const place = placeOfOuter(reading, local, node);
    // `auto`: a function around this one can have a null pointer.
    auto value = valueAt(reading, local, place, Owner.other, node);
    value.access = Access.behindPointer;
    return value;
}


// The value of `local`, whose storage is at `place` and has the owner `owner`.
private Value valueAt(Reading)(
    ref Reading reading,
    ref const imported!"snakebite.frontends.rules.elaboration".Local local,
    in size_t place,
    in Owner owner,
    in NodeIndex node,
) {
    // `auto`: it gets what D knows of the variable.
    auto value = Value.ofStorage(place, local.type);
    value.owner = owner;
    value.access = local.isRef ? Access.behindPointer : Access.direct;
    value.isVariable = !local.isRef;
    const isThis = local.isThis;
    const kind = isThis ? Path.Kind.object : Path.Kind.variable;
    value.path = Path(kind);
    if (!local.range.isNull) {
        value.range = local.range.get;
        const isSlice = reading.elaboration.kindOf(local.type)
            == TypeTable.Kind.dynamicArray;
        if (isSlice)
            reading.fixedSlice = FixedSlice(
                node,
                /*variable*/ Nullable!VariableIndex.init,
                cast(uint) value.range.least.low,
            );
    }
    if (local.isTemporary)
        value.unused = Unused.ofTemporary;
    // The `this` of a class is a reference that nothing can change.
    if (isThis && !local.isRef) {
        value.isVariable = false;
        value.addressable = Addressable.no;
    }
    return value;
}


// The value of the expression at `node`, which is `entity`.
package Value valueOf(Reading)(
    ref Reading reading,
    auto ref in Entity entity,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: checkConstant;

    const value = baseValueOf(reading, entity, node);
    if (!reading.isInvalid && !entity.isValue)
        checkConstant(reading, value, node);
    return value;
}


// As above, when the program can use only a part of the value.
private Value baseValueOf(Reading)(
    ref Reading reading,
    auto ref in Entity entity,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.calls: callWithoutParentheses;
    import snakebite.frontends.rules.checking: knownValue;
    import snakebite.frontends.rules.expressions: checkRunnable;

    const meaning = reading.elaboration.selectionResult(entity.meaning);
    if (meaning == Meaning.pendingSelection)
        return reading.invalid;
    if (entity.isValue)
        return readValue(reading, entity.value, node);
    if (meaning.isField) {
        const canBeValid = !Reading.hasCode || isInContext(reading, node)
            || isAmongMembers(reading);
        if (canBeValid)
            reading.notImplemented(node, "a field with no `this`");
        return reading.invalid;
    }
    // It can be the start of a declaration, as in `S* p;`.
    if (meaning.isType)
        reading.notImplemented(node, "a type in an expression");
    if (namesFunction(reading, meaning)) {
        const result = callWithoutParentheses(reading, node, meaning);
        if (reading.isInvalid && needsInstance(reading, meaning))
            reading.elaboration.loneTemplate = node;
        return result;
    }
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
    auto ref in Value value,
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
private bool isSharedRead(in ref Value value) @safe @nogc nothrow pure {
    return value.isShared && value.type.qualifiers & Qualifiers.shared_;
}


// Whether only an instance makes the function that `callee` names.
private bool needsInstance(Reading)(ref Reading reading, in Meaning callee) {
    import snakebite.frontends.syntax.representation: Template;

    return callee.isSymbol
        && templateOf(reading, callee).form != Template.Form.function_;
}


// The first of the templates that `symbol` stands for.
private ref templateOf(Reading)(ref Reading reading, in Meaning symbol) {
    const set = reading.elaboration.symbolOf(symbol);
    return reading.elaboration.scopeOf(set.module_).template_(set.template_);
}


// The callee `a.b` of a call, for which `isMember` is true: what `b` means, and
// the value `a` when it is the first argument.
package struct Receiver {
    package Meaning callee;
    package Nullable!Value value;
    // The node of `a`.
    package NodeIndex node;
    // Whether the callee is a member of the struct that `a` is.
    package HasReceiver isMember;
    // The callee when it is a field, whose value is a pointer to a function.
    package Nullable!Value pointer;
}


// What the callee `a.b` at `node` is.
package Receiver receiverOf(Reading)(ref Reading reading, in NodeIndex node) {
    const found = namedAt(reading, node);
    if (found.isNull)
        return Receiver(Meaning.invalid);
    const named = found.get;
    const name = named.name;
    reading.fieldOfLiteral = FieldOfLiteral(named.base, name);
    const base = entityOf(reading, named.base);
    if (reading.isInvalid)
        return Receiver(Meaning.invalid);
    if (!isRuntime(reading, base, name))
        return Receiver(ofMeaning(reading, base.meaning, node, name));
    const own = valueOf(reading, base, named.base);
    if (!own.isTypedOperand)
        return Receiver(Meaning.invalid);
    const lookup = memberOnValue(reading, own, name, node);
    const value = lookup.receiver;
    const member = lookup.meaning;
    if (member.isField)
        return Receiver(
            pointer: fieldValue(reading, value, member.field, node).nullable,
        );
    if (namesFunction(reading, member))
        return Receiver(
            member,
            reading.settled(value).nullable,
            named.base,
            HasReceiver.yes,
        );
    if (member != Meaning.unset) {
        checkNoBase(reading, value, member, node);
        return Receiver(member);
    }
    if (isProperty(reading, value, name, node))
        reading.notImplemented(node, "a call of a property");
    if (named.nameNode.isNone)
        reading.notImplemented(node, nameInString);
    const callee = functionFor(reading, named.nameNode);
    return Receiver(callee, Nullable!Value(value), named.base);
}


private enum nameInString = "a function whose name is a string";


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


// The function that the expression at `node` names when it is a member of a
// value, or `Meaning.unset`.
package Meaning functionOf(Reading)(ref Reading reading, in NodeIndex node) {
    if (!isMember(reading.source, node))
        return Meaning.unset;
    const named = namedAt(reading, node);
    if (named.isNull)
        return Meaning.unset;
    const base = entityOf(reading, named.get.base);
    const name = named.get.name;
    if (reading.isInvalid || !isRuntime(reading, base, name))
        return Meaning.unset;
    const own = valueOf(reading, base, named.get.base);
    if (!own.isTypedOperand)
        return Meaning.unset;
    const member = memberOnValue(reading, own, name, node).meaning;
    return isFunctionSymbol(*reading.elaboration, member)
        ? member
        : Meaning.unset;
}


private Meaning ofMeaning(Reading)(
    ref Reading reading,
    in Meaning base,
    in NodeIndex node,
    in IdentifierNumber name,
) {
    import snakebite.frontends.rules.properties: memberNamed;

    return
        memberNamed(*reading.elaboration, reading.source, node, base, name);
}


// Whether `a` in `a.b`, where `name` is `b`, is a value that the program
// makes when it runs, or one whose member `b` D does not know with no code.
private bool isRuntime(Reading)(
    ref Reading reading,
    in Entity base,
    in IdentifierNumber name,
) {
    if (base.isValue)
        return true;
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
    if (isAtCompileTime(reading, operand))
        return Entity(snakebite.frontends.rules.compiletime.dereferenced(
            *reading.elaboration,
            reading.source,
            node,
            operand.meaning,
        ));
    const pointer = valueOf(reading, operand, operandNode);
    const kind = reading.elaboration.kindOf(pointer.type);
    // dmd takes the function of a literal, and looks through an enum.
    const isOther = kind == TypeTable.Kind.functionLiteral
        || kind == TypeTable.Kind.enum_;
    if (pointer.isUsable && isOther)
        reading.notImplemented(node, "`*` before this value");
    // D gives `*a` a type also when the type of `a` is the one of `null`.
    const isPointer = (pointer.isUsable || pointer.isUnreachable)
        && (pointer.type.isAny(BasicType.null_) || kind == TypeTable.Kind.pointer);
    return Entity(isPointer ? behind(reading, pointer, node) : reading.invalid);
}


// Whether `operand` is a meaning that an operator on a value does not take: it
// is no field and no function, whose result is a value.
private bool isAtCompileTime(Reading)(
    ref Reading reading,
    in Entity operand,
) {
    return !operand.isValue && !operand.meaning.isField
        && !namesFunction(reading, operand.meaning);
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
    const value = storageBehind(reading, pointer, type);
    if (value.type.isAny(BasicType.void_))
        reading.notImplemented(node, "a value behind a pointer to `void`");
    checkRunnable(reading, value, node);
    return value;
}


// The storage of the type `type` that the address `pointer` is of.
private Value storageBehind(Reading)(
    ref Reading reading,
    in Value pointer,
    in Type type,
) {
    // An address in other storage goes to the frame.
    const isInFrame = !pointer.isShared || pointer.isUnreachable
        || CodeWriter.isInFrame(pointer.place);
    // `auto`: it gets the owner.
    auto value = storageWhen(type, !pointer.isUnreachable, {
        const slot = isInFrame
            ? reading.placeOf(pointer)
            : reading.owned(pointer).place;
        return CodeWriter.placeBehind(slot);
    });
    value.owner = pointer.points;
    value.access = pointer.isShared && isInFrame
        ? Access.behindVariable
        : Access.behindPointer;
    value.path = Path(Path.Kind.pointee);
    return value;
}


// A projection keeps its place information even when it cannot compute an
// address.
private Value storageWhen(Place)(
    in Type type,
    in bool canFinish,
    scope Place place,
) {
    return canFinish
        ? Value.ofStorage(place(), type)
        : Value.unreachableStorage(type);
}


// `&a`.
private Value address(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.variables: storedVariable;

    const operandNode = unmixed(reading, reading.firstChild(node));
    const previous = reading.addressed;
    reading.addressed = operandNode;
    scope(exit) reading.addressed = previous;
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
        if (operand.meaning.isField)
            return valueOf(reading, operand, operandNode);
        const isOfNull = operand.meaning.isValue && reading.elaboration
            .valueOf(operand.meaning).type.isAny(BasicType.noreturn_);
        if (isOfNull)
            reading.notImplemented(node, "the address of what `null` is for");
        if (isPartOfConstant(reading, operandNode))
            reading.notImplemented(node, "the address of a part of a constant");
        // Nothing else that is known at compile time has an address.
        return reading.invalid;
    }
    const value = operand.value;
    checkAddress(reading, operandNode, value, node);
    if (reading.isInvalid)
        return Value.init;
    const type = reading.elaboration.pointerTo(value.type);
    // `&*a` is `a`, which can be null.
    if (reading.node(operandNode).kind == Node.Kind.dereference) {
        // `auto`: it gets the owner.
        auto pointer = value.isUnreachable
            ? Value.unreachable(type)
            : Value.ofPlace(reading.temporary(type), type);
        if (!value.isUnreachable)
            reading.copyValue(
                pointer.place,
                reading.addressOf(value.place),
                reading.factsOf(type).size,
            );
        pointer.points = value.owner;
        if (isOfPointer(reading, operandNode))
            pointer.addressable = Addressable.unknown;
        return pointer;
    }
    // dmd takes the address of the elements of an array while it compiles, and
    // not that of the variable. It does not do so for a `ref` parameter.
    const isArray = value.isVariable && reading.elaboration.kindOf(value.type)
        == TypeTable.Kind.staticArray;
    guardAddressOf(reading, value.path, node);
    return addressAs(reading, isArray ? value.withoutName : value, type);
}


// Checks a place that D takes the address of at `node`.
package void checkAddress(Reading)(
    ref Reading reading,
    in NodeIndex operandNode,
    in Value value,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.constructors: addAddressed;

    if (value.isAddressUnknown)
        reading.notImplemented(node, "the address of this expression");
    if (value.type.isAny(BasicType.noreturn_))
        reading.notImplemented(node, "the address of what `null` is for");
    if (!value.hasAddress) {
        reading.invalid;
        return;
    }
    // The rules keep the value and not the variable.
    if (value.isConstant)
        reading.notImplemented(node, "the address of a constant variable");
    addAddressed(reading, operandNode);
    // dmd permits the address of a field and of an element in `@safe` code.
    // With `-preview=dip1000` it permits that of a variable too.
    if (isVariable(reading, operandNode)
            && !reading.elaboration.previews.dip1000)
        reading.findings.safe = Finding.broken;
}


// Whether the expression at `node` is `*a` and `a` is not itself an address
// that the text takes. dmd replaces `&*a` with `a`, which can have an address
// (`visitAddr` in `optimize.d`).
private bool isOfPointer(Reading)(ref Reading reading, in NodeIndex node) {
    if (reading.node(node).kind != Node.Kind.dereference)
        return false;
    const pointer = unmixed(reading, reading.firstChild(node));
    return reading.node(pointer).kind != Node.Kind.addressOf
        || isOfPointer(
            reading,
            unmixed(reading, reading.firstChild(pointer)),
        );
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
    // A delegate has the context too.
    if (elaboration.functionAt(index).hasContext)
        reading.notImplemented(node, "the address of a function in a function");
    if (!isKnown(reading, node, index, /*needsAttributes*/ true)) {
        reading.invalid;
        return PointedFunction.init;
    }
    const type = elaboration.pointerTo(
        typeOfFunction(*elaboration, reading.source, node, index),
    );
    return PointedFunction(index, type);
}


// Whether `value`, that of the expression at `node`, is what a variable holds,
// or all or a part of the array in one.
package bool isOfVariable(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    final switch (reading.node(node).kind) with (Node.Kind) {
        case name, lateName, slot, dot, moduleScope, index, dereference, traits:
            return value.isShared && !value.isOfCall;
        case slice:
            return isVariable(reading, reading.parts!SliceParts(node).base);
        case integer, boolean, null_, floating_, string_, dollar,
                functionLiteral, binary, unary, conditional, cast_, andAnd,
                orOr, not, assign, prefixStep, postfixStep, comma, call,
                addressOf, instance, arrayLiteral, is_, typeid_, fileName,
                lineNumber, new_, super_, missing, namedArgument, basicType,
                obsoleteType, qualified, pointer, functionType, parameterType,
                typeof_, vector, mixedPart:
        case parameter, absent, break_, continue_, breakTo, continueTo, goto_,
                gotoDefault, variable, uninitialized, compound, if_, while_,
                do_, for_, switch_, finalSwitch, case_, caseRange, default_,
                gotoCase, label, foreach_, return_, throw_, plainName, with_,
                typeKeyword, templateRecord, importedName, attribute,
                fullImport, message, foreachForm, variableRecord, alias_,
                enumConstant, enumType, enumMember, successor, aggregate, field,
                template_, templateParameter, aliasAssign, staticVariable,
                staticIf, staticForeach, staticAssert, assert_, expansion,
                templateMixin, bases, scopeGuard, tryFinally:
        case Node.Kind.expression:
            return false;
    }
}


// Whether the expression at `node` is the name of a variable or a parameter. In
// D, `this` is not one.
package bool isVariable(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.constructors: isThis;

    return reading.node(node).isIdentifier
        && !isThis(reading, node)
        && meaningOf(*reading.elaboration, reading.source, node).isLocal;
}


// Looks at the next instruction for a run while the program compiles. It takes
// the address, at `node`, of a value with the path `path`.
private void guardAddressOf(Reading)(
    ref Reading reading,
    in Path path,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.evaluation: refuseNext;

    if (path.isRefused)
        refuseNext(reading);
    if (path.isMisplaced)
        stopNext(reading, node, StoppedOperation.nestedElement);
}


// The address of `value`, which has one, as a pointer of the type `type`.
package Value addressAs(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
) {
    // `auto`: it gets the owner.
    auto pointer = value.isUnreachable
        ? Value.unreachable(type)
        : Value.ofPlace(reading.temporary(type), type);
    if (!value.isUnreachable)
        reading.storeAddress(value, pointer.place);
    reading.refersTo(value.owner);
    pointer.points = value.owner;
    return pointer;
}


// `a.b`: a property of a type or a value, or a call of `b` with `a`.
private Entity member(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NamedMember named,
) {
    if (named.name == Identifiers.WellKnown.offsetof_)
        return offsetOf(reading, node, named);
    if (!isOfType(named.name))
        return memberAt(reading, node, named);
    // Only the type of `a` counts, and nothing runs it.
    Entity result;
    reading.readDropped({ result = memberAt(reading, node, named); });
    return result;
}


// `.offsetof` at `node` of the base of `named`: of a field of a value, of what
// a pointer points to, or of a type.
private Entity offsetOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NamedMember named,
) {
    import snakebite.frontends.rules.completeness: demandComplete;
    import snakebite.frontends.rules.layouts: layoutOf;
    import snakebite.frontends.rules.nesting: countSizesIn;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // A name or a trait can also stand for a field.
    if (reading.node(named.base).kind != Node.Kind.dot)
        return memberAt(reading, node, named);
    const parts = reading.parts!DotParts(named.base);
    Entity base;
    // Only the type of the base counts, and nothing runs it.
    reading.readDropped({ base = entityOf(reading, parts.base); });
    if (reading.isInvalid)
        return Entity(Value.init);
    if (!base.isValue && !base.meaning.isType)
        return memberAt(reading, node, named);
    const type = base.isValue ? base.value.type : base.meaning.type;
    const isBehind = base.isValue
        && elaboration.kindOf(type) == TypeTable.Kind.pointer;
    const holder = isBehind ? elaboration.nextOf(type) : type;
    const name = reading.source.identifierAt(parts.name);
    const field = memberIn(reading, holder, name, node);
    if (!field.isField && !base.isValue)
        return memberAt(reading, node, named);
    if (!field.isField)
        reading.notImplemented(node, "`.offsetof` of what is not a field");
    demandComplete(*elaboration, reading.source, node, holder);
    // The offset is that of a field in the layout.
    layoutOf(*elaboration, reading.source, node, holder);
    countSizesIn(*elaboration, holder);
    return Entity(Value.ofConstant(
        elaboration.field(field.field).offset,
        BasicType.ulong_,
    ));
}


private Entity memberAt(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NamedMember named,
) {
    import snakebite.frontends.rules.arrayliterals: hasEffects;
    import snakebite.frontends.rules.calls: callWithoutParentheses;
    import snakebite.frontends.rules.objects: infoOfClass;
    import snakebite.frontends.rules.properties: ofType;
    import snakebite.frontends.rules.typetable: isArrayKind = isArray;
    import snakebite.frontends.rules.variables: variableValue;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const start = reading.mark;
    const name = named.name;
    const canBeFields = name == Identifiers.WellKnown.length_
        && !named.nameNode.isNone;
    if (canBeFields) {
        const fields = valueOfTupleof(reading, named.base);
        if (reading.isInvalid)
            return Entity(Value.init);
        if (!fields.isNull) {
            // Nothing runs the value: only its type counts.
            reading.discardSince(start);
            return Entity(Value.ofConstant(
                elaboration.aggregateOf(fields.get.type).numFields,
                BasicType.ulong_,
            ));
        }
    }
    reading.fieldOfLiteral = FieldOfLiteral(named.base, name);
    // It says something of the function, which does not run.
    const isMangledMember = name == Identifiers.WellKnown.mangleof_
        && functionOf(reading, named.base) != Meaning.unset;
    if (isMangledMember)
        reading.notImplemented(node, "`.mangleof` of a member of a value");
    // Not `auto`, which is `const` here: it can become an item of itself.
    Entity base = entityOf(reading, named.base);
    if (reading.isInvalid)
        return Entity(Value.init);
    // The items of a sequence are the arguments of a trait.
    if (named.nameNode.isNone && !base.isValue && base.meaning.isSequence) {
        const items = elaboration.itemsOf(base.meaning);
        if (items.length != 1)
            return Entity(Meaning.invalid);
        base = Entity(items[0]);
    }
    if (!isRuntime(reading, base, name)) {
        const isOfClass = name == Identifiers.WellKnown.classinfo_
            && base.meaning.isType
            && elaboration.kindOf(base.meaning.type).isClassOrInterface
            && memberIn(reading, base.meaning.type, name, node)
                == Meaning.unset;
        if (isOfClass)
            return Entity(infoOfClass(reading, base.meaning.type, node));
        const meaning = ofMeaning(reading, base.meaning, node, name);
        if (meaning.isField)
            return ofField(reading, meaning, node);
        // The mixin with the name `a` can be in a function.
        return meaning.isLocal
            ? Entity(localValue(reading, meaning, node))
            : Entity(meaning);
    }
    if (!base.isValue && isTextOf(name))
        reading.notImplemented(node, "the text of what is not a value");
    const own = named.name == Identifiers.WellKnown.length_
        ? baseValueOf(reading, base, named.base)
        : valueOf(reading, base, named.base);
    if (!own.isTypedOperand) {
        // `a` gives nothing, but D gives `void` a size.
        const hasSize = !reading.isInvalid && isOfType(name)
            && name != Identifiers.WellKnown.init_
            && own.type.isAny(BasicType.void_);
        return hasSize
            ? Entity(ofMeaning(reading, Meaning(own.type), node, name))
            : Entity(reading.invalid);
    }
    const lookup = memberOnValue(reading, own, name, node);
    const value = lookup.receiver;
    const member = lookup.meaning;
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
            && node == reading.addressed)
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
        checkNoBase(reading, value, member, node);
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
            *elaboration,
            reading.source,
            node,
            value.type,
            name,
        ));
    }
    const baseNode = unmixed(reading, named.base);
    // dmd often, but not always, takes the length of a literal and drops the
    // effects of its elements.
    if (name == Identifiers.WellKnown.length_
            && reading.node(baseNode).kind == Node.Kind.arrayLiteral
            && !value.isUnreachable
            && hasEffects(reading, baseNode))
        reading.notImplemented(
            node,
            "the length of an array literal with a side effect",
        );
    if (name == Identifiers.WellKnown.length_) {
        const length =
            constantLength(reading, value, named.base, baseNode);
        if (reading.isInvalid)
            return Entity(Value.init);
        if (!length.isNull) {
            reading.discardSince(start);
            return Entity(Value.ofConstant(length.get, BasicType.ulong_));
        }
    }
    if (elaboration.kindOf(value.type) == TypeTable.Kind.enum_) {
        const values = elaboration.valuesOf(value.type);
        if (isProperty(reading, value.reinterpreted(values), name, node))
            reading.notImplemented(node, "a member of the values of an enum");
    }
    if (isProperty(reading, value, name, node)) {
        // The type gives the length of a static array, and D drops the array.
        const isLength = name == Identifiers.WellKnown.length_;
        const subject = reading.withoutEnum(value);
        // dmd takes the pointer in each arm, where a string constant has
        // another address then.
        const isOfChoice = name == Identifiers.WellKnown.ptr_
            && hasChoice(reading, named.base) && isSliceValue(reading, subject);
        if (isOfChoice)
            reading.notImplemented(node, "`.ptr` of a `?:`");
        if (isLength && !isSliceValue(reading, subject))
            reading.discardSince(start);
        return property(reading, subject, name, node);
    }
    if (named.nameNode.isNone)
        reading.notImplemented(node, nameInString);
    return Entity(callWithoutParentheses(
        reading,
        node,
        functionFor(reading, named.nameNode),
        Nullable!Value(value),
    ));
}


// The length of `array`, the value at `node`, when D takes it for a constant, or
// null when the type or the text of the array says it. `named` is the same
// expression in the source, which can be a mixin.
private Nullable!size_t constantLength(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex named,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.variables: numElementsOf;
    import std.range: walkLength;

    if (reading.node(node).kind == Node.Kind.arrayLiteral)
        return Nullable!size_t(reading.children(node).walkLength);
    const inner = withoutCasts(reading, node);
    if (inner != node && reading.node(inner).kind == Node.Kind.arrayLiteral)
        reading.notImplemented(node, "the length of a cast of a literal");
    if (array.isConstant && !array.isText && isSliceValue(reading, array)) {
        const kind = reading.node(inner).kind;
        if (kind == Node.Kind.slice || kind == Node.Kind.conditional)
            reading.notImplemented(node, "the length of this `null`");
        return Nullable!size_t(0);
    }
    const last = reading.fixedSlice;
    const isLast = !last.node.isNone && last.node == named;
    return isLast && isSliceValue(reading, array)
        ? numElementsOf(reading, last, node)
        : Nullable!size_t.init;
}


// The expression that the casts at `node` are of.
package NodeIndex withoutCasts(Reading)(
    ref Reading reading,
    NodeIndex node,
) {
    import snakebite.frontends.syntax.representation: CastParts;

    while (reading.node(node).kind == Node.Kind.cast_)
        node = unmixed(reading, reading.parts!CastParts(node).operand);
    return node;
}


// Stops at `a.C` at `node` when `a` is the object `value` and `member` is the
// class `C`: D then takes `a` as an object of `C`, as in `a.C.f()`.
private void checkNoBase(Reading)(
    ref Reading reading,
    in Value value,
    in Meaning member,
    in NodeIndex node,
) {
    // `auto`: the elaboration gives no `const` access to it.
    auto elaboration = reading.elaboration;
    if (member.isType && elaboration.kindOf(member.type).isClassOrInterface
            && elaboration.kindOf(value.type).isClassOrInterface)
        reading.notImplemented(node, "a class that is named after an object");
}

private struct ValueMember {
    private Meaning meaning;
    private Value receiver;
}


private ValueMember memberOnValue(Reading)(
    ref Reading reading,
    in Value own,
    in IdentifierNumber name,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: forwardedMemberOf;

    const value = holderOf(reading, own, name, node);
    const member = memberIn(reading, value.type, name, node);
    if (member != Meaning.unset || isProperty(reading, value, name, node))
        return ValueMember(member, value);
    const forwarded = forwardedMemberOf(
        *reading.elaboration, value.type, name, reading.source, node,
    );
    if (forwarded.fields.length == 0)
        return ValueMember(member, value);
    // `auto` would keep the receiver const along the selected path.
    Value receiver = value;
    foreach (field; forwarded.fields) {
        receiver = memberStorage(reading, receiver, node);
        receiver = fieldValue(reading, receiver, field, node);
    }
    const place = memberStorage(reading, receiver, node);
    return ValueMember(forwarded.meaning, place);
}


private Value memberStorage(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex node,
) {
    return reading.elaboration.kindOf(value.type) == TypeTable.Kind.pointer
        ? behind(reading, value, node)
        : value;
}


// What the member `name` of `type`, which the expression at `node` uses, means,
// or `Meaning.unset` when the source declares none.
private Meaning memberIn(Reading)(
    ref Reading reading,
    in Type type,
    in IdentifierNumber name,
    in NodeIndex node,
) {
    static import snakebite.frontends.rules.aggregates;
    static import snakebite.frontends.rules.enums;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const kind = elaboration.kindOf(type);
    if (kind.hasMembers) {
        const member = snakebite.frontends.rules.aggregates
            .memberOf(*elaboration, type, name, reading.source, node);
        if (member == Meaning.unset && kind.isAggregate)
            snakebite.frontends.rules.aggregates.checkGenerated(
                *elaboration,
                type,
                name,
                reading.source,
                node,
            );
        return member;
    }
    return kind == TypeTable.Kind.enum_
        ? snakebite.frontends.rules.enums.memberOf(*elaboration, type, name)
        : Meaning.unset;
}


// The field `index` of `value`, which the expression at `node` names.
package Value fieldValue(Reading)(
    ref Reading reading,
    in Value value,
    in FieldIndex index,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: checkRunnable;
    import snakebite.frontends.rules.layouts: layoutOf;
    import snakebite.frontends.rules.lifetimes:
        hasLifetime, isPlainLiteral, kept;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (elaboration.kindOf(value.type).isClassOrInterface)
        return fieldOfObject(reading, value, index, node);
    if (value.isConstant && hasLifetime(reading, value.type))
        reading.notImplemented(node, "a field of an initial value");
    if (value.isLiteral && !value.isUnreachable) {
        const constant = fieldOfLiteral(reading, value, index, node);
        if (reading.isInvalid || !constant.isNull)
            return constant.get(Value.init);
    }
    const holder = kept(reading, value, node);
    if (reading.isInvalid)
        return Value.init;
    // The offset is that of a field in the layout.
    layoutOf(*elaboration, reading.source, node, value.type);
    const field = elaboration.field(index);
    if (value.isConstant)
        return partOfConstant(
            reading,
            value,
            elaboration.qualified(field.type, value.type.qualifiers),
            cast(size_t) field.offset,
            node,
        );
    const isUnion = elaboration.kindOf(value.type) == TypeTable.Kind.union_;
    if (isUnion) {
        stopAtUnsafeField(reading, value.type, field.type, node);
        // At compile time D permits only the field that was written last.
        stopNext(reading, node, StoppedOperation.unionField);
    }
    // While dmd compiles, it is the struct on the right of the assignment.
    if (value.assignment != Assignment.none)
        stopNext(reading, node, StoppedOperation.assignedStruct);
    // `auto`: it gets the owner.
    auto part = storageWhen(
        elaboration.qualified(field.type, value.type.qualifiers),
        !holder.isUnreachable,
        () => CodeWriter.placeAfter(
            reading.placeOf(holder),
            cast(size_t) field.offset,
        ),
    );
    part.access = value.access;
    part.path = value.path.toField;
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


// The field `index` of the object that `reference` refers to. The expression at
// `node` names it.
private Value fieldOfObject(Reading)(
    ref Reading reading,
    in Value reference,
    in FieldIndex index,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.expressions: checkRunnable;
    import snakebite.frontends.rules.layouts: placeFields;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const owner = elaboration.field(index).owner;
    placeFields(*elaboration, owner);
    const field = elaboration.field(index);
    const type =
        elaboration.qualified(field.type, reference.type.qualifiers);
    const object = storageBehind(reading, reference, type);
    // `auto`: it gets where the object is.
    auto part = storageWhen(
        type, !object.isUnreachable,
        () => CodeWriter.placeAfter(object.place, cast(size_t) field.offset),
    );
    part.owner = object.owner;
    part.access = object.access;
    part.path = object.path.toField;
    // Nothing makes an object at compile time yet.
    stopNext(reading, node, StoppedOperation.objectMember);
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


// The part of the constant `whole` that has the type `type` and starts at the
// byte `start`. The expression at `node` names it.
private Value partOfConstant(Reading)(
    ref Reading reading,
    in Value whole,
    in Type type,
    in size_t start,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.checking: knownValue;
    import snakebite.frontends.rules.expressions:
        checkConstant, checkRunnable;
    import snakebite.frontends.rules.images: partOf;
    import snakebite.frontends.rules.meanings: TypedValue;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (!elaboration.isOfFunctions(type))
        reading.notImplemented(node, "this part of a constant");
    const part = elaboration.ofValue(partOf(
        *elaboration,
        reading.source,
        TypedValue(whole.type, whole.constant),
        type,
        start,
    ));
    // `auto`: it gets what D knows of the address.
    auto value = knownValue(*elaboration, reading.source, part, node);
    checkRunnable(reading, value, node);
    checkConstant(reading, value, node);
    // For dmd an element of a slice is a variable, also when the slice is a
    // constant. The rules have no storage for it.
    if (isSliceValue(reading, whole))
        value.addressable = Addressable.unknown;
    return value;
}


// The field `index` of the literal `value`, which the expression at `node`
// names, when it is a constant in the text or an initial value, or null: dmd
// folds it.
private Nullable!Value fieldOfLiteral(Reading)(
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
    // The literal can also be in the base in another way.
    const base = reading.node(node).kind == Node.Kind.dot
        ? unmixed(reading, reading.parts!DotParts(node).base)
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
    // `auto`: it goes out.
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
        case struct_, union_, class_, interface_:
            return memberIn(reading, next, name, node) == Meaning.unset
                ? value
                : behind(reading, value, node);
        case associativeArray, enum_, functionLiteral, function_, delegate_,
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
    const kind = reading.elaboration
        .kindOf(reading.elaboration.valuesOf(value.type));
    const isArray = kind == TypeTable.Kind.dynamicArray
        || kind == TypeTable.Kind.staticArray;
    // The names of the source are not a closed set.
    switch (name.value) with (WellKnown) {
        case length_.value:
            if (kind == TypeTable.Kind.associativeArray)
                reading.notImplemented(
                    node,
                    "the length of an associative array",
                );
            return isArray;
        case ptr_.value:
            return isArray;
        case init_.value, sizeof_.value, alignof_.value:
            return true;
        case classinfo_.value:
            return kind.isClassOrInterface;
        // These are functions of druntime.
        case dup_.value, idup_.value:
            return false;
        case tupleof_.value, stringof_.value, mangleof_.value, offsetof_.value,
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
    import snakebite.frontends.rules.objects: classOfObject;
    import snakebite.frontends.rules.ranges: Range;
    import snakebite.frontends.rules.strings: pointerTo;
    import snakebite.native.value: arrayLengthOffset;

    if (name == WellKnown.classinfo_)
        return Entity(classOfObject(reading, value, node));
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
    // `auto`: it gets what D says when nothing uses it.
    auto part = isPointer
        ? pointerToElements(reading, value, node)
        : partOfSlice(
            reading,
            value,
            arrayLengthOffset,
            Type(BasicType.ulong_),
        );
    part.unused = Unused.ofProperty;
    // dmd does not look for a constant in `a[]`.
    const isLiteral = value.isText && reading
        .node(reading.source.firstChild(node)).kind != Node.Kind.slice;
    if (isPointer && isLiteral)
        part.range = Range.ofConstant(
            reading.lengthOfText(value),
            BasicType.ulong_,
        );
    return Entity(part);
}


// The address of the first element of `array`, a slice or a static array, for
// the expression at `node`.
package Value pointerToElements(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex node,
) {
    import snakebite.native.value: arrayPointerOffset;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const type = elaboration.pointerTo(elaboration.nextOf(array.type));
    if (array.isUnreachable)
        return Value.unreachable(type);
    if (elaboration.kindOf(array.type) == TypeTable.Kind.dynamicArray) {
        // `auto`: it gets the owner.
        auto pointer = partOfSlice(reading, array, arrayPointerOffset, type);
        pointer.points = array.points;
        return pointer;
    }
    if (!array.hasAddress || array.isConstant)
        reading.notImplemented(node, "the address of this static array");
    const isIndexConstant = true;
    guardAddressOf(reading, array.path.toElement(isIndexConstant), node);
    return addressAs(reading, array.withoutName, type);
}


// The length or the pointer of `slice`, which is at `offset` and has the type
// `type`. An assignment to it is one that this frontend does not have, so it
// has no address.
private Value partOfSlice(Reading)(
    ref Reading reading,
    in Value slice,
    in size_t offset,
    in Type type,
) {
    if (slice.isUnreachable)
        return Value.unreachable(type);
    const place = CodeWriter.placeAfter(reading.placeOf(slice), offset);
    // `auto`: it gets the owner.
    auto part = Value.ofPlace(place, type).withStorageOf(slice);
    part.points = Owner.other;
    return part;
}


// The value `a` when the expression at `written` is `a.tupleof`, the fields
// that the declaration of its type has, or null.
private Nullable!Value valueOfTupleof(Reading)(
    ref Reading reading,
    in NodeIndex written,
) {
    import snakebite.frontends.rules.aggregates: demandFields;

    const node = unmixed(reading, written);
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
    const isKnown = reading.elaboration.kindOf(value.type).hasMembers
        && demandFields(*reading.elaboration, value.type)
            .contextFunction.isNone;
    if (!isKnown)
        reading.notImplemented(node, "`.tupleof` of a value with no fields");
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
    const start = reading.mark;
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
    import snakebite.frontends.rules.order:
        canBeSeen, Division, hasDollar, hold;
    import snakebite.frontends.rules.pointers: isPointer, moved;

    const called = bracketCall(reading, node, base, start);
    if (!called.isNull)
        return called.get;
    if (!isPointer(reading, base)) {
        if (!isArray(reading, base, node))
            return reading.invalid;
        // The index of a static array that is a variable reads the variable.
        if (isSharedRead(base) && base.access == Access.direct
                && !isSliceValue(reading, base))
            reading.addHidden;
        const parts = reading.parts!IndexParts(node);
        const isLiteral =
            reading.node(parts.base).kind == Node.Kind.arrayLiteral;
        // The form of the index decides which of the two dmd evaluates first.
        const isOrderOpen = isLiteral && canBeSeen(reading, parts.base)
            && canBeSeen(reading, parts.index);
        if (isOrderOpen)
            reading.notImplemented(
                node,
                "an array literal and an index that both have an effect",
            );
        const operands = isSeen
            ? elementOperandsInOrder(reading, base, node, start)
            : elementOperands(reading, base, node, start);
        // dmd puts the element in the place of the expression before it
        // converts the value. The `$` of a literal is a constant for it.
        const isKnown = isLiteral && !reading.isInvalid
            && (operands.index.isConstant || hasDollar(reading, parts.index));
        if (isKnown)
            reading.notImplemented(node, "an element of an array literal");
        return reading.isInvalid
            ? Value.init
            : element(reading, operands, node);
    }
    const indexNode = reading.parts!IndexParts(node).index;
    // Not `auto`, which is `const` here: it gets a place that stays.
    Value pointer = base;
    hold(reading, pointer, indexNode, Division.first);
    const index = boundAt(reading, reading.dollar, indexNode);
    if (reading.isInvalid)
        return Value.init;
    // dmd folds the index of a constant text. It does not count the zero after
    // the characters.
    const length = pointer.range.least;
    const isOutside = length == pointer.range.greatest && index.isConstant
        && index.constant >= length.low;
    if (isOutside) {
        reading.unfoldable(BasicType.ulong_);
        if (reading.isInvalid && reading.elaboration.isInTypeof)
            reading.notImplemented(
                node,
                "a constant index that a string does not have",
            );
        if (reading.isInvalid)
            return Value.init;
    }
    const target = moved(reading, node, Operator.add, pointer, index);
    // `auto`: it gets the owner.
    auto result = behind(reading, reading.settled(target), node);
    // dmd does not look through the index of a pointer (`visitIndex` in
    // `escape.d`).
    result.owner = Owner.other;
    return result;
}


// The value of the member call that the brackets at `node` make, or null
// when they have the rules of the type. The code of `base` starts at `start`.
private Nullable!Value bracketCall(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value base,
    in Reading.Mark start,
) {
    import snakebite.frontends.rules.calls: operatorCall;
    import snakebite.frontends.rules.elaboration: CallArgument;
    import snakebite.frontends.rules.order: hasDollar, withOwnPlace;
    import snakebite.frontends.syntax.restored: setUntilEnd;
    import std.algorithm.searching: any;

    if (reading.isInvalid || !base.isUsable)
        return Nullable!Value.init;
    const subject = reading.withoutEnum(base);
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (!elaboration.kindOf(subject.type).hasMembers)
        return Nullable!Value.init;
    const index =
        bracketMember(reading, subject.type, WellKnown.opIndex_, node);
    const isSlice = reading.node(node).kind == Node.Kind.slice;
    const slice = isSlice
        ? bracketMember(reading, subject.type, WellKnown.opSlice_, node)
        : Meaning.unset;
    if (index == Meaning.unset && slice == Meaning.unset)
        return Nullable!Value.init;
    const bounds = bracketBounds(reading, node, isSlice);
    const baseNode = reading.firstChild(node);
    const usesDollar = bounds.any!(bound => hasDollar(reading, bound));
    const receiver = usesDollar
        ? withOwnPlace(reading, subject)
        : reading.settled(subject);
    const argument = CallArgument(receiver, baseNode);
    const member = isSlice
        ? sliceMember(reading, node, argument, index, slice, bounds.length == 0)
        : index;
    if (member == Meaning.unset)
        return Nullable!Value.init;

    const dollar = usesDollar
        ? dollarOfOperator(reading, node, argument)
        : reading.dollar;
    if (reading.isInvalid)
        return Nullable!Value(Value.init);
    const outer = reading.dollar.setUntilEnd(dollar);
    const beforeBounds = usesDollar ? reading.mark : start;
    // `auto`: the expression keeps the rules of a call when discarded.
    auto result =
        operatorCall(reading, node, member, argument, beforeBounds, bounds);
    result.unused = Unused.ofCall;
    return Nullable!Value(result);
}


// A callable member of the aggregate `type` that the brackets at `node` use.
private Meaning bracketMember(Reading)(
    ref Reading reading,
    in Type type,
    in IdentifierNumber name,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: memberOf;

    const member =
        memberOf(*reading.elaboration, type, name, reading.source, node);
    return namesFunction(reading, member) ? member : Meaning.unset;
}


// The source nodes that the brackets pass to their call.
private const(NodeIndex)[] bracketBounds(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in bool isSlice,
) {
    if (!isSlice)
        return [reading.parts!IndexParts(node).index];
    const parts = reading.parts!SliceParts(node);
    return reading.isAbsent(parts.first) ? null : [parts.first, parts.end];
}


// D tries `opIndex()` for `a[]` before it tries `opSlice()`. For a bounded
// slice, only an `opSlice` template can give the argument of `opIndex`.
private Meaning sliceMember(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in imported!"snakebite.frontends.rules.elaboration".CallArgument receiver,
    in Meaning index,
    in Meaning slice,
    in bool isWhole,
) {
    import snakebite.frontends.rules.calls: operatorCall;
    import snakebite.frontends.rules.checking: checkingOf;
    import snakebite.frontends.rules.compiletime: isPlainFunction;

    if (index == Meaning.unset)
        return slice;
    if (!isWhole) {
        if (slice.isSymbol && !isPlainFunction(*reading.elaboration, slice))
            reading.notImplemented(
                node,
                "a slice that can call `opIndex` with `opSlice`",
            );
        return slice;
    }
    if (slice == Meaning.unset)
        return index;
    // `auto`: the rules change it. Trying `opIndex` must write no code.
    auto checking = checkingOf(*reading.elaboration, reading.source);
    const start = checking.mark;
    operatorCall(checking, node, index, receiver, start, /*arguments*/ null);
    if (checking.isInvalid)
        return slice;
    // dmd checks `nothrow` after it finds calls, since a handler can catch
    // what the call throws. It checks the other promises during the probe.
    // `auto`: the probe ignores one flag.
    auto attributes = checking.promises;
    attributes.isNothrow = false;
    if (!checking.findings.keeps(attributes, /*allowsUnknown*/ true))
        return slice;
    if (!checking.findings.keeps(attributes))
        reading.notImplemented(node, "a slice that depends on call attributes");
    return index;
}


// D gives `$` in the dimension a value before the bounds and only one time.
private Value dollarOfOperator(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in imported!"snakebite.frontends.rules.elaboration".CallArgument receiver,
) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.calls: operatorCall;
    import snakebite.frontends.rules.compiletime: isPlainFunction;
    import snakebite.frontends.rules.meanings: TypedValue;

    const member = memberOf(
        *reading.elaboration,
        receiver.value.type,
        WellKnown.opDollar_,
        reading.source,
        node,
    );
    if (member == Meaning.unset)
        reading.notImplemented(node, "a `$` from outside overloaded brackets");
    if (member.isField) {
        const value = fieldValue(reading, receiver.value, member.field, node);
        return reading.owned(value);
    }
    if (!namesFunction(reading, member)) {
        const value = valueOf(reading, Entity(member), node);
        return value.isConstant ? value : reading.owned(value);
    }
    // D supplies the dimension number only to a template.
    const isTemplate = member.isSymbol
        && !isPlainFunction(*reading.elaboration, member);
    const dimension = TypedValue(Type(BasicType.ulong_), /*number*/ 0);
    const dimensions =
        isTemplate ? [reading.elaboration.ofValue(dimension)] : null;
    const value = operatorCall(
        reading,
        node,
        member,
        receiver,
        reading.mark,
        /*arguments*/ null,
        dimensions,
    );
    if (reading.isInvalid || !value.isUsable)
        return reading.invalid;
    return reading.owned(value);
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
    if (!base.meaning.isValue && isAtCompileTime(reading, base)) {
        const part =
            ofMeaning(*reading.elaboration, reading.source, node, base.meaning);
        // An item of a sequence can be a variable.
        return entityWith(reading, part, node);
    }
    const value = baseValueOf(reading, base, baseNode);
    // dmd joins the strings and then refuses an index that they do not have. It
    // looks through a `?:` in some cases only.
    const isFixed = reading.fixedSlice.node == baseNode && !baseNode.isNone;
    const isChoice = reading.node(baseNode).kind == Node.Kind.conditional;
    if ((isFixed && reading.fixedSlice.isJoined)
            || (isChoice && (isFixed || value.isText)))
        reading.notImplemented(node, "an index or a slice of such a slice");
    const inner = withoutCasts(reading, baseNode);
    if (inner != baseNode && reading.node(inner).kind == Node.Kind.arrayLiteral)
        reading.notImplemented(node, "an index of a cast of a literal");
    return Entity(ofBase(value));
}


// Whether `array`, which the expression at `node` has as its base, is a slice
// or a static array.
private bool isArray(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex node,
) {
    if (reading.isInvalid || (!array.isUsable && !array.isUnreachable))
        return false;
    final switch (reading.elaboration.kindOf(array.type))
            with (TypeTable.Kind) {
        case dynamicArray, staticArray:
            return true;
        case basic, functionLiteral, function_, delegate_, parameter,
                placeholder:
            return false;
        case pointer, associativeArray, enum_, struct_, union_, class_,
                interface_:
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

    const parts = reading.parts!IndexParts(node);
    ElementOperands operands;
    operands.array = reading.settled(array);
    // With a `$`, the expression of the length is a variable.
    const isRepeated = isSliceValue(reading, array)
        && canAssign(reading, parts.base) && !hasDollar(reading, parts.index);
    if (isRepeated)
        operands.repeated = reading.codeSince(start);
    const turn = reading.turn;
    operands.index = indexOf(reading, operands.array, node);
    if (operands.index.isUnreachable && !hasDollar(reading, parts.index))
        reading.exchange(reading.codeSince(start).first, turn.place);
    if (operands.array.isUnreachable || operands.index.isUnreachable)
        return operands;
    operands.array =
        arrayInTurn(reading, operands.array, turn, reading.position);
    return operands;
}


// The index at `node` of `array`, whose code is there.
private Value indexOf(Reading)(
    ref Reading reading,
    in Value array,
    in NodeIndex node,
) {
    import std.range: only;

    const index = reading.parts!IndexParts(node).index;
    const length = lengthBefore(reading, array, only(index));
    return boundAt(reading, length, index);
}


// `array` for use after the code since `later`, that of an index or a bound.
// The code of the array itself starts at `start`, if it is after that: see
// `takenInTurn`.
private Value arrayInTurn(Reading)(
    ref Reading reading,
    in Value array,
    in CodeTurn later,
    in CodeWriter.Position start,
) {
    import snakebite.frontends.rules.order: Taken, takenInTurn;
    import snakebite.frontends.rules.pointers: isPointer;

    if (array.isUnreachable || !reading.canChangeSince(later))
        return array;
    return isPointer(reading, array) || isSliceValue(reading, array)
        ? takenInTurn!(Taken.value)(reading, array, later, start)
        : takenInTurn!(Taken.place)(reading, array, later, start);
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
        canAssign, hasDollar, hold, placedBefore;

    const parts = reading.parts!IndexParts(node);
    const isSlice = isSliceValue(reading, array);
    const isLengthFirst = isSlice && hasDollar(reading, parts.index);
    const isOnce = reading.runsOnceSince(start);
    // `auto`: only some arrays are held.
    auto elements = reading.settled(array);
    if (!isSlice)
        elements = placedBefore(reading, elements, parts.index);
    else if (isLengthFirst && isOnce)
        hold(reading, elements, parts.index);
    const arrayCode = reading.codeSince(start);
    const indexStart = reading.mark;
    // `auto`: they can change.
    auto operands = ElementOperands(elements);
    operands.index = indexOf(reading, elements, node);
    if (reading.isInvalid)
        return operands;
    // The length comes first, and with it an array with an effect.
    if (isLengthFirst && !isOnce && canAssign(reading, parts.index))
        reading.repeatWhenRun(arrayCode);
    // An index that is always valid has no check, so the address of the array
    // comes first.
    if (isLengthFirst
            || (!isSlice && isInside(reading, array, operands.index))) {
        operands.array = arrayInTurn(
            reading,
            elements,
            indexStart.turn,
            reading.position,
        );
        return operands;
    }

    // The index is checked before the array is read unless `$` needs it.
    if (operands.index.isUnreachable) {
        reading.exchange(arrayCode.first, arrayCode.end);
        return operands;
    }
    if (elements.isUnreachable)
        return operands;

    // `auto`: the code can move.
    auto indexCode = reading.codeSince(indexStart);
    const runsAgain = canAssign(reading, parts.base) && !indexCode.runsOnce;
    if (!runsAgain)
        hold(reading, operands.index, parts.base);
    const checked =
        runsAgain ? reading.owned(operands.index) : operands.index;
    // The check needs a slice, but not a static array.
    if (!isSlice)
        checkElement(reading, operands, checked, node);
    const boundary = reading.exchange(arrayCode.first, arrayCode.end);
    const codeEnd = reading.position;
    operands.array = arrayInTurn(reading, elements, start.turn, boundary);
    if (isSlice && canAssign(reading, parts.base))
        operands.repeated = CodeWriter.Part(boundary, codeEnd);
    if (isSlice && runsAgain)
        checkElement(reading, operands, checked, node);
    operands.isChecked = !isSlice || runsAgain;
    // An index with no effect runs again, for the address of the element.
    if (runsAgain) {
        indexCode.place = indexCode.without(arrayCode);
        reading.repeatWhenRun(indexCode);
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
    import snakebite.frontends.rules.expressions:
        checkConstant, checkRunnable;

    const array = operands.array;
    const index = operands.index;
    const type = reading.elaboration.nextOf(array.type);
    const isSlice = isSliceValue(reading, array);
    const isKnown = isSlice ? array.isText : array.isConstant;
    if (isKnown && !array.hasAddress && index.isConstant)
        return knownElement(reading, array, index, node);
    if (!isSlice && !array.hasAddress && Reading.hasCode)
        reading.notImplemented(
            node,
            "an element of a static array that is not a variable",
        );
    checkConstant(reading, array, node);
    // `auto`: it gets the owner. It is a variable only when the array is one.
    auto result = storageWhen(
        type,
        !array.isUnreachable && !index.isUnreachable,
        () => elementPlace(reading, operands, node),
    );
    // An element of a `void[]` has an address, but no value.
    if (!type.isAny(BasicType.void_) || node != reading.addressed)
        checkRunnable(reading, result, node);
    result.path = isSlice
        ? Path(Path.Kind.element)
        : array.path.toElement(index.isConstant);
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


// The element of the constant `array` with the constant index `index`, for the
// expression at `node`.
private Value knownElement(Reading)(
    ref Reading reading,
    in Value array,
    in Value index,
    in NodeIndex node,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const next = elaboration.nextOf(array.type);
    if (index.constant < lengthOf(reading, array).constant) {
        const place =
            cast(size_t) index.constant * reading.factsOf(next).size;
        return partOfConstant(reading, array, next, place, node);
    }
    if (!isSliceValue(reading, array) || !next.isBasic)
        reading.notImplemented(
            node,
            "a constant index that a constant array does not have",
        );
    // dmd refuses the index when it folds the constants.
    // `auto`: it gets the qualifiers.
    auto element = reading.unfoldable(next.basic);
    if (reading.isInvalid && elaboration.isInTypeof)
        reading.notImplemented(
            node,
            "a constant index that a string does not have",
        );
    element.type = next;
    return element;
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
    return partOfSlice(reading, array, arrayLengthOffset, Type(BasicType.ulong_));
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
                .placeAfter(reading.placeOf(array), stride * index.constant);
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
        elaboration.fileNameAddress(reading.source, node),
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
            const called = bracketCall(reading, node, array, start);
            if (!called.isNull)
                return called.get;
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
    import snakebite.frontends.rules.expressions: checkConstant;
    import snakebite.frontends.rules.strings: isCharacter;

    const hasBounds = !reading.isAbsent(reading.parts!SliceParts(node).first);
    if (!canBeSliced(reading, array, node))
        return reading.invalid;
    checkConstant(reading, array, node);
    // D knows the elements, but the rules do not keep them in a slice.
    // A string and a whole `null` have rules of their own.
    const hasRules = isSliceValue(reading, array) && (array.isText
        ? reading.elaboration.nextOf(array.type).isCharacter
        : !hasBounds);
    const isKnown = (array.isText || array.isConstant) && !hasRules;
    if (isKnown)
        reading.notImplemented(node, "a slice of an array constant");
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
    // Where the code of the slice starts.
    private CodeWriter.Position _start;
    private CodeTurn _valueTurn;
    // Whether the slice has an effect.
    private bool _isOnce;

    // What the slice is a part of. Before the value is there, only the type of
    // its elements is right.
    package Value slice() const @safe @nogc nothrow pure {
        return _operands.slice;
    }

    // Gives the slice for a copy. The code of the value is complete.
    package Value forCopy(Reading)(ref Reading reading) {
        import snakebite.frontends.rules.order: Taken, takenInTurn;

        if (_operands.slice.isUnreachable)
            return _operands.slice;
        const valueStart = _valueTurn.place;
        if (!_isOnce) {
            const start = reading.exchange(_start, valueStart);
            const slice = found(reading);
            _valueTurn.place = _start;
            return takenInTurn!(Taken.value)(reading, slice, _valueTurn, start);
        }
        const valueEnd = reading.position;
        const result = kept(reading, found(reading));
        reading.exchange(valueStart, valueEnd);
        return result;
    }

    // Gives the slice for a fill. The code of the value is complete.
    package Value forFill(Reading)(ref Reading reading) {
        import snakebite.frontends.rules.order: canAssign;

        if (_operands.slice.isUnreachable)
            return _operands.slice;
        const hasBounds = hasBounds(reading, _node);
        const valueEnd = reading.position;
        // The check of the bounds also runs the first bound again.
        if (hasBounds && !_repeated.firstCode.runsOnce
                && canAssign(reading, reading.parts!SliceParts(_node).end))
            runFirstAgain(reading);
        const before = kept(reading, found(reading));
        const result = reading.temporary(before.type);
        const isSeen = Reading.hasCode && reading.canChangeSince(_valueTurn);
        // While dmd compiles, it does not find the slice again.
        if (isSeen)
            reading.store(before, result);
        if (_repeated.arrayCode.runsOnce)
            _operands.slice = kept(reading, _operands.slice);
        if (_repeated.firstCode.runsOnce)
            _operands.first = kept(reading, _operands.first);
        reading.exchange(_valueTurn.place, valueEnd);

        const again = reading.position;
        if (!_repeated.arrayCode.runsOnce) {
            reading.repeat(_repeated.arrayCode);
            _operands.slice = wholeOf(reading, _repeated.array, _node);
        }
        if (hasBounds && !_repeated.firstCode.runsOnce)
            runFirstAgain(reading);
        const slice = withLengthOf(reading, before, result);
        if (isSeen)
            reading.skipWhileCompiling(again);
        return slice;
    }

    private void runFirstAgain(Reading)(ref Reading reading) {
        const start = reading.position;
        reading.repeat(_repeated.firstCode);
        const isHeld = _repeated.first.isShared && !_operands.first.isShared;
        if (isHeld)
            reading.store(_repeated.first, _operands.first.place);
        else
            _operands.first = _repeated.first;
        reading.skipWhileCompiling(start);
    }

    private Value found(Reading)(ref Reading reading) {
        return hasBounds(reading, _node)
            ? part(reading, _operands, _node)
            : _operands.slice;
    }

    // As many elements as `before` has, from the first one on, as a slice at
    // `result`.
    private Value withLengthOf(Reading)(
        ref Reading reading,
        in Value before,
        in size_t result,
    ) {
        const type = before.type;
        const element = reading.elaboration.nextOf(type);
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
    // While dmd compiles, it runs the expression again after the value.
    if (reading.runsOnceSince(start))
        stopNext(reading, node, StoppedOperation.targetWithEffect);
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
        result._isOnce = !result._operands.slice.isUnreachable
            && hasCheck(reading, result._operands, node);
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
    result._valueTurn = reading.turn;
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
        canAssign, hold, placedBefore;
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
    if (isOnce) {
        foreach (bound; only(parts.first, parts.end)) {
            if (isSlice)
                hold(reading, elements, bound);
            else
                elements = placedBefore(reading, elements, bound);
        }
    }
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
    const turn = reading.turn;
    const firstStart = isAssigned ? reading.mark : Reading.Mark.init;
    const first = boundAt(reading, dollar, parts.first);
    if (isAssigned) {
        repeated.array = elements;
        repeated.first = first;
        repeated.firstCode = reading.codeSince(firstStart);
    }
    operands.first = first;
    hold(reading, operands.first, parts.end);
    operands.end = boundAt(reading, dollar, parts.end);
    if (reading.isInvalid)
        return operands;
    if (elements.isUnreachable || first.isUnreachable
            || operands.end.isUnreachable) {
        const element = reading.elaboration.nextOf(array.type);
        const type = reading.elaboration.arrayOf(element);
        operands.slice = Value.unreachable(type);
        if ((isLast && !isAssigned) || (isLate && !needsLength))
            reading.exchange(arrayCode.first, arrayCode.end);
        return operands;
    }
    if (isLast && isAssigned) {
        const isOrderSeen =
            canChange(reading, node) || canFail(reading, operands, node);
        if (isOrderSeen)
            reading.notImplemented(
                node,
                "an assignment to a slice with `$` of such a static array",
            );
    }
    if (isLate && needsLength && canChange(reading, node))
        reading.repeatWhenRun(arrayCode);
    // Not `auto`, which is `const` here: the code can move.
    CodeTurn later = turn;
    auto arrayStart = reading.position;
    const isAfterBounds = isLast && !isAssigned;
    if (isAfterBounds) {
        // `auto`: the rules change it.
        auto elaboration = reading.elaboration;
        const type = elaboration.arrayOf(elaboration.nextOf(array.type));
        operands.started = startPart(reading, operands, type, node);
    }
    if (isAfterBounds || (isLate && !needsLength)) {
        // The array comes after the bounds.
        later.place = arrayCode.first;
        arrayStart = reading.exchange(arrayCode.first, arrayCode.end);
        if (isAssigned)
            repeated.firstCode.place = repeated.firstCode.without(arrayCode);
        arrayCode.place = CodeWriter.Part(arrayStart, reading.position);
    }
    if (isAssigned)
        repeated.arrayCode = arrayCode;
    elements = arrayInTurn(reading, elements, later, arrayStart);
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
    if (slice.isUnreachable)
        return slice;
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
    const type = elaboration.arrayOf(elaboration.nextOf(array.type));
    if (array.isUnreachable)
        return Value.unreachable(type);
    if (!array.hasAddress && Reading.hasCode)
        reading.notImplemented(
            node,
            "a slice of a static array that is not a variable",
        );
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
