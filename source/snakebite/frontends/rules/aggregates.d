module snakebite.frontends.rules.aggregates;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.layouts: Layout;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.members: Members, membersOf;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, NodeIndex, Number;
import snakebite.frontends.syntax.representation:
    AggregateParts, FieldParts, Node, TypeKeyword;


// The place of a field in `Elaboration.fields`. The fields of an aggregate
// follow each other there.
package alias FieldIndex = Number!"field";


// A field of a struct or of a union.
package struct Field {
    package Type type;
    package IdentifierNumber name;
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

    // `inProgress` and `invalid` mean here that a value of the aggregate is
    // in itself, in the first case perhaps.
    package State state;
    package State layoutState;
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
    const scope_ = elaboration.scopeOf(declaration.module_);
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
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.syntax.representation: BasicType;

    if (elaboration.aggregateOf(type).state != Aggregate.State.unread)
        return elaboration.aggregateOf(type).state;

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
    const firstHeld = elaboration.numHeld;
    scope(exit) elaboration.releaseFrom(firstHeld);
    foreach (member; members.nodes.save) {
        const typeNode = scope_.parts!FieldParts(member).type;
        const fieldType = typeAt(elaboration, scope_, typeNode);
        if (fieldType.isNull || fieldType.get.isAny(BasicType.void_))
            return ended(Aggregate.State.invalid, member);
        elaboration.hold(Meaning(fieldType.get));
    }

    const first = elaboration.fields.next;
    // Not `auto`, which is `const` here: it goes from each member to the next.
    uint each = firstHeld;
    foreach (member; members.nodes) {
        const fieldType = elaboration.heldFrom(each)[0].type;
        const parts = scope_.parts!FieldParts(member);
        const Field field = {
            type: fieldType,
            name: scope_.identifierAt(parts.name),
            initializer: parts.initializer,
        };
        elaboration.fields.put(field);
        ++each;
    }
    // `auto`: it gets the fields.
    auto aggregate = &elaboration.aggregateOf(type);
    aggregate.first = first;
    aggregate.numFields = elaboration.fields.next.value - first.value;
    return aggregate.state = Aggregate.State.known;
}


// Stops when the field at `member` uses the name of a field: a field hides
// what the module gives that name to, and it is no type and no constant.
private void checkNames(in Members members, in NodeIndex member) @safe {
    const scope_ = members.scope_;
    foreach (item; scope_.tree(member)) {
        if (item.kind != Node.Kind.name)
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
        if (elaboration.fields[index].name == name)
            return index;
    return FieldIndex.init;
}


// Whether the declaration of the aggregate `type` is valid.
package bool isValidAggregate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.layouts: measure;

    if (readFields(elaboration, type) == Aggregate.State.invalid)
        return false;
    foreach (index; demandFields(elaboration, type).indices)
        if (!initialOf(elaboration, type, index).isValid
                || !hasNewName(elaboration, type, index))
            return false;
    return measure(elaboration, type) != Aggregate.State.invalid;
}


// Whether no field before `index` has its name.
private bool hasNewName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in FieldIndex index,
) {
    const name = elaboration.fields[index].name;
    return fieldNamed(elaboration, type, name) == index;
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

    const field = elaboration.fields[index];
    const scope_ =
        elaboration.scopeOf(elaboration.declaredType(type).module_);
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
