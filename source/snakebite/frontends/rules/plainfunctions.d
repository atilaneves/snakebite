// The functions of one name that are no templates.
module snakebite.frontends.rules.plainfunctions;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, Symbol;
import snakebite.frontends.syntax.numbers: NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation: Template;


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
// functions.
package bool isFunctionSymbol(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    if (!meaning.isSymbol)
        return false;
    const set = elaboration.symbolOf(meaning);
    return elaboration
        .scopeOf(set.module_)
        .template_(set.template_)
        .isFunction;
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
                functionAndTemplate,
            );
}


private enum functionAndTemplate = "a function and a template with one name";


// Stops at `node`, which uses `symbol` as a value, when one of its overloads is
// a function and the first one is another template: D calls the function.
package void checkNoFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
) {
    const set = elaboration.symbolOf(symbol);
    const module_ = elaboration.scopeOf(set.module_);
    foreach (each; elaboration.overloadsOf(set))
        if (module_.template_(each).isFunction)
            scope_.notImplemented(node, functionAndTemplate);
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


// Whether `template_`, one of the functions of `set`, has other parameters
// than each function before it.
package bool isNewOverload(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Symbol set,
    in TemplateIndex template_,
) {
    import snakebite.frontends.rules.requests: plainFunction;

    if (set.template_ == template_)
        return true;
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


// Whether D can take two functions with one name and the same types of
// parameters for different ones, or for one function with one body.
private bool canDiffer(
    in Scope scope_,
    in TemplateIndex first,
    in TemplateIndex second,
) @safe {
    import std.algorithm.searching: any;
    import std.range: only;

    const attributes = scope_.template_(first).attributes;
    // D infers the attributes of a function that has no type.
    return attributes != scope_.template_(second).attributes
        || only(first, second).any!((index) {
            const function_ = &scope_.template_(index);
            return function_.block.isNone || function_.attributes.isStatic
                || function_.attributes.saysWhere
                || scope_.isAbsent(function_.type);
        });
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
