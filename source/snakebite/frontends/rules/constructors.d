module snakebite.frontends.rules.constructors;


// The first value that a constructor gives a field. It makes the value of the
// field and does not replace one: a field that nothing can change can get it,
// and no destructor runs for the bytes that were there.
private:


import snakebite.frontends.rules.elaboration: Scope;
import snakebite.frontends.rules.meanings: FieldIndex, Meaning;
import snakebite.frontends.rules.mixins: outsideMixins, unmixed;
import snakebite.frontends.rules.reading: FieldsSet;
import snakebite.frontends.rules.typetable: isClassOrInterface, Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    DotParts, Node, Operator, Qualifiers;
import std.typecons: Flag;


// Whether the template `index` is a constructor.
package bool isConstructor(in Scope scope_, in TemplateIndex index)
    @safe @nogc nothrow pure
{
    const name = scope_.template_(index).name;
    return !name.isNone
        && scope_.identifierOf(name) == Identifiers.WellKnown.__ctor_;
}


// Whether the source of `reading` is in a constructor itself.
package bool isInConstructor(Reading)(ref Reading reading) {
    if (reading.source.instance.isNone)
        return false;
    const template_ =
        reading.elaboration.instance(reading.source.instance).template_;
    return reading.source.template_(template_).isFunction
        && isConstructor(reading.source, template_);
}


// Whether the function is a constructor that dmd gives a `catch`, which
// destroys the fields when an exception comes (the constructors in
// `semantic3.d`).
package bool hasCatchForFields(Reading)(ref Reading reading) {
    import snakebite.frontends.rules.lifetimes: isDestroyed;
    import std.algorithm.searching: any;

    if (!reading.isOfConstructor || reading.promises.isNothrow)
        return false;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const type = elaboration
        .thisParameterOf(elaboration.functionAt(reading.function_)).type;
    return elaboration.aggregateOf(type).indices.any!(
        index => isDestroyed(reading, elaboration.field(index).type),
    );
}


// Whether the source of `reading` is in a function itself that can give a
// constant variable its first value.
package bool isInModuleConstructor(Reading)(ref Reading reading) {
    import snakebite.start.data: StartRole;

    if (reading.source.instance.isNone)
        return false;
    const template_ = reading.source.template_(
        reading.elaboration.instance(reading.source.instance).template_,
    );
    if (template_.startRole.isNull)
        return template_.attributes.isCrtConstructor;
    final switch (template_.startRole.get) with (StartRole) {
        case independentConstructor, sharedConstructor, threadConstructor,
                crtConstructor:
            return true;
        case sharedDestructor, threadDestructor, unitTest, crtDestructor:
            return false;
    }
}


// The field of `this` that an expression in a constructor changes as a whole or
// in a part.
private struct Changed {
    private FieldIndex field;
    // The type of the expression.
    private Type type;
    private bool isPart;

    private bool isNone() const @safe @nogc nothrow pure {
        return field.isNone;
    }

    private Changed part(in Type type) const @safe @nogc nothrow pure {
        return Changed(field, type, /*isPart*/ true);
    }
}


// Whether `setsFirst` would say yes for the expression at `node` now.
package bool canSetFirst(Reading)(ref Reading reading, in NodeIndex node) {
    if (!reading.isOfConstructor || canRunAgain(reading))
        return false;
    const field = changedAt(reading, node).field;
    if (field.isNone)
        return false;
    const number = numberOf(reading, field);
    return number >= FieldsSet.maxNumFields || !reading.fieldsSet.has(number);
}


// The code changes what the expression at `node` names. Returns whether that
// gives a field its first value in a constructor. A change of a part of a field
// counts as one of the field (`checkModifiable` and `modifyFieldVar` in
// `expressionsem.d` of dmd), so the part gets its first value too, and each
// later assignment to the field replaces a value.
package bool setsFirst(Reading)(ref Reading reading, in NodeIndex node) {
    if (!reading.isOfConstructor)
        return false;
    const changed = changedAt(reading, node);
    return !changed.isNone && addSet(reading, changed, node);
}


// The code takes the address of what the expression at `node` names. D then
// takes a field of `this` as one with a value, but not when the address is the
// one of a part of it (`toLvalue` in `expressionsem.d` of dmd).
package void addAddressed(Reading)(ref Reading reading, in NodeIndex node) {
    if (!reading.isOfConstructor)
        return;
    const field = fieldOfThis(reading, node);
    if (field.isNone || reading.fieldsSet.has(numberOf(reading, field)))
        return;
    const type = reading.elaboration.field(field).type;
    addSet(reading, Changed(field, type), node);
}


private bool addSet(Reading)(
    ref Reading reading,
    in Changed changed,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: canBeAbsent;
    import snakebite.frontends.rules.contexts: hasContext;

    enum constant = Qualifiers.const_ | Qualifiers.immutable_
        | Qualifiers.inout_;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const type = elaboration.field(changed.field).type;
    const number = numberOf(reading, changed.field);
    if (number >= FieldsSet.maxNumFields)
        reading.notImplemented(node, "a constructor of so many fields");
    const isSet = reading.fieldsSet.has(number);
    const own = typeOfMade(reading);
    const canBeSkipped = canBeAbsent(*elaboration, own, changed.field);
    if (changed.isPart && !isSet && !canBeSkipped)
        reading.notImplemented(
            node,
            "a part of a field with no initial value in a constructor",
        );
    const isConstant = ((type.qualifiers | own.qualifiers) & constant) != 0;
    const isRefused = isSet
        ? isConstant
        : canRunAgain(reading) && (isConstant || !canBeSkipped
            || hasContext(reading, type));
    if (isRefused) {
        reading.invalid;
        return false;
    }
    // The fields of a union have common memory.
    if (elaboration.kindOf(own) == TypeTable.Kind.union_)
        reading.fieldsSet.addEach;
    else
        reading.fieldsSet.add(number);
    return !isSet && !canRunAgain(reading);
}


// Whether D takes the position as one that the program can reach more than one
// time: it is in a loop or after a label (`modifyFieldVar` in `expressionsem.d`
// of dmd).
private bool canRunAgain(Reading)(ref Reading reading) {
    return reading.isInLoop || reading.fieldsSet.hasLabel;
}


private uint numberOf(Reading)(ref Reading reading, in FieldIndex field) {
    return field.value
        - reading.elaboration.aggregateOf(typeOfMade(reading)).first.value;
}


// The code after two paths starts: one is the code up to now, and `other` is
// what the other one set. Most code is in no constructor, so that case has no
// call.
pragma(inline, true)
package void joinPaths(Reading)(ref Reading reading, in FieldsSet other) {
    if (reading.isOfConstructor)
        joinPathsOfConstructor(reading, other);
}


private void joinPathsOfConstructor(Reading)(
    ref Reading reading,
    in FieldsSet other,
) {
    import snakebite.frontends.rules.aggregates: canBeAbsent;
    import snakebite.frontends.rules.contexts: hasContext;

    if (reading.isInvalid || reading.fieldsSet == other)
        return;
    const before = reading.fieldsSet;
    reading.fieldsSet = before.joined(other);
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    uint number;
    foreach (index; elaboration.aggregateOf(typeOfMade(reading)).declared) {
        const field = number++;
        if (field >= FieldsSet.maxNumFields
                || !before.isSkippedWith(other, field))
            continue;
        const type = elaboration.field(index).type;
        if (hasContext(reading, type)
                || !canBeAbsent(*elaboration, typeOfMade(reading), index)) {
            reading.invalid;
            return;
        }
    }
}


// The code after `a && b` or `a || b` starts. `before` is what the code set
// before `b`. When `a` decides the value, `isRead` is false: dmd never reads
// `b`, so it sets nothing.
package void joinRight(Reading)(
    ref Reading reading,
    in FieldsSet before,
    in bool isRead,
) {
    if (isRead)
        joinPaths(reading, before);
    else
        reading.fieldsSet = before;
}


// The type of what the constructor of the source makes: a struct or a class.
private Type typeOfMade(Reading)(ref Reading reading) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const function_ = outsideMixins(*elaboration, reading.source.instance);
    const outer = elaboration.instance(function_).outer;
    return elaboration.instance(outer).result.type;
}


// The field that the expression at `written`, which is `a` or `this.a`, names,
// or none.
private FieldIndex fieldOfThis(Reading)(
    ref Reading reading,
    in NodeIndex written,
) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.withs: subjectFor;

    const node = unmixed(reading, written);
    if (reading.isInvalid)
        return FieldIndex.init;
    if (reading.node(node).isIdentifier) {
        const meaning = meaningOf(*reading.elaboration, reading.source, node);
        const own = typeOfMade(reading).unqualified;
        // In a `with`, the name can be of a field of another struct.
        if (!meaning.isField
                || !reading.elaboration.aggregateOf(own).has(meaning.field))
            return FieldIndex.init;
        const subject = subjectFor(
            reading,
            node,
            (in Type type) => type.unqualified == own,
        );
        return subject.isNull ? meaning.field : FieldIndex.init;
    }
    if (reading.node(node).kind != Node.Kind.dot)
        return FieldIndex.init;
    const parts = reading.parts!DotParts(node);
    if (!isThis(reading, parts.base))
        return FieldIndex.init;
    const own = typeOfMade(reading);
    const meaning = memberOf(
        *reading.elaboration,
        own,
        reading.source.identifierAt(parts.name),
        reading.source,
        node,
    );
    // A constructor makes no field of a base class.
    const isOwn = meaning.isField
        && reading.elaboration.aggregateOf(own).has(meaning.field);
    return isOwn ? meaning.field : FieldIndex.init;
}


// The field of `this` that a change of the expression at `written` changes, or
// none. It is no field when the expression goes through a pointer.
private Changed changedAt(Reading)(ref Reading reading, in NodeIndex written) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.typetable: isAggregate;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const node = unmixed(reading, written);
    if (reading.isInvalid)
        return Changed.init;
    const field = fieldOfThis(reading, node);
    if (!field.isNone)
        return Changed(field, elaboration.field(field).type);
    const kind = reading.node(node).kind;
    if (kind == Node.Kind.dereference) {
        const inner = unmixed(reading, reading.firstChild(node));
        return reading.node(inner).kind == Node.Kind.addressOf
            ? changedAt(reading, reading.firstChild(inner))
            : Changed.init;
    }
    // D puts the operand in the place of `+a`.
    if (kind == Node.Kind.unary
            && reading.node(node).operator == Operator.plus)
        return changedAt(reading, reading.firstChild(node));
    if (kind != Node.Kind.dot && kind != Node.Kind.index
            && kind != Node.Kind.slice)
        return Changed.init;
    // `(&a).b` is `a.b`.
    const holderNode = unmixed(reading, reading.firstChild(node));
    const isAddress = kind == Node.Kind.dot
        && reading.node(holderNode).kind == Node.Kind.addressOf;
    const baseNode =
        isAddress ? reading.firstChild(holderNode) : holderNode;
    const base = changedAt(reading, baseNode);
    if (base.isNone)
        return base;
    const holder = elaboration.kindOf(base.type);
    if (kind != Node.Kind.dot) {
        if (holder != TypeTable.Kind.staticArray)
            return Changed.init;
        // A slice of a static array names the elements of it.
        return kind == Node.Kind.slice
            ? base
            : base.part(elaboration.nextOf(base.type));
    }
    if (!holder.isAggregate)
        return Changed.init;
    const member = memberOf(
        *elaboration,
        base.type,
        reading.source.identifierAt(reading.parts!DotParts(node).name),
        reading.source,
        node,
    );
    return member.isField
        ? base.part(elaboration.field(member.field).type)
        : Changed.init;
}


// Whether the expression at `node` is the `this` of the function itself.
package bool isThis(Reading)(ref Reading reading, in NodeIndex node) {
    const item = reading.node(unmixed(reading, node));
    if (item.kind != Node.Kind.slot)
        return false;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const function_ = outsideMixins(*elaboration, reading.source.instance);
    return item.slotUse.slot == elaboration.templateOf(function_).thisSlot
        && elaboration.ownerOf(reading.source, item.slotUse) == function_;
}


// The constructors that the callee at `node` stands for in a constructor, or no
// meaning: those of the type itself for `this(a, b);`, which gives each field a
// value, and those of the base class for `super(a, b);`.
package Meaning constructorOfThis(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    // Most callees have another kind of node.
    const kind = reading.node(node).kind;
    const isOfBase = kind == Node.Kind.super_;
    const isOfThis = kind == Node.Kind.slot && reading.isOfConstructor
        && isThis(reading, node);
    if (!isOfThis && !isOfBase)
        return Meaning.unset;
    if (!reading.isOfConstructor)
        return refused(reading);
    const own = typeOfMade(reading);
    const isObject = reading.elaboration.kindOf(own).isClassOrInterface;
    // dmd has no rule for the calls after it.
    const isHalted = reading.fieldsSet.isHalted;
    const isRepeated = reading.isInLoop || reading.callsConstructor;
    if (isObject && !isHalted && isRepeated)
        return refused(reading);
    const isLate = reading.numBranches != 0 || reading.hasLabel
        || reading.isConditional || reading.hasReturn || isHalted
        || (isOfThis && !reading.fieldsSet.isEmpty);
    if (isLate)
        reading.notImplemented(
            node,
            "a call of a constructor after a part of another one",
        );
    if (isObject)
        checkUnqualified(reading, own, node);
    reading.callsConstructor = true;
    if (isOfBase)
        return constructorsOfBase(reading, own, node);
    reading.fieldsSet.addEach;
    return constructorsOf(reading, own, node);
}


private Meaning refused(Reading)(ref Reading reading) {
    reading.invalid;
    return Meaning.invalid;
}


// The constructors of `type` that the constructor of the source calls at
// `node`, for the object that it makes.
private Meaning constructorsOf(Reading)(
    ref Reading reading,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: memberOf;

    if (reading.elaboration.kindOf(type) == TypeTable.Kind.class_)
        stopAtQualified(reading, type, node);
    return memberOf(
        *reading.elaboration,
        type,
        Identifiers.WellKnown.__ctor_,
        reading.source,
        node,
    );
}


// Stops at the call at `node` of a constructor of the class `type` when the
// class has a qualified one: dmd has rules of its own for the object that such
// a constructor makes.
package void stopAtQualified(Reading)(
    ref Reading reading,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: constructors;
    import std.algorithm.searching: any;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const members = elaboration.scopeOfMembers(type);
    const isQualified = constructors(*elaboration, type)
        .any!(each => members.template_(each).attributes.qualifiers
            != Qualifiers.none);
    if (isQualified)
        reading.notImplemented(node, "a class with a qualified constructor");
}


// The constructors that `super(a);` at `node` in one of the class `own` can
// call.
private Meaning constructorsOfBase(Reading)(
    ref Reading reading,
    in Type own,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.classes: baseOf, classWithConstructor;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (!elaboration.kindOf(own).isClassOrInterface)
        return refused(reading);
    const base = baseOf(*elaboration, own);
    if (base.isNull)
        return refused(reading);
    const maker = classWithConstructor(*elaboration, base.get);
    if (maker.isNull)
        return refused(reading);
    if (maker.get != base.get)
        reading.notImplemented(
            node,
            "`super()` for a base class that declares no constructor",
        );
    return constructorsOf(reading, base.get, node);
}


// Stops when the constructor of the source, one of the class `own`, makes a
// `const` or an `immutable` object: the rules for the constructors that it can
// call are not here.
private void checkUnqualified(Reading)(
    ref Reading reading,
    in Type own,
    in NodeIndex node,
) {
    if (own.qualifiers != Qualifiers.none)
        reading.notImplemented(node, "a qualified constructor of a class");
}


// The body of a constructor, whose code starts at `startOfBody`, ends. When it
// calls no other constructor and dmd does not take it as one that ends the
// program, D calls the one of the base class with no arguments before the body.
// The parameters of the constructor are at `node`.
package void startWithBase(Reading, Position)(
    ref Reading reading,
    in Position startOfBody,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.calls: construct;
    import snakebite.frontends.rules.classes: baseOf, classWithConstructor;
    import snakebite.frontends.rules.entities: thisValue;
    import snakebite.frontends.rules.lifetimes: beginExpression, endExpression;

    if (reading.isInvalid || !reading.isOfConstructor
            || reading.callsConstructor || reading.fieldsSet.isHalted)
        return;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const own = typeOfMade(reading);
    if (!elaboration.kindOf(own).isClassOrInterface)
        return;
    const base = baseOf(*elaboration, own);
    if (base.isNull)
        return;
    const maker = classWithConstructor(*elaboration, base.get);
    if (maker.isNull)
        return;
    checkUnqualified(reading, own, node);
    const endOfBody = reading.position;
    beginExpression(reading);
    construct(
        reading,
        node,
        thisValue(reading, node).get,
        constructorsOf(reading, maker.get, node),
        HasArguments.no,
    );
    if (reading.isInvalid)
        return;
    endExpression(reading, reading.firstTemporary, node);
    reading.exchange(startOfBody, endOfBody);
}


// Whether the source has arguments for a constructor.
package alias HasArguments = Flag!"HasArguments";


package enum fieldWithNoValue =
    "a constructor that can leave a field with no value";


// Stops at the constructor at `node` if a field has a type with no initial
// value and the body does not give the field one.
package void checkFieldsSet(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.aggregates: demandFields, needsConstructor;
    import snakebite.frontends.rules.contexts: hasContext;

    if (reading.isInvalid || !reading.isOfConstructor)
        return;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const own = typeOfMade(reading);
    uint number;
    foreach (index; demandFields(*elaboration, own).declared) {
        const field = number++;
        const type = elaboration.field(index).type;
        const needsValue = hasContext(reading, type)
            || needsConstructor(*elaboration, own, index);
        const isSet = field < FieldsSet.maxNumFields
            && reading.fieldsSet.has(field);
        if (needsValue && !isSet)
            reading.notImplemented(node, fieldWithNoValue);
    }
}
