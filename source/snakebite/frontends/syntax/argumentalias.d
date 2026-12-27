module snakebite.frontends.syntax.argumentalias;


private:


import snakebite.frontends.syntax.numbers:
    MemberSlot, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    AliasParts, Node, ParameterUse, Representation, SlotUse, StaticIfParts,
    Template;


// The value of the member that has the name of the template `index`, when the
// member is an alias of the one parameter of the template, or none. The block
// is parsed. dmd makes no instance of such a template: it reads no other
// declaration in the block, so an error in one is no error of the program.
package NodeIndex argumentAliasOf(
    in Representation* syntax,
    in TemplateIndex index,
) @safe @nogc nothrow pure {
    const template_ = syntax.template_(index);
    if (template_.numParameters != 1 || template_.eponymousSlot.isNone)
        return NodeIndex.init;
    const node =
        eponymousAlias(syntax, syntax.bodyOf(index), template_.eponymousSlot);
    if (node.isNone)
        return node;
    const aliased = syntax.parts!AliasParts(node).value;
    return isAliasOfParameter(syntax, template_, aliased)
        ? aliased
        : NodeIndex.init;
}


// Whether the value at `aliased` of an alias is the one parameter of
// `template_`, which can then have qualifiers.
package(snakebite.frontends) bool isAliasOfParameter(
    in Representation* syntax,
    in Template template_,
    in NodeIndex aliased,
) @safe @nogc nothrow pure {
    if (template_.numParameters != 1)
        return false;
    const use = syntax.node(template_.parameters).parameterUse;
    final switch (use.kind) with (ParameterUse.Kind) {
        case type:
            return isUseOf(syntax, unqualified(syntax, aliased), use.slot);
        case sequence:
            return isUseOf(syntax, aliased, use.slot);
        case value, alias_:
            return false;
    }
}


// The first alias in the compound node `body_` that declares `slot`. None when
// dmd cannot know the member of the slot before it reads the declarations.
private NodeIndex eponymousAlias(
    in Representation* syntax,
    in NodeIndex body_,
    in MemberSlot slot,
) @safe @nogc nothrow pure {
    NodeIndex result;
    foreach (node; syntax.children(body_)) {
        const item = syntax.node(node);
        if (item.kind != Node.Kind.alias_ || item.memberSlot != slot) {
            if (canDeclare(syntax, node, slot))
                return NodeIndex.init;
        } else if (result.isNone)
            result = node;
    }
    return result;
}


// Whether an instance can get a declaration of `slot` from the one at `node`.
private bool canDeclare(
    in Representation* syntax,
    in NodeIndex node,
    in MemberSlot slot,
) @safe @nogc nothrow pure {
    const item = syntax.node(node);
    if (item.declaresMember)
        return item.memberSlot == slot;
    // The names in a `static foreach` can depend on the element, and those of a
    // construct that this frontend does not have are not known.
    if (item.kind == Node.Kind.staticForeach || item.kind == Node.Kind.missing
            || item.kind == Node.Kind.fullImport)
        return true;
    if (item.kind != Node.Kind.staticIf)
        return false;
    const parts = syntax.parts!StaticIfParts(node);
    return canDeclareIn(syntax, parts.body_, slot)
        || (!syntax.isAbsent(parts.else_)
            && canDeclareIn(syntax, parts.else_, slot));
}


private bool canDeclareIn(
    in Representation* syntax,
    in NodeIndex body_,
    in MemberSlot slot,
) @safe @nogc nothrow pure {
    foreach (node; syntax.children(body_))
        if (canDeclare(syntax, node, slot))
            return true;
    return false;
}


// The type at `node` without the qualifiers around it.
private NodeIndex unqualified(in Representation* syntax, NodeIndex node)
    @safe @nogc nothrow pure
{
    while (syntax.node(node).kind == Node.Kind.qualified)
        node = syntax.firstChild(node);
    return node;
}


// Whether the node at `node` is a use of `slot` of the innermost template.
private bool isUseOf(
    in Representation* syntax,
    in NodeIndex node,
    in MemberSlot slot,
) @safe @nogc nothrow pure {
    const item = syntax.node(node);
    return item.kind == Node.Kind.slot
        && item.slotUse == SlotUse(/*depth*/ 0, slot);
}
