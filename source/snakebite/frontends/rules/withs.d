module snakebite.frontends.rules.withs;


// `with (a) body`: a name in the body is a member of `a` when `a` has such a
// member and the body does not declare the name before it.
private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.elaboration: Elaboration, Scope, With;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning;
import snakebite.frontends.rules.statements: Flow, flowSince, statement;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: Node, WithParts;
import std.typecons: Nullable;


package Flow withStatement(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.jumps: endBlock;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const parts = reading.parts!WithParts(node);
    const start = reading.mark;
    const firstLive = reading.numLives;
    const subject = subjectOf(reading, node, parts.subject);
    if (reading.isInvalid)
        return Flow.init;
    // `auto`: the body changes it.
    auto flow = flowSince(reading, start);
    const inWith = elaboration.startWith(subject);
    // The temporaries of the subject are in the scope of the statement.
    const visible = reading.visible;
    // dmd makes a variable of the subject.
    if (!subject.value.isNull)
        reading.addVariable(/*canCaseSkip*/ false);
    flow.follow(statement(reading, parts.body_));
    flow.endScope(reading, firstLive);
    endBlock(reading, visible);
    return flow;
}


// What the names in the body of the `with` at `node` can be members of.
private With subjectOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex subjectNode,
) {
    import snakebite.frontends.rules.entities:
        addressAs, behind, entityOf, valueOf;
    import snakebite.frontends.rules.functions: checkInout;
    import snakebite.frontends.rules.lifetimes:
        begin, beginExpression, construct, endExpression, StoredValue;
    import snakebite.frontends.rules.typetable: isAggregate;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // `auto`: a value adds itself.
    auto result = With(
        reading.source.instance,
        reading.node(node).memberSlot,
        Type.init,
    );
    beginExpression(reading);
    const entity = entityOf(reading, subjectNode);
    if (reading.isInvalid)
        return result;
    if (!entity.isValue && entity.meaning.isType) {
        result.type = entity.meaning.type;
        const kind = elaboration.kindOf(result.type);
        if (!kind.isAggregate && kind != TypeTable.Kind.enum_)
            reading.notImplemented(node, "`with` of a type that is no struct");
        return result;
    }
    if (!entity.isValue && (entity.meaning.isSymbol
            || entity.meaning.isSequence))
        reading.notImplemented(node, "`with` of a function or a sequence");
    const value = valueOf(reading, entity, subjectNode);
    if (reading.isInvalid)
        return result;
    const isPointer = elaboration.kindOf(value.type) == TypeTable.Kind.pointer;
    result.type = isPointer ? elaboration.nextOf(value.type) : value.type;
    if (!elaboration.kindOf(result.type).isAggregate)
        reading.notImplemented(node, "`with` of a value that is no struct");
    checkInout(reading, result.type, node);
    if (reading.isInvalid)
        return result;
    // The body can change what the text of the subject names, such as the
    // pointer in `with (*p)`: its address is found one time.
    if (isPointer || value.hasAddress) {
        const address = isPointer
            ? value
            : addressAs(reading, value, elaboration.pointerTo(value.type));
        const place = reading.reserveVariable(reading.factsOf(address.type));
        construct(reading, address, place, node);
        endExpression(reading, reading.firstTemporary, node);
        // `auto`: it gets the owner.
        auto holder = Value.ofStorage(place, address.type);
        holder.points = address.points;
        result.value = behind(reading, holder, node);
        return result;
    }
    // The other values become a variable that ends with the body.
    const place = value.isNew
        ? value.place
        : reading.reserveVariable(reading.factsOf(value.type));
    construct(reading, value, place, node);
    endExpression(reading, reading.firstTemporary, node);
    begin(reading, StoredValue(value.type, place, node));
    // `auto`: it gets what it has the address of.
    auto variable = Value.ofStorage(place, value.type);
    variable.points = value.points;
    result.value = variable;
    return result;
}


// What the expression at `node` means when it is the name of a member of the
// subject of a `with` around it, or `Meaning.unset`.
package Meaning memberOfWith(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    if (!elaboration.isInWith)
        return Meaning.unset;
    return scope_.node(node).isIdentifier
        ? memberOfSubject(elaboration, scope_, node)
        : Meaning.unset;
}


// As `memberOfWith`, for a name.
private Meaning memberOfSubject(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    // `auto`: `memberIn` changes the elaboration, so an index goes over it.
    auto index = elaboration.withs.length;
    while (index != 0) {
        const with_ = elaboration.withs[--index];
        if (!isAround(elaboration, with_, scope_, node))
            continue;
        const isOwn = with_.instance == scope_.instance;
        const isSlot = scope_.node(node).kind == Node.Kind.slot;
        const isOfFunction =
            isSlot && scope_.node(node).slotUse.depth == 0 && isOwn;
        if (isOfFunction
                && scope_.node(node).slotUse.slot.value
                    >= with_.firstSlot.value)
            return Meaning.unset;
        const member = memberIn(elaboration, with_, scope_, node);
        if (member == Meaning.unset)
            continue;
        // The members of an enum hide the declarations around it.
        if (!with_.enumValue.isNull)
            return member;
        if (!isOwn)
            scope_.notImplemented(
                node,
                "a member of the subject of a `with` in another function",
            );
        // The declaration can be one in the body.
        if (scope_.node(node).kind == Node.Kind.lateName)
            scope_.notImplemented(
                node,
                "a member with a name that a mixin in a `with` can declare",
            );
        if (isOfFunction) {
            // D refuses a member that has the name of a variable.
            const around =
                elaboration.meaningOfUse(scope_, scope_.node(node).slotUse);
            if (around.isLocal || around.isVariable)
                return Meaning.invalid;
            scope_.notImplemented(
                node,
                "a member with the name of a declaration around a `with`",
            );
        }
        return member;
    }
    return Meaning.unset;
}


// Whether `node` in `scope_` is in the function that has `with_`, or in the
// value of the member of the enum.
private bool isAround(Lookup)(
    ref Elaboration!Lookup elaboration,
    in With with_,
    in Scope scope_,
    in NodeIndex node,
) {
    if (!with_.enumValue.isNull) {
        const text = with_.enumValue.get;
        return scope_.module_ == text.module_
            && text.first.value <= node.value && node.value < text.end.value;
    }
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex instance = scope_.instance;
    while (!instance.isNone && instance != with_.instance)
        instance = elaboration.instance(instance).outer;
    return instance == with_.instance;
}


private Meaning memberIn(Lookup)(
    ref Elaboration!Lookup elaboration,
    in With with_,
    in Scope scope_,
    in NodeIndex node,
) {
    static import snakebite.frontends.rules.aggregates;
    static import snakebite.frontends.rules.enums;

    const name = scope_.identifierOf(scope_.node(node).name);
    return elaboration.kindOf(with_.type) == TypeTable.Kind.enum_
        ? snakebite.frontends.rules.enums
            .memberOf(elaboration, with_.type, name)
        : snakebite.frontends.rules.aggregates
            .memberOf(elaboration, with_.type, name, scope_, node);
}


// Whether the expression at `node` is the name of the static member `member` of
// the subject of a `with`, which is a value.
package bool isOfSubject(Reading)(
    ref Reading reading,
    in Meaning member,
    in NodeIndex node,
) {
    static import snakebite.frontends.rules.aggregates;
    import snakebite.frontends.rules.typetable: isAggregate;

    if (!reading.elaboration.isInWith)
        return false;
    const kind = reading.node(node).kind;
    if (kind != Node.Kind.slot && kind != Node.Kind.name)
        return false;
    const name = reading.source.identifierOf(reading.node(node).name);
    return !subjectFor(
        reading,
        node,
        (in Type type) => reading.elaboration.kindOf(type).isAggregate
            && snakebite.frontends.rules.aggregates.memberOf(
                *reading.elaboration,
                type,
                name,
                reading.source,
                node,
            ) == member,
    ).isNull;
}


// The subject of the innermost `with` that gives the name at `node` its
// meaning, or null. The name is one of a member of a struct, and `isOwner` says
// whether a type is that struct.
package Nullable!Value subjectFor(Reading, IsOwner)(
    ref Reading reading,
    in NodeIndex node,
    scope IsOwner isOwner,
) {
    if (!reading.node(node).isIdentifier)
        return Nullable!Value.init;
    // `auto`: the loop goes over it.
    auto index = reading.elaboration.withs.length;
    while (index != 0) {
        const with_ = reading.elaboration.withs[--index];
        if (with_.instance == reading.source.instance && isOwner(with_.type))
            return with_.value;
    }
    return Nullable!Value.init;
}
