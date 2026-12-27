// The functions of one name that are no templates.
module snakebite.frontends.rules.plainfunctions;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning, Symbol;
import snakebite.frontends.rules.typeconversions: Match;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: TemplateIndex;
import snakebite.frontends.syntax.representation: Template;
import std.algorithm.comparison: min;
import std.typecons: Nullable;


// Whether `symbol` stands for functions that are no templates. The choice of a
// template finds out if a function comes after a template.
package bool areFunctions(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
) {
    const set = elaboration.symbolOf(symbol);
    const module_ = elaboration.scopeOf(set.module_);
    if (!isPlain(module_, set.template_))
        return false;
    checkNoTemplate(elaboration, module_, symbol);
    return true;
}


// Whether `meaning` is a symbol that stands for functions or for templates of
// functions. Other templates can have the same name.
package bool isFunctionSymbol(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    import std.algorithm.searching: any;

    if (!meaning.isSymbol)
        return false;
    const set = elaboration.symbolOf(meaning);
    const scope_ = elaboration.scopeOf(set.module_);
    return elaboration
        .overloadsOf(set)
        .any!(each => scope_.template_(each).isFunction);
}


// Whether `set` has a function, or a template of one, and also a template of
// something else.
package bool isMixed(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Symbol set,
) {
    import std.algorithm.iteration: map;
    import std.algorithm.searching: all, any;

    const scope_ = elaboration.scopeOf(set.module_);
    // `auto`: a range is no `const`.
    auto areFunctions = elaboration
        .overloadsOf(set)
        .map!(each => scope_.template_(each).isFunction);
    return areFunctions.save.any && !areFunctions.all;
}


// Whether the template is a function with no parameters of a template.
package bool isPlain(in Scope scope_, in TemplateIndex template_)
    @safe @nogc nothrow pure
{
    return scope_.template_(template_).form == Template.Form.function_;
}


// Whether the rules are reading the declaration of `template_`, a function of
// `set` that is no template: its default arguments can call such a function.
// It is seldom needed, so its code stays out of its caller.
pragma(inline, false)
package bool isInProgress(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Symbol set,
    in TemplateIndex template_,
) {
    const alone = elaboration.ofSymbol(
        Symbol(set.module_, template_, set.instance, /*isAlone*/ true),
    );
    uint hash;
    const known = elaboration.findRequest(alone, elaboration.numHeld, hash);
    if (known.isNone)
        return false;
    const instance = elaboration.instanceOf(known);
    return !instance.isNone
        && elaboration.instance(instance).result == Meaning.inProgress;
}


// Stops when `symbol`, which has a function that is no template, also has a
// template. They are in the module of `scope_`.
package void checkNoTemplate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning symbol,
) {
    foreach (each; elaboration.overloadsOf(elaboration.symbolOf(symbol)))
        if (!isPlain(scope_, each))
            scope_.notImplemented(
                scope_.template_(each).parameters,
                "a function and a template with one name",
            );
}


// Whether `set` has one function, which is no template and is called on no
// value. No other function is there for a choice.
package bool isOneFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Symbol set,
) {
    const scope_ = elaboration.scopeOf(set.module_);
    const template_ = &scope_.template_(set.template_);
    return template_.form == Template.Form.function_
        && template_.thisSlot.isNone
        && (set.isAlone || template_.nextOverload.isNone);
}


// How well the parameters of the function `own` go where `other` takes its
// arguments: of two functions that match a call in the same way, D prefers the
// one whose parameters the other one takes better.
package Match functionAsSpecial(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex own,
    in InstanceIndex other,
) {
    import snakebite.frontends.rules.calls: matchOf;
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.constructors: isConstructor;
    import snakebite.frontends.rules.typeconversions:
        canQualify, conversionOf;
    import snakebite.frontends.syntax.representation: ParameterParts;

    const from = elaboration.scopeOf(own);
    const to = elaboration.scopeOf(other);
    const ownTemplate = elaboration.templateOf(own);
    const otherTemplate = elaboration.templateOf(other);
    if (!ownTemplate.thisSlot.isNone && !otherTemplate.thisSlot.isNone) {
        const isGiven =
            isConstructor(from, elaboration.instance(own).template_);
        // A constructor gives its `this`, and another function takes it.
        const giver = isGiven ? otherTemplate : ownTemplate;
        const taker = isGiven ? ownTemplate : otherTemplate;
        // D does not take `inout` for another qualifier here.
        if (!canQualify(giver.attributes.qualifiers,
                taker.attributes.qualifiers))
            return Match.none;
    }
    // `auto`: each parameter can make it worse.
    auto result = Match.exact;
    // `auto`: the loop takes the parameters from it.
    auto given = from.calledWith(elaboration.instance(own).template_);
    foreach (node; to.calledWith(elaboration.instance(other).template_)) {
        const parts = to.parts!ParameterParts(node);
        if (given.empty) {
            if (to.isAbsent(parts.default_))
                return Match.none;
            continue;
        }
        const ownType = from.parts!ParameterParts(given.front).type;
        const type = typeAt(elaboration, to, parts.type).get;
        const givenType = typeAt(elaboration, from, ownType).get;
        const isRef = to.node(node).passedAs.isRef;
        // The argument of a parameter that takes a value has no address.
        if (isRef && !from.node(given.front).passedAs.isRef)
            return Match.none;
        // D has no value here, so only the types count.
        const isOfType = !isRef && !elaboration.hasInout(type);
        const match = isOfType
            ? Nullable!Match(conversionOf(elaboration, givenType, type))
            : matchOf(elaboration, givenType, type, isRef);
        given.popFront;
        if (match.isNull)
            to.notImplemented(
                node,
                "the order of two functions that depends on a conversion",
            );
        if (match.get == Match.none)
            return Match.none;
        result = min(result, match.get);
    }
    return given.empty ? result : Match.none;
}


// Whether `template_`, one of the functions of `set`, has other parameters
// than each function before it.
package bool isNewOverload(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Symbol set,
    in TemplateIndex template_,
) {
    import snakebite.frontends.rules.mangling: hasPlainSymbol;
    import snakebite.frontends.rules.requests: plainFunction;

    if (set.template_ == template_)
        return true;
    // A struct has one destructor and one postblit.
    const identifier =
        scope_.identifierOf(scope_.template_(template_).name);
    if (identifier == Identifiers.WellKnown.__dtor_
            || identifier == Identifiers.WellKnown.__postblit_)
        return false;
    const node = scope_.template_(template_).calledWith;
    const own = plainFunction(elaboration, scope_, node, set, template_);
    foreach (each; elaboration.overloadsOf(set)) {
        if (each == template_)
            return true;
        if (!isPlain(scope_, each))
            continue;
        const other = plainFunction(elaboration, scope_, node, set, each);
        if (!own.isFunction || !other.isFunction)
            return false;
        // D permits a declaration with no body beside any other one.
        const isOnlyDeclared = scope_.template_(each).block.isNone
            || scope_.template_(template_).block.isNone;
        if (isOnlyDeclared)
            continue;
        // Two functions of a module cannot have one such symbol, but D permits
        // it when only one of them is `static` (`semantic2.d`).
        const isOneSymbol = set.instance.isNone
            && scope_.template_(each).attributes.isStatic
                == scope_.template_(template_).attributes.isStatic
            && hasPlainSymbol(scope_.template_(each).attributes.linkage)
            && hasPlainSymbol(scope_.template_(template_).attributes.linkage);
        if (isOneSymbol)
            return false;
        if (!haveSameParameters(
            elaboration,
            elaboration.functionAt(own.function_),
            elaboration.functionAt(other.function_),
        ))
            continue;
        if (canDiffer(scope_, each, template_))
            scope_.notImplementedAt(
                scope_.positionOf(node),
                "two functions with the same parameters",
            );
        return false;
    }
    return true;
}


// Whether `one` and `other`, two of the functions of `set` that a call can
// mean, are declarations of one function: at least one of them has no body.
package bool isRepeated(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Symbol set,
    in TemplateIndex one,
    in TemplateIndex other,
) {
    import snakebite.frontends.rules.requests: plainFunction;

    const isOnlyDeclared = scope_.template_(one).block.isNone
        || scope_.template_(other).block.isNone;
    if (!isOnlyDeclared || !isPlain(scope_, one) || !isPlain(scope_, other))
        return false;
    const node = scope_.template_(one).calledWith;
    const own = plainFunction(elaboration, scope_, node, set, one);
    const second = plainFunction(elaboration, scope_, node, set, other);
    if (own.isFunction && second.isFunction) {
        const function_ = elaboration.functionAt(own.function_);
        const known = elaboration.functionAt(second.function_);
        const isSame = haveSameParameters(elaboration, function_, known)
            && function_.findings.returnType == known.findings.returnType
            && !canDiffer(scope_, one, other);
        if (isSame)
            return true;
    }
    scope_.notImplementedAt(
        scope_.positionOf(node),
        "the choice between two declarations that both match",
    );
    return false;
}


// Whether dmd can prefer one of `one` and `other`, two functions of `set` that
// match a call in the same way, because its type is covariant with that of the
// other (`covariant` in `typesem.d`). That needs parameters that are the same
// but for the qualifiers, or for what they point to.
package bool canBeCovariant(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Symbol set,
    in TemplateIndex one,
    in TemplateIndex other,
) {
    import snakebite.frontends.rules.requests: plainFunction;
    import snakebite.frontends.rules.typetable: TypeTable;
    import std.algorithm.comparison: equal;

    const node = scope_.template_(one).calledWith;
    const own = plainFunction(elaboration, scope_, node, set, one);
    const second = plainFunction(elaboration, scope_, node, set, other);
    if (!own.isFunction || !second.isFunction)
        return false;
    const owns = elaboration.parametersOf(
        elaboration.functionAt(own.function_));
    const others = elaboration.parametersOf(
        elaboration.functionAt(second.function_));
    if (equal!((a, b) => a.type == b.type)(owns, others))
        return false;
    return equal!((a, b) {
        if (a.type == b.type)
            return true;
        const kind = elaboration.kindOf(a.type);
        if (kind != elaboration.kindOf(b.type))
            return false;
        final switch (kind) with (TypeTable.Kind) {
            case struct_, union_:
                return a.type.unqualified == b.type.unqualified;
            case pointer, dynamicArray:
                return true;
            case basic, enum_, staticArray, associativeArray, functionLiteral,
                    placeholder:
                return false;
        }
    })(owns, others);
}


// Whether D can take two functions with one name and the same types of
// parameters for different ones, or for one function with one body.
private bool canDiffer(
    in Scope scope_,
    in TemplateIndex first,
    in TemplateIndex second,
) @safe {
    import std.algorithm.searching: any;
    import std.range: only;

    const own = &scope_.template_(first);
    const other = &scope_.template_(second);
    // D infers the attributes of a function that has no type.
    return own.attributes != other.attributes
        || own.extraArguments != other.extraArguments
        || only(first, second).any!((index) {
            const function_ = &scope_.template_(index);
            return function_.attributes.isStatic || hasStorage(scope_, index)
                || scope_.isAbsent(function_.type);
        });
}


// Whether a parameter of the function has more storage classes than `ref`.
private bool hasStorage(in Scope scope_, in TemplateIndex index)
    @safe @nogc nothrow pure
{
    import std.algorithm.searching: any;

    return scope_.calledWith(index)
        .any!(node => scope_.node(node).passedAs.hasStorage);
}


private bool haveSameParameters(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.functions".DeclaredFunction one,
    in imported!"snakebite.frontends.rules.functions".DeclaredFunction other,
) {
    import std.algorithm.comparison: equal;

    return one.hasThis == other.hasThis
        && equal!((a, b) => a.type == b.type && a.isRef == b.isRef)(
            elaboration.parametersOf(one),
            elaboration.parametersOf(other),
        );
}
