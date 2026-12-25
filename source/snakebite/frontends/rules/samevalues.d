module snakebite.frontends.rules.samevalues;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: InstanceIndex;
import snakebite.frontends.syntax.numbers: ModuleIndex, NodeIndex;
import snakebite.frontends.syntax.representation:
    AliasParts, Node, ParameterUse, SlotUse, Template;


// What an expression with a value at compile time names. For D two constants
// are different, also when their values are equal.
private struct Named {
    private enum Kind : ubyte {
        // The expression names nothing: only its value counts.
        nothing,
        // The constant that `declaration` declares in `instance`. Both can be
        // none: an instance can be the constant, and a module has no instance.
        constant,
        // This frontend does not follow the name to what it names.
        unknown,
    }

    private Kind kind;
    private ModuleIndex module_;
    private InstanceIndex instance;
    private NodeIndex declaration;
}


// Whether the expressions at `first` and `second`, which have the same value,
// are the same thing for `__traits(isSame)`.
package bool areSameValues(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex first,
    in NodeIndex second,
) {
    if (isSameName(scope_, first, second))
        return true;
    const firstNamed = namedAt(elaboration, scope_, first);
    const secondNamed = namedAt(elaboration, scope_, second);
    if (firstNamed.kind == Named.Kind.unknown
            || secondNamed.kind == Named.Kind.unknown)
        scope_.notImplemented(
            first,
            "`__traits(isSame)` of two names with the same value",
        );
    return firstNamed == secondNamed;
}


private bool isSameName(
    in Scope scope_,
    in NodeIndex first,
    in NodeIndex second,
) @safe @nogc nothrow pure {
    const one = scope_.node(first);
    const other = scope_.node(second);
    if (one.kind != other.kind)
        return false;
    if (one.kind == Node.Kind.slot)
        return one.slotUse == other.slotUse;
    return one.kind == Node.Kind.name && one.name == other.name;
}


private Named namedAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const item = scope_.node(node);
    if (item.isOperator)
        return Named(Named.Kind.nothing);
    // Another expression that has a value can name something.
    final switch (item.kind) with (Node.Kind) {
        case integer, boolean, null_, is_, traits:
            return Named(Named.Kind.nothing);
        case name:
            return namedInModule(elaboration, scope_, node);
        case moduleScope:
            return namedInModule(
                elaboration,
                scope_,
                scope_.firstChild(node),
            );
        case slot:
            return namedBySlot(elaboration, scope_, item.slotUse);
        case instance:
            return namedByInstance(elaboration, scope_, node);
        case basicType, parameter, absent, break_, continue_, plainName, text,
                dollar, obsoleteType, typeKeyword, templateRecord,
                importedName, functionLiteral, foreachForm, missing, variable,
                uninitialized, compound, expression, if_, while_, do_, for_,
                return_, comma, assign, conditional, andAnd, orOr, binary,
                unary, not, prefixStep, postfixStep, cast_, call, addressOf,
                dereference, dot, index, slice, arrayLiteral, qualified,
                pointer, typeof_, vector, alias_, enumConstant, enumType,
                enumMember, aggregate, field, template_, templateParameter,
                aliasAssign, staticIf, staticForeach, staticAssert, assert_:
            return Named(Named.Kind.unknown);
    }
}


private Named namedInModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const index = scope_.declarationOf(scope_.node(node).name);
    if (index.isNone || !scope_.declaration(index).next.isNone)
        return Named(Named.Kind.unknown);
    return namedByDeclaration(
        elaboration,
        elaboration.scopeOf(scope_.module_),
        scope_.declaration(index).node,
    );
}


private Named namedByDeclaration(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    if (node.isNone)
        return Named(Named.Kind.unknown);
    const kind = scope_.node(node).kind;
    if (kind == Node.Kind.alias_)
        return namedAt(
            elaboration,
            scope_,
            scope_.parts!AliasParts(node).value,
        );
    return kind == Node.Kind.enumConstant
        ? Named(Named.Kind.constant, scope_.module_, scope_.instance, node)
        : Named(Named.Kind.unknown);
}


private Named namedBySlot(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in SlotUse use,
) {
    const owner = elaboration.scopeOf(elaboration.ownerOf(scope_, use));
    const template_ = elaboration.instance(owner.instance).template_;
    // A function literal has no parameters.
    if (!owner.template_(template_).parameters.isNone)
        foreach (parameter; owner.parametersOf(template_)) {
            const declared = owner.node(parameter).parameterUse;
            if (declared.slot != use.slot)
                continue;
            // An `alias` parameter names what its argument names.
            return declared.kind == ParameterUse.Kind.value
                ? Named(
                    Named.Kind.constant,
                    owner.module_,
                    owner.instance,
                    parameter,
                )
                : Named(Named.Kind.unknown);
        }
    const body_ = owner.bodyOf(template_);
    if (!body_.isNone)
        foreach (node; owner.children(body_)) {
            const item = owner.node(node);
            if (item.declaresMember && item.memberSlot == use.slot)
                return namedByDeclaration(elaboration, owner, node);
        }
    return Named(Named.Kind.unknown);
}


private Named namedByInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.requests: knownInstance;

    const index = knownInstance(elaboration, scope_, node);
    if (index.isNone)
        return Named(Named.Kind.unknown);
    const instance = elaboration.scopeOf(index);
    const template_ = elaboration.templateOf(index);
    final switch (template_.form) with (Template.Form) {
        case constant:
            return Named(Named.Kind.constant, instance.module_, index);
        case alias_:
            return namedAt(elaboration, instance, template_.value);
        case functionTemplate, function_, literal:
            return Named(Named.Kind.unknown);
        case block:
            return template_.eponymousSlot.isNone
                ? Named(Named.Kind.unknown)
                : namedBySlot(
                    elaboration,
                    instance,
                    SlotUse(/*depth*/ 0, template_.eponymousSlot),
                );
    }
}
