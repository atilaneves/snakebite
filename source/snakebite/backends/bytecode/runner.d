module snakebite.backends.bytecode.runner;


// The machinery that executes compiled bytecode: the execution states of
// the threads, the JIT, and the call from the host into a compiled function.
// It holds none of the compiled code and none of the compiler, and it
// imports no frontend module.
private:

import snakebite.backends.bytecode.jitsetting: JitSetting;
import snakebite.backends.bytecode.program: Program;
import snakebite.backends.bytecode.vm: Function, Vm;
import snakebite.ffi.callback: CallbackCall;
import snakebite.host.executionstates: ExecutionStates;
import snakebite.start.data: FunctionHandle;
import snakebite.stack.tls: TlsSlots;


// A `Function` holds the address of the JIT instance and the execution
// states hold delegates of this object, so the address of a `Runner` must
// never change. Hold it as a field of a class object.
public struct Runner {
    import snakebite.backends.bytecode.jit: jitSupported;

    // Each native stack needs its own guest frame stack. Fibers can resume
    // out of nesting order, so they cannot share one LIFO stack.
    // Entries are owned and released by their host thread (ADR-0006).
    private ExecutionStates!(Vm*) _vms;
    // Set by `end` when no host code holds a callback entry, so that no
    // guest code of this runner can run again once its states are gone.
    private shared bool _jitCodeCanGo;
    // What the functions run by this runner do with the JIT.
    private JitSetting _jit;
    private bool delegate() _hasCallbackEntries;
    // Set for a backend made for a save: its functions are not ready to
    // execute, so `call` ends the process.
    private bool _refusesExecution;
    // The JIT code region and the other JIT state. Its address never
    // changes, and each `Function` compiled for this runner points to it.
    // `releaseJitCode` frees the region.
    static if (jitSupported) {
        import snakebite.backends.bytecode.jit: JitInstance;

        private JitInstance _jitInstance;

        package JitInstance* jitInstance() @safe @nogc nothrow pure return {
            return &_jitInstance;
        }
    } else {
        package void* jitInstance() @safe @nogc nothrow pure {
            return null;
        }
    }

    @disable this(this);

    // `tlsSlots` gives the guest TLS slots of a new execution state.
    // `onIdle` runs when a thread has no state left. `hasCallbackEntries`
    // tells, when `end` runs, whether host code still holds a callback entry
    // that can call a guest function.
    public this(
        in JitSetting jit,
        TlsSlots* delegate() tlsSlots,
        void delegate() onIdle,
        bool delegate() hasCallbackEntries,
    ) {
        import snakebite.host.threads: heapNew;
        import snakebite.stack.frames: defaultFrameCapacity;

        _jit = jit;
        static if (jitSupported)
            if (jit.enabled)
                _jitInstance.prepareCompilerStack;
        _hasCallbackEntries = hasCallbackEntries;
        _vms = ExecutionStates!(Vm*)(() {
            return heapNew!Vm(defaultFrameCapacity, tlsSlots());
        }, onIdle, &releaseJitCode);
    }

    public void refuseExecution() @safe @nogc nothrow pure {
        _refusesExecution = true;
    }

    public ref const(JitSetting) jitSetting() @safe @nogc nothrow pure const return {
        return _jit;
    }

    // The owner ends the runner. The JIT code goes when no guest code can
    // run: host code holds no callback entry, and (`ExecutionStates`) no
    // thread has an execution state left, which is checked when the last
    // one ends. Active calls and fibers keep a state until they return.
    public void end() {
        import core.atomic: atomicStore;

        static if (jitSupported)
            atomicStore(_jitCodeCanGo, !_hasCallbackEntries());
        _vms.end;
    }

    private void releaseJitCode() nothrow @nogc {
        import core.atomic: atomicLoad;

        static if (jitSupported)
            if (atomicLoad(_jitCodeCanGo))
                _jitInstance.release;
    }

    version(unittest)
    public size_t executionStatesOfThisThread() {
        return _vms.count;
    }

    // The one host-to-guest entry. `args` are host-to-guest arguments in
    // native layout, one pointer per parameter, per `Backend.call`'s own
    // contract - each pointer holds the address of storage for that
    // parameter's native bytes, which for a `ref`/`out` parameter are the
    // target's own address. When the callee has a hidden `this`, `args[0]`
    // is that same shape one more time, before the declared parameters: the
    // address of a pointer-sized word holding the context.
    //
    // A `ref`-returning callee hands back the result's own address, not
    // its value - the same word compiled D returns in `rax`.
    //
    // `compiled` is already built and carries the layout that binds `args`
    // (`Function.hostCall`): binding `args` into `Vm.HostArgument`s and
    // running the compiled body touch no dmd state, so this takes no lock
    // of its own. A thread that held the compiler lock here while it
    // waited for another thread's callback - the way `Thread.join` waits
    // in `otherThread`/`concurrentThreads` guest code - would never see
    // that callback return (ADR-0006).
    public void call(
        const(Function)* compiled,
        void* returnPlace,
        scope const(void*)[] args,
        void* variadicCursor = null,
        const(void)* variadicTypes = null,
    ) {
        import snakebite.failure.report: internalFailure;

        if (_refusesExecution)
            internalFailure("a backend made for a save does not execute");

        const layout = &compiled.hostCall;
        layout.checkArgumentCount(args.length, "bytecode");

        Vm.HostArgument[16] inlineArguments = void;
        const count = layout.parameters.length
            + layout.hasHiddenThis
            + (variadicCursor !is null)
            + (variadicTypes !is null);
        auto arguments = count <= inlineArguments.length
            ? inlineArguments[0 .. count] : new Vm.HostArgument[count];
        size_t filled;

        scope const(void*)[] declaredArguments = args;
        if (layout.hasHiddenThis) {
            arguments[filled++] = Vm.HostArgument(
                layout.hiddenThis.offset, args[0], layout.hiddenThis.width);
            declaredArguments = args[1 .. $];
        }

        foreach (i, parameter; layout.parameters)
            arguments[filled++] = Vm.HostArgument(
                parameter.offset, declaredArguments[i], parameter.width);

        if (variadicCursor !is null) {
            assert(layout.variadicCursor != size_t.max);
            arguments[filled++] = Vm.HostArgument(
                layout.variadicCursor, &variadicCursor, size_t.sizeof);
        }
        if (variadicTypes !is null) {
            assert(layout.variadicTypes != size_t.max);
            arguments[filled++] = Vm.HostArgument(
                layout.variadicTypes, &variadicTypes, size_t.sizeof);
        }

        auto active = _vms.enter;
        active.state.call(*compiled, returnPlace, arguments[0 .. filled]);
    }

    // The frame stack that `call` uses on this thread.
    package auto frames() {
        // `auto`: the caller changes the stack of its state.
        auto active = _vms.enter;
        return active.state.frames;
    }

    // What a `CallbackBridge` calls when host code calls a callback entry
    // (ADR-0003). `context` is the address of the `Runner`.
    public extern(C) static void invokeCallback(
        void* context,
        scope CallbackCall* call,
    ) {
        (cast(Runner*) context).callGuestFromHost(call);
    }

    // The re-entry a pool entry (ADR-0003) reaches when host code calls a
    // guest function pointer or delegate. It shares `call` with the
    // program runner's top-level call: neither binds arguments on its
    // own, and `call.function_` - the word the backend recorded when the
    // callee was first compiled - is already built, so this takes no
    // compiler lock of its own, on whichever thread's VM is calling
    // (ADR-0006). A `Throwable` the body throws unwinds through the host
    // frames untouched (ADR-0004).
    private void callGuestFromHost(scope CallbackCall* call) {
        this.call(cast(const(Function)*) call.function_,
            call.returnPlace, call.arguments,
            call.variadicCursor, call.variadicTypes);
    }
}


// Wires `runner` to `program`, whatever filled the program: the compiler as
// it compiles, or a file. The runner gets the JIT setting and three delegates
// that only forward to the store and the plan store of the program, and the
// callback bridge of the program calls `runner` back. Neither moves after
// this: the delegates and the bridge hold their addresses, and a `Function`
// holds the JIT instance of the runner.
// `runner` is memory that no `Runner` holds yet (`= void`): a `Runner` has no
// default value, and a function cannot assign one to its place without
// building it at another address first.
public void wire(ref Program program, ref Runner runner, in JitSetting jit) {
    import core.lifetime: emplace;

    // On the heap: the runner keeps the delegates, and a delegate of a
    // closure of this function would end with this call.
    auto forwarding = new Forwarding(&program);
    emplace(&runner, jit,
        &forwarding.tlsSlots, &forwarding.release,
        &forwarding.hasCallbackEntries);
    program.plans.bindCallbacks(&Runner.invokeCallback, &runner);
}

private struct Forwarding {
    private Program* _program;

    TlsSlots* tlsSlots() {
        return _program.store.tlsSlots;
    }

    void release() {
        _program.store.release;
    }

    bool hasCallbackEntries() {
        return _program.plans.callbacks.hasEntries;
    }
}


public struct CompileStep {
    const(Function)* delegate() compute;
}

// The order of the two stores in `compileFirst` makes this true at every
// instant: a thread that reads a null `_step` then finds a non-null
// `_compiled`. `_compiled` is stored first and `_step` second, both with
// release; `_step` is read with acquire before `_compiled` is read
// again.
public final class StartFunction: FunctionHandle {
    private Runner* _runner;
    private const(Function)* _compiled;
    private CompileStep* _step;

    this(Runner* runner, CompileStep* step) {
        _runner = runner;
        _step = step;
    }

    // A handle of a function that is compiled already.
    this(Runner* runner, const(Function)* compiled) {
        _runner = runner;
        _compiled = compiled;
    }

    // The function, compiled by the step of this handle when no call did.
    public const(Function)* compiled() {
        import core.atomic: atomicLoad, MemoryOrder;

        auto compiled = atomicLoad!(MemoryOrder.acq)(_compiled);
        return compiled is null ? compileFirst() : compiled;
    }

    public override const(void)* compiledCode() {
        return compiled;
    }

    public override void call(void* returnPlace, void*[] args) {
        import core.atomic: atomicLoad, MemoryOrder;

        auto compiled = atomicLoad!(MemoryOrder.acq)(_compiled);
        if (compiled is null)
            compiled = compileFirst();
        _runner.call(compiled, returnPlace, args);
    }

    // Two threads can both run the step: `compileFunction` gives both
    // the same function.
    private const(Function)* compileFirst() {
        import core.atomic: atomicLoad, atomicStore, MemoryOrder;

        auto step = atomicLoad!(MemoryOrder.acq)(_step);
        if (step is null)
            // Another thread finished: it stored `_compiled` before it
            // stored the null.
            return atomicLoad!(MemoryOrder.acq)(_compiled);
        auto compiled = step.compute();
        atomicStore!(MemoryOrder.rel)(_compiled, compiled);
        atomicStore!(MemoryOrder.rel)(_step, null);
        return compiled;
    }
}
