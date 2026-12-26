module snakebite.frontends.rules.constructors;


// The first value that a constructor gives a field. It makes the value of the
// field and does not replace one: a field that nothing can change can get it,
// and no destructor runs for the bytes that were there.
private:


import snakebite.frontends.rules.aggregates: Aggregate;
import snakebite.frontends.rules.elaboration: Scope;
import snakebite.frontends.rules.meanings: FieldIndex, InstanceIndex, Meaning;
import snakebite.frontends.rules.reading: FieldsSet;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation: DotParts, Node, SlotUse;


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


// Whether the assignment to the expression at `node` gives a field its first
// value in a constructor. The field then has one.
package bool setsFirst(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.lifetimes: hasLifetime;
    import snakebite.frontends.syntax.representation: Qualifiers;

    if (!reading.isOfConstructor)
        return false;
    const index = fieldOfThis(reading, node);
    if (index.isNone)
        return false;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const type = elaboration.field(index).type;
    enum constant = Qualifiers.const_ | Qualifiers.immutable_;
    const isPlain =
        !(type.qualifiers & constant) && !hasLifetime(reading, type);
    const number = index.value
        - elaboration.aggregateOf(typeOfStruct(reading)).first.value;
    if (number >= FieldsSet.maxNumFields) {
        if (!isPlain)
            reading.notImplemented(node, "a constructor of so many fields");
        return false;
    }
    // D refuses a second value for a constant field.
    if (reading.fieldsSet.hasAll(number)) {
        if (type.qualifiers & constant)
            reading.invalid;
        return false;
    }
    // The rules of dmd for a place that has more than one path to it.
    if (!isPlain && (reading.fieldsSet.hasSome(number)
            || reading.isInTarget || reading.isConditional))
        reading.notImplemented(
            node,
            "a field that some paths of a constructor set",
        );
    const isCertain = reading.numBranches == 0 && !reading.hasLabel
        && !reading.isConditional;
    reading.fieldsSet.add(number, isCertain);
    return true;
}


// The struct that the constructor of the source is a member of.
private Type typeOfStruct(Reading)(ref Reading reading) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const outer = elaboration.instance(reading.source.instance).outer;
    return elaboration.instance(outer).result.type;
}


// The field that the expression at `node`, which is `a` or `this.a`, names, or
// none.
private FieldIndex fieldOfThis(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.withs: subjectFor;

    const kind = reading.node(node).kind;
    if (kind == Node.Kind.slot || kind == Node.Kind.name) {
        const meaning = meaningOf(*reading.elaboration, reading.source, node);
        if (!meaning.isField)
            return FieldIndex.init;
        const own = typeOfStruct(reading).unqualified;
        const subject = subjectFor(
            reading,
            node,
            (in Type type) => type.unqualified == own,
        );
        return subject.isNull ? meaning.field : FieldIndex.init;
    }
    if (kind != Node.Kind.dot)
        return FieldIndex.init;
    const parts = reading.parts!DotParts(node);
    if (!isThis(reading, parts.base))
        return FieldIndex.init;
    const meaning = memberOf(
        *reading.elaboration,
        typeOfStruct(reading),
        reading.source.identifierAt(parts.name),
        reading.source,
        node,
    );
    return meaning.isField ? meaning.field : FieldIndex.init;
}


// Whether the expression at `node` is the `this` of the function itself.
package bool isThis(Reading)(ref Reading reading, in NodeIndex node) {
    const item = reading.node(node);
    const slot = reading.elaboration
        .templateOf(reading.source.instance).thisSlot;
    return item.kind == Node.Kind.slot && !slot.isNone
        && item.slotUse == SlotUse(/*depth*/ 0, slot);
}


// The constructors of the struct when the callee at `node` is `this` in one,
// as in `this(a, b);`, or no meaning. That call gives each field a value.
package Meaning constructorOfThis(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: memberOf;

    // Most callees have another kind of node.
    const isOfThis = reading.node(node).kind == Node.Kind.slot
        && reading.isOfConstructor && isThis(reading, node);
    if (!isOfThis)
        return Meaning.unset;
    if (reading.numBranches != 0 || reading.hasLabel
            || reading.isConditional
            || !reading.fieldsSet.isEmpty)
        reading.notImplemented(
            node,
            "a call of a constructor after a part of another one",
        );
    reading.fieldsSet.addEach;
    return memberOf(
        *reading.elaboration,
        typeOfStruct(reading),
        Identifiers.WellKnown.__ctor_,
        reading.source,
        node,
    );
}


// Stops at the constructor at `node` if a field has a type with no initial
// value and the body does not surely give the field one.
package void checkFieldsSet(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.aggregates: canBeAbsent, demandFields;
    import snakebite.frontends.rules.contexts: hasContext;

    if (reading.isInvalid || !reading.isOfConstructor)
        return;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    uint number;
    foreach (index; demandFields(*elaboration, typeOfStruct(reading)).indices) {
        const field = number++;
        const type = elaboration.field(index).type;
        const needsValue = hasContext(reading, type)
            || !canBeAbsent(*elaboration, typeOfStruct(reading), index);
        const isSet = field < FieldsSet.maxNumFields
            && reading.fieldsSet.hasAll(field);
        if (needsValue && !isSet)
            reading.notImplemented(
                node,
                "a constructor that can leave a field with no value",
            );
    }
}
