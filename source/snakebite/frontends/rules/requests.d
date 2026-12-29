module snakebite.frontends.rules.requests;


private:


import snakebite.frontends.rules.elaboration:
    Elaboration, orderOfAnalysis, Scope, SelectionRead;
import snakebite.frontends.rules.instances: Instance, RequestIndex;
import snakebite.frontends.rules.meanings:
    InstanceIndex, Meaning, Symbol, TypedValue;
import snakebite.frontends.rules.overloads: Arguments, AutoRefs, HasReceiver;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.numbers:
    MemberSlot, NameIndex, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    isIntegerOrVoid, Node, Operator, ParameterParts, Qualifiers, Template,
    TemplateParameterParts;
import std.typecons: Nullable;


// What the template with arguments at `node` means. The search for an instance
// comes before the choice of a template: the same arguments choose the same
// one each time.
package Meaning instanceMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const symbol = templateAt(elaboration, scope_, scope_.firstChild(node));
    return instanceMeaning(elaboration, scope_, node, symbol);
}


// As above, when `template_` is what the source before the arguments means.
package Meaning instanceMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning template_,
) {
    import snakebite.frontends.rules.functions: demandBody;

    scope held = elaboration.startHolding;
    const first = held.first;
    const symbol = holdArguments(elaboration, scope_, node, template_);
    if (!symbol.isValid)
        return symbol;
    const result = requested(
        elaboration,
        scope_,
        node,
        symbol,
        Arguments(first, elaboration.numHeld - first),
    );
    const isMixin = result.isContainer
        && elaboration.templateOf(result.instance).form
            == Template.Form.mixinTemplate;
    if (isMixin)
        return Meaning.invalid;
    // D reads the body of each function that a program names with arguments.
    return result.isFunction && !demandBody(elaboration, result.function_)
        ? Meaning.invalid
        : result;
}


// The instance of the `mixin template` with arguments at `node`, or none when
// it is not valid. It has the arguments, but not the meaning of the other
// names: these depend on the place of the mixin.
package InstanceIndex mixinDefinition(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    scope held = elaboration.startHolding;
    const first = held.first;
    const symbol = scope_.node(node).kind == Node.Kind.instance
        ? holdRequest(elaboration, scope_, node)
        : templateAt(elaboration, scope_, node);
    if (!symbol.isSymbol)
        return InstanceIndex.init;
    const set = elaboration.symbolOf(symbol);
    const form = elaboration.scopeOf(set.module_).template_(set.template_).form;
    if (form != Template.Form.mixinTemplate)
        scope_.notImplemented(
            node,
            "a mixin of a template that is no `mixin template`",
        );
    const result = requested(
        elaboration,
        scope_,
        node,
        symbol,
        Arguments(first, elaboration.numHeld - first),
    );
    return result.isContainer ? result.instance : InstanceIndex.init;
}


// The function that a call at `node` of `symbol` means. The arguments for the
// template are held from `first` on, and those of the call are the last ones
// of `Elaboration.callArguments`, from `firstCalled` on. What a call means
// depends on the types of its arguments, on which of them have an address,
// and on constants that affect a match. `hasReceiver` says whether the first
// argument is the value that a member of a struct is called on.
package Meaning calledMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
    in uint first,
    in uint firstCalled,
    in HasReceiver hasReceiver,
) {
    import snakebite.frontends.rules.floating: canBeInteger;
    import snakebite.frontends.rules.plainfunctions: isOneFunction, isPlain;
    import snakebite.frontends.rules.value: Conversions;

    if (elaboration.isInDefault)
        checkOverloads(elaboration, scope_, node, symbol);
    // `auto`: a loop goes over it.
    auto called = elaboration.callArguments.items[firstCalled .. $];
    foreach (ref argument; called) {
        const kind = scope_.node(argument.node).kind;
        // dmd replaces `true ? a : b` with one of its arms.
        if (kind == Node.Kind.slice || kind == Node.Kind.conditional)
            checkSlice(elaboration, scope_, argument.node, symbol);
        const value = &argument.value;
        if (value.isAddressUnknown)
            checkRef(elaboration, scope_, argument.node, symbol);
        const isText = value.isConstant
            && elaboration.kindOf(value.type) == TypeTable.Kind.dynamicArray;
        if (isText)
            checkText(elaboration, scope_, argument.node, symbol);
        const isNewArray = value.isConstant
            && elaboration.kindOf(value.type) == TypeTable.Kind.staticArray;
        if (isNewArray)
            checkImmutable(elaboration, scope_, argument.node, symbol);
    }
    const numExplicit = elaboration.numHeld - first;
    const set = elaboration.symbolOf(symbol);
    // The call finds out if the arguments go to the one function.
    if (numExplicit == 0 && isOneFunction(elaboration, set))
        return plainFunction(elaboration, scope_, node, set, set.template_);
    foreach (ref argument; called)
        if (hasKnownLength(elaboration, scope_, argument))
            checkSlice(elaboration, scope_, argument.node, symbol);
    const numCalled = cast(uint) called.length;
    scope held = elaboration.startHolding;
    // It comes after the arguments of the template, and says if the first
    // value is one that a member is called on.
    const mark = hasReceiver ? Meaning.unset : Meaning.open;
    elaboration.hold(mark);
    // Each request has its instance, and D makes one for each type only.
    const module_ = elaboration.scopeOf(set.module_);
    const hasOthers = !set.isAlone && isPlain(module_, set.template_)
        && !module_.template_(set.template_).nextOverload.isNone;
    const hasRef = hasOthers && anyParameter!isRef(elaboration, symbol);
    foreach (ref argument; called) {
        const value = &argument.value;
        // The number of a constant decides which function takes it, but the
        // types count too for a cast of one.
        const keepsAddress = hasRef && value.hasAddress
            && !value.losesPlaceWhenFolded;
        const isNumber = hasOthers && value.isConstant && !value.isChoice
            && value.conversions == Conversions.init
            && !keepsAddress && isInteger(elaboration, value.type);
        const isEnum =
            elaboration.kindOf(value.type) == TypeTable.Kind.enum_;
        if (value.isConstant && keepsAddress && isEnum)
            scope_.notImplemented(
                argument.node,
                "the choice of a function for a variable with a constant",
            );
        // The value of a `?:` does not say what its arms are.
        const canBeCast = value.conversions != Conversions.init
            || scope_.node(argument.node).kind == Node.Kind.conditional;
        if (hasOthers && value.isFloating && canBeCast)
            scope_.notImplemented(
                argument.node,
                "the choice of a function for a cast of an integer",
            );
        if (hasOthers && value.isConstant
                && canBeInteger(elaboration, value.type, value.constant))
            scope_.notImplemented(
                argument.node,
                "the choice of a function for a zero of an enum",
            );
        const enum_ = value.conversions.enum_;
        const isOfEnum =
            !enum_.isNone && !enum_.isFolded && value.type.isBasic;
        if (isNumber) {
            const number = TypedValue(value.type, value.constant);
            const meaning = value.losesPlaceWhenFolded
                ? elaboration.ofConstantWithFoldablePlace(number)
                : elaboration.ofValue(number);
            elaboration.hold(meaning);
        } else if (isOfEnum && value.isInteger && !value.losesPlaceWhenFolded)
            elaboration.hold(
                elaboration.ofRuntime(value.type, enum_),
            );
        else
            elaboration.hold(runtimeArgument(elaboration, scope_, argument));
    }
    const Arguments arguments = {
        first: first,
        numArguments: numExplicit,
        numCalled: Nullable!uint(numCalled - hasReceiver),
        hasReceiver: hasReceiver,
    };
    return requested(elaboration, scope_, node, symbol, arguments);
}


// The runtime argument that the overload request holds. D can apply the
// conversions of a literal to some expressions that give a slice. A slice in
// storage or one that a call or a runtime `~` gives has only its type.
private Meaning runtimeArgument(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in imported!"snakebite.frontends.rules.elaboration".CallArgument argument,
) {
    const value = &argument.value;
    // The candidate can keep the address when dmd folds the argument.
    const type = value.foldedType;
    if (!type.isBasic && !value.isConstant
            && elaboration.kindOf(type) == TypeTable.Kind.dynamicArray) {
        const item = scope_.node(argument.node);
        if (value.hasAddress || item.kind == Node.Kind.call
                || (item.kind == Node.Kind.binary
                    && item.operator == Operator.concatenate))
            return Meaning.ofRuntimeSlice(type, value.hasAddress);
    }
    return Meaning.ofRuntime(type, value.addressable);
}


// Whether the values of `type`, which can be an enum, are integers.
private bool isInteger(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const values = elaboration.valuesOf(type);
    return values.isBasic && values.basic.isIntegerOrVoid;
}


private bool isRef(in Scope module_, in NodeIndex parameter)
    @safe @nogc nothrow pure
{
    return module_.node(parameter).passedAs.isRef;
}


// Stops when a function that `symbol` means can refer to the argument at
// `node`, a `?:`: the rules do not know whether it has an address.
private void checkRef(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
) {
    if (anyParameter!isRef(elaboration, symbol))
        scope_.notImplemented(node, "this argument of a call");
}


// Whether `argument` is a string or an array literal, so that D knows its
// length.
private bool hasKnownLength(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in imported!"snakebite.frontends.rules.elaboration".CallArgument argument,
) {
    import snakebite.frontends.rules.mixins: unmixed;

    const kind =
        scope_.node(unmixed(elaboration, scope_, argument.node)).kind;
    return (argument.value.isConstant || kind == Node.Kind.string_
            || kind == Node.Kind.arrayLiteral)
        && elaboration.kindOf(argument.value.type)
            == TypeTable.Kind.dynamicArray;
}


// Stops when a function that `symbol` means can take the constant at `node`, a
// static array, as a slice of elements that are `immutable`. D permits that for
// a new value, and the answer to a request depends only on the types of the
// arguments.
private void checkImmutable(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
) {
    import snakebite.frontends.syntax.representation: ParameterParts;

    bool isImmutableSlice(in Scope module_, in NodeIndex parameter) {
        // Not `auto`, which is `const` here: it goes to the inner types.
        NodeIndex each = module_.parts!ParameterParts(parameter).type;
        bool isSlice;
        bool isImmutable;
        while (true) {
            const item = module_.node(each);
            isSlice = isSlice || item.kind == Node.Kind.slice;
            if (item.kind == Node.Kind.qualified)
                isImmutable = isImmutable
                    || item.qualifiers == Qualifiers.immutable_;
            else if (item.kind != Node.Kind.slice)
                return isSlice && isImmutable;
            each = module_.firstChild(each);
        }
    }
    if (anyParameter!isImmutableSlice(elaboration, symbol))
        scope_.notImplemented(node, "a new static array as this slice");
}


// Stops when a function that `symbol` means can take the array at `node` as a
// static array: D does so when it knows the length of the array, and the
// answer to a request depends only on the types of the arguments.
private void checkSlice(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
) {
    if (anyParameter!isStaticArray(elaboration, symbol))
        scope_.notImplemented(node, "an array as a static array");
}


// As `checkSlice`, when the slice is a string literal. One function whose type
// has the length gives no choice, and what goes to it is known.
private void checkText(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
) {
    import std.algorithm.searching: any;
    import std.range: dropOne;

    const isOneOfMore = !elaboration
        .overloadsOf(elaboration.symbolOf(symbol)).dropOne.empty;
    bool isOpen(in Scope module_, in NodeIndex parameter) {
        const isCertain = !isOneOfMore
            && !module_.node(parameter).passedAs.isRef
            && !module_.tree(parameter).any!(
                item => item.kind == Node.Kind.slot,
            );
        return !isCertain && isStaticArray(module_, parameter);
    }
    if (anyParameter!isOpen(elaboration, symbol))
        scope_.notImplemented(node, "a string literal as a static array");
}


private bool isStaticArray(in Scope module_, in NodeIndex parameter)
    @safe @nogc nothrow pure
{
    import snakebite.frontends.rules.deduction: withoutQualifiers;
    import snakebite.frontends.syntax.representation: ParameterParts;

    const type = module_.parts!ParameterParts(parameter).type;
    const inner = withoutQualifiers(module_, type).node;
    // The text of a mixin can be such a type.
    const kind = module_.node(inner).kind;
    return kind == Node.Kind.index || kind == Node.Kind.mixedPart;
}


// Whether `predicate` is true for a parameter of a function that `symbol`
// means.
private bool anyParameter(alias predicate, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
) {
    const set = elaboration.symbolOf(symbol);
    const module_ = elaboration.scopeOf(set.module_);
    foreach (each; elaboration.overloadsOf(set))
        foreach (parameter; module_.calledWith(each))
            if (predicate(module_, parameter))
                return true;
    return false;
}


// The function `template_` of those that `set` has. It is no template, so it
// is one function, whatever calls it. `node` is what asks for it.
package Meaning plainFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Symbol set,
    in TemplateIndex template_,
) {
    const alone = elaboration.ofSymbol(
        Symbol(set.module_, template_, set.instance, /*isAlone*/ true),
    );
    const arguments = Arguments(elaboration.numHeld);
    return requested(elaboration, scope_, node, alone, arguments);
}


// Asks for the body of `template_`, a function that is no template and one of
// those that `symbol` stands for. Returns the function, or `Meaning.invalid`
// when it is known not to be valid.
package Meaning demandPlain(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning symbol,
    in TemplateIndex template_,
) {
    import snakebite.frontends.rules.functions: demandBody;
    import snakebite.frontends.rules.plainfunctions: isNewOverload;

    const set = elaboration.symbolOf(symbol);
    const node = scope_.template_(template_).calledWith;
    const meaning = plainFunction(elaboration, scope_, node, set, template_);
    if (!meaning.isValid || !isNewOverload(elaboration, scope_, set, template_))
        return Meaning.invalid;
    if (demandBody(elaboration, meaning.function_))
        return meaning;
    // In a test, dmd reads the bodies in an instance of a struct only for the
    // instance that the test asks for and for those that a body asks for, and
    // only when it makes the instance (`templateInstanceSemantic3` in
    // `templatesem.d`).
    if (isInInstance(elaboration, set.instance))
        scope_.notImplemented(
            node,
            "a test of a struct that has a function that is not valid",
        );
    return Meaning.invalid;
}


// Whether `meaning`, what an argument of a template or of a trait means, is
// valid when it is a function with no type for its result: for such a name, dmd
// finds the type, so it reads the body. A name with overloads is the first one.
// Few arguments are functions, so only the first test is in line.
pragma(inline, true)
package bool isNamedValid(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    return !meaning.isSymbol || isValidSymbol(elaboration, meaning);
}


private bool isValidSymbol(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    import snakebite.frontends.rules.functions: readNow;

    const symbol = elaboration.symbolOf(meaning);
    const scope_ = elaboration.scopeOf(symbol.module_);
    const template_ = &scope_.template_(symbol.template_);
    const infersType = template_.form == Template.Form.function_
        && scope_.isAbsent(template_.type);
    if (!infersType)
        return true;
    const function_ =
        demandPlain(elaboration, scope_, meaning, symbol.template_);
    // The body gives the type also when another object has the code.
    return function_.isValid && readNow(elaboration, function_.function_);
}


// Whether the members with the scope `members` are those of a struct in an
// instance of a template, and not in a function or in a module.
package bool isInInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex members,
) {
    if (members.isNone || !elaboration.templateOf(members).hasMembers)
        return false;
    const outer = elaboration.instance(members).outer;
    return !outer.isNone && !elaboration.templateOf(outer).isFunction;
}


// What `symbol` means with the arguments that are held from
// `arguments.first` on.
private Meaning requested(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
    in Arguments arguments,
) {
    const first = arguments.first;
    uint hash;
    const known = elaboration.findRequest(symbol, first, hash);
    if (known.isNone) {
        const request = elaboration.addRequest(hash, symbol, first);
        elaboration.checkStack(scope_, node);
        return newMeaning(
            elaboration,
            scope_,
            node,
            symbol,
            request,
            arguments,
        );
    }
    const instance = elaboration.instanceOf(known);
    if (instance.isNone)
        scope_.notImplemented(node, "a constraint that asks for itself");
    return knownResult(elaboration, scope_, node, instance);
}


// Stops when the rules are reading the declaration of one of the functions that
// `symbol` means, and there is more than one. The default argument of a
// function can ask for them. dmd refuses some of these programs
// (`functionResolve` in `templatesem.d`).
// It is seldom needed, so its code stays out of its caller.
pragma(inline, false)
private void checkOverloads(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
) {
    import snakebite.frontends.rules.plainfunctions: isInProgress, isPlain;

    const set = elaboration.symbolOf(symbol);
    if (set.isAlone)
        return;
    const module_ = elaboration.scopeOf(set.module_);
    foreach (each; elaboration.overloadsOf(set))
        if (isPlain(module_, each) && isInProgress(elaboration, set, each))
            scope_.notImplemented(node, orderOfAnalysis);
}


// What `instance`, which a request made before, stands for. `node` asks for it.
private Meaning knownResult(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in InstanceIndex instance,
) {
    const result = elaboration.instance(instance).result;
    return result == Meaning.inProgress
        ? unfinished(elaboration, scope_, instance, node)
        : result;
}


// Holds what the arguments of the template at `node` mean, with each sequence
// as its items. Returns the template, or `Meaning.invalid`.
package Meaning holdRequest(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const symbol = templateAt(elaboration, scope_, scope_.firstChild(node));
    return holdArguments(elaboration, scope_, node, symbol);
}


// As above, when `symbol` is what the source before the arguments means.
package Meaning holdArguments(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
) {
    import snakebite.frontends.rules.closures: isNestedFunction;
    import std.algorithm.searching: any;

    const templateNode = scope_.firstChild(node);
    if (symbol.isSequence)
        scope_.notImplemented(templateNode, "a sequence as a template");
    if (!symbol.isSymbol)
        return Meaning.invalid;
    const first = elaboration.numHeld;
    bool canHaveFields;
    foreach (argument; scope_.childrenAfter(node, templateNode)) {
        const meaning = argumentMeaning(elaboration, scope_, argument);
        if (!meaning.isValid || !isNamedValid(elaboration, meaning))
            return Meaning.invalid;
        if (meaning.isLocal || meaning.isRuntime || meaning.isFunction
                || isNestedFunction(elaboration, meaning))
            scope_.notImplemented(
                argument,
                "an argument of a template that is a part of a function",
            );
        const held = meaning.isValue
            ? asArgument(elaboration, scope_, meaning, argument)
            : meaning;
        elaboration.holdEach(held);
        canHaveFields |= meaning.isField || meaning.isSequence;
    }
    if (canHaveFields && elaboration.heldFrom(first).any!(m => m.isField))
        holdFields(elaboration, scope_, node, first);
    return symbol;
}


// What the value `meaning`, that of the argument of a template at `node`, is
// there. A slice of a string constant gives a literal.
private Meaning asArgument(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning meaning,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.checking: valueOfTyped;
    import snakebite.frontends.rules.meanings: bitsOf, keptTypeBit;

    const typed = elaboration.valueOf(meaning);
    // D gives an instance another name for a string.
    const value = valueOfTyped(typed);
    const isSlice =
        elaboration.kindOf(typed.type) == TypeTable.Kind.dynamicArray;
    if (isSlice && value.isText && elaboration.canBeLiteral(value.text))
        scope_.notImplemented(
            node,
            "an array literal of characters as the argument of a template",
        );
    // A number can have this bit too.
    if ((typed.bits & keptTypeBit) == 0 || !value.keepsType)
        return meaning;
    const text = value.text;
    // The first use of an instance says whether the constant keeps its type.
    if (scope_.node(node).kind != Node.Kind.slice)
        elaboration.addKept(text);
    return elaboration.ofValue(TypedValue(typed.type, bitsOf(text)));
}


// What the argument at `node` of a template means. D runs an expression that
// makes a new value; another one can stand for a variable.
package Meaning argumentMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex written,
) {
    // Nearly each argument is a name or a type. A call for each one costs 0.5 %
    // of the instructions of a module of templates.
    pragma(inline, true);
    import snakebite.frontends.rules.checking: foldedMeaning, withTypeOfArm;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.evaluation: withValue;
    import snakebite.frontends.rules.mixins: unmixed;

    const node = unmixed(elaboration, scope_, written);
    if (node.isNone)
        return Meaning.invalid;
    const item = scope_.node(node);
    const meaning = item.kind == Node.Kind.conditional
        ? foldedMeaning(elaboration, scope_, node)
        : meaningOf(elaboration, scope_, node);
    if (!meaning.isRuntime)
        return meaning;
    const isMade =
        item.kind == Node.Kind.call || item.kind == Node.Kind.arrayLiteral;
    if (!isMade && !item.isOperator)
        return meaning;
    const value = withValue(elaboration, scope_, meaning, node);
    return item.kind == Node.Kind.conditional
        ? withTypeOfArm(elaboration, scope_, value, node)
        : value;
}


// Makes each field that is held from `first` on the declaration alone, which
// has no qualifiers. dmd refuses an instance with fields of two structs in some
// cases.
private void holdFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in uint first,
) {
    import snakebite.frontends.rules.typetable: Type;

    // `auto`: each field gives it a value.
    auto owner = Nullable!Type.init;
    foreach (i; 0 .. elaboration.numHeld - first) {
        const held = elaboration.heldFrom(first)[i];
        if (!held.isField)
            continue;
        const own = elaboration.field(held.field).owner;
        if (!owner.isNull && owner.get != own)
            scope_.notImplemented(
                node,
                "an instance with the fields of two structs",
            );
        owner = own;
        elaboration.replaceHeld(
            first + i,
            Meaning(held.field, Qualifiers.none),
        );
    }
}


// The instance that the template with arguments at `node`, whose meaning is
// known, stands for. None when this frontend does not know it yet.
package InstanceIndex knownInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    scope held = elaboration.startHolding;
    const first = held.first;
    const symbol = holdRequest(elaboration, scope_, node);
    if (!symbol.isValid)
        return InstanceIndex.init;
    uint hash;
    const known = elaboration.findRequest(symbol, first, hash);
    return known.isNone ? InstanceIndex.init : elaboration.instanceOf(known);
}


// The template that the arguments at the use at `node` are for. In a
// template, its own name with arguments is the template, not the member with
// that name.
package Meaning templateAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.properties: memberNamed;
    import snakebite.frontends.syntax.representation: DotParts;

    const item = scope_.node(node);
    if (item.kind == Node.Kind.dot) {
        const base = meaningOf(elaboration, scope_, scope_.firstChild(node));
        if (base.isValue || base.isLocal || base.isRuntime || base.isVariable
                || base.isFunction)
            scope_.notImplemented(
                node,
                "a member of a value, with arguments for a template",
            );
        // In `a!int.b!int.c!int`, a second search for the instance would ask
        // for each one before it again.
        if (base.isContainer)
            return memberNamed(
                elaboration,
                scope_,
                node,
                base,
                scope_.identifierAt(scope_.parts!DotParts(node).name),
            );
    }
    if (item.kind == Node.Kind.lateName) {
        const own = eponymAround(elaboration, scope_, item.name);
        return own.isNone
            ? meaningOf(elaboration, scope_, node)
            : elaboration.instance(own).symbol;
    }
    if (item.kind != Node.Kind.slot)
        return meaningOf(elaboration, scope_, node);
    const use = item.slotUse;
    const owner = elaboration.ownerOf(scope_, use);
    const own = elaboration.templateOf(owner);
    return own.eponymousSlot == use.slot
        ? elaboration.instance(owner).symbol
        : meaningOf(elaboration, scope_, node);
}


// The innermost instance around `scope_` whose block declares `name`, when that
// is also the name of its template, or none.
private InstanceIndex eponymAround(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NameIndex name,
) {
    const identifier = scope_.identifierOf(name);
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex around = scope_.instance;
    for (; !around.isNone; around = elaboration.instance(around).outer) {
        const outer = elaboration.scopeOf(around);
        if (elaboration.namesWith(outer, identifier).empty)
            continue;
        const template_ = elaboration.templateOf(around);
        const isEponym = !template_.eponymousSlot.isNone
            && outer.identifierOf(template_.name) == identifier;
        return isEponym ? around : InstanceIndex.init;
    }
    return InstanceIndex.init;
}


// The meaning of an instance that needs itself: it is known only when the
// member with its name has one.
// It is seldom needed, so its code stays out of its caller.
pragma(inline, false)
private Meaning unfinished(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in InstanceIndex instance,
    in NodeIndex node,
) {
    const slot = elaboration.templateOf(instance).eponymousSlot;
    const member = slot.isNone
        ? Meaning.unset
        : elaboration.meaningIn(elaboration.scopeOf(instance), slot);
    if (!member.isValid)
        scope_.notImplemented(node, orderOfAnalysis);
    return member;
}


// Makes the instance for `request`, which is the first one for its template,
// `symbol`, with `arguments`.
pragma(inline, true)
private Meaning newMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
    in RequestIndex request,
    in Arguments arguments,
) {
    import snakebite.frontends.rules.laternames: checkNoLaterName;
    import snakebite.frontends.rules.nesting:
        checkOrigin, countedFunction, nestingOfBlock, originIn;
    import snakebite.frontends.rules.overloads: autoRefsOf, CallFolding, choose;
    import snakebite.frontends.syntax.representation: FunctionAttributes;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    // An instance is not in the function that asks for it.
    const outerPromises =
        elaboration.promises.setUntilEnd(FunctionAttributes.init);
    const outerIsInTypeof = elaboration.isInTypeof.setUntilEnd(false);
    const outerIsInOperand = elaboration.isInOperand.setUntilEnd(false);
    const origin = originIn(elaboration, scope_);
    if (!elaboration.symbolOf(symbol).instance.isNone)
        checkNoLaterName(elaboration, symbol);
    CallFolding folding;
    const chosen = choose(elaboration, symbol, arguments, origin, folding);
    const isOfFunction = !chosen.isNone && elaboration.templateOf(chosen).form
        == Template.Form.functionTemplate;
    const isValid = elaboration.selectionRead != SelectionRead.pending
        && !chosen.isNone && (!isOfFunction
            || !arguments.numCalled.isNull || !needsCall(elaboration, chosen));
    const rejected = elaboration.selectionResult(Meaning.invalid);
    if (!isValid || rejected == Meaning.pendingSelection) {
        // The instance only keeps the answer.
        const failed = Instance(symbol: symbol, result: rejected);
        const index =
            elaboration.addInstance(failed, /*numSlots*/ 0, origin);
        elaboration.answer(request, index);
        return rejected;
    }

    // The rules read it before the request had this origin.
    if (isOfFunction)
        elaboration.setOrigin(chosen, origin);
    const autoRefs = isOfFunction
        ? autoRefsOf(elaboration, chosen, arguments, folding)
        : AutoRefs.init;
    const same = sameInstance(elaboration, symbol, request, chosen, autoRefs);
    elaboration.answer(request, same);
    if (same != chosen)
        return knownResult(elaboration, scope_, node, same);

    const outerNesting = elaboration.nesting.setUntilEnd(
        nestingOfBlock(elaboration, scope_, node, chosen),
    );
    const outerCount = countedFunction(elaboration, scope_, node, chosen);
    const outerSequence =
        elaboration.indexedSequence.setUntilEnd(Meaning.unset);
    const part = resultOf(elaboration, chosen, autoRefs.refs);
    const result = elaboration.selectionResult(part);
    elaboration.finish(chosen, result);
    if (result.isValid)
        checkOrigin(elaboration, scope_, node, chosen, result);
    return result;
}


// Whether D refuses the instance `chosen` of a function template with no call:
// only an argument says what an `auto ref` parameter is.
// It is seldom needed, so its code stays out of its caller.
pragma(inline, false)
private bool needsCall(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex chosen,
) {
    import snakebite.frontends.rules.functions: defaultOfAutoRef;
    import snakebite.frontends.rules.parametertypes: parameterTypesAt;
    import snakebite.frontends.syntax.representation: ParameterParts;
    import std.algorithm.searching: any;

    const scope_ = elaboration.scopeOf(chosen);
    const parameters =
        scope_.calledWith(elaboration.instance(chosen).template_);
    // An empty sequence gives no parameter.
    bool isAutoRef(in NodeIndex node) {
        return scope_.node(node).passedAs.isAuto && parameterTypesAt(
            elaboration,
            scope_,
            scope_.parts!ParameterParts(node).type,
        ).length != 0;
    }
    if (!parameters.save.any!isAutoRef)
        return false;
    // dmd then permits it in some places.
    foreach (node; parameters.save)
        if (!scope_.isAbsent(scope_.parts!ParameterParts(node).default_))
            scope_.notImplemented(node, defaultOfAutoRef);
    return true;
}


// The instance that `chosen` is the same as: a default argument, a conversion
// or a deduced parameter can make one that another request made.
private InstanceIndex sameInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in RequestIndex request,
    in InstanceIndex chosen,
    in AutoRefs autoRefs,
) {
    import snakebite.frontends.rules.compiletime: ofSize;

    const template_ = elaboration.templateOf(chosen);
    const set = elaboration.symbolOf(symbol);
    const index = elaboration.instance(chosen).template_;
    // A function that is no template is one function, whatever calls it.
    const isInSet = template_.form != Template.Form.function_
        && elaboration.hasOneTemplate(set);
    const isOnly = (set.isAlone || isInSet)
        && !hasSpecialisation(elaboration.scopeOf(chosen), index);
    const isSame = isOnly && !autoRefs.hasAny
        && hasArgumentsOf(elaboration, chosen, request);
    if (isSame)
        return chosen;

    scope held = elaboration.startHolding;
    const first = held.first;
    const scope_ = elaboration.scopeOf(chosen);
    foreach (slot; 0 .. template_.numParameters)
        elaboration.holdEach(elaboration.meaningIn(scope_, MemberSlot(slot)));
    // An `auto ref` parameter makes two functions of one template. Neither is
    // what the arguments of the template mean with no call.
    if (autoRefs.hasAny) {
        elaboration.hold(Meaning.open);
        elaboration.hold(ofSize(elaboration, autoRefs.refs));
    }
    // With one template, the request with all arguments is the same too.
    if (isOnly)
        return requestedBefore(elaboration, symbol, first, chosen);
    // The arguments that the template has can be others than those of the
    // request, so the key says that the choice was made.
    const alone = elaboration.ofSymbol(
        Symbol(set.module_, index, set.instance, /*isAlone*/ true),
    );
    return requestedBefore(elaboration, alone, first, chosen);
}


// Whether the parameters of the template of `instance` mean the arguments of
// `request`, in their order. This is so for most instances, and no list of the
// meanings is made to find it.
private bool hasArgumentsOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in RequestIndex request,
) {
    // `auto`: each parameter takes its arguments.
    auto rest = elaboration.argumentsOf(request);
    const scope_ = elaboration.scopeOf(instance);
    foreach (slot; 0 .. elaboration.templateOf(instance).numParameters) {
        const meaning = elaboration.meaningIn(scope_, MemberSlot(slot));
        const areEqual = elaboration.allExpanded(meaning, (in Meaning item) {
            pragma(inline, true);
            if (rest.length == 0 || rest[0] != item)
                return false;
            rest = rest[1 .. $];
            return true;
        });
        if (!areEqual)
            return false;
    }
    return rest.length == 0;
}


// Whether a parameter of the template `index` has a specialisation. Then an
// argument is not what the parameter means: with `template A(T : T*)`, the
// parameter of `A!(int**)` is `int*`, and `A!(int*)` is another instance.
private bool hasSpecialisation(in Scope scope_, in TemplateIndex index)
    @safe @nogc nothrow pure
{
    foreach (node; scope_.parametersOf(index)) {
        const parts = scope_.parts!TemplateParameterParts(node);
        if (!scope_.isAbsent(parts.specialisation))
            return true;
    }
    return false;
}


// The instance of `symbol` with the arguments that are held from `first` on.
// It is `chosen` when no request asked for it.
private InstanceIndex requestedBefore(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
    in uint first,
    in InstanceIndex chosen,
) {
    uint hash;
    const known = elaboration.findRequest(symbol, first, hash);
    if (!known.isNone && !elaboration.instanceOf(known).isNone)
        return elaboration.instanceOf(known);
    if (known.isNone)
        elaboration.addRequest(hash, symbol, first, chosen);
    return chosen;
}


// Reads the body of the template for `instance`.
private Meaning resultOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in ulong refs,
) {
    import snakebite.frontends.rules.aliases: aliasedMeaning;
    import snakebite.frontends.rules.declarations: constantMeaning;
    import snakebite.frontends.rules.functions: functionMeaning;
    import snakebite.failure.report: internalFailure;
    import std.conv: text;

    const scope_ = elaboration.scopeOf(instance);
    const template_ = elaboration.templateOf(instance);
    final switch (template_.form) with (Template.Form) {
        case constant:
            return constantMeaning(
                elaboration,
                scope_,
                template_.type,
                template_.value,
            );
        case alias_:
            return aliasedMeaning(elaboration, scope_, template_.value);
        case block, struct_, union_, class_, interface_:
            return memberOfBlock(elaboration, scope_);
        case mixinTemplate:
            readBlock(elaboration, scope_);
            return Meaning(instance);
        case functionTemplate, function_:
            return functionMeaning(elaboration, instance, refs);
        case literal, members, classMembers, mixedStatements,
                mixedDeclarations:
            internalFailure(text(template_.form, " has no name"));
            return Meaning.invalid;
    }
}


// Reads the block of the template for the instance of `scope_`. Returns what
// the member with the name of the template means.
private Meaning memberOfBlock(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.mixins: textMeaning;

    readBlock(elaboration, scope_);
    const index = elaboration.instance(scope_.instance).template_;
    const template_ = scope_.template_(index);
    // dmd makes no instance then: it reads no other declaration in the block,
    // so an error in one is no error of the program.
    if (!template_.argumentAlias.isNone)
        return meaningOf(elaboration, scope_, template_.argumentAlias);
    if (!declaresBlock(elaboration, scope_))
        return Meaning.invalid;
    const slot = template_.eponymousSlot;
    const own = slot.isNone
        ? Meaning.unset
        : elaboration.meaningIn(scope_, slot);
    const member = own == Meaning.unset
        ? textMeaning(
            elaboration,
            scope_,
            scope_.identifierOf(template_.name),
        )
        : own;
    // An instance can be without the member, as when it is in a `static if`.
    return member == Meaning.unset ? Meaning(scope_.instance) : member;
}


// Parses the block of the template of the instance of `scope_` if nothing did
// before. The instance gets a slot for each name in the block.
private void readBlock(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    const index = elaboration.instance(scope_.instance).template_;
    elaboration.demandBody(scope_.module_, index);
    elaboration.extend(scope_.instance, scope_.template_(index).numSlots);
}


// Whether the declarations in the block of the template, which is parsed, are
// valid for the instance of `scope_`.
private bool declaresBlock(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import snakebite.frontends.rules.declarations: declare;

    const index = elaboration.instance(scope_.instance).template_;
    const open = elaboration.openBlock(scope_);
    return declare(elaboration, scope_, scope_.bodyOf(index));
}
