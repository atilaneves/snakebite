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
    FunctionTypeUse, normalised, Passing;


// Whether `type` is the type of a function, a pointer to one, or a delegate.
package bool hasFunction(ref TypeTable types, in Type type)
    @safe nothrow pure
{
    const kind = types.kindOf(type);
    return kind == TypeTable.Kind.functionLiteral
        || kind == TypeTable.Kind.function_ || kind == TypeTable.Kind.delegate_
        || types.isFunctionPointer(type);
}


// The type that the `functionType` at `node` is: the one of a function or of a
// delegate.
package Meaning functionTypeAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.ffi.argumentplan: Linkage;
    import snakebite.frontends.rules.compiletime:
        meaningOf, typeAt, typeOfMeaning;
    import snakebite.frontends.rules.functions: canBeOut;
    import snakebite.frontends.rules.layouts: hasPointers;
    import snakebite.frontends.rules.typetable: isClassOrInterface;
    import snakebite.frontends.syntax.representation:
        BasicType, Template;

    const resultNode = scope_.firstChild(node);
    const result = typeAt(elaboration, scope_, resultNode);
    if (result.isNull)
        return Meaning.invalid;
    const use = scope_.node(node).functionTypeUse.normalised;
    if (!isPart(elaboration, scope_, node, result.get))
        return Meaning.invalid;
    const first = elaboration.typeParameters.length;
    scope held = elaboration.typeParameters.truncatedAtEnd;
    // Whether a `return` that is gone leaves a `scope`.
    // `auto`: a parameter makes it another one.
    auto isScopeHidden = false;
    // Adds a parameter that is a `type`. Returns whether D permits it.
    bool add(in Type type, Passing passing) {
        const isValid = type.isAny(BasicType.void_)
            ? passing.storage.isLazy
            : isPart(elaboration, scope_, node, type);
        if (!isValid || (passing.storage.isOut && !canBeOut(elaboration, type)))
            return false;
        // A `return` that says nothing makes no other type.
        const losesReturn = passing.storage.isReturn && !passing.isRef
            && !use.isRef && !result.get.isAny(BasicType.void_)
            && !hasPointers(elaboration, result.get);
        if (losesReturn)
            passing.storage.isReturn = false;
        isScopeHidden = isScopeHidden || losesReturn;
        elaboration.typeParameters.put(TypeTable.ParameterType(type, passing));
        return true;
    }
    // `auto`: the last one stays.
    auto last = Passing.init;
    foreach (child; scope_.childrenAfter(node, resultNode)) {
        last = scope_.node(child).passing;
        const typeNode = scope_.firstChild(child);
        const meaning = meaningOf(elaboration, scope_, typeNode);
        if (!meaning.isSequence) {
            const type = typeOfMeaning(elaboration, scope_, typeNode, meaning);
            if (type.isNull || !add(type.get, last))
                return Meaning.invalid;
            continue;
        }
        // Each type of a sequence is the one of a parameter.
        foreach (item; elaboration.itemsOf(meaning)) {
            if (!item.isType || !add(item.type, last))
                return Meaning.invalid;
        }
    }
    // `auto`: the last one can change.
    auto parameters = elaboration.typeParameters.items[first .. $];
    final switch (use.extraArguments) with (Template.ExtraArguments) {
        case none:
            break;
        case untyped:
            // A function of C finds them after a parameter.
            if (use.linkage != Linkage.d && parameters.length == 0)
                return Meaning.invalid;
            break;
        case typed: {
            if (parameters.length == 0)
                scope_.notImplemented(node, "a `...` after an empty sequence");
            const kind = elaboration.kindOf(parameters[$ - 1].type);
            if (kind != TypeTable.Kind.dynamicArray && !kind.isClassOrInterface)
                break;
            // The caller has such an argument in its frame, so D gives it a
            // `scope` that makes no other type.
            if (last.storage.isReturn)
                return Meaning.invalid;
            parameters[$ - 1].passing.storage.isScope = false;
        }
    }
    const type = elaboration.functionOf(result.get, parameters, use);
    if (isScopeHidden)
        elaboration.noteInferred(type, scope_, node);
    return Meaning(
        scope_.node(node).isDelegate ? elaboration.delegateOf(type) : type,
    );
}


// Whether D permits `type` as the one of a result or a parameter of the type of
// a function at `node`.
private bool isPart(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    if (elaboration.hasInout(type))
        scope_.notImplemented(node, "`inout` in the type of a function");
    const kind = elaboration.kindOf(type);
    if (kind == TypeTable.Kind.functionLiteral)
        scope_.notImplemented(node, "a value of the type of a function");
    return kind != TypeTable.Kind.function_;
}


// The type of the function `index`, whose address the code at `node` of
// `scope_` takes. The rules know its attributes.
package Type typeOfFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in FunctionIndex index,
) {
    import snakebite.frontends.rules.layouts: hasPointers;
    import snakebite.frontends.syntax.representation: Safety, Template;
    import std.algorithm.searching: any;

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
        nodes.popFront;
        if (storage.isLazy || storage.isReturn
                || elaboration.hasInout(parameter.type))
            scope_.notImplemented(node, "the address of this function");
        elaboration.typeParameters.put(TypeTable.ParameterType(
            parameter.type,
            Passing.of(parameter.isRef, storage),
        ));
    }
    const findings = function_.findings;
    const isTrusted = attributes.safety == Safety.trusted;
    const isSafe = findings.safe == Finding.kept;
    const safety = isSafe ? Safety.safe : Safety.inferred;
    const FunctionTypeUse use = {
        linkage: attributes.linkage,
        safety: isTrusted ? Safety.trusted : safety,
        isPure: findings.pure_ == Finding.kept,
        isNothrow: findings.nothrow_ == Finding.kept,
        isNogc: findings.nogc == Finding.kept,
    };
    const parameters = elaboration.typeParameters.items[first .. $];
    const type = elaboration
        .functionOf(function_.returnType, parameters, use.normalised);
    const canGetScope = isInferred(elaboration, index)
        && parameters.any!(each => hasPointers(elaboration, each.type));
    if (canGetScope)
        elaboration.noteInferred(type, scope_, node);
    return type;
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
