module snakebite.frontends.rules.declarations;


private:


import snakebite.frontends.rules.compiletime: meaningOf, truthOf;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, Symbol;
import snakebite.frontends.syntax.representation: Node;


// What the declaration of a module with the index `declaration` declares.
package Meaning moduleDeclaration(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint declaration,
) {
    import snakebite.frontends.rules.aggregates: aggregateType;
    import snakebite.frontends.rules.compiletime: stopAt;
    import enums = snakebite.frontends.rules.enums;

    elaboration.host.demandDeclaration(scope_.module_, declaration);
    const node = scope_.syntax.declarations[declaration].node;
    const item = scope_.node(node);
    switch (item.kind) with (Node.Kind) {
        case alias_, enumConstant, template_:
            return declared(elaboration, scope_, node);
        case enumType:
            return enums.enumType(elaboration, scope_, node);
        case aggregate:
            return aggregateType(elaboration, scope_, node);
        case missing:
            stopAt(elaboration, scope_, node);
        default:
            scope_.syntax.notImplemented(
                node, "a function in a compile-time expression");
    }
}


// The meaning of the alias, the constant or the template at `node`.
private Meaning declared(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    const item = scope_.node(node);
    if (item.kind == Node.Kind.template_)
        // The record comes after the name.
        return elaboration.meanings.ofSymbol(Symbol(scope_.module_,
            scope_.node(node + 2).operand, scope_.instance));
    if (item.kind == Node.Kind.alias_)
        return meaningOf(elaboration, scope_, node + 2);
    // The name comes after the type.
    const typeNode = node + 1;
    return constantMeaning(
        elaboration, scope_, typeNode, scope_.after(typeNode) + 1);
}


// The value at `valueNode` of a constant with the type at `typeNode`, which
// can be absent.
package Meaning constantMeaning(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint typeNode,
    in uint valueNode,
) {
    import snakebite.frontends.rules.checking: convertedMeaning;
    import snakebite.frontends.rules.compiletime: ofOne, Reads, typeAt;

    if (scope_.isAbsent(typeNode)) {
        const value = meaningOf(
            elaboration, scope_, valueNode, Reads.whatDecides)
            .ofOne(elaboration);
        return value.isValue ? value : Meaning.invalid;
    }
    const type = typeAt(elaboration, scope_, typeNode);
    if (type.isNull)
        return Meaning.invalid;
    const value =
        meaningOf(elaboration, scope_, valueNode).ofOne(elaboration);
    return convertedMeaning(
        elaboration, scope_, value, type.get, valueNode);
}


// Reads the declarations in the compound node `body_` for the instance of
// `scope_`, in the order of the text. The result says whether they are valid.
package bool declare(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint body_,
) {
    return declare(elaboration, scope_, body_, IsConditional.no);
}


// Whether an instance can be without the declaration.
private enum IsConditional : bool { no, yes }


private bool declare(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint body_,
    in IsConditional isConditional,
) {
    const end = scope_.after(body_);
    for (uint node = body_ + 1; node != end; node = scope_.after(node))
        if (!declareOne(elaboration, scope_, node, isConditional))
            return false;
    return true;
}


private bool declareOne(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
    in IsConditional isConditional,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.compiletime: stopAt;

    const item = scope_.node(node);
    switch (item.kind) with (Node.Kind) {
        case alias_, enumConstant, template_, importedName: {
            const known = elaboration.meaningIn(scope_, item.small);
            if (known == Meaning.unset)
                return declareName(elaboration, scope_, node).isValid;
            if (item.kind == template_)
                // The first one has the next ones as its overloads.
                return true;
            // A use before this declaration asked for its meaning. Another
            // declaration of the name is an error.
            return !isConditional;
        }
        case aliasAssign: {
            const meaning = meaningOf(elaboration, scope_, node + 1);
            elaboration.bind(scope_, item.small, meaning);
            return meaning.isValid;
        }
        case staticIf: {
            const truth = truthOf(elaboration, scope_, node + 1);
            if (truth.isNull)
                return false;
            const body_ = scope_.after(node + 1);
            const chosen = truth.get ? body_ : scope_.after(body_);
            return scope_.isAbsent(chosen)
                || declare(elaboration, scope_, chosen, IsConditional.yes);
        }
        case staticForeach:
            return declareEach(elaboration, scope_, node);
        case staticAssert: {
            const truth = truthOf(elaboration, scope_, node + 1);
            return !truth.isNull && truth.get;
        }
        case missing:
            stopAt(elaboration, scope_, node);
        default:
            internalFailure("this node is not a declaration of a template");
    }
}


// Gives the slot of the declaration at `node` its meaning.
private Meaning declareName(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    import snakebite.frontends.rules.lookup: boundMeaning;

    const item = scope_.node(node);
    elaboration.bind(scope_, item.small, Meaning.inProgress);
    const meaning = item.kind == Node.Kind.importedName
        ? boundMeaning(elaboration, scope_,
            scope_.syntax.declarations[item.operand])
        : declared(elaboration, scope_, node);
    elaboration.bind(scope_, item.small, meaning);
    return meaning;
}


// The meaning of the member of the instance of `scope_` with the slot `slot`,
// which nothing asked for yet, or `Meaning.unset` when the instance may not
// have it.
package Meaning demandMember(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint slot,
) {
    import snakebite.frontends.rules.requests: bodyOf;
    import snakebite.frontends.syntax.representation: Block, Template;

    const template_ = scope_.syntax.templates[
        elaboration.instances.items[scope_.instance].template_];
    if (template_.block == Template.none
            || scope_.syntax.blocks[template_.block].firstNode == Block.noNode)
        return Meaning.unset;
    const body_ = bodyOf(scope_, template_);
    const end = scope_.after(body_);
    for (uint node = body_ + 1; node != end; node = scope_.after(node)) {
        const item = scope_.node(node);
        with (Node.Kind) switch (item.kind) {
            case alias_, enumConstant, template_, importedName:
                if (item.small == slot)
                    return declareName(elaboration, scope_, node);
                break;
            default:
        }
    }
    return Meaning.unset;
}


// Reads the declarations of a `static foreach` for each element.
private bool declareEach(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    import snakebite.frontends.rules.compiletime: ofSize;
    import snakebite.frontends.syntax.representation: ForeachUse;

    const use = ForeachUse(scope_.node(node + 1));
    const sequenceNode = node + 2;
    const endNode = scope_.after(sequenceNode);
    const body_ = scope_.after(endNode);
    const slot = scope_.node(node).small;
    const sequence = meaningOf(elaboration, scope_, sequenceNode);
    if (!sequence.isValid)
        return false;
    if (!scope_.isAbsent(endNode))
        scope_.syntax.notImplemented(
            endNode, "a `static foreach` over a range of numbers");
    if (!sequence.isSequence)
        scope_.syntax.notImplemented(
            node, "a `static foreach` over something that is not a sequence");

    const length = elaboration.meanings.itemsOf(sequence).length;
    foreach (step; 0 .. length) {
        const index = use.isReverse ? length - 1 - step : step;
        elaboration.bind(scope_, slot,
            elaboration.meanings.itemsOf(sequence)[index]);
        if (use.hasIndex)
            elaboration.bind(
                scope_, slot + 1, ofSize(elaboration, index));
        if (!declare(elaboration, scope_, body_, IsConditional.yes))
            return false;
    }
    return true;
}
