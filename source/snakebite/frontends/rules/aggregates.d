module snakebite.frontends.rules.aggregates;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.declarations: MemberDeclaration;
import snakebite.frontends.rules.layouts: Layout;
import snakebite.frontends.rules.meanings:
    FieldIndex, FunctionIndex, InstanceIndex, Meaning;
import snakebite.frontends.rules.properties: namesOfNoMember;
import snakebite.frontends.rules.typetable:
    hasMembers, isAggregate, isClassOrInterface, Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, MemberSlot, ModuleIndex, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    aggregateAs, AggregateParts, BasicType, FieldParts, Node, StaticIfParts;
import snakebite.frontends.syntax.restored: setUntilEnd;
import std.typecons: Nullable;


// A field of a struct or of a union.
package struct Field {
    package Type type;
    package IdentifierNumber name;
    // The struct or the union that has it.
    package Type owner;
    // Its declaration.
    package NodeIndex node;
    // The value that the declaration gives it, which can be absent.
    package NodeIndex initializer;
    package Meaning initial = Meaning.unset;
    // Known when the layout of the aggregate is.
    package ulong offset;
}


// What the rules know of a struct or of a union.
package struct Aggregate {
    private enum ConditionState : ubyte {
        inProgress,
        invalid,
        taken,
        left,
    }

    private enum IdentityAssign : ubyte {
        unread,
        inProgress,
        none,
        found,
    }

    package enum State : ubyte {
        unread,
        // Something reads the types of the fields.
        inProgress,
        // `Elaboration.fields` has the fields.
        known,
        // A field has no valid type.
        invalid,
        // It has a member that this frontend does not have. Of a class,
        // `Elaboration.fields` has the fields before that member.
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

    // What a question can need of the structs that a value has values of: see
    // `completeness`.
    package enum Need : ubyte {
        // Their fields, with the values of an enum that is the type of one.
        fields,
        // Also their other declarations.
        declarations,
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
    // The function whose frame a value has the address of, its context, or
    // none. The address is a field too, with no name, after those that the
    // source declares.
    package InstanceIndex contextFunction;
    // Whether a value has a context, its own or one of a field.
    package bool hasContext;
    // Whether the end of a value runs a function, its own or one of a field.
    package bool hasDestructor;
    // Whether a copy of a value does.
    package bool hasPostblit;
    package FieldIndex first;
    // How many the source declares.
    package uint numFields;
    // The instance of the scope of its members, or none when it has only
    // fields.
    package InstanceIndex members;
    // What the rules know of the declarations that are no fields.
    package State declaredState;
    // The declarations that the first pass has added to the member scope.
    package MemberDeclaration[MemberSlot] memberDeclarations;
    private ConditionState[NodeIndex] _conditions;
    // The number of its declarations that the rules are reading: see
    // `completeness`.
    package int numDeclaring;
    // What the rules know of the structs that a value has values of.
    package State[Need.max + 1] partStates;
    // The last search through the fields that came here: see `completeness`.
    package uint lastWalk;
    package Layout layout;
    // Whether something asked for the bodies of its functions.
    package bool areBodiesDemanded;
    // The member that is the cause of `invalid` or of `missing`.
    package NodeIndex cause;
    private IdentityAssign _identityAssignState;
    private FunctionIndex _identityAssign;

    package bool has(in FieldIndex field) const @safe @nogc nothrow pure {
        return field.value >= first.value
            && field.value - first.value < numFields;
    }

    // Whether a value has nothing in it.
    package bool isEmpty() const @safe @nogc nothrow pure {
        return numFields == 0 && contextFunction.isNone;
    }

    // All that a value has: the fields that the source declares, and then its
    // context.
    package auto indices() const @safe @nogc nothrow pure {
        return firstOnes(numFields + !contextFunction.isNone);
    }

    // The fields that the source declares: `nonHiddenFields` of dmd.
    package auto declared() const @safe @nogc nothrow pure {
        return firstOnes(numFields);
    }

    package FieldIndex context() const @safe @nogc nothrow pure
    in (!contextFunction.isNone)
    {
        return FieldIndex(first.value + numFields);
    }

    private auto firstOnes(in uint count) const @safe @nogc nothrow pure {
        import std.algorithm.iteration: map;
        import std.range: iota;

        return iota(first.value, first.value + count)
            .map!(index => FieldIndex(index));
    }
}


// The type that the declaration of a type with members at `node` makes. The
// members get an instance of their scope, if they have one.
package Meaning aggregateType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.instances: Instance;
    import snakebite.frontends.rules.nesting: originAround;

    const parts = scope_.parts!AggregateParts(node);
    const kind = scope_.node(parts.keyword).typeKeyword
        .aggregateAs!(TypeTable.Kind);
    const declaration = elaboration.addDeclaredType(scope_, node);
    const type = elaboration.declared(kind, declaration);
    if (kind.isClassOrInterface)
        elaboration.makeClass(type);
    if (scope_.isAbsent(parts.record))
        return Meaning(type);
    const template_ = scope_.node(parts.record).template_;
    const Instance members = {
        module_: scope_.module_,
        template_: template_,
        outer: scope_.instance,
        result: Meaning(type),
    };
    const numSlots = scope_.template_(template_).numSlots;
    const origin = originAround(elaboration, scope_.instance);
    elaboration.aggregateOf(type).members =
        elaboration.addInstance(members, numSlots, origin);
    return Meaning(type);
}


// The type whose members have the scope of `instance`, or null
// when it is not such a scope.
package Nullable!Type aggregateOfMembers(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    return !instance.isNone && elaboration.templateOf(instance).hasMembers
        ? Nullable!Type(elaboration.instance(instance).result.type)
        : Nullable!Type.init;
}


// The struct or the union `type`, whose fields are known. Stops at a member
// that this frontend does not have.
package ref const(Aggregate) demandFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    if (readFields(elaboration, type) != Aggregate.State.known)
        stopAtFields(elaboration, type);
    return elaboration.aggregateOf(type);
}


// Stops at the cause why nobody knows the fields of the aggregate `type`.
private void stopAtFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.failure.report: internalFailure;

    const aggregate = elaboration.aggregateOf(type);
    const declaration = elaboration.declaredType(type);
    const scope_ = elaboration.scopeOfDeclared(type);
    final switch (aggregate.state) with (Aggregate.State) {
        case inProgress:
            scope_.notImplemented(
                declaration.node,
                "a field whose type depends on the fields",
            );
        case invalid:
            scope_.notImplemented(aggregate.cause, "the type of this field");
        case missing:
            elaboration.stopAt(scope_, aggregate.cause);
        case unread, known:
            internalFailure("the fields are not a cause to stop");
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

    // The fields are no part of the operand that asks for them.
    const outerIsInOperand = elaboration.isInOperand.setUntilEnd(false);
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
    import snakebite.frontends.rules.classes: readBase;
    import snakebite.frontends.rules.mixins: hasWaitingMixin;

    const atDeclaration = elaboration.analyseAt(type);
    const scope_ = elaboration.scopeOfMembers(type);

    Aggregate.State ended(in Aggregate.State state, in NodeIndex cause) {
        elaboration.aggregateOf(type).cause = cause;
        return elaboration.aggregateOf(type).state = state;
    }

    const body_ = bodyOfMembers(elaboration, type);
    const hasScope = !elaboration.aggregateOf(type).members.isNone;
    if (elaboration.kindOf(type).isClassOrInterface
            && readBase(elaboration, type) != Aggregate.State.known)
        return ended(Aggregate.State.invalid, body_);
    uint capacity;
    const missingMember = fieldCapacity(scope_, body_, capacity);
    const missing = hasScope ? missingMember : NodeIndex.init;
    // The fields of a class before a missing member have their places without
    // it: no value has the fields in it.
    if (!missing.isNone && !elaboration.kindOf(type).isClassOrInterface)
        return ended(Aggregate.State.missing, missing);
    if (hasScope) {
        elaboration.aggregateOf(type).contextFunction =
            contextFunctionOf(elaboration, type);
    }

    elaboration.aggregateOf(type).state = Aggregate.State.inProgress;
    const contextFunction = elaboration.aggregateOf(type).contextFunction;
    if (!contextFunction.isNone && missing.isNone)
        ++capacity;
    const first = elaboration.reserveFields(capacity);
    uint numFields;
    const invalid = eachField(elaboration, scope_, body_, (in NodeIndex member) {
        const parts = scope_.parts!FieldParts(member);
        const fieldType = typeAt(elaboration, scope_, parts.type);
        if (fieldType.isNull || fieldType.get.isAny(BasicType.void_))
            return false;
        const Field field = {
            type: fieldType.get,
            name: scope_.identifierAt(parts.name),
            owner: type.unqualified,
            node: member,
            initializer: parts.initializer,
        };
        const index = FieldIndex(first.value + numFields++);
        elaboration.setField(index, field);
        if (!hasScope)
            return true;
        const slot = scope_.node(member).memberSlot;
        // Another declaration of the name is an error: see `hasValidFields`.
        if (elaboration.meaningIn(scope_, slot) == Meaning.unset)
            elaboration.bind(scope_, slot, Meaning(index));
        return true;
    });
    if (!invalid.isNone && scope_.node(invalid).kind != Node.Kind.missing) {
        if (hasScope)
            foreach (value; first.value .. first.value + numFields) {
                const index = FieldIndex(value);
                const slot = scope_.node(elaboration.field(index).node)
                    .memberSlot;
                if (elaboration.meaningIn(scope_, slot) == Meaning(index))
                    elaboration.bind(scope_, slot, Meaning.unset);
            }
        elaboration.releaseUnusedFields(first, capacity, /*numFields*/ 0);
        return ended(Aggregate.State.invalid, invalid);
    }
    // `auto`: it gets the fields.
    auto aggregate = &elaboration.aggregateOf(type);
    aggregate.first = first;
    aggregate.numFields = numFields;
    if (!missing.isNone) {
        elaboration.releaseUnusedFields(first, capacity, numFields);
        return ended(Aggregate.State.missing, missing);
    }
    aggregate.state = Aggregate.State.known;
    if (!contextFunction.isNone) {
        const Field context = {
            type: elaboration.pointerTo(Type(BasicType.void_)),
            owner: type.unqualified,
            node: elaboration.declaredType(type).node,
        };
        elaboration.setField(FieldIndex(first.value + numFields++), context);
    }
    elaboration.releaseUnusedFields(first, capacity, numFields);
    // An imported type can be queried for its layout before its declarations
    // are checked. Check the mixins before relying on the direct fields alone.
    if (hasScope && !elaboration.isRoot(scope_.module_)
            && hasWaitingMixin(elaboration, scope_)
            && readDeclarations(elaboration, type) == Aggregate.State.invalid)
        return ended(Aggregate.State.invalid, body_);
    return Aggregate.State.known;
}


// The function around the struct `type` if D gives the values of the struct the
// address of its frame, or none: the struct has a function that is not `static`
// and is not `static` itself.
private InstanceIndex contextFunctionOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.mixins: outsideMixins;

    const scope_ = elaboration.scopeOfMembers(type);
    const outer = outsideMixins(
        elaboration,
        elaboration.instance(scope_.instance).outer,
    );
    if (elaboration.kindOf(type).isClassOrInterface) {
        checkNesting(elaboration, scope_, outer);
        return InstanceIndex.init;
    }
    if (outer.isNone || !elaboration.templateOf(outer).isFunction
            || elaboration.templateOf(scope_.instance).attributes.isStatic
            || elaboration.kindOf(type) == TypeTable.Kind.union_)
        return InstanceIndex.init;
    const body_ = bodyOfMembers(elaboration, type);
    return hasFunctionWithThis(elaboration, scope_, body_)
        ? outer
        : InstanceIndex.init;
}


// Stops when D gives the objects of the class whose members have the scope
// `scope_` a reference to what is around the class: the frame of the function
// or the object of the class that `outer` is. It does so for each class there
// that is not `static`.
private void checkNesting(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in InstanceIndex outer,
) {
    if (outer.isNone
            || elaboration.templateOf(scope_.instance).attributes.isStatic)
        return;
    const around = &elaboration.templateOf(outer);
    if (around.isFunction || around.hasClassMembers)
        scope_.notImplemented(
            scope_.bodyOf(elaboration.instance(scope_.instance).template_),
            "a class in a function or in a class that is not `static`",
        );
}


// Whether the declarations at `body_` of a struct have a function that is
// called on a value.
private bool hasFunctionWithThis(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex body_,
) {
    import snakebite.frontends.syntax.representation: TemplateParts;

    foreach (member; scope_.children(body_)) {
        const kind = scope_.node(member).kind;
        // What the condition says can depend on the fields.
        if (kind == Node.Kind.staticIf)
            foreach (node; scope_.tree(member))
                if (node.kind == Node.Kind.templateRecord
                        && !scope_.template_(node.template_).thisSlot.isNone)
                    scope_.notImplemented(
                        member,
                        "a function in a `static if` of a struct in a function",
                    );
        if (kind != Node.Kind.template_)
            continue;
        const record = scope_.parts!TemplateParts(member).record;
        if (!scope_.template_(scope_.node(record).template_).thisSlot.isNone)
            return true;
    }
    return false;
}


private NodeIndex bodyOfMembers(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const node = elaboration.declaredType(type).node;
    return elaboration.scopeOfDeclared(type).parts!AggregateParts(node).members;
}


// Counts the fields before the conditions are known. Only one branch of a
// `static if` can contribute fields. Returns the first missing member, if any.
private imported!"snakebite.frontends.syntax.numbers".NodeIndex fieldCapacity(
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex body_,
    ref uint numFields,
) @safe @nogc nothrow pure {
    import std.algorithm.comparison: max;

    NodeIndex missing;
    foreach (member; scope_.children(body_)) {
        const kind = scope_.node(member).kind;
        if (kind == Node.Kind.field)
            ++numFields;
        if (kind == Node.Kind.missing && missing.isNone)
            missing = member;
        if (kind != Node.Kind.staticIf)
            continue;
        const parts = scope_.parts!StaticIfParts(member);
        uint largestBranch;
        foreach (branch; [parts.body_, parts.else_]) {
            if (scope_.isAbsent(branch))
                continue;
            uint branchFields;
            const branchMissing = fieldCapacity(scope_, branch, branchFields);
            largestBranch = max(largestBranch, branchFields);
            if (missing.isNone)
                missing = branchMissing;
        }
        numFields += largestBranch;
    }
    return missing;
}


// Calls `visit` with each field in the node `body_` that the aggregate of
// `scope_` has, up to a member that this frontend does not have. Returns that
// one, or the one for which `visit` gives false or that is not valid, or none.
private NodeIndex eachField(Lookup, Visit)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex body_,
    scope Visit visit,
) {
    return eachActiveMember(elaboration, scope_, body_, (in NodeIndex member) {
        const kind = scope_.node(member).kind;
        if (kind == Node.Kind.staticForeach)
            scope_.notImplemented(member, "a `static foreach` in a type");
        return kind != Node.Kind.missing
            && (kind != Node.Kind.field || visit(member));
    });
}


// Calls `visit` in source order on the members of the branches that D takes.
// Returns the member that has an invalid condition or for which `visit` gives
// false, or none.
private NodeIndex eachActiveMember(Lookup, Visit)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex body_,
    scope Visit visit,
) {
    foreach (member; scope_.children(body_)) {
        if (scope_.node(member).kind != Node.Kind.staticIf) {
            if (!visit(member))
                return member;
            continue;
        }
        const parts = scope_.parts!StaticIfParts(member);
        const truth = memberCondition(elaboration, scope_, member);
        if (truth.isNull)
            return member;
        const branch = truth.get ? parts.body_ : parts.else_;
        const failed = scope_.isAbsent(branch)
            ? NodeIndex.init
            : eachActiveMember(elaboration, scope_, branch, visit);
        if (!failed.isNone)
            return failed;
    }
    return NodeIndex.init;
}


// Reading field types and reading other declarations use the same branch
// decision. A second lookup can see a different protection level.
package imported!"std.typecons".Nullable!bool memberCondition(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: staticCondition;
    import snakebite.frontends.rules.elaboration: orderOfAnalysis;
    import std.typecons: nullable;

    const condition = scope_.parts!StaticIfParts(node).condition;
    const type = aggregateOfMembers(elaboration, scope_.instance);
    if (type.isNull)
        return staticCondition(elaboration, scope_, condition);
    alias State = Aggregate.ConditionState;
    const known = node in elaboration.aggregateOf(type.get)._conditions;
    if (known !is null)
        final switch (*known) with (State) {
            case inProgress: scope_.notImplemented(node, orderOfAnalysis);
            case invalid: return typeof(return).init;
            case taken: return nullable(true);
            case left: return nullable(false);
        }
    elaboration.aggregateOf(type.get)._conditions[node] = State.inProgress;
    const truth = staticCondition(elaboration, scope_, condition);
    const state = truth.isNull ? State.invalid : truth.get ? State.taken : State.left;
    elaboration.aggregateOf(type.get)._conditions[node] = state;
    return truth;
}


// Whether the aggregate `type` itself declares a function with the name `name`.
package bool declares(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in IdentifierNumber name,
) {
    import snakebite.frontends.rules.declarations: hasMember;
    import snakebite.frontends.rules.elaboration: orderOfAnalysis;

    const members = elaboration.aggregateOf(type).members;
    if (members.isNone)
        return false;
    const own = elaboration.scopeOf(members);
    const template_ = elaboration.instance(members).template_;
    const slot = own.slotOf(template_, name);
    if (slot.isNone)
        return false;
    if (hasMember(elaboration, own, slot))
        return true;
    // A `static if` has the declaration, and its condition decides.
    const node = elaboration.declaredType(type).node;
    const isDeclared =
        ownMemberOf(elaboration, type, name, own, node) != Meaning.unset;
    const isKnown = isDeclared || elaboration.aggregateOf(type).declaredState
        != Aggregate.State.inProgress;
    if (!isKnown)
        own.notImplemented(node, orderOfAnalysis);
    return isDeclared;
}


// Whether the aggregate `type` has a constructor that copies or moves a value.
// dmd takes none that is a template (`visit(CtorDeclaration)` in
// `dsymbolsem.d`).
package bool hasCopyOrMoveConstructor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    if (!declares(elaboration, type, Identifiers.WellKnown.__ctor_))
        return false;
    const scope_ = elaboration.scopeOfMembers(type);
    foreach (template_; constructors(elaboration, type))
        if (isCopyOrMoveConstructor(elaboration, scope_, template_, type))
            return true;
    return false;
}


// Whether D copies or moves a value of the aggregate `type` with its
// constructor `template_`, which is in the instance `scope_`: a call can give
// it one argument only, such a value. It copies one from a `ref` parameter.
private bool isCopyOrMoveConstructor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TemplateIndex template_,
    in Type type,
) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.functions: declareThis;
    import snakebite.frontends.rules.instances: Instance;
    import snakebite.frontends.rules.nesting: originAround;
    import snakebite.frontends.syntax.representation:
        ParameterParts, Template;
    import std.range: dropOne, take;

    const record = scope_.template_(template_);
    if (record.form != Template.Form.function_ || record.numCalledWith == 0)
        return false;
    const first = record.calledWith;
    foreach (second; scope_.calledWith(template_).dropOne.take(1))
        if (scope_.isAbsent(scope_.parts!ParameterParts(second).default_))
            return false;
    // The text of the type can use what the constructor has around it.
    const Instance made = {
        module_: scope_.module_,
        template_: template_,
        outer: scope_.instance,
    };
    const origin = originAround(elaboration, scope_.instance);
    const instance = elaboration.addInstance(made, record.numSlots, origin);
    const inner = elaboration.scopeOf(instance);
    // The text can also have `typeof(this)`.
    const truncated = elaboration.startLocals;
    declareThis(elaboration, inner, record.thisSlot);
    const taken = typeAt(
        elaboration,
        inner,
        scope_.parts!ParameterParts(first).type,
    );
    // The rules refuse the constructor itself when its type is not valid.
    return !taken.isNull && taken.get.unqualified == type.unqualified;
}


// Whether D copies a value of `type` as bytes, and does nothing at its end: no
// struct or union in it says more, and none has a context.
package bool isPlain(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import std.algorithm.searching: all;

    const inner = elementOf(elaboration, type);
    if (!elaboration.kindOf(inner).isAggregate)
        return true;
    demandFields(elaboration, inner);
    const hasOwn = !elaboration.aggregateOf(inner).contextFunction.isNone
        || declares(elaboration, inner, Identifiers.WellKnown.__dtor_)
        || declares(elaboration, inner, Identifiers.WellKnown.__postblit_)
        || hasCopyOrMoveConstructor(elaboration, inner);
    return !hasOwn && elaboration.aggregateOf(inner).indices.all!(
        index => isPlain(elaboration, elaboration.field(index).type),
    );
}


// Whether D refuses a copy of a value of `type` because a postblit in it is
// `@disable`.
package bool hasDisabledPostblit(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import std.algorithm.searching: any;

    alias postblit = Identifiers.WellKnown.__postblit_;

    const inner = elementOf(elaboration, type);
    if (!elaboration.kindOf(inner).isAggregate)
        return false;
    demandFields(elaboration, inner);
    if (declares(elaboration, inner, postblit)) {
        const scope_ = elaboration.scopeOfMembers(inner);
        const node = elaboration.declaredType(inner).node;
        const meaning = memberOf(elaboration, inner, postblit, scope_, node);
        const template_ = elaboration.symbolOf(meaning).template_;
        if (scope_.template_(template_).attributes.isDisabled)
            return true;
    }
    return elaboration.aggregateOf(inner).indices.any!(
        index => hasDisabledPostblit(
            elaboration,
            elaboration.field(index).type,
        ),
    );
}


// The type of the values of `type` that are no array and no member of an enum
// (`Type.baseElemOf`).
private Type elementOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.layouts: innermost;

    // `auto`: the loop changes it.
    auto inner = innermost(elaboration.types, type);
    while (elaboration.kindOf(inner) == TypeTable.Kind.enum_)
        inner = innermost(elaboration.types, elaboration.nextOf(inner));
    return inner;
}


// The identity `opAssign` that the declaration of `type` provides, or none.
// Matches `hasIdentityOpAssign` in `clone.d` of dmd: resolves `opAssign` with
// an rvalue of `type`, then an lvalue, and checks that the first explicit
// parameter has the unqualified type `type`.
package FunctionIndex identityOpAssign(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.elaboration: CallArgument;
    import snakebite.frontends.rules.mixins: hasWaitingMixin;
    import snakebite.frontends.rules.value: Value;

    const plain = type.unqualified;
    const kind = elaboration.kindOf(plain);
    if (!kind.hasMembers)
        return FunctionIndex.init;
    final switch (elaboration.aggregateOf(plain)._identityAssignState)
        with (Aggregate.IdentityAssign)
    {
        case found:
            return elaboration.aggregateOf(plain)._identityAssign;
        case none, inProgress:
            return FunctionIndex.init;
        case unread:
            break;
    }
    elaboration.aggregateOf(plain)._identityAssignState =
        Aggregate.IdentityAssign.inProgress;

    FunctionIndex finish(in FunctionIndex found) {
        // `auto`: it stores the cached result.
        auto aggregate = &elaboration.aggregateOf(plain);
        aggregate._identityAssign = found;
        aggregate._identityAssignState = found.isNone
            ? Aggregate.IdentityAssign.none
            : Aggregate.IdentityAssign.found;
        return found;
    }

    if (elaboration.aggregateOf(plain).members.isNone
            && !kind.isClassOrInterface)
        return finish(FunctionIndex.init);
    const node = elaboration.declaredType(plain).node;
    const own = elaboration.aggregateOf(plain).members.isNone
        ? elaboration.scopeOfDeclared(plain)
        : elaboration.scopeOfMembers(plain);
    if (kind.isAggregate
            && !declares(elaboration, plain, Identifiers.WellKnown.opAssign_)
            && !elaboration.hasMixins
            && !hasWaitingMixin(elaboration, own))
        return finish(FunctionIndex.init);
    const member =
        memberOf(elaboration, plain, Identifiers.WellKnown.opAssign_, own, node);
    if (!member.isSymbol && !member.isFunction)
        return finish(FunctionIndex.init);

    FunctionIndex resolveWith(in Value argument) {
        const receiver = Value.ofStorage(/*place*/ 0, plain);
        const CallArgument callArgument = {
            value: argument,
            node: node,
            isUnique: !argument.hasAddress,
        };
        const resolved = resolveMemberCall(
            elaboration,
            own,
            node,
            member,
            CallArgument(receiver, node),
            callArgument,
        );
        if (!resolved.isFunction)
            return FunctionIndex.init;
        return matchesIdentity(elaboration, resolved.function_, plain, argument)
            ? resolved.function_
            : FunctionIndex.init;
    }

    // Try rvalue first, then lvalue, matching `hasIdentityOpAssign` in dmd.
    const found = resolveWith(Value.ofNew(/*place*/ 0, plain));
    const result = found.isNone
        ? resolveWith(Value.ofStorage(/*place*/ 0, plain))
        : found;
    return finish(result);
}


// Resolves `member` with `receiver` and one `argument`, returning the chosen
// function meaning or invalid.
package Meaning resolveMemberCall(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning member,
    in imported!"snakebite.frontends.rules.elaboration".CallArgument receiver,
    in imported!"snakebite.frontends.rules.elaboration".CallArgument argument,
) {
    import snakebite.frontends.rules.overloads: HasReceiver;
    import snakebite.frontends.rules.requests: calledMeaning;

    if (member.isFunction)
        return member;
    const firstCalled = elaboration.callArguments.length;
    scope truncated = elaboration.startCallArguments;
    scope held = elaboration.startHolding;
    elaboration.addCallArgument(receiver);
    elaboration.addCallArgument(argument);
    return calledMeaning(
        elaboration,
        scope_,
        node,
        member,
        held.first,
        firstCalled,
        HasReceiver.yes,
    );
}


// Whether `candidate` can be called with a receiver of `plain` and `argument`,
// and its first explicit parameter has the unqualified type `plain`.
private bool matchesIdentity(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex candidate,
    in Type plain,
    in imported!"snakebite.frontends.rules.value".Value argument,
) {
    import snakebite.frontends.rules.calls: matchOf;
    import snakebite.frontends.rules.typeconversions: Match;
    import std.range: dropOne, empty, front;

    const function_ = elaboration.functionAt(candidate);
    if (function_.hasThis) {
        const thisParam = elaboration.thisParameterOf(function_);
        const thisMatch = matchOf(
            elaboration,
            plain,
            thisParam.type,
            thisParam.isRef,
        );
        if (thisMatch.isNull || thisMatch.get == Match.none)
            return false;
    }
    const explicitParameters =
        elaboration.parametersOf(function_)[function_.hasThis .. $];
    if (explicitParameters.empty)
        return false;
    const param = explicitParameters.front;
    if (param.type.unqualified != plain)
        return false;
    if (param.isRef && !argument.hasAddress)
        return false;
    // In `hasIdentityOpAssign`, dmd tests a unique rvalue (`NullExp`), which
    // implicitly converts to any qualifier of `plain` by value.
    const isUniqueByValue = !param.isRef && !argument.hasAddress;
    if (!isUniqueByValue) {
        const paramMatch = matchOf(elaboration, plain, param.type, param.isRef);
        if (paramMatch.isNull || paramMatch.get == Match.none)
            return false;
    }
    const functionScope = elaboration.scopeOf(function_.instance);
    foreach (extra; explicitParameters.dropOne)
        if (functionScope.isAbsent(extra.default_))
            return false;
    return true;
}


// Whether `type` declares an identity `opAssign`.
package bool hasIdentityOpAssign(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    return !identityOpAssign(elaboration, type).isNone;
}


// Whether the declaration of `index` has `@disable`.
package bool isDisabledFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    const instance = elaboration.functionAt(index).instance;
    return elaboration.templateOf(instance).attributes.isDisabled;
}


// Whether `user` can access the function `index` according to its visibility.
package bool isVisibleFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex user,
    in FunctionIndex index,
) {
    import snakebite.frontends.syntax.representation: Visibility;

    const instance = elaboration.functionAt(index).instance;
    const from = elaboration.instance(instance).module_;
    if (user == from)
        return true;
    const visibility = elaboration.templateOf(instance).attributes.visibility;
    final switch (visibility.kind) with (Visibility.Kind) {
        case public_:
            return true;
        case private_, protected_:
            return false;
        case package_:
            return elaboration.isInPackageOf(user, from);
        case namedPackage:
            return elaboration.isInPackageOf(
                user,
                from,
                visibility.numNameParts,
            );
    }
}


// Whether `type` has a `@disable` identity `opAssign`, directly or through a
// field (`buildOpAssign` in `clone.d` of dmd).
package bool hasDisabledOpAssign(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const plain = type.unqualified;
    const kind = elaboration.kindOf(plain);
    if (!kind.isAggregate)
        return false;
    const own = identityOpAssign(elaboration, plain);
    if (!own.isNone)
        return isDisabledFunction(elaboration, own);
    if (kind == TypeTable.Kind.union_)
        return false;
    return anyStructField!hasDisabledOpAssign(elaboration, plain);
}


// Whether D generates `opAssign` for `type` because of a field that has an
// identity `opAssign` (not a union, and not when `type` defines its own).
package bool hasFieldOpAssign(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const plain = type.unqualified;
    if (elaboration.kindOf(plain) != TypeTable.Kind.struct_
            || hasIdentityOpAssign(elaboration, plain))
        return false;
    return anyStructField!hasAnyOpAssign(elaboration, plain);
}


private bool anyStructField(alias predicate, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type plain,
) {
    import std.algorithm.searching: any;

    return demandFields(elaboration, plain).declared.any!((in FieldIndex i) {
        const inner = elementOf(elaboration, elaboration.field(i).type);
        return elaboration.kindOf(inner) == TypeTable.Kind.struct_
            && predicate(elaboration, inner);
    });
}


private bool hasAnyOpAssign(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    return hasIdentityOpAssign(elaboration, type)
        || hasFieldOpAssign(elaboration, type);
}


// Stops when `name` is one that D can give a member of the aggregate `type`,
// either when the source declares none (`!isDeclared`) or when D adds a
// generated identity `opAssign` overload alongside a user non-identity one.
// The expression at `node` uses it.
package void checkGenerated(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in IdentifierNumber name,
    in Scope scope_,
    in NodeIndex node,
    in bool isDeclared = false,
) {
    const plain = type.unqualified;
    if (isDeclared) {
        const hasGeneratedOpAssign =
            name == Identifiers.WellKnown.opAssign_
            && elaboration.kindOf(plain) == TypeTable.Kind.struct_
            && !hasIdentityOpAssign(elaboration, plain)
            && (!isPlain(elaboration, plain)
                || hasFieldOpAssign(elaboration, plain));
        if (hasGeneratedOpAssign)
            scope_.notImplemented(node, "a member that D makes for a struct");
        return;
    }
    const canBeGenerated =
        Identifiers.isOperator(name) || elaboration.isReserved(name);
    if (canBeGenerated
            && (!isPlain(elaboration, plain)
                || hasFieldOpAssign(elaboration, plain)))
        scope_.notImplemented(node, "a member that D makes for a struct");
}


// The names of the members of the aggregate `type`, as D has them in
// `__traits(allMembers)`. Holds each one time.
package void holdNames(Lookup, NameMeaning)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    scope NameMeaning nameMeaning,
) {
    if (!isPlain(elaboration, type) || hasFieldOpAssign(elaboration, type))
        scope_.notImplemented(node, "the members that D makes for a struct");
    if (elaboration.aggregateOf(type).members.isNone) {
        foreach (index; elaboration.aggregateOf(type).declared)
            elaboration.hold(nameMeaning(elaboration.field(index).name));
        return;
    }
    import snakebite.frontends.rules.mixins: hasWaitingMixin;

    const own = elaboration.scopeOfMembers(type);
    if (hasWaitingMixin(elaboration, own)
            && readDeclarations(elaboration, type) == Aggregate.State.invalid)
        scope_.notImplemented(node, "the names in an invalid type");
    bool[IdentifierNumber] held;
    if (!holdMemberNames(
        elaboration,
        own,
        bodyOfMembers(elaboration, type),
        held,
        nameMeaning,
    ))
        scope_.notImplemented(node, "the names in a `static if`");
}


// Holds each name from the taken declarations in the order that D sees it.
private bool holdMemberNames(Lookup, NameMeaning)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex body_,
    ref bool[IdentifierNumber] held,
    scope NameMeaning nameMeaning,
) {
    import snakebite.frontends.syntax.declarations: aliasThisIdentifier;

    const template_ = elaboration.instance(scope_.instance).template_;
    return eachActiveMember(elaboration, scope_, body_, (in NodeIndex member) {
        const item = scope_.node(member);
        if (item.kind == Node.Kind.templateMixin) {
            const meaning = elaboration.meaningIn(scope_, item.memberSlot);
            if (!meaning.isContainer)
                return false;
            const inner = elaboration.scopeOf(meaning.instance);
            return holdMemberNames(
                elaboration,
                inner,
                inner.bodyOf(elaboration.instance(meaning.instance).template_),
                held,
                nameMeaning,
            );
        }
        if (isMember(scope_, member)) {
            const identifier =
                scope_.nameAt(template_, item.memberSlot).identifier;
            if (identifier != aliasThisIdentifier && identifier !in held) {
                held[identifier] = true;
                elaboration.hold(nameMeaning(identifier));
            }
        }
        return true;
    }).isNone;
}


// Whether the node at `node` declares a member that has a name in the program.
// dmd does not count a unit test, whose name it makes, or a name that an import
// binds (`pushIdentsDg` in `traits.d`).
private bool isMember(in Scope scope_, in NodeIndex node) @safe {
    import snakebite.frontends.rules.declarations: templateOf;
    import snakebite.start.data: StartRole;

    const item = scope_.node(node);
    if (!item.declaresMember || item.kind == Node.Kind.importedName)
        return false;
    if (item.kind != Node.Kind.template_)
        return true;
    const role = scope_.template_(templateOf(scope_, node)).startRole;
    return role.isNull || role.get != StartRole.unitTest;
}


// The constructors of the aggregate `type` that its source declares.
package imported!"snakebite.frontends.rules.elaboration".Overloads
constructors(Lookup)(ref Elaboration!Lookup elaboration, in Type type) {
    import snakebite.frontends.rules.elaboration: Overloads;
    import snakebite.frontends.syntax.identifiers: Identifiers;

    if (!declares(elaboration, type, Identifiers.WellKnown.__ctor_))
        return Overloads.init;
    const meaning = memberOf(
        elaboration,
        type,
        Identifiers.WellKnown.__ctor_,
        elaboration.scopeOfMembers(type),
        elaboration.declaredType(type).node,
    );
    return elaboration.overloadsOf(elaboration.symbolOf(meaning));
}


// Whether D can make a value of `type` that the text gives no value.
package bool hasDefault(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.layouts: innermost;
    import std.algorithm.searching: all;

    const inner = innermost(elaboration.types, type);
    if (!elaboration.kindOf(inner).isAggregate)
        return true;
    const scope_ = elaboration.scopeOfMembers(inner);
    foreach (template_; constructors(elaboration, inner)) {
        const record = scope_.template_(template_);
        if (record.numCalledWith == 0 && record.attributes.isDisabled)
            return false;
    }
    return demandFields(elaboration, inner).declared
        .all!(index => canBeAbsent(elaboration, inner, index));
}


// Whether the text can give the field `index` of the aggregate `type` no value.
package bool canBeAbsent(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in FieldIndex index,
) {
    const field = elaboration.field(index);
    return !elaboration.scopeOfMembers(type).isAbsent(field.initializer)
        || hasDefault(elaboration, field.type);
}


// Whether D refuses a constructor of the aggregate `type` that gives the field
// `index` no value. For a class, this includes a `const` field that would keep
// the initial value of its type.
package bool needsConstructor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in FieldIndex index,
) {
    const field = elaboration.field(index);
    const isLeftFixed = elaboration.kindOf(type).isClassOrInterface
        && field.type.isFixed
        && elaboration.scopeOfMembers(type).isAbsent(field.initializer);
    return isLeftFixed || !canBeAbsent(elaboration, type, index);
}


// What the member `name` of the aggregate `type` means, or `Meaning.unset` when
// it has none. `scope_` and `node` are those of the use.
package Meaning memberOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in IdentifierNumber name,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.classes: baseOf;

    const own = ownMemberOf(elaboration, type, name, scope_, node);
    if (own != Meaning.unset || !elaboration.kindOf(type).isClassOrInterface)
        return own;
    if (Identifiers.isMadeInObject(name))
        scope_.notImplemented(node, "a member that dmd makes in each object");
    const base = baseOf(elaboration, type);
    if (base.isNull)
        return own;
    const inherited = memberOf(elaboration, base.get, name, scope_, node);
    if (inherited != Meaning.unset && Identifiers.isOfLifetime(name))
        scope_.notImplemented(
            node,
            "the constructor or destructor of a base class as a member",
        );
    if (inherited != Meaning.unset)
        checkVisibleFrom(elaboration, type, name, scope_, node);
    return inherited;
}

// The member slot for the anonymous `alias this` declaration, or none.
package MemberSlot aliasThisSlot(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.syntax.declarations: aliasThisIdentifier;

    if (!elaboration.kindOf(type).hasMembers
            || elaboration.aggregateOf(type).members.isNone)
        return MemberSlot.init;
    const own = elaboration.scopeOfMembers(type);
    const record = elaboration.instance(own.instance).template_;
    return own.slotOf(record, aliasThisIdentifier);
}

// The field named by the aggregate's active alias, or none.
package FieldIndex aliasThisField(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.declarations: demandMember;

    const slot = aliasThisSlot(elaboration, type);
    if (slot.isNone)
        return FieldIndex.init;
    const own = elaboration.scopeOfMembers(type);
    demandFields(elaboration, type);
    const known = elaboration.meaningIn(own, slot);
    const target = known == Meaning.unset
        ? demandMember(elaboration, own, slot)
        : known;
    return target.isField ? target.field : FieldIndex.init;
}


// The fields that reach a member through `alias this`, in order. The type
// gives the qualifiers of the member's receiver after forwarding.
package struct ForwardedMember {
    package Meaning meaning = Meaning.unset;
    package const(FieldIndex)[] fields;
    package Type receiverType;
}

// Member lookup can dereference a pointer and use an alias of a base class.
package enum AliasUse : bool { conversion, member }


// Calls `visit` with each aliased field's type and the fields that reach it,
// until the visitor says to stop or the path returns to a field it visited.
package void eachAliasThisField(Lookup, Visit)(
    ref Elaboration!Lookup elaboration,
    Type type,
    in AliasUse use,
    scope Visit visit,
) {
    import std.algorithm.searching: canFind;

    FieldIndex[] fields;
    type = aliasReceiverType(elaboration, type, use);
    while (true) {
        const field = use == AliasUse.member
            ? memberAliasField(elaboration, type)
            : aliasThisField(elaboration, type);
        if (field.isNone || fields.canFind(field))
            return;
        fields ~= field;
        const target = elaboration.qualified(
            elaboration.field(field).type, type.qualifiers,
        );
        type = aliasReceiverType(elaboration, target, use);
        if (!visit(type, fields))
            return;
    }
}


private Type aliasReceiverType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in AliasUse use,
) {
    const isIndirect = use == AliasUse.member
        && elaboration.kindOf(type) == TypeTable.Kind.pointer;
    return isIndirect ? elaboration.nextOf(type) : type;
}


private FieldIndex memberAliasField(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.classes: firstOfClasses;

    FieldIndex field;
    elaboration.firstOfClasses!((in Type each) {
        field = aliasThisField(elaboration, each);
        return !field.isNone;
    })(type);
    return field;
}


// Looks for the member `name` through field aliases after ordinary lookup
// did not find it. A rule needs the fields as well as the meaning to pass
// the same receiver as an explicit access to the alias target.
package ForwardedMember forwardedMemberOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in IdentifierNumber name,
    in Scope scope_,
    in NodeIndex node,
) {
    ForwardedMember result;
    eachAliasThisField(
        elaboration,
        type,
        AliasUse.member,
        (in Type receiver, in FieldIndex[] fields) {
            if (!elaboration.kindOf(receiver).hasMembers)
                return false;
            const meaning = memberOf(elaboration, receiver, name, scope_, node);
            if (meaning == Meaning.unset)
                return true;
            result = ForwardedMember(meaning, fields, receiver);
            return false;
        },
    );
    return result;
}


// Checks that the class `type` sees the member `name` of a base class. dmd
// looks for it from the module of the class too, and not only from the one of
// the use: a class of another module hides a private member of its base.
private void checkVisibleFrom(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in IdentifierNumber name,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.classes: baseOf;

    const module_ = elaboration.declaredType(type).module_;
    // `auto`: it goes to each base class.
    auto each = baseOf(elaboration, type);
    for (; !each.isNull; each = baseOf(elaboration, each.get)) {
        const isSame = elaboration.declaredType(each.get).module_ == module_;
        // With no scope there is no visibility either.
        if (elaboration.aggregateOf(each.get).members.isNone)
            continue;
        const own = elaboration.scopeOfMembers(each.get);
        const template_ = elaboration.instance(own.instance).template_;
        const slot = own.slotOf(template_, name);
        if (slot.isNone)
            continue;
        if (!isSame && isHidden(elaboration, own, slot))
            scope_.notImplemented(
                node,
                "a member that is not public, of a class of another module",
            );
        return;
    }
}


// As `memberOf`, for what the declaration of `type` itself has.
package Meaning ownMemberOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in IdentifierNumber name,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.declarations: demandMember;
    import snakebite.frontends.rules.mixins: hasWaitingMixin, memberOf;
    import snakebite.frontends.syntax.declarations: aliasThisIdentifier;
    import std.algorithm.searching: any;
    import std.conv: text;

    if (name == aliasThisIdentifier)
        return Meaning.unset;
    const hasScope = !elaboration.aggregateOf(type).members.isNone;
    const state = readFields(elaboration, type);
    // Only a scope knows the names of the members before the types of the
    // fields.
    const isMissing = state == Aggregate.State.missing
        && !isKnownField(elaboration, type, name);
    // The cause is in a source that the user did not write.
    if (isMissing && elaboration.kindOf(type).isClassOrInterface
            && elaboration.declaredType(type).module_ != scope_.module_)
        scope_.notImplemented(node, text(
            "the member `",
            elaboration.spellingOf(name),
            "` of a class with a member that this frontend does not have",
        ));
    if (isMissing || (!hasScope && state != Aggregate.State.known))
        stopAtFields(elaboration, type);
    // With no scope there is no visibility either.
    if (!hasScope) {
        const field = fieldNamed(elaboration, type, name);
        return field.isNone ? Meaning.unset : Meaning(field);
    }
    const own = elaboration.scopeOfMembers(type);
    const template_ = elaboration.instance(own.instance).template_;
    const slot = own.slotOf(template_, name);
    if (slot.isNone) {
        if (hasWaitingMixin(elaboration, own)
                && readDeclarations(elaboration, type) == Aggregate.State.invalid)
            return Meaning.invalid;
        if (!elaboration.hasMixins)
            return Meaning.unset;
        const mixed = memberOf(elaboration, own.instance, name);
        if (mixed != Meaning.unset && scope_.module_ != own.module_)
            scope_.notImplemented(node, "a mixed member of another module");
        return mixed;
    }
    const isMixin = own.nameAt(template_, slot).isMixin;
    if (isMixin) {
        if (scope_.module_ != own.module_)
            scope_.notImplemented(node, "a mixed member of another module");
        if (elaboration.meaningIn(own, slot) == Meaning.unset
                && readDeclarations(elaboration, type) == Aggregate.State.invalid)
            return Meaning.invalid;
    }
    // A first use of an imported aggregate can otherwise read a member's
    // initializer before the pass that decides which members exist.
    if (!elaboration.isRoot(own.module_)
            && elaboration.aggregateOf(type).declaredState == Aggregate.State.unread
            && own.children(bodyOfMembers(elaboration, type))
                .any!(member => own.node(member).kind == Node.Kind.staticIf)
            && readDeclarations(elaboration, type) == Aggregate.State.invalid)
        return Meaning.invalid;
    const known = elaboration.meaningIn(own, slot);
    const meaning = known == Meaning.unset
        ? demandMember(elaboration, own, slot)
        : known;
    if (meaning.isField && !isFieldAdded(elaboration, own, meaning.field))
        return Meaning.unset;
    if (meaning == Meaning.inProgress)
        scope_.notImplemented(
            node,
            "a member that depends on the order of analysis",
        );
    const isOfOther =
        scope_.module_ != own.module_ && meaning != Meaning.unset;
    if (isOfOther && isHidden(elaboration, own, slot))
        scope_.notImplemented(node, "a private member of another module");
    return meaning;
}


// A field already has its type, but a static if adds the field's name only
// after it selects a branch. This also applies to a qualified use of the name.
package bool isFieldAdded(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.rules.meanings".FieldIndex index,
) @safe {
    const field = elaboration.field(index);
    if (field.owner != elaboration.instance(scope_.instance).result.type)
        return true;
    const aggregate = &elaboration.aggregateOf(field.owner);
    return aggregate.declaredState != Aggregate.State.inProgress
        || (scope_.node(field.node).memberSlot in aggregate.memberDeclarations) !is null;
}


// Whether another module can have no access to the member of `own` at `slot`,
// which has a meaning. One such function of an overload set is enough: the
// rules choose from the set with no knowledge of the visibility.
private bool isHidden(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope own,
    in MemberSlot slot,
) {
    import snakebite.frontends.rules.declarations: memberAt;
    import snakebite.frontends.syntax.representation: Visibility;
    import std.algorithm.searching: any;

    const declaration = memberAt(elaboration, own, slot);
    if (declaration.isNone)
        return true;
    const item = own.node(declaration);
    if (!item.declaresMember || item.isPrivate)
        return true;
    const meaning = elaboration.meaningIn(own, slot);
    return meaning.isSymbol
        && elaboration.overloadsOf(elaboration.symbolOf(meaning)).any!(
            each => own.template_(each).attributes.visibility
                != Visibility.public_,
        );
}


// Whether `name` is that of a field of `type`, a class with a missing member,
// that comes before that member.
private bool isKnownField(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in IdentifierNumber name,
) {
    return elaboration.kindOf(type).isClassOrInterface
        && !fieldNamed(elaboration, type, name).isNone;
}


// The first field of the aggregate `type` with the name `name`, or none.
private FieldIndex fieldNamed(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in IdentifierNumber name,
) {
    foreach (index; elaboration.aggregateOf(type).declared)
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


// The fields that the declaration of the type with members `type` has, for the
// node `node`.
package Meaning fieldsOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.completeness: demandComplete;

    // dmd has the context as a field here.
    if (!demandFields(elaboration, type).contextFunction.isNone)
        scope_.notImplemented(
            node,
            "`.tupleof` of a struct with a function in a function",
        );
    demandComplete(elaboration, scope_, node, type);
    scope held = elaboration.startHolding;
    foreach (index; demandFields(elaboration, type).declared)
        elaboration.hold(Meaning(index, type.qualifiers));
    return elaboration.ofSequence(elaboration.heldFrom(held.first));
}


// Whether the declaration of the aggregate `type` is valid.
package bool isValidAggregate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.classes: isValidClass;
    import snakebite.frontends.rules.definitions: isDefinedElsewhere;
    import snakebite.frontends.rules.layouts: measure;
    import snakebite.frontends.rules.nesting: nestingAfterBlock;

    // dmd checked the module of a class that another object has.
    const members = elaboration.aggregateOf(type).members;
    const isObject = elaboration.kindOf(type).isClassOrInterface;
    if (isObject && isDefinedElsewhere(elaboration, members))
        return true;
    if (readFields(elaboration, type) == Aggregate.State.invalid
            || !hasValidFields(elaboration, type))
        return false;
    {
        // If nothing asked for the size, dmd reads the values of the fields
        // after the declarations of the instance that has the aggregate.
        const outer = elaboration.nesting
            .setUntilEnd(nestingAfterBlock(elaboration.nesting));
        if (!hasValidInitials(elaboration, type)
                || measure(elaboration, type) == Aggregate.LayoutState.endless)
            return false;
    }
    if (readDeclarations(elaboration, type) == Aggregate.State.invalid
            || hasForbiddenName(elaboration, type))
        return false;
    const isValid = !elaboration.kindOf(type).isClassOrInterface
        || isValidClass(elaboration, type);
    return isValid && demandBodies(elaboration, type);
}


// Whether a member of the aggregate `type` that is no field has a name that D
// permits for no member.
private bool hasForbiddenName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.declarations: memberAt;

    if (elaboration.aggregateOf(type).members.isNone)
        return false;
    const scope_ = elaboration.scopeOfMembers(type);
    const template_ = elaboration.instance(scope_.instance).template_;
    const numParameters = scope_.template_(template_).numParameters;
    foreach (name; namesOfNoMember) {
        const slot = scope_.slotOf(template_, name);
        // A parameter of the template is no member.
        if (slot.isNone || slot.value < numParameters)
            continue;
        // One in a `static if` has a meaning when the condition is true.
        const isDeclared = !memberAt(elaboration, scope_, slot).isNone
            || elaboration.meaningIn(scope_, slot) != Meaning.unset;
        if (isDeclared)
            return true;
    }
    return false;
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


// Stops at `node`, which needs the initial value of `type`, when the rules are
// reading a value that is a part of it. D refuses that as a circular
// reference, but not at each place.
package void checkInitial(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.completeness: demandComplete;
    import snakebite.frontends.rules.layouts: innermost;

    demandComplete(elaboration, scope_, node, type);
    if (!elaboration.isReadingInitials)
        return;
    const inner = innermost(elaboration.types, type);
    const isCircular = elaboration.kindOf(inner).isAggregate
        && elaboration.aggregateOf(inner).initials
            == Aggregate.Initials.inProgress;
    if (isCircular)
        scope_.notImplemented(
            node,
            "the initial value of a struct in the value of its own field",
        );
}


private bool readInitials(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.completeness: startDeclaration;
    import snakebite.frontends.rules.nesting: countSizesIn;

    const members = elaboration.aggregateOf(type).members;
    scope declaration = startDeclaration(elaboration, members);
    const outerIsReading = elaboration.isReadingInitials.setUntilEnd(true);
    // What asks for the aggregate changes nothing in them.
    const outerIsInTypeof = elaboration.isInTypeof.setUntilEnd(false);
    const outerSequence =
        elaboration.indexedSequence.setUntilEnd(Meaning.unset);
    foreach (index; elaboration.aggregateOf(type).declared) {
        countSizesIn(elaboration, elaboration.field(index).type);
        if (!initialOf(elaboration, type, index).isValid)
            return false;
    }
    return true;
}


// Reads the declarations of the aggregate `type` that are no fields if nothing
// did before.
package Aggregate.State readDeclarations(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.completeness: startDeclaration;
    import snakebite.frontends.rules.declarations: declare, readDeferredConstants;

    if (elaboration.aggregateOf(type).members.isNone)
        return Aggregate.State.known;
    if (elaboration.aggregateOf(type).declaredState != Aggregate.State.unread)
        return elaboration.aggregateOf(type).declaredState;
    const atDeclaration = elaboration.analyseAt(type);
    elaboration.aggregateOf(type).declaredState = Aggregate.State.inProgress;
    const members = elaboration.aggregateOf(type).members;
    const outerIsInOperand = elaboration.isInOperand.setUntilEnd(false);
    const scope_ = elaboration.scopeOfMembers(type);
    {
        scope declaration = startDeclaration(elaboration, members);
        const open = elaboration.openBlock(scope_);
        if (!declare(elaboration, scope_, bodyOfMembers(elaboration, type)))
            return elaboration.aggregateOf(type).declaredState = Aggregate.State.invalid;
    }
    elaboration.aggregateOf(type).declaredState = Aggregate.State.known;
    if (!readDeferredConstants(elaboration, scope_, type))
        elaboration.aggregateOf(type).declaredState = Aggregate.State.invalid;
    return elaboration.aggregateOf(type).declaredState;
}


// Asks for the body of each function of the aggregate `type`, but those of its
// templates. D checks them after what asks, and at once in a test. False when
// one is known not to be valid.
private bool demandBodies(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    if (elaboration.aggregateOf(type).areBodiesDemanded
            || elaboration.aggregateOf(type).members.isNone)
        return true;
    elaboration.aggregateOf(type).areBodiesDemanded = true;
    return demandBodiesIn(
        elaboration,
        elaboration.scopeOfMembers(type),
        bodyOfMembers(elaboration, type),
    );
}


private bool demandBodiesIn(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex body_,
) {
    import snakebite.frontends.rules.requests: demandPlain;

    return eachFunction(
        elaboration,
        scope_,
        body_,
        (in Meaning symbol, in TemplateIndex template_) =>
            demandMember(elaboration, scope_, symbol, template_),
    );
}


// Asks for the body of `template_`, a function of the struct with the members
// of `scope_`, which `symbol` can mean. False when it is not valid.
private bool demandMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning symbol,
    in TemplateIndex template_,
) {
    import snakebite.frontends.rules.attributes: checkAttributes;
    import snakebite.frontends.rules.requests: demandPlain;

    const function_ = demandPlain(elaboration, scope_, symbol, template_);
    if (!function_.isValid)
        return false;
    const record = scope_.template_(template_);
    if (record.startRole.isNull)
        return true;
    if (!isInModule(elaboration, scope_))
        scope_.notImplemented(
            record.calledWith,
            "this function in a struct of a template or of a function",
        );
    checkAttributes(elaboration, scope_, record);
    elaboration.addStart(
        scope_.module_,
        record.startRole.get,
        function_.function_,
        scope_.positionOf(record.calledWith),
        /*isInStruct*/ true,
    );
    return true;
}


// Reads the types and the default arguments of the functions of the aggregate
// `type`, whose declarations are known, but not of its templates.
package void readSignatures(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.completeness: startDeclaration;
    import snakebite.frontends.rules.requests: plainFunction;

    const members = elaboration.aggregateOf(type).members;
    if (members.isNone)
        return;
    scope declaration = startDeclaration(elaboration, members);
    const outerIsInOperand = elaboration.isInOperand.setUntilEnd(false);
    const scope_ = elaboration.scopeOfMembers(type);
    eachFunction(
        elaboration,
        scope_,
        bodyOfMembers(elaboration, type),
        (in Meaning symbol, in TemplateIndex template_) {
            const node = scope_.template_(template_).calledWith;
            const set = elaboration.symbolOf(symbol);
            plainFunction(elaboration, scope_, node, set, template_);
            return true;
        },
    );
}


// Calls `visit` with each function of the class `type` that is no template, and
// with the symbol of its name, as long as the result is true. Returns the last
// result.
package bool eachFunctionOf(Lookup, Visit)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    scope Visit visit,
) {
    return eachFunction(
        elaboration,
        elaboration.scopeOfMembers(type),
        bodyOfMembers(elaboration, type),
        visit,
    );
}


// As above, for the functions in the node `body_`.
private bool eachFunction(Lookup, Visit)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex body_,
    scope Visit visit,
) {
    import snakebite.frontends.rules.declarations: templateOf;
    import snakebite.frontends.syntax.representation: Template;

    return eachActiveMember(elaboration, scope_, body_, (in NodeIndex member) {
        const item = scope_.node(member);
        if (item.kind != Node.Kind.template_)
            return true;
        const template_ = templateOf(scope_, member);
        return scope_.template_(template_).form != Template.Form.function_
            || visit(elaboration.meaningIn(scope_, item.memberSlot), template_);
    }).isNone;
}


// Whether the struct with the members of `scope_` is one of a module, or in one
// that is, and not in a template or a function.
private bool isInModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex instance = scope_.instance;
    while (!instance.isNone && elaboration.templateOf(instance).hasMembers)
        instance = elaboration.instance(instance).outer;
    return instance.isNone;
}


// Whether the fields of `type` have types and names that D permits.
private bool hasValidFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.syntax.numbertable: NumberTable;
    import std.algorithm.searching: canFind;

    const scope_ = elaboration.scopeOfMembers(type);
    const hasScope = !elaboration.aggregateOf(type).members.isNone;
    NumberTable!(IdentifierNumber, FieldIndex) fieldOfName;
    foreach (index; demandFields(elaboration, type).declared) {
        const field = elaboration.field(index);
        const name = field.name;
        if (field.type.isAny(BasicType.void_)
                || elaboration.hasInout(field.type))
            return false;
        if (namesOfNoMember[].canFind(name))
            return false;
        // Such as `__ctor`.
        if (elaboration.isReserved(name))
            scope_.notImplemented(
                field.node,
                "a field with a name that D reserves",
            );
        // Nothing else that the aggregate declares can have the name.
        if (!hasScope) {
            if (!fieldOfName.find(name).isNone)
                return false;
            fieldOfName.add(name, index);
            continue;
        }
        const slot = scope_.node(field.node).memberSlot;
        const meaning = elaboration.meaningIn(scope_, slot);
        if (!meaning.isField || meaning.field != index)
            return false;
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
    import snakebite.frontends.rules.checking: convertedMeaningAt;
    import snakebite.frontends.rules.properties: initialValue;

    const field = elaboration.field(index);
    const scope_ = elaboration.scopeOfMembers(type);
    if (scope_.isAbsent(field.initializer))
        return initialValue(elaboration, field.type);
    if (field.initial != Meaning.unset)
        return field.initial;
    if (elaboration.kindOf(type) == TypeTable.Kind.union_)
        scope_.notImplemented(
            field.initializer,
            "a field of a union with a value",
        );
    // D reads it after the declarations around the type.
    const atDeclaration = elaboration.analyseAt(type);
    const later = elaboration.readLater;
    const value = convertedMeaningAt(
        elaboration,
        scope_,
        field.initializer,
        field.type,
        /*isFieldInitializer*/ true,
    );
    elaboration.setFieldInitial(index, value);
    return value;
}


// Whether a value of `type` has a field, or a part of one, that D permits no
// assignment to.
package bool hasFixedField(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.layouts: aggregateIn;

    const aggregate = aggregateIn(elaboration, type);
    return aggregate !is null && aggregate.hasFixedField;
}
