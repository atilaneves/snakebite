module snakebite.frontends.rules.aggregates;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.layouts: Layout;
import snakebite.frontends.rules.meanings: FieldIndex, Meaning;
import snakebite.frontends.rules.members: Members, membersOf;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation:
    AggregateParts, BasicType, FieldParts, Node, TypeKeyword;
import snakebite.frontends.syntax.restored: setUntilEnd;


// A field of a struct or of a union.
package struct Field {
    package Type type;
    package IdentifierNumber name;
    // The struct or the union that has it.
    package Type owner;
    // The value that the declaration gives it, which can be absent.
    package NodeIndex initializer;
    // Known when the layout of the aggregate is.
    package ulong offset;
}


// What the rules know of a struct or of a union.
package struct Aggregate {
    package enum State : ubyte {
        unread,
        // Something reads the types of the fields.
        inProgress,
        // `Elaboration.fields` has the fields.
        known,
        // A field has no valid type.
        invalid,
        // It has a member that this frontend does not have.
        missing,
    }

    // What the rules know of the layout.
    package enum LayoutState : ubyte {
        unread,
        // Something measures the fields. A value of the aggregate that is one
        // of them, or in one, is in itself.
        inProgress,
        known,
        // A value of the aggregate is in itself, which D does not permit.
        endless,
    }

    // What the rules know of the values that the declaration gives the fields.
    package enum Initials : ubyte {
        unread,
        inProgress,
        valid,
        invalid,
    }

    package State state;
    package LayoutState layoutState;
    package Initials initials;
    // The most sizes that dmd can be reading for each other when it reads this
    // aggregate: see `countSize`.
    package uint numSizes;
    // Whether the rules for functions have a value of each field.
    package bool isOfFunctions;
    package bool canHoldAddress;
    // Whether D permits no assignment to a field, or to a part of one.
    package bool hasFixedField;
    package FieldIndex first;
    package uint numFields;
    package Layout layout;
    // The member that is the cause of `invalid` or of `missing`.
    package NodeIndex cause;

    package auto indices() const @safe @nogc nothrow pure {
        import std.algorithm.iteration: map;
        import std.range: iota;

        return iota(first.value, first.value + numFields)
            .map!(index => FieldIndex(index));
    }
}


// The type that the declaration of a struct or a union at `node` makes.
package Meaning aggregateType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const keyword = scope_.parts!AggregateParts(node).keyword;
    const kind = scope_.node(keyword).typeKeyword == TypeKeyword.union_
        ? TypeTable.Kind.union_
        : TypeTable.Kind.struct_;
    const declaration = elaboration.addDeclaredType(scope_, node);
    return Meaning(elaboration.declared(kind, declaration));
}


// The struct or the union `type`, whose fields are known. Stops at a member
// that this frontend does not have.
package Aggregate demandFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.failure.report: internalFailure;

    const state = readFields(elaboration, type);
    const aggregate = elaboration.aggregateOf(type);
    const declaration = elaboration.declaredType(type);
    const scope_ = elaboration.scopeOfDeclared(type);
    final switch (state) with (Aggregate.State) {
        case known:
            return aggregate;
        case inProgress:
            scope_.notImplemented(
                declaration.node,
                "a field whose type depends on the fields",
            );
        case invalid:
            scope_.notImplemented(aggregate.cause, "the type of this field");
        case missing:
            elaboration.stopAt(scope_, aggregate.cause);
        case unread:
            internalFailure("nothing read the fields");
            return Aggregate.init;
    }
}


// Reads the types of the fields of the aggregate `type` if nothing did before.
package Aggregate.State readFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    if (elaboration.aggregateOf(type).state != Aggregate.State.unread)
        return elaboration.aggregateOf(type).state;
    return readWithSizes!readTypes(elaboration, type);
}


// Gives the result of `read`, which reads a part of the aggregate `type`, and
// records the sizes that it asks for.
private auto readWithSizes(alias read, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import std.algorithm.comparison: max;

    const outer = elaboration.numSizes;
    elaboration.numSizes = 0;
    const result = read(elaboration, type);
    // `auto`: it gets the number.
    auto aggregate = &elaboration.aggregateOf(type);
    aggregate.numSizes = max(aggregate.numSizes, elaboration.numSizes);
    elaboration.numSizes = max(outer, elaboration.numSizes);
    return result;
}


private Aggregate.State readTypes(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.syntax.representation: BasicType;

    // `auto`: a loop goes over the nodes.
    auto members = membersOf!AggregateParts(elaboration, type);
    const scope_ = members.scope_;

    Aggregate.State ended(in Aggregate.State state, in NodeIndex cause) {
        elaboration.aggregateOf(type).cause = cause;
        return elaboration.aggregateOf(type).state = state;
    }

    foreach (member; members.nodes.save)
        if (scope_.node(member).kind != Node.Kind.field)
            return ended(Aggregate.State.missing, member);

    foreach (member; members.nodes.save)
        checkNames(members, member);

    elaboration.aggregateOf(type).state = Aggregate.State.inProgress;
    // The type of a field can ask for the fields of another aggregate, and
    // those of this one have to follow each other.
    scope held = elaboration.startHolding;
    foreach (member; members.nodes.save) {
        const typeNode = scope_.parts!FieldParts(member).type;
        const fieldType = typeAt(elaboration, scope_, typeNode);
        if (fieldType.isNull || fieldType.get.isAny(BasicType.void_))
            return ended(Aggregate.State.invalid, member);
        elaboration.hold(Meaning(fieldType.get));
    }

    const first = elaboration.nextField;
    // `auto`: it goes from each member to the next.
    auto each = held.first;
    foreach (member; members.nodes) {
        const fieldType = elaboration.heldFrom(each)[0].type;
        const parts = scope_.parts!FieldParts(member);
        const Field field = {
            type: fieldType,
            name: scope_.identifierAt(parts.name),
            owner: type.unqualified,
            initializer: parts.initializer,
        };
        elaboration.addField(field);
        ++each;
    }
    // `auto`: it gets the fields.
    auto aggregate = &elaboration.aggregateOf(type);
    aggregate.first = first;
    aggregate.numFields = elaboration.nextField.value - first.value;
    return aggregate.state = Aggregate.State.known;
}


// Stops when the field at `member` uses the name of a field: a field hides
// what the module gives that name to, and it is no type and no constant.
private void checkNames(in Members members, in NodeIndex member) @safe {
    const scope_ = members.scope_;
    foreach (item; scope_.tree(member)) {
        if (item.kind != Node.Kind.name && item.kind != Node.Kind.slot)
            continue;
        foreach (other; members.nodes.save) {
            const name = scope_.parts!FieldParts(other).name;
            if (scope_.identifierAt(name) == scope_.identifierOf(item.name))
                scope_.notImplemented(member, "a use of a field in a field");
        }
    }
}


// The field `name` of the aggregate `type`, or none.
package FieldIndex fieldNamed(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in IdentifierNumber name,
) {
    foreach (index; demandFields(elaboration, type).indices)
        if (elaboration.field(index).name == name)
            return index;
    return FieldIndex.init;
}


// The type of the field that `meaning` is.
package Type typeOfField(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    return elaboration.qualified(
        elaboration.field(meaning.field).type,
        meaning.fieldQualifiers,
    );
}


// The fields of the struct or the union `type`.
package Meaning fieldsOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    scope held = elaboration.startHolding;
    foreach (index; demandFields(elaboration, type).indices)
        elaboration.hold(Meaning(index, type.qualifiers));
    return elaboration.ofSequence(elaboration.heldFrom(held.first));
}


// Whether the declaration of the aggregate `type` is valid.
package bool isValidAggregate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.layouts: measure;
    import snakebite.frontends.rules.nesting: nestingAfterBlock;

    if (readFields(elaboration, type) == Aggregate.State.invalid
            || !hasValidFields(elaboration, type))
        return false;
    // If nothing asked for the size, dmd reads the values of the fields after
    // the declarations of the instance that has the aggregate.
    const outer = elaboration.nesting
        .setUntilEnd(nestingAfterBlock(elaboration.nesting));
    return hasValidInitials(elaboration, type)
        && measure(elaboration, type) != Aggregate.LayoutState.endless;
}


// Whether the values that the declaration of the aggregate `type`, whose
// fields are known, gives them are valid. True while the rules are reading
// them.
package bool hasValidInitials(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    if (elaboration.aggregateOf(type).initials == Aggregate.Initials.unread) {
        elaboration.aggregateOf(type).initials = Aggregate.Initials.inProgress;
        const areValid = readWithSizes!readInitials(elaboration, type);
        elaboration.aggregateOf(type).initials = areValid
            ? Aggregate.Initials.valid
            : Aggregate.Initials.invalid;
    }
    return elaboration.aggregateOf(type).initials
        != Aggregate.Initials.invalid;
}


private bool readInitials(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.nesting: countSizesIn;

    const outerIsReading = elaboration.isReadingInitials.setUntilEnd(true);
    // What asks for the aggregate changes nothing in them.
    const outerIsInTypeof = elaboration.isInTypeof.setUntilEnd(false);
    const outerSequence =
        elaboration.indexedSequence.setUntilEnd(Meaning.unset);
    foreach (index; elaboration.aggregateOf(type).indices) {
        countSizesIn(elaboration, elaboration.field(index).type);
        if (!initialOf(elaboration, type, index).isValid)
            return false;
    }
    return true;
}


// Whether the fields of `type` have types and names that D permits.
private bool hasValidFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.syntax.numbertable: NumberTable;

    const scope_ = elaboration.scopeOfDeclared(type);
    NumberTable!(IdentifierNumber, FieldIndex) fieldOfName;
    foreach (index; demandFields(elaboration, type).indices) {
        const field = elaboration.field(index);
        const name = field.name;
        if (field.type.isAny(BasicType.void_)
                || elaboration.hasInout(field.type))
            return false;
        with (Identifiers.WellKnown) {
            const isProperty =
                name == sizeof_ || name == alignof_ || name == mangleof_;
            if (isProperty || !fieldOfName.find(name).isNone)
                return false;
        }
        // Such as `__ctor`.
        if (elaboration.isReserved(name))
            scope_.notImplemented(
                elaboration.declaredType(type).node,
                "a field with a name that D reserves",
            );
        fieldOfName.add(name, index);
    }
    return true;
}


// The value that a field of the aggregate `type` starts with. It has the type
// of the field.
package Meaning initialOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in FieldIndex index,
) {
    import snakebite.frontends.rules.checking: convertedMeaning;
    import snakebite.frontends.rules.compiletime: oneMeaningOf;
    import snakebite.frontends.rules.properties: initialValue;

    const field = elaboration.field(index);
    const scope_ = elaboration.scopeOfDeclared(type);
    if (scope_.isAbsent(field.initializer))
        return initialValue(elaboration, field.type);
    if (elaboration.kindOf(type) == TypeTable.Kind.union_)
        scope_.notImplemented(
            field.initializer,
            "a field of a union with a value",
        );
    const value = oneMeaningOf(elaboration, scope_, field.initializer);
    return convertedMeaning(
        elaboration,
        scope_,
        value,
        field.type,
        field.initializer,
    );
}


// Whether a value of `type` has a field, or a part of one, that D permits no
// assignment to.
package bool hasFixedField(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.layouts: innermost, measure;

    const inner = innermost(elaboration.types, type);
    if (!elaboration.kindOf(inner).isAggregate)
        return false;
    demandFields(elaboration, inner);
    measure(elaboration, inner);
    return elaboration.aggregateOf(inner).hasFixedField;
}
