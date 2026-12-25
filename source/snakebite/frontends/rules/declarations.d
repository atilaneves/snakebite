module snakebite.frontends.rules.declarations;


private:


import snakebite.frontends.rules.compiletime: meaningOf, truthOf;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, Symbol;
import snakebite.frontends.syntax.numbers:
    DeclarationIndex, MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    AliasParts, EnumConstantParts, Node, StaticForeachParts, StaticIfParts,
    TemplateParts;


// What the declaration `index` of the module of `scope_` declares.
package Meaning moduleDeclaration(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in DeclarationIndex index,
) {
    import snakebite.frontends.rules.aggregates: aggregateType;
    import snakebite.frontends.rules.enums: enumType;

    elaboration.demandDeclaration(scope_.module_, index);
    const node = scope_.declaration(index).node;
    const item = scope_.node(node);
    if (item.declaresMember)
        return declared(elaboration, scope_, node);
    if (item.kind == Node.Kind.enumType)
        return enumType(elaboration, scope_, node);
    if (item.kind == Node.Kind.aggregate)
        return aggregateType(elaboration, scope_, node);
    if (item.kind == Node.Kind.missing)
        elaboration.stopAt(scope_, node);
    scope_.notImplemented(node, "this declaration of a module");
}


// The meaning of the alias, the constant or the template at `node`.
private Meaning declared(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const kind = scope_.node(node).kind;
    if (kind == Node.Kind.template_) {
        const record = scope_.parts!TemplateParts(node).record;
        const template_ = scope_.node(record).template_;
        return elaboration.ofSymbol(
            Symbol(scope_.module_, template_, scope_.instance),
        );
    }
    if (kind == Node.Kind.alias_) {
        const value = scope_.parts!AliasParts(node).value;
        return meaningOf(elaboration, scope_, value);
    }
    const parts = scope_.parts!EnumConstantParts(node);
    return constantMeaning(elaboration, scope_, parts.type, parts.value);
}


// The value at `valueNode` of a constant with the type at `typeNode`, which
// can be absent.
package Meaning constantMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex typeNode,
    in NodeIndex valueNode,
) {
    import snakebite.frontends.rules.checking: convertedMeaning;
    import snakebite.frontends.rules.compiletime:
        oneMeaningOf, Reads, typeAt;

    if (scope_.isAbsent(typeNode)) {
        const value = oneMeaningOf(
            elaboration,
            scope_,
            valueNode,
            Reads.whatDecides,
        );
        return value.isValue ? value : Meaning.invalid;
    }
    const type = typeAt(elaboration, scope_, typeNode);
    if (type.isNull)
        return Meaning.invalid;
    const value = oneMeaningOf(elaboration, scope_, valueNode);
    return convertedMeaning(elaboration, scope_, value, type.get, valueNode);
}


// Reads the declarations in the compound node `body_` for the instance of
// `scope_`, in the order of the text. The result says whether they are valid.
package bool declare(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex body_,
) {
    return declare(elaboration, scope_, body_, IsConditional.no);
}


// Whether an instance can be without the declaration.
package enum IsConditional : bool {
    no,
    yes,
}


private bool declare(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex body_,
    in IsConditional isConditional,
) {
    foreach (node; scope_.children(body_))
        if (!declareOne(elaboration, scope_, node, isConditional))
            return false;
    return true;
}


// Reads the declaration at `node` for the instance of `scope_`. The result says
// whether it is valid.
package bool declareOne(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in IsConditional isConditional = IsConditional.no,
) {
    import snakebite.failure.report: internalFailure;

    const item = scope_.node(node);
    if (item.declaresMember) {
        if (elaboration.meaningIn(scope_, item.memberSlot) == Meaning.unset)
            return declareName(elaboration, scope_, node).isValid;
        // The first template has the next ones as its overloads. For another
        // name, a use before this declaration asked for its meaning, or it is
        // a second declaration of the name, which is an error.
        return item.kind == Node.Kind.template_ || !isConditional;
    }
    if (item.kind == Node.Kind.aliasAssign) {
        const meaning =
            meaningOf(elaboration, scope_, scope_.firstChild(node));
        elaboration.bind(scope_, item.memberSlot, meaning);
        return meaning.isValid;
    }
    if (item.kind == Node.Kind.staticIf) {
        const parts = scope_.parts!StaticIfParts(node);
        const truth = truthOf(elaboration, scope_, parts.condition);
        if (truth.isNull)
            return false;
        const chosen = truth.get ? parts.body_ : parts.else_;
        return scope_.isAbsent(chosen)
            || declare(elaboration, scope_, chosen, IsConditional.yes);
    }
    if (item.kind == Node.Kind.staticForeach)
        return declareEach(elaboration, scope_, node);
    if (item.kind == Node.Kind.staticAssert) {
        const truth = truthOf(elaboration, scope_, scope_.firstChild(node));
        return !truth.isNull && truth.get;
    }
    if (item.kind == Node.Kind.missing)
        elaboration.stopAt(scope_, node);
    internalFailure("this node is not a declaration of a template");
}


// Gives the slot of the declaration at `node` its meaning.
private Meaning declareName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.names: boundMeaning;

    const item = scope_.node(node);
    elaboration.bind(scope_, item.memberSlot, Meaning.inProgress);
    const meaning = item.kind == Node.Kind.importedName
        ? boundMeaning(
            elaboration,
            scope_,
            scope_.declaration(item.importedDeclaration),
        )
        : declared(elaboration, scope_, node);
    elaboration.bind(scope_, item.memberSlot, meaning);
    return meaning;
}


// The meaning of the member of the instance of `scope_` with the slot `slot`,
// which nothing asked for yet, or `Meaning.unset` when the instance may not
// have it.
package Meaning demandMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in MemberSlot slot,
) {
    const node = memberAt(elaboration, scope_, slot);
    return node.isNone
        ? Meaning.unset
        : declareName(elaboration, scope_, node);
}


// Whether each instance with the block of `scope_` has a declaration for
// `slot`.
package bool hasMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in MemberSlot slot,
) {
    return !memberAt(elaboration, scope_, slot).isNone;
}


// The declaration for `slot` that is not in a `static if`, or none.
private NodeIndex memberAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in MemberSlot slot,
) {
    const template_ = elaboration.instance(scope_.instance).template_;
    const body_ = scope_.bodyOf(template_);
    if (body_.isNone)
        return NodeIndex.init;
    foreach (node; scope_.children(body_)) {
        const item = scope_.node(node);
        if (item.declaresMember && item.memberSlot == slot)
            return node;
    }
    return NodeIndex.init;
}


// Reads the declarations of a `static foreach` for each element.
private bool declareEach(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: ofSize;

    const parts = scope_.parts!StaticForeachParts(node);
    const sequence = meaningOf(elaboration, scope_, parts.sequence);
    if (!sequence.isValid)
        return false;
    if (!scope_.isAbsent(parts.end))
        scope_.notImplemented(
            parts.end,
            "a `static foreach` over a range of numbers",
        );
    if (!sequence.isSequence)
        scope_.notImplemented(
            node,
            "a `static foreach` over something that is not a sequence",
        );

    const form = scope_.node(parts.form).foreachUse;
    const slot = scope_.node(node).memberSlot;
    const indexSlot = MemberSlot(slot.value + 1);
    const length = elaboration.itemsOf(sequence).length;
    foreach (step; 0 .. length) {
        const index = form.isReverse ? length - 1 - step : step;
        const element = elaboration.itemsOf(sequence)[index];
        elaboration.bind(scope_, slot, element);
        if (form.hasIndex)
            elaboration.bind(scope_, indexSlot, ofSize(elaboration, index));
        if (!declare(elaboration, scope_, parts.body_, IsConditional.yes))
            return false;
    }
    return true;
}
