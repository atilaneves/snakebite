// The types of functions, and the values that point to a function.
module snakebite.frontends.rules.functiontypes;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.functions:
    declaredFinding, DeclaredFunction, Finding, isInferred;
import snakebite.frontends.rules.meanings: FunctionIndex, Meaning;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    FunctionTypeUse, isRef, PassedAs, passingOf;


// Whether `type` is the type of a function, or a pointer to one.
package bool hasFunction(ref TypeTable types, in Type type)
    @safe nothrow pure
{
    const kind = types.kindOf(type);
    return kind == TypeTable.Kind.functionLiteral
        || kind == TypeTable.Kind.function_ || types.isFunctionPointer(type);
}


// The type that the `functionType` at `node` is.
package Meaning functionTypeAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.syntax.representation: BasicType;

    const resultNode = scope_.firstChild(node);
    const result = typeAt(elaboration, scope_, resultNode);
    if (result.isNull)
        return Meaning.invalid;
    if (elaboration.hasInout(result.get))
        scope_.notImplemented(node, "`inout` in the type of a function");
    const first = elaboration.typeParameters.length;
    scope held = elaboration.typeParameters.truncatedAtEnd;
    foreach (child; scope_.childrenAfter(node, resultNode)) {
        const type = typeAt(elaboration, scope_, scope_.firstChild(child));
        if (type.isNull || type.get.isAny(BasicType.void_))
            return Meaning.invalid;
        if (elaboration.hasInout(type.get))
            scope_.notImplemented(node, "`inout` in the type of a function");
        elaboration.typeParameters.put(TypeTable.ParameterType(
            type.get,
            scope_.node(child).passing,
        ));
    }
    const use = scope_.node(node).functionTypeUse;
    const parameters = elaboration.typeParameters.items[first .. $];
    return Meaning(elaboration.functionOf(result.get, parameters, use));
}


// The type of the function `index`, whose address the code at `node` of
// `scope_` takes. The rules know its attributes.
package Type typeOfFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in FunctionIndex index,
) {
    import snakebite.frontends.syntax.representation: Safety, Template;

    const function_ = elaboration.functionAt(index);
    const template_ = &elaboration.templateOf(function_.instance);
    const own = elaboration.scopeOf(function_.instance);
    const attributes = template_.attributes;
    const isUnsure = function_.state == DeclaredFunction.State.inProgress
        && isInferred(elaboration, index);
    if (isUnsure || !function_.findings.isCertain)
        scope_.notImplemented(
            node,
            "the address of a function whose attributes are not certain",
        );
    const isOther = function_.hasThis || function_.returnsPlace
        || template_.extraArguments != Template.ExtraArguments.none
        || attributes.isProperty || attributes.isScope || attributes.isReturn
        || attributes.isLive || elaboration.hasInout(function_.returnType);
    if (isOther)
        scope_.notImplemented(node, "the address of this function");
    const first = elaboration.typeParameters.length;
    scope held = elaboration.typeParameters.truncatedAtEnd;
    // `auto`: it loses the nodes that are done.
    auto nodes = own.calledWith(
        elaboration.instance(function_.instance).template_,
    );
    foreach (parameter; elaboration.parametersOf(function_)) {
        const storage = own.storageOf(nodes.front);
        const passedAs = PassedAs(isRef: parameter.isRef);
        nodes.popFront;
        if (storage.isLazy || storage.isScope || storage.isReturn
                || elaboration.hasInout(parameter.type))
            scope_.notImplemented(node, "the address of this function");
        elaboration.typeParameters.put(TypeTable.ParameterType(
            parameter.type,
            passingOf(passedAs, storage),
        ));
    }
    const findings = function_.findings;
    const isTrusted = attributes.safety == Safety.trusted;
    const isSafe = findings.safe == Finding.kept;
    const safety = isSafe ? Safety.safe : Safety.inferred;
    const use = FunctionTypeUse.of(
        attributes.linkage,
        isTrusted ? Safety.trusted : safety,
        findings.pure_ == Finding.kept,
        findings.nothrow_ == Finding.kept,
        findings.nogc == Finding.kept,
    );
    const parameters = elaboration.typeParameters.items[first .. $];
    return elaboration.functionOf(function_.returnType, parameters, use);
}


// What the rules for a call know of a function of the type `type`, whose code
// only the program knows when it runs.
package FunctionIndex functionOfType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
) {
    import snakebite.frontends.rules.layouts: factsOf, isPassedInMemory;
    import snakebite.frontends.syntax.representation: Safety;
    import std.range: walkLength;

    const known = elaboration.knownFunctionOf(type);
    if (!known.isNone)
        return known;
    const use = elaboration.useOf(type);
    DeclaredFunction result = { state: DeclaredFunction.State.valid };
    result.findings.returnType = elaboration.nextOf(type);
    const isSafe = use.safety != Safety.inferred;
    result.findings.safe = declaredFinding(isSafe);
    result.findings.pure_ = declaredFinding(use.isPure);
    result.findings.nothrow_ = declaredFinding(use.isNothrow);
    result.findings.nogc = declaredFinding(use.isNogc);
    // `auto`: `walkLength` and the loop go over it.
    auto parameters = elaboration.parameterTypes(type);
    result.numParameters = cast(uint) parameters.walkLength;
    result.firstParameter = elaboration.addParameters(result.numParameters);
    uint numDone;
    foreach (each; parameters) {
        // `auto`: it gets its place.
        auto parameter = DeclaredFunction.Parameter(
            type: each.type,
            isRef: each.passing.isRef,
            isInCaller: !each.passing.isRef
                && isPassedInMemory(elaboration, each.type),
        );
        parameter.offset =
            result.frame.reserve(factsOf(elaboration, scope_, parameter));
        elaboration.setParameter(result.firstParameter + numDone++, parameter);
    }
    const index = elaboration.addFunction(result);
    elaboration.setFunctionOf(type, index);
    return index;
}
