module snakebite.frontends.rules.symbols;


private:


import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.functions: DeclaredFunction;
import snakebite.frontends.rules.variables: DeclaredVariable;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, ModuleIndex, NodeIndex;


// Something that the code takes from another object by its linker symbol.
package struct OutsideSymbol {
    package IdentifierNumber symbol;
    // The declaration.
    package ModuleIndex module_;
    package NodeIndex node;
}


// Stops when the program itself defines a symbol that its code takes from
// another object, or when two modules define one symbol: the linker then
// decides what the code gets. The rules know of all functions and variables.
package void checkSymbols(Lookup)(ref Elaboration!Lookup elaboration) {
    // `auto`: it gets each symbol.
    auto definitions = Definitions!Lookup(&elaboration);
    foreach (index; elaboration.functionIndices) {
        const function_ = elaboration.functionAt(index);
        // The function of a type, which a pointer calls, has no instance.
        if (!function_.isCompiled && !function_.instance.isNone)
            definitions.add(
                ownSymbolOf(elaboration, function_),
                elaboration.instance(function_.instance).module_,
            );
    }
    foreach (index; elaboration.variableIndices) {
        const variable = elaboration.variableAt(index);
        if (!variable.record.isExtern)
            definitions.add(
                ownSymbolOf(elaboration, variable),
                variable.module_,
            );
    }
    foreach (outside; elaboration.outsideSymbols)
        if (outside.symbol in definitions._modules)
            elaboration.scopeOf(outside.module_).notImplemented(
                outside.node,
                "a declaration of a symbol that the program defines",
            );
}


// The symbols that the program defines.
private struct Definitions(Lookup) {
    private Elaboration!Lookup* _elaboration;
    private ModuleIndex[IdentifierNumber] _modules;

    // Adds `symbol`, which can be none, of the module `module_`.
    private void add(in IdentifierNumber symbol, in ModuleIndex module_) {
        if (symbol.isNone || !_elaboration.isRoot(module_))
            return;
        const known = symbol in _modules;
        if (known !is null && *known != module_)
            _elaboration.scopeOf(module_).notImplementedAt(
                /*position*/ 0,
                "a symbol that two modules define",
            );
        _modules[symbol] = module_;
    }
}


// The linker symbol of `function_` when the source gives it: the name of the
// function or the one of a `pragma(mangle)`. None when dmd makes another one.
package IdentifierNumber ownSymbolOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction function_,
) {
    import snakebite.frontends.rules.mangling: hasPlainSymbol;
    import snakebite.frontends.syntax.representation: Template;

    const template_ = &elaboration.templateOf(function_.instance);
    const scope_ = elaboration.scopeOf(function_.instance);
    const symbolName = template_.attributes.symbolName;
    if (!symbolName.isNone)
        return scope_.identifierOf(symbolName);
    const isPlain = elaboration.instance(function_.instance).outer.isNone
        && template_.form == Template.Form.function_
        && hasPlainSymbol(template_.attributes.linkage);
    return isPlain
        ? scope_.identifierOf(template_.name)
        : IdentifierNumber.init;
}


// As above, for a variable.
package IdentifierNumber ownSymbolOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredVariable variable,
) {
    import snakebite.frontends.rules.mangling: hasPlainSymbol;

    const record = variable.record;
    if (!record.symbolName.isNone)
        return elaboration.scopeOf(variable).identifierOf(record.symbolName);
    return variable.instance.isNone && hasPlainSymbol(record.linkage)
        ? variable.name
        : IdentifierNumber.init;
}
