// The functions of one name that are no templates.
module snakebite.frontends.rules.plainfunctions;


private:


import snakebite.frontends.rules.elaboration:
    CallArgument, Elaboration, Scope;
import snakebite.frontends.rules.functions: DeclaredFunction;
import snakebite.frontends.rules.meanings: FunctionIndex, Meaning, Symbol;
import snakebite.frontends.rules.requests: plainFunction;
import snakebite.frontends.rules.typeconversions: Match;
import snakebite.frontends.rules.value: Addressable;
import snakebite.frontends.syntax.numbers: NodeIndex;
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
                "a function and a template with one name",
            );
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
        scope_.notImplemented(
            node,
            "the choice between two functions that both match",
        );
    return numExact == 0 ? possibleOne : exactOne;
}


private bool isOneFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Symbol set,
) {
    import std.range: dropOne;

    return elaboration.overloadsOf(set).dropOne.empty;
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


// Stops when a function of `set` after the first one, which is `function_`,
// takes the same arguments as that one: D permits it only when one of the two
// has no body.
package void checkOthers(Lookup)(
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
        if (isSame)
            scope_.notImplemented(
                node,
                "two functions with one name and the same parameters",
            );
    }
}
