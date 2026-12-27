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
    if (scope_.node(node).attributeForm == Node.AttributeForm.message)
        return isMessage(elaboration, scope_, scope_.firstChild(node));
    if (!holdArguments(elaboration, scope_, node))
        return false;
    checkHeld(elaboration, scope_, node, held.first);
    return true;
}


// Stops when the declaration at `node`, whose last attribute is `last`, has one
// of the attributes of `core.attribute`: dmd gives some of them a meaning.
package void checkAttributes(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in AttributeIndex last,
) {
    if (last.isNone)
        return;
    scope held = elaboration.startHolding;
    if (holdUpTo(elaboration, scope_, last))
        checkHeld(elaboration, scope_, node, held.first);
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
        const isDeclared = meaning.isType
            && elaboration.kindOf(meaning.type).isDeclaredByName;
        if (!isDeclared)
            continue;
        const module_ = elaboration.scopeOfDeclared(meaning.type).module_;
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
    foreach (attribute; attributesIn(scope_, node))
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
private bool holdArguments(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.knownattributes: KnownAttributes;

    // Each round of a `static foreach` in a function can give a name in the
    // arguments another meaning.
    const isInFunction = !scope_.instance.isNone
        && elaboration.templateOf(scope_.instance).isFunction;
    if (isInFunction)
        return holdNewArguments(elaboration, scope_, node);
    const key = KnownAttributes.Key(scope_.module_, scope_.instance, node);
    const known = elaboration.knownAttributes.find(key);
    if (known != Meaning.unset) {
        elaboration.holdEach(known);
        return true;
    }
    const first = elaboration.numHeld;
    if (!holdNewArguments(elaboration, scope_, node))
        return false;
    // What only a test asks for is not what the program asks for: see `Origin`.
    // So the arguments are read again outside the test.
    if (elaboration.numTests == 0 && !scope_.isInTest)
        elaboration.knownAttributes.add(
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
    import snakebite.frontends.rules.requests: argumentMeaning;

    const canRun = scope_.node(node).attributeForm
        != Node.AttributeForm.ofEnumMember;
    foreach (argument; scope_.children(node)) {
        if (!canRun && !isKnownWithNoRun(elaboration, scope_, argument))
            scope_.notImplemented(argument, inEnumMember);
        const first = elaboration.numHeld;
        const arguments = argumentMeaning(elaboration, scope_, argument);
        if (!arguments.isValid) {
            stopAtNoValue(elaboration, scope_, argument);
            return false;
        }
        elaboration.holdEach(arguments);
        foreach (i; first .. elaboration.numHeld) {
            const meaning = elaboration.heldFrom(i)[0];
            const known = known(elaboration, scope_, argument, meaning);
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
    import snakebite.frontends.rules.compiletime: meaningOf;
    import std.algorithm.searching: all;

    with (Node.Kind) switch (scope_.node(node).kind) {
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
        default:
            // A type, or a declaration.
            const meaning = meaningOf(elaboration, scope_, node);
            return meaning.isValid && !meaning.isValue && !meaning.isRuntime;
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


// `meaning`, which is what the argument at `node` or an item of it means, or
// its value: D wants one at compile time.
private Meaning known(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning meaning,
) {
    import snakebite.frontends.rules.checking: ofLocal, stopAtRuntime;
    import snakebite.frontends.rules.variables: ofVariable;

    if (meaning.isVariable)
        return ofVariable(elaboration, scope_, meaning.variable, node);
    if (meaning.isLocal) {
        const local = elaboration.locals[meaning.local];
        const hasValue = !local.constant.isNull || !local.initializer.isNone;
        return hasValue
            ? ofLocal(elaboration, scope_, meaning, node)
            : Meaning.invalid;
    }
    // dmd: "cannot be read at compile time".
    if (meaning.isField)
        return Meaning.invalid;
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
    scope held = elaboration.startHolding;
    const first = held.first;
    return holdAttributes(elaboration, owner.get)
        ? elaboration.ofSequence(elaboration.heldFrom(first))
        : Meaning.invalid;
}


// A declaration, as far as its attributes need it.
private struct Attributed {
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
    in Attributed declaration,
) {
    const scope_ = declaration._scope;
    if (!declaration._node.isNone)
        foreach (attribute; attributesIn(scope_, declaration._node))
            if (!holdArguments(elaboration, scope_, attribute))
                return false;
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
    const around = instance.isNone
        ? elaboration.scopeOf(scope_.module_)
        : elaboration.scopeOf(instance);
    return holdArguments(elaboration, around, attribute.node);
}


// The declaration that the expression at `argument` names, for the trait at
// `node`. Null when dmd says that the expression names nothing.
private Nullable!Attributed ownerAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in NodeIndex argument,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.entities: isMember, memberAsked;
    import snakebite.frontends.rules.samevalues: constantIn, namedConstantAt;

    const meaning = meaningOf(elaboration, scope_, argument);
    const isOfValue = meaning.isValue || meaning.isRuntime
        || meaning.kind == Meaning.Kind.runtimeOfEnum;
    if (!isOfValue)
        return ownerOf(elaboration, scope_, node, meaning);
    if (isMember(scope_, argument)) {
        const asked = memberAsked(elaboration, scope_, argument);
        if (asked.isNull)
            return Nullable!Attributed.init;
        const base = meaningOf(elaboration, scope_, asked.get.base);
        if (base.isType && elaboration.kindOf(base.type)
                == TypeTable.Kind.enum_)
            return ofEnumMember(elaboration, base.type, asked.get.name)
                .nullable;
        const type = typeOfPlace(elaboration, base);
        const holder = type.isNull ? base : Meaning(type.get);
        const constant = constantIn(elaboration, holder, asked.get.name);
        if (!constant.isNull)
            return ofConstant(elaboration, constant.get).nullable;
        if (type.isNull)
            scope_.notImplemented(node, ofValue);
        return ofMember(elaboration, scope_, node, type.get, asked.get.name);
    }
    if (canNameNothing(scope_.node(argument).kind))
        return Nullable!Attributed.init;
    const constant = namedConstantAt(elaboration, scope_, argument);
    if (constant.isNull || constant.get.declaration.isNone)
        scope_.notImplemented(node, ofValue);
    return ofConstant(elaboration, constant.get).nullable;
}


private Attributed ofConstant(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.samevalues".NamedConstant constant,
) {
    const own = constant.instance.isNone
        ? elaboration.scopeOf(constant.module_)
        : elaboration.scopeOf(constant.instance);
    return Attributed(own, own.attributesOf(constant.declaration));
}


private enum ofValue = "the attributes of a value";


// Whether a value of an expression of the kind `kind` is one that no
// declaration has. dmd: "first argument is not a symbol".
private bool canNameNothing(in Node.Kind kind) @safe @nogc nothrow pure {
    with (Node.Kind) switch (kind) {
        case integer, boolean, floating_, string_, null_, binary, unary, not,
                andAnd, orOr, arrayLiteral:
            return true;
        default:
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
private Nullable!Attributed ofMember(Lookup)(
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


private Attributed ofEnumMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type enum_,
    in imported!"snakebite.frontends.syntax.numbers".IdentifierNumber name,
) {
    const own = elaboration.scopeOfDeclared(enum_);
    foreach (ref member; elaboration.enumMembersOf(enum_))
        if (member.name == name)
            return Attributed(own, AttributeIndex.init, member.node);
    // A property of the type, such as `max`.
    return Attributed.init;
}


// The declaration that `meaning` is, for the trait at `node`. Null when it is
// not valid.
private Nullable!Attributed ownerOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning meaning,
) {
    import snakebite.frontends.rules.names: isInStruct;

    final switch (meaning.kind) with (Meaning.Kind) {
        case none:
            return Nullable!Attributed.init;
        case type:
            return ofType(elaboration, scope_, node, meaning.type).nullable;
        case field: {
            const field = elaboration.field(meaning.field);
            const own = elaboration.scopeOfMembers(field.owner);
            return Attributed(own, own.attributesOf(field.node)).nullable;
        }
        case variable: {
            const variable = elaboration.variableAt(meaning.variable);
            const own = elaboration.scopeOf(variable);
            return Attributed(own, own.attributesOf(variable.node)).nullable;
        }
        case local:
            return ofLocal(elaboration, meaning);
        case function_: {
            const own = elaboration
                .scopeOf(elaboration.functionAt(meaning.function_).instance);
            const attributes =
                elaboration.templateOf(own.instance).attributes;
            return Attributed(own, attributes.lastUser).nullable;
        }
        case symbol: {
            const symbol = elaboration.symbolOf(meaning);
            // dmd prints a message for it.
            if (!symbol.isAlone && !elaboration.hasOneTemplate(symbol))
                scope_.notImplemented(node, "the attributes of overloads");
            const own = symbol.instance.isNone
                ? elaboration.scopeOf(symbol.module_)
                : elaboration.scopeOf(symbol.instance);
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
            return Attributed(own, template_.attributes.lastUser).nullable;
        }
        // The attributes around a template are of the template.
        case container:
            return Attributed.init.nullable;
        case sequence: {
            // dmd takes the first item.
            const items = elaboration.itemsOf(meaning);
            if (items.length == 0)
                scope_.notImplemented(node, "the attributes of no declaration");
            return ownerOf(elaboration, scope_, node, items[0]);
        }
        case value, runtime, runtimeOfEnum:
            scope_.notImplemented(node, ofValue);
        case module_:
            scope_.notImplemented(node, "the attributes of a module");
    }
}


private Attributed ofType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case enum_, struct_, union_, class_: {
            const own = elaboration.scopeOfDeclared(type);
            const declaration = elaboration.declaredType(type).node;
            return Attributed(own, own.attributesOf(declaration));
        }
        case basic, pointer, dynamicArray, staticArray, associativeArray,
                functionLiteral, function_:
            return Attributed.init;
        case parameter, placeholder:
            scope_.notImplemented(node, "the attributes of this type");
    }
}


// The variable or the parameter of a function that `meaning` is.
private Nullable!Attributed ofLocal(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    const local = elaboration.locals[meaning.local];
    // dmd: "first argument is not a symbol".
    if (local.isThis)
        return Nullable!Attributed.init;
    const own = elaboration.scopeOf(local.function_);
    if (!local.node.isNone)
        return Attributed(own, own.attributesOf(local.node)).nullable;
    const template_ = elaboration.instance(local.function_).template_;
    foreach (parameter; own.calledWith(template_))
        if (own.node(parameter).memberSlot == local.slot)
            return Attributed(own, AttributeIndex.init, parameter).nullable;
    return Attributed.init.nullable;
}
