module snakebite.frontend.dmd.delegates;


private:


import dmd.declaration: Declaration, VarDeclaration;
import dmd.dsymbol: Dsymbol;
import dmd.expression: Expression;
import dmd.func: FuncDeclaration;
import dmd.mtype: Type;


// `__ctfe`: dmd's own semantic pass (`expressionsem.d`) introduces this
// `VarDeclaration` wherever guest source reads `__ctfe`, sharing one
// instance across the whole compile rather than declaring it in any
// function's own frame - `outerFunctionOf` on it resolves to `null`, which
// both backends would otherwise read as "not a local variable this
// function can address" and reject outright. dmd's own code generator
// defines it as `false` at run time (`true` is reserved for dmd's CTFE
// engine, which never calls into either backend), so both backends fold a
// read of it to a constant `false` instead of resolving it as a variable.
// Compare the interned identifier, not source spelling that guest code
// could imitate.
public bool isCtfeVariable(Declaration variable) {
    import dmd.id: Id;

    return variable.ident is Id.ctfe;
}


// Whether `function_` needs a heap-allocated closure rather than living in
// its caller's own activation frame. dmd also says so itself
// (`requiresClosure`) for the functions between a variable and the function
// that uses it. For the others the rule is the one that the two frontends
// share.
//
// `closureVars`, the variables the analysis walks, are collected by
// `functionSemantic3` (body semantic), so the answer is only trustworthy
// after that pass: a function dmd never analysed eagerly (one in a non-root
// module, reached through a delegate) would otherwise answer `false` to
// one backend and, once analysed, `true` to the other.
public bool functionNeedsClosure(FuncDeclaration function_) {
    import snakebite.language.context.closure: needsClosure;

    runSemantic3(function_);
    if (function_.requiresClosure)
        return true;
    // `auto`: the rule can tell it something.
    auto facts = ClosureFacts(function_);
    return needsClosure(facts);
}


// What `needsClosure` asks about the function `_outer`.
private struct ClosureFacts {
    private FuncDeclaration _outer;

    public FuncDeclaration[] users() {
        import dmd.id: Id;

        FuncDeclaration[] result;
        foreach (variable; _outer.closureVars)
            foreach (user; variable.nestedrefs)
                // The outer function itself calls its contracts.
                if (user.ident != Id.require && user.ident != Id.ensure)
                    result ~= user;
        return result;
    }

    public FuncDeclaration[] outwardFrom(FuncDeclaration function_) {
        import dmd.dsymbolsem: toParentP;

        FuncDeclaration[] result;
        for (Dsymbol each = function_; each !is null && each !is _outer;
                each = each.toParentP(_outer))
            if (auto found = each.isFuncDeclaration)
                result ~= found;
        return result;
    }

    public FuncDeclaration[] callersOf(FuncDeclaration function_) {
        return function_.siblingCallers[];
    }

    public bool isMember(FuncDeclaration function_) {
        return function_.isThis() !is null;
    }

    public bool hasAddressTaken(FuncDeclaration function_) {
        return function_.tookAddressOf != 0;
    }

    // dmd did it for itself: it sets `requiresClosure`.
    public void requireFrom(FuncDeclaration) {
    }
}

// Runs `function_`'s body semantic, which sets `vthis`, `closureVars` and
// `hasDualContext`.
//
// `forceIfNeeded`'s own doc explains why reading `semanticRun` first,
// unlocked, and skipping the call below when it already says
// `semantic3done`, is exactly as safe as `functionSemantic3`'s own gate -
// never a guess at it. The read itself is `atomicLoad!(MemoryOrder.acq)`,
// not a plain field read - see `forceIfNeeded`'s doc for why the unlocked
// check needs that much, even though `semanticRun` is dmd's own plain
// field.
public void runSemantic3(FuncDeclaration function_) {
    import core.atomic: atomicLoad, MemoryOrder;
    import dmd.dsymbol: PASS;
    import snakebite.frontend.compiler: forceIfNeeded;

    forceIfNeeded!"functionSemantic3"(
        () => atomicLoad!(MemoryOrder.acq)(function_.semanticRun)
            >= PASS.semantic3done,
        function_,
    );
}

// DMD's `declareThis` derives the context parameter from `isThis` and
// `isNested`, including dual-context functions. These declaration facts
// also cover bodyless native methods. Analysing a native method's body
// just to count arguments does unnecessary work and can leave deferred
// TypeInfo work for a later parse with different compiler flags.
// A function literal still needs semantic inference: an inferred function
// pointer can retain a provisional `vthis`, so its token is the authority.
public bool hasHiddenThis(FuncDeclaration function_) {
    import dmd.tokens: TOK;

    function_ = function_.toAliasFunc;
    if (auto literal = function_.isFuncLiteralDeclaration) {
        runSemantic3(function_);
        return literal.tok == TOK.delegate_;
    }
    return function_.isThis() !is null || function_.isNested();
}

public import snakebite.frontend.dmd.functions: outerFunctionOf;

// Whether `symbol` has two contexts: a function or aggregate template
// instantiated with an alias to a local symbol of another function or
// aggregate than the one that declares it. Use the parent comparison
// from DMD's `declareThis`; counting context arguments must not analyse
// the body of a native callee.
public bool isDualContext(Dsymbol symbol) {
    if (auto function_ = symbol.isFuncDeclaration) {
        const target = function_.toAliasFunc;
        return target.toParent2 !is target.toParentLocal;
    }

    auto aggregate = symbol.isAggregateDeclaration;
    return aggregate !is null && aggregate.vthis2 !is null;
}

// The function whose context `function_` receives as its hidden argument,
// or in word 0 of its pair when it has two contexts; `null` when no
// function encloses it. The context of a nested function that has two is
// the one of the function that declares its template, not of the function
// that owns the alias.
public FuncDeclaration nestedContextOwnerOf(FuncDeclaration function_) {
    if (!isDualContext(function_))
        return outerFunctionOf(function_);

    auto parent = function_.toParentLocal;
    while (parent !is null && parent.isFuncDeclaration is null)
        parent = parent.toParent2;
    return parent is null ? null : parent.isFuncDeclaration;
}

// What a `DelegateExp` (`&nested`) or a delegate-typed `FuncExp` (a
// closure literal bound to a delegate) needs, decided from dmd facts alone
// - nothing a particular backend's own representation of a frame or a
// closure affects. `function_` is `null` in the result when `function_` is
// null or `type` is not `Tdelegate` (a plain function pointer takes neither
// backend's delegate path at all). dmd always sets `DelegateExp.func` and
// `FuncExp.fd`, and a delegate expression always has a delegate type, so a
// backend treats a `null` result as a broken invariant.
//
// A hidden context can be needed by a call to another nested function,
// even when this function reads no outer variables itself. Keep that link
// whenever the frontend gives the function a hidden context parameter.
// `contextOwner` identifies the enclosing frame or heap closure it needs.
public struct DelegateTarget {
    public FuncDeclaration function_;
    public bool needsContext;
    public FuncDeclaration contextOwner;
    public Expression receiver;
    public bool receiverIsAddress;
    public bool virtualDispatch;

    // The temporary dmd declares to hold the pair of contexts of a
    // dual-context function; the delegate's context word is its address.
    public VarDeclaration contextPair;
}

public DelegateTarget delegateTargetOf(
    FuncDeclaration function_, Type type,
    imported!"dmd.expression".Expression receiver = null,
    VarDeclaration contextPair = null,
) {
    import dmd.astenums: Tdelegate, Tstruct;
    import snakebite.frontend.dmd.dispatch: usesVtable;
    import snakebite.frontend.typefacts: baseType;

    if (function_ is null || type.baseType.ty != Tdelegate)
        return DelegateTarget.init;

    if (function_.isThis !is null)
        return DelegateTarget(function_, false, null, receiver,
            receiver !is null && receiver.type.baseType.ty == Tstruct,
            receiver !is null && usesVtable(function_,
                receiver.isSuperExp !is null || receiver.isDotTypeExp !is null),
            contextPair);

    if (!hasHiddenThis(function_))
        return DelegateTarget(function_, false, null);

    auto contextOwner = nestedContextOwnerOf(function_);
    if (contextOwner is null && function_.outerVars.length)
        contextOwner = outerFunctionOf(function_.outerVars[0]);
    // A literal outside every function, such as an enum member's value,
    // has no frame to point at: compiled D gives it a null context.
    return DelegateTarget(
        function_, contextOwner !is null, contextOwner,
        null, false, false, contextPair);
}
