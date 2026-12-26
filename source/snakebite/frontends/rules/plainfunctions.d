// The functions of one name that are no templates.
module snakebite.frontends.rules.plainfunctions;


private:


import snakebite.frontends.rules.elaboration:
    CallArgument, Elaboration, Scope;
import snakebite.frontends.rules.functions: DeclaredFunction;
import snakebite.frontends.rules.meanings: FunctionIndex, Meaning, Symbol;
import snakebite.frontends.rules.overloads: twoMatches;
import snakebite.frontends.rules.requests: plainFunction;
import snakebite.frontends.rules.typeconversions: Match;
import snakebite.frontends.rules.value: Addressable;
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
    if (module_.template_(set.template_).form != Template.Form.function_)
        return false;
    checkNoTemplate(elaboration, module_, symbol);
    return true;
}


// Stops when `symbol`, which has a function that is no template, also has a
// template. They are in the module of `scope_`.
package void checkNoTemplate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning symbol,
) {
    foreach (each; elaboration.overloadsOf(elaboration.symbolOf(symbol)))
        if (scope_.template_(each).form != Template.Form.function_)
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


// The function of `symbol`, whose functions are no templates, that the call at
// `node` with the arguments `called` means.
package Meaning chosenFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning symbol,
    in CallArgument[] called,
) {
    const set = elaboration.symbolOf(symbol);
    // The call finds out if the arguments go to the one function.
    if (isOneFunction(elaboration, set))
        return plainFunction(elaboration, scope_, node, set, set.template_);
    if (hasOtherProperty(elaboration, set))
        return Meaning.invalid;
    // Not `auto`, which is `const` here: the loop finds them.
    Meaning exactOne = Meaning.invalid;
    Meaning possibleOne = Meaning.invalid;
    uint numExact;
    uint numPossible;
    foreach (each; elaboration.overloadsOf(set)) {
        const meaning = plainFunction(elaboration, scope_, node, set, each);
        if (!meaning.isValid)
            return meaning;
        final switch (fitOf(
            elaboration,
            elaboration.functionAt(meaning.function_),
            called,
        )) with (Fit) {
            case none:
                break;
            case possible:
                possibleOne = meaning;
                ++numPossible;
                break;
            case exact:
                exactOne = meaning;
                ++numExact;
        }
    }
    if (numExact > 1 || (numExact == 0 && numPossible > 1))
        scope_.notImplemented(node, twoMatches);
    return numExact == 0 ? possibleOne : exactOne;
}


private bool isOneFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Symbol set,
) {
    import std.range: dropOne;

    return elaboration.overloadsOf(set).dropOne.empty;
}


// Whether some of the functions of `set` are a `@property` and some are not. D
// refuses this only at a call of one of them.
private bool hasOtherProperty(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Symbol set,
) {
    import std.algorithm.searching: any;

    const scope_ = elaboration.scopeOf(set.module_);
    const isFirst = scope_.template_(set.template_).attributes.isProperty;
    return elaboration.overloadsOf(set).any!(
        each => scope_.template_(each).attributes.isProperty != isFirst,
    );
}


// How the arguments of a call go to a function.
private enum Fit {
    none,
    // With a conversion, or this frontend does not know it.
    possible,
    exact,
}


private Fit fitOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction function_,
    in CallArgument[] called,
) {
    import snakebite.frontends.rules.calls: matchOf;
    import std.algorithm.searching: any;

    const parameters = elaboration.parametersOf(function_);
    const scope_ = elaboration.scopeOf(function_.instance);
    if (called.length > parameters.length || parameters[called.length .. $]
            .any!(parameter => scope_.isAbsent(parameter.default_)))
        return Fit.none;
    // `auto`: each argument can make it worse.
    auto result = Fit.exact;
    foreach (i, argument; called) {
        const parameter = parameters[i];
        if (parameter.isRef && argument.value.addressable == Addressable.no)
            return Fit.none;
        const match = matchOf(
            elaboration,
            argument.value.type,
            parameter.type,
            parameter.isRef,
        );
        if (!match.isNull && match.get == Match.none)
            return Fit.none;
        if (match.isNull || match.get != Match.exact)
            result = Fit.possible;
    }
    return result;
}


// Whether D refuses a function of `set` after the first one, which is
// `function_`, because that one takes the same arguments. Stops when they do
// but D can permit it.
package bool isRepeated(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Symbol set,
    in FunctionIndex function_,
) {
    import std.algorithm.comparison: equal;
    import std.range: dropOne;

    foreach (each; elaboration.overloadsOf(set).dropOne) {
        const node = scope_.template_(each).calledWith;
        const other = plainFunction(elaboration, scope_, node, set, each);
        if (!other.isFunction)
            continue;
        const isSame = equal!((a, b) => a.type == b.type && a.isRef == b.isRef)(
            elaboration.parametersOf(elaboration.functionAt(function_)),
            elaboration.parametersOf(elaboration.functionAt(other.function_)),
        );
        if (!isSame)
            continue;
        if (canDiffer(scope_, set.template_, each))
            scope_.notImplemented(
                node,
                "two functions with one name and the same parameters",
            );
        return true;
    }
    return false;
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
    return !attributes.isSamePromise(scope_.template_(second).attributes)
        || only(first, second).any!((index) {
            const function_ = scope_.template_(index);
            return function_.block.isNone
                || function_.attributes.hasMore
                || scope_.isAbsent(function_.type);
        });
}
