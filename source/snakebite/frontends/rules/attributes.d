module snakebite.frontends.rules.attributes;


// The attributes that a source declares itself, such as `@a` or `@(b, 2)`.
private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning;
import snakebite.frontends.rules.typetable:
    isAggregate, isDeclaredByName, Type, TypeTable;
import snakebite.frontends.syntax.numbers: AttributeIndex, NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Children, Node;
import std.typecons: nullable, Nullable;


// Whether D accepts the attribute at `node`: it reads its arguments also when
// nothing asks for them.
package bool isValidAttribute(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    scope held = elaboration.startHolding;
    const isMessage_ =
        scope_.node(node).attributeForm == Node.AttributeForm.message;
    const isValid = isMessage_
        ? isMessage(elaboration, scope_, scope_.firstChild(node))
        : holdAttributeArguments(elaboration, scope_, node);
    if (!isValid) {
        stopAtHiddenError(elaboration, scope_, node);
        return false;
    }
    if (!isMessage_)
        checkHeld(elaboration, scope_, node, held.first);
    return true;
}


// Stops when dmd can accept the attribute at `node`, which is not valid. A
// request for the attributes in a declaration can be in a test, which hides the
// error, and dmd does not read the attribute a second time.
private void stopAtHiddenError(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    if (elaboration.hasEarlyRequest)
        scope_.notImplemented(
            node,
            "an attribute that is not valid and that a declaration asks for",
        );
}


// Stops when `function_`, whose names mean what they mean in `scope_`, has one
// of the attributes of `core.attribute`: dmd gives some of them a meaning.
package void checkAttributes(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in imported!"snakebite.frontends.syntax.representation".Template function_,
) {
    const last = function_.attributes.lastUserAttribute;
    if (last.isNone)
        return;
    scope held = elaboration.startHolding;
    if (holdUpTo(elaboration, scope_, last))
        checkHeld(elaboration, scope_, function_.calledWith, held.first);
}


// As above, for the attributes whose arguments are held from `first` on.
private void checkHeld(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in uint first,
) {
    import snakebite.language.call.druntimehook: moduleOfAttributes;
    import std.algorithm.comparison: equal;
    import std.algorithm.iteration: map;

    foreach (meaning; elaboration.heldFrom(first)) {
        // An attribute can be a type or a value of one.
        if (!meaning.isType && !meaning.isValue)
            continue;
        const type = meaning.isType
            ? meaning.type
            : elaboration.valueOf(meaning).type;
        if (!elaboration.kindOf(type).isDeclaredByName)
            continue;
        const module_ = elaboration.scopeOfDeclared(type).module_;
        const isOfCompiler = elaboration.nameOf(module_)
            .map!(part => elaboration.spellingOf(part))
            .equal(moduleOfAttributes);
        if (isOfCompiler)
            scope_.notImplemented(node, "an attribute of `core.attribute`");
    }
}


// As `checkAttributes`, for the type of an expression at `node`.
package void checkAttributesOfType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    if (!elaboration.kindOf(type).isAggregate)
        return;
    const attributed = ofType(elaboration, scope_, node, type);
    scope held = elaboration.startHolding;
    if (holdAttributes(elaboration, attributed))
        checkHeld(elaboration, scope_, node, held.first);
}


// Whether D accepts the attributes in the node at `node`, a parameter or a
// member of an enum.
package bool hasValidAttributes(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    pragma(inline, true);

    return !scope_.node(node).hasUserAttributes
        || areValid(elaboration, scope_, attributesIn(scope_, node));
}


private bool areValid(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    Children attributes,
) {
    foreach (attribute; attributes)
        if (!isValidAttribute(elaboration, scope_, attribute))
            return false;
    return true;
}


// The attributes in the node at `node`, a parameter or a member of an enum: its
// children after the first two.
private Children attributesIn(in Scope scope_, in NodeIndex node)
    @safe @nogc nothrow pure
{
    return scope_.childrenAfter(node, scope_.after(scope_.firstChild(node)));
}


// Whether the expression at `node` can be the message of a `deprecated`: a text
// that is known at compile time.
private bool isMessage(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: valueMeaningOf;

    const meaning = valueMeaningOf(elaboration, scope_, node);
    if (!meaning.isValid)
        return false;
    if (!meaning.isValue)
        scope_.notImplemented(node, "this message of a `deprecated`");
    const type =
        elaboration.valuesOf(elaboration.valueOf(meaning).type);
    if (type.isAny(BasicType.null_))
        return true;
    // dmd: "compile time constant expected".
    if (type.isBasic)
        return false;
    const isText = elaboration.kindOf(type) == TypeTable.Kind.dynamicArray
        && elaboration.nextOf(type).isAny(BasicType.char_);
    if (!isText)
        scope_.notImplemented(node, "a message that is no `string`");
    return true;
}


// Holds what the arguments of the attribute at `node` mean, with each sequence
// as its items. False when one is not valid.
private bool holdAttributeArguments(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.knownattributes: KnownAttributes;

    // Each round of a `static foreach` in a function can give a name in the
    // arguments another meaning.
    const isInFunction = !scope_.instance.isNone
        && elaboration.templateOf(scope_.instance).isFunction;
    const key = KnownAttributes.Key(scope_.module_, scope_.instance, node);
    if (elaboration.isReading(key))
        scope_.notImplemented(node, "an attribute that asks for itself");
    scope open = elaboration.startAttribute(key);
    if (isInFunction)
        return holdNewArguments(elaboration, scope_, node);
    const arguments = elaboration.knownArguments(key);
    if (arguments != Meaning.unset) {
        elaboration.holdEach(arguments);
        return true;
    }
    const first = elaboration.numHeld;
    if (!holdNewArguments(elaboration, scope_, node))
        return false;
    // What only a test asks for is not what the program asks for: see `Origin`.
    // So the arguments are read again outside the test.
    if (elaboration.numTests == 0 && !scope_.isInTest)
        elaboration.addKnownArguments(
            key,
            elaboration.ofSequence(elaboration.heldFrom(first)),
        );
    return true;
}


// As above, for an attribute whose arguments are not known yet.
private bool holdNewArguments(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.evaluation: withValue;
    import snakebite.frontends.rules.requests: argumentMeaning;
    import snakebite.frontends.rules.traits: isRefusedName;

    const form = scope_.node(node).attributeForm;
    const canRun = form != Node.AttributeForm.ofEnumMember;
    foreach (argument; scope_.children(node)) {
        if (!canRun && !isKnownWithNoRun(elaboration, scope_, argument))
            scope_.notImplemented(argument, inEnumMember);
        const first = elaboration.numHeld;
        // A template argument can name an element. An attribute needs its value.
        const named = argumentMeaning(elaboration, scope_, argument);
        const arguments = withValue(elaboration, scope_, named, argument);
        // dmd accepts it only without parentheses around it.
        if (isRefusedName(elaboration, scope_, arguments, argument))
            scope_.notImplemented(
                argument,
                "a function with `@disable` as an attribute",
            );
        if (!arguments.isValid) {
            stopAtNoValue(elaboration, scope_, argument);
            stopAtUnread(elaboration, scope_, argument);
            return false;
        }
        checkArm(elaboration, scope_, argument, arguments);
        elaboration.holdEach(arguments);
        foreach (i; first .. elaboration.numHeld) {
            const meaning = elaboration.heldFrom(i)[0];
            // dmd: "`this` is only defined in non-static member functions".
            if (form == Node.AttributeForm.ofParameter && meaning.isLocal
                    && elaboration.locals[meaning.local].isThis)
                return false;
            const known =
                valueAsAttribute(elaboration, scope_, argument, meaning);
            if (!known.isValid) {
                if (!canRun)
                    scope_.notImplemented(argument, inEnumMember);
                return false;
            }
            elaboration.replaceHeld(i, known);
        }
    }
    return true;
}


// Stops when `meaning`, the one of the argument at `node`, has the type of an
// arm of a `?:` and not the one of the `?:`, as `f ? e : 0` for an enum value
// `e`. dmd gives such an attribute the type of the `?:` when a declaration asks
// for it, and the one of the arm when the body of a function does.
private void checkArm(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning meaning,
) {
    import snakebite.frontends.rules.checking: checkedType;
    import snakebite.frontends.rules.mixins: unmixed;

    if (!meaning.isValue)
        return;
    const part = unmixed(elaboration, scope_, node);
    if (scope_.node(part).kind != Node.Kind.conditional)
        return;
    const type = checkedType(elaboration, scope_, part);
    if (type != elaboration.valueOf(meaning).type)
        scope_.notImplemented(
            node,
            "a `?:` with the type of one of its values in an attribute",
        );
}


private enum inEnumMember =
    "an attribute of an enum member that the program can run";


// Whether D knows what the argument at `node` means before it runs anything. It
// also says yes for a name with no meaning.
private bool isKnownWithNoRun(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: constructors;
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import std.algorithm.searching: all;

    final switch (scope_.node(node).kind) with (Node.Kind) {
        case integer, boolean, floating_, string_, null_, name, slot, instance,
                moduleScope:
            return true;
        case call: {
            const callee = scope_.firstChild(node);
            const called = meaningOf(elaboration, scope_, callee);
            return called.isType
                && elaboration.kindOf(called.type).isAggregate
                && constructors(elaboration, called.type).empty
                && scope_.childrenAfter(node, callee).all!(
                    each => isKnownWithNoRun(elaboration, scope_, each),
                );
        }
        case basicType, obsoleteType, lateName, dot, index, slice, qualified,
                pointer, functionType, typeof_, vector, is_, traits, typeid_,
                new_, fileName, lineNumber, dollar, mixedPart, functionLiteral,
                super_, arrayLiteral, binary, unary, conditional, cast_, andAnd,
                orOr, not, comma, assign, prefixStep, postfixStep, addressOf,
                dereference, namedArgument, successor, missing: {
            // A type, or a declaration.
            const meaning = meaningOf(elaboration, scope_, node);
            return meaning.isValid && !meaning.isValue && !meaning.isRuntime;
        }
        case parameter, parameterType, absent, plainName, typeKeyword,
                break_, continue_, breakTo, continueTo, goto_, gotoDefault,
                templateRecord, importedName, foreachForm, variableRecord,
                variable, uninitialized, compound, expression, if_, while_, do_,
                for_, switch_, finalSwitch, case_, caseRange, default_,
                gotoCase, label, foreach_, with_, return_, throw_, alias_,
                enumConstant,
                enumType, enumMember, aggregate, bases, field, template_,
                templateParameter, aliasAssign, staticVariable, staticIf,
                staticForeach, staticAssert, assert_, attribute, fullImport,
                message, expansion, templateMixin, scopeGuard, tryFinally:
            internalFailure("this node is no argument of an attribute");
    }
}


// Stops when the argument at `node`, for which there is no meaning, is a call of
// a function that returns nothing: D permits it.
private void stopAtNoValue(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    const meaning = meaningOf(elaboration, scope_, node);
    if (meaning.isRuntime && meaning.runtimeType.isAny(BasicType.void_))
        scope_.notImplemented(node, "an attribute with no value");
}


// Stops when dmd can accept the argument at `node`, which has no value, such as
// `1 / 0`. dmd does not ask for the value after the search for an attribute of
// `core.attribute` on a function that starts the program, or after a
// `__traits(getAttributes)` in a declaration (`getAttributes` in
// `attribsem.d`).
private void stopAtUnread(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    if (hasTypeOfValue(elaboration, scope_, node))
        scope_.notImplemented(node, "an attribute whose value dmd cannot find");
}


// Whether the expression at `node`, which can have no value, has a type.
private bool hasTypeOfValue(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.checking: checkedType;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    if (scope_.node(node).isOperator)
        return !checkedType(elaboration, scope_, node).isNull;
    const outer = elaboration.isInTypeof.setUntilEnd(true);
    return meaningOf(elaboration, scope_.inTypeof, node).isValid;
}


// Whether dmd knows what the arguments of the attribute at `node` mean when it
// comes to the declaration: a name that only a later `mixin` or `static if`
// declares is an error. It asks for the values later.
package bool isAttributeKnown(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.knownattributes: KnownAttributes;
    import snakebite.frontends.rules.variables: checkIsTyped;
    import std.algorithm.searching: all;

    if (scope_.node(node).attributeForm == Node.AttributeForm.message)
        return true;
    scope open = elaboration.startAttribute(
        KnownAttributes.Key(scope_.module_, scope_.instance, node),
    );
    bool isKnown(in NodeIndex argument) {
        const meaning = meaningOf(elaboration, scope_, argument);
        if (meaning.isVariable)
            checkIsTyped(
                elaboration,
                elaboration.variableAt(meaning.variable),
                scope_,
                argument,
            );
        return meaning.isValid || hasTypeOfValue(elaboration, scope_, argument);
    }
    const areKnown = scope_.children(node).all!isKnown;
    if (!areKnown)
        stopAtHiddenError(elaboration, scope_, node);
    return areKnown;
}


// `meaning`, which is what the argument at `node` or an item of it means, or
// its value: D wants one at compile time.
private Meaning valueAsAttribute(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning meaning,
) {
    import snakebite.frontends.rules.aggregates: initialOf;
    import snakebite.frontends.rules.checking: ofLocal, stopAtRuntime;
    import snakebite.frontends.rules.variables: ofVariable;

    if (meaning.isVariable) {
        const value = ofVariable(elaboration, scope_, meaning.variable, node);
        // dmd: "cannot be read at compile time". But it accepts the attribute
        // when a constant after the declaration asks for it first.
        if (!value.isValid)
            scope_.notImplemented(
                node,
                "a variable with no value at compile time as an attribute",
            );
        return value;
    }
    if (meaning.isLocal) {
        const local = elaboration.locals[meaning.local];
        // dmd does not read it, unlike another variable.
        if (local.isThis)
            return meaning;
        const hasValue = !local.constant.isNull || !local.initializer.isNone;
        if (!hasValue && local.type.isFixed)
            stopAtRuntime(scope_, node);
        return hasValue
            ? ofLocal(elaboration, scope_, meaning, node)
            : Meaning.invalid;
    }
    if (meaning.isField) {
        const field = elaboration.field(meaning.field);
        const hasValue = field.type.isFixed
            && !elaboration.scopeOfMembers(field.owner)
                .isAbsent(field.initializer);
        // dmd: "cannot be read at compile time".
        return hasValue
            ? initialOf(elaboration, field.owner, meaning.field)
            : Meaning.invalid;
    }
    if (meaning.isRuntime || meaning.kind == Meaning.Kind.runtimeOfEnum)
        stopAtRuntime(scope_, node);
    return meaning;
}


// The answer of the `__traits(getAttributes)` at `node`: the arguments of all
// the attributes of a declaration, in the order of the text.
package Meaning attributesMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Children arguments,
) {
    import snakebite.frontends.rules.mixins: unmixed;
    import std.range: walkLength;

    if (arguments.save.walkLength != 1)
        return Meaning.invalid;
    const argument = unmixed(elaboration, scope_, arguments.front);
    if (argument.isNone)
        return Meaning.invalid;
    const owner = ownerAt(elaboration, scope_, node, argument);
    if (owner.isNull)
        return Meaning.invalid;
    if (!elaboration.analysisPlace.module_.isNone)
        elaboration.hasEarlyRequest = true;
    scope held = elaboration.startHolding;
    const first = held.first;
    return holdAttributes(elaboration, owner.get)
        ? elaboration.ofSequence(elaboration.heldFrom(first))
        : Meaning.invalid;
}


// Stops when dmd can give a variable that an argument of the attribute at
// `node` names, and not its value: see `stopAtUnread`.
private void stopAtKeptName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: isName, meaningOf;
    import snakebite.frontends.rules.knownattributes: KnownAttributes;
    import std.algorithm.iteration: filter;
    import std.algorithm.searching: any;

    // D has already read the names in an attribute that it gives as values.
    // Looking up such a name again can find a declaration that D added later.
    // `auto`: the range advances.
    auto names = scope_.children(node).filter!(
        argument => isName(scope_.node(argument).kind),
    );
    if (names.empty || !(elaboration.hasEarlyRequest || startsProgram(scope_)))
        return;
    // A name that D resolved at the declaration has that same meaning here.
    scope open = elaboration.startAttribute(
        KnownAttributes.Key(scope_.module_, scope_.instance, node),
    );
    bool isVariable(in NodeIndex argument) {
        const meaning = meaningOf(elaboration, scope_, argument);
        return meaning.isVariable || meaning.isField;
    }
    if (names.any!isVariable)
        scope_.notImplemented(
            node,
            "an attribute whose value dmd does not demand",
        );
}


// Whether a function of the module starts the program or a thread of it.
private bool startsProgram(in Scope scope_) @safe {
    import snakebite.frontends.syntax.representation: Extent;
    import std.algorithm.searching: any;

    return Extent.init.templatesTo(scope_.end)
        .any!(index => !scope_.template_(index).startRole.isNull);
}


// A declaration, as far as its attributes need it.
private struct AttributeOwner {
    // Where the names in the declaration mean what they mean. It has no source
    // for something that can have no attribute.
    private Scope _scope;
    // The last attribute of the declaration, or none.
    private AttributeIndex _last;
    // The declaration, if it is one that has the attributes in its own node, or
    // none.
    private NodeIndex _node;
}


// Holds the arguments of the attributes of `declaration`. False when one is not
// valid.
private bool holdAttributes(Lookup)(
    ref Elaboration!Lookup elaboration,
    in AttributeOwner declaration,
) {
    const scope_ = declaration._scope;
    if (!declaration._node.isNone)
        foreach (attribute; attributesIn(scope_, declaration._node)) {
            stopAtKeptName(elaboration, scope_, attribute);
            if (!holdAttributeArguments(elaboration, scope_, attribute))
                return false;
        }
    return declaration._last.isNone
        || holdUpTo(elaboration, scope_, declaration._last);
}


// Holds the arguments of the attribute `last` of a declaration of `scope_`, and
// before them those of the attributes before it.
private bool holdUpTo(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in AttributeIndex last,
) {
    const attribute = scope_.attribute(last);
    if (!attribute.before.isNone
            && !holdUpTo(elaboration, scope_, attribute.before))
        return false;
    // The attribute can be around a declaration that is around the instance.
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex instance = scope_.instance;
    while (!instance.isNone
            && elaboration.instance(instance).template_ != attribute.template_)
        instance = elaboration.instance(instance).outer;
    const around = elaboration.scopeIn(scope_.module_, instance);
    stopAtKeptName(elaboration, around, attribute.node);
    return holdAttributeArguments(elaboration, around, attribute.node);
}


// The declaration that the expression at `argument` names, for the trait at
// `node`. Null when dmd says that the expression names nothing.
private Nullable!AttributeOwner ownerAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in NodeIndex argument,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.entities: isMember, memberAsked;
    import snakebite.frontends.rules.requests: isNamedValid;
    import snakebite.frontends.rules.samevalues: constantIn, namedConstantAt;
    import snakebite.frontends.rules.traits: isRefusedName;

    const meaning = meaningOf(elaboration, scope_, argument);
    if (isRefusedName(elaboration, scope_, meaning, argument)
            || !isNamedValid(elaboration, meaning))
        return Nullable!AttributeOwner.init;
    const isOfValue = meaning.isValue || meaning.isRuntime
        || meaning.kind == Meaning.Kind.runtimeOfEnum;
    if (!isOfValue)
        return ownerOf(elaboration, scope_, node, meaning);
    if (isMember(scope_, argument)) {
        const asked = memberAsked(elaboration, scope_, argument);
        if (asked.isNull)
            return Nullable!AttributeOwner.init;
        const base = meaningOf(elaboration, scope_, asked.get.base);
        if (base.isType && elaboration.kindOf(base.type)
                == TypeTable.Kind.enum_)
            return ofEnumMember(
                elaboration,
                scope_,
                node,
                base.type,
                asked.get.name,
            );
        const type = typeOfPlace(elaboration, base);
        const holder = type.isNull ? base : Meaning(type.get);
        const constant = constantIn(elaboration, holder, asked.get.name);
        // dmd keeps the name of a member of a type.
        const isOfScope = holder.isModule || holder.isContainer;
        if (!constant.isNull)
            return isOfScope && isValueAlone(scope_, argument, constant.get)
                ? Nullable!AttributeOwner.init
                : ofConstant(elaboration, constant.get).nullable;
        if (type.isNull)
            scope_.notImplemented(node, ofValue);
        return ofMember(elaboration, scope_, node, type.get, asked.get.name);
    }
    if (canNameNothing(scope_.node(argument).kind))
        return Nullable!AttributeOwner.init;
    const constant = namedConstantAt(elaboration, scope_, argument);
    if (constant.isNull || constant.get.declaration.isNone)
        scope_.notImplemented(node, ofValue);
    return isValueAlone(scope_, argument, constant.get)
        ? Nullable!AttributeOwner.init
        : ofConstant(elaboration, constant.get).nullable;
}


// Whether the expression at `node`, which names `constant`, is only the value of
// it for D: that is so for a constant in parentheses, but not for a member of an
// enum.
private bool isValueAlone(
    in Scope scope_,
    in NodeIndex node,
    in imported!"snakebite.frontends.rules.samevalues".NamedConstant constant,
) @safe @nogc nothrow pure {
    return scope_.node(node).isInParentheses && !constant.isMemberOfEnum;
}


private AttributeOwner ofConstant(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.samevalues".NamedConstant constant,
) {
    const own = elaboration.scopeIn(constant.module_, constant.instance);
    return AttributeOwner(own, own.attributesOf(constant.declaration));
}


private enum ofValue = "the attributes of a value";


// Whether a value of an expression of the kind `kind` is one that no
// declaration has. dmd: "first argument is not a symbol".
private bool canNameNothing(in Node.Kind kind) @safe @nogc nothrow pure {
    final switch (kind) with (Node.Kind) {
        case integer, boolean, floating_, string_, null_, binary, unary, not,
                andAnd, orOr, arrayLiteral:
            return true;
        case basicType, obsoleteType, name, slot, lateName, moduleScope,
                instance, dot, index, slice, qualified, pointer, functionType,
                typeof_, vector, is_, traits, typeid_, new_, super_, fileName,
                lineNumber, dollar, mixedPart, functionLiteral, conditional,
                cast_, comma, call, assign, prefixStep, postfixStep, addressOf,
                dereference, namedArgument, successor, missing, parameter,
                parameterType, absent, plainName, typeKeyword, break_,
                continue_, breakTo, continueTo, goto_, gotoDefault,
                templateRecord, importedName, foreachForm, variableRecord,
                variable, uninitialized, compound, expression, if_, while_, do_,
                for_, switch_, finalSwitch, case_, caseRange, default_,
                gotoCase, label, foreach_, with_, return_, throw_, alias_,
                enumConstant,
                enumType, enumMember, aggregate, bases, field, template_,
                templateParameter, aliasAssign, staticVariable, staticIf,
                staticForeach, staticAssert, assert_, attribute, fullImport,
                message, expansion, templateMixin, scopeGuard, tryFinally:
            return false;
    }
}


// The type of the struct or the union that `base`, a variable or a part of one,
// is a value of or a pointer to. Null when `base` is something else.
private Nullable!Type typeOfPlace(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning base,
) {
    import snakebite.frontends.rules.aggregates: typeOfField;

    // Not `auto`, which is `const` here: each case gives it a value.
    Type type;
    if (base.isLocal)
        type = elaboration.locals[base.local].type;
    else if (base.isVariable)
        type = elaboration.variableAt(base.variable).type;
    else if (base.isField)
        type = typeOfField(elaboration, base);
    else if (base.isRuntime && base.hasAddress)
        type = base.runtimeType;
    else
        return Nullable!Type.init;
    if (elaboration.kindOf(type) == TypeTable.Kind.pointer)
        type = elaboration.nextOf(type);
    return elaboration.kindOf(type).isAggregate
        ? type.nullable
        : Nullable!Type.init;
}


// The member `name` of a value of the struct or the union `type`.
private Nullable!AttributeOwner ofMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in imported!"snakebite.frontends.syntax.numbers".IdentifierNumber name,
) {
    import snakebite.frontends.rules.properties: memberNamed;

    const meaning =
        memberNamed(elaboration, scope_, node, Meaning(type), name);
    // D can also look for a member of another type, or for a function.
    const isOwn = meaning.isField || meaning.isVariable || meaning.isSymbol
        || meaning.isFunction;
    if (!isOwn)
        scope_.notImplemented(node, ofValue);
    return ownerOf(elaboration, scope_, node, meaning);
}


// The member `name` of `enum_`, for the trait at `node`. Null for a property of
// the type, such as `max`.
private Nullable!AttributeOwner ofEnumMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type enum_,
    in imported!"snakebite.frontends.syntax.numbers".IdentifierNumber name,
) {
    const own = elaboration.scopeOfDeclared(enum_);
    foreach (ref member; elaboration.enumMembersOf(enum_))
        if (member.name == name)
            return AttributeOwner(own, AttributeIndex.init, member.node)
                .nullable;
    // It can also be a member of the type of the values.
    if (elaboration.kindOf(elaboration.valuesOf(enum_)).isAggregate)
        scope_.notImplemented(node, ofValue);
    return Nullable!AttributeOwner.init;
}


// The declaration that `meaning` is, for the trait at `node`. Null when it is
// not valid.
private Nullable!AttributeOwner ownerOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning meaning,
) {
    import snakebite.frontends.rules.names: isInStruct;

    final switch (meaning.kind) with (Meaning.Kind) {
        case none:
            return Nullable!AttributeOwner.init;
        case type:
            return ofType(elaboration, scope_, node, meaning.type).nullable;
        case field: {
            const field = elaboration.field(meaning.field);
            const own = elaboration.scopeOfMembers(field.owner);
            return AttributeOwner(own, own.attributesOf(field.node)).nullable;
        }
        case variable: {
            const variable = elaboration.variableAt(meaning.variable);
            const own = elaboration.scopeOf(variable);
            return AttributeOwner(own, own.attributesOf(variable.node)).nullable;
        }
        case local:
            return ofLocal(elaboration, meaning);
        case function_: {
            const own = elaboration
                .scopeOf(elaboration.functionAt(meaning.function_).instance);
            const attributes =
                elaboration.templateOf(own.instance).attributes;
            return AttributeOwner(own, attributes.lastUserAttribute).nullable;
        }
        case symbol: {
            const symbol = elaboration.symbolOf(meaning);
            // dmd prints a message for it.
            if (!symbol.isAlone && !elaboration.hasOneTemplate(symbol))
                scope_.notImplemented(node, "the attributes of overloads");
            const own = elaboration.scopeIn(symbol.module_, symbol.instance);
            const template_ = &own.template_(symbol.template_);
            // dmd wants a `this` for it here, and not for a function that is
            // directly in the struct.
            const isMethodOfTemplate = template_.isFunction
                && !template_.attributes.isStatic && !own.instance.isNone
                && !elaboration.templateOf(own.instance).hasMembers
                && isInStruct(elaboration, own, InstanceIndex.init);
            if (isMethodOfTemplate)
                scope_.notImplemented(
                    node,
                    "the attributes of a method of a template in a struct",
                );
            const last = template_.attributes.lastUserAttribute;
            return AttributeOwner(own, last).nullable;
        }
        // The attributes around a template are of the template.
        case container:
            return AttributeOwner.init.nullable;
        case sequence: {
            // dmd takes the first item.
            const items = elaboration.itemsOf(meaning);
            if (items.length == 0)
                scope_.notImplemented(node, "the attributes of no declaration");
            return ownerOf(elaboration, scope_, node, items[0]);
        }
        case value, constantWithFoldablePlace, runtime, runtimeWithFoldablePlace,
                runtimeSlice,
                runtimeOfEnum:
            scope_.notImplemented(node, ofValue);
        case module_:
            scope_.notImplemented(node, "the attributes of a module");
    }
}


private AttributeOwner ofType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case enum_, struct_, union_, class_, interface_: {
            const own = elaboration.scopeOfDeclared(type);
            const declaration = elaboration.declaredType(type).node;
            return AttributeOwner(own, own.attributesOf(declaration));
        }
        case basic, pointer, dynamicArray, staticArray, associativeArray,
                functionLiteral, function_, delegate_:
            return AttributeOwner.init;
        case parameter, placeholder:
            scope_.notImplemented(node, "the attributes of this type");
    }
}


// The variable or the parameter of a function that `meaning` is.
private Nullable!AttributeOwner ofLocal(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    const local = elaboration.locals[meaning.local];
    // dmd: "first argument is not a symbol".
    if (local.isThis)
        return Nullable!AttributeOwner.init;
    const own = elaboration.scopeOf(local.function_);
    if (!local.node.isNone)
        return AttributeOwner(own, own.attributesOf(local.node)).nullable;
    const template_ = elaboration.instance(local.function_).template_;
    foreach (parameter; own.calledWith(template_))
        if (own.node(parameter).memberSlot == local.slot)
            return AttributeOwner(own, AttributeIndex.init, parameter).nullable;
    return AttributeOwner.init.nullable;
}
