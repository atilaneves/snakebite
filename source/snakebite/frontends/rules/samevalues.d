module snakebite.frontends.rules.samevalues;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: InstanceIndex;
import snakebite.frontends.syntax.numbers: ModuleIndex, NodeIndex;
import snakebite.frontends.syntax.representation:
    AliasParts, Node, ParameterUse, SlotUse, Template;
import std.typecons: nullable, Nullable;


// What an expression with a value at compile time names. For D two constants
// are different, also when their values are equal.
private struct NamedConstant {
    // The expression names nothing: only its value counts.
    private enum nothing = NamedConstant.init;

    // The constant that `declaration` declares in `instance`. The declaration
    // is none when the instance is the constant, and a module has no instance.
    private ModuleIndex _module_;
    private InstanceIndex _instance;
    private NodeIndex _declaration;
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
    if (firstNamed.isNull || secondNamed.isNull)
        scope_.notImplemented(
            first,
            "`__traits(isSame)` of two names with the same value",
        );
    return firstNamed.get == secondNamed.get;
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


// What the expression at `node` names, or null when this frontend does not
// follow the name to it.
private Nullable!NamedConstant namedAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.meanings: Meaning;
    import snakebite.frontends.rules.withs: memberOfWith;

    const item = scope_.node(node);
    if (item.isOperator)
        return NamedConstant.nothing.nullable;
    if (memberOfWith(elaboration, scope_, node) != Meaning.unset)
        return Nullable!NamedConstant.init;
    // Another expression that has a value can name something.
    final switch (item.kind) with (Node.Kind) {
        case integer, boolean, null_, is_, traits, typeid_, fileName,
                lineNumber, new_:
            return NamedConstant.nothing.nullable;
        case name:
            return namedInModule(elaboration, scope_, node);
        case moduleScope:
            return namedInModule(elaboration, scope_, scope_.firstChild(node));
        case slot:
            return namedBySlot(elaboration, scope_, item.slotUse);
        case instance:
            return namedByInstance(elaboration, scope_, node);
        case basicType, parameter, absent, break_, continue_, breakTo,
                continueTo, goto_, gotoDefault, plainName, floating_, string_,
                dollar, obsoleteType, typeKeyword, templateRecord, importedName,
                fullImport, message, functionLiteral, foreachForm,
                variableRecord, missing, variable, uninitialized, compound,
                expression, if_, while_, do_, for_, switch_, finalSwitch, case_,
                caseRange, default_, gotoCase, label, foreach_, return_, comma,
                assign, conditional, andAnd, with_, orOr, binary, unary, not,
                prefixStep, postfixStep, cast_, call, addressOf, dereference,
                dot, index, slice, arrayLiteral, namedArgument, qualified,
                pointer, functionType, parameterType, typeof_, vector, alias_,
                enumConstant, enumType, enumMember, successor, aggregate, bases,
                super_, field, template_, templateParameter, aliasAssign,
                staticVariable, staticIf, staticForeach, staticAssert, assert_,
                lateName, mixedPart, expansion, templateMixin, scopeGuard,
                tryFinally:
            return Nullable!NamedConstant.init;
    }
}


private Nullable!NamedConstant namedInModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const index =
        elaboration.firstDeclaration(scope_, scope_.node(node).name);
    const isAlone = !index.isNone && elaboration
        .activeFrom(scope_, scope_.declaration(index).next).isNone;
    if (!isAlone)
        return Nullable!NamedConstant.init;
    return namedByDeclaration(
        elaboration,
        elaboration.scopeOf(scope_.module_),
        scope_.declaration(index).node,
    );
}


private Nullable!NamedConstant namedByDeclaration(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    if (node.isNone)
        return Nullable!NamedConstant.init;
    const kind = scope_.node(node).kind;
    if (kind == Node.Kind.alias_)
        return namedAt(
            elaboration,
            scope_,
            scope_.parts!AliasParts(node).value,
        );
    return kind == Node.Kind.enumConstant
        ? NamedConstant(scope_.module_, scope_.instance, node).nullable
        : Nullable!NamedConstant.init;
}


private Nullable!NamedConstant namedBySlot(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in SlotUse use,
) {
    import snakebite.frontends.rules.declarations: memberAt;

    const owner = elaboration.scopeOf(elaboration.ownerOf(scope_, use));
    const template_ = elaboration.instance(owner.instance).template_;
    // A function literal has no parameters.
    if (!owner.template_(template_).parameters.isNone)
        foreach (parameter; owner.parametersOf(template_)) {
            const declared = owner.node(parameter).parameterUse;
            if (declared.slot != use.slot)
                continue;
            // An `alias` parameter names what its argument names.
            if (declared.kind != ParameterUse.Kind.value)
                return Nullable!NamedConstant.init;
            return NamedConstant(owner.module_, owner.instance, parameter)
                .nullable;
        }
    return namedByDeclaration(
        elaboration,
        owner,
        memberAt(elaboration, owner, use.slot),
    );
}


private Nullable!NamedConstant namedByInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.requests: knownInstance;

    const index = knownInstance(elaboration, scope_, node);
    if (index.isNone)
        return Nullable!NamedConstant.init;
    const instance = elaboration.scopeOf(index);
    const template_ = elaboration.templateOf(index);
    final switch (template_.form) with (Template.Form) {
        case constant:
            return NamedConstant(instance.module_, index).nullable;
        case alias_:
            return namedAt(elaboration, instance, template_.value);
        case functionTemplate, function_, literal, members, classMembers,
                mixinTemplate, mixedStatements, mixedDeclarations:
            return Nullable!NamedConstant.init;
        case block, struct_, union_, class_, interface_:
            return template_.eponymousSlot.isNone
                ? Nullable!NamedConstant.init
                : namedBySlot(
                    elaboration,
                    instance,
                    SlotUse(/*depth*/ 0, template_.eponymousSlot),
                );
    }
}
