module snakebite.frontends.rules.traits;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Reads, Scope;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning;
import snakebite.frontends.rules.typeconversions: isArithmetic;
import snakebite.frontends.rules.typetable: isClassOrInterface, Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Children, FunctionAttributes, isFloating, isNonRealFloating,
    isRealFloating,
    Template;
import std.typecons: nullable, Nullable;


// The answer of the `__traits` at `node`.
package Meaning traitsMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.attributes: attributesMeaning;
    import snakebite.frontends.rules.membertraits:
        declaredName, memberNames, parentOf;
    import snakebite.frontends.rules.checking: readMeaning;
    import snakebite.frontends.syntax.restored: setUntilEnd;
    import std.conv: text;

    const outerIsInOperand = elaboration.isInOperand.setUntilEnd(true);
    const nameNode = scope_.firstChild(node);
    const name = scope_.identifierAt(nameNode);
    const arguments = scope_.childrenAfter(node, nameNode);
    // The names of the source are not a closed set.
    switch (name.value) with (Identifiers.WellKnown) {
        case compiles_.value:
            return compiles(elaboration, scope_, arguments);
        case isSame_.value:
            return areSame(elaboration, scope_, arguments);
        case isTemplate_.value: {
            const meaning = onlyOf(elaboration, scope_, arguments);
            return meaning.isValid
                ? Meaning.ofBool(hasTemplate(elaboration, meaning))
                : meaning;
        }
        case getAliasThis_.value:
            return aliasThis(elaboration, scope_, node, arguments);
        case getMember_.value:
            return readMeaning(elaboration, scope_, node);
        case hasMember_.value:
            return hasNamed(elaboration, scope_, node, arguments);
        case allMembers_.value, derivedMembers_.value: {
            // Only a class has members of another type.
            const meaning = onlyOf(elaboration, scope_, arguments);
            return meaning.isValid
                ? memberNames(elaboration, scope_, node, meaning)
                : meaning;
        }
        case identifier_.value: {
            // dmd takes the first item of a sequence.
            const meaning = firstOf(elaboration, scope_, arguments);
            return declaredName(elaboration, scope_, node, meaning);
        }
        case parent_.value: {
            const meaning = onlyOf(elaboration, scope_, arguments);
            return parentOf(elaboration, scope_, node, meaning);
        }
        case isArithmetic_.value:
            return each!isArithmeticType(elaboration, scope_, node, arguments);
        case isFloating_.value:
            return each!isFloatingType(elaboration, scope_, node, arguments);
        case isIntegral_.value:
            return each!isIntegralType(elaboration, scope_, node, arguments);
        case isUnsigned_.value:
            return each!isUnsignedType(elaboration, scope_, node, arguments);
        case isScalar_.value:
            return each!isScalarType(elaboration, scope_, node, arguments);
        case isStaticArray_.value:
            return each!isStaticArray(elaboration, scope_, node, arguments);
        case isAssociativeArray_.value:
            return each!isAssociativeArray(
                elaboration,
                scope_,
                node,
                arguments,
            );
        case isAbstractClass_.value:
            return each!isAbstractClass(
                elaboration,
                scope_,
                node,
                arguments,
            );
        case isFinalClass_.value:
            return each!isFinalClassType(
                elaboration,
                scope_,
                node,
                arguments,
            );
        case getLinkage_.value: {
            import snakebite.frontends.rules.strings: textMeaning;

            demandClass(elaboration, scope_, node, arguments);
            // `canBeOfAggregate` stops at a class of another linkage.
            return textMeaning(elaboration, "D");
        }
        case isCOMClass_.value:
            // Only an interface makes a class one of COM, and here no class
            // has an interface.
            demandClass(elaboration, scope_, node, arguments);
            return Meaning.ofBool(false);
        case classInstanceSize_.value:
            return instanceSize(elaboration, scope_, arguments);
        case isAbstractFunction_.value:
            return ofMethod!isAbstractMethod(elaboration, scope_, arguments);
        case isFinalFunction_.value:
            return ofMethod!isFinalMethod(elaboration, scope_, arguments);
        case isOverrideFunction_.value:
            return ofMethod!isOverrideMethod(elaboration, scope_, arguments);
        case isVirtualFunction_.value:
            return ofMethod!isVirtualFunction(elaboration, scope_, arguments);
        case isVirtualMethod_.value:
            return ofMethod!isVirtualMethod(elaboration, scope_, arguments);
        case isDisabled_.value: {
            const meaning = onlyOf(elaboration, scope_, arguments);
            return meaning.isValid
                ? Meaning.ofBool(isDisabled(elaboration, meaning))
                : meaning;
        }
        case isFuture_.value:
            return futureOf(elaboration, scope_, arguments);
        case isLazy_.value, isOut_.value, isRef_.value: {
            const meaning = onlyOf(elaboration, scope_, arguments);
            if (meaning.isLocal)
                scope_.notImplemented(node, "this trait of a variable");
            return meaning.isValid ? Meaning.ofBool(false) : meaning;
        }
        case isStaticFunction_.value: {
            const meaning = onlyOf(elaboration, scope_, arguments);
            if (!meaning.isValid)
                return meaning;
            return Meaning.ofBool(
                isFunction(elaboration, meaning)
                    && !isNested(elaboration, scope_, node, meaning),
            );
        }
        case isNested_.value: {
            const meaning = onlyOf(elaboration, scope_, arguments);
            const canBeNested = isFunction(elaboration, meaning)
                || hasMembers(elaboration, meaning);
            if (!canBeNested)
                return Meaning.invalid;
            return Meaning.ofBool(
                isNested(elaboration, scope_, node, meaning),
            );
        }
        case isCopyable_.value:
            return lifetime(
                elaboration,
                scope_,
                node,
                arguments,
                Lifetime.copy,
            );
        case isPOD_.value:
            return lifetime(
                elaboration,
                scope_,
                node,
                arguments,
                Lifetime.plain,
            );
        case hasCopyConstructor_.value:
            return lifetime(
                elaboration,
                scope_,
                node,
                arguments,
                Lifetime.copyConstructor,
            );
        case hasPostblit_.value:
            return lifetime(
                elaboration,
                scope_,
                node,
                arguments,
                Lifetime.postblit,
            );
        case needsDestruction_.value:
            return lifetime(
                elaboration,
                scope_,
                node,
                arguments,
                Lifetime.destruction,
            );
        case getAttributes_.value:
            return attributesMeaning(elaboration, scope_, node, arguments);
        case isZeroInit_.value: {
            const meaning = onlyOf(elaboration, scope_, arguments);
            if (!meaning.isType)
                return Meaning.invalid;
            return Meaning.ofBool(
                startsAsZero(elaboration, scope_, node, meaning.type),
            );
        }
        default:
            scope_.notImplemented(
                node,
                text("`__traits(", elaboration.spellingOf(name), ")`"),
            );
    }
}


private Meaning compiles(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    import snakebite.frontends.rules.checking: checkedMeaning, uncalledMeaning;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.mixins: unmixed;
    import snakebite.frontends.rules.requests: isNamedValid;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    const outer = elaboration.numTests.setUntilEnd(elaboration.numTests + 1);
    const inside = scope_.reading(Reads.all).inTest;
    foreach (written; arguments.save) {
        const argument = unmixed(elaboration, inside, written);
        if (argument.isNone)
            return Meaning.ofBool(false);
        const function_ = uncalledMeaning(elaboration, inside, argument);
        if (function_ != Meaning.unset) {
            if (!isNamedValid(elaboration, function_))
                return Meaning.ofBool(false);
            continue;
        }
        // The operands need no value that is known at compile time.
        const isLogical = scope_.node(argument).isLogical;
        const meaning = isLogical
            ? checkedMeaning(elaboration, inside, argument)
            : meaningOf(elaboration, inside, argument);
        if (!meaning.isValid
                || isRefusedName(elaboration, inside, meaning, argument))
            return Meaning.ofBool(false);
    }
    return Meaning.ofBool(!arguments.empty);
}


// What the argument means of a trait that has one, or `Meaning.invalid`. A
// sequence is as many arguments as it has items.
private Meaning onlyOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    scope held = elaboration.startHolding;
    const first = held.first;
    if (!holdArguments(elaboration, scope_, arguments))
        return Meaning.invalid;
    const items = elaboration.heldFrom(first);
    return items.length == 1 ? items[0] : Meaning.invalid;
}


// What the one argument in the source means, or its first item when it is a
// sequence. `Meaning.invalid` when the source has not one argument.
private Meaning firstOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    import std.range: walkLength;

    if (arguments.save.walkLength != 1)
        return Meaning.invalid;
    const meaning = namedMeaning(elaboration, scope_, arguments.front);
    if (!meaning.isSequence)
        return meaning;
    const items = elaboration.itemsOf(meaning);
    if (items.length == 0)
        scope_.notImplemented(arguments.front, "a trait of an empty sequence");
    return items[0];
}


// The type that is the one argument of a trait, or null.
private Nullable!Type onlyTypeOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    const meaning = onlyOf(elaboration, scope_, arguments);
    return meaning.isType ? meaning.type.nullable : Nullable!Type.init;
}


// What dmd does to copy or to destroy a value.
private enum Lifetime {
    destruction,
    postblit,
    copyConstructor,
    copy,
    plain,
}


// Whether D has `asked` for a value of the type that is the one argument.
private Meaning lifetime(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Children arguments,
    in Lifetime asked,
) {
    import snakebite.frontends.rules.aggregates: hasDisabledPostblit, isPlain;
    import snakebite.frontends.rules.completeness: demandDeclared;
    import snakebite.frontends.rules.layouts:
        aggregateIn, isOfFunctions, missingFor;

    const type = onlyTypeOf(elaboration, scope_, arguments);
    if (type.isNull)
        return Meaning.invalid;
    demandDeclared(elaboration, scope_, node, type.get);
    const isSimple = isPlain(elaboration, type.get);
    if (!isSimple && !isOfFunctions(elaboration, type.get))
        scope_.notImplemented(node, missingFor(elaboration, type.get));
    final switch (asked) with (Lifetime) {
        case destruction:
            return Meaning.ofBool(!isSimple
                && aggregateIn(elaboration, type.get).hasDestructor);
        case postblit:
            return Meaning.ofBool(!isSimple
                && aggregateIn(elaboration, type.get).hasPostblit);
        // The functions have no value of a type with one.
        case copyConstructor:
            return Meaning.ofBool(false);
        case copy:
            return Meaning.ofBool(
                isSimple || !hasDisabledPostblit(elaboration, type.get),
            );
        case plain:
            return Meaning.ofBool(isSimple);
    }
}


// Whether one of the declarations that `meaning` stands for is a template.
private bool hasTemplate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    if (!meaning.isSymbol)
        return false;
    const symbol = elaboration.symbolOf(meaning);
    const scope_ = elaboration.scopeOf(symbol.module_);
    // Not `auto`, which is `const` here: the loop goes to the next overload.
    TemplateIndex each = symbol.template_;
    do {
        const template_ = scope_.template_(each);
        if (template_.form != Template.Form.function_)
            return true;
        each = template_.nextOverload;
    } while (!symbol.isAlone && !each.isNone);
    return false;
}


// Whether `meaning` is a function. For a name with overloads D asks about the
// first one.
private bool isFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    if (isLiteral(elaboration, meaning))
        return true;
    if (!meaning.isSymbol)
        return meaning.isFunction;
    const symbol = elaboration.symbolOf(meaning);
    return elaboration.scopeOf(symbol.module_).template_(symbol.template_)
        .form == Template.Form.function_;
}


// Whether D refuses the use at `node` of `meaning`, because it is the name alone
// of a function with `@disable` and with no overload.
package bool isRefusedName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning meaning,
    in NodeIndex node,
) {
    pragma(inline, true);

    return meaning.isSymbol && scope_.node(node).isIdentifier
        && elaboration.hasOneTemplate(elaboration.symbolOf(meaning))
        && isDisabled(elaboration, meaning);
}


// Whether the source declares the function `meaning` with `@disable`. For a
// name with overloads D asks about the first one, and a template is no
// function.
private bool isDisabled(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    return functionHas!(attributes => attributes.isDisabled)(
        elaboration, meaning,
    );
}


private Meaning futureOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    scope held = elaboration.startHolding;
    const first = held.first;
    if (!holdArguments(elaboration, scope_, arguments))
        return Meaning.invalid;
    const numArguments = elaboration.heldFrom(first).length;
    foreach (i; 0 .. numArguments) {
        const meaning = elaboration.heldFrom(first)[i];
        if (!functionHas!(attributes => attributes.isFuture)(
                elaboration, meaning))
            return Meaning.ofBool(false);
    }
    return Meaning.ofBool(numArguments != 0);
}


private bool functionHas(alias has, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    if (meaning.isFunction) {
        const instance = elaboration.functionAt(meaning.function_).instance;
        return has(elaboration.templateOf(instance).attributes);
    }
    if (!meaning.isSymbol)
        return false;
    const symbol = elaboration.symbolOf(meaning);
    const template_ = &elaboration.scopeOf(symbol.module_)
        .template_(symbol.template_);
    return template_.form == Template.Form.function_
        && has(template_.attributes);
}


// Stops when the one argument of the trait at `node` is not a class.
private void demandClass(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Children arguments,
) {
    const type = onlyTypeOf(elaboration, scope_, arguments);
    if (type.isNull || elaboration.kindOf(type.get) != TypeTable.Kind.class_)
        scope_.notImplemented(node, "this trait of what is not a class");
}


private Meaning instanceSize(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    import snakebite.frontends.rules.layouts: layoutOfObject;
    import snakebite.frontends.rules.meanings: TypedValue;

    const meaning = onlyOf(elaboration, scope_, arguments);
    if (!meaning.isType || !elaboration.kindOf(meaning.type).isClassOrInterface)
        return Meaning.invalid;
    const size = layoutOfObject(elaboration, meaning.type).size;
    return elaboration.ofValue(TypedValue(Type(BasicType.ulong_), size));
}


private bool isAbstractClass(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.classes: isAbstract;

    return elaboration.kindOf(type).isClassOrInterface
        && isAbstract(elaboration, type);
}


private bool isFinalClassType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.classes: isFinalClass;

    return elaboration.kindOf(type).isClassOrInterface
        && isFinalClass(elaboration, type);
}


// A function in the declaration of a class or an interface. It is no instance
// of a template.
private struct Method {
    // The class or the interface.
    private Type owner;
    private Scope scope_;
    private TemplateIndex template_;

    private ref const(FunctionAttributes) attributes() const return scope
        @safe @nogc nothrow pure
    {
        return scope_.template_(template_).attributes;
    }
}


// Whether `isOne` says yes to the one argument. D says no for what is no
// function of a class.
private Meaning ofMethod(alias isOne, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    const meaning = onlyOf(elaboration, scope_, arguments);
    if (!meaning.isValid)
        return meaning;
    const method = methodOf(elaboration, meaning);
    return Meaning.ofBool(!method.isNull && isOne(elaboration, method.get));
}


// The function of a class that `meaning` is, or null. For a name with
// overloads D asks about the first one.
private Nullable!Method methodOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    import snakebite.frontends.rules.aggregates: aggregateOfMembers;

    const isFound = !isLiteral(elaboration, meaning)
        && isFunction(elaboration, meaning);
    if (!isFound)
        return Nullable!Method.init;
    Method method;
    InstanceIndex outer;
    if (meaning.isFunction) {
        const index = elaboration.functionAt(meaning.function_).instance;
        const instance = elaboration.instance(index);
        outer = instance.outer;
        method.scope_ = elaboration.scopeOf(index);
        method.template_ = instance.template_;
    } else {
        const symbol = elaboration.symbolOf(meaning);
        outer = symbol.instance;
        method.scope_ = elaboration.scopeOf(symbol.module_);
        method.template_ = symbol.template_;
    }
    const owner = aggregateOfMembers(elaboration, outer);
    const isOfClass = !owner.isNull
        && elaboration.kindOf(owner.get).isClassOrInterface
        && method.scope_.template_(method.template_).form
            == Template.Form.function_;
    if (!isOfClass)
        return Nullable!Method.init;
    method.owner = owner.get;
    return method.nullable;
}


private bool isAbstractMethod(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Method method,
) {
    // D says it of each function of an interface, also of one with a body.
    return method.attributes.isAbstract
        || elaboration.kindOf(method.owner) == TypeTable.Kind.interface_;
}


private bool isFinalMethod(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Method method,
) {
    import snakebite.frontends.rules.classes: isFinalClass;

    return method.attributes.isFinal || isFinalClass(elaboration, method.owner);
}


private bool isOverrideMethod(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Method method,
) {
    return method.attributes.isOverride;
}


private bool isVirtualFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Method method,
) {
    import snakebite.frontends.rules.classes: isVirtual;

    const isOfInterface =
        elaboration.kindOf(method.owner) == TypeTable.Kind.interface_;
    return isVirtual(method.scope_, method.template_)
        && !(isOfInterface && isFinalMethod(elaboration, method));
}


private bool isVirtualMethod(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Method method,
) {
    import snakebite.frontends.rules.classes: methodsOf;
    import std.algorithm.searching: any;

    if (!isVirtualFunction(elaboration, method))
        return false;
    if (!isFinalMethod(elaboration, method))
        return true;
    // A `final` function is in the table only when it replaces another one.
    return isOverrideMethod(elaboration, method)
        || methodsOf(elaboration, method.owner).any!((index) {
            const instance = elaboration.functionAt(index).instance;
            return elaboration.instance(instance).template_ == method.template_
                && elaboration.scopeOf(instance).module_
                    == method.scope_.module_;
        });
}


// Whether `meaning` is a function literal.
private bool isLiteral(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    return meaning.isValue && elaboration.kindOf(
        elaboration.valueOf(meaning).type,
    ) == TypeTable.Kind.functionLiteral;
}


private bool hasMembers(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    static import snakebite.frontends.rules.typetable;

    return meaning.isType && snakebite.frontends.rules.typetable
        .hasMembers(elaboration.kindOf(meaning.type));
}


// Whether the function or the aggregate `meaning` uses, or can use, the
// variables of a function around it. An argument of an instance around another
// one can be from a function too.
private bool isNested(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning meaning,
) {
    import snakebite.frontends.rules.arguments: instanceAround;

    if (isLiteral(elaboration, meaning)) {
        const type = elaboration.valueOf(meaning).type;
        checkIsNoDelegate(elaboration, scope_, node, type);
        return false;
    }
    if (!instanceAround(elaboration, meaning).isNone || meaning.isFunction)
        scope_.notImplemented(node, "this trait of what is in a template");
    return false;
}


// Stops when the function literal that has `type` is in a function: it is a
// delegate when it uses a variable of that function.
private void checkIsNoDelegate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    // Not `auto`, which is `const` here: the loop goes out.
    InstanceIndex around = elaboration.declaredType(type).instance;
    while (!around.isNone) {
        if (elaboration.templateOf(around).isFunction)
            scope_.notImplemented(node, "this trait of a function literal");
        around = elaboration.instance(around).outer;
    }
}


// Whether the first argument of the trait at `node` has the member whose name
// is the string that is the second one.
private Meaning hasNamed(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Children arguments,
) {
    import snakebite.frontends.rules.membertraits: hasMember;

    scope held = elaboration.startHolding;
    const first = held.first;
    if (!holdArguments(elaboration, scope_, arguments))
        return Meaning.invalid;
    enum numArguments = 2;
    const items = elaboration.heldFrom(first);
    return items.length == numArguments
        ? hasMember(elaboration, scope_, node, items[0], items[1])
        : Meaning.invalid;
}


private bool isArithmeticType(ref const TypeTable types, in Type type)
    @safe @nogc nothrow pure
{
    return type.isBasic && type.basic.isArithmetic;
}


private bool isFloatingType(ref const TypeTable types, in Type type)
    @safe @nogc nothrow pure
{
    return type.isBasic && type.basic.isFloating;
}


private bool isIntegralType(ref const TypeTable types, in Type type)
    @safe @nogc nothrow pure
{
    return isArithmeticType(types, type) && !type.basic.isFloating;
}


private bool isUnsignedType(ref const TypeTable types, in Type type)
    @safe @nogc nothrow pure
{
    import snakebite.frontends.rules.types: factsOf;

    return isIntegralType(types, type) && type.basic.factsOf.isUnsigned;
}


private bool isScalarType(ref const TypeTable types, in Type type)
    @safe @nogc nothrow pure
{
    // The type of a function literal is a pointer.
    const kind = types.kindOf(type);
    return isArithmeticType(types, type) || kind == TypeTable.Kind.pointer
        || kind == TypeTable.Kind.functionLiteral;
}


private bool isStaticArray(ref const TypeTable types, in Type type)
    @safe @nogc nothrow pure
{
    return types.kindOf(type) == TypeTable.Kind.staticArray;
}


private bool isAssociativeArray(ref const TypeTable types, in Type type)
    @safe @nogc nothrow pure
{
    return types.kindOf(type) == TypeTable.Kind.associativeArray;
}


// Whether `isOne` says yes to the type of each argument. An enum is asked
// about as the type of its values. With no arguments the answer is no.
private Meaning each(alias isOne, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Children arguments,
) {
    scope held = elaboration.startHolding;
    const first = held.first;
    if (!holdArguments(elaboration, scope_, arguments))
        return Meaning.invalid;
    const numArguments = elaboration.heldFrom(first).length;
    foreach (i; 0 .. numArguments) {
        const meaning = elaboration.heldFrom(first)[i];
        const own = typeOfArgument(elaboration, meaning);
        if (own.isNull)
            return Meaning.ofBool(false);
        const type = elaboration.valuesOf(own.get);
        if (!isOne(elaboration, type))
            return Meaning.ofBool(false);
        if (elaboration.kindOf(type) == TypeTable.Kind.functionLiteral)
            checkIsNoDelegate(elaboration, scope_, node, type);
    }
    return Meaning.ofBool(numArguments != 0);
}


// The type that a trait of a type asks about: `meaning` itself or the type of
// the value that it is. Null when it is neither.
private Nullable!Type typeOfArgument(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    import snakebite.frontends.rules.aggregates: typeOfField;

    final switch (meaning.kind) with (Meaning.Kind) {
        case type:
            return meaning.type.nullable;
        case value:
            return elaboration.valueOf(meaning).type.nullable;
        case local:
            return elaboration.locals[meaning.local].type.nullable;
        case runtime, runtimeSlice, uniqueRuntime:
            return meaning.runtimeType.nullable;
        case field:
            return typeOfField(elaboration, meaning).nullable;
        case variable:
            return Nullable!Type(
                elaboration.variableAt(meaning.variable).type,
            );
        case none, symbol, sequence, function_, runtimeOfEnum, container,
                module_:
            return Nullable!Type.init;
    }
}


// Holds what the arguments mean, with each sequence as its items. The result
// says whether they are valid.
private bool holdArguments(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    foreach (argument; arguments.save) {
        const meaning = namedMeaning(elaboration, scope_, argument);
        if (!meaning.isValid)
            return false;
        elaboration.holdEach(meaning);
    }
    return true;
}


// What the argument of a trait at `node` means. It is not valid when it names a
// function whose body, which gives the type of the result, is not valid.
private Meaning namedMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.requests: isNamedValid;

    const meaning = meaningOf(elaboration, scope_, node);
    return isNamedValid(elaboration, meaning) ? meaning : Meaning.invalid;
}


private Meaning areSame(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Children arguments,
) {
    import snakebite.frontends.rules.samevalues: areSameValues;

    // `auto`: it goes to the second argument and past it.
    auto nodes = arguments.save;
    if (nodes.empty)
        return Meaning.invalid;
    const firstNode = nodes.front;
    nodes.popFront;
    if (nodes.empty)
        return Meaning.invalid;
    const secondNode = nodes.front;
    nodes.popFront;
    if (!nodes.empty)
        return Meaning.invalid;

    const first = namedMeaning(elaboration, scope_, firstNode);
    const second = namedMeaning(elaboration, scope_, secondNode);
    if (!first.isValid || !second.isValid)
        return Meaning.invalid;
    if (elaboration.isImportedTwice(first)
            || elaboration.isImportedTwice(second))
        scope_.notImplemented(
            firstNode,
            "`__traits(isSame)` of a template that two imports name",
        );
    if (areEqualButForQualifiers(elaboration, first, second))
        scope_.notImplemented(
            firstNode,
            "`__traits(isSame)` of values whose types have other qualifiers",
        );
    if (!first.isSequence && !second.isSequence)
        return Meaning.ofBool(
            isSameDeclaration(first, second) && (!first.isValue
                || areSameValues(elaboration, scope_, firstNode, secondNode)),
        );

    // D compares the items of a sequence, so one item is the sequence.
    scope held = elaboration.startHolding;
    const start = held.first;
    elaboration.holdEach(first);
    const numItems = elaboration.numHeld - start;
    elaboration.holdEach(second);
    if (elaboration.numHeld - start != numItems + numItems)
        return Meaning.ofBool(false);
    foreach (i; 0 .. numItems) {
        const item = elaboration.heldFrom(start)[i];
        const other = elaboration.heldFrom(start)[numItems + i];
        const isSame = isSameDeclaration(item, other)
            || areEqualButForQualifiers(elaboration, item, other);
        if (!isSame)
            return Meaning.ofBool(false);
        if (item.isValue)
            scope_.notImplemented(
                secondNode,
                "`__traits(isSame)` of a sequence with a value",
            );
    }
    return Meaning.ofBool(true);
}


// Whether `first` and `second` are the same. The qualifiers that the source
// names a field with are no part of the field.
private bool isSameDeclaration(in Meaning first, in Meaning second)
    @safe @nogc nothrow pure
{
    return first == second || (first.isField && second.isField
        && first.field == second.field);
}


// Whether only the qualifiers of their types make the values `first` and
// `second` different. dmd takes a `const(int)` for an `int` here, but not a
// `const(S)` for the struct `S`.
private bool areEqualButForQualifiers(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning first,
    in Meaning second,
) {
    if (!first.isValue || !second.isValue || first == second)
        return false;
    const one = elaboration.valueOf(first);
    const other = elaboration.valueOf(second);
    return one.bits == other.bits
        && one.type.unqualified == other.type.unqualified;
}


private Meaning aliasThis(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Children arguments,
) {
    import snakebite.frontends.rules.aggregates:
        aliasThisField, aliasThisSlot, demandFields;
    import snakebite.frontends.rules.declarations: memberAt;
    import snakebite.frontends.rules.strings: textMeaning;
    import snakebite.frontends.syntax.representation: AliasParts;

    const meaning = onlyOf(elaboration, scope_, arguments);
    if (!meaning.isValid)
        return meaning;
    if (meaning.isType && hasMembers(elaboration, meaning)) {
        const type = meaning.type;
        demandFields(elaboration, type);
        if (!aliasThisField(elaboration, type).isNone) {
            const own = elaboration.scopeOfMembers(type);
            const declaration = memberAt(
                elaboration, own, aliasThisSlot(elaboration, type),
            );
            if (declaration.isNone)
                scope_.notImplemented(node, "the name of a conditional alias");
            const target = own.parts!AliasParts(declaration).value;
            const name = elaboration.spellingOf(own.identifierAt(target));
            const item = textMeaning(elaboration, name);
            return elaboration.ofSequence([item]);
        }
    }
    return elaboration.ofSequence(/*items*/ null);
}


// Whether each byte of the initial value of `type` is zero.
package bool startsAsZero(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.enums: firstValueOf;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            // dmd says no for the types of `null` and of no value too.
            return !type.basic.isFloating && type.basic != BasicType.char_
                && type.basic != BasicType.wchar_
                && type.basic != BasicType.dchar_
                && type.basic != BasicType.null_
                && type.basic != BasicType.noreturn_;
        case pointer, delegate_, dynamicArray, associativeArray, class_,
                interface_:
            return true;
        case staticArray: {
            // dmd reads an enum in an array as the type of its values, also
            // when the first member of the enum is not zero.
            // `auto`: the loop goes to the
            // innermost element.
            auto element = elaboration.nextOf(type);
            while (elaboration.kindOf(element) == staticArray
                    || elaboration.kindOf(element) == enum_)
                element = elaboration.nextOf(element);
            return startsAsZero(elaboration, scope_, node, element);
        }
        case enum_: {
            const first = firstValueOf(elaboration, type);
            const base = elaboration.nextOf(type);
            if (!first.isValue || !base.isBasic
                    || base.basic.isNonRealFloating)
                scope_.notImplemented(node, "the initial value of this enum");
            // dmd asks for the truth of the value, so -0.0 is zero here.
            const bits = elaboration.valueOf(first).bits;
            return base.basic.isRealFloating
                ? elaboration.realOf(bits) == 0
                : bits == 0;
        }
        case struct_, union_:
            return hasZeroFields(elaboration, scope_, node, type);
        case functionLiteral, function_, parameter, placeholder:
            scope_.notImplemented(node, "the initial value of this type");
    }
}


// As `startsAsZero`, for the struct or the union `type`: `zeroInit` of dmd.
private bool hasZeroFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: demandFields, initialOf;
    import snakebite.frontends.syntax.representation: isIntegerOrVoid;
    import std.math.traits: isIdentical;

    const own = elaboration.scopeOfMembers(type);
    foreach (index; demandFields(elaboration, type).declared) {
        const field = elaboration.field(index);
        // Not `const`: each kind of value decides it.
        auto isZero = false;
        if (own.isAbsent(field.initializer))
            isZero = startsAsZero(elaboration, scope_, node, field.type);
        else {
            const initial = initialOf(elaboration, type, index);
            const basic = field.type.basicOfValues;
            const isInteger = basic.isIntegerOrVoid;
            if (!initial.isValue || !(isInteger || basic.isRealFloating))
                scope_.notImplemented(
                    node,
                    "whether this value of a field is zero",
                );
            const bits = elaboration.valueOf(initial).bits;
            isZero = isInteger
                ? bits == 0
                : isIdentical(elaboration.realOf(bits), 0.0L);
        }
        if (!isZero)
            return false;
    }
    return true;
}
