module snakebite.backends.api;


private:


import snakebite.backends.statistics: CompilationStatistics;
import snakebite.program: Program;
import snakebite.start.data: FunctionHandle, ModuleStart, StartData;


private alias DModule = imported!"snakebite.frontend.ast".Module;


// The handle of a backend that runs a function from its declaration.
public final class DeclarationHandle: FunctionHandle {
    private imported!"snakebite.frontend.ast".FuncDeclaration _function;
    private Backend _backend;

    public this(
        Backend backend, imported!"snakebite.frontend.ast".FuncDeclaration function_,
    ) {
        _backend = backend;
        _function = function_;
    }

    public override void call(void* returnPlace, void*[] args) {
        _backend.call(_function, returnPlace, args);
    }
}


// Owns one backend: the only release of the execution state the backend
// made for the calling thread while that thread lives (its frame stacks
// stay GC roots until then; the end of a thread also releases it). A site
// that holds the handle cannot forget to release.
// The backend itself stays on the GC heap: callback entries and guest
// finalizers can still reach it. A handle must not be a member of a GC
// object: the destructor calls a virtual function, and the GC can finalize
// the backend first.
public struct Owned(B : Backend) {
    private B _backend;

    @disable this(this);

    public this(B backend) {
        _backend = backend;
    }

    static if (!__traits(isAbstractClass, B)) {
        public this(const Program program) {
            _backend = new B(program);
        }
    }

    ~this() {
        // `release` is protected: through the base class it is visible here.
        Backend base = _backend;
        if (base !is null)
            base.release;
    }

    public B backend() {
        return _backend;
    }

    alias backend this;
}


public abstract class Backend {
    import snakebite.frontend.ast: FuncDeclaration;
    import snakebite.image.rootexports: RootBinding;

    // The program this backend runs. Whether a callee is interpreted or
    // called natively is the program's one decision (`whereDefined`),
    // so every backend is constructed knowing which program it runs.
    protected const Program _program;

    protected this(const Program program) {
        _program = program;
    }

    // The storage of the start data of this backend. The address does not
    // change. `startData` fills it.
    protected abstract ref StartData startDataStorage();

    private shared bool _startBuilt;

    // Ends the owner's execution-state lifetime. Active calls keep their
    // state until return or unwind. Later callbacks can still enter the
    // reachable backend, and release their state when they finish. Guest
    // thread-local storage remains valid for pointers into its variables.
    protected void release() {
    }

    // Cumulative statistics, live: the compiler of a backend with a
    // compilation phase updates them while the program runs. Backends without
    // one leave the default empty result.
    public final ref const(CompilationStatistics) compilationStatistics() const {
        return _compilation;
    }

    protected CompilationStatistics _compilation;

    // Invoke one guest function. `args` and the value written to
    // `returnPlace` are in native layout, exactly as compiled D would lay
    // them out; `null` for `returnPlace` means the result is discarded
    // (e.g. a `void` function, or a caller that does not need the value).
    // Type information travels only through `function_`'s dmd type, not
    // through the untyped `void*[]`.
    //
    // `args[i]` points at the native bytes of parameter `i`; for a `ref`
    // or `out` parameter those bytes are the target's own address, one
    // pointer wide - the same convention a callback re-entry already
    // uses. When `function_` has a hidden `this` (a member method or a
    // nested function that reads an outer member's `this`), `args[0]` is
    // that same shape one more time, before the declared parameters: the
    // address of a pointer-sized word holding the context.
    //
    // For a value-returning callee, `returnPlace` must be exactly the
    // return type's size. For a `ref`-returning callee, `returnPlace`
    // must be pointer-sized: the callee hands back the result's own
    // address, not its value, the same word compiled D returns in `rax`.
    //
    // A guest failure (a failed assert, an uncaught guest exception) throws
    // a host exception, the same as `eval`.
    //
    // Guest state persists across calls on one instance: a REPL keeps one
    // backend for the whole session, so declarations from earlier cells are
    // visible to later ones.
    public abstract void call(
        FuncDeclaration function_, void* returnPlace, void*[] args,
    );

    // The bytes of the process-wide `static` or `__gshared` variable
    // `variable`, in native layout, or empty when this backend keeps no
    // static storage between calls (CTFE evaluates each call in isolation).
    // Module phases use it to do what dmd's glue layer does with the gate
    // of a module destructor.
    public abstract imported!"snakebite.native.staticstore".Placed staticStorage(
        imported!"snakebite.frontend.ast".VarDeclaration variable,
    );

    // The handle of `function_` in this backend, for `FunctionHandle.call`. A
    // handle is valid for the life of the backend. The backend decides when
    // the function is compiled: the bytecode backend compiles it at the
    // first call of the handle. The start data (`StartData`) needs a frontend
    // declaration in this and in `staticStorage`, and nowhere else.
    public abstract FunctionHandle compiledFunction(FuncDeclaration function_);

    // Bind the native address of a root definition to its existing callback
    // entry, after the image has its linked addresses.
    public const(void)* rootCallback(in string name, const(RootBinding)* root) {
        import snakebite.failure.report: internalFailure;

        internalFailure("a backend without native callbacks received a root export");
    }

    // The storage of the `ModuleStart` of `module_`. It must stay at its
    // address for the life of the backend. The default is a heap block.
    protected ModuleStart* moduleStartStorage(
        DModule module_,
    ) {
        return new ModuleStart;
    }

    // The start data of the program, built once (see `buildStartData`).
    public final ref StartData startData() {
        import core.atomic: atomicLoad, atomicStore, MemoryOrder;
        import snakebite.start.builder: buildStartData;
        import snakebite.frontend.compiler: withCompilerLock;

        if (!atomicLoad!(MemoryOrder.acq)(_startBuilt))
            withCompilerLock({
                if (atomicLoad(_startBuilt))
                    return;

                // `buildStartData` writes each `ModuleStart` in place, so a
                // failure can leave them half filled. The next call builds
                // again and resets them.
                startDataStorage = buildStartData(
                    cast(Program) _program, &compiledFunction, &staticStorage,
                    &moduleStartStorage);
                atomicStore!(MemoryOrder.rel)(_startBuilt, true);
            });
        return startDataStorage;
    }

    // Execute one synthesised `string`-returning function and return its
    // result. The guest renders the value itself (`std.conv.text`), so the
    // returned string is a natively laid out value like any other; nothing
    // is boxed or marshalled. A `Throwable` that escapes propagates to the
    // caller.
    //
    // Guest state persists across calls on one instance: a REPL keeps one
    // backend for the whole session, so declarations from earlier cells are
    // visible to later ones.
    //
    // Collapses into `call` once `call` can return a native `string`.
    public abstract string eval(FuncDeclaration function_);
}
