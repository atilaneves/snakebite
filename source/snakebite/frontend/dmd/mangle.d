module snakebite.frontend.dmd.mangle;


private:


import snakebite.failure.report: internalFailure;


// LDC permits an external reference without a definition. Only a strong
// reference can cause the linker to take a member of an archive.
public bool isWeakReference(imported!"dmd.declaration".Declaration declaration)
        @safe pure nothrow @nogc {
    version (LDC) {
        import gen.dpragma: LDCPragma;

        return declaration.llvmInternal == LDCPragma.LLVMextern_weak;
    } else
        return false;
}


// A function's type is not complete until dmd has run semantic on its
// body when the type is inferred: `auto`/`auto ref` return types, and
// attribute inference (`pure`, `nothrow`, `@nogc`, `@safe`, `scope`/
// `return` on parameters) for a template, an `auto` function, a nested
// function, or a lambda. Compiled D never mangles, calls, or classifies
// such a function before its own semantic reaches the expression that
// first needs it - taking its address, calling it, instantiating it -
// because `dmd.funcsem.functionSemantic` is the one gate every such site
// in dmd's own frontend (`expressionsem.d`, `typesem.d`) calls first.
// Snakebite mangles and classifies functions on demand, long after any
// particular guest program decided it needed one, so nothing upstream
// guarantees `functionSemantic` already ran for it - this calls that
// exact function, rather than re-deriving its conditions (`inferRetType`,
// the `STC.inference` attribute-inference flag - `funcsem.d`), so the
// answer can never drift from dmd's own.
//
// `functionSemantic` itself decides whether `functionSemantic3` (body
// semantic) is actually required - a function with no inference pending
// returns immediately without forcing it. Every site below that reads or
// mangles a `FuncDeclaration`'s type must call this (directly, or through
// `mangledNameOf`) before it does, or before `dmd.mangle.mangleExact`
// ever sees the declaration: `mangleExact` caches its answer on the
// declaration itself (`fd.mangleString`) the first time it runs, so one
// premature call poisons that cache for the rest of the process.
public void completeFunctionType(
    imported!"dmd.func".FuncDeclaration function_,
) {
    import core.atomic: atomicLoad, MemoryOrder;
    import dmd.dsymbol: PASS;
    import snakebite.frontend.compiler:
        diagnosticMessage, forceIfNeeded, inFrontend;

    // Acquire load - see `snakebite.frontend.compiler.forceIfNeeded`'s
    // own doc for why the unlocked check needs that much, not a plain
    // field read. A function with nothing left to infer never reaches
    // `PASS.semantic3done` through `functionSemantic` alone (it returns
    // without forcing `functionSemantic3` at all), so this ready check
    // only ever skips the lock for a function some other forcing call -
    // this one or `snakebite.frontend.dmd.delegates`'s - already drove
    // all the way through; every other function retakes the lock and
    // calls `functionSemantic` again, which is exactly as cheap as dmd's
    // own repeat calls from `expressionsem.d`/`typesem.d`, never a guess
    // at when it is safe to skip.
    forceIfNeeded(
        () => atomicLoad!(MemoryOrder.acq)(function_.semanticRun)
            >= PASS.semantic3done,
        () {
            // dmd's own callers never mangle past a failed
            // `functionSemantic`: `glue/toobj.d`'s `finishVtbl` fails the
            // whole compile, and `expressionsem.d` replaces the
            // expression with an `ErrorExp` instead of reading the
            // function's type. `mangleExact` has no such guard - it
            // caches whatever the type looks like right now
            // (`fd.mangleString`) forever, so mangling past a failure
            // would poison that cache with a wrong name. No trigger is
            // reachable: every dependency is compiled natively, so its
            // bodies already passed semantic before snakebite ever sees
            // them; read dmd's own captured diagnostic here, before
            // `withCompilerLock`
            // resets it on exit, so the message carries dmd's real error
            // rather than a made-up one.
            if (!inFrontend!"functionSemantic"(function_)) {
                import std.string: fromStringz;

                internalFailure("dmd failed to complete " ~
                    function_.toChars.fromStringz.idup ~
                    "'s semantic before mangling: " ~ diagnosticMessage);
            }
        },
    );
}

// As `completeFunctionType`, for every `FuncDeclaration` `symbol` is
// mangled inside of, including `symbol` itself when it is one. A nested
// symbol's own mangled name recurses through each enclosing declaration's
// name (`dmd.mangle.package.mangleParent`), and, for a `FuncDeclaration`
// parent, through that function's own mangled signature - so that parent's
// type must already be complete the same way `symbol`'s own would need to
// be. Walks `Dsymbol.parent`, the same chain `mangleParent` itself walks,
// not `toParent2` (a different, closure-ownership chain `snakebite.
// frontend.dmd.delegates` uses for a different question).
public void completeMangleTargets(imported!"dmd.dsymbol".Dsymbol symbol) {
    import snakebite.frontend.compiler: withCompilerQuery;

    if (symbol in names.completed)
        return;

    withCompilerQuery({
        for (auto current = symbol; current !is null; current = current.parent)
            if (auto function_ = current.isFuncDeclaration)
                completeFunctionType(function_);
        names.completed[symbol] = true;
    });
}

// The complete, dmd-exact mangled linker name of `function_`, for
// resolving its native address or registering it under a dependency
// image's linker name. The one function every such site must call
// instead of `dmd.mangle.mangleExact` directly - see `completeFunctionType`
// for why a direct call can be wrong.
public const(char)[] mangledNameOf(
    imported!"dmd.func".FuncDeclaration function_,
) {
    import snakebite.frontend.compiler: inFrontend, withCompilerQuery;
    import std.string: fromStringz;

    if (auto found = function_ in names.mangled)
        return *found;

    const(char)[] result;
    withCompilerQuery({
        completeMangleTargets(function_);
        result = inFrontend!"mangleExact"(function_).fromStringz;
        names.mangled[function_] = result;
    });
    return result;
}

// DMD keeps a completed mangled name on its declaration permanently. Each
// thread retains that finished result too, so symbol lookup need not wait
// for unrelated semantic work. Publishing follows successful completion;
// an unfinished signature must never enter either cache.
private struct ThreadNames {
    size_t generation;
    bool[imported!"dmd.dsymbol".Dsymbol] completed;
    const(char)[][imported!"dmd.func".FuncDeclaration] mangled;
}

private ThreadNames _names;

private ref ThreadNames names() {
    import snakebite.frontend.compiler: metadataGeneration;

    const generation = metadataGeneration;
    if (_names.generation != generation)
        _names = ThreadNames(generation);
    return _names;
}

public string nativeSymbolName(imported!"dmd.declaration".Declaration symbol) {
    import dmd.common.outbuffer: OutBuffer;
    import snakebite.frontend.compiler: inFrontend;

    // `symbol` is never itself a function (every caller branches to
    // `snakebite.ffi.plan.PlanCache.addressOf`/`mangledNameOf` for that -
    // see each caller's own `isFuncDeclaration` check), but it can still
    // be nested inside one (a native module's own `static` local variable)
    // whose mangled name recurses through that function's own mangled
    // signature - see `completeMangleTargets`.
    completeMangleTargets(symbol);
    OutBuffer name;
    inFrontend!"mangleToBuffer"(symbol, name);
    return name[].idup;
}
