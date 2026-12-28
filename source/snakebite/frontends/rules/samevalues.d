module snakebite.frontends.rules.samevalues;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, ModuleIndex, NodeIndex;
import snakebite.frontends.syntax.representation:
    AliasParts, Node, ParameterUse, SlotUse, Template;
import std.typecons: nullable, Nullable;


// What an expression with a value at compile time names. For D two constants
// are different, also when their values are equal.
package struct NamedConstant {
    // The expression names nothing: only its value counts.
    private enum nothing = NamedConstant.init;

    // The constant that `declaration` declares in `instance`. The declaration
    // is none when the instance is the constant, and a module has no instance.
    package ModuleIndex module_;
    package InstanceIndex instance;
    package NodeIndex declaration;
    // Whether the constant is a member of an enum with no name.
    package bool isMemberOfEnum;
}


// Whether the expressions at `first` and `second`, which have the same value,
// are the same thing for `__traits(isSame)`.
package bool areSameValues(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex first,
    in NodeIndex second,
) {
    // For D it is then an expression, and not the thing that it names.
    const isExpression = scope_.node(first).isInParentheses
        || scope_.node(second).isInParentheses;
    if (isExpression)
        scope_.notImplemented(
            first,
            "`__traits(isSame)` of an expression in parentheses",
        );
    if (isSameName(scope_, first, second))
        return true;
    const firstNamed = namedConstantAt(elaboration, scope_, first);
    const secondNamed = namedConstantAt(elaboration, scope_, second);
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
package Nullable!NamedConstant namedConstantAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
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
                attribute, fullImport, message, functionLiteral, foreachForm,
                variableRecord, missing, variable, uninitialized, compound,
                expression, if_, while_, do_, for_, switch_, finalSwitch, case_,
                caseRange, default_, gotoCase, label, foreach_, return_,
                throw_, comma,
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


// The constant `name` that is a member of `base`, or null when this frontend
// does not follow the name to it.
package Nullable!NamedConstant constantIn(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning base,
    in IdentifierNumber name,
) {
    import snakebite.frontends.rules.declarations: memberAt;
    import snakebite.frontends.rules.typetable: isAggregate;
    import std.algorithm.iteration: filter;

    if (base.isModule) {
        const module_ = elaboration.loadedModule(base.modulePath);
        if (module_.isNone)
            return Nullable!NamedConstant.init;
        const scope_ = elaboration.scopeOf(module_);
        const index =
            elaboration.activeFrom(scope_, scope_.declarationOf(name));
        const isAlone = !index.isNone && elaboration
            .activeFrom(scope_, scope_.declaration(index).next).isNone;
        return isAlone
            ? namedByDeclaration(
                elaboration,
                scope_,
                scope_.declaration(index).node,
            )
            : Nullable!NamedConstant.init;
    }
    const hasMembers = base.isContainer
        || (base.isType && elaboration.kindOf(base.type).isAggregate);
    if (!hasMembers)
        return Nullable!NamedConstant.init;
    const scope_ = base.isContainer
        ? elaboration.scopeOf(base.instance)
        : elaboration.scopeOfMembers(base.type);
    if (scope_.instance.isNone)
        return Nullable!NamedConstant.init;
    const template_ = elaboration.instance(scope_.instance).template_;
    // `auto`: it goes over the names.
    auto named = scope_.namesOf(template_)
        .filter!(each => each.isVisibleAs(name));
    if (named.empty)
        return Nullable!NamedConstant.init;
    const only = named.front;
    named.popFront;
    if (!named.empty || only.isParameter)
        return Nullable!NamedConstant.init;
    return namedByDeclaration(
        elaboration,
        scope_,
        memberAt(elaboration, scope_, only.slot),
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
        return namedConstantAt(
            elaboration,
            scope_,
            scope_.parts!AliasParts(node).value,
        );
    return kind == Node.Kind.enumConstant
        ? NamedConstant(
            scope_.module_,
            scope_.instance,
            node,
            scope_.node(node).isMemberOfEnum,
        ).nullable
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
            return namedConstantAt(elaboration, instance, template_.value);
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
