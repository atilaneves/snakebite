module snakebite.backends.interpreter.walker;


private:

import snakebite.backends.interpreter.integeroperations: combine, shifted;
import snakebite.backends.interpreter.nodetree:
    AccessSite, CalleeResult, OuterVariable, TreeCallee, TreeFlow, TreeRoot,
    VariadicCallPlan, hasNoResult, isAggregate, isPair, isScalar, resultWordFor,
    rootOf;
import snakebite.backends.api: DeclarationHandle;
import snakebite.start.data: FunctionHandle;
import snakebite.frontend.typefacts: tryTypeFacts, truthFacts;



import snakebite.failure.report: internalFailure, SnakebiteException;

import std.conv: text;
import snakebite.native.arguments: CallArguments;


// Walks dmd's AST directly. The one invariant: a result is never boxed
// into a host-side representation - every expression is evaluated
// straight into a caller-designated native address, in native layout.
public final class Interpreter: imported!"snakebite.backends.api".Backend {
    import snakebite.frontend.ast: FuncDeclaration;
    import snakebite.program: Program;
    import snakebite.ffi: CallbackCall;
    import snakebite.start.data: StartData;
    import snakebite.host.threads: heapNew;
    import snakebite.host.executionstates: ExecutionStates;
    import snakebite.image.rootexports: RootBinding;

    // What every thread that runs this program shares: the caches that
    // are filled once per key, and the plan cache with its callback
    // bridge (ADR-0006).
    private Shared* _shared;
    // Each native stack needs independent execution state: a suspended Fiber
    // must not leave its active frame or expression state in another Fiber.
    // Entries are owned and released by their host thread (ADR-0006).
    private ExecutionStates!(Evaluator!false) _evaluators;
    private ExecutionStates!(Evaluator!true) _checkedEvaluators;
    // `-check=nullderef` is the one flag that the evaluator reads at its
    // dereference sites; the checked evaluator is a separate type so that
    // an unchecked one runs no code for it.
    private bool _checksNullDeref;
    private StartData _startData;

    public this(const Program program) {
        super(program);
        _shared = new Shared(program, &call);
        _shared.planStore.bindCallbacks(
            &invokeCallback,
            cast(void*) this,
            &prepareCallback,
        );
        import snakebite.language.checks: nullDerefPlanOf;

        _checksNullDeref = nullDerefPlanOf(program.checks).kind
            != FailurePlan.Kind.ignore;
        _evaluators = ExecutionStates!(Evaluator!false)(
            () => heapNew!(Evaluator!false)(_shared),
            () => _shared.world.data.release);
        _checkedEvaluators = ExecutionStates!(Evaluator!true)(
            () => heapNew!(Evaluator!true)(_shared),
            () => _shared.world.data.release);
        _shared.prepare = (function_) {
            prepareOnEvaluator(function_);
        };
    }

    // How many chunks of callback entries this instance's bridge has.
    version(unittest)
    public size_t callbackChunkCount() {
        return _shared.world.plans.callbackChunkCount;
    }

    protected override void release() {
        if (_checksNullDeref)
            _checkedEvaluators.end;
        else
            _evaluators.end;
    }

    public override void call(
        FuncDeclaration function_,
        void* returnPlace,
        void*[] args,
    ) {
        this.onEvaluator!((evaluator) =>
            evaluator.call(function_, returnPlace, args));
    }

    protected override ref StartData startDataStorage() {
        return _startData;
    }

    public override imported!"snakebite.native.staticstore".Placed staticStorage(
        imported!"snakebite.frontend.ast".VarDeclaration variable,
    ) {
        return _shared.world.data.storageOf(variable);
    }

    // The interpreter runs a declaration, so the declaration names it.
    public override FunctionHandle compiledFunction(FuncDeclaration function_) {
        return new DeclarationHandle(this, function_);
    }

    public override const(void)* rootCallback(
        in string name, const(RootBinding)* root,
    ) {
        return _shared.world.rootCallback(name, root);
    }

    private void prepareOnEvaluator(FuncDeclaration function_) {
        this.onEvaluator!((evaluator) => evaluator.prepareCallback(function_));
    }

    // The re-entry a pool entry (ADR-0003) reaches when host code calls
    // a guest function pointer or delegate, from any thread (ADR-0006).
    extern(C) private static void invokeCallback(
        void* context,
        CallbackCall* call,
    ) {
        version(unittest) import snakebite.host.sharedtable: PreparedExecution;
        auto interpreter = cast(Interpreter) context;
        version(unittest)
            auto preparedExecution = PreparedExecution(isFinalizerCallback(
                interpreter._shared.entryDeclarationOf(call.function_)));
        interpreter.onEvaluator!((evaluator) =>
            evaluator.callGuestFromHost(call));
    }

    version(unittest)
    private static bool isFinalizerCallback(FuncDeclaration function_) {
        if (function_.isDtorDeclaration !is null)
            return true;
        auto owner = function_.toParent2.isClassDeclaration;
        return owner !is null && owner.tidtor is function_;
    }

    private static void prepareCallback(
        void* context,
        const(void)* word,
    ) {
        auto interpreter = cast(Interpreter) context;
        interpreter.prepareOnEvaluator(
            interpreter._shared.entryDeclarationOf(word));
    }

    public override string eval(FuncDeclaration function_) {
        string result;
        call(function_, &result, []);
        return result;
    }

    version(unittest)
    public size_t executionStatesOfThisThread() {
        return _evaluators.count + _checkedEvaluators.count;
    }

    // These read the calling thread's own evaluator: correct for a
    // `version(unittest)` caller, which reads its own counters on the
    // same thread that made the calls being counted.
    version(unittest)
    public size_t nameLookups() {
        return this.onEvaluator!((evaluator) => evaluator.nameLookups());
    }

    version(unittest)
    public size_t typeLookups() {
        return this.onEvaluator!((evaluator) => evaluator.typeLookups());
    }

    version(unittest)
    public size_t symbolLookups() {
        return this.onEvaluator!((evaluator) => evaluator.symbolLookups());
    }

    // Frame layouts built on this thread - by this evaluator or by any
    // shared code it reaches - since the thread started. Global, so only a
    // difference between two readings on the same thread means anything.
    version(unittest)
    public size_t layoutBuilds() @safe @nogc nothrow const scope {
        import snakebite.language.layout.frame: FrameLayout;

        return FrameLayout.builds;
    }

}

import snakebite.failure.fault: GuestPosition, GuestRun, register, unregister;

// Runs `action` on the evaluator of the calling thread: made on its first
// entry, and guarded until the call returns. A free function, because a
// member that takes a closure as an alias parameter needs two contexts.
private auto onEvaluator(alias action)(Interpreter interpreter) {
    if (interpreter._checksNullDeref) {
        auto active = interpreter._checkedEvaluators.enter;
        return action(active.state);
    }
    auto active = interpreter._evaluators.enter;
    return action(active.state);
}

// A guest throw must remain distinguishable from a refusal to interpret a
// guest construct. The runner catches this wrapper, while interpreter
// failures travel as `SnakebiteException` and continue through the host
// unchanged.
//
// It lives on the C heap, because a destructor that the GC finalizer runs can
// throw, and the GC forbids an allocation there. `take` releases it: the
// unwinder holds no reference to a caught exception.
private final class GuestException: Exception {
    private InFlight* _flight;

    private static GuestException make(InFlight* flight) {
        import snakebite.host.threads: heapNew;

        return heapNew!GuestException(flight);
    }

    public this(InFlight* flight) {
        super(flight.object.msg);
        _flight = flight;
        if (flight.object.refcount)
            ++flight.object.refcount;
    }

    ~this() {
        if (_flight !is null)
            _d_delThrowable(_flight.object);
    }

    // The unwinding gets to `call`. The result is the class that a `catch`
    // there has to match.
    private TypeInfo_Class arrive(
        ref ExceptionsInFlight inFlight,
        in GuestCall call,
    ) {
        return inFlight.arrive(_flight, call);
    }

    private InFlight* take() {
        import snakebite.host.threads: heapDelete;

        auto flight = _flight;
        _flight = null;
        heapDelete(this);
        return flight;
    }
}

import snakebite.backends.interpreter.preparedfacts: PreparedFacts;
import snakebite.native.value: BitfieldAccess;
import snakebite.language.checks:
    BoundsCheck, CAssertCall, FailurePlan, hookOf, isUnanalysed;
import snakebite.frontend.dmd.dispatch: classReceiverOf, readsVtable;
import snakebite.language.call.selection: ValueCall;
import snakebite.failure.halt: isHalt;
import snakebite.language.traversal.lowering: LoweringVisitor;
import snakebite.language.operators.comparison:
    IdentityPlan, ComparisonPlan, comparisonPlan;
import snakebite.language.control.condition: IfPlan, LogicalPlan;
import snakebite.language.control.transfer: ControlFlowState,
    ScopeFrame, ScopePaths, scopePathsOf;
import snakebite.language.control.unwinding:
    CatchPlan, catchPlanOf, runsCleanups;
import snakebite.ffi.names: Linked;
import snakebite.language.storage.lifetime: AggregateInitPlan;
import snakebite.failure.inflight:
    catchMatches, ExceptionsInFlight, GuestCall, InFlight, isLost,
    runForHost, Taker;
import snakebite.language.control.cases: SwitchPlan, switchPlan, selectCase,
    gotoCaseTarget, gotoDefaultTarget;
import snakebite.backends.interpreter.temporarylifetime: TemporaryLifetime;
import snakebite.host.cstack: CStack;
import snakebite.language.traversal.fullexpression:
    FullExpressionScope;
import snakebite.language.layout.temporary: canRetainTemporaries;

// The state one program's evaluators share, whichever thread they run
// on (ADR-0006). Every table here is filled once per key - under its
// own `SharedTable` lock, and under the frontend compiler lock too only
// while a dmd forward reference still needs resolving
// (`snakebite.frontend.compiler.forceIfNeeded`) - and read without any
// lock after that, so the only thing an evaluator keeps for itself is
// its own execution state.
private struct Shared {
    import snakebite.native.signature: SignatureTable;
    import snakebite.native.staticstore: StaticStore;
    import snakebite.stack.tls: TlsSlots;
    import snakebite.host.threads: heapNew;
    import snakebite.ffi.callplanstore: CallPlanStore;
    import snakebite.frontend.ast: Catch, ClassDeclaration, FuncDeclaration,
        TryCatchStatement, TryFinallyStatement;
    import snakebite.ffi: CallPlan;
    import snakebite.program: Program;
    import snakebite.language.layout.frame: ClosureLayout, FrameLayout;
    import snakebite.language.context.chain: ClosurePlan, Hop;
    import snakebite.language.context.source: ContextSource;
    import snakebite.native.value: TypeFacts;
    import snakebite.language.statics.world: StaticWorld;
    import snakebite.native.value: BitfieldAccess;
    import snakebite.host.sharedtable: SharedTable;

    // The program being run: its `whereDefined` is the one decision
    // for whether a callee is walked or called natively.
    const Program program;
    // Declared before what points into it, so that it is destroyed after.
    // The interpreter keeps its own signatures, and uses this for the store
    // of its static data, its plans and its callback bridge.
    StaticStore store;
    CallPlanStore planStore;
    // The static data, type information, class information, call plans and
    // callable addresses of the program.
    StaticWorld world;
    // The reverse of `world.classRuntimeInfo`: which declaration a generated
    // `TypeInfo_Class` stands for. An object's own dynamic type is read
    // straight out of its native layout (word 0's vtable, slot 0 - the
    // same place a real compiled object keeps its `classinfo`), the same
    // way the bytecode VM reads it; this is the one place that answer
    // needs to travel back to the `ClassDeclaration` this backend still
    // dispatches virtual calls and `DeleteExp`'s destructor through. A
    // native object's own dynamic type is never a key here, since only
    // `classRuntimeInfo` below ever inserts one - that absence is how a
    // native receiver is told apart from a guest one. Keyed by the
    // `TypeInfo_Class` object's own address: `TypeInfo` compares and
    // hashes by name, and a native class can share a guest class's fully
    // qualified name (a root module also linked into this process), so a
    // name-keyed table would answer a native object with the guest
    // declaration.
    SharedTable!(const(void)*, ClassDeclaration) declarationOf;
    // Each guest function's frame layout, computed on that function's
    // first call and reused by every call after it.
    SharedTable!(LayoutKey, FrameLayout) layouts;
    // Each guest function's name for a fault report, made with its frame
    // layout: the signal handler reads it and can take no lock, which dmd
    // needs to make the name.
    SharedTable!(FuncDeclaration, const(char)[]) names;
    // The interned signatures of the layouts of this interpreter.
    SignatureTable signatures;
    // The FFI call adapter for a guest callee's own signature: whether it
    // returns by `ref`, and whether each declared parameter passes an
    // address or a value. `FrameLayout` describes storage, not the
    // calling convention layered on top of it, so this stays its own
    // table beside `layouts` - the bytecode compiler never reads a
    // `FuncDeclaration`'s call adapter at all, only an evaluator does,
    // on every call.
    SharedTable!(FuncDeclaration, CallShape) calls;
    // How each call through a value passes its arguments. The type of the
    // value never changes at a call site.
    SharedTable!(imported!"snakebite.frontend.ast".CallExp, ValueCall) valueCalls;
    // Storage for locals that dmd moves out of an activation frame when
    // it decides that the frame must survive its call.
    SharedTable!(FuncDeclaration, ClosurePlan) closurePlans;
    // The static-chain hops from one function's frame to an enclosing
    // function's context, keyed by that pair. Working the hops out builds
    // the frame layout of every function on the way, so it is done once
    // per pair and read back on every reach of a captured variable.
    SharedTable!(StaticChainKey, Hop[]) staticChains;
    // Each catch clause's own runtime type, resolved the first time
    // `visit(TryCatchStatement)` reaches it and reused by every throw
    // that later unwinds through it.
    SharedTable!(Catch, TypeInfo_Class) catchTypes;
    PreparedFacts facts;
    // The reverse of `callableAddress`: a real callable address any
    // evaluator handed out for a guest function, back to the declaration
    // it stands for, so a call through that same address - made by any
    // evaluator, not only the one that first resolved it - is interpreted
    // directly instead of crossing the FFI barrier to call itself.
    SharedTable!(const(void)*, FuncDeclaration) callableDeclarations;
    // The guest function behind each word registered with the callback
    // bridge: the bridge knows an entry by its signature only.
    SharedTable!(const(void)*, FuncDeclaration) entryDeclarations;
    // What an AST node's plan is, which depends on nothing but the node.
    // Each one is built once per node, by the first evaluator that reaches
    // it or by the preparation of a callback, and read without a lock
    // after that: a destructor that the GC finalizer runs cannot allocate.
    SharedTable!(TryCatchStatement, TryCatchPlan) tryCatchPlans;
    SharedTable!(TryFinallyStatement, FinallyPlan) finallyPlans;
    SharedTable!(FinallyKey, bool) finallyRuns;
    SharedTable!(FuncDeclaration, ScopePaths) scopePaths;
    SharedTable!(CallSiteKey, const(CallPlan)*) callSitePlans;
    SharedTable!(const(void)*, VariadicCallPlan) variadicCallPlans;
    // The guest functions whose preparation is complete, and how to
    // prepare one more.
    SharedTable!(FuncDeclaration, bool) prepared;
    void delegate(FuncDeclaration) prepare;

    // Runs a guest function from host code with native-layout arguments.
    private void delegate(FuncDeclaration, void*, void*[]) callGuest;

    this(const Program program, typeof(callGuest) callGuest) {
        this.program = program;
        this.callGuest = callGuest;
        planStore = CallPlanStore(program.dependencyImage);
        const plans = &planStore;
        store = StaticStore(() => heapNew!TlsSlots(plans));
        world = StaticWorld(program, &store, &planStore,
            StaticWorld.Backend(
                &guestWord,
                (method, address) {
                    if (const target = planStore.ready(address))
                        callableDeclarations.insert(target, method);
                },
                (declaration, info) {
                    declarationOf.insert(cast(const(void)*) info, declaration);
                }));
        facts = PreparedFacts(&world.data, &world.types, &signatures,
            &planStore);
    }

    // The guest function a registered entry word stands for. A word that
    // was registered through `registerEntry` always has one; a missing
    // word is a defect of this interpreter, not of the guest.
    FuncDeclaration entryDeclarationOf(const(void)* word) {
        if (auto found = word in entryDeclarations)
            return *found;
        throw new Exception(
            "interpreter: a native entry was reached for a word with no " ~
                "recorded guest function");
    }

    // The word of a guest function is its declaration. The function is
    // prepared before host code can call it.
    private const(void)* guestWord(FuncDeclaration method) {
        const(void)* word = cast(void*) method;
        if (!world.plans.isGuestWord(word)) {
            import snakebite.ffi.plan: nativeSignatureOf;

            entryDeclarations.insert(word, method);
            world.plans.registerEntry(word, nativeSignatureOf(method));
        }
        if (prepare !is null && method !in prepared)
            prepare(method);
        return word;
    }
}

private struct TryCatchPlan {
    import snakebite.frontend.ast: FuncDeclaration;

    CatchPlan!() catches;
    // The function that has the statement.
    FuncDeclaration function_;

    // The call of the function that has the frame `frame`.
    GuestCall callIn(in ubyte* frame) const @safe @nogc nothrow pure {
        return GuestCall(cast(const(void)*) function_, frame);
    }

    // The first clause for a class that the actual one matches, or null.
    const(CatchPlan!().Clause)* clauseFor(in TypeInfo_Class actual) const
        @nogc nothrow pure return
    {
        foreach (ref clause; catches.clauses)
            if (catchMatches(clause.type, actual))
                return &clause;
        return null;
    }

    // The clause for exactly the class `type`, or null.
    const(CatchPlan!().Clause)* clauseOf(in TypeInfo_Class type) const
        @nogc nothrow pure return
    {
        foreach (ref clause; catches.clauses)
            if (clause.type is type)
                return &clause;
        return null;
    }
}

// What a `try`/`finally` statement does whatever its body runs: whether the
// `finally` body runs when the body falls through, leaves with a jump other
// than a `goto`, or throws.
package struct FinallyPlan {
    import snakebite.frontend.ast: FuncDeclaration;

    // The function that has the statement.
    private FuncDeclaration function_;
    private bool fallThroughRuns;
    private bool transferRuns;
    private bool throwRuns;

    // As in `TryCatchPlan`.
    private GuestCall callIn(in ubyte* frame) const @safe @nogc nothrow pure {
        return GuestCall(cast(const(void)*) function_, frame);
    }
}

// Whether a `finally` body runs depends on the statement, how control
// leaves it, and where it goes: `destination` is the statement that a `goto`
// lands on, and null for every other way out.
private struct FinallyKey {
    enum Exit { gotoScope, fallThrough, transfer }

    const(void)* statement;
    const(void)* destination;
    Exit exit;
}

private struct CallSiteKey {
    const(void)* callSite;
    const(void)* function_;
}

private enum LayoutKind { body, parameters }

// A native call binds arguments; explicit guest entry can still execute
// the same declaration's body and therefore needs a separate full layout.
private struct LayoutKey {
    import snakebite.frontend.ast: FuncDeclaration;

    FuncDeclaration function_;
    LayoutKind kind;
}

// `CallAdapter` paired with one `CallAdapter.Argument` per declared
// parameter, parallel to `FrameLayout.parameters` - both are pure
// functions of the same `FuncDeclaration`'s type, so both are worked
// out from it together and kept in one table.
private struct CallShape {
    import snakebite.ffi: CallAdapter;

    private CallAdapter adapter;
    private CallAdapter.Argument[] arguments;
}

// The evaluation context: executes statements and evaluates expressions,
// always into the current destination (`_type` bytes at `_place`),
// resolving parameter reads against the currently executing function's
// frame. One class covers statement and expression nodes both, so the
// (type, place, frame) context lives in one spot instead of being copied
// between visitor types. Any node kind it does not know throws, naming
// the node, instead of silently doing nothing. One evaluator serves one
// thread (ADR-0006): it owns that thread's frame stack and execution
// state, and reads every per-function answer from the `Shared` tables
// the program's evaluators fill together.
extern(C++) private final class Evaluator(bool nullChecks): LoweringVisitor {
    import snakebite.language.storage.lifetime: InitStep, NewPlan;
    import snakebite.language.call.selection: CallSelection;
    import snakebite.program: Program;
    import snakebite.frontend.dmd.delegates:
        DelegateTarget, isCtfeVariable, outerFunctionOf;
    import snakebite.language.layout.frame: ClosureLayout, FrameLayout;
    import snakebite.language.context.chain: ClosurePlan, Hop;
    import snakebite.language.context.source:
        ContextSource, PairPlan, contextSourceOf, pairPlanOf;
    import snakebite.backends.interpreter.scout: BodyScout, Preparation;
    import snakebite.language.statics.classinfo;
    import snakebite.frontend.ast: AddAssignExp, AddExp, AddrExp, AndAssignExp,
        AndExp, ArrayLengthExp, ArrayLiteralExp, AssertExp, AssignExp,
        AssocArrayLiteralExp, BinAssignExp, BinExp, BlitExp, BreakStatement,
        CallExp, CaseStatement, CastExp, CatAssignExp, Catch, CatDcharAssignExp,
        CatExp, ClassDeclaration, ClassReferenceExp, CmpExp, ComExp, CommaExp,
        ComplexExp, CompoundStatement, CondExp, ConstructExp, ContinueStatement,
        Declaration, DeclarationExp, DefaultStatement, DelegateExp,
        DelegateFuncptrExp, DelegatePtrExp, DeleteExp, DivAssignExp, DivExp,
        DoStatement, DotTypeExp, DotVarExp, EqualExp, EXP, Expression,
        Expressions, ExpStatement, ForStatement, FuncDeclaration, FuncExp,
        GotoCaseStatement, GotoDefaultStatement, GotoStatement, Identifier,
        IdentityExp, IfStatement, ImportStatement, IndexExp, IntegerExp,
        isIntegral, LabelStatement, Loc, LogicalExp, MinAssignExp, MinExp,
        ModAssignExp, ModExp, MulAssignExp, MulExp, NegExp, NewExp, nextOf,
        NotExp, NullExp, OrAssignExp, OrExp, PostExp, PtrExp, RealExp,
        ReturnStatement, ScopeGuardStatement, ScopeStatement, ShlAssignExp,
        ShlExp, ShrAssignExp, ShrExp, SliceExp, Statement, STC, StringExp,
        StructLiteralExp, SuperExp, SwitchErrorStatement, SwitchStatement,
        SymOffExp, Taarray, Tarray, Tbool, Tchar, Tclass, Tdelegate, Terror,
        Tfunction, ThisExp, Tint64, Tnoreturn, Tpointer, TryCatchStatement,
        TryFinallyStatement, Tsarray, Tstruct, Ttuple, Tuns32, Tuns8, Tvoid,
        Twchar, TY, Type, TypeFunction, TypeidExp, UnaExp,
        UnrolledLoopStatement, UshrAssignExp, UshrExp, VarArg, VarDeclaration,
        VarExp, VectorArrayExp, VectorExp, WithStatement, XorAssignExp, XorExp;
    import snakebite.stack.frames: FrameStack, defaultFrameCapacity;
    import snakebite.backends.interpreter.faultslot:
        ResultWord, faultSlotOf, fastFrameLead, frameLead, pushCallFrame,
        resultPlaceOf, resultWordOf, siteOf;
    import snakebite.backends.interpreter.stackpieces: StackPieces;
    import snakebite.language.call.druntimehook: DruntimeHook;
    import snakebite.ffi:
        CallAdapter, CallbackCall, CallPlan, CallResult, PlanCache;
    import snakebite.frontend.dmd.functions: typeFunctionOf;
    import snakebite.frontend.typefacts:
        initializerRunsForEffect, initializerValueOf;
    import snakebite.native.value: isIntegralSize, TypeFacts;
    import object:
        Error, Exception, Throwable, TypeInfo, TypeInfo_Class,
        TypeInfo_Tuple;
    import snakebite.frontend.typefacts: integerValue;
    import snakebite.frontend.typefacts: baseType;
    import snakebite.language.statics.data: NativeData;
    import snakebite.frontend.dmd.mangle: nativeSymbolName;
    import snakebite.language.statics.typeinfo: RuntimeTypes;

    alias visit = LoweringVisitor.visit;

    package Shared* _shared;
    // Every guest frame this thread runs lives in this one frame stack,
    // bump-allocated on call and popped on return. Frames never move;
    // overflow throws loudly.
    package FrameStack _frames;
    // The storage of the rvalues of the full expression that this thread
    // runs (`FrameRelease`).
    package ubyte* _rvalueArea;
    private StackPieces _stack;
    package NativeData* _nativeData;
    // This thread's reads of the shared tables, counted.
    private Cache!(LayoutKey, FrameLayout) _layouts;
    private Cache!(FuncDeclaration, CallShape) _calls;
    private Cache!(CallExp, ValueCall) _valueCalls;
    private CallExp _lastValueCallSite;
    private ValueCall* _lastValueCall;
    // The backing bytes of a closure are kept in `_allocations`, so a
    // delegate can retain this context after the frame stack has popped
    // the call.
    private Cache!(FuncDeclaration, ClosurePlan) _closurePlans;
    private Cache!(StaticChainKey, Hop[]) _staticChains;
    package CallSelection* _callSelection;
    version(unittest) private size_t _staticLookups;
    // A guest pointer can live in an unscanned frame, so the evaluator keeps
    // each backing allocation reachable for as long as guest state can be.
    private void[][] _allocations;
    private Cache!(Catch, TypeInfo_Class) _catchTypes;
    // A `try` with a `catch` whose body runs, in the call with the frame
    // `_frame`.
    private struct ActiveTry {
        private const(TryCatchPlan)* _plan;
        private const(ubyte)* _frame;

        private GuestCall call() const @safe @nogc nothrow pure {
            return _plan.callIn(_frame);
        }

        private const(CatchPlan!().Clause)* clauseFor(
            in TypeInfo_Class actual,
        ) const @nogc nothrow pure {
            return _plan.clauseFor(actual);
        }
    }

    // Those a throw can reach, innermost last. They live on the C heap:
    // entering one inside a destructor that the GC finalizer runs cannot
    // allocate from the GC. A plan belongs to the shared table, so nothing here
    // needs the GC to keep it.
    private CStack!ActiveTry _activeTries;
    private ExceptionsInFlight _inFlight;
    package RuntimeTypes* _runtimeTypes;
    // The program being run: its `whereDefined` is the one decision
    // for whether a callee is walked here or called natively, made on every
    // call this evaluator makes.
    package const Program _program;
    // How to reach each already-compiled function this guest calls,
    // worked out on that function's first call and reused by every call
    // after it - the same cold-path-once shape as `_layouts`. Shared by
    // every thread's own evaluator (ADR-0006): owned by `Shared`, read
    // through this pointer.
    package PlanCache* _plans;
    // A call expression is one call site, even when a loop visits it many
    // times. The plan cache remains the cold path; this side cache keeps
    // the prepared plan with the AST call site that uses it.
    private struct CallSitePlan {
        private Expression _callSite;
        private FuncDeclaration _function;
        private const(CallPlan)* _plan;
    }

    private CallSitePlan _lastCallSitePlan;
    private struct CalleeContextSlot {
        CallSiteKey key;
        const(ContextSource)* plan;
    }
    private CalleeContextSlot[16] _recentCalleeContexts;

    version(unittest) private size_t _typeLookups;
    // The function whose body the preparation walks.
    private FuncDeclaration _preparing;
    // The functions that this thread prepares and has not finished: the
    // preparation of one function reaches the entry of another.
    private bool[FuncDeclaration] _started;
    // The plans of the bit fields most recently used, found by the
    // address of the declaration, so that a loop over a few bit fields
    // does not hash on each access.
    private static struct BitfieldSlot {
        VarDeclaration field;
        BitfieldAccess plan;
    }
    private BitfieldSlot[16] _recentBitfields;
    // Expression-scoped rvalues and temporary destructors have one owner.
    package TemporaryLifetime _temporaries;
    // The most recently asked-about `Type` and its facts: dmd interns
    // basic types, so a loop revisiting the same `int` node hits this
    // every time - a pointer compare instead of an AA hash lookup - and
    // only asks the fact owner on an actual change of type.
    private Type _cachedType;
    private TypeFacts _cachedFacts;
    // The hash lookups this evaluator makes through another type's
    // interface rather than through a `Cache` of its own: a frame
    // layout's `offsetOf`, and an FFI plan's `of`. Counted at the call
    // and by hand, so what is counted is what this evaluator asks for -
    // one query, one lookup. Whatever the callee does inside to answer is
    // its own, and is not counted here.
    version(unittest) private size_t _foreignNameLookups;
    // The destination: while walking statements, the enclosing function's
    // return type and return place; `evaluate` narrows it to each
    // subexpression's own destination.
    package Type _type;
    // `_type`'s facts, narrowed alongside it by `evaluate` so a node
    // visiting its own destination type - the common case - reads `_facts`
    // directly instead of paying a `factsOf` lookup for a type it is
    // already sitting on.
    private TypeFacts _facts;
    package void* _place;
    // The currently executing function's frame.
    private ubyte* _frameBase;
    package const(FrameLayout)* _layout;
    private const(ClosurePlan)* _activeClosurePlan;
    // The currently executing function's own declaration - `frameOf`'s
    // starting point for walking the static chain up from wherever
    // execution currently is, one hop of `outerVars`' own reasoning per
    // level of nesting.
    package FuncDeclaration _function;
    // A label stays pending while its wrapped statement is entered. The
    // wrapped loop takes it, even when dmd put a scope block between them.
    package Identifier _pendingLoopLabel;
    // The tree whose nodes are being built (`Uninitialised`); each node that
    // syncs later names it.
    package TreeRoot* _treeRoot;
    // The state of the innermost call that has one: a guard, or a claim
    // (`claim`). It lives as long as its call, so no two calls that run at
    // the same time have the same one.
    private CallState* _innermost;
    // The frame of `_innermost`, in the evaluator so that the end of a call
    // tests for its claim with one load.
    private ubyte* _innermostFrame;
    // The records of the claims, reused: the first `_claimCount` are in use,
    // in the order that the calls made them.
    private CallState*[] _claims;
    private size_t _claimCount;
    // The frame of the running call, whose fault slot names the full
    // expression the call runs. Every call sets it, and gives back the frame
    // of its caller when it returns. An exception that leaves a call without
    // a guard skips that: what catches puts it back (`RunningCall`).
    private ubyte* _faultFrame;
    // The accessor whose load or store runs, or null: the access is one
    // instruction, so a fault in it is the accessor's, not its caller's.
    package AccessSite* _access;
    // The guard or claim of the call that `_type`, `_facts`, `_frameBase`,
    // `_layout`, `_activeClosurePlan`, `_pendingLoopLabel`,
    // `_controlFlow`, `_returned` and `ctfeBlockDepth` (the function's
    // fields) describe. A call whose tree nodes run none of the original
    // evaluator leaves them to an outer call (`syncTree`).
    private CallState* _fieldsOwner;
    // A control transfer carries DMD's resolved statement destination. The
    // state also records when a function is being resumed at that statement,
    // so every enclosing visitor can continue its normal statement sequence.
    package ControlFlowState _controlFlow;
    private SwitchStatement _switchStatement;
    private CStack!(void*) _activationAllocations;
    // Set when a halt starts to unwind this thread: no guest code runs on
    // the way up. A halt ends the thread that halts, so another thread of
    // the program keeps its cleanups.
    private bool _halted;
    private GuestRun _guestRun;
    // `extern(D)`: only `Visitor`'s `visit` overloads need the C++
    // linkage.
    extern(D) public this(Shared* shared_) {
        _shared = shared_;
        _program = shared_.program;
        _nativeData = &shared_.world.data;
        _runtimeTypes = &shared_.world.types;
        _plans = &shared_.world.plans;
        _callSelection = &shared_.world.callSelection;
        _layouts = Cache!(LayoutKey, FrameLayout)(&shared_.layouts);
        _calls = Cache!(FuncDeclaration, CallShape)(&shared_.calls);
        _valueCalls = Cache!(CallExp, ValueCall)(&shared_.valueCalls);
        _closurePlans =
            Cache!(FuncDeclaration, ClosurePlan)(&shared_.closurePlans);
        _staticChains =
            Cache!(StaticChainKey, Hop[])(&shared_.staticChains);
        _catchTypes = Cache!(Catch, TypeInfo_Class)(&shared_.catchTypes);
        _frames = FrameStack(defaultFrameCapacity);
        _temporaries = TemporaryLifetime(
            &destroyTemporary,
            &destroyTemporaryAtThrow,
            &endsTemporaries,
        );
        // The first touch of this thread's thread-local table allocates,
        // and a destructor that the GC finalizer runs cannot.
        _nativeData.tlsSlots;
    }

    extern(D) private bool endsTemporaries(Expression root) {
        return _shared.facts.endsTemporaries(_function, root);
    }

    // Runs `function_` against a fresh top-level frame, mirroring the
    // `Backend.call` contract: `returnPlace` is where the result goes
    // (`null` if the caller does not want it), `args` are host-to-guest
    // arguments in native layout. `extern(D)`: a dynamic array
    // parameter is not valid on an `extern(C++)` method, and this one is
    // never called from C++ - only `Visitor`'s `visit` overloads need
    // that linkage.
    //
    // The compiler lock is not held across the call (ADR-0006): every
    // answer that still needs dmd's own analysis is worked out on its
    // own slow path, under that lock only while the analysis is not
    // already done (`forceIfNeeded`), and read back without it after
    // (`Cache.build`). A thread that held the lock while it waited for
    // another thread's callback would otherwise never see that callback
    // return, since the callback's own slow paths need the same lock.
    extern(D) final void call(
        FuncDeclaration function_,
        void* returnPlace,
        void*[] args,
    ) {
        runHostToGuest(function_, returnPlace, args);
    }

    // The interpreter's one host-to-guest entry. The program runner's
    // top-level call (`call`) and a callback's re-entry
    // (`callGuestFromHost`) both reach guest code only here - neither
    // binds arguments on its own. `args` are host-to-guest arguments in
    // native layout, one pointer per parameter, per `Backend.call`'s own
    // contract - each pointer holds the address of storage for that
    // parameter's native bytes, which for a `ref`/`out` parameter are the
    // target's own address. When the callee has a hidden `this`, `args[0]`
    // is that same shape one more time, before the declared parameters:
    // the address of a pointer-sized word holding the context - the one
    // convention `CallPlan.call` and a callback's own `addresses` already
    // use for it.
    //
    // A `ref`-returning callee hands back the result's own address, not
    // its value - the same word compiled D returns in `rax` - so
    // `returnPlace` must be pointer-sized for one of those, exactly as a
    // callback re-entry already required.
    //
    // This nests under the caller's own pending temporaries
    // (`withTemporaryLifetime`) rather than a fresh top-level lifetime: at
    // true top level `_temporaries.length` is 0, so the nested form is
    // already the same as starting one from empty, and every release path
    // here runs in `scope(exit)`, so no earlier call can leave temporaries
    // behind that a separate top-level backstop would need to clean up.
    // This also suspends the caller's expression state around the
    // callee's body (`withNestedCall`) - the same protection a guest call
    // site gives a callee it reaches mid-expression (`executeCall`). A
    // callback can fire while an outer guest expression still owns
    // pending temporaries; a top-level call owns none, so the nesting
    // costs it nothing.
    extern(D) private void runHostToGuest(
        FuncDeclaration function_,
        void* returnPlace,
        scope const(void*)[] args,
        void* variadicCursor = null,
        const(void)* variadicTypes = null,
    ) {
        // A re-entry on this execution state already has the correct native
        // stack and its controlled owner. Other Fibers have other evaluators.
        if (_frames.backendEntry !is null) {
            executeHostToGuest(function_, returnPlace, args,
                variadicCursor, variadicTypes);
            return;
        }

        runHostToGuestInPlace(
            function_, returnPlace, args, variadicCursor, variadicTypes);
    }

    extern(D) private void runHostToGuestInPlace(
        FuncDeclaration function_,
        void* returnPlace,
        scope const(void*)[] args,
        void* variadicCursor,
        const(void)* variadicTypes,
    ) {
        ubyte entry; // Only its address matters: it marks an active entry.
        auto parent = _frames.backendEntry; // Restored as a mutable entry link.
        const frameMark = _frames.mark;
        auto guard = CallStateGuard(this, null);
        scope(exit) {
            unregister(&_guestRun);
            _frames.backendEntry = parent;
            if (_frames.mark > frameMark)
                _frames.release(frameMark);
        }
        _frames.backendEntry = &entry;
        const stackEntry = _stack.enter;
        _guestRun = GuestRun(
            cast(void*) this, &guestPosition,
            // The lower end of the native stack that the walker runs on is
            // not known through the public API.
            null, stackEntry.stackTop,
        );
        register(&_guestRun);
        executeHostToGuest(function_, returnPlace, args,
            variadicCursor, variadicTypes);
    }

    // The word of the running call that names its full expression: null
    // while no guest call runs.
    private const(void)** faultSlot() @system @nogc nothrow pure {
        return _faultFrame is null ? null : faultSlotOf(_faultFrame);
    }

    // What the fault handler reads: the function that runs, and the line of
    // the full expression that runs in it. Native code that the guest calls
    // runs inside the expression that calls it, and a fault there names the
    // line of that call.
    extern(D) private static GuestPosition guestPosition(void* context)
    nothrow @nogc {
        import std.string: fromStringz;

        auto evaluator = cast(Evaluator) context;
        auto function_ = evaluator._function;
        const(void)* position;
        if (auto site = evaluator._access) {
            function_ = site.function_;
            position = site.position;
        } else {
            auto slot = evaluator.faultSlot;
            position = slot is null ? null : *slot;
            if (auto site = siteOf(position)) {
                function_ = cast() site.function_;
                position = site.expression;
            }
        }
        if (function_ is null)
            return GuestPosition();
        const name = function_ in evaluator._shared.names;
        const root = cast(Expression) cast(void*) position;
        if (root is null)
            return GuestPosition(name is null ? null : *name);
        return GuestPosition(
            name is null ? null : *name,
            fromStringz(root.loc.filename),
            root.loc.linnum,
        );
    }

    extern(D) private void executeHostToGuest(
        FuncDeclaration function_,
        void* returnPlace,
        scope const(void*)[] args,
        void* variadicCursor,
        const(void)* variadicTypes,
    ) {
        import snakebite.native.value: checkedLoadIntegral, checkedStoreIntegral;

        // `layoutOf`/`callShapeOf` build under the compiler lock only on
        // a cache miss (`Cache.build`) and are read without it after;
        // `checkHostArgumentCount` and the binding below touch no dmd
        // state. Nothing from here to the end of this function takes the
        // compiler lock: a thread that held it while it waited for
        // another thread's callback - the way `Thread.join` waits here in
        // `otherThread`/`concurrentThreads` guest code - would never see
        // that callback return, since the callback's own slow paths need
        // this same lock (ADR-0006).
        auto layout = layoutOf(function_);
        auto shape = callShapeOf(function_);
        layout.checkHostArgumentCount(
            args.length, function_, "interpreter");
        auto frame = pushCallFrame(_frames, layout.size, layout.alignment);
        if (variadicCursor !is null) {
            assert(layout.variadicCursor != size_t.max);
            checkedStoreIntegral(frame.base + layout.variadicCursor,
                cast(size_t) variadicCursor, size_t.sizeof);
        }
        if (variadicTypes !is null) {
            assert(layout.variadicTypes != size_t.max);
            checkedStoreIntegral(frame.base + layout.variadicTypes,
                cast(size_t) variadicTypes, size_t.sizeof);
        }

        scope const(void*)[] declaredArguments = args;
        if (layout.hiddenThis.variable !is null) {
            if (args.length) {
                checkedStoreIntegral(
                    frame.base + layout.hiddenThis.parameter.offset,
                    checkedLoadIntegral(args[0], size_t.sizeof, false),
                    size_t.sizeof,
                );
                declaredArguments = args[1 .. $];
            } else
                checkedStoreIntegral(
                    frame.base + layout.hiddenThis.parameter.offset,
                    0, size_t.sizeof,
                );
        }

        // Only the first entry on a native stack has no guest frame around it.
        const isOutermost = _innermostFrame is null;
        runForHost(isOutermost, () {
            try
                _temporaries.withTemporaryLifetime({
                    bindHostArguments(
                        declaredArguments, frame.base, layout, shape);
                    auto arguments = argumentSlots(frame.base, layout);
                    _temporaries.withNestedCall(layout.retainsTemporaries, {
                        executeRaw(
                            function_, returnPlace, frame.base, layout,
                            null, arguments.values.ptr,
                            arguments.values.length, true,
                        );
                    });
                });
            catch (Throwable thrown)
                throw _inFlight.leave(thrown, flightOf(thrown), isOutermost);
        });
    }

    extern(D) private void bindHostArguments(
        scope const(void*)[] args,
        ubyte* frameBase,
        const(FrameLayout)* layout,
        const(CallShape)* shape,
    ) {
        import core.stdc.string: memcpy;
        import snakebite.native.value: checkedLoadIntegral;

        foreach (i, parameter; layout.parameters) {
            auto argument = args[i];
            shape.arguments[i].store(
                frameBase + parameter.offset,
                () => cast(void*) checkedLoadIntegral(
                    argument, size_t.sizeof, false),
                (void* place) {
                    memcpy(place, argument, parameter.facts.size);
                },
            );
        }
    }

    // Every hash lookup this evaluator has made to find where a name
    // lives: a variable's storage, or how to reach a called function.
    version(unittest)
    extern(D) final size_t nameLookups() @safe @nogc nothrow pure const scope {
        return _foreignNameLookups + _layouts.lookups + _staticLookups
            + _staticChains.lookups;
    }

    // Every hash lookup this evaluator has made to find out what a `Type`
    // is - counted apart from the name lookups because the two regress
    // for unrelated reasons: a name lookup grows when the evaluator asks
    // a second question to find one variable, a type lookup when an
    // answer about a type stops being kept.
    version(unittest)
    extern(D) final size_t typeLookups() @safe @nogc nothrow pure const scope {
        return _typeLookups;
    }

    version(unittest)
    extern(D) final size_t symbolLookups()
        @safe @nogc nothrow pure const scope
    {
        return _plans.symbolLookups;
    }

    extern(D) private void countForeignNameLookup() @safe @nogc nothrow pure {
        version(unittest) ++_foreignNameLookups;
    }

    // `function_`'s frame layout, from the shared table; computed on its
    // first call on any thread. The returned pointer stays valid and is
    // the same on every thread.
    private const(FrameLayout)* layoutOf(
        FuncDeclaration function_, in LayoutKind kind = LayoutKind.body,
    ) {
        // The key retains DMD's mutable declaration type.
        auto key = LayoutKey(function_, kind);
        if (auto cached = key in _layouts)
            return cached;

        return _layouts.build(key, () => buildLayout(function_, kind));
    }

    private const(FrameLayout)* callLayoutOf(FuncDeclaration function_) {
        const decision = _callSelection.decisionOf(function_);
        return layoutOf(function_, decision.route == CallSelection.Route.guest
            ? LayoutKind.body : LayoutKind.parameters);
    }

    extern(D) private FrameLayout buildLayout(
        FuncDeclaration function_, in LayoutKind kind,
    ) {
        import snakebite.frontend.dmd.mangle: completeFunctionType;

        if (kind == LayoutKind.parameters) {
            // Native code owns its locals. Only its inferred signature,
            // if any, is needed to bind this call's arguments.
            completeFunctionType(function_);
            return FrameLayout.ofParameters(function_, _shared.signatures);
        }

        import snakebite.frontend.compiler: withCompilerLock;
        import std.string: fromStringz;

        auto layout = FrameLayout.of(function_, _shared.signatures);
        // `toPrettyChars` allocates and reads shared DMD symbol state.
        withCompilerLock({
            _shared.names.insert(
                function_, fromStringz(function_.toPrettyChars));
        });

        return layout;
    }

    // A call through a function pointer or a delegate: the type of the value
    // gives the layout of its arguments, which `valueCallOf` makes once.
    extern(D) private void prepareValueCall(CallExp site) {
        import snakebite.language.call.selection: isIndirectDelegateCall;

        auto callee = site.e1;
        if (isIndirectDelegateCall(callee.type))
            valueCallOf(site, callee.type.nextOf.isTypeFunction, true);
        else if (auto deref = callee.isPtrExp)
            valueCallOf(site, deref.type.isTypeFunction, false);
    }

    private ValueCall* valueCallOf(
        CallExp site, TypeFunction type, in bool hasContext,
    ) {
        if (_lastValueCallSite is site)
            return _lastValueCall;

        auto call = site in _valueCalls;
        if (call is null)
            call = _valueCalls.build(
                site, () => ValueCall.of(type, hasContext, _shared.signatures));
        _lastValueCallSite = site;
        _lastValueCall = call;
        return call;
    }

    private const(CallShape)* callShapeOf(FuncDeclaration function_) {
        if (auto cached = function_ in _calls)
            return cached;

        return _calls.build(function_, () => buildCallShape(function_));
    }

    extern(D) private CallShape buildCallShape(FuncDeclaration function_) {
        auto parameterList = typeFunctionOf(function_).parameterList;
        CallAdapter.Argument[] arguments;
        arguments.length = parameterList.length;
        foreach (i; 0 .. parameterList.length)
            arguments[i] = CallAdapter.Argument.of(parameterList[i]);

        return CallShape(CallAdapter.of(function_), arguments);
    }

    // DMD fills `closureVars` while analyzing the body. This plan reads
    // that list with the closure decision after the same semantic pass.
    package const(ClosurePlan)* closurePlanOf(
        FuncDeclaration function_,
    ) {
        if (auto cached = function_ in _closurePlans)
            return cached;

        return _closurePlans.build(function_, () => ClosurePlan.of(function_));
    }

    private const(ClosureLayout)* closureLayoutOf(
        FuncDeclaration function_,
    ) {
        if (function_ is _function && _activeClosurePlan !is null)
            return &_activeClosurePlan.layout;

        return &closurePlanOf(function_).layout;
    }

    // The running function's closure: its context when it has one.
    private ubyte* closureBase() {
        return *cast(ubyte**) (_frameBase + _layout.closure);
    }

    // Allocates the closure of `function_`, whose frame at `frameBase` the
    // call has filled, when it has one, and keeps its address in the frame:
    // the step that starts the body. A tree's call has not set the
    // function's fields, so the closure's layout comes with the call.
    package void openClosure(
        FuncDeclaration function_,
        const(ClosureLayout)* closureLayout,
        ubyte* frameBase,
        const(FrameLayout)* layout,
    ) {
        import core.stdc.string: memcpy, memset;

        if (layout.closure == size_t.max)
            return;
        const padding = closureLayout.alignment - 1;
        // Captured values can own the only references to other GC objects.
        auto allocation = new void[](closureLayout.size + padding);
        _allocations ~= allocation;

        const start = -cast(size_t) allocation.ptr
            & (closureLayout.alignment - 1);
        auto closure = cast(ubyte*) allocation.ptr + start;
        memset(closure, 0, closureLayout.size);

        if (layout.hiddenThis.variable !is null)
            memcpy(closure, frameBase + layout.hiddenThis.parameter.offset,
                size_t.sizeof);

        foreach (variable; function_.closureVars) {
            if (!variable.isParameter)
                continue;

            const slot = closureLayout.slotOf(variable);
            const frameSlot = layout.offsetOf(variable);
            memcpy(
                closure + slot.offset,
                frameBase + frameSlot,
                slot.facts.size,
            );
        }

        *cast(ubyte**) (frameBase + layout.closure) = closure;
    }

    // `type`'s facts, from the cache; computed on the first visit of any
    // node with this type.
    extern(D) package TypeFacts factsOf(Type type) {
        if (type is _cachedType)
            return _cachedFacts;

        version(unittest) ++_typeLookups;
        const facts = _shared.facts.typeOf(type);
        _cachedType = type;
        _cachedFacts = facts;
        return facts;
    }

    // Runs one call through the FFI seam. The callee receives its frame
    // already reserved. Guest arguments are evaluated within construction
    // lifetime handling. The result adapter keeps `ref` results out of the
    // evaluator; the raw runner below only executes the selected callee.
    private CallResult executeCall(
        FuncDeclaration function_,
        void* returnPlace,
        ubyte* frameBase,
        const(FrameLayout)* layout,
        Expression callSite = null,
        Expressions* callArguments = null,
        ValueCall* valueCall = null,
    ) {
        auto arguments = argumentSlots(frameBase, layout);
        auto adapter = callShapeOf(function_).adapter;
        ubyte* receiver;

        scope void executeCallee(
            scope void* place,
            scope const(void*)[] arguments,
        ) {
            _temporaries.withNestedCall(layout.retainsTemporaries, {
                executeRaw(
                    function_, place, frameBase, layout, callSite,
                    arguments.ptr, arguments.length,
                );
            });
        }

        import snakebite.language.context.pair:
            constructedObjectOffset, constructsThroughPair;
        import snakebite.language.layout.temporary: constructTemporary;
        import snakebite.native.value: checkedLoadIntegral;

        CallResult result;
        constructTemporary(function_, {
            receiver = cast(ubyte*) checkedLoadIntegral(
                frameBase + layout.hiddenThis.parameter.offset,
                size_t.sizeof, false);
            // The hidden argument of a constructor with two contexts is
            // the pair, and the object is its receiver word.
            if (constructsThroughPair(function_))
                receiver = cast(ubyte*) checkedLoadIntegral(
                    receiver + constructedObjectOffset, size_t.sizeof, false);
            _temporaries.suspendConstructor(receiver);
        }, {
            if (callSite !is null && valueCall !is null)
                bindValueArguments(valueCall, callArguments, callSite.loc,
                    frameBase, layout);
            else if (callSite !is null && typeFunctionOf(function_)
                    .parameterList.varargs == VarArg.variadic) {
                bindArguments(function_, callArguments, callSite.loc,
                    frameBase, layout, true);
                bindVariadicArguments(callArguments, frameBase, layout);
            } else if (callSite !is null)
                bindArguments(function_, callArguments, callSite.loc,
                    frameBase, layout);
            result = adapter.invoke(
                returnPlace, receiver, arguments.values, &executeCallee);
        }, { _temporaries.armConstructor(receiver); });
        return result;
    }

    // Runs `function_`'s body with its frame already reserved at
    // `frameBase` - and its parameter slots already filled by the caller
    // - evaluating its `return` expression into `returnPlace`. Every call
    // this backend ever makes, whether the host called in directly or a
    // guest `CallExp` reached it, passes through here exactly once, so
    // this is where a call unsafe to run gets rejected.
    private void executeRaw(
        FuncDeclaration function_,
        void* returnPlace,
        ubyte* frameBase,
        const(FrameLayout)* layout,
        Expression callSite = null,
        const(void*)* arguments,
        size_t argumentCount,
        bool callbackEntry = false,
    ) {
        import snakebite.ffi.load: WordPair, storeWordResult;
        import std.conv: text;

        // A template instance used only by interpreted guest code has no
        // machine-code symbol for FFI to find. DMD has already synthesized
        // and analyzed its exact body, so walk that body. This is semantic:
        // no function name, package, or template argument gets a vote.
        // Other non-root declarations still run as native code already
        // linked into the process.
        // A declaration without a body can only describe a native call
        // or a builtin, regardless of which module owns it - never a
        // guest one, since there is no guest body to walk.
        auto body_ = function_.fbody;
        const decision = CallSelection.atCallSite(
            _callSelection.decisionOf(function_),
            callSite,
        );
        if (!callbackEntry) final switch (decision.route)
            with (CallSelection.Route) {
        case native:
            const plan = callSite is null
                ? _plans.of(function_)
                : callPlanOf(callSite, function_);
            callHost(
                function_, plan, returnPlace, arguments, argumentCount,
            );
            return;
        case builtin:
            decision.builtinEntry(returnPlace, arguments, argumentCount);
            return;
        case vaStart:
            // The function that calls `va_start` is still the running one:
            // `_layout` is only replaced below, for a guest callee.
            const(void)*[3] withCursor;
            withCursor[0 .. argumentCount] = arguments[0 .. argumentCount];
            void* noCursor;
            withCursor[argumentCount] = _layout.variadicCursor == size_t.max
                ? cast(void*) &noCursor
                : cast(void*) (_frameBase + _layout.variadicCursor);
            decision.builtinEntry(
                returnPlace, withCursor.ptr, withCursor.length);
            return;
        case vaCopy:
            import snakebite.builtin.call: variadicCopySize;

            const(void)*[3] withStorage;
            withStorage[0 .. argumentCount] = arguments[0 .. argumentCount];
            void* storage = allocateForActivation(variadicCopySize);
            withStorage[argumentCount] = &storage;
            decision.builtinEntry(
                returnPlace, withStorage.ptr, withStorage.length);
            return;
        case alloca:
            *cast(void**) returnPlace = allocateForActivation(
                *cast(const(size_t)*) arguments[0]);
            return;
        case guest:
            break;
        }

        if (_stack.pastLimit) {
            _stack.continueOnNewPiece({
                executeRaw(function_, returnPlace, frameBase, layout,
                    callSite, arguments, argumentCount, callbackEntry);
            });
            return;
        }

        returnPlace = layout.returnPlace.bind(&_frames, frameBase, returnPlace);
        auto guard = CallStateGuard(this, frameBase);
        takeFunctionFields;

        const closurePlan = closurePlanOf(function_);
        _type = function_.type.nextOf;
        _facts = factsOf(_type);
        // A `value` result is in the word of the frame until the call ends.
        const resultWord = resultWordOfCall(function_, body_, layout);
        auto word = resultWordOf(frameBase);
        final switch (resultWord) with (ResultWord) {
            case value:
                _place = word;
                break;
            case place:
                _place = returnPlace;
                *resultPlaceOf(frameBase) = returnPlace;
                break;
            case none:
                _place = null;
                break;
        }
        const resultSize = _facts.size;
        scope (success)
            if (resultWord == ResultWord.value && returnPlace !is null)
                storeWordResult(WordPair(*word), resultSize, returnPlace);
        _frameBase = frameBase;
        _layout = layout;
        _function = function_;
        _activeClosurePlan = closurePlan;
        _pendingLoopLabel = null;
        _controlFlow = ControlFlowState.init;
        _returned = ReturnedLvalue.init;
        ctfeBlockDepth = 0;
        if (runNodeTree(function_, body_, layout))
            return;

        while (true) {
            body_.accept(this);
            if (!_controlFlow.hasGoto)
                break;

            _controlFlow.resume;
        }
    }

    private TreeRoot*[FuncDeclaration] _trees;
    private TreeCallee*[FuncDeclaration] _treeCallees;
    private TreeCallee*[CallSiteKey] _variadicHostCallees;
    package enum bool nullCheckedEvaluator = nullChecks;

    // The result word of a call of `function_`, from its tree root. Building
    // a root allocates, which the GC forbids in a finalizer; a function that
    // has no root yet there gets its word from `resultWordFor`.
    private ResultWord resultWordOfCall(
        FuncDeclaration function_, Statement body_, const(FrameLayout)* layout,
    ) {
        import core.memory: GC;

        if (!GC.inFinalizer)
            return treeRootFor(function_, body_, layout).resultWord;
        if (auto found = function_ in _trees)
            return (*found).resultWord;
        return resultWordFor(this, function_);
    }

    private TreeRoot* treeRootFor(
        FuncDeclaration function_, Statement body_, const(FrameLayout)* layout,
    ) {
        if (auto found = function_ in _trees)
            return *found;
        auto root = rootOf(this, function_, body_, layout);
        _trees[function_] = root;
        return root;
    }

    // Runs `body_` as a node tree. Returns false when the original walk must
    // run instead: a goto that needs a seek, or a body that the tree does not
    // start, whose closure the walk then opens.
    private bool runNodeTree(
        FuncDeclaration function_, Statement body_, const(FrameLayout)* layout,
    ) {
        import core.memory: GC;

        // Building nodes allocates, which the GC forbids in a finalizer.
        if (GC.inFinalizer) {
            openClosure(function_, &_activeClosurePlan.layout, _frameBase,
                layout);
            return false;
        }

        auto root = treeRootFor(function_, body_, layout);
        if (!root.hasLayout(layout)) {
            openClosure(function_, &_activeClosurePlan.layout, _frameBase,
                layout);
            return false;
        }

        const flow = root.execute(_frameBase);
        if (flow == TreeFlow.generic && _controlFlow.hasGoto) {
            _controlFlow.resume;
            return false;
        }
        return true;
    }

    // What a direct call node needs to know about its callee, decided once
    // per function. Null when the call node cannot place this callee's
    // frame itself and the original call path must run.
    package TreeCallee* treeCalleeOf(FuncDeclaration function_) {
        if (auto found = function_ in _treeCallees)
            return *found;
        auto callee = makeTreeCallee(function_);
        _treeCallees[function_] = callee;
        return callee;
    }

    private TreeCallee* makeTreeCallee(FuncDeclaration function_) {
        import snakebite.frontend.ast: VarArg;

        const decision = _callSelection.decisionOf(function_);
        const variadic = typeFunctionOf(function_).parameterList.varargs
            == VarArg.variadic;
        final switch (decision.route) with (CallSelection.Route) {
            case guest:
                if (function_.fbody is null)
                    return null;
                break;
            case native, builtin:
                // The slots and the plan of a variadic callee that host code
                // runs depend on the extra arguments of each call site
                // (`variadicHostCalleeAt`).
                if (variadic)
                    return null;
                break;
            case vaStart, vaCopy, alloca:
                return null;
        }
        auto callee = newTreeCallee(function_, decision);
        if (callee is null)
            return null;
        const layout = callee.layout;
        if (decision.route == CallSelection.Route.guest) {
            callee.root = treeRootFor(function_, function_.fbody, layout);
            callee.entrySite = callee.root.entrySite;
        }
        callee.slots = layout.parameters;
        callee.declared = layout.parameters.length;
        if (variadic) {
            // The cursor of the extra arguments, then the `TypeInfo` tuple of
            // a D variadic callee, as the original call fills them.
            callee.slots ~= FrameLayout.Parameter(
                layout.variadicCursor, TypeFacts.pointer, false);
            if (layout.variadicTypes != size_t.max)
                callee.slots ~= FrameLayout.Parameter(
                    layout.variadicTypes, TypeFacts.pointer, false);
        }
        reserveFrame(callee, layout.size, layout.alignment);
        return callee;
    }

    // The callee of a call of `function_` that is not virtual at `site`.
    package TreeCallee* treeCalleeAt(
        FuncDeclaration function_, Expression site, Expressions* arguments,
    ) {
        import snakebite.frontend.ast: VarArg;

        if (typeFunctionOf(function_).parameterList.varargs != VarArg.variadic
                || _callSelection.decisionOf(function_).route
                    == CallSelection.Route.guest)
            return treeCalleeOf(function_);
        return variadicHostCalleeAt(function_, site, arguments);
    }

    // A variadic callee that host code runs, for one call site: its plan and
    // the slots of its arguments depend on the types of the extra arguments
    // there. Null when the call node cannot place its frame itself.
    package TreeCallee* variadicHostCalleeAt(
        FuncDeclaration function_, Expression site, Expressions* arguments,
    ) {
        const key = CallSiteKey(
            cast(const(void)*) site, cast(const(void)*) function_);
        if (auto found = key in _variadicHostCallees)
            return *found;
        auto callee = makeVariadicHostCallee(function_, site, arguments);
        _variadicHostCallees[key] = callee;
        return callee;
    }

    private TreeCallee* makeVariadicHostCallee(
        FuncDeclaration function_, Expression site, Expressions* arguments,
    ) {
        import std.algorithm: max;
        import snakebite.native.value: alignUp;

        const decision = _callSelection.decisionOf(function_);
        final switch (decision.route) with (CallSelection.Route) {
            case native:
                break;
            case builtin:
                if (decision.destinationParameter != size_t.max)
                    return null;
                break;
            case vaStart, vaCopy, alloca:
                return null;
            case guest:
                assert(0, "a guest variadic callee is the same at every site");
        }
        auto callee = newTreeCallee(function_, decision);
        if (callee is null)
            return null;
        auto type = typeFunctionOf(function_);
        auto preparation = CallAdapter.Arguments.of(type, arguments);
        // A builtin runs as a native call at some sites.
        if (CallSelection.atCallSite(decision, site).route
                == CallSelection.Route.native)
            callee.plan = cachedCallPlan(site, function_,
                () => sitePlan(preparation, function_));

        // The slots in the order that the native callee takes them
        // (`CallAdapter.Arguments.nativeOrder`): the `TypeInfo` tuple of a
        // D variadic callee, the parameters, then the extra arguments, each
        // of these after the frame of the layout.
        const layout = callee.layout;
        FrameLayout.Parameter[] slots;
        size_t size = layout.size;
        uint alignment = layout.alignment;
        void append(in TypeFacts facts) {
            const offset = alignUp(size, facts.alignment);
            slots ~= FrameLayout.Parameter(offset, facts, false);
            size = offset + facts.size;
            alignment = max(alignment, facts.alignment);
        }
        if (type.isDstyleVariadic) {
            const hidden = preparation.hiddenArgument;
            append(hidden.readsField ? hidden.fieldFacts : hidden.facts);
        }
        slots ~= layout.parameters;
        preparation.eachExtra((value) { append(value.facts); });
        callee.slots = slots;
        reserveFrame(callee, size, alignment);
        return callee;
    }

    // The callee of `decision` with what its result is, or null when the call
    // node does not take its result.
    private TreeCallee* newTreeCallee(
        FuncDeclaration function_, in CallSelection.Decision decision,
    ) {
        auto type = typeFunctionOf(function_);
        auto returnType = function_.type.nextOf;
        // A function that returns `ref` writes an address, whatever the
        // type of its result. A constructor's result is its receiver.
        const result = type.isRef ? CalleeResult.reference
            : isAggregate(returnType)
                ? CalleeResult.aggregate : CalleeResult.value;
        if (result == CalleeResult.value && function_.isCtorDeclaration is null
                && !hasNoResult(returnType)
                && !isScalar(this, returnType) && !isPair(returnType))
            return null;
        auto callee = new TreeCallee;
        callee.function_ = function_;
        callee.decision = decision;
        callee.layout = callLayoutOf(function_);
        callee.returnFacts = result == CalleeResult.reference
            ? TypeFacts.pointer
            : hasNoResult(returnType) ? TypeFacts.init : factsOf(returnType);
        callee.result = result;
        return callee;
    }

    // The frame of `size` bytes aligned to `alignment` that a call of
    // `callee` reserves. The reservation is a multiple of the alignment of
    // the frame stack's top, as `FrameStack.reserveAligned16` needs.
    private static void reserveFrame(
        TreeCallee* callee, in size_t size, in uint alignment,
    ) {
        import snakebite.stack.frames: FrameStack;

        enum mask = size_t(FrameStack.topAlignment) - 1;
        callee.lead = frameLead(alignment);
        callee.reservation = (size + callee.lead + mask) & ~mask;
        const hiddenThis = callee.layout.hiddenThis;
        callee.contextOffset = hiddenThis.variable is null
            ? size_t.max : hiddenThis.parameter.offset;
        callee.reservesFast = alignment != 0
            && (alignment & (alignment - 1)) == 0
            && alignment <= fastFrameLead;
    }

    // The entries of the node tree. A node that hands control to the
    // evaluator gives the state of its call, which is the tree and the frame,
    // to one of them. The evaluator makes its fields describe that call
    // before it does the work (`syncTree`), so no node has an order of calls
    // to keep.

    // Runs `step` of the initialisation of a context for a tree node.
    package void applyTreeVthisStep(
        TreeRoot* root, ubyte* frame, InitStep step, ubyte* dest,
    ) {
        syncTree(root, frame);
        applyVthisStep(step, dest);
    }

    // Runs `statement`, which the tree does not cover, as the evaluator runs
    // one outside the tree: with no expression named until the statement
    // opens one, and with `loopLabel`, the label of the statement when it is
    // a labelled loop. With `target`, the evaluator first seeks that label
    // in the statement, as it seeks the target of a `goto`.
    package TreeFlow runTreeStatement(
        TreeRoot* root, ubyte* frame, Statement statement,
        Identifier loopLabel, const(void)* target,
    ) {
        syncTree(root, frame);
        if (target !is null)
            _controlFlow.seek(target);
        *faultSlotOf(frame) = null;
        auto previousLabel = _pendingLoopLabel;
        _pendingLoopLabel = loopLabel;
        scope(exit) _pendingLoopLabel = previousLabel;
        statement.accept(this);
        assert(target is null || !_controlFlow.seeking,
            "the statement holds the label");
        return _controlFlow.hasTransfer ? TreeFlow.generic : TreeFlow.normal;
    }

    // Whether `condition`, which the tree does not cover, holds.
    package bool treeConditionHolds(
        TreeRoot* root, ubyte* frame, Expression condition,
        in FullExpressionScope.Position position,
    ) {
        syncTree(root, frame);
        return conditionHolds(condition, position);
    }

    // Runs `build`, which makes nodes of `root`. Building reads the layout
    // and the return type of the function from the evaluator, and the nodes
    // name the tree.
    extern(D) package void buildTreeNodes(
        TreeRoot* root, ubyte* frame, scope void delegate() build,
    ) {
        syncTree(root, frame);
        auto outer = _treeRoot;
        _treeRoot = root;
        scope(exit) _treeRoot = outer;
        build();
    }

    // Evaluates `expression` into `place` for a tree node whose value the
    // evaluator makes.
    package void evaluateTreeValue(
        TreeRoot* root, ubyte* frame, Expression expression, void* place,
    ) {
        syncTree(root, frame);
        evaluate(expression, expression.type, place);
    }

    // Calls a native function or a builtin whose frame the caller has filled:
    // the arguments are the parameter slots, as `executeRaw` hands them over.
    package void runHostCallee(
        TreeCallee* callee, const(CallPlan)* plan, ubyte* calleeFrame,
        void* place,
    ) {
        auto arguments = argumentSlots(
            calleeFrame, callee.layout, callee.slots);
        const slots = arguments.values;
        if (plan is null)
            callee.decision.builtinEntry(place, slots.ptr, slots.length);
        else
            callPlan(plan, place, slots);
    }

    // Runs the body of `callee`, whose frame at `calleeFrame` the caller has
    // filled, with its result at `place`, or nowhere when `place` is null.
    // The general entry of a call node, for any result.
    package void runTreeCallee(
        TreeCallee* callee, ubyte* calleeFrame, void* resultPlace,
        ubyte* callerFrame,
    ) {
        import snakebite.ffi.load: WordPair, storeWordResult;

        auto root = callee.root;
        final switch (root.resultWord) with (ResultWord) {
            case value:
                runTree(callee, calleeFrame, callerFrame);
                if (resultPlace !is null)
                    storeWordResult(WordPair(*resultWordOf(calleeFrame)),
                        root.returnFacts.size, resultPlace);
                break;
            case place:
                *resultPlaceOf(calleeFrame) = resultPlace;
                runTree(callee, calleeFrame, callerFrame);
                break;
            case none:
                runTree(callee, calleeFrame, callerFrame);
                break;
        }
    }

    // Runs the body of `callee`, whose frame at `calleeFrame` the caller has
    // filled, with what its result word needs in it (`ResultWord`). This is
    // `executeRaw`'s guest case without the steps a direct call to a guest
    // function has no use for. Every call that a node makes runs here.
    //
    // `callerFrame` is the frame of the node that calls, which the running
    // call has again when the callee returns. The call leaves `_function`
    // alone: the fault slot of the callee names its function (`FaultSite`),
    // and a node that hands control to the original evaluator names it
    // first (`syncTree`). The call has no guard: a node of the callee that
    // needs the original evaluator claims the call's state (`claim`), and
    // the claim ends when the call returns. An exception that leaves the
    // call skips both, and what catches the exception puts its own state
    // back (`RunningCall`).
    pragma(inline, true)
    package void runTree(
        TreeCallee* callee, ubyte* calleeFrame, ubyte* callerFrame,
    ) {
        assert(_faultFrame is callerFrame,
            "a call node runs in the call of its own tree");
        if (_stack.pastLimit) {
            runTreeOnNewPiece(callee, calleeFrame);
            return;
        }

        _faultFrame = calleeFrame;
        const flow = callee.root.execute(calleeFrame);
        if (_innermostFrame is calleeFrame)
            endClaimedCall(callee, calleeFrame, flow);
        _faultFrame = callerFrame;
    }

    // Ends a call whose node claimed its state: a `goto` that the tree met
    // runs in the original evaluator first. A result that the original
    // evaluator wrote in the word gets its extension.
    pragma(inline, false)
    private void endClaimedCall(
        TreeCallee* callee, ubyte* calleeFrame, in TreeFlow flow,
    ) {
        if (flow == TreeFlow.generic && _controlFlow.hasGoto)
            resumeAtGoto(callee, calleeFrame);
        releaseClaim;
        callee.root.extendResult(calleeFrame);
    }

    // A call past the stack limit continues on a new piece of the native
    // stack, with a guard: the closure of the continuation sits in a frame
    // of its own, so the frame of `runTree` carries none.
    pragma(inline, false)
    private void runTreeOnNewPiece(TreeCallee* callee, ubyte* calleeFrame) {
        auto root = callee.root;
        _stack.continueOnNewPiece({
            auto guard = CallStateGuard(this, calleeFrame);
            _place = root.resultPlace(calleeFrame);
            _function = callee.function_;
            const flow = root.execute(calleeFrame);
            if (flow == TreeFlow.generic && _controlFlow.hasGoto)
                resumeAtGoto(callee, calleeFrame);
        });
        root.extendResult(calleeFrame);
    }

    // The original evaluator reads the function's fields; a tree node reads
    // none of them. A call between tree nodes therefore leaves them alone,
    // and each node that hands control to the original evaluator calls
    // `syncTree` first, with the tree and frame it runs for. A call between
    // tree nodes does not set `_function` either, so every sync names the
    // function: after a `try` caught a throw, `_function` is what it was
    // when the `try` began (`RunningCall`), which can be the function of
    // another call, also when the running call still has its claim.
    //
    // A call that has no state of its own yet claims it here. A call whose
    // node synced gives the fields back when it ends, as the original
    // evaluator's calls do, so the fields never describe a call that has
    // ended.
    private void syncTree(TreeRoot* root, ubyte* frame) {
        if (_innermostFrame !is frame) {
            claim(root, frame);
            return;
        }
        _function = root.function_;
        if (_fieldsOwner is _innermost)
            return;
        setFunctionFields(root, frame);
    }

    // Gives the running call, whose frame is `frame`, a state of its own,
    // which lasts until the call returns (`runTree`) or an exception that
    // leaves it is caught (`RunningCall`).
    //
    // `_place` becomes where the call's result goes by the rule of its
    // result word (`ResultWord`): the word itself for a `value` result, the
    // address in the word for a `place` result, and null for none, whose
    // word is no pointer.
    pragma(inline, false)
    private void claim(TreeRoot* root, ubyte* frame) {
        if (_claimCount == _claims.length)
            _claims ~= new CallState;
        auto state = _claims[_claimCount++];
        state.begin(this, frame);
        _place = root.resultPlace(frame);
        _function = root.function_;
        setFunctionFields(root, frame);
    }

    // Ends the innermost claim, which is the innermost state of a call.
    private void releaseClaim() {
        assert(_claimCount != 0 && _innermost is _claims[_claimCount - 1],
            "the innermost state of a call is the last claim");
        --_claimCount;
        _innermost.end;
    }

    pragma(inline, false)
    private void setFunctionFields(TreeRoot* root, ubyte* frame) {
        takeFunctionFields;
        _type = root.returnType;
        _facts = root.returnFacts;
        _frameBase = frame;
        _layout = root.layout;
        _activeClosurePlan = root.closurePlan;
        _pendingLoopLabel = null;
        _returned = ReturnedLvalue.init;
        ctfeBlockDepth = 0;
    }

    // Makes the innermost call the owner of the function's fields. When it
    // is not the owner yet, `spill` pushes the previous owner's values on
    // the spill stack, for its guard to take back when it ends. Call it
    // before writing the fields.
    private void takeFunctionFields() {
        if (_fieldsOwner !is _innermost)
            _innermost.spill;
    }

    // A bounds check of a tree node failed.
    extern(D) package void failTreeBounds(
        TreeRoot* root, ubyte* frame,
        in BoundsCheck check, in Loc loc, scope const(void*)[] extraArguments,
    ) {
        handOver(root, frame, {
            failArrayBounds(check, loc, extraArguments);
        });
    }

    // Hands one operation to the original evaluator for a node that the
    // tree builds with its own fallback (a call that the tree cannot run, a
    // failed check).
    extern(D) package void handOver(
        TreeRoot* root, ubyte* frame, scope void delegate() operation,
    ) {
        syncTree(root, frame);
        operation();
    }

    // The tree met a `goto` that it does not run: the original evaluator
    // takes the body from there.
    pragma(inline, false)
    private void resumeAtGoto(TreeCallee* callee, ubyte* calleeFrame) {
        syncTree(callee.root, calleeFrame);
        _controlFlow.resume;
        while (true) {
            callee.function_.fbody.accept(this);
            if (!_controlFlow.hasGoto)
                break;
            _controlFlow.resume;
        }
    }

    // A virtual call node missed its cache: the callee for `vtable`, or null
    // when the original path must run this call.
    package TreeCallee* virtualTreeCalleeOf(
        FuncDeclaration method, void* receiver,
    ) {
        const target = _plans.guestTarget(_virtualAddress(method, receiver));
        if (target.word is null || target.adjustment != 0)
            return null;
        return treeCalleeOf(cast(FuncDeclaration) cast(void*) target.word);
    }

    // `alloca`'s memory is the running function's, as compiled D has it:
    // the guard of that function's activation lets go of it on return.
    private void* allocateForActivation(in size_t size) {
        import core.memory: GC;
        import core.stdc.stdlib: malloc;

        enum alignment = 16;
        auto block = malloc(size + alignment);
        if (block is null)
            internalFailure("out of memory for alloca");
        // A stack holds pointers to GC objects, so the GC scans this block
        // as it scans a stack. `GC.addRange` does not allocate.
        GC.addRange(block, size + alignment);
        _activationAllocations.push(block);
        return cast(void*) ((cast(size_t) block + alignment - 1)
            & ~size_t(alignment - 1));
    }

    private void releaseActivationAllocations(in size_t mark) {
        import core.memory: GC;
        import core.stdc.stdlib: free;

        foreach (block; _activationAllocations[mark .. $]) {
            GC.removeRange(block);
            free(block);
        }
        _activationAllocations.truncate(mark);
    }

    private void callHost(
        FuncDeclaration hostFunction,
        const(CallPlan)* plan,
        void* returnPlace,
        const(void*)* arguments,
        size_t argumentCount,
    ) {
        callPlan(plan, returnPlace, arguments[0 .. argumentCount]);
    }

    // Every crossing of the barrier through a `CallPlan` shares this catch
    // chain (`callHost`, `failArrayBounds`, `callVariadicNative`): native
    // code throws a real `Throwable`, not the `GuestException` wrapper a
    // guest `throw` or a failed native `assert` produces (`throwGuest`,
    // `visit(HaltStatement)`) - a guest `catch` only ever looks for that
    // wrapper (`visit(TryCatchStatement)`). A callback re-entering the
    // interpreter (`callGuestFromHost`) can also unwind through
    // here with a `GuestException` already, or with a `SnakebiteException`
    // reporting that the interpreter itself could not run the callback -
    // both must reach the host exactly as thrown, not double-wrapped or
    // reinterpreted as a guest-catchable exception.
    extern(D) private void callPlan(
        const(CallPlan)* plan,
        void* place,
        scope const(void*)[] slots,
    ) {
        crossNative({ plan.call(place, slots); });
    }

    // What native code throws reaches the guest as a `GuestException`,
    // except what is not an error of the guest: the interpreter's own
    // refusal, an exception that already is one, and a halt.
    pragma(inline, true)
    extern(D) package void crossNative(scope void delegate() call) {
        try {
            _stack.runOnBase(call);
        } catch (Throwable thrown) {
            rethrowFromNative(thrown);
        }
    }

    // Whether the walker runs on the base of the native stack, where native
    // code runs.
    package bool onBaseStack() const {
        return _stack.onBase;
    }

    // Throws again what native code threw, as `crossNative` says.
    pragma(inline, false)
    extern(D) package noreturn rethrowFromNative(Throwable thrown) {
        if (isHalt(thrown)) {
            _halted = true;
            throw thrown;
        }
        if (cast(SnakebiteException) thrown !is null
                || cast(GuestException) thrown !is null || isLost(thrown))
            throw thrown;

        throwToGuest(thrown);
    }

    // The guest code that runs, or the native code that it called, throws
    // `thrown`.
    extern(D) private noreturn throwToGuest(Throwable thrown) {
        throw GuestException.make(_inFlight.enter(thrown, &takerOf));
    }

    // The `catch` that takes a new exception: the first one, on the way out
    // through all guest code of this native stack, that matches the class that
    // `classIn` gives for its function.
    extern(D) private Taker takerOf(
        scope TypeInfo_Class delegate(in void* function_) classIn,
    ) {
        foreach_reverse (each; _activeTries[]) {
            const call = each.call;
            if (const clause = each.clauseFor(classIn(call.function_)))
                return Taker(call, cast(TypeInfo_Class) clause.type);
        }
        return Taker.init;
    }

    // Takes the entry in the list out of `thrown`, or null when it has none.
    // Host code between two parts of guest code passes each exception on as a
    // `Throwable`, so its class says which one is of the guest.
    extern(D) private static InFlight* flightOf(Throwable thrown) {
        // `auto`: `take` changes it.
        auto guest = cast(GuestException) thrown;
        return guest is null ? null : guest.take;
    }

    // Runs `cleanup`, code of `call`, while the exception `pending` ends its
    // scope, or null. An exception out of it takes the place of `pending`.
    extern(D) private void runCleanup(Cleanup)(
        ref Throwable pending,
        in GuestCall call,
        scope Cleanup cleanup,
    ) {
        // `auto`: a `const` pointer is no `InFlight*`.
        auto flight = flightOf(pending);
        // `auto`: it puts the state of the evaluator back.
        auto running = RunningCall(this);
        // `auto`: a `const` object cannot be thrown.
        auto next = _inFlight.runCleanup(flight, call, cleanup);
        if (next !is null) {
            running.restore(this);
            pending = next;
        } else if (flight !is null)
            pending = GuestException.make(flight);
    }

    // What a failed bounds check does under the program's flags. For
    // `-checkaction=D` it calls druntime's own bounds-failure hook -
    // `_d_arraybounds_indexp` or `_d_arraybounds_slicep`, see
    // `snakebite.language.call.druntimehook` - the same one the bytecode
    // compiler emits a call to. Every caller here only reaches this once
    // its own bounds check already failed; wrapping the hook's throw
    // through `callPlan`, the same as any other native call, lets a guest
    // `catch (RangeError)` see it, instead of the interpreter's own
    // refusal or a hand-built guest exception. It returns only when the
    // current function is not compiled with bounds checks, and the caller
    // then goes on as unchecked code does.
    extern(D) package void failArrayBounds(
        in BoundsCheck check,
        in Loc loc,
        scope const(void*)[] extraArguments,
    ) {
        import snakebite.language.checks: boundsPlanOf, cMessageOf;

        failWithHook(
            boundsPlanOf(_program.checks, _function), cMessageOf(check),
            hookOf(check), loc, extraArguments);
    }

    // What every check that ends in a druntime hook does once it failed:
    // the hook of `-checkaction=D`, or the halt, or the C assert.
    extern(D) private void failWithHook(
        in FailurePlan failure,
        in string cMessage,
        in DruntimeHook hook,
        in Loc loc,
        scope const(void*)[] extraArguments,
    ) {
        import snakebite.language.call.druntimehook: planOf;
        import snakebite.language.checks: cAssertCallOf;

        final switch (failure.kind) with (FailurePlan.Kind) {
            case ignore:
                return;
            case halt:
                haltRun;
            case cAssert:
                callCAssert(cAssertCallOf(cMessage.ptr, loc, _function));
            case raise:
                break;
        }

        auto plan = planOf(*_plans, hook);

        const file = cast(const(char)*) loc.filename;
        const line = cast(uint) loc.linnum;
        const(void*)[] arguments =
            [cast(const(void)*) &file, cast(const(void)*) &line]
            ~ extraArguments;

        callPlan(plan, null, arguments);
    }

    // Only the evaluator of a program with `-check=nullderef` has the
    // check; the others do not run a line of it at a dereference.
    static if (nullChecks) {
        private void checkNotNull(in void* pointer, in Loc loc) {
            if (pointer is null)
                failNullDeref(loc);
        }

        // A tree node read a null reference.
        extern(D) package void failTreeNullDeref(
            TreeRoot* root, ubyte* frame, in Loc loc,
        ) {
            handOver(root, frame, { failNullDeref(loc); });
        }

        private void failNullDeref(in Loc loc) {
            import snakebite.language.checks:
                nullDerefCMessage, nullDerefPlanOf;

            failWithHook(
                nullDerefPlanOf(_program.checks), nullDerefCMessage,
                DruntimeHook.nullPointer, loc, []);
        }
    }

    // What `-checkaction=halt` does. A halt unwinds to the program's halt
    // action's owner as a `Halted`, and `_halted` tells the cleanup
    // that runs on the way up, which holds no `catch` to tell it by, to
    // run no guest code.
    private noreturn haltRun() {
        _halted = true;
        _program.halt;
    }

    // `-checkaction=C`: the C runtime's assert failure function, which
    // aborts the process.
    extern(D) private noreturn callCAssert(in CAssertCall call) {
        import snakebite.language.call.druntimehook: DruntimeHook, planOf;

        auto plan = planOf(*_plans, DruntimeHook.cAssertFail);
        const(void*)[] arguments = [
            cast(const(void)*) &call.assertion,
            cast(const(void)*) &call.file,
            cast(const(void)*) &call.line,
            cast(const(void)*) &call.function_,
        ];
        callPlan(plan, null, arguments);
        internalFailure();
    }

    // The re-entry a pool entry (ADR-0003) reaches when host code calls a
    // guest function pointer or delegate. It shares `runHostToGuest` with
    // the program runner's top-level call: neither binds arguments on its
    // own. Runs on the calling thread's own evaluator, whichever thread
    // that is (ADR-0006), and holds no lock: see `runHostToGuest`. A
    // `Throwable` the body throws unwinds through the host frames
    // untouched (ADR-0004).
    extern(D) final void callGuestFromHost(CallbackCall* call) {
        runHostToGuest(_shared.entryDeclarationOf(call.function_),
            call.returnPlace, call.arguments, call.variadicCursor,
            call.variadicTypes);
    }

    // Fills everything that executing `function_`, or a function it calls
    // by name, would otherwise fill on first use, while the GC can still
    // allocate: the GC finalizer can run the callback, and there neither
    // an allocation nor a wait for a lock that another thread holds
    // while it waits for the GC is possible. Execution decides what runs,
    // so this asks only what a node of a body would ask, and a node that
    // this cannot prepare, or that makes dmd report an error, stays as it
    // was: a call that never executes must not fail, and one that does fails
    // the way it always did.
    extern(D) final void prepareCallback(FuncDeclaration function_) {
        import snakebite.frontend.compiler: withCompilerLock;

        // A function that refers to itself reaches this again through its
        // own entry, and another thread's preparation of the same function
        // may still be running: only a finished one is in `prepared`.
        if (function_ in _shared.prepared || function_ in _started)
            return;

        const outermost = _started.length == 0;
        _started[function_] = true;
        scope(failure) _started = null;
        withCompilerLock({ prepareReachable(function_); });
        if (outermost) {
            foreach (started, _; _started)
                _shared.prepared.insert(started, true);
            _started = null;
        }
    }

    extern(D) private void prepareReachable(FuncDeclaration root) {
        import snakebite.frontend.compiler: gagged;

        FuncDeclaration[] pending = [root];
        void enqueue(FuncDeclaration function_) {
            if (function_ !in _started && function_ !in _shared.prepared) {
                _started[function_] = true;
                pending ~= function_;
            }
        }
        // Whatever dmd reports while an action runs is dropped and not kept
        // on a declaration: a node that dmd cannot analyse stays for the
        // execution that reaches it.
        void attempt(scope void delegate() action) {
            try
                gagged(action);
            catch (Exception) {
            }
        }
        scope scout = new BodyScout(&_shared.facts, Preparation(
            (site, named) => attempt({
                _callSelection.prepareIntrinsic(named);
                // Execution plans the definition that the linker finds for
                // a declaration, and asks for it at each call, a virtual
                // one included: it asks about the declaration that dmd
                // selected before it finds the one that runs.
                auto callee = _callSelection.definitionOf(
                    named,
                    (declaration) => _program.linkedFunctionOf(declaration));
                if (site.readsVtable(named))
                    return;

                enqueue(callee);
                prepareCall(site, callee);
            }),
            (function_) => attempt({
                if (!_plans.canPlan(function_))
                    return;

                _shared.world.callableAddress(function_, 0);
                enqueue(function_);
            }),
            (variable) => attempt({ prepareVariable(variable); }),
            (declaration) => attempt({ classRuntimeInfo(declaration); }),
            (expression) => attempt({
                import snakebite.language.storage.lifetime: planDelete;
                import snakebite.language.call.druntimehook: planOf;

                planOf(*_plans, planDelete(expression).hook);
            }),
            (site) => attempt({
                auto constructor = site.member;
                auto definition = _callSelection.definitionOf(
                    constructor,
                    (declaration) => _program.linkedFunctionOf(declaration));
                // Construction keys its plans by the original member,
                // while the linked definition supplies the reachable body.
                prepareCall(site, site.arguments, constructor);
                enqueue(definition);
            }),
            (statement) => attempt({ tryCatchPlanOf(statement); }),
            (statement) => attempt({ finallyPlanOf(statement); }),
            (statement, destination) => attempt({
                runsFinally(
                    FinallyKey(cast(const(void)*) statement,
                        cast(const(void)*) destination,
                        FinallyKey.Exit.gotoScope),
                    statement);
            }),
            (site) => attempt({ prepareValueCall(site); }),
        ));
        while (pending.length) {
            auto function_ = pending[$ - 1];
            pending.length -= 1;
            attempt({ prepareFunction(function_, scout); });
        }
    }

    extern(D) private void prepareFunction(
        FuncDeclaration function_,
        BodyScout scout,
    ) {
        const decision = _callSelection.decisionOf(function_);
        if (decision.route != CallSelection.Route.guest)
            return;

        auto outer = _preparing;
        _preparing = function_;
        scope(exit) _preparing = outer;

        layoutOf(function_);
        callShapeOf(function_);
        closurePlanOf(function_);
        _shared.facts.prepareType(function_.type.nextOf);
        if (function_.fbody !is null) {
            scout.scopePaths = scopesOf(function_);
            scout.function_ = function_;
            function_.fbody.accept(scout);
        }
    }

    extern(D) private void prepareCall(
        CallExp site,
        FuncDeclaration callee,
    ) {
        prepareCall(site, site.arguments, callee);
    }

    extern(D) private void prepareCall(
        Expression site,
        Expressions* arguments,
        FuncDeclaration callee,
    ) {
        const layout = callLayoutOf(callee);
        callShapeOf(callee);
        prepareContext(outerFunctionOf(callee));
        if (site.isCallExp !is null && callee.isThis is null
                && layout.hiddenThis.variable !is null)
            calleeContextPlanOf(site.isCallExp, callee);
        const decision = CallSelection.atCallSite(
            _callSelection.decisionOf(callee),
            site,
        );

        if (decision.route == CallSelection.Route.guest
                && typeFunctionOf(callee).parameterList.varargs
                    == VarArg.variadic) {
            const hasTypes = layout.variadicTypes != size_t.max;
            variadicCallPlanOf(arguments,
                hasTypes + layout.parameters.length);
        }
        if (decision.route != CallSelection.Route.native
                || !_plans.canPlan(callee))
            return;

        // The answer to whether a variadic callee has a native symbol is
        // asked by execution of any call to it, and `decision` may not ask.
        if (isNativeVariadic(callee)) {
            auto adapter = CallAdapter.Arguments.of(
                typeFunctionOf(callee), arguments);
            cachedCallPlan(site, callee,
                () => sitePlan(adapter, callee));
        } else
            callPlanOf(site, callee);
    }

    extern(D) protected override CallSelection* callSelection() {
        return _callSelection;
    }

    extern(D) private void prepareVariable(VarDeclaration variable) {
        // `__ctfe` has no parent, and asking dmd where it lives reports
        // that as an error. Execution folds a read of it to `false`.
        if (isCtfeVariable(variable) || variable.parent is null)
            return;

        if (variable.isThreadlocal || variable.isDataseg)
            _shared.facts.prepareStorage(variable);
        else
            prepareContext(outerFunctionOf(variable));
    }

    // The way from the function that is being prepared to the context of
    // an enclosing function that it reaches into.
    extern(D) private void prepareContext(FuncDeclaration owner) {
        if (owner is null || owner is _preparing)
            return;

        if (functionNeedsClosure(owner))
            closureLayoutOf(owner);
        layoutOf(owner);
        staticChainBetween(_preparing, owner);
    }

    extern(D) private void destroyTemporary(Expression expression) {
        if (_halted)
            return;

        // The next destructor runs in the same call: see `withExpressionOf`.
        const frame = _innermostFrame;
        scope (failure)
            while (_innermostFrame !is frame)
                releaseClaim;
        runForEffect(expression);
    }

    extern(D) private void destroyTemporaryAtThrow(
        Expression expression,
        ref Throwable pending,
    ) {
        if (!_halted)
            runCleanup(
                pending,
                GuestCall(cast(const(void)*) _function, _faultFrame),
                { runForEffect(expression); },
            );
    }

    // The plan of a call site, made when execution reaches the call or when
    // a callback is prepared: a callee that this process cannot call fails
    // here.
    private const(CallPlan)* sitePlan(
        ref imported!"snakebite.ffi.call".CallAdapter.Arguments arguments,
        FuncDeclaration callee,
    ) {
        import snakebite.ffi.callplanstore: CallPlanStore;

        return CallPlanStore.bound(arguments.plan(*_plans, callee));
    }

    private const(CallPlan)* callPlanOf(
        Expression callSite,
        FuncDeclaration function_,
    ) {
        return cachedCallPlan(
            callSite, function_, () => _plans.of(function_));
    }

    // The call-site cache (issue #96) serves ordinary and variadic calls:
    // a call expression is one call site, even when
    // a loop visits it many times, so the plan cache proper
    // (`PlanCache._plans`/`.of`) stays the cold path, reached only once
    // per site through `build`.
    extern(D) private const(CallPlan)* cachedCallPlan(
        Expression callSite,
        FuncDeclaration function_,
        scope const(CallPlan)* delegate() build,
    ) {
        if (_lastCallSitePlan._callSite is callSite
                && _lastCallSitePlan._function is function_)
            return _lastCallSitePlan._plan;

        const key = CallSiteKey(
            cast(const(void)*) callSite, cast(const(void)*) function_);
        if (auto cached = key in _shared.callSitePlans) {
            _lastCallSitePlan = CallSitePlan(callSite, function_, *cached);
            return *cached;
        }

        countForeignNameLookup;
        const plan = *_shared.callSitePlans.insert(key, build());
        _lastCallSitePlan = CallSitePlan(callSite, function_, plan);
        return plan;
    }

    // The state of the running call as a `try` or a full expression finds
    // it. A call gives its caller the state back when it returns, not when
    // an exception leaves it (`runTree`), so what catches puts this
    // back before guest code of its own call runs again: it releases the
    // claims of the calls that the exception left, then names its own call.
    // A call with a guard puts its caller's state back as the exception
    // leaves it.
    private static struct RunningCall {
        private FuncDeclaration _function;
        private ubyte* _faultFrame;
        private CallState* _innermost;

        private this(Evaluator evaluator) {
            _function = evaluator._function;
            _faultFrame = evaluator._faultFrame;
            _innermost = evaluator._innermost;
        }

        // A claim that the running call made after this was made is its
        // own and stays: it lasts until the call returns.
        private void restore(Evaluator evaluator) {
            while (evaluator._innermost !is _innermost
                    && evaluator._innermost._frame !is _faultFrame)
                evaluator.releaseClaim;
            evaluator._function = _function;
            evaluator._faultFrame = _faultFrame;
        }
    }

    // The per-call evaluator state that a call repoints at itself, and what
    // it was before. `begin` saves it, `end` puts every field back. A guard
    // (`CallStateGuard`) ends it when its call unwinds; a claim ends it when
    // its call returns (`releaseClaim`).
    //
    // The function's fields (`_fieldsOwner`) are saved when the call first
    // takes them (`spill`), not when it starts: a call between tree nodes
    // often never does.
    private static struct CallState {
        @disable this(this);

        private Evaluator _evaluator;
        private CallState* _outer;
        private void* _place;
        private FuncDeclaration _function;
        // The frame of the call, whose fault slot names the full expression
        // that the call runs. Null for the entry of host code.
        private ubyte* _frame;
        private ubyte* _outerFrame;
        private size_t _activationMark;

        private void begin(Evaluator evaluator, ubyte* frame) {
            _evaluator = evaluator;
            _frame = frame;
            _outer = evaluator._innermost;
            _place = evaluator._place;
            _function = evaluator._function;
            _outerFrame = evaluator._faultFrame;
            _activationMark = evaluator._activationAllocations.length;
            evaluator._innermost = &this;
            evaluator._innermostFrame = frame;
            evaluator._faultFrame = frame;
        }

        private void end() {
            _evaluator._place = _place;
            _evaluator._function = _function;
            if (_evaluator._fieldsOwner is &this)
                unspill;
            _evaluator._innermost = _outer;
            _evaluator._innermostFrame = _outer is null ? null : _outer._frame;
            _evaluator._faultFrame = _outerFrame;
            if (_evaluator._activationAllocations.length > _activationMark)
                _evaluator.releaseActivationAllocations(_activationMark);
        }

        // Keeps the previous owner's values of the function's fields on the
        // evaluator's spill stack, until `unspill` takes them back.
        pragma(inline, false)
        private void spill() {
            auto evaluator = _evaluator;
            evaluator._spills.push(Spill(
                evaluator._fieldsOwner, evaluator._type, evaluator._facts,
                evaluator._frameBase,
                evaluator._layout, evaluator._activeClosurePlan,
                evaluator._pendingLoopLabel, evaluator._controlFlow,
                evaluator._returned, evaluator.ctfeBlockDepth));
            evaluator._fieldsOwner = &this;
        }

        pragma(inline, false)
        private void unspill() {
            auto evaluator = _evaluator;
            auto spilled = evaluator._spills.back;
            evaluator._type = spilled.type;
            evaluator._facts = spilled.facts;
            evaluator._frameBase = spilled.frameBase;
            evaluator._layout = spilled.layout;
            evaluator._activeClosurePlan = spilled.activeClosurePlan;
            evaluator._pendingLoopLabel = spilled.pendingLoopLabel;
            evaluator._controlFlow = spilled.controlFlow;
            evaluator._returned = spilled.returned;
            evaluator.ctfeBlockDepth = spilled.ctfeBlockDepth;
            evaluator._fieldsOwner = spilled.outerFieldsOwner;
            evaluator._spills.pop;
        }
    }

    // RAII form of `CallState` for the calls that the original evaluator
    // runs and for the entry of host code: constructed before the fields
    // change, and the destructor puts every one back when the call unwinds,
    // normally or by throw. The claims of the calls that an exception left
    // above it end first.
    private static struct CallStateGuard {
        private CallState _state;

        @disable this();
        @disable this(this);

        private this(Evaluator evaluator, ubyte* frame) {
            _state.begin(evaluator, frame);
        }

        ~this() {
            auto evaluator = _state._evaluator;
            while (evaluator._innermost !is &_state)
                evaluator.releaseClaim;
            _state.end;
        }
    }

    // The previous owner's values of the function's fields, kept while a
    // later call owns them. Guards spill and unspill in the order they end,
    // so the last record is always the one of the guard that ends.
    private static struct Spill {
        private CallState* outerFieldsOwner;
        private Type type;
        private TypeFacts facts;
        private ubyte* frameBase;
        private const(FrameLayout)* layout;
        private const(ClosurePlan)* activeClosurePlan;
        private Identifier pendingLoopLabel;
        private ControlFlowState controlFlow;
        private ReturnedLvalue returned;
        private uint ctfeBlockDepth;
    }

    private CStack!(Spill, true) _spills;

    // Where the hidden context and each explicit parameter's bytes sit in
    // the frame the caller just filled: what the FFI needs to hand them
    // over, built from the layout this interpreter already computed.
    extern(D) private CallArguments argumentSlots(
        ubyte* frameBase,
        const(FrameLayout)* layout,
    ) {
        return argumentSlots(frameBase, layout, layout.parameters);
    }

    // The hidden argument of `layout`, then `parameters`.
    extern(D) private CallArguments argumentSlots(
        ubyte* frameBase,
        const(FrameLayout)* layout,
        const(FrameLayout.Parameter)[] parameters,
    ) {
        auto arguments = CallArguments(parameters.length
            + (layout.hiddenThis.variable !is null));
        auto values = arguments.values; // The address slots must stay mutable.
        size_t count;
        if (layout.hiddenThis.variable !is null)
            values[count++] = frameBase + layout.hiddenThis.parameter.offset;
        foreach (parameter; parameters)
            values[count++] = frameBase + parameter.offset;
        return arguments;
    }

    // An `import` inside a function body binds names, and dmd's semantic
    // pass has already bound them: every `CallExp` this interpreter sees
    // arrives with its callee resolved. Nothing is left to execute, so
    // this runs no code rather than refusing the statement.
    override void visit(ImportStatement statement) {
    }

    // Statement semantic rewrites a scope guard in a compound or scope
    // statement. A scope guard that is a whole `catch` handler stays, and
    // dmd's glue generates no code for it.
    override void visit(ScopeGuardStatement statement) {
    }

    override void visit(TryCatchStatement statement) {
        const seeking = _controlFlow.seeking;
        runTryCatch(statement, {
            if (statement._body !is null)
                statement._body.accept(this);
            return TreeFlow.normal;
        }, (catch_, guest) {
            bindCatchVariable(catch_, guest);
            if (catch_.handler !is null)
                catch_.handler.accept(this);
            return TreeFlow.normal;
        });
        // A label that the body does not hold can be in a handler.
        if (seeking && _controlFlow.seeking)
            foreach (catch_; *statement.catches)
                if (catch_.handler !is null)
                    catch_.handler.accept(this);
    }

    // Runs the body of `statement`. A guest exception that one of its
    // clauses catches runs that clause's `handler`, with the exception.
    // The evaluator and the node tree run a `try`/`catch` through this.
    extern(D) package TreeFlow runTryCatch(
        TryCatchStatement statement,
        scope TreeFlow delegate() body_,
        scope TreeFlow delegate(Catch, Throwable) handler,
    ) {
        const plan = tryCatchPlanOf(statement);
        const frame = _faultFrame;
        _activeTries.push(ActiveTry(plan, frame));
        auto isActive = true; // Cleared after the `try` is removed explicitly.
        scope (exit)
            if (isActive)
                _activeTries.pop;

        auto running = RunningCall(this);
        try
            return body_();
        catch (GuestException exception) {
            running.restore(this);
            _activeTries.pop;
            isActive = false;
            const call = plan.callIn(frame);
            const clause = plan.clauseFor(exception.arrive(_inFlight, call));
            if (clause is null)
                throw exception;
            // `auto`: a `const` pointer is no `InFlight*`.
            auto flight = exception.take;
            const taken = _inFlight.clauseThatRuns(
                flight,
                call,
                cast(TypeInfo_Class) clause.type,
                (in TypeInfo_Class type) => plan.clauseOf(type),
            );
            // Binding and visiting the handler mutate dmd's Catch node.
            return handler(cast(Catch) taken.syntax, _inFlight.take(flight));
        }
    }

    extern(D) private TryCatchPlan* tryCatchPlanOf(
        TryCatchStatement statement,
    ) {
        if (auto cached = statement in _shared.tryCatchPlans)
            return cached;

        TryCatchPlan plan;
        plan.function_ = plannedFunction;
        plan.catches = catchPlanOf(
            statement, catch_ => catchRuntimeInfo(catch_),
        );
        return _shared.tryCatchPlans.insert(statement, plan);
    }

    // The function that an analysis is for: the one that the preparation
    // reads, or else the running one.
    extern(D) private FuncDeclaration plannedFunction() {
        return _preparing is null ? _function : _preparing;
    }

    extern(D) package FinallyPlan* finallyPlanOf(
        TryFinallyStatement statement,
    ) {
        if (auto cached = statement in _shared.finallyPlans)
            return cached;

        FinallyPlan plan;
        plan.function_ = plannedFunction;
        const statementKey = cast(const(void)*) statement;
        plan.fallThroughRuns = runsFinally(
            FinallyKey(statementKey, null, FinallyKey.Exit.fallThrough),
            statement);
        plan.transferRuns = runsFinally(
            FinallyKey(statementKey, null, FinallyKey.Exit.transfer),
            statement);
        plan.throwRuns = runsCleanups(plan.function_);
        return _shared.finallyPlans.insert(statement, plan);
    }

    private Statement controlTarget() const {
        return cast(Statement) _controlFlow.target;
    }

    private bool runsFinally(TryFinallyStatement statement) {
        auto key = FinallyKey(cast(const(void)*) statement);
        if (_controlFlow.hasGoto) {
            key.exit = FinallyKey.Exit.gotoScope;
            key.destination = _controlFlow.target;
        } else
            key.exit = _controlFlow.hasTransfer
                ? FinallyKey.Exit.transfer : FinallyKey.Exit.fallThrough;

        return runsFinally(key, statement);
    }

    private bool runsFinally(
        in FinallyKey key,
        TryFinallyStatement statement,
    ) {
        if (auto cached = key in _shared.finallyRuns)
            return *cached;

        return *_shared.finallyRuns.insert(
            key, computeRunsFinally(key, statement));
    }

    private bool computeRunsFinally(
        in FinallyKey key,
        TryFinallyStatement statement,
    ) {
        import snakebite.language.control.unwinding: unwindPlanOf;

        // The unwind planner takes mutable ScopeFrame arrays from dmd.
        auto scopes = scopesOf(plannedFunction);
        auto source = scopes.through(statement);
        ScopeFrame[] destination;
        final switch (key.exit) with (FinallyKey.Exit) {
            case gotoScope:
                destination = scopes.enclosing(cast(Statement) key.destination);
                // A target in the body stays inside the statement: the
                // jump leaves nothing, and the planner only takes a
                // destination that is a suffix of the source.
                foreach (frame; destination)
                    if (frame.owner == cast(const(void)*) statement)
                        return false;
                break;
            case fallThrough:
                if (source.length > 0)
                    destination = source[1 .. $];
                break;
            case transfer:
                break;
        }

        const plan = unwindPlanOf(source, destination);
        foreach (finalizer; plan.finalizers)
            if (finalizer.owner == cast(const(void)*) statement)
                return true;
        return false;
    }

    extern(D) private ScopePaths* scopesOf(FuncDeclaration function_) {
        if (auto found = function_ in _shared.scopePaths)
            return found;

        return _shared.scopePaths.insert(
            function_, scopePathsOf(function_.fbody));
    }

    override void visit(TryFinallyStatement statement) {
        const seeking = _controlFlow.seeking;
        // A label can only be in the body: D rejects a `goto` into a
        // `finally` body. The pass that seeks it runs the code after the
        // label, so it runs inside `runTryFinally` like any other body.
        bool labelOutside;
        runTryFinally(statement, finallyPlanOf(statement), {
            if (statement._body !is null)
                statement._body.accept(this);
            if (seeking && _controlFlow.seeking) {
                labelOutside = true;
                return TreeFlow.normal;
            }

            while (_controlFlow.hasGoto && !runsFinally(statement)) {
                _controlFlow.resume;
                if (statement._body !is null)
                    statement._body.accept(this);
            }
            return _controlFlow.hasTransfer ? TreeFlow.generic : TreeFlow.normal;
        }, {
            // The body did not hold the label, so it did not run.
            if (labelOutside)
                return TreeFlow.normal;

            runCleanupBody(statement.finalbody);
            return _controlFlow.hasTransfer ? TreeFlow.generic : TreeFlow.normal;
        });
    }

    // Runs the body of `statement`, then its `finally` body (`cleanup`) when
    // the way the body ended leaves the statement. A transfer that the
    // cleanup makes takes the place of the body's. The evaluator and the
    // node tree run a `try`/`finally` through this. A body that ends with
    // `generic` left its transfer in `_controlFlow`.
    extern(D) package TreeFlow runTryFinally(
        TryFinallyStatement statement,
        FinallyPlan* plan,
        scope TreeFlow delegate() body_,
        scope TreeFlow delegate() cleanup,
    ) {
        TreeFlow flow;
        // It is not in flight in the host while the cleanup runs: that is guest
        // code, which can throw too.
        Throwable pending;
        bool runFinalizer;
        // Whether an exception passes with no cleanup.
        bool isPassed;
        auto running = RunningCall(this);
        try
            flow = body_();
        catch (Throwable thrown) {
            const isOfGuest = cast(GuestException) thrown !is null
                || isLost(thrown);
            if (isOfGuest && !plan.throwRuns) {
                isPassed = true;
                throw thrown;
            }
            pending = thrown;
            runFinalizer = isOfGuest || plan.fallThroughRuns;
        } finally {
            if (pending is null && !isPassed)
                runFinalizer = runsFinally(statement, plan, flow);
            if (runFinalizer && !_halted) {
                running.restore(this);
                _controlFlow.withCleanup({
                    TreeFlow cleanupFlow;
                    if (pending is null)
                        cleanupFlow = cleanup();
                    else
                        runCleanup(
                            pending,
                            plan.callIn(_faultFrame),
                            { cleanupFlow = cleanup(); },
                        );
                    if (cleanupFlow != TreeFlow.normal)
                        flow = cleanupFlow;
                });
            }
        }
        if (pending !is null)
            throw pending;
        return flow;
    }

    private bool runsFinally(
        TryFinallyStatement statement,
        FinallyPlan* plan,
        in TreeFlow flow,
    ) {
        final switch (flow) with (TreeFlow) {
            case normal:
                return plan.fallThroughRuns;
            case break_, continue_, return_:
                return plan.transferRuns;
            case generic:
                return runsFinally(statement);
        }
    }

    // A `goto` in a `finally` body that the node tree ran: the original
    // evaluator runs the body from its label.
    package TreeFlow resumeCleanup(
        TreeRoot* root, ubyte* frame, Statement finalbody,
    ) {
        syncTree(root, frame);
        resumeInCleanup(finalbody);
        return _controlFlow.hasTransfer ? TreeFlow.generic : TreeFlow.normal;
    }

    private void runCleanupBody(Statement finalbody) {
        if (finalbody is null)
            return;

        finalbody.accept(this);
        resumeInCleanup(finalbody);
    }

    // A `goto` to a label in a `finally` body: the body runs from there.
    private void resumeInCleanup(Statement finalbody) {
        while (_controlFlow.hasGoto) {
            _controlFlow.resume;
            finalbody.accept(this);
        }
    }

    private TypeInfo_Class catchRuntimeInfo(Catch catch_) {
        if (auto cached = catch_ in _catchTypes)
            return *cached;

        return *_catchTypes.build(catch_,
            () => ready(_runtimeTypes.unqualifiedClassInfo(catch_.type)));
    }

    private void bindCatchVariable(Catch catch_, Throwable guest) {
        if (catch_.var is null)
            return;

        import snakebite.native.value: checkedStoreIntegral;

        auto slot = storageOf(catch_.var);
        checkedStoreIntegral(slot, cast(size_t) cast(void*) guest, size_t.sizeof);
    }

    override void visit(CompoundStatement statement) {
        if (statement.statements is null)
            return;

        foreach (child; *statement.statements) {
            if (child !is null) {
                child.accept(this);
                if (_controlFlow.hasTransfer)
                    return;
            }
        }
    }

    override void visit(UnrolledLoopStatement statement) {
        // A tuple `foreach` is a real loop for labelled control flow too.
        auto loopLabel = _pendingLoopLabel;
        _pendingLoopLabel = null;

        if (statement.statements is null)
            return;

        foreach (child; *statement.statements) {
            if (child !is null) {
                child.accept(this);
                if (_controlFlow.leavesLoop(loopLabel))
                    return;
            }
        }
    }

    // `{ ... }` is a `ScopeStatement` wrapping the `CompoundStatement` (or
    // any other single statement) it braces - dmd gives every such block
    // its own scope this way, even one with no `if`/`while`/loop
    // introducing it. There is no separate scope to enter here: `layoutOf`
    // already gave every local inside it a slot in the function's one
    // frame (see `LocalsCollector` in `framelayout`), so running it is
    // just running whatever it wraps, honouring pending transfers the same way
    // `visit(CompoundStatement)` does for its own children.
    override void visit(ScopeStatement statement) {
        if (statement.statement is null)
            return;

        statement.statement.accept(this);
    }

    // Semantic analysis resolves every member in a `with` body through its
    // compiler-generated `wthis` temporary. Initialise that temporary once
    // before the body, so an aggregate expression has the same evaluation
    // and aliasing behaviour as compiled D. A type `with` has no temporary:
    // it only changes name lookup, which semantic analysis already did.
    protected override void visitWithOperand(WithStatement statement) {
        if (_controlFlow.seeking)
            return;

        evaluate(
            initializerValueOf(statement.wthis._init.isExpInitializer),
            statement.wthis.type,
            storageOf(statement.wthis),
        );
    }

    protected override void visitWithBody(WithStatement statement) {
        if (statement._body !is null)
            statement._body.accept(this);
    }

    protected override void visitReturnOperand(
        ReturnStatement statement, bool readsAfterEnd,
    ) {
        if (_controlFlow.seeking)
            return;

        // `return f();` in a `void` function never reaches here with
        // `statement.exp` set to `f()`: dmd's own semantic pass desugars
        // it into `f(); return;` (an `ExpStatement` ahead of this now
        // exp-less `ReturnStatement`) before the interpreter ever sees
        // the body, precisely because a `void` return has no destination
        // to write into. `visit(ExpStatement)` is where that call runs.
        if (statement.exp is null)
            return;

        // dmd appends `return 0;` to every `main`, including `void main`.
        // A void return has no destination, so discard that synthetic value
        // instead of trying to lay it out as `void`.
        if (_type.ty == Tvoid)
            return;

        void* referenceAddress() {
            return addressOf(statement.exp);
        }

        void evaluateValue() {
            if (readsAfterEnd) {
                _returned = ReturnedLvalue(
                    addressOf(FullExpressionScope.lvalueOf(statement.exp)),
                    _place, _facts.size, _facts.alignment);
                return;
            }

            // `_type`/`_facts` are already this function's return type
            // and its facts, set together on entry (`executeRaw`) or by
            // the last `evaluate`, so this callback needs no fresh type
            // lookup.
            if (_place !is null) {
                evaluate(statement.exp, _type, _facts, _place);
                return;
            }

            // The caller discarded the result, but evaluating the
            // expression can have effects, so it still runs - into a
            // reservation on the frame stack, popped when it goes out
            // of scope, not into a GC allocation.
            auto frame = _frames.push(_facts.size, _facts.alignment);
            evaluate(statement.exp, _type, _facts, frame.base);
        }

        callShapeOf(_function).adapter.returnFromCall(
            _place, &referenceAddress, &evaluateValue,
        );
    }

    // The address of a returned lvalue, which the transfer reads after the
    // destructors of the operand ran.
    private struct ReturnedLvalue {
        const(void)* address;
        void* place;
        size_t size;
        size_t alignment;
    }

    private ReturnedLvalue _returned;

    extern(D) protected override bool readsResultAfterEnd(
        in FullExpressionScope.Position position,
        Expression result,
    ) {
        return _temporaries.readsResultAfterEnd(position, result);
    }

    extern(D) protected override void withFullExpression(
        in FullExpressionScope.Position position,
        Expression root,
        scope void delegate() evaluate,
    ) {
        scope (failure)
            if (position == FullExpressionScope.Position.returnOperand)
                _returned = ReturnedLvalue.init;
        // A full expression that opens names itself in the slot of the
        // running call, as a tree statement does; the one it interrupts
        // comes back when it ends.
        auto slot = faultSlot;
        if (slot is null || !_temporaries.opens(position))
            return withExpressionOf(_innermostFrame, position, root, evaluate);
        const interrupted = *slot;
        *slot = cast(const(void)*) root;
        scope (exit) *slot = interrupted;
        withExpressionOf(_innermostFrame, position, root, evaluate);
    }

    // Runs `evaluate` as the full expression `root` of the call whose frame
    // is `frame`. When an exception ends it, the destructors of its
    // temporaries run before a `try` catches it, and they run guest code of
    // the evaluator, which reads the state of the running call. The calls
    // that the exception left without a guard still have their claims
    // (`runTree`), so those end first and the state of the running
    // call is the innermost again.
    extern(D) package void withExpressionOf(
        ubyte* frame,
        in FullExpressionScope.Position position,
        Expression root,
        scope void delegate() evaluate,
    ) {
        _temporaries.withExpression(position, root, {
            scope (failure) {
                while (_innermostFrame !is frame)
                    releaseClaim;
                _faultFrame = frame;
            }
            evaluate();
        });
    }

    protected override void visitReturnTransfer(ReturnStatement statement) {
        import core.stdc.string: memcpy;

        if (_controlFlow.seeking)
            return;

        if (_returned.size != 0) {
            auto returned = _returned;
            _returned = ReturnedLvalue.init;
            // The read runs in a full expression of its own so that a
            // fault in it has the guest line of the operand.
            fullExpression(FullExpressionScope.Position.returnOperand,
                statement.exp, {
                if (returned.place !is null) {
                    if (returned.place != returned.address)
                        memcpy(returned.place, returned.address, returned.size);
                    return;
                }
                // A discarded result is still read: the read can fault.
                auto scratch = _frames.push(
                    returned.size, cast(uint) returned.alignment);
                memcpy(scratch.base, returned.address, returned.size);
            });
        }

        _controlFlow.returnFromFunction;
    }

    protected override void visitExpressionStatement(ExpStatement statement) {
        if (_controlFlow.seeking)
            return;

        runForEffect(statement.exp);
    }

    // A condition is a full expression of its own on each evaluation - a
    // loop's every test included - so its temporaries are given back as
    // soon as its truth is known.
    package bool conditionHolds(
        Expression condition,
        in FullExpressionScope.Position position
            = FullExpressionScope.Position.condition,
    ) {
        return truthOfFullExpression(position, condition);
    }

    private bool truthOfFullExpression(
        in FullExpressionScope.Position position,
        Expression expression,
    ) {
        bool result;
        fullExpressionValue!(void*)(position, expression,
            { result = truthOf(expression); },
            (operand) { return addressOf(operand); },
            (address) { result = truthOfStored(address, expression.type); });
        return result;
    }

    override void visit(BreakStatement statement) {
        if (_controlFlow.seeking)
            return;

        _controlFlow.breakTo(statement.ident);
    }

    override void visit(LabelStatement statement) {
        _controlFlow.at(cast(void*) statement);
        if (statement.statement !is null)
            _controlFlow.at(cast(void*) statement.statement);

        auto previousLabel = _pendingLoopLabel;
        _pendingLoopLabel = statement.ident;
        scope (exit) _pendingLoopLabel = previousLabel;

        if (statement.statement !is null)
            statement.statement.accept(this);

        _controlFlow.finishLabel(statement.ident);
    }

    override void visit(SwitchStatement statement) {
        _pendingLoopLabel = null;

        auto plan = switchPlan(statement);
        if (!_controlFlow.seeking) {
            if (throwIfStringSwitchInCtfeBlock(statement))
                return;

            import snakebite.native.value: checkedLoadIntegral;

            const operandFacts = factsOf(statement.condition.type);
            long condition;
            fullExpressionValue!(void*)(FullExpressionScope.Position.switchOperand,
                statement.condition,
                { condition = asIntegral(statement.condition); },
                (operand) { return addressOf(operand); },
                (address) {
                    condition = checkedLoadIntegral(
                        address, operandFacts.size, !operandFacts.isUnsigned);
                });

            Statement selected = selectCase(plan, condition, (case_) {
                long value;
                fullExpression(FullExpressionScope.Position.switchOperand,
                    case_.exp, { value = asIntegral(case_.exp); });
                return value;
            });

            if (selected is null) {
                final switch (plan.noMatch) with (SwitchPlan.NoMatch) {
                    case defaultTarget:
                        selected = plan.defaultTarget;
                        break;
                    case exit:
                        return;
                }
            }

            _controlFlow.seek(cast(void*) selected);
        }

        statement._body.accept(this);

        while (true) {
            // The target of a pending `goto` or of an enclosing seek is
            // outside this `switch`.
            if (_controlFlow.seeking)
                return;

            if (_controlFlow.leavesSwitch)
                return;

            if (controlTarget is null)
                return;

            // Seeking is the only way to tell whether a `goto` target,
            // a `case` or a label alike, is inside this `switch`.
            auto pending = _controlFlow; // Restoring needs mutable identifiers.
            _controlFlow.resume;
            statement._body.accept(this);
            if (_controlFlow.seeking) {
                _controlFlow = pending;
                return;
            }
        }
    }

    override void visit(CaseStatement statement) {
        _controlFlow.at(cast(void*) statement);
        if (statement.statement !is null)
            statement.statement.accept(this);
    }

    override void visit(DefaultStatement statement) {
        _controlFlow.at(cast(void*) statement);
        if (statement.statement !is null)
            statement.statement.accept(this);
    }

    override void visit(GotoCaseStatement statement) {
        if (_controlFlow.seeking)
            return;

        auto target = gotoCaseTarget(statement);
        assert(target !is null);

        _controlFlow.transfer(cast(void*) target);
    }

    // The frontend's own "no case matched" default: a call to the
    // druntime switch-error hook, run like any other call.
    protected override void visitSwitchError(SwitchErrorStatement statement) {
        if (_controlFlow.seeking)
            return;

        runForEffect(statement.exp);
    }

    override void visit(GotoDefaultStatement statement) {
        if (_controlFlow.seeking)
            return;

        auto target = gotoDefaultTarget(statement);
        assert(statement.sw !is null && target !is null);

        _controlFlow.transfer(cast(void*) target);
    }

    override void visit(GotoStatement statement) {
        if (_controlFlow.seeking)
            return;

        assert(statement.label !is null && statement.label.statement !is null,
            "dmd rejects a `goto` to an undefined label in semantic3");

        _controlFlow.transfer(cast(void*) statement.label.statement);
    }

    // Runs `expression` for its side effects, discarding whatever value it
    // produces: what an `ExpStatement` needs for its one expression, and
    // what a `ForStatement`'s `increment` needs too - dmd types `i++`/
    // `i += 1` no differently there than it would as a statement on its
    // own line, just with nowhere its result could go even if the
    // interpreter kept it.
    //
    // dmd hands this interpreter exactly one shape of a `void`-typed
    // expression so far: the call that a `void` function's `return f();`
    // desugars to, where `f()` is itself `void`. A `void` expression has
    // nowhere to write a result even if it had one, so this skips the
    // reservation outright rather than pushing dmd's one placeholder byte
    // for `Tvoid` (`Type.size` never returns zero) and evaluates straight
    // into a `null` place, the same convention `execute` already uses for
    // a discarded `void` return.
    private void runForEffect(Expression expression) {
        if (expression.isDeclarationExp !is null
                || isUnanalysed(expression)) {
            expression.accept(this);
            return;
        }

        // A tuple result is a sequence of effects, not a native value. This
        // also covers enclosing expressions such as `CommaExp` whose type is
        // the tuple result of their right operand.
        if (expression.type.ty == Ttuple) {
            expression.accept(this);
            return;
        }

        auto type = expression.type;
        if (type.ty == Tvoid) {
            evaluate(expression, type, null);
            return;
        }

        auto facts = factsOf(type);

        // The caller discarded the result, but evaluating the expression
        // can have effects, so it still runs. A destination this small
        // fits in a plain buffer on the host's own stack - reclaimed the
        // moment this returns, on every exit path, with no bump-allocator
        // bookkeeping and nothing to explicitly pop.
        // `8` is a register's width on the one ABI this project supports
        // (`ffi.argumentplan.supported` is `false` everywhere else) - `size_t.sizeof`
        // names that rather than repeating the literal.
        if (facts.size <= size_t.sizeof && facts.alignment <= size_t.sizeof) {
            align(size_t.sizeof) ubyte[size_t.sizeof] buffer = void;
            evaluate(expression, type, facts, buffer.ptr);
            return;
        }

        // A larger destination - a struct, say - still goes through the
        // frame stack, popped when it goes out of scope, not into a GC
        // allocation.
        auto frame = _frames.push(facts.size, facts.alignment);
        evaluate(expression, type, facts, frame.base);
    }

    protected extern(C++) override void visitTupleElement(
        Expression expression,
    ) {
        runForEffect(expression);
    }

    // Only the branch that runs is walked: the other one never executes,
    // so nothing in it is ever evaluated, not even to be discarded.
    protected override void visitIf(IfStatement statement, in IfPlan plan) {
        if (_controlFlow.seeking) {
            if (statement.ifbody !is null)
                walkIfBody(statement, plan);
            if (_controlFlow.seeking && statement.elsebody !is null)
                statement.elsebody.accept(this);
            return;
        }

        const bodyRuns = plan.kind == IfPlan.Kind.condition
            && conditionHolds(statement.condition);
        if (bodyRuns)
            return walkIfBody(statement, plan);

        if (statement.elsebody !is null)
            statement.elsebody.accept(this);
    }

    private void walkIfBody(IfStatement statement, in IfPlan plan) {
        if (statement.ifbody is null)
            return;

        if (plan.kind == IfPlan.Kind.ctfeBlock)
            inCtfeBlock({ statement.ifbody.accept(this); });
        else
            statement.ifbody.accept(this);
    }

    override void visit(ForStatement statement) {
        auto loopLabel = _pendingLoopLabel;
        _pendingLoopLabel = null;

        bool bodyRan;
        if (_controlFlow.seeking) {
            if (statement._body !is null)
                statement._body.accept(this);
            if (_controlFlow.seeking)
                return;
            bodyRan = true;
        }

        while (bodyRan || statement.condition is null
                || conditionHolds(statement.condition)) {
            if (statement._body !is null) {
                if (!bodyRan)
                    statement._body.accept(this);
                bodyRan = false;
                if (_controlFlow.leavesLoop(loopLabel))
                    return;
            }

            if (statement.increment !is null)
                fullExpression(FullExpressionScope.Position.loopIncrement,
                    statement.increment, {
                    runForEffect(statement.increment);
                });
        }
    }

    override void visit(DoStatement statement) {
        auto loopLabel = _pendingLoopLabel;
        _pendingLoopLabel = null;

        bool bodyRan;
        if (_controlFlow.seeking) {
            if (statement._body !is null)
                statement._body.accept(this);
            if (_controlFlow.seeking)
                return;
            bodyRan = true;
        }

        while (true) {
            if (!bodyRan && statement._body !is null)
                statement._body.accept(this);
            bodyRan = false;

            if (_controlFlow.leavesLoop(loopLabel))
                return;

            if (!conditionHolds(statement.condition))
                return;
        }
    }

    override void visit(ContinueStatement statement) {
        if (_controlFlow.seeking)
            return;

        _controlFlow.continueTo(statement.ident);
    }

    // `TypeFacts.Truth` decides which native bytes of `expression`'s
    // value make it true - the whole value for a pointer, a class
    // reference, an associative array's handle, or an integral; either
    // of a dynamic array's two words (`ptr`, `length`) or of a delegate's
    // (`ptr`, `funcptr`) - so this method carries no case of its own for
    // any of them, and reads the same shared rule the bytecode compiler
    // does.
    private bool truthOf(Expression expression) {
        auto type = expression.type;

        // Sized to `creal`, the widest condition value `truthFacts` ever
        // answers `supported` for - a plain real, an imaginary, or one
        // component of a complex all fit within it too.
        const facts = factsOf(type);
        align(real.alignof) ubyte[2 * real.sizeof] buffer = void;
        assert(facts.size <= buffer.sizeof,
            "a condition value wider than a `creal` reached the scratch"
                ~ " buffer");
        evaluate(expression, type, facts, buffer.ptr);
        return truthOfStored(buffer.ptr, type);
    }

    private bool truthOfStored(in void* value, Type type) {
        import snakebite.native.value: isTrueAt;

        return isTrueAt(value, truthFacts(type));
    }

    // A dynamic array's two fields, for a caller that reads them rather
    // than needing a destination to leave the whole value at. Reading them
    // out of the native layout happens here alone.
    private static struct ArrayValue {
        size_t length;
        ubyte* elements;
    }

    private ArrayValue evaluateArray(
        Expression expression,
        in TypeFacts facts,
    ) {
        import snakebite.native.value:
            arrayLengthOffset, arrayPointerOffset, arrayValueSize,
            checkedLoadIntegral;

        auto type = expression.type.baseType;
        assert(type.ty == Tarray);

        assert(facts.size == arrayValueSize
                && facts.alignment <= size_t.sizeof,
            "a dynamic array is not two words on this target");

        align(size_t.sizeof) ubyte[arrayValueSize] value = void;
        evaluate(expression, type, facts, value.ptr);

        return ArrayValue(
            cast(size_t) checkedLoadIntegral(
                value.ptr + arrayLengthOffset, size_t.sizeof, false),
            *cast(ubyte**) (value.ptr + arrayPointerOffset),
        );
    }

    // Evaluates `expression` and hands back its value, for a caller that
    // needs the value itself rather than a destination to leave it at.
    private long asIntegral(Expression expression) {
        return asIntegral(expression, factsOf(expression.type));
    }

    private long asIntegral(Expression expression, in TypeFacts facts) {
        import snakebite.native.value: checkedLoadIntegral;

        auto type = expression.type;
        assert(facts.isIntegral,
            "asIntegral receives an integral expression");

        align(size_t.sizeof) ubyte[size_t.sizeof] buffer = void;
        assert(facts.size <= buffer.sizeof && facts.alignment <= buffer.alignof,
            "an integral wider than a register reached the scratch buffer");

        evaluate(expression, type, facts, buffer.ptr);

        return checkedLoadIntegral(buffer.ptr, facts.size, !facts.isUnsigned);
    }

    // As `asIntegral`, for a pointer: `Type.isIntegral` is false for
    // `Tpointer` (a pointer is not an arithmetic type), so `asIntegral`
    // itself refuses one. A dereference needs the address a pointer
    // expression evaluates to, not an integral value, hence the separate
    // path - though the bytes are read the same way either type is stored.
    private void* asPointer(Expression expression) {
        auto type = expression.type;
        const kind = type.baseType.ty;
        assert(kind == Tpointer || kind == Tclass);

        const facts = factsOf(type);
        align(size_t.sizeof) ubyte[size_t.sizeof] buffer = void;
        assert(facts.size <= buffer.sizeof && facts.alignment <= buffer.alignof,
            "a pointer wider than a register reached the scratch buffer");

        evaluate(expression, type, facts, buffer.ptr);

        return *cast(void**) buffer.ptr;
    }

    private void* asReference(Expression expression, in TypeFacts facts) {
        align(size_t.sizeof) ubyte[size_t.sizeof] buffer = void;
        assert(facts.size <= buffer.sizeof && facts.alignment <= buffer.alignof,
            "a reference wider than a register reached the scratch buffer");
        evaluate(expression, expression.type, facts, buffer.ptr);
        return *cast(void**) buffer.ptr;
    }

    override void visit(IntegerExp expression) {
        _nativeData.write(_type, _facts, expression, _place);
    }

    override void visit(RealExp expression) {
        _nativeData.write(_type, _facts, expression, _place);
    }

    extern(D) override void visitConstantBytes(Expression expression, in void[] bytes) {
        import core.stdc.string: memcpy;

        assert(bytes.length == _facts.size);
        memcpy(_place, bytes.ptr, bytes.length);
    }

    // `1.0f + 0.0fi`: dmd's own constant folding already reduces
    // `complex`-literal arithmetic to one `ComplexExp` (`EXP.complex80`
    // regardless of the actual `cfloat`/`cdouble`/`creal` width - only
    // `.type` differs), the same compile-time constant `RealExp` above
    // is for a real one.
    override void visit(ComplexExp expression) {
        _nativeData.write(_type, _facts, expression, _place);
    }

    override void visit(NullExp expression) {
        _nativeData.write(_type, _facts, expression, _place);
    }

    override void visit(ClassReferenceExp expression) {
        _nativeData.write(_type, _facts, expression, _place);
    }

    override void visit(VectorExp expression) {
        import core.stdc.string: memcpy;
        import snakebite.language.storage.lifetime: planVectorInit;

        const plan = planVectorInit(expression);
        evaluate(expression.e1, expression.e1.type, plan.sourceFacts, _place);
        auto bytes = cast(ubyte*) _place;
        foreach (i; 1 .. plan.count)
            memcpy(bytes + i * plan.sourceFacts.size, bytes,
                plan.sourceFacts.size);
    }

    // `someVector.array`: dmd's own semantic pass (`typesem.d`'s
    // `TypeVector.dotExp`, `Id.array`) reinterprets the vector as its
    // own `basetype` static array - the same bytes, so evaluating `e1`
    // with its own (vector) type straight into `_place` already is the
    // static array's own value.
    override void visit(VectorArrayExp expression) {
        evaluate(
            expression.e1, expression.e1.type, factsOf(expression.e1.type),
            _place,
        );
    }

    override void visit(StringExp expression) {
        _nativeData.write(_type, _facts, expression, _place);
    }

    // Stored function pointers must also be callable from host code when
    // they arrive inside an aggregate or through a pointer to guest data.
    // The barrier cannot replace function words hidden in that storage.
    override void visit(FuncExp expression) {
        import snakebite.frontend.dmd.delegates: delegateTargetOf;
        import snakebite.native.value:
            delegateContextOffset, delegateFunctionOffset, checkedStoreIntegral;

        auto literal = expression.fd;

        if (_type.baseType.ty != Tdelegate) {
            assert(literal !is null && literal.isThis() is null
                    && expression.type.baseType.ty == Tpointer,
                "a literal that is not a delegate has a function pointer "
                ~ "type and no `this`");

            auto bytes = cast(ubyte*) _place;
            checkedStoreIntegral(
                bytes, cast(size_t) callableAddress(literal, 0), size_t.sizeof);
            return;
        }

        storeDelegateValue(delegateTargetOf(literal, _type), _place, literal.loc);
    }

    // `&nested` is lowered by dmd to a DelegateExp whose expression is the
    // nested function itself. Its context is the enclosing frame or heap
    // closure, just as for a delegate literal.
    override void visit(DelegateExp expression) {
        import snakebite.frontend.dmd.delegates: delegateTargetOf;

        storeDelegateValue(
            delegateTargetOf(expression.func, _type, expression.e1,
                expression.vthis2),
            _place, expression.loc);
    }

    // A delegate keeps its native context word so compiled code can pass
    // that context back through the callback entry without conversion.
    private void storeDelegateValue(
        DelegateTarget target,
        void* place,
        in Loc loc,
    ) {
        import snakebite.native.value:
            delegateContextOffset, delegateFunctionOffset, checkedStoreIntegral;

        if (target.function_ is null)
            internalFailure("a delegate expression names a function and has a "
                ~ "delegate type");

        auto context = cast(size_t) 0;
        if (target.receiver !is null) {
            if (target.receiverIsAddress)
                context = cast(size_t) addressOf(target.receiver);
            else {
                evaluate(target.receiver, target.receiver.type,
                    factsOf(target.receiver.type), &context);
                static if (nullChecks)
                    checkNotNull(cast(void*) context, loc);
            }
        } else if (target.needsContext) {
            context = cast(size_t) tryContextOf(target.contextOwner);
        }

        const plan = pairPlanOf(
            _function, target.function_, target.contextPair);
        if (plan.variable !is null)
            context = storeContextPair(plan, context);

        auto bytes = cast(ubyte*) place;
        checkedStoreIntegral(
            bytes + delegateContextOffset, context, size_t.sizeof);
        void* address;
        if (target.virtualDispatch)
            address = _virtualAddress(target.function_, cast(void*) context);
        else
            address = callableAddress(target.function_, 0);
        checkedStoreIntegral(bytes + delegateFunctionOffset,
            cast(size_t) address, size_t.sizeof);
    }

    override void visit(DelegatePtrExp expression) {
        import snakebite.native.value: delegateContextOffset;

        visitDelegateWord(expression.e1, delegateContextOffset);
    }

    override void visit(DelegateFuncptrExp expression) {
        import snakebite.native.value: delegateFunctionOffset;

        visitDelegateWord(expression.e1, delegateFunctionOffset);
    }

    private void visitDelegateWord(Expression expression, size_t offset) {
        import core.stdc.string: memcpy;
        import snakebite.native.value: delegateValueSize;

        const facts = factsOf(expression.type);
        assert(facts.size == delegateValueSize);
        align(size_t.sizeof) ubyte[delegateValueSize] value = void;
        evaluate(expression, expression.type, facts, value.ptr);
        memcpy(
            _place,
            value.ptr + offset,
            _facts.size,
        );
    }

    override void visit(VarExp expression) {
        import core.stdc.string: memcpy;
        import snakebite.frontend.dmd.delegates: isCtfeVariable;
        import snakebite.native.value: checkedStoreIntegral;

        // See `snakebite.frontend.dmd.delegates.isCtfeVariable`: shared with
        // the bytecode backend.
        if (isCtfeVariable(expression.var)) {
            checkedStoreIntegral(_place, 0, _facts.size);
            return;
        }

        // initSymbol exposes the aggregate's native initializer as bytes.
        // Keep the image in the same storage used for default values and
        // class runtime information so its address remains valid.
        if (auto symbol = expression.var.isSymbolDeclaration) {
            if (symbol.type.isTypeStruct !is null) {
                initializeDefault(_type, _facts, cast(ubyte*) _place,
                    expression.loc);
                return;
            }

            auto declaration = symbol.dsym.isAggregateDeclaration;
            assert(declaration !is null,
                "an initializer symbol names an aggregate");
            const initial = ready(_runtimeTypes.initializer(declaration));

            import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;

            auto bytes = cast(ubyte*) _place;
            checkedStoreIntegral(
                bytes + arrayLengthOffset, initial.length, size_t.sizeof);
            *cast(const(void)**) (bytes + arrayPointerOffset) = initial.ptr;
            return;
        }

        // The slot already holds native bytes of the destination's exact
        // type (the variable's declared type), so this is a plain copy,
        // not a conversion - unlike a literal, which `storeValue` has
        // to convert from its dmd node first.
        const source = slotOf(expression);
        if (source != _place)
            memcpy(_place, source, _facts.size);
    }

    // A class `this` is a reference value in its hidden frame slot. A
    // struct `this` is the address of the struct value, so it keeps the
    // ordinary byte-copy behavior used by struct methods.
    override void visit(ThisExp expression) {
        import core.stdc.string: memcpy;
        import snakebite.native.value: checkedStoreIntegral;

        const receiver = thisValueOf(expression);
        if (_type.ty == Tclass) {
            checkedStoreIntegral(_place, receiver, _facts.size);
            return;
        }

        memcpy(_place, cast(void*) receiver, _facts.size);
    }

    // The receiver a `this` read goes through, found from the hidden slot
    // the way `ClosurePlan.receiverHops` says: a class reference, or the
    // address of a struct.
    private size_t thisValueOf(ThisExp expression) {
        return thisValueOf(
            expression.var is null
                ? cast() _layout.hiddenThis.variable : expression.var);
    }

    // As above for `variable`, the hidden `this` of some function on the
    // static chain.
    private size_t thisValueOf(VarDeclaration variable) {
        import snakebite.native.value: checkedLoadIntegral;

        auto slot = slotOf(variable);
        auto owner = outerFunctionOf(variable);
        const hops = owner is null ? null : ClosurePlan.receiverHops(owner);
        if (hops.length == 0)
            return variable.type.baseType.ty == Tclass
                ? cast(size_t) checkedLoadIntegral(slot, size_t.sizeof, false)
                : cast(size_t) slot;

        auto value = cast(size_t) checkedLoadIntegral(slot, size_t.sizeof, false);
        foreach (hop; hops)
            value = cast(size_t) checkedLoadIntegral(
                cast(ubyte*) value + hop.offset, size_t.sizeof, false);
        return value;
    }

    // The word at `offset` in the pair that the hidden `this` of the
    // dual-context function `variable` belongs to holds.
    private size_t hiddenValueOf(VarDeclaration variable, in size_t offset) {
        import snakebite.native.value: checkedLoadIntegral;

        const pair = cast(size_t) checkedLoadIntegral(
            slotOf(variable), size_t.sizeof, false);
        return cast(size_t) checkedLoadIntegral(
            cast(ubyte*) pair + offset, size_t.sizeof, false);
    }

    // Where `owner`'s own context is: `owner` itself if it is the function
    // currently executing, otherwise found by following the static chain
    // up from there - one context hop per level of nesting. A context is
    // either a frame or a heap closure, as dmd decides for that owner.
    private ubyte* contextOf(FuncDeclaration owner) {
        auto base = tryContextOf(owner);
        if (base is null)
            internalFailure("a variable's owner is an enclosing function of its "
                ~ "user");

        return base;
    }

    // As `contextOf`, but `null` when `owner`'s context is not reachable
    // from here, which a non-capturing delegate allows: its context is
    // never read.
    private ubyte* tryContextOf(FuncDeclaration owner) {
        import snakebite.native.value: checkedLoadIntegral;

        if (owner is _function)
            return functionNeedsClosure(_function) ? closureBase : _frameBase;

        const path = staticChainOf(owner);
        if (path is null)
            return null;

        auto base = _frameBase;
        foreach (const hop; path) {
            if (base is null)
                return null;
            base = cast(ubyte*) checkedLoadIntegral(
                base + hop.offset, size_t.sizeof, false);
        }

        return base;
    }

    // The hops from `_function`'s own frame to `owner`'s context, as
    // `staticChainPath` decides them; `null` when `owner` is not on the
    // chain at all. `staticChainPath` walks every function between the
    // two with `FrameLayout.of`/`functionNeedsClosure`, and both already
    // force semantic3 themselves, guarded, wherever they are called from
    // - so nothing extra is forced here.
    extern(D) private const(Hop)[] staticChainOf(FuncDeclaration owner) {
        return staticChainBetween(_function, owner);
    }

    extern(D) private const(Hop)[] staticChainBetween(
        FuncDeclaration from,
        FuncDeclaration owner,
    ) {
        const key = StaticChainKey(
            cast(const(void)*) from, cast(const(void)*) owner);
        if (auto cached = key in _staticChains)
            return *cached;

        return *_staticChains.build(key,
            () => ClosurePlan.staticChainPath(
                from, owner, _shared.signatures));
    }

    private bool functionNeedsClosure(FuncDeclaration function_) {
        if (function_ is _function && _activeClosurePlan !is null)
            return _activeClosurePlan.needsClosure;

        return closurePlanOf(function_).needsClosure;
    }

    // Where the variable read or written by `expression` lives: the
    // current frame for a parameter or local, and storage of its own for
    // anything in the data segment. A read and a compound assignment
    // differ in what they do with the slot, not in how they find it, so
    // both come here.
    private ubyte* slotOf(VarExp expression) {
        return slotOf(expression.var);
    }

    // The raw slot for a declaration, before indirecting through a `ref`
    // variable. Declarations need this address to initialize a reference
    // slot itself; reads and writes use `slotOf` below and indirect it.
    private ubyte* storageOf(VarDeclaration variable, bool* retains = null) {
        auto owner = outerFunctionOf(variable);
        if (owner !is null && functionNeedsClosure(owner)) {
            auto context = contextOf(owner);
            const closure = closureLayoutOf(owner);
            if (closure.hasSlot(variable)) {
                if (retains !is null)
                    *retains = _layout.retainsTemporaries
                        && canRetainTemporaries(variable);
                return context + closure.slotOf(variable).offset;
            }
        }

        if (auto slot = _layout.slotOf(variable)) {
            if (retains !is null)
                *retains = slot.retainsTemporaries;
            auto address = _frameBase + slot.offset;
            return slot.isReturnPlace ? *cast(ubyte**) address : address;
        }
        if (owner is null)
            internalFailure("a local variable has an enclosing function");

        const layout = layoutOf(owner);
        auto address = contextOf(owner) + layout.offsetOf(variable);
        return layout.isReturnPlace(variable)
            ? *cast(ubyte**) address : address;
    }

    // The storage of a variable in static storage, resolved once for a tree
    // node. A thread-local variable's is this thread's copy: an evaluator
    // and its trees belong to one thread (`ExecutionStates`).
    package ubyte* staticAddressOf(VarDeclaration variable) {
        return staticSlotOf(variable);
    }

    // The function word of a function pointer or a delegate to `function_`,
    // resolved once for a tree node.
    package void* functionAddressOf(FuncDeclaration function_) {
        return callableAddress(function_, 0);
    }

    // The words to load from the running frame outward to reach `owner`'s
    // context, for a tree node that follows them on every run; null when
    // `owner` is not on the static chain.
    extern(D) package const(Hop)[] staticChainTo(FuncDeclaration owner) {
        return staticChainOf(owner);
    }

    // `storageOf` for a variable of an enclosing function or of the running
    // function's closure, resolved once for a node that follows the static
    // chain on every run. Not `ok` for a variable in the running frame, one
    // in static storage, and one whose owner's context is unreachable from
    // here.
    package OuterVariable outerVariableOf(VarDeclaration variable) {
        if (variable.isDataseg)
            return OuterVariable();
        if (inOwnClosure(variable)) {
            const slot = closureLayoutOf(_function).slotOf(variable);
            return OuterVariable(true,
                [Hop(Hop.Kind.frameSlot, _layout.closure)],
                slot.offset, slot.isRef);
        }
        auto owner = outerFunctionOf(variable);
        if (owner is null || owner is _function
                || _layout.slotOf(variable) !is null)
            return OuterVariable();
        const path = staticChainOf(owner);
        if (path is null)
            return OuterVariable();
        if (functionNeedsClosure(owner)) {
            const closure = closureLayoutOf(owner);
            if (closure.hasSlot(variable)) {
                const slot = closure.slotOf(variable);
                return OuterVariable(true, path, slot.offset, slot.isRef);
            }
        }
        const layout = layoutOf(owner);
        const slot = layout.slotOf(variable);
        if (slot is null)
            return OuterVariable(true, path, layout.offsetOf(variable), false);
        return OuterVariable(
            true, path, slot.offset, slot.isRef || slot.isReturnPlace);
    }

    // Whether `variable` lives in the closure of the running function.
    package bool inOwnClosure(VarDeclaration variable) {
        return _layout.closure != size_t.max
            && closureLayoutOf(_function).hasSlot(variable);
    }

    package bool isRefStorage(VarDeclaration variable) {
        auto owner = outerFunctionOf(variable);
        if (owner !is null && functionNeedsClosure(owner)) {
            const closure = closureLayoutOf(owner);
            if (closure.hasSlot(variable))
                return closure.slotOf(variable).isRef;
        }

        if (auto slot = _layout.slotOf(variable))
            return slot.isRef;

        return owner !is null && layoutOf(owner).isRef(variable);
    }

    // As above, for a caller that already has the `Declaration` in hand
    // rather than a `VarExp` naming it - `SymOffExp`/`AddrExp` reach a
    // variable's storage the same way a read does, just to take its
    // address instead of copying its bytes, so this is the one place both
    // paths resolve a name to a slot.
    private ubyte* slotOf(Declaration declaration) {
        import snakebite.native.value: checkedLoadIntegral;

        auto variable = declaration.isVarDeclaration;
        if (variable is null)
            internalFailure("function and TypeInfo addresses are `SymOffExp`s and "
                ~ "the storage resolver sends only variables here");

        if (variable.isDataseg)
            return staticSlotOf(variable);

        countForeignNameLookup;

        // A parameter or local of the currently executing function itself
        // is the common case, and the only one a non-nested function ever
        // has. A variable in a function's closure is checked first because
        // dmd moved it out of the activation frame; all other variables use
        // the frame or context chain below.
        auto owner = outerFunctionOf(variable);
        if (owner !is null && functionNeedsClosure(owner)) {
            auto context = contextOf(owner);
            const closure = closureLayoutOf(owner);
            if (closure.hasSlot(variable)) {
                const slot = closure.slotOf(variable);
                auto result = context + slot.offset;
                if (slot.isRef)
                    return cast(ubyte*) checkedLoadIntegral(
                        result, size_t.sizeof, false);
                return result;
            }
        }

        auto base = _frameBase;
        auto layout = _layout;
        auto slot = layout.slotOf(variable);
        if (slot is null) {
            if (owner is null)
                internalFailure("a local variable has an enclosing function");

            base = contextOf(owner);
            layout = layoutOf(owner);
            slot = layout.slotOf(variable);
        }

        if (slot is null)
            return base + layout.offsetOf(variable);

        auto address = base + slot.offset;

        // A `ref` variable's own slot holds the address of the referenced
        // storage, not the storage itself. Reading through it once more here,
        // the one place every read, write and address-of a variable resolves
        // its slot, makes a reach of the variable reach its target instead.
        if (slot.isRef || slot.isReturnPlace)
            return cast(ubyte*) checkedLoadIntegral(
                address, size_t.sizeof, false);

        return address;
    }

    extern(D) private ubyte* staticSlotOf(VarDeclaration variable) {
        version(unittest) ++_staticLookups;
        return cast(ubyte*) _nativeData.storageOf(variable).ptr;
    }

    // Runs a local's initializer into the frame slot `layoutOf` already
    // gave it. `long sum = 0;` is a `DeclarationExp` here.
    protected override void visitDeclaration(DeclarationExp expression) {
        import snakebite.language.layout.variables: forEachRuntimeVariable;

        forEachRuntimeVariable(expression.declaration, (variable) {
            initializeDeclaredVariable(variable, expression);
        });
    }

    private void initializeDeclaredVariable(
        VarDeclaration variable, DeclarationExp expression,
    ) {
        // A data-segment variable is initialised once, when the guest
        // first reaches it, not every time its declaration executes.
        if (variable.isDataseg)
            return;

        // `T value = void` requests storage without initialization. The
        // frame slot already exists, so executing this declaration performs
        // no write. Code must assign any bytes it reads, as in compiled D.
        if (variable._init is null || variable._init.isVoidInitializer !is null)
            return;

        auto expInitializer = variable._init.isExpInitializer;
        assert(expInitializer !is null,
            "a runtime variable initializer is an expression initializer");

        bool retains;
        auto slot = storageOf(variable, &retains);

        if (initializerRunsForEffect(expInitializer, variable)) {
            initialize(variable, expression, slot, retains, {
                runForEffect(expInitializer.exp);
            });
            return;
        }

        auto value = initializerValueOf(expInitializer);
        initialize(variable, expression, slot, retains, {
            if (isRefStorage(variable)) {
                import snakebite.native.value: checkedStoreIntegral;

                checkedStoreIntegral(slot, cast(size_t) addressOf(value),
                    size_t.sizeof);
            } else
                evaluate(value, variable.type, slot);
        });
    }

    extern(D) private void initialize(
        VarDeclaration variable,
        DeclarationExp expression,
        ubyte* slot,
        in bool retains,
        scope void delegate() evaluate,
    ) {
        if (retains)
            _temporaries.initializeRetaining(
                variable, expression, slot, evaluate);
        else
            _temporaries.initialize(variable, expression, slot, evaluate);
    }

    protected override void visitUnloweredConstruct(ConstructExp expression) {
        assign(expression);
    }

    // Assignment is an expression: it yields the value it assigned. A
    // struct right side needs scratch storage so evaluating a literal does
    // not clear an aliased target before all of its fields are read.
    // `_facts` is the target's facts here: dmd's semantic pass wraps an
    // assignment feeding a wider destination in a cast of its own, which is
    // a node this interpreter refuses rather than one it reaches this code
    // with.
    protected override void visitUnloweredAssign(AssignExp expression) {
        assign(expression);
    }

    override void visit(BlitExp expression) {
        assign(expression);
    }

    private void* assign(AssignExp expression) {
        return addressOf(expression);
    }

    private void* assignAt(AssignExp expression, void* target) {
        import core.stdc.string: memcpy;
        import snakebite.language.storage.lifetime: executeAssignment;
        import snakebite.native.value: checkedLoadIntegral, checkedStoreIntegral;

        const isConstruct = expression.isConstructExp !is null;

        if (auto dot = expression.e1.isDotVarExp) {
            auto field = dot.var.isVarDeclaration;
            if (field !is null && field.isBitFieldDeclaration !is null) {
                const valueFacts = factsOf(expression.e2.type);
                auto scratch = _frames.push(valueFacts.size,
                    valueFacts.alignment);
                evaluate(expression.e2, expression.e2.type,
                    valueFacts, scratch.base);
                const result = checkedLoadIntegral(
                    scratch.base, valueFacts.size, !valueFacts.isUnsigned);
                auto unit = bitfieldUnitAt(field, target);
                storeBitfieldAt(field, unit, result);
                checkedStoreIntegral(_place, bitfieldValueAtPlace(field, unit),
                    _facts.size);
                return _place;
            }
        }

        executeAssignment!(void*)(isConstruct, target, _facts.size,
            _facts.alignment,
            (size, alignment) => cast(void*) _temporaries.reserveValue(
                size, cast(uint) alignment),
            (value) { evaluate(expression.e2, _type, _facts, value); },
            (value) { memcpy(target, value, _facts.size); });
        if (_place !is null)
            memcpy(_place, target, _facts.size);
        return target;
    }

    // A scalar slice assignment evaluates the right side once before any
    // destination element is overwritten: `a[] = a[0]` fills every element
    // with the old first value. DMD marks this shape with `blockAssign`,
    // including the static-array initialization lowering that reaches it as
    // a `T[]` slice despite the underlying storage being a `T[N]`.
    private void* assignSliceScalar(AssignExp expression, void* target) {
        import core.stdc.string: memcpy;
        import snakebite.native.value:
            arrayLengthOffset, arrayPointerOffset, checkedLoadIntegral;

        const elementFacts = factsOf(_type.nextOf);

        auto destination = _frames.push(_facts.size, _facts.alignment);
        // `addressOf` has already evaluated the slice bounds and left its
        // descriptor at `target`. Reuse that value so each bound runs once.
        memcpy(destination.base, target, _facts.size);
        auto value = _frames.push(elementFacts.size, elementFacts.alignment);
        evaluate(
            expression.e2, expression.e2.type, elementFacts, value.base,
        );

        const length = checkedLoadIntegral(
            destination.base + arrayLengthOffset, size_t.sizeof, false);
        auto element = *cast(ubyte**) (
            destination.base + arrayPointerOffset);
        foreach (_; 0 .. length) {
            memcpy(element, value.base, elementFacts.size);
            element += elementFacts.size;
        }

        memcpy(_place, destination.base, _facts.size);
        return destination.base;
    }

    // `a[] = b[]`: both sides are evaluated as ordinary dynamic-array
    // values first. The length and overlap check follows the program's
    // flags the way any bounds check does, and what it raises is
    // `RangeError`.
    private void* assignSlice(AssignExp expression, void* target) {
        import core.stdc.string: memcpy;
        import snakebite.language.checks: boundsPlanOf;
        import snakebite.native.value: copyUnchecked, slicesConform;

        auto destination = _frames.push(_facts.size, _facts.alignment);
        // `addressOf` has already evaluated the slice bounds and left its
        // descriptor at `target`. Reuse that value so each bound runs once.
        memcpy(destination.base, target, _facts.size);
        auto source = _frames.push(_facts.size, _facts.alignment);
        evaluate(expression.e2, _type, _facts, source.base);

        const elementSize = factsOf(_type.nextOf).size;
        auto to = *cast(void[]*) destination.base;
        auto from = *cast(void[]*) source.base;
        const plan = boundsPlanOf(_program.checks, _function);
        if (plan.kind != FailurePlan.Kind.ignore
                && !slicesConform(to, from, elementSize))
            failArrayBounds(BoundsCheck.sliceCopy, expression.loc, null);

        copyUnchecked(to, from, elementSize);

        memcpy(_place, destination.base, _facts.size);
        return destination.base;
    }

    // The address of the storage `target` names: a variable's own slot
    // (through a `ref` parameter's indirection, if it is one - see
    // `slotOf`), the address a pointer currently holds for `*p`, whichever
    // branch a `ref`-typed `cond ? a : b` took, or the address a `ref`-
    // returning call hands back. An assignment's left side and a `ref`
    // argument's binding both need exactly this - "where does this
    // lvalue live" - so both come here rather than each walking the same
    // handful of node kinds on their own.
    private struct StorageAdapter {
        Evaluator evaluator;

        public void* storageThis(ThisExp expression) {
            return cast(void*) evaluator.thisValueOf(expression);
        }

        public void* storageSuper(SuperExp expression) {
            return storageThis(cast(ThisExp) expression);
        }

        public void* storageVariable(VarExp expression) {
            return evaluator.slotOf(expression);
        }

        public void* storageReferenceInit(AssignExp expression) {
            auto variable = expression.e1.isVarExp;
            auto declaration = variable is null
                ? null : variable.var.isVarDeclaration;
            assert(declaration !is null,
                "reference construction targets a variable declaration");

            import snakebite.native.value: checkedStoreIntegral;

            // DMD marks reference construction separately from ordinary
            // assignment. Keep the declaration's own slot, rather than
            // resolving it through the reference it does not hold yet.
            auto target = evaluator.storageOf(declaration);
            auto source = evaluator.addressOf(expression.e2);
            checkedStoreIntegral(target, cast(size_t) source, size_t.sizeof);
            return source;
        }

        public void* storagePointer(PtrExp expression) {
            static if (nullChecks) {
                // `auto`: the type of what `asPointer` returns.
                auto pointer = evaluator.asPointer(expression.e1);
                evaluator.checkNotNull(pointer, expression.loc);
                return pointer;
            } else
                return evaluator.asPointer(expression.e1);
        }

        public void storageEffect(Expression expression) {
            evaluator.runForEffect(expression);
        }

        public extern(D) void* storageConditional(
            CondExp expression,
            scope void* delegate(Expression) resolve,
        ) {
            return resolve(FullExpressionScope.lvalueOf(
                evaluator.truthOf(expression.econd)
                    ? expression.e1 : expression.e2));
        }

        public void* storageStructLiteral(StructLiteralExp expression) {
            return evaluator.structLiteralAddress(expression);
        }

        public void* storageSlice(SliceExp expression) {
            import snakebite.language.storage.resolver: planSlice;

            if (planSlice(expression).yieldsStaticArray)
                return evaluator.sliceView(expression).pointer;
            return storageValue(expression);
        }

        public void* storageLowered(Expression expression) {
            const facts = evaluator.factsOf(expression.type);
            auto temporary = evaluator._temporaries.reserveValue(
                facts.size, facts.alignment);
            evaluator.evaluate(expression, expression.type, facts, temporary);
            return temporary;
        }

        public void storagePlainAssignment(
            AssignExp expression, void* target,
        ) {
            auto savedType = evaluator._type;
            auto savedFacts = evaluator._facts;
            auto savedPlace = evaluator._place;
            scope(exit) {
                evaluator._type = savedType;
                evaluator._facts = savedFacts;
                evaluator._place = savedPlace;
            }

            evaluator._type = expression.type;
            evaluator._facts = evaluator.factsOf(expression.type);
            evaluator.assignAt(expression, target);
        }

        public void storageSliceFill(AssignExp expression, void* target) {
            sliceAssignment!(Evaluator.assignSliceScalar)(expression, target);
        }

        public void storageSliceCopy(AssignExp expression, void* target) {
            sliceAssignment!(Evaluator.assignSlice)(expression, target);
        }

        private void sliceAssignment(alias assign)(
            AssignExp expression, void* target,
        ) {
            auto savedType = evaluator._type;
            auto savedFacts = evaluator._facts;
            auto savedPlace = evaluator._place;
            scope(exit) {
                evaluator._type = savedType;
                evaluator._facts = savedFacts;
                evaluator._place = savedPlace;
            }

            evaluator._type = expression.type;
            evaluator._facts = evaluator.factsOf(expression.type);
            __traits(child, evaluator, assign)(expression, target);
        }

        public void storageCompoundAssignment(
            BinAssignExp expression, void* target,
        ) {
            auto savedType = evaluator._type;
            auto savedFacts = evaluator._facts;
            auto savedPlace = evaluator._place;
            scope(exit) {
                evaluator._type = savedType;
                evaluator._facts = savedFacts;
                evaluator._place = savedPlace;
            }

            evaluator._type = expression.type;
            evaluator._facts = evaluator.factsOf(expression.type);
            // The caller wants the target's address, not the value of the
            // expression, so the value has a scratch place of its own: the
            // enclosing place may be null.
            auto scratch = evaluator._frames.push(
                evaluator._facts.size, evaluator._facts.alignment);
            evaluator._place = scratch.base;
            evaluator.storeCompoundAt(expression, target);
        }

        public void storageCatAssignment(
            CatAssignExp expression, void* target,
        ) {
            evaluator.runForEffect(expression);
        }

        public void* storageReferenceCall(CallExp expression) {
            return evaluator.refCallAddress(expression);
        }

        public void* storageValueCall(CallExp expression) {
            return evaluator.valueCallAddress(expression);
        }

        public void* storageDelegateWord(void* base, in size_t offset) {
            return cast(ubyte*) base + offset;
        }

        public void* storageArrayLength(
            ArrayLengthExp expression, void* base,
        ) {
            import snakebite.native.value: arrayLengthOffset;
            return cast(ubyte*) base + arrayLengthOffset;
        }

        public size_t storageDynamicIndexLength(
            IndexExp expression, void* base,
        ) {
            import snakebite.native.value:
                arrayLengthOffset, checkedLoadIntegral;

            return checkedLoadIntegral(
                cast(ubyte*) base + arrayLengthOffset,
                size_t.sizeof,
                false,
            );
        }

        public size_t storageStaticIndexLength(IndexExp expression) {
            return cast(size_t) expression.e1.type.baseType.isTypeSArray
                .dim.integerValue;
        }

        public void* storageIndexValue(
            IndexExp expression, size_t length,
        ) {
            import snakebite.native.value: checkedStoreIntegral;

            auto value = evaluator._temporaries.reserveValue(
                size_t.sizeof, size_t.alignof);
            checkedStoreIntegral(value, evaluator.indexOf(expression, length),
                size_t.sizeof);
            return value;
        }

        public void storageIndexBounds(
            IndexExp expression, void* index, size_t length,
        ) {
            import snakebite.native.value: checkedLoadIntegral;

            const value = checkedLoadIntegral(index, size_t.sizeof, false);
            if (value < length)
                return;

            evaluator.failArrayBounds(
                BoundsCheck.index, expression.loc,
                [cast(const(void)*) index,
                    cast(const(void)*) &length],
            );
        }

        public void* storagePointerIndexBase(
            IndexExp expression, void* base,
        ) {
            import snakebite.native.value: checkedLoadIntegral;

            return cast(void*) checkedLoadIntegral(base, size_t.sizeof, false);
        }

        public void* storagePointerIndexValue(IndexExp expression) {
            return storageIndexValue(expression, 0);
        }

        public void* storageDynamicIndex(
            IndexExp expression, void* base, void* index,
        ) {
            import snakebite.native.value:
                arrayPointerOffset, checkedLoadIntegral;

            const stride =
                evaluator.factsOf(expression.e1.type.baseType.nextOf).size;
            const value = checkedLoadIntegral(index, size_t.sizeof, false);
            auto elements = cast(ubyte*) checkedLoadIntegral(
                cast(ubyte*) base + arrayPointerOffset,
                size_t.sizeof,
                false,
            );
            return elements + value * stride;
        }

        public void* storageStaticIndex(
            IndexExp expression, void* base, void* index,
        ) {
            import snakebite.native.value: checkedLoadIntegral;

            const stride =
                evaluator.factsOf(expression.e1.type.baseType.nextOf).size;
            const value = checkedLoadIntegral(index, size_t.sizeof, false);
            return cast(ubyte*) base + value * stride;
        }

        public void* storagePointerIndex(
            IndexExp expression, void* pointer, void* index,
        ) {
            import snakebite.native.value: checkedLoadIntegral;

            const stride =
                evaluator.factsOf(expression.e1.type.baseType.nextOf).size;
            const value = checkedLoadIntegral(index, size_t.sizeof, false);
            return cast(ubyte*) pointer + value * stride;
        }

        public void* storageField(DotVarExp expression) {
            auto field = expression.var.isVarDeclaration;
            assert(field !is null, "a field address names a variable");
            return cast(ubyte*) evaluator.fieldBaseAddress(expression.e1)
                + field.offset;
        }

        // The generic fallback for any expression `StorageResolver.resolve`
        // does not otherwise recognise - any slice (`storageSlice`), and
        // any rvalue with no storage of its own yet, `ArrayLiteralExp`
        // included: dmd's own typesafe variadic packing (`dmd.
        // expressionsem.functionParameters`, issue #334 step 6) slices a
        // fresh `ArrayLiteralExp` of static-array type directly (`T
        // t...`), with no hidden variable declaration of its own the way
        // a named local would have one, so `visit(SliceExp)`'s own
        // whole-static-array-slice case reaches here asking for that
        // literal's own address. Evaluating it here, into a fresh
        // temporary, then handing back that temporary's own address, is
        // what supplies one. `_temporaries.reserveValue`, not `_frames.
        // push` (`valueCallAddress`'s own doc has the same reasoning):
        // `push` hands back a `Frame` whose own destructor pops the
        // reservation the moment that local `Frame` goes out of scope -
        // here, at this very function's own return, before the caller
        // this address is for ever reads it - while `reserveValue`'s
        // storage stays live until the enclosing full expression releases
        // it, the same lifetime a callee reading a typesafe variadic
        // parameter throughout its own body, after nested calls of its
        // own, needs.
        public void* storageValue(Expression expression) {
            const facts = evaluator.factsOf(expression.type);
            auto temporary = evaluator._temporaries.reserveValue(
                facts.size, facts.alignment);
            evaluator.evaluate(expression, expression.type, facts, temporary);
            return temporary;
        }
    }

    private struct SymbolAddressAdapter {
        Evaluator evaluator;

        public void* symbolAddress(SymOffExp expression) {
            import snakebite.language.storage.resolver: typeInfoObjectOf;

            if (auto function_ = expression.var.isFuncDeclaration)
                return evaluator.callableAddress(function_, 0);

            if (auto typeInfo = expression.var.isTypeInfoDeclaration)
                return cast(void*) evaluator.ready(typeInfoObjectOf(
                    typeInfo, *evaluator._runtimeTypes));

            auto variable = expression.var.isVarDeclaration;
            assert(variable !is null,
                "a non-special symbol address names a variable");
            return evaluator.slotOf(variable);
        }

        public void* addSymbolOffset(
            in void* address,
            in long offset,
        ) {
            return cast(void*) (cast(ubyte*) address + offset);
        }
    }

    private void* addressOf(Expression target) {
        import snakebite.language.storage.resolver: StorageResolver;

        return StorageResolver!(void*, StorageAdapter)(StorageAdapter(this))
            .resolve(target);
    }

    override void visit(AddAssignExp expression) {
        storeAssignExp!"+"(expression);
    }

    override void visit(MinAssignExp expression) {
        storeAssignExp!"-"(expression);
    }

    override void visit(MulAssignExp expression) {
        storeAssignExp!"*"(expression);
    }

    override void visit(DivAssignExp expression) {
        storeAssignExp!"/"(expression);
    }

    override void visit(ModAssignExp expression) {
        storeAssignExp!"%"(expression);
    }

    override void visit(AndAssignExp expression) {
        storeAssignExp!"&"(expression);
    }

    override void visit(OrAssignExp expression) {
        storeAssignExp!"|"(expression);
    }

    override void visit(XorAssignExp expression) {
        storeAssignExp!"^"(expression);
    }

    override void visit(ShlAssignExp expression) {
        storeAssignExp!"<<"(expression);
    }

    override void visit(ShrAssignExp expression) {
        storeAssignExp!">>"(expression);
    }

    override void visit(UshrAssignExp expression) {
        storeAssignExp!">>>"(expression);
    }

    private void storeCompoundAt(BinAssignExp expression, void* target) {
        if (expression.isAddAssignExp) return storeAssignExp!("+")(
            expression, target);
        if (expression.isMinAssignExp) return storeAssignExp!("-")(
            expression, target);
        if (expression.isMulAssignExp) return storeAssignExp!("*")(
            expression, target);
        if (expression.isDivAssignExp) return storeAssignExp!("/")(
            expression, target);
        if (expression.isModAssignExp) return storeAssignExp!("%")(
            expression, target);
        if (expression.isAndAssignExp) return storeAssignExp!("&")(
            expression, target);
        if (expression.isOrAssignExp) return storeAssignExp!("|")(
            expression, target);
        if (expression.isXorAssignExp) return storeAssignExp!("^")(
            expression, target);
        if (expression.isShlAssignExp) return storeAssignExp!("<<")(
            expression, target);
        if (expression.isShrAssignExp) return storeAssignExp!(">>")(
            expression, target);
        if (expression.isUshrAssignExp) return storeAssignExp!(">>>")(
            expression, target);
    }

    // The target is looked up once, not once to read and again to write. DMD
    // reads a promoted floating target before its right side; same-width and
    // integral assignments keep the ordinary right-side-first order.
    //
    // `extern(D)`: a string template parameter has no C++ mangling.
    private extern(D) void storeAssignExp(string op)(
        BinAssignExp expression, void* resolvedTarget = null,
    ) {
        import core.stdc.string: memcpy;
        import snakebite.language.operators.arithmetic: ArithmeticPlan, arithmeticPlan;
        import std.conv: text;

        const plan = arithmeticPlan(expression);
        with (ArithmeticPlan.Kind) final switch (plan.kind) {
            case integral, pointerOffset:
                return storeIntegralAssign!op(expression, resolvedTarget);

            case floating:
                static if (op == "+" || op == "-" || op == "*" || op == "/"
                        || op == "%")
                    return storeFloatingAssign!op(expression, resolvedTarget);
                else
                    internalFailure(text("`", expression.toString, "`: dmd ",
                        "rejects bitwise and shift operators on floating ",
                        "operands"));

            case complex:
                static if (op == "+" || op == "-" || op == "*" || op == "/"
                        || op == "%")
                    return storeComplexAssign!op(
                        expression, plan, resolvedTarget);
                else
                    internalFailure(text("`", expression.toString, "`: dmd ",
                        "rejects bitwise and shift operators on complex ",
                        "operands"));

            case vector: {
                auto target = resolvedTarget is null
                    ? addressOf(expression.e1) : resolvedTarget;
                auto step = _frames.push(plan.facts.size, plan.facts.alignment);
                evaluate(expression.e2, expression.e2.type, plan.facts,
                    step.base);
                vectorLanes!op(target, target, step.base, plan, expression);
                memcpy(_place, target, plan.facts.size);
                return;
            }

            case pointerDifference:
                internalFailure(text("`", expression.toString, "`: `-=` cannot ",
                    "store a pointer difference in a pointer"));
        }
    }

    private extern(D) void storeFloatingAssign(string op)(
        BinAssignExp expression, void* resolvedTarget,
    ) {
        import snakebite.language.operators.arithmetic: ArithmeticPlan;
        import snakebite.language.operators.compound: readsTargetFirst;
        import snakebite.language.operators.compound: compoundTarget;
        import snakebite.native.value: loadFloating, storeFloating;

        auto target_ = compoundTarget(expression);
        auto target = resolvedTarget;
        if (target is null)
            target = addressOf(target_);

        const targetFacts = factsOf(target_.type);
        // Only an integral target crosses kind under a floating operation.
        if (targetFacts.isIntegral)
            return storeConvertedFloatingAssign!op(
                expression, target_, target);

        const operationFacts = factsOf(expression.e1.type);
        const targetFirst = readsTargetFirst(ArithmeticPlan.Kind.floating,
            false, targetFacts.size, operationFacts.size);
        real current;
        if (targetFirst)
            current = loadFloating(target, targetFacts.size);
        const step = asFloating(expression.e2);
        if (!targetFirst)
            current = loadFloating(target, targetFacts.size);
        const result = floatingResult!op(current, step, operationFacts.size);

        storeFloating(target, result, targetFacts.size);
        storeFloating(_place, loadFloating(target, targetFacts.size),
            _facts.size);
    }

    // An integral target under a floating operation: the target is read
    // converted to the type the operation runs in, and the result is
    // converted back.
    private extern(D) void storeConvertedFloatingAssign(string op)(
        BinAssignExp expression, Expression target_, void* target,
    ) {
        import snakebite.language.operators.casts: layoutOf;
        import snakebite.language.operators.compound: compoundConversion;
        import snakebite.native.value: checkedLoadIntegral, checkedStoreIntegral;
        import snakebite.native.value: applyCast, loadFloating, storeFloating;

        const conversion = compoundConversion(expression);
        const targetFacts = factsOf(target_.type);
        const precision = conversion.load.destFacts.size;
        auto field = target_.isDotVarExp is null
            ? null : target_.isDotVarExp.var.isVarDeclaration;
        auto bitfield = field is null || field.isBitFieldDeclaration is null
            ? null : field;

        align(size_t.alignof) ubyte[size_t.sizeof] stored = void;
        align(real.alignof) ubyte[real.sizeof] operation = void;
        void loadTarget() {
            if (bitfield is null)
                stored[0 .. targetFacts.size] =
                    (cast(ubyte*) target)[0 .. targetFacts.size];
            else
                checkedStoreIntegral(stored.ptr,
                    bitfieldValueAtPlace(bitfield, target),
                    targetFacts.size);
            applyCast(layoutOf(conversion.load), stored.ptr, operation.ptr);
        }

        if (conversion.readsTargetFirst)
            loadTarget;
        const step = asFloating(expression.e2);
        if (!conversion.readsTargetFirst)
            loadTarget;
        storeFloating(operation.ptr,
            floatingResult!op(
                loadFloating(operation.ptr, precision), step, precision),
            precision);
        applyCast(layoutOf(conversion.store), operation.ptr, stored.ptr);

        if (bitfield is null) {
            (cast(ubyte*) target)[0 .. targetFacts.size] =
                stored[0 .. targetFacts.size];
            checkedStoreIntegral(_place,
                checkedLoadIntegral(
                    stored.ptr, targetFacts.size, !targetFacts.isUnsigned),
                _facts.size);
        } else {
            storeBitfieldAt(bitfield, target,
                checkedLoadIntegral(
                    stored.ptr, targetFacts.size, !targetFacts.isUnsigned));
            checkedStoreIntegral(_place, bitfieldValueAtPlace(bitfield, target),
                _facts.size);
        }
    }

    // As `storeFloatingAssign`, for both halves of a complex target.
    private extern(D) void storeComplexAssign(string op)(
        BinAssignExp expression,
        in imported!"snakebite.language.operators.arithmetic".ArithmeticPlan plan,
        void* resolvedTarget,
    ) {
        import snakebite.language.operators.compound: readsTargetFirst;
        import snakebite.language.operators.compound: compoundTarget;
        import snakebite.native.value: applyComplex;

        auto target_ = compoundTarget(expression);
        auto target = resolvedTarget is null
            ? addressOf(target_) : resolvedTarget;
        const targetFacts = factsOf(target_.type);
        const partSize = plan.facts.size / 2;
        align(real.alignof) ubyte[2 * real.sizeof] current = void;
        align(real.alignof) ubyte[2 * real.sizeof] step = void;
        const mixedPromotion = readsTargetFirst(
            plan.kind, false, targetFacts.size, plan.facts.size);
        if (mixedPromotion)
            convertComplex(current.ptr, partSize, target, targetFacts.size / 2);
        evaluate(expression.e2, expression.e2.type,
            factsOf(expression.e2.type), step.ptr);
        if (!mixedPromotion)
            convertComplex(current.ptr, partSize, target, targetFacts.size / 2);
        applyComplex!(complexOperation!op)(current.ptr, current.ptr, step.ptr,
            plan.operands, partSize);

        convertComplex(target, targetFacts.size / 2, current.ptr, partSize);
        convertComplex(_place, _facts.size / 2, target, targetFacts.size / 2);
    }

    private extern(D) void storeIntegralAssign(string op)(
        BinAssignExp expression, void* resolvedTarget,
    ) {
        import snakebite.language.operators.shifts: shiftPlan;
        import snakebite.language.operators.compound: compoundTarget;
        import snakebite.native.value: checkedLoadIntegral, checkedStoreIntegral;

        auto target_ = compoundTarget(expression);
        const targetFacts = factsOf(target_.type);
        // The operation has the width and signedness of the common type dmd
        // gave `e1`, which is wider than a narrow target and unsigned for an
        // `int /= uint`.
        const operationFacts = factsOf(expression.e1.type);
        auto arithmeticFacts = TypeFacts(operationFacts.size,
            targetFacts.alignment, true, operationFacts.isUnsigned);
        bool signExtend = !targetFacts.isUnsigned;
        enum isShift = op == "<<" || op == ">>" || op == ">>>";
        static if (isShift) {
            const shift = shiftPlan(expression);
            signExtend = shift.signExtend;
        }
        auto target = resolvedTarget;
        if (target is null)
            target = addressOf(expression.e1);

        // A narrow target (`ubyte`, `short`, ...) arrives wrapped in the
        // `CastExp` dmd's `integralPromotions` adds for the operation
        // itself; the field behind it is what is stored to.
        if (auto dot = target_.isDotVarExp) {
            auto field = dot.var.isVarDeclaration;
            if (field !is null && field.isBitFieldDeclaration !is null) {
                const stepFacts = factsOf(expression.e2.type);
                const step = asIntegral(expression.e2, stepFacts);
                auto unit = bitfieldUnitAt(field, target);
                const fieldValue = bitfieldValueAtPlace(field, unit);
                const current = signExtend
                    ? fieldValue
                    : fieldValue & (ulong.max >> (64 - 8 * targetFacts.size));
                static if (isShift)
                    const result = shifted(current, step, shift);
                else
                    const result = combine!op(
                        current, step, arithmeticFacts, stepFacts);
                storeBitfieldAt(field, unit, result);
                checkedStoreIntegral(_place, bitfieldValueAtPlace(field, unit),
                    _facts.size);
                return;
            }
        }

        const stepFacts = factsOf(expression.e2.type);
        const step = asIntegral(expression.e2, stepFacts);
        const current = checkedLoadIntegral(target, targetFacts.size, signExtend);
        static if (isShift)
            const result = shifted(current, step, shift);
        else
            const result = combine!op(
                current, step, arithmeticFacts, stepFacts);

        checkedStoreIntegral(target, result, targetFacts.size);
        checkedStoreIntegral(
            _place,
            checkedLoadIntegral(target, targetFacts.size, !targetFacts.isUnsigned),
            _facts.size,
        );
    }

    override void visit(PostExp expression) {
        import snakebite.language.operators.arithmetic: ArithmeticPlan, arithmeticPlan;
        import std.conv: text;

        const plan = arithmeticPlan(expression);
        with (ArithmeticPlan.Kind) final switch (plan.kind) {
            case integral:
                return storeIntegralPost(expression, plan.facts);
            case floating:
                return storeFloatingPost(expression, plan.facts);
            case pointerOffset:
                return storePointerPost(expression, plan.facts);
            case complex:
                return storeComplexPost(expression, plan);
            case vector:
                return storeVectorPost(expression, plan);
            case pointerDifference:
                internalFailure(text("`", expression.toString, "`: a postfix ",
                    "`++`/`--` has the type of its operand"));
        }
    }

    private void storePointerPost(PostExp expression, in TypeFacts facts) {
        import snakebite.native.value: checkedStoreIntegral;

        const target = addressOf(expression.e1);
        const current = asPointer(expression.e1);
        // dmd's own AST does not scale a postfix `++`/`--` step for an
        // enum of a pointer, so the step comes from the pointee size, not
        // from `e2`.
        const elementSize =
            factsOf(expression.e1.type.baseType.nextOf).size;
        const changed = expression.op == EXP.plusPlus
            ? cast(ubyte*) current + elementSize
            : cast(ubyte*) current - elementSize;

        checkedStoreIntegral(_place, cast(size_t) current, _facts.size);
        checkedStoreIntegral(cast(void*) target, cast(size_t) changed, facts.size);
    }

    private void storeFloatingPost(PostExp expression, in TypeFacts facts) {
        import snakebite.native.value: loadFloating, storeFloating;

        auto target = addressOf(expression.e1);
        const current = loadFloating(target, facts.size);
        const step = asFloating(expression.e2);
        const changed = expression.op == EXP.plusPlus
            ? floatingResult!"+"(current, step, facts.size)
            : floatingResult!"-"(current, step, facts.size);

        storeFloating(target, changed, facts.size);
        storeFloating(_place, current, _facts.size);
    }

    private void storeComplexPost(
        PostExp expression,
        in imported!"snakebite.language.operators.arithmetic".ArithmeticPlan plan,
    ) {
        import core.stdc.string: memcpy;
        import snakebite.native.value: applyComplex, ComplexOperation;

        auto target = addressOf(expression.e1);
        align(real.alignof) ubyte[2 * real.sizeof] step = void;
        evaluate(expression.e2, expression.e2.type, plan.facts, step.ptr);
        memcpy(_place, target, plan.facts.size);
        const partSize = plan.facts.size / 2;
        if (expression.op == EXP.plusPlus)
            applyComplex!(ComplexOperation.add)(target, target, step.ptr,
                plan.operands, partSize);
        else
            applyComplex!(ComplexOperation.subtract)(target, target, step.ptr,
                plan.operands, partSize);
    }

    private void storeVectorPost(
        PostExp expression,
        in imported!"snakebite.language.operators.arithmetic".ArithmeticPlan plan,
    ) {
        import core.stdc.string: memcpy;

        auto target = addressOf(expression.e1);
        auto step = _frames.push(plan.facts.size, plan.facts.alignment);
        evaluate(expression.e2, expression.e2.type, plan.facts, step.base);
        memcpy(_place, target, plan.facts.size);
        if (expression.op == EXP.plusPlus)
            vectorLanes!"+"(target, target, step.base, plan, expression);
        else
            vectorLanes!"-"(target, target, step.base, plan, expression);
    }

    // `left op right` lane by lane into `result`, which may be `left`.
    private extern(D) void vectorLanes(string op)(
        void* result, in void* left, in void* right,
        in imported!"snakebite.language.operators.arithmetic".ArithmeticPlan plan,
        Expression expression,
    ) {
        import snakebite.language.operators.arithmetic: ArithmeticPlan;
        import snakebite.native.value: checkedLoadIntegral, checkedStoreIntegral;
        import snakebite.native.value: loadFloating, storeFloating;
        import std.conv: text;

        const laneSize = plan.laneFacts.size;
        foreach (i; 0 .. plan.facts.size / laneSize) {
            const offset = i * laneSize;
            auto a = cast(const(ubyte)*) left + offset;
            auto b = cast(const(ubyte)*) right + offset;
            auto lane = cast(ubyte*) result + offset;
            with (ArithmeticPlan.Kind) final switch (plan.laneKind) {
                case integral: {
                    const signed = !plan.laneFacts.isUnsigned;
                    const x = checkedLoadIntegral(a, laneSize, signed);
                    const y = checkedLoadIntegral(b, laneSize, signed);
                    checkedStoreIntegral(lane, combine!op(x, y, plan.laneFacts,
                        plan.laneFacts), laneSize);
                    break;
                }
                case floating:
                    static if (op == "+" || op == "-" || op == "*"
                            || op == "/" || op == "%")
                        storeFloating(lane, floatingResult!op(
                            loadFloating(a, laneSize),
                            loadFloating(b, laneSize), laneSize), laneSize);
                    else
                        internalFailure(text("`", expression.toString, "`: dmd ",
                            "rejects bitwise operators on floating lanes"));
                    break;
                case complex, pointerOffset, pointerDifference, vector:
                    internalFailure(text("`", expression.toString, "` has a lane ",
                        "that is neither integral nor floating"));
            }
        }
    }

    private void storeIntegralPost(PostExp expression, in TypeFacts facts) {
        import snakebite.native.value: checkedLoadIntegral, checkedStoreIntegral;

        if (auto dot = expression.e1.isDotVarExp) {
            auto field = dot.var.isVarDeclaration;
            if (field !is null && field.isBitFieldDeclaration !is null) {
                auto base = fieldBaseAddress(dot.e1);
                const current = bitfieldValueAt(base, field);
                const step = asIntegral(expression.e2);
                const changed = expression.op == EXP.plusPlus
                    ? current + step : current - step;
                checkedStoreIntegral(_place, current, _facts.size);
                storeBitfieldAt(field,
                    cast(ubyte*) base + bitfieldPlanOf(field).offset, changed);
                return;
            }
        }

        auto target = addressOf(expression.e1);
        const step = asIntegral(expression.e2);
        const current = checkedLoadIntegral(target, facts.size, !facts.isUnsigned);
        const changed = expression.op == EXP.plusPlus
            ? current + step
            : current - step;

        checkedStoreIntegral(target, changed, facts.size);
        checkedStoreIntegral(_place, current, _facts.size);
    }

    override void visit(NotExp expression) {
        import snakebite.native.value: checkedStoreIntegral;

        checkedStoreIntegral(_place, truthOf(expression.e1) ? 0 : 1, _facts.size);
    }

    protected override void visitComparison(
        CmpExp expression, in ComparisonPlan plan,
    ) {
        with (EXP) switch (expression.op) {
            case lessThan: return storeCmpExp!"<"(expression, plan);
            case lessOrEqual: return storeCmpExp!"<="(expression, plan);
            case greaterThan: return storeCmpExp!">"(expression, plan);
            case greaterOrEqual: return storeCmpExp!">="(expression, plan);
            default: internalFailure();
        }
    }

    // An ordering answers differently depending on how the operands were
    // read, so both are read with the signedness their own types give and
    // the comparison is then made in the one signedness they share.
    private extern(D) void storeCmpExp(string op)(
        CmpExp expression, in ComparisonPlan plan,
    ) {
        import snakebite.native.value: checkedStoreIntegral;

        with (ComparisonPlan.Kind) final switch (plan.kind) {
            case floating: {
                const a = asFloating(expression.e1);
                const b = asFloating(expression.e2);
                const answer = mixin("a " ~ op ~ " b");
                checkedStoreIntegral(_place, answer ? 1 : 0, _facts.size);
                return;
            }
            case complex, dynamicArray, staticArray:
                internalFailure(text("`", expression.toString, "` cannot reach ",
                    "the backend: D does not order complex values, and dmd ",
                    "lowers array ordering to `__cmp`"));
            case vector:
                return storeVectorComparison!op(expression, plan);
            case delegate_: {
                import snakebite.native.value:
                    delegateContextOffset, delegateFunctionOffset,
                    delegateValueSize, checkedLoadIntegral;

                align(size_t.sizeof) ubyte[delegateValueSize] left = void;
                align(size_t.sizeof) ubyte[delegateValueSize] right = void;
                evaluate(expression.e1, expression.e1.type, plan.facts,
                    left.ptr);
                evaluate(expression.e2, expression.e2.type, plan.facts,
                    right.ptr);
                ulong word(in ubyte[] value, in size_t offset) {
                    return checkedLoadIntegral(value.ptr + offset, size_t.sizeof,
                        false);
                }
                const a = word(left, delegateFunctionOffset);
                const b = word(right, delegateFunctionOffset);
                const answer = a != b
                    ? mixin("a " ~ op ~ " b")
                    : mixin("word(left, delegateContextOffset) " ~ op
                        ~ " word(right, delegateContextOffset)");
                checkedStoreIntegral(_place, answer ? 1 : 0, _facts.size);
                return;
            }
            case reference: {
                const a = cast(size_t) asReference(expression.e1, plan.facts);
                const b = cast(size_t) asReference(expression.e2, plan.facts);
                const answer = mixin("a " ~ op ~ " b");
                checkedStoreIntegral(_place, answer ? 1 : 0, _facts.size);
                return;
            }
            case integral: {
                const a = asIntegral(expression.e1, plan.facts);
                const b = asIntegral(expression.e2, plan.facts);
                const answer = plan.facts.isUnsigned
                    ? mixin("cast(ulong) a " ~ op ~ " cast(ulong) b")
                    : mixin("a " ~ op ~ " b");
                checkedStoreIntegral(_place, answer ? 1 : 0, _facts.size);
                return;
            }
        }
    }

    protected override void visitLogical(
        LogicalExp expression, in LogicalPlan plan,
    ) {
        import snakebite.native.value: checkedStoreIntegral;

        const left = truthOf(expression.e1);
        const runsRight = plan.andAnd ? left : !left;

        // dmd guards a conditionally constructed temporary's destructor
        // call with the condition that selected it
        // (`__cond6 && __slT4.~this()`), so a `void` right side runs for its
        // effect only. A `noreturn` one never completes, so the answer is
        // the left side's.
        final switch (plan.right) with (LogicalPlan.Right) {
            case effect:
                if (runsRight)
                    fullExpression(
                        FullExpressionScope.Position.logicalOperand,
                        expression.e2, { runForEffect(expression.e2); });
                if (plan.hasValue)
                    checkedStoreIntegral(_place, left ? 1 : 0, _facts.size);
                return;
            case value:
                bool right;
                if (runsRight)
                    right = truthOfFullExpression(
                        FullExpressionScope.Position.logicalOperand,
                        expression.e2);
                const answer = runsRight ? right : left;
                checkedStoreIntegral(_place, answer ? 1 : 0, _facts.size);
                return;
        }
    }

    // dmd's usual arithmetic conversions give both operands the same type.
    // Integral equality can therefore compare the common representation,
    // while floating equality must compare values: positive and negative
    // zero have different representations but compare equal in D.
    protected override void visitUnloweredEqual(EqualExp expression) {
        import core.stdc.string: memcmp;
        import snakebite.native.value: checkedStoreIntegral;

        const plan = comparisonPlan(expression);
        bool equal;
        with (ComparisonPlan.Kind) final switch (plan.kind) {
            case integral:
                equal = asIntegral(expression.e1, plan.facts)
                    == asIntegral(expression.e2, plan.facts);
                break;
            case floating:
                equal = asFloating(expression.e1) == asFloating(expression.e2);
                break;
            case complex:
                equal = equalComplex(expression, plan.facts);
                break;
            case reference:
                equal = asReference(expression.e1, plan.facts)
                    == asReference(expression.e2, plan.facts);
                break;
            case vector:
                return expression.op == EXP.equal
                    ? storeVectorComparison!"=="(expression, plan)
                    : storeVectorComparison!"!="(expression, plan);
            // Either operand may be static: each one's own length decides,
            // so two static arrays of different lengths are unequal.
            case dynamicArray, staticArray: {
                auto leftType = expression.e1.type.baseType;
                const leftFacts = factsOf(leftType);
                const rightFacts = factsOf(expression.e2.type);
                auto left = _frames.push(leftFacts.size, leftFacts.alignment);
                auto right = _frames.push(
                    rightFacts.size, rightFacts.alignment);
                const a = arrayOperand(expression.e1, left.base);
                const b = arrayOperand(expression.e2, right.base);
                const bytes = a.length * plan.elementSize;
                equal = a.length == b.length
                    && (bytes == 0
                        || memcmp(a.elements, b.elements, bytes) == 0);
                break;
            }
            // A delegate is its two words, so it compares byte for byte.
            case delegate_: {
                auto left = _frames.push(plan.facts.size, plan.facts.alignment);
                auto right = _frames.push(
                    plan.facts.size, plan.facts.alignment);
                evaluate(expression.e1, expression.e1.type, plan.facts,
                    left.base);
                evaluate(expression.e2, expression.e2.type, plan.facts,
                    right.base);
                equal = memcmp(left.base, right.base, plan.facts.size) == 0;
                break;
            }
        }

        const answer = expression.op == EXP.equal ? equal : !equal;

        checkedStoreIntegral(_place, answer ? 1 : 0, _facts.size);
    }

    // A static array operand is its own elements, evaluated into
    // `storage`, with its length in its type; a dynamic one is its
    // `{length, ptr}` value.
    private ArrayValue arrayOperand(Expression expression, ubyte* storage) {
        import snakebite.frontend.typefacts: integerValue;

        auto type = expression.type.baseType;
        if (type.ty == Tarray)
            return evaluateArray(expression, factsOf(type));

        evaluate(expression, type, factsOf(type), storage);
        return ArrayValue(
            cast(size_t) type.isTypeSArray.dim.integerValue, storage);
    }

    private bool equalComplex(EqualExp expression, in TypeFacts facts) {
        import snakebite.native.value: loadFloating;

        align(real.alignof) ubyte[2 * real.sizeof] left = void;
        align(real.alignof) ubyte[2 * real.sizeof] right = void;
        evaluate(expression.e1, expression.e1.type, facts, left.ptr);
        evaluate(expression.e2, expression.e2.type, facts, right.ptr);
        const half = facts.size / 2;
        return loadFloating(left.ptr, half) == loadFloating(right.ptr, half)
            && loadFloating(left.ptr + half, half)
                == loadFloating(right.ptr + half, half);
    }

    // Each result lane is all-ones where the operands' lanes compare true.
    private extern(D) void storeVectorComparison(string op)(
        BinExp expression, in ComparisonPlan plan,
    ) {
        import snakebite.native.value: checkedLoadIntegral, checkedStoreIntegral;
        import snakebite.native.value: loadFloating;

        auto left = _frames.push(plan.facts.size, plan.facts.alignment);
        auto right = _frames.push(plan.facts.size, plan.facts.alignment);
        evaluate(expression.e1, expression.e1.type, plan.facts, left.base);
        evaluate(expression.e2, expression.e2.type, plan.facts, right.base);

        const laneSize = plan.laneFacts.size;
        const lanes = plan.facts.size / laneSize;
        const resultLaneSize = _facts.size / lanes;
        foreach (i; 0 .. lanes) {
            auto a = cast(ubyte*) left.base + i * laneSize;
            auto b = cast(ubyte*) right.base + i * laneSize;
            bool answer;
            with (ComparisonPlan.Kind) final switch (plan.laneKind) {
                case floating:
                    answer = mixin("loadFloating(a, laneSize) " ~ op
                        ~ " loadFloating(b, laneSize)");
                    break;
                case integral: {
                    const signed = !plan.laneFacts.isUnsigned;
                    const x = checkedLoadIntegral(a, laneSize, signed);
                    const y = checkedLoadIntegral(b, laneSize, signed);
                    answer = signed
                        ? mixin("x " ~ op ~ " y")
                        : mixin("cast(ulong) x " ~ op ~ " cast(ulong) y");
                    break;
                }
                case complex, reference, vector, dynamicArray, staticArray,
                    delegate_:
                    internalFailure(text("`", expression.toString, "` has a ",
                        "vector lane that is neither integral nor floating"));
            }
            checkedStoreIntegral(cast(ubyte*) _place + i * resultLaneSize,
                answer ? -1 : 0, resultLaneSize);
        }
    }

    // The shared identity plan has already resolved DMD's native operation.
    protected override void visitIdentity(
        IdentityExp expression, in IdentityPlan plan,
    ) {
        import core.stdc.string: memcmp;
        import snakebite.language.operators.equality: EqualityPlan;
        import snakebite.native.value: arrayValueSize, checkedStoreIntegral;

        if (plan.equality.kind == EqualityPlan.Kind.equal) {
            const answer = expression.op == EXP.identity;
            checkedStoreIntegral(_place, answer ? 1 : 0, _facts.size);
            return;
        }

        const facts = factsOf(expression.e1.type);
        const mark = _frames.mark;
        scope (exit)
            _frames.release(mark);
        auto left = _frames.reserve(plan.staticArray
            ? arrayValueSize : facts.size, facts.alignment);
        auto right = _frames.reserve(plan.staticArray
            ? arrayValueSize : facts.size, facts.alignment);
        if (plan.staticArray) {
            import snakebite.native.value:
                arrayLengthOffset, arrayPointerOffset, arrayValueSize,
                checkedStoreIntegral;
            void* leftAddress;
            if (plan.leftStorage) {
                leftAddress = _frames.reserve(facts.size, facts.alignment);
                evaluate(expression.e1, expression.e1.type, facts,
                    leftAddress);
            } else
                leftAddress = addressOf(expression.e1);
            void* rightAddress;
            if (plan.rightStorage) {
                rightAddress = _frames.reserve(facts.size, facts.alignment);
                evaluate(expression.e2, expression.e2.type, facts,
                    rightAddress);
            } else
                rightAddress = addressOf(expression.e2);
            checkedStoreIntegral(left + arrayLengthOffset,
                plan.length, size_t.sizeof);
            checkedStoreIntegral(right + arrayLengthOffset,
                plan.length, size_t.sizeof);
            *cast(void**)(left + arrayPointerOffset) = leftAddress;
            *cast(void**)(right + arrayPointerOffset) = rightAddress;
        } else {
            evaluate(expression.e1, expression.e1.type, facts, left);
            evaluate(expression.e2, expression.e2.type, facts, right);
        }
        const width = plan.equality.size;
        const equal = width == 0 || memcmp(left, right, width) == 0;
        const answer = expression.op == EXP.identity ? equal : !equal;
        checkedStoreIntegral(_place, answer ? 1 : 0, _facts.size);
    }

    override void visit(AddExp expression) {
        storeBinaryExp!"+"(expression);
    }

    override void visit(MinExp expression) {
        storeBinaryExp!"-"(expression);
    }

    override void visit(MulExp expression) {
        storeBinaryExp!"*"(expression);
    }

    override void visit(DivExp expression) {
        storeBinaryExp!"/"(expression);
    }

    override void visit(ModExp expression) {
        storeBinaryExp!"%"(expression);
    }

    override void visit(AndExp expression) {
        storeBinaryExp!"&"(expression);
    }

    override void visit(OrExp expression) {
        storeBinaryExp!"|"(expression);
    }

    override void visit(XorExp expression) {
        storeBinaryExp!"^"(expression);
    }

    override void visit(ShlExp expression) {
        storeBinaryExp!"<<"(expression);
    }

    override void visit(ShrExp expression) {
        storeBinaryExp!">>"(expression);
    }

    override void visit(UshrExp expression) {
        storeBinaryExp!">>>"(expression);
    }

    override void visit(NegExp expression) {
        storeUnaryExp!"-"(expression);
    }

    override void visit(ComExp expression) {
        storeUnaryExp!"~"(expression);
    }

    // `extern(D)`: a string template parameter has no C++ mangling.
    private extern(D) void storeBinaryExp(string op)(BinExp expression) {
        import snakebite.language.operators.arithmetic: ArithmeticPlan, arithmeticPlan;
        import snakebite.language.operators.shifts: shiftPlan;
        import snakebite.native.value: checkedStoreIntegral;
        import snakebite.native.value: applyComplex, storeFloating;
        import std.conv: text;

        enum floatingOperator = op == "+" || op == "-" || op == "*"
            || op == "/" || op == "%";
        const plan = arithmeticPlan(expression);
        with (ArithmeticPlan.Kind) final switch (plan.kind) {
            // Each operand widens to 64 bits with the signedness its own
            // type gives, `combine` reduces the two to one 64-bit result,
            // and the store keeps only the bits the destination holds -
            // which is what D promises on overflow.
            case integral: {
                const aFacts = factsOf(expression.e1.type);
                const bFacts = factsOf(expression.e2.type);
                const a = asIntegral(expression.e1, aFacts);
                const b = asIntegral(expression.e2, bFacts);
                static if (op == "<<" || op == ">>" || op == ">>>")
                    const result = shifted(a, b, shiftPlan(expression));
                else
                    const result = combine!op(a, b, aFacts, bFacts);
                checkedStoreIntegral(_place, result, _facts.size);
                return;
            }

            case floating:
                static if (floatingOperator) {
                    const a = asFloating(expression.e1);
                    const b = asFloating(expression.e2);
                    storeFloating(_place,
                        floatingResult!op(a, b, plan.facts.size),
                        _facts.size);
                    return;
                } else
                    internalFailure(text("`", expression.toString, "`: dmd ",
                        "rejects bitwise and shift operators on floating ",
                        "operands"));

            case complex:
                static if (floatingOperator) {
                    align(real.alignof) ubyte[2 * real.sizeof] a = void;
                    align(real.alignof) ubyte[2 * real.sizeof] b = void;
                    evaluate(expression.e1, expression.e1.type,
                        factsOf(expression.e1.type), a.ptr);
                    evaluate(expression.e2, expression.e2.type,
                        factsOf(expression.e2.type), b.ptr);
                    applyComplex!(complexOperation!op)(_place, a.ptr, b.ptr,
                        plan.operands, plan.facts.size / 2);
                    return;
                } else
                    internalFailure(text("`", expression.toString, "`: dmd ",
                        "rejects bitwise and shift operators on complex ",
                        "operands"));

            case vector: {
                auto left = _frames.push(plan.facts.size, plan.facts.alignment);
                auto right = _frames.push(
                    plan.facts.size, plan.facts.alignment);
                evaluate(expression.e1, expression.e1.type, plan.facts,
                    left.base);
                evaluate(expression.e2, expression.e2.type, plan.facts,
                    right.base);
                vectorLanes!op(_place, left.base, right.base, plan,
                    expression);
                return;
            }

            case pointerOffset:
                static if (op == "+" || op == "-") {
                    const pointerLeft =
                        expression.e1.type.baseType.ty == Tpointer;
                    auto pointer = cast(ubyte*) asPointer(pointerLeft
                        ? expression.e1 : expression.e2);
                    const offset = asIntegral(pointerLeft
                        ? expression.e2 : expression.e1);
                    const result = mixin("pointer " ~ op ~ " offset");
                    checkedStoreIntegral(_place, cast(size_t) result, _facts.size);
                    return;
                } else
                    internalFailure(text("`", expression.toString, "`: D only ",
                        "adds an offset to a pointer or subtracts one"));

            case pointerDifference:
                static if (op == "-") {
                    const left = cast(ubyte*) asPointer(expression.e1);
                    const right = cast(ubyte*) asPointer(expression.e2);
                    checkedStoreIntegral(_place, cast(ulong)(left - right),
                        _facts.size);
                    return;
                } else
                    internalFailure(text("`", expression.toString, "`: D only ",
                        "subtracts one pointer from another"));
        }
    }

    // As `asIntegral`, for a floating operand. The value comes back as a
    // `real` because `float` and `double` both widen to it exactly, so the
    // one return type carries any of the three widths without loss; the
    // caller narrows back when the operation itself is `float`- or
    // `double`-precision.
    private real asFloating(Expression expression) {
        import snakebite.native.value: loadFloating;

        auto type = expression.type.baseType;
        final switch (type.ty) with (TY) {
            case Tfloat32, Tfloat64, Tfloat80,
                Timaginary32, Timaginary64, Timaginary80:
                break;

            case Tarray, Tsarray, Taarray, Tpointer, Treference, Tfunction,
                Tident, Tclass, Tstruct, Tenum, Tdelegate, Tnone, Tvoid,
                Tint8, Tuns8, Tint16, Tuns16, Tint32, Tuns32, Tint64,
                Tuns64, Tcomplex32, Tcomplex64, Tcomplex80, Tbool, Tchar,
                Twchar, Tdchar, Terror, Tinstance, Ttypeof, Ttuple, Tslice,
                Treturn, Tnull, Tvector, Tint128, Tuns128, Ttraits, Tmixin,
                Tnoreturn, Ttag:
                internalFailure(text("`", expression.toString, "` of type `",
                    type.toString, "` is not a floating operand"));
        }

        const facts = factsOf(type);
        align(real.alignof) ubyte[real.sizeof] buffer = void;
        evaluate(expression, type, facts, buffer.ptr);
        return loadFloating(buffer.ptr, facts.size);
    }

    // `-x` and `~x` leave the same low bits whether the operand was read as
    // signed or unsigned, so neither needs the operand's own facts.
    private extern(D) void storeUnaryExp(string op)(UnaExp expression) {
        import snakebite.language.operators.arithmetic: ArithmeticPlan, arithmeticPlan;
        import snakebite.native.value: checkedStoreIntegral;
        import snakebite.native.value: negateComplex, storeFloating;
        import std.conv: text;

        const plan = arithmeticPlan(expression);
        with (ArithmeticPlan.Kind) final switch (plan.kind) {
            case integral: {
                const a = asIntegral(expression.e1);
                checkedStoreIntegral(_place, cast(ulong) mixin(op ~ "a"),
                    _facts.size);
                return;
            }

            case floating:
                static if (op == "-") {
                    storeFloating(_place, -asFloating(expression.e1),
                        _facts.size);
                    return;
                } else
                    internalFailure(text("`", expression.toString, "`: dmd ",
                        "rejects `~` on a floating operand"));

            case complex:
                static if (op == "-") {
                    align(real.alignof) ubyte[2 * real.sizeof] value = void;
                    evaluate(expression.e1, expression.e1.type, plan.facts,
                        value.ptr);
                    negateComplex(_place, value.ptr, plan.facts.size / 2);
                    return;
                } else
                    internalFailure(text("`", expression.toString, "`: dmd ",
                        "rejects `~` on a complex operand"));

            case vector: {
                import snakebite.native.value: checkedLoadIntegral;
                import snakebite.native.value: loadFloating;

                evaluate(expression.e1, expression.e1.type, plan.facts,
                    _place);
                const laneSize = plan.laneFacts.size;
                foreach (i; 0 .. plan.facts.size / laneSize) {
                    auto lane = cast(ubyte*) _place + i * laneSize;
                    with (ArithmeticPlan.Kind) final switch (plan.laneKind) {
                        case integral: {
                            const a = checkedLoadIntegral(lane, laneSize, false);
                            checkedStoreIntegral(lane, cast(ulong) mixin(op ~ "a"),
                                laneSize);
                            break;
                        }
                        case floating:
                            static if (op == "-")
                                storeFloating(lane,
                                    -loadFloating(lane, laneSize), laneSize);
                            else
                                internalFailure(text("`", expression.toString,
                                    "`: dmd rejects `~` on floating lanes"));
                            break;
                        case complex, pointerOffset, pointerDifference,
                            vector:
                            internalFailure(text("`", expression.toString, "` has ",
                                "a lane that is neither integral nor ",
                                "floating"));
                    }
                }
                return;
            }

            case pointerOffset, pointerDifference:
                internalFailure(text("`", expression.toString, "`: D has no ",
                    "unary arithmetic on a pointer"));
        }
    }

    // `snakebite.language.operators.casts.classify` has already turned the source
    // and destination types into a `Kind`; this is the adapter that
    // executes each one, with no type inspection of its own beyond the
    // pre-check below that classify does not see: `cast(void) e`, whose
    // meaning is "keep `e`'s effects, produce no value".
    protected override void visitUnloweredCast(CastExp expression) {
        import snakebite.language.operators.casts: layoutOf;
        import snakebite.native.value:
            applyCast, arrayValueSize, CastKind, delegateValueSize;
        import snakebite.native.value: checkedStoreIntegral;
        import std.conv: text;

        auto sourceType = expression.e1.type;

        // `cast(void) e` discards the value but keeps e's effects. DMD
        // emits this around compiler-generated calls whose return value is
        // intentionally ignored, including associative-array iteration.
        if (_type.ty == Tvoid) {
            runForEffect(expression.e1);
            return;
        }

        // `.im` on a `complex` value is dmd's own `e.castTo(sc,
        // timaginaryN)` (`typesem.d`'s `Id.im` case for `Tcomplex*`)
        // with the resulting node's `.type` then overwritten straight to
        // the matching `Tfloat*` - a same-size reinterpret with no
        // `CastExp` of its own, done directly on the expression `castTo`
        // already built. `.type` (`_type` here) is that overwritten
        // field; `.to` still names the cast `castTo` actually performed,
        // so it is the one `classify` has to see to tell that apart from
        // `.re`, whose `.to` and `.type` agree.
        const ref plan = *_shared.facts.castOf(expression);

        final switch (plan.kind) with (CastKind) {
        case copy:
            evaluate(expression.e1, sourceType, factsOf(sourceType), _place);
            return;

        case classReference: {
            evaluate(expression.e1, sourceType, factsOf(sourceType), _place);
            auto reference = cast(ubyte**) _place;
            if (*reference !is null)
                *reference += plan.referenceOffset;
            return;
        }

        case zero: {
            import core.stdc.string: memset;

            if (expression.e1.isNullExp is null)
                runForEffect(expression.e1);
            memset(_place, 0, _facts.size);
            return;
        }

        // The operand's truth is the one a condition tests.
        case truth:
            checkedStoreIntegral(_place, truthOf(expression.e1) ? 1 : 0, _facts.size);
            return;

        // Every kind below is only a transformation of the operand's
        // own already-evaluated (or already-addressed) bytes into
        // `_place`'s - `applyCast` is the one place that carries each
        // of them out, the same `snakebite.native.value.applyCastAs`
        // the bytecode VM's own per-`CastKind` `opCastAs` ops reach
        // for; this interpreter only ever decides where the operand's
        // bytes already live.
        case complexToReal:
        case complexToImaginary:
        case complexToIntegral:
        case complexWidth: {
            align(real.alignof) ubyte[2 * real.sizeof] buffer = void;
            evaluate(
                expression.e1, sourceType, plan.sourceFacts, buffer.ptr);
            applyCast(layoutOf(plan), buffer.ptr, _place);
            return;
        }

        case realToComplex:
        case imaginaryToComplex: {
            align(real.alignof) ubyte[real.sizeof] buffer = void;
            evaluate(
                expression.e1, sourceType, plan.sourceFacts, buffer.ptr);
            applyCast(layoutOf(plan), buffer.ptr, _place);
            return;
        }

        case integralToComplex: {
            align(size_t.sizeof) ubyte[size_t.sizeof] buffer = void;
            evaluate(
                expression.e1, sourceType, plan.sourceFacts, buffer.ptr);
            applyCast(layoutOf(plan), buffer.ptr, _place);
            return;
        }

        // An explicit pointer-to-integral cast preserves the native
        // address bits: the same ones `asPointer` would read.
        case pointerToIntegral: {
            align(size_t.sizeof) ubyte[size_t.sizeof] buffer = void;
            evaluate(
                expression.e1, sourceType, plan.sourceFacts, buffer.ptr);
            applyCast(layoutOf(plan), buffer.ptr, _place);
            return;
        }

        case pointerToFloat: {
            align(size_t.sizeof) ubyte[size_t.sizeof] buffer = void;
            evaluate(expression.e1, sourceType, plan.sourceFacts, buffer.ptr);
            applyCast(layoutOf(plan), buffer.ptr, _place);
            return;
        }

        // `cast(void*) someDelegate`: `applyCast` reads the same
        // context word `dg.ptr` itself reads (`visitDelegateWord`
        // above), out of the delegate's own two evaluated words.
        case delegateToPointer: {
            align(size_t.sizeof) ubyte[delegateValueSize] buffer = void;
            evaluate(
                expression.e1, sourceType, plan.sourceFacts, buffer.ptr);
            applyCast(layoutOf(plan), buffer.ptr, _place);
            return;
        }

        // `addressOf` hands back the operand's own address directly,
        // the same shape `evaluate` leaves an ordinary value in once
        // stored through a buffer, so `applyCast` reads it back the
        // same way for both.
        case sarrayToSlice:
        case sarrayToPointer: {
            align(size_t.sizeof) ubyte[size_t.sizeof] buffer = void;
            checkedStoreIntegral(
                buffer.ptr, cast(size_t) addressOf(expression.e1),
                size_t.sizeof,
            );
            applyCast(layoutOf(plan), buffer.ptr, _place);
            return;
        }

        // `arr.ptr` is not a real member: `.ptr` is one of the two
        // properties dmd recognises directly on a dynamic array, and its
        // semantic pass lowers a read of it into exactly this cast, over
        // the array itself rather than a `.ptr` access node - reading the
        // array's own pointer word is what this cast means, not an
        // arbitrary reinterpretation of the array's bytes as a `T*`.
        // `_d_arrayappendcTX_`, on the `~=` lowering's own chain, reads
        // `px.ptr` this way to ask the GC what it already knows about the
        // block backing the array being grown.
        case sliceToPointer:
            applyCast(layoutOf(plan), addressOf(expression.e1), _place);
            return;

        // A pointer cast to a dynamic array reads the array's native
        // `{length, ptr}` value from the address in the pointer.
        case pointerToArray: {
            align(size_t.sizeof) ubyte[size_t.sizeof] buffer = void;
            evaluate(expression.e1, sourceType, plan.sourceFacts, buffer.ptr);
            applyCast(layoutOf(plan), buffer.ptr, _place);
            return;
        }

        // D reinterprets the same bytes at the new element width, so the
        // byte count - not the element count - is what has to stay the
        // same across the cast; `applyCast` truncates the scaled length
        // the same way `object.d`'s own `T[] to U[]` cast does, rather
        // than refusing on a remainder: a remainder means the source
        // array's byte length is not a whole number of destination
        // elements, which is druntime's call to make, not this
        // interpreter's.
        case reinterpretSlice: {
            align(size_t.sizeof) ubyte[arrayValueSize] buffer = void;
            evaluate(
                expression.e1, sourceType, plan.sourceFacts, buffer.ptr);
            applyCast(layoutOf(plan), buffer.ptr, _place);
            return;
        }

        // `applyCast` sign- or zero-extends the operand to 64 bits per
        // its own signedness, then stores the destination's low bytes
        // of that value - correct whichever way the width changes,
        // the same widen-then-truncate the `combine`d binary operators
        // already rely on, just with the two types differing instead
        // of matching.
        case narrow:
        case widenSigned:
        case widenUnsigned: {
            align(size_t.sizeof) ubyte[size_t.sizeof] buffer = void;
            evaluate(expression.e1, sourceType, plan.sourceFacts, buffer.ptr);
            applyCast(layoutOf(plan), buffer.ptr, _place);
            return;
        }

        // The shared operation reads the source's native width and
        // signedness, then rounds once at the destination width.
        //
        // A floating-to-floating cast (`floatWidth`) rounds the
        // operand's own value to the destination's own precision -
        // `asFloating` already widens any of the three to `real`
        // without loss, so narrowing that back to the destination's
        // width is the one rounding the host's own `cast(float)`/
        // `cast(double)`/`cast(real)` performs. Sized rather than
        // dispatched on `_type.ty`/`sourceType.ty`, so it also carries
        // an imaginary-to-imaginary width change: an imaginary value's
        // native layout is a single `float`/`double`/`real`, the same
        // shape a plain real one is, just at a different offset than
        // `sourceType.ty`'s own family would suggest were this
        // dispatched by type instead of size.
        case integralToFloat:
        case floatToIntegral:
        case floatToPointer:
        case floatWidth: {
            align(real.alignof) ubyte[real.sizeof] buffer = void;
            evaluate(
                expression.e1, sourceType, plan.sourceFacts, buffer.ptr);
            applyCast(layoutOf(plan), buffer.ptr, _place);
            return;
        }

        // A pointer reinterpreted as a dynamic array's own
        // `{length, ptr}` header.
        }
    }

    // dmd folds `&variable` into this node directly rather than wrapping
    // it in an `AddrExp` - `offset` is normally zero, but exists for `&`
    // of a field reached through a pointer, which is out of scope here. A
    // frame slot's address is a real machine address for the life of the
    // frame - the frame stack never moves what it has already handed
    // out - so this is just that address, stored as a `size_t` the same
    // way any other pointer value is.
    //
    // `&someModuleLevelFunction` reaches this node too, with `var` a
    // `FuncDeclaration` instead: dmd only lowers a nested function's
    // address to a `DelegateExp` (a nested function may need its
    // enclosing frame or closure as context), never a module-level one,
    // so a plain function pointer here has no context word to carry.
    override void visit(SymOffExp expression) {
        import snakebite.native.value: checkedStoreIntegral;

        import snakebite.language.storage.resolver: SymbolAddressResolver;

        const address = SymbolAddressResolver!(void*, SymbolAddressAdapter)(
            SymbolAddressAdapter(this),
        ).resolve(expression);
        checkedStoreIntegral(_place, cast(size_t) address, _facts.size);
    }

    // The general `&expression` node, reached for an lvalue too complex to
    // fold straight into a `SymOffExp` - a variable is the only lvalue the
    // tests exercising this need, so anything else is refused the same way
    // an unhandled node already is.
    // `&x[length]`, on the `~=` lowering's own chain (`_d_arrayappendT`
    // finds where the copied-in elements start this way), is the same
    // question as any other `&lvalue`: `addressOf` already answers it for
    // a variable, a dereference, a `ref`-typed branch or call, and an
    // index - this just stores whichever one it finds as a `size_t`, the
    // way any other pointer value is stored.
    override void visit(AddrExp expression) {
        import snakebite.language.storage.resolver: typeInfoAddressedBy;
        import snakebite.frontend.typefacts: isStaticStructAddress;
        import snakebite.native.value: checkedStoreIntegral;

        if (isStaticStructAddress(expression))
            return _nativeData.write(_type, _facts, expression, _place);

        auto typeInfo = expression.typeInfoAddressedBy(*_runtimeTypes);
        if (!typeInfo.isNull) {
            checkedStoreIntegral(_place,
                cast(size_t) cast(void*) ready(typeInfo), _facts.size);
            return;
        }

        checkedStoreIntegral(
            _place, cast(size_t) addressOf(expression.e1), _facts.size);
    }

    // `*p`: the address `p` evaluates to is not this expression's own
    // destination - `_place`/`_facts` here are the pointee's, `int` for an
    // `int*` - so the pointer itself is read into a scratch register first
    // (`asPointer`), the same two-step `addressOf` uses to find
    // where `*p = ...` writes.
    override void visit(PtrExp expression) {
        import core.stdc.string: memcpy;

        static if (nullChecks) {
            const source = asPointer(expression.e1);
            checkNotNull(source, expression.loc);
            memcpy(_place, source, _facts.size);
        } else
            memcpy(_place, asPointer(expression.e1), _facts.size);
    }

    // `info.base`: an aggregate field read. The field's own byte offset is
    // `expression.var.offset`, laid out by dmd's own native semantics, not
    // recomputed here.
    override void visit(DotVarExp expression) {
        import core.stdc.string: memcpy;
        import snakebite.native.value: checkedStoreIntegral;

        auto field = expression.var.isVarDeclaration;
        assert(field !is null, "a field read names a variable");

        if (field.isBitFieldDeclaration !is null) {
            checkedStoreIntegral(_place,
                bitfieldValue(expression, field),
                _facts.size);
            return;
        }

        auto base = cast(ubyte*) fieldBaseAddress(expression.e1);
        memcpy(_place, base + field.offset, _facts.size);
    }

    // A class reference and a pointer to a struct hold the address of the
    // object, a struct value is the object. dmd leaves a pointer receiver
    // in the `DotVarExp` that selects the context field of a dual-context
    // function.
    private void* fieldBaseAddress(Expression aggregate) {
        const type = aggregate.type.baseType.ty;
        if (type != Tclass && type != Tpointer)
            return addressOf(aggregate);

        const facts = factsOf(aggregate.type);
        assert(facts.size == size_t.sizeof,
            "a class reference or a pointer is not one word on this target");
        void* object;
        evaluate(aggregate, aggregate.type, facts, &object);
        static if (nullChecks)
            checkNotNull(object, aggregate.loc);
        return object;
    }

    private long bitfieldValue(DotVarExp expression, VarDeclaration field) {
        return bitfieldValueAt(fieldBaseAddress(expression.e1), field);
    }

    // The storage is read at the field's own width, not at the width of
    // the expression reading it: a compound assignment promotes the
    // operation to `int` while a `ubyte` field still has one byte of
    // storage.
    private long bitfieldValueAt(void* base, VarDeclaration field) {
        const plan = bitfieldPlanOf(field);
        return plan.load(cast(ubyte*) base + plan.offset);
    }

    // `place` is the address of the field's storage unit.
    private long bitfieldValueAtPlace(
        VarDeclaration field, void* place,
    ) {
        return bitfieldPlanOf(field).load(place);
    }

    private void storeBitfield(
        DotVarExp expression, VarDeclaration field, long value,
    ) {
        const plan = bitfieldPlanOf(field);
        plan.store(cast(ubyte*) fieldBaseAddress(expression.e1) + plan.offset,
            cast(ulong) value);
    }

    private void storeBitfieldAt(
        VarDeclaration field, void* place, long value,
    ) {
        bitfieldPlanOf(field).store(place, cast(ulong) value);
    }

    extern(D) private const(BitfieldAccess)* bitfieldPlanOf(
        VarDeclaration field,
    ) {
        auto recent = &_recentBitfields[(cast(size_t) cast(void*) field >> 4) & 15];
        if (recent.field is field)
            return &recent.plan;

        auto plan = _shared.facts.bitfieldOf(field);
        *recent = BitfieldSlot(field, *plan);
        return plan;
    }

    // `address` is where the frontend places the bit field, which is not
    // always where its storage unit starts.
    extern(D) private ubyte* bitfieldUnitAt(
        VarDeclaration field, void* address,
    ) {
        return cast(ubyte*) address - field.offset
            + bitfieldPlanOf(field).offset;
    }

    override void visit(TypeidExp expression) {
        import snakebite.frontend.ast: isExpression, isType;
        import snakebite.language.statics.classinfo: typeidLoadCount;
        import snakebite.native.value: checkedStoreIntegral;
        import std.conv: text;

        if (auto value = isExpression(expression.obj)) {
            auto address = classReferenceOf(value);
            foreach (i; 0 .. typeidLoadCount(value))
                address = *cast(void**) address;
            checkedStoreIntegral(_place, cast(size_t) address, _facts.size);
            return;
        }

        auto type = isType(expression.obj);
        assert(type !is null && type.vtinfo !is null,
            "dmd's `typeid` semantic leaves a type with its `vtinfo` set");

        auto info = ready(_runtimeTypes.get(type));
        checkedStoreIntegral(_place, cast(size_t) cast(void*) info, _facts.size);
    }

    // Only the branch the condition selects is evaluated, the same way
    // `if` only walks the branch it takes: D specifies the other one
    // never runs, so nothing in it can have an effect.
    override void visit(CondExp expression) {
        auto taken = truthOf(expression.econd)
            ? expression.e1
            : expression.e2;

        evaluate(taken, _type, _facts, _place);
    }

    // An assertion is a statement's whole expression, so it arrives via
    // `visit(ExpStatement)` -> `runForEffect` with nowhere to leave a
    // value: a passing assertion produces nothing, it only has to let the
    // walk continue.
    //
    // dmd types `assert(0)` as `noreturn`, but with assertions enabled it
    // still raises the same guest-visible `AssertError` as any failed
    // assertion.
    override void visit(AssertExp expression) {
        import snakebite.language.checks:
            AssertInvariantPlan, assertInvariantPlanOf, assertPlanOf;

        const failure = assertPlanOf(_program.checks);
        final switch (failure.kind) with (FailurePlan.Kind) {
            case ignore:
                return;
            case raise:
            case halt:
            case cAssert:
                break;
        }

        // `assertInvariantPlanOf` answers the same question dmd's own
        // glue layer (`e2ir.d`'s `visitAssert`) asks of `e1`'s type alone,
        // gated the same way on `useInvariants`: every other assert - the
        // overwhelming majority - takes the plain path unchanged below.
        auto plan = assertInvariantPlanOf(expression, _program.checks);
        if (plan.kind == AssertInvariantPlan.Kind.none) {
            if (!truthOf(expression.e1))
                failAssertion(expression);
            return;
        }

        // `e1` is a class reference or a struct pointer here - a single
        // pointer-sized value that is its own truth test
        // (`truthFacts`'s own answer for either shape) - evaluated
        // once and reused for both the condition check and the invariant
        // call below, the same "evaluate once, reuse the same compiler
        // temporary for both" dmd's own glue layer does with its one
        // temporary. A null reference fails the condition here, before
        // ever reaching the invariant call - reaching it first would
        // crash on druntime's own `_d_invariant`'s own null check instead
        // of throwing this guest-visible `AssertError`.
        import snakebite.native.value: checkedLoadIntegral;

        align(size_t.sizeof) ubyte[size_t.sizeof] buffer = void;
        evaluate(expression.e1, expression.e1.type, buffer.ptr);
        auto object =
            cast(void*) checkedLoadIntegral(buffer.ptr, size_t.sizeof, false);
        if (object is null) {
            failAssertion(expression);
            return;
        }

        runAssertInvariant(plan, object);
    }

    // The invariant of the object of a passing `assert(object)`.
    private void runAssertInvariant(
        in imported!"snakebite.language.checks".AssertInvariantPlan plan,
        void* object,
    ) {
        import snakebite.language.checks: AssertInvariantPlan;

        final switch (plan.kind) with (AssertInvariantPlan.Kind) {
            case none:
                internalFailure("an assertion with no invariant runs none");
            case class_:
                callClassInvariant(object);
                break;
            case struct_:
                callStructInvariant(cast() plan.structInvariant, object);
                break;
        }
    }

    // A tree node's assertion failed.
    extern(D) package void failTreeAssertion(
        TreeRoot* root, ubyte* frame, AssertExp expression,
    ) {
        handOver(root, frame, { failAssertion(expression); });
    }

    // The invariant of the object of an assertion that a tree node passed.
    extern(D) package void runTreeAssertInvariant(
        TreeRoot* root, ubyte* frame,
        in imported!"snakebite.language.checks".AssertInvariantPlan plan,
        void* object,
    ) {
        handOver(root, frame, { runAssertInvariant(plan, object); });
    }

    // What a failed `assert` does, shared by every path through
    // `visit(AssertExp)` above: halt, abort through the C runtime, or throw
    // to the guest.
    private void failAssertion(AssertExp expression) {
        import snakebite.language.checks:
            assertFailureOf, assertPlanOf, cAssertCallOf, cAssertionOf;
        import std.string: toStringz;

        const plan = assertPlanOf(_program.checks);
        // `auto`: dmd's nodes are not `const`, and `messageExpression` would
        // be if `failure` were.
        auto failure = assertFailureOf(expression, _function);
        final switch (plan.kind) with (FailurePlan.Kind) {
            case ignore:
                internalFailure();
            case halt:
                haltRun;
            case cAssert:
                callCAssert(cAssertCallOf(
                    failure.messageExpression is null
                        ? cAssertionOf(expression)
                        : evaluateMessage(failure.messageExpression)
                            .toStringz,
                    expression.loc, _function));
            case raise:
                break;
        }

        if (failure.messageExpression is null)
            return reportAssertion(
                failure.message,
                failure.file,
                failure.line,
            );

        import core.exception: onAssertErrorMsg;

        // A message that the program computes is one also when it is null.
        const message = evaluateMessage(failure.messageExpression);
        throwAssertion({
            onAssertErrorMsg(failure.file, failure.line, message);
        });
    }

    extern(D) private void reportAssertion(
        in string message,
        in string file,
        in size_t line,
    ) {
        import snakebite.failure.assertion: failAssertion;

        throwAssertion({ failAssertion(message, file, line); });
    }

    extern(D) private void throwAssertion(scope void delegate() report) {
        try
            report();
        catch (Throwable thrown)
            rethrowFromNative(thrown);
    }

    // The message of a failed assertion is an expression that runs only
    // then. `core.exception.AssertError` keeps its message, so it is copied
    // out of the guest's memory.
    extern(D) private string evaluateMessage(Expression message) {
        import snakebite.failure.assertion: messageOf;
        import snakebite.native.value: arrayValueSize;

        align(size_t.sizeof) ubyte[arrayValueSize] buffer = void;
        fullExpressionValue!(void*)(FullExpressionScope.Position.assertMessage,
            message,
            { evaluate(message, message.type, buffer.ptr); },
            (operand) { return addressOf(operand); },
            (address) {
                buffer[] = (cast(const(ubyte)*) address)[0 .. arrayValueSize];
            });

        const text = *cast(const(char)[]*) buffer.ptr;
        return text is null ? null : messageOf(text);
    }

    extern(D) protected override void visitCtfeBlockError(
        string message, string file, size_t line,
    ) {
        reportAssertion(message, file, line);
    }

    // dmd makes one for a `switch` default under `-release` or
    // `-checkaction=halt`, and for `assert(0)` with assertions off.
    protected override void visitHalt() {
        haltRun;
    }

    // A class reference's own invariant is druntime's job, not this
    // project's: `_d_invariant` (`rt.invariant_`) walks every base class's
    // own invariant in turn, resolved purely by its linker symbol through
    // the FFI barrier - the same `rawPlanOf`/`callPlan` shape
    // `visitUnloweredCatDcharAssign` already uses for a druntime hook with
    // no `FuncDeclaration` of its own - and called here with the object
    // reference as its one argument.
    private void callClassInvariant(void* objectPointer) {
        import snakebite.language.call.druntimehook: planOf;

        countForeignNameLookup;
        auto plan = planOf(*_plans, DruntimeHook.classInvariant);

        const(void*)[1] arguments = [cast(const(void)*) &objectPointer];
        callPlan(plan, null, arguments[]);
    }

    // A struct pointer's own invariant is a plain guest function call to
    // its own merged `inv`, the same shape `dmd.func.FuncDeclaration.
    // addInvariant` already builds for a member function's own entry/exit
    // check (`CallExp(DotVarExp(ThisExp, inv))`, see `unresolvedCalleeOf`)
    // - but `assert(&s)` never gives this backend that `CallExp` to walk,
    // so this builds `inv`'s own frame directly instead, with
    // `thisPointer` filling the one hidden `this` slot it declares.
    private void callStructInvariant(
        FuncDeclaration inv, void* thisPointer,
    ) {
        import snakebite.native.value: checkedStoreIntegral;

        auto layout = layoutOf(inv);
        auto frame = pushCallFrame(_frames, layout.size, layout.alignment);
        checkedStoreIntegral(
            frame.base + layout.hiddenThis.parameter.offset,
            cast(size_t) thisPointer, size_t.sizeof,
        );
        _temporaries.withNestedCall(layout.retainsTemporaries, {
            executeRaw(inv, null, frame.base, layout, null, null, 0);
        });
    }

    protected override size_t visitThrowOperand(
        Expression operand, bool readsAfterEnd,
    ) {
        if (_controlFlow.seeking)
            return 0;

        assert(operand.type.baseType.ty == Tclass,
            "dmd rejects `throw` of anything but a class object");

        if (readsAfterEnd)
            return cast(size_t) addressOf(
                FullExpressionScope.lvalueOf(operand));

        const facts = factsOf(operand.type);
        align(size_t.sizeof) ubyte[size_t.sizeof] value = void;
        evaluate(operand, operand.type, facts, value.ptr);

        return thrownObject(value.ptr, facts.size);
    }

    // The fault is here and not at the transfer when the operand is
    // evaluated inside its full expression: only that has a guest line.
    extern(D) package size_t thrownObject(in void* reference, in size_t size) {
        import snakebite.native.value: checkedLoadIntegral;

        auto guest = cast(Throwable) cast(void*) checkedLoadIntegral(
            reference, size, false,
        );
        if (guest is null)
            faultOnNullObject(cast(void*) guest);

        return cast(size_t) cast(void*) guest;
    }

    protected override void visitThrowTransfer(
        Expression operand, size_t thrown, bool readsAfterEnd,
    ) {
        if (_controlFlow.seeking)
            return;

        if (readsAfterEnd)
            fullExpression(FullExpressionScope.Position.throwOperand, operand, {
                thrown = thrownObject(cast(void*) thrown, size_t.sizeof);
            });

        throwGuest(thrown);
    }

    // The throw of the object that `thrownObject` gave.
    extern(D) package noreturn throwGuest(in size_t thrown) {
        throwToGuest(cast(Throwable) cast(void*) thrown);
    }

    override void visit(ArrayLengthExp expression) {
        import snakebite.native.value: checkedStoreIntegral;

        auto array = expression.e1;
        const value = evaluateArray(array, factsOf(array.type));

        checkedStoreIntegral(_place, value.length, _facts.size);
    }

    override void visit(IndexExp expression) {
        import core.stdc.string: memcpy;
        const element = addressOf(expression);
        memcpy(_place, element, _facts.size);
    }

    private long indexOf(IndexExp expression, in size_t length) {
        bindDollar(expression.lengthVar, length);
        return asIntegral(expression.e2);
    }

    // The `$` of an index or a slice is a local of the frame
    // (`LocalsCollector`) that holds the length of the array, which is
    // read once, before the index or the bounds. A `$` whose length dmd
    // knows at compile time has no slot: dmd folds it into every use.
    private void bindDollar(VarDeclaration dollar, in size_t length) {
        import snakebite.frontend.ast: STC;

        if (dollar is null)
            return;
        auto slot = _layout.slotOf(dollar);
        assert(slot !is null || (dollar.storage_class & STC.manifest) != 0);
        if (slot !is null)
            *cast(size_t*) (_frameBase + slot.offset) = length;
    }

    // `ptr[0 .. newlength]`: a dynamic array built from a pointer and a
    // bound, rather than sliced from an existing array's own bytes -
    // `_d_arrayappendcTX_`, on the `~=` lowering's own chain, does this
    // once GC.malloc hands it fresh storage, to turn that raw pointer
    // back into the array the guest sees. Slicing an existing array
    // (rather than a bare pointer) works the same way, just starting
    // from that array's own base and length instead of an unbounded one.
    override void visit(SliceExp expression) {
        import core.stdc.string: memcpy;
        import snakebite.native.value:
            arrayLengthOffset, arrayPointerOffset, checkedStoreIntegral;
        import snakebite.language.storage.resolver: planSlice;

        auto view = sliceView(expression);
        if (planSlice(expression).yieldsStaticArray) {
            memcpy(_place, view.pointer, _facts.size);
            return;
        }

        auto bytes = cast(ubyte*) _place;
        checkedStoreIntegral(
            bytes + arrayLengthOffset, view.length, size_t.sizeof);
        *cast(ubyte**) (bytes + arrayPointerOffset) = view.pointer;
    }

    private struct SliceView {
        ubyte* pointer;
        size_t length;
    }

    // The elements a slice names, bounds checked. A slice that dmd typed as
    // a static array (`cast(T[N]) a[lo .. hi]`) is those elements in
    // place, so the address of that value is `pointer`.
    private SliceView sliceView(SliceExp expression) {
        import snakebite.language.storage.resolver: planSlice;
        import std.conv: text;

        auto array = expression.e1;
        auto sourceType = array.type.baseType;

        ubyte* base;
        size_t sourceLength;
        bool knownLength;
        final switch (sourceType.ty) with (TY) {
            case Tpointer:
                base = cast(ubyte*) asPointer(array);
                break;
            case Tarray: {
                const value = evaluateArray(array, factsOf(sourceType));
                base = cast(ubyte*) value.elements;
                sourceLength = value.length;
                knownLength = true;
                break;
            }
            // A static array's elements are the array's own bytes, not a
            // separately allocated block - `addressOf` already finds that
            // storage the same way any other lvalue's address is found,
            // and the length is part of the type itself rather than
            // something to read back from a run-time value.
            case Tsarray: {
                base = cast(ubyte*) addressOf(array);
                const elementSize = factsOf(sourceType.nextOf).size;
                sourceLength = factsOf(sourceType).size / elementSize;
                knownLength = true;
                break;
            }
            case Taarray, Treference, Tfunction, Tident, Tclass, Tstruct,
                Tenum, Tdelegate, Tnone, Tvoid, Tint8, Tuns8, Tint16,
                Tuns16, Tint32, Tuns32, Tint64, Tuns64, Tfloat32, Tfloat64,
                Tfloat80, Timaginary32, Timaginary64, Timaginary80,
                Tcomplex32, Tcomplex64, Tcomplex80, Tbool, Tchar, Twchar,
                Tdchar, Terror, Tinstance, Ttypeof, Ttuple, Tslice, Treturn,
                Tnull, Tvector, Tint128, Tuns128, Ttraits, Tmixin,
                Tnoreturn, Ttag:
                internalFailure(text("`", expression.toString, "` slices a `",
                    sourceType.toString, "`: semantic slices only a ",
                    "pointer or an array at run time, a vector through its ",
                    "`.array` and an aggregate through `opSlice`"));
        }

        assert(knownLength || expression.lengthVar is null,
            "semantic gives a pointer slice no `$`");
        bindDollar(expression.lengthVar, sourceLength);

        const lo = expression.lwr is null ? 0 : asIntegral(expression.lwr);
        const hi = expression.upr is null
            ? cast(long) sourceLength : asIntegral(expression.upr);

        const plan = planSlice(expression);
        const lower = cast(size_t) lo;
        const upper = cast(size_t) hi;
        const outOfBounds = plan.checkOrder && upper < lower
            || plan.checkUpper && upper > sourceLength;
        if (outOfBounds) {
            const reportedLength = plan.reportsSourceLength ? sourceLength : 0;
            failArrayBounds(
                BoundsCheck.slice, expression.loc,
                [cast(const(void)*) &lower, cast(const(void)*) &upper,
                    cast(const(void)*) &reportedLength],
            );
        }

        const stride = factsOf(sourceType.nextOf).size;
        return SliceView(base + lo * stride, cast(size_t) (hi - lo));
    }

    protected override void visitStoredArrayLiteral(
            ArrayLiteralExp expression) {
        _nativeData.write(_type, _facts, expression, _place);
    }

    protected override void clearTemporaryPointer() {
        *cast(void**) _place = null;
    }

    protected override void reserveLiteralStorage(ArrayLiteralExp expression) {
        *cast(void**) _place = _frameBase + _layout.arrayLiteralOffset(expression);
    }

    protected override FuncDeclaration currentFunction() {
        return _function;
    }

    private struct TemporaryDestination {
        void* place;
        Type type;
        TypeFacts facts;
        size_t mark;
    }

    // The stack `withTemporaryDestination` pushes and pops. Each entry is
    // the *surrounding* (place, type, facts) destination saved before
    // `_place` was overwritten with the temporary's own address - it is
    // what `storeConstant`/`storeAddress`/`copyBytes` write into, not the
    // temporary itself.
    private CStack!TemporaryDestination _temporaryDestinations;

    // Reserves a frame temporary of `facts` and substitutes it for the
    // ambient (`_place`, `_type`, `_facts`) destination `run` (and anything
    // it evaluates through this visitor) sees, restoring the surrounding
    // destination once `run` returns - the same save/reserve/restore shape
    // `evaluate` below already uses for a single expression, generalised
    // to an arbitrary sequence of them.
    extern(D) protected override void withTemporaryDestination(
            Type type, in TypeFacts facts, scope void delegate() run) {
        auto destination = TemporaryDestination(
            _place, _type, _facts, _frames.mark);
        _temporaryDestinations.push(destination);
        scope (exit) {
            _temporaryDestinations.pop;
            _place = destination.place;
            _type = destination.type;
            _facts = destination.facts;
            _frames.release(destination.mark);
        }

        _place = _frames.reserve(facts.size, facts.alignment);
        _type = type;
        _facts = facts;
        run();
    }

    // `_place` is the innermost temporary's own address; what it *holds* is
    // the pointer `_d_arrayliteralTX` (or the equivalent lowering) wrote
    // into that temporary. Writes the element at `byteOffset` from that
    // held pointer, not from `_place` itself.
    protected override void evaluateElement(
        Expression element, Type elementType, in TypeFacts facts,
        in size_t byteOffset,
    ) {
        auto elements = *cast(ubyte**) _place;
        evaluate(element, elementType, facts, elements + byteOffset);
    }

    // Valid only inside `withTemporaryDestination`'s `run` delegate: writes
    // `value` at `byteOffset` into the surrounding destination that call
    // saved (`_temporaryDestinations.back`), not into the temporary.
    protected override void storeConstant(
        in size_t value, in size_t byteOffset,
    ) {
        import snakebite.native.value: checkedStoreIntegral;

        assert(_temporaryDestinations.length > 0,
            "storeConstant needs an enclosing withTemporaryDestination");
        auto destination = _temporaryDestinations.back;
        checkedStoreIntegral(cast(ubyte*) destination.place + byteOffset,
            value, size_t.sizeof);
    }

    // Valid only inside `withTemporaryDestination`'s `run` delegate: copies
    // the innermost temporary's *value* (the pointer it holds, e.g. what
    // `_d_arrayliteralTX` returned) to `byteOffset` in the surrounding
    // destination that call saved.
    protected override void storeAddress(in size_t byteOffset) {
        assert(_temporaryDestinations.length > 0,
            "storeAddress needs an enclosing withTemporaryDestination");
        auto destination = _temporaryDestinations.back;
        *cast(void**) (cast(ubyte*) destination.place + byteOffset)
            = *cast(void**) _place;
    }

    // Valid only inside `withTemporaryDestination`'s `run` delegate: copies
    // `width` bytes from the address the innermost temporary holds into the
    // surrounding destination that call saved (a static array's own bytes,
    // not a pointer to them).
    protected override void copyBytes(in size_t width) {
        import core.stdc.string: memcpy;

        assert(_temporaryDestinations.length > 0,
            "copyBytes needs an enclosing withTemporaryDestination");
        auto destination = _temporaryDestinations.back;
        memcpy(destination.place, *cast(void**) _place, width);
    }

    private struct NewDestination {
        void* place;
        size_t mark;
    }

    private CStack!NewDestination _newDestinations;

    protected override void prepareNew(NewExp expression) {
        // Keeps pointed-to storage mutable during destination restoration.
        auto destination = NewDestination(_place, _frames.mark);
        auto place = _frames.reserve(_facts.size, _facts.alignment);
        _newDestinations.push(destination);
        _place = place;
    }

    protected override void restoreNew() {
        auto destination = _newDestinations.back;
        _newDestinations.pop;
        _place = destination.place;
        _frames.release(destination.mark);
    }

    protected override void visitLoweredNew(NewExp expression) {
        import snakebite.frontend.ast: Tpointer;
        import core.stdc.string: memcpy;
        import snakebite.native.value: checkedLoadIntegral;

        auto structType = expression.newtype.baseType.isTypeStruct;
        const resultKind = expression.type.baseType.ty;
        if (resultKind == Tclass || structType !is null) {
            auto object = cast(ubyte*) checkedLoadIntegral(
                _place, size_t.sizeof, false);
            assert(object !is null,
                "druntime's allocation hooks throw `OutOfMemoryError` "
                ~ "rather than return null");

            finishNew(expression, object);
        } else if (resultKind == Tpointer
                && expression.arguments !is null
                && expression.arguments.length != 0) {
            assert(expression.arguments.length == 1,
                "dmd rejects more than one argument for a scalar `new`");
            evaluate((*expression.arguments)[0], expression.newtype,
                factsOf(expression.newtype),
                cast(void*) checkedLoadIntegral(_place, size_t.sizeof, false));
        }
        memcpy(_newDestinations.back.place, _place, _facts.size);
    }

    protected override void visitUnloweredNew(
        NewExp expression, NewPlan plan,
    ) {
        import core.stdc.string: memcpy;
        import snakebite.native.value: checkedStoreIntegral;

        if (plan.destination == NewPlan.Destination.lowering
                || (expression.thisexp !is null
                    && plan.destination != NewPlan.Destination.placement
                    && plan.destination != NewPlan.Destination.stack))
            return visit(cast(Expression) expression);

        if (plan.destination == NewPlan.Destination.stack) {
            assert(plan.objectKind == NewPlan.ObjectKind.class_);
            auto classType = expression.newtype.baseType.isTypeClass;
            assert(classType !is null);
            auto declaration = classType.sym;
            const initial = ready(_runtimeTypes.initializer(declaration));
            const alignment = declaration.alignsize == 0
                ? 1 : declaration.alignsize;
            auto object = _frames.reserve(declaration.structsize, alignment);
            memcpy(object, initial.ptr, initial.length);
            finishNew(expression, object);
            checkedStoreIntegral(_place, cast(size_t) object, _facts.size);
            return;
        }

        assert(plan.destination == NewPlan.Destination.placement);
        prepareNew(expression);
        scope (exit) restoreNew;
        auto object = addressOf(plan.placement);
        checkedStoreIntegral(_place, cast(size_t) object, _facts.size);

        if (plan.objectKind == NewPlan.ObjectKind.class_) {
            auto classType = expression.newtype.baseType.isTypeClass;
            assert(classType !is null);
            const initial =
                ready(_runtimeTypes.initializer(classType.sym));
            memcpy(object, initial.ptr, initial.length);
        }

        visitLoweredNew(expression);
    }

    // `driveInit` (`lifetime.d`) owns the order `vthis` steps, a
    // constructor call, and the remaining fields run in; a nested class's
    // `vthis` sits inside the allocation at the same native offset a
    // value of that class type would use, so it lands before the
    // constructor call the same way a nested struct's own `vthis` does.
    private void finishNew(NewExp expression, ubyte* object) {
        import snakebite.language.storage.lifetime:
            driveInit, planClassContext, planPositionalFields;

        auto structType = expression.newtype.baseType.isTypeStruct;
        auto plan = structType is null
            ? planClassContext(expression)
            : planPositionalFields(structType.sym,
                expression.member is null ? expression.arguments : null);

        auto hooks = AggregateInitHooks(this, object);
        driveInit(hooks, plan, expression.member !is null,
            () => constructAggregate(expression, object));
    }

    override void visit(DeleteExp expression) {
        import snakebite.language.storage.lifetime: planDelete;
        import snakebite.language.call.druntimehook: planOf;

        auto deletion = planDelete(expression);
        auto object = classReferenceOf(deletion.object);
        auto plan = planOf(*_plans, deletion.hook);

        const(void*)[1] arguments = [cast(const(void)*) &object];
        callPlan(plan, null, arguments[]);
    }

    // Parsed guest classes have no emitted native ClassInfo. `Shared`
    // builds the native TypeInfo_Class metadata druntime needs for
    // allocation and classinfo, once per program.
    private TypeInfo_Class classRuntimeInfo(ClassDeclaration declaration) {
        return ready(_shared.world.classRuntimeInfo(declaration));
    }

    // `Shared.callableAddress` needs no per-thread state (the vtable slot
    // it fills, like the guest method's own callability, does not depend
    // on which thread asks - see `Shared.callableAddress`'s own doc), so
    // this evaluator only forwards to it. `visit(FuncExp)`,
    // `storeDelegateValue`, `Shared.constantSymbolAddress` and
    // `SymOffExp`'s own resolver all go through the same forward, one
    // answer for every caller that turns a guest function into a value
    // host code, or this evaluator's own `calleeOf`, can call.
    extern(D) private void* callableAddress(
        FuncDeclaration method, ptrdiff_t adjustment,
    ) {
        return cast(void*) ready(
            _shared.world.callableAddress(method, adjustment));
    }

    // `linked` as the evaluator uses it when it runs: a name gives the
    // address of its symbol, through the function that makes each program
    // ready to run (`CallPlanStore.ready`).
    extern(D) package T ready(T)(Linked!T linked) {
        return _shared.world.ready(linked);
    }

    // The guest declaration `info` was generated for, or `null` for a
    // native class's own linked `TypeInfo_Class`.
    private ClassDeclaration* declarationOf(const TypeInfo_Class info) {
        return _shared.declarationOf.find(cast(const(void)*) info);
    }

    // A class and a struct constructor call bind `object` to the hidden
    // `this` the same way: dmd gives both an ordinary `vthis` parameter
    // slot in their own `FrameLayout`, so nothing here needs to know
    // which aggregate kind `expression.newtype` names.
    private void constructAggregate(NewExp expression, ubyte* object) {
        import snakebite.language.storage.lifetime: planNew;

        auto constructor = expression.member;
        auto layout = layoutOf(constructor);
        auto frame = pushCallFrame(_frames, layout.size, layout.alignment);

        import snakebite.native.value: checkedStoreIntegral;

        // `layout.hiddenThis.variable`, not `constructor.vthis`: a
        // bodyless constructor - `extern(C++)`, bound to a host library -
        // never gets a real `vthis` (`hasHiddenThis`'s own doc), and
        // `layoutOf` already stands a fabricated one in for it whenever
        // it did reserve a `this` slot (`FrameLayout.of`'s own doc).
        assert(layout.hiddenThis.variable !is null,
            "a constructor always has a hidden `this`");

        checkedStoreIntegral(
            frame.base + layout.hiddenThis.parameter.offset,
            cast(size_t) object,
            size_t.sizeof,
        );

        auto plan = planNew(expression);
        if (plan.argumentPrefix !is null)
            runForEffect(plan.argumentPrefix);

        if (isNativeVariadic(constructor)) {
            callVariadicNative(expression, expression.arguments, constructor,
                frame.base, layout, null);
            return;
        }

        executeCall(constructor, null, frame.base, layout, expression,
            expression.arguments);
    }

    private void bindArguments(
        FuncDeclaration function_,
        Expressions* arguments,
        in Loc loc,
        ubyte* frameBase,
        const(FrameLayout)* layout,
        in bool allowExtra = false,
    ) {
        // Only a bodiless declaration can be a builtin whose wrapper takes
        // a declared parameter by address.
        const destination = function_.fbody is null
            ? _callSelection.decisionOf(function_).destinationParameter
            : size_t.max;
        _bindArguments(typeFunctionOf(function_), arguments, loc,
            frameBase, layout, allowExtra, destination);
    }

    private void _bindArguments(
        TypeFunction type, Expressions* arguments, in Loc loc,
        ubyte* frameBase, const(FrameLayout)* layout,
        in bool allowExtra = false,
        in size_t destination = size_t.max,
    ) {
        import snakebite.language.call.selection: arityMismatches;

        if (arityMismatches(type.parameterList, arguments, allowExtra))
            internalFailure("dmd checks a call's arity; a variadic call allows "
                ~ "extra arguments");

        auto preparation = CallAdapter.Arguments.of(
            type, arguments, destination,
        );
        preparation.eachDeclared((i, value) {
            auto argument = value.expression; // Frontend expressions remain mutable.
            const parameter = layout.parameters[i];
            auto slot = frameBase + parameter.offset; // Evaluation writes the slot.

            void* argumentAddress() {
                return addressOf(argument);
            }

            void evaluateArgument(void* place) {
                evaluate(
                    argument, value.evaluationType, parameter.facts,
                    place,
                );
            }

            value.store(
                slot,
                &argumentAddress,
                &evaluateArgument,
            );
        });
    }

    // The arguments of a call through a function pointer or a delegate, as
    // the type of the value gives them (`ValueCall`), in a frame that the
    // callee reads. When the callee has another signature than the type of
    // the value, each parameter of the callee takes the argument that is in
    // its register (`ArgumentFlow`).
    private void bindValueArguments(
        ValueCall* call, Expressions* arguments, in Loc loc,
        ubyte* frameBase, const(FrameLayout)* callee,
    ) {
        const slots = call.layoutFor(callee.hiddenThis.variable !is null);
        _bindArguments(call.type, arguments, loc, frameBase, slots,
            call.isVariadic);
        if (call.isVariadic)
            bindVariadicArguments(arguments, frameBase, slots);
        if (call.signature is callee.signature)
            return;

        redirectValueArguments(call, arguments, frameBase, slots, callee);
    }

    // Moves each argument that `bindValueArguments` packed by the layout of
    // the value's type to the parameter of the callee that reads it.
    private void redirectValueArguments(
        ValueCall* call, Expressions* arguments, ubyte* frameBase,
        const(FrameLayout)* slots, const(FrameLayout)* callee,
    ) {
        import snakebite.native.signature: Shape;
        import snakebite.language.layout.frame: shapeOf;
        import snakebite.native.variadic: VariadicLayout;
        import snakebite.native.value: checkedLoadIntegral, checkedStoreIntegral;
        import core.stdc.string: memcpy, memset;
        import std.algorithm: min;

        const declared = call.signature.parameters.length;
        const hasTypes = slots.variadicTypes != size_t.max;
        TypeFacts[] surplusFacts;
        Shape[] surplusShapes;
        if (call.isVariadic)
            foreach (argument; (*arguments)[hasTypes + declared .. $]) {
                surplusFacts ~= factsOf(argument.type);
                surplusShapes ~= shapeOf(argument.type, surplusFacts[$ - 1]);
            }
        const calleeHasContext = callee.hiddenThis.variable !is null;
        const flow = call.flowTo(
            *callee.signature, surplusShapes, calleeHasContext);

        // The callee writes to the same frame that holds the arguments.
        auto packed = _frames.reserve(slots.size, slots.alignment);
        memcpy(packed, frameBase, slots.size);
        // A function pointer has no context: its callee gets a null one.
        const context = call.hasContext && calleeHasContext
            ? checkedLoadIntegral(packed + slots.hiddenThis.parameter.offset,
                size_t.sizeof, false)
            : 0;
        const surplusPlan = VariadicLayout.of(surplusFacts);
        const surplusStorage = call.isVariadic
            ? cast(ubyte*) checkedLoadIntegral(
                packed + slots.variadicCursor, size_t.sizeof, false)
            : null;
        const(ubyte)* addressOf(in size_t argument) {
            return argument < declared
                ? packed + slots.parameters[argument].offset
                : surplusStorage + surplusPlan.offsets[argument - declared];
        }

        foreach (i, parameter; callee.parameters) {
            auto place = frameBase + parameter.offset;
            memset(place, 0, parameter.facts.size);
            const source = flow.sourceOf(i);
            if (source != size_t.max)
                memcpy(place, addressOf(source),
                    min(parameter.facts.size, flow.argumentAt(source).size));
        }
        if (calleeHasContext)
            checkedStoreIntegral(frameBase + callee.hiddenThis.parameter.offset,
                context, size_t.sizeof);

        if (callee.variadicCursor == size_t.max)
            return;

        if (callee.variadicTypes != size_t.max && hasTypes) {
            memcpy(frameBase + callee.variadicTypes,
                packed + slots.variadicTypes, size_t.sizeof);
            memcpy(frameBase + callee.variadicCursor,
                packed + slots.variadicCursor, size_t.sizeof);
            return;
        }

        const unread = flow.unread;
        TypeFacts[] facts;
        foreach (argument; unread)
            facts ~= flow.argumentAt(argument).facts;
        const plan = VariadicLayout.of(facts);
        auto storage = _frames.reserve(plan.size, plan.alignment);
        plan.initialize(storage);
        foreach (i, offset; plan.offsets)
            memcpy(storage + offset, addressOf(unread[i]), facts[i].size);
        checkedStoreIntegral(frameBase + callee.variadicCursor, cast(size_t) storage,
            size_t.sizeof);
    }

    private void initializeDefault(
        Type type,
        in TypeFacts facts,
        ubyte* place,
        in Loc loc,
    ) {
        import core.stdc.string: memcpy;

        const bytes = _nativeData.initialValue(type, loc);
        assert(bytes.length == facts.size);
        memcpy(place, bytes.ptr, bytes.length);
    }

    // The four hooks `snakebite.language.storage.lifetime.applyStep` and
    // `driveInit` drive, one per `InitStep.Kind`, each run at `base`, the
    // aggregate's own bytes directly - `visit(StructLiteralExp)` passes
    // `_place`, `finishNew` the fresh allocation, both already plain
    // `ubyte*` here since the interpreter never distinguishes a value
    // place from a pointer the way the bytecode compiler's frame offsets
    // do.

    // Satisfies `lifetime`'s `Hooks` contract: forwards each
    // `InitStep.Kind` to the matching `apply*Step` method below, at
    // whichever `base` its call site is writing into. Built once per
    // call site instead of the four lambdas each used to build.
    private struct AggregateInitHooks {
        private Evaluator _evaluator;
        private ubyte* _base;

        public void applyVthis(InitStep step) {
            _evaluator.applyVthisStep(step, _base);
        }
        public void applyValue(InitStep step) {
            _evaluator.applyValueStep(step, _base);
        }
        public void applyBitfield(InitStep step) {
            _evaluator.applyBitfieldStep(step, _base);
        }
        public void applyBroadcast(InitStep step) {
            _evaluator.applyBroadcastStep(step, _base);
        }
    }

    // A nested class's `vthis` reads `NewExp.thisexp` directly
    // (`step.source`), then adds `sourceAdjustment` if `thisexp`'s static
    // type is a base-class view narrower than the nested class's actual
    // lexical parent - see `classVthisStep`'s own doc (`lifetime.d`).
    package void applyVthisStep(InitStep step, ubyte* base) {
        import snakebite.native.value: checkedLoadIntegral, checkedStoreIntegral;

        if (step.source !is null) {
            evaluate(step.source, step.type, step.facts, base + step.offset);
            if (step.sourceAdjustment != 0)
                checkedStoreIntegral(
                    base + step.offset,
                    cast(ulong) (checkedLoadIntegral(base + step.offset,
                        step.facts.size, false) + step.sourceAdjustment),
                    step.facts.size,
                );
            return;
        }

        checkedStoreIntegral(
            base + step.offset,
            callContextOf(contextSourceOf(_function, step.contextOwner)),
            size_t.sizeof,
        );
    }

    private void applyValueStep(InitStep step, ubyte* base) {
        evaluate(step.source, step.type, step.facts, base + step.offset);
    }

    private void applyBitfieldStep(InitStep step, ubyte* base) {
        import snakebite.native.value: checkedLoadIntegral;

        auto value = _frames.push(step.facts.size, step.facts.alignment);
        evaluate(step.source, step.type, step.facts, value.base);
        storeBitfieldAt(step.field, base + step.offset,
            checkedLoadIntegral(value.base, step.facts.size, !step.facts.isUnsigned));
    }

    private void applyBroadcastStep(InitStep step, ubyte* base) {
        import core.stdc.string: memcpy;

        auto value = _frames.push(step.facts.size, step.facts.alignment);
        evaluate(step.source, step.type, step.facts, value.base);
        foreach (i; 0 .. step.count)
            memcpy(base + step.offset + i * step.facts.size, value.base,
                step.facts.size);
    }

    override void visit(StructLiteralExp expression) {
        import core.stdc.string: memset;
        import snakebite.frontend.typefacts: isStoredLiteral;

        if (expression.useStaticInit) {
            import core.stdc.string: memcpy;

            const image = _nativeData.initialValue(
                expression.type, expression.loc);
            memcpy(_place, image.ptr, _facts.size);
            return;
        }

        if (isStoredLiteral(expression)) {
            _nativeData.write(_type, _facts, expression, _place);
            return;
        }

        auto structType = _type.baseType.isTypeStruct;
        assert(structType !is null && structType.sym == expression.sd,
            "a struct literal destination has the same struct type");

        import snakebite.language.storage.lifetime: applyStep;

        auto plan = _shared.facts.structLiteralOf(expression);
        if (plan.zeroFill)
            memset(_place, 0, _facts.size);

        auto hooks = AggregateInitHooks(this, cast(ubyte*) _place);
        foreach (step; plan.steps)
            applyStep(hooks, step);
    }

    protected override void visitUnloweredCat(CatExp expression) {
        visit(cast(Expression) expression);
    }

    // `~=` appending a `dchar` (`CatDcharAssignExp`, `EXP.concatenateDcharAssign`)
    // takes neither of the two paths above: dmd's semantic pass
    // (`expressionsem.d`'s `CatAssignExp.visit`) builds `.lowering` only for
    // `EXP.concatenateAssign` and `EXP.concatenateElemAssign`, leaving this
    // case's `.lowering` null and its UTF encoding plus the append itself
    // entirely to glue-layer codegen (`e2ir.d`'s `visitCatAssign`), which
    // calls `_d_arrayappendcd` (`char[]`) or `_d_arrayappendwd` (`wchar[]`)
    // directly by linker symbol - never through an AST `CallExp` any visitor
    // could walk. This resolves and calls that same compiled hook a real
    // build would, rather than reimplementing the UTF-8/UTF-16 encoding
    // here, through the same `rawPlanOf`/`callPlan` shape `failArrayBounds`
    // uses for a druntime hook with no `FuncDeclaration` of its own - the
    // bytecode compiler's own `visitUnloweredCatDcharAssign` does the
    // same. A plain cast of the resolved address to a function pointer
    // would make the D compiler emit the call, and ADR-0001 keeps the
    // assembly stub as the only place a forward call across the barrier
    // is made (issue #334 step 7). The hook takes the array by `ref` and
    // appends into it in place, so its own return value (that same
    // `{length, pointer}` pair) is never read back - the plan declares no
    // return register - and the updated pair is copied out of the array's
    // own storage instead.
    override void visitUnloweredCatDcharAssign(CatDcharAssignExp expression) {
        import core.stdc.string: memcpy;

        auto plan = dcharAppendPlanOf(expression);
        auto array = addressOf(expression.e1);
        appendDchar(plan, array, cast(dchar) asIntegral(expression.e2));
        memcpy(_place, array, _facts.size);
    }

    extern(D) package const(CallPlan)* dcharAppendPlanOf(CatDcharAssignExp expression) {
        import snakebite.frontend.typefacts: typeFacts;
        import snakebite.language.call.druntimehook: dcharAppendHook, planOf;

        const hook = dcharAppendHook(typeFacts(expression.e1.type.nextOf).size);

        countForeignNameLookup;
        return planOf(*_plans, hook);
    }

    extern(D) package void appendDchar(const(CallPlan)* plan, void* array, dchar value) {
        const(void*)[2] arguments = [
            cast(const(void)*) &array, cast(const(void)*) &value,
        ];
        callPlan(plan, null, arguments[]);
    }

    // An associative-array literal has no glue-layer codegen of its own to
    // interpret. dmd stops with an error when it cannot find
    // `object._d_assocarrayliteralTX!(K, V)`, so every literal that reaches
    // a backend has its `lowering`.
    protected override void visitUnloweredAssocArrayLiteral(
            AssocArrayLiteralExp expression) {
        internalFailure("dmd lowers every associative-array literal in semantic");
    }

    override void visit(DotTypeExp expression) {
        expression.e1.accept(this);
    }

    override void visit(CommaExp expression) {
        // A struct constructor call's rvalue temporary (see
        // `structLiteralAddress`) may already have its fields written by
        // the constructor `expression.e1` runs - visiting the literal
        // again here, the ordinary way, would instead overwrite them with
        // the literal's own default fields. Routing through the same
        // slot and copying its bytes into `_place` keeps the constructor's
        // writes; every other `CommaExp` shape is unaffected, since
        // `structLiteralAddress` only ever does what `expression.e2.accept`
        // would have anyway when nothing bound the literal's address first.
        if (auto literal = expression.e2.isStructLiteralExp) {
            import core.stdc.string: memcpy;

            runForEffect(expression.e1);
            auto address = structLiteralAddress(literal);
            memcpy(_place, address, _facts.size);
            return;
        }

        runForEffect(expression.e1);
        expression.e2.accept(this);
    }

    // `expression.f` is already statically resolved (dmd resolves direct
    // calls during semantic analysis), so no name lookup or virtual
    // dispatch happens here. This caller reserves the callee's frame and
    // binds each argument into its slot - against its own frame, since
    // arguments are the caller's expressions - so the callee starts with
    // its frame ready-made and never builds one.
    //
    // Calls always go through the FFI call adapter. It copies a reference's
    // value into `_place` for this ordinary expression path; `addressOf`
    // uses `refCallAddress` when the expression itself is an lvalue.
    protected override void visitUnfoldedCall(CallExp expression) {
        _executeCallExpression(expression, _place);
    }

    package CallResult _executeCallExpression(
        CallExp expression, void* returnPlace,
    ) {
        import snakebite.frontend.dmd.functions: unresolvedCalleeOf;

        CallSelection.eachResolvedCalleePrefix(expression,
            (prefix) { runForEffect(prefix); });
        auto resolved = expression.f is null
            ? unresolvedCalleeOf(expression) : expression.f;
        auto callee = resolved is null
            ? calleeOf(expression)
            : Callee(resolved, null, false);
        if (resolved is null)
            return executeThroughValue(expression, callee, returnPlace);
        auto function_ = _callSelection.definitionOf(
            callee.function_,
            (declaration) => _program.linkedFunctionOf(declaration));

        void* classReceiver;
        auto receiver = classReceiverOf(expression, function_);
        if (receiver !is null)
            classReceiver = classReferenceOf(receiver);
        return executeCallOnReceiver(
            expression, returnPlace, callee, function_,
            false, receiver !is null, classReceiver);
    }

    // The call of a function pointer or a delegate whose value a caller has
    // already evaluated: `address` is the function word and `context` the
    // context word of a delegate.
    package CallResult _executeCallThroughValue(
        CallExp expression, void* returnPlace,
        void* address, void* context, in bool fromDelegate,
    ) {
        import snakebite.frontend.ast: nextOf;
        import snakebite.frontend.typefacts: baseType;

        static if (nullChecks)
            if (address is null)
                failNullDeref(expression.loc);
        auto callee = Callee(null, context, fromDelegate, address,
            fromDelegate
                ? expression.e1.type.baseType.nextOf.isTypeFunction
                : expression.e1.isPtrExp.type.isTypeFunction);
        return executeThroughValue(expression, callee, returnPlace);
    }

    // A callee reached through a value has no receiver expression: a
    // delegate carries its context, and a function pointer to a method
    // (`&C.f`) carries none, so that method runs with a null `this`. A
    // function pointer or delegate that is null has neither: the call goes
    // to address zero, as in compiled D.
    private CallResult executeThroughValue(
        CallExp expression, Callee callee, void* returnPlace,
    ) {
        ptrdiff_t adjustment;
        callee.function_ = guestFunctionOf(callee.address, adjustment);
        if (callee.function_ is null)
            return _callIndirect(expression, callee.type,
                callee.address, callee.context, callee.fromDelegate,
                returnPlace);
        callee.context = cast(ubyte*) callee.context + adjustment;
        auto function_ = _callSelection.definitionOf(
            callee.function_,
            (declaration) => _program.linkedFunctionOf(declaration));
        enum viaValue = true, hasReceiver = false;
        return executeCallOnReceiver(
            expression, returnPlace, callee, function_,
            viaValue, hasReceiver, null);
    }

    // The call of a statically resolved method, whose receiver object a
    // caller has already evaluated: the rest of `_executeCallExpression`.
    package CallResult _executeMethodCall(
        CallExp expression, void* returnPlace,
        FuncDeclaration method, void* classReceiver,
    ) {
        enum viaValue = false, hasReceiver = true;
        return executeCallOnReceiver(
            expression, returnPlace, Callee(expression.f, null, false),
            method, viaValue, hasReceiver, classReceiver);
    }

    private CallResult executeCallOnReceiver(
        CallExp expression, void* returnPlace, Callee callee,
        FuncDeclaration function_, in bool viaValue, in bool hasReceiver,
        void* classReceiver,
    ) {
        auto funcType = typeFunctionOf(function_);
        if (hasReceiver) {
            if (classReceiver is null && expression.readsVtable(function_)) {
                // The vtable read is where the null receiver is met, after
                // the arguments.
                const layout = callLayoutOf(function_);
                auto frame = bindFrame(expression, function_, layout);
                bindArguments(function_, expression.arguments,
                    expression.loc, frame.base, layout);
                static if (nullChecks)
                    failNullDeref(expression.loc);
                faultOnNullObject(classReceiver);
            }

            if (expression.readsVtable(function_)) {
                const address = _virtualAddress(function_, classReceiver);
                const target = _plans.guestTarget(address);
                if (target.word is null)
                    return _callIndirect(expression, funcType,
                        address, classReceiver, true, returnPlace);
                function_ = cast(FuncDeclaration) cast(void*) target.word;
                classReceiver = cast(ubyte*) classReceiver + target.adjustment;
            }
        }

        funcType = typeFunctionOf(function_);
        auto layout = callLayoutOf(function_);
        if (isNativeVariadic(function_)) {
            auto frame = bindFrame(
                expression, function_, layout, true, classReceiver);
            callVariadicNative(expression, expression.arguments, function_,
                frame.base, layout, _place);
            return CallResult.init;
        }

        const isVariadic = funcType.parameterList.varargs == VarArg.variadic;
        auto valueCall = viaValue
            ? valueCallOf(expression, callee.type, callee.fromDelegate)
            : null;
        auto frame = bindFrame(
            expression,
            function_,
            layout,
            isVariadic,
            classReceiver,
            callee.context,
            valueCall,
        );

        return executeCall(
            function_, returnPlace, frame.base, layout, expression,
            expression.arguments, valueCall,
        );
    }

    // Where the extra arguments of one call site go, which depends on
    // their types alone: built once for the site, by the first evaluator
    // that reaches it or by the preparation of a callback.
    package const(VariadicCallPlan)* variadicCallPlanOf(
        Expressions* arguments, in size_t firstExtra,
    ) {
        import snakebite.native.variadic: VariadicLayout;

        const key = cast(const(void)*) arguments;
        if (auto found = key in _shared.variadicCallPlans)
            return found;

        TypeFacts[] facts;
        foreach (argument; (*arguments)[firstExtra .. $])
            facts ~= factsOf(argument.type);
        return _shared.variadicCallPlans.insert(
            key, VariadicCallPlan(facts, VariadicLayout.of(facts)));
    }

    private void bindVariadicArguments(
        Expressions* arguments, ubyte* frame, const(FrameLayout)* layout,
    ) {
        import snakebite.native.value: checkedStoreIntegral;

        const hasTypes = layout.variadicTypes != size_t.max;
        const firstExtra = hasTypes + layout.parameters.length;
        const call = variadicCallPlanOf(arguments, firstExtra);
        auto storage = _frames.reserve(
            call.layout.size, call.layout.alignment);
        call.layout.initialize(storage);
        foreach (i, offset; call.layout.offsets) {
            auto argument = (*arguments)[firstExtra + i];
            evaluate(argument, argument.type, call.facts[i], storage + offset);
        }
        checkedStoreIntegral(frame + layout.variadicCursor, cast(size_t) storage,
            size_t.sizeof);
        if (!hasTypes)
            return;
        auto types = (*arguments)[0];
        evaluate(types, types.type, factsOf(types.type),
            frame + layout.variadicTypes);
    }

    // The one decision between a D-variadic function that runs as guest
    // code and one that host code runs, shared with every other way of
    // taking a function's address or calling it.
    private bool isNativeVariadic(FuncDeclaration function_) {
        import snakebite.frontend.ast: VarArg;

        return typeFunctionOf(function_).parameterList.varargs
                == VarArg.variadic
            && !_callSelection.isVariadicGuest(function_);
    }

    // The call plan depends on the types of the extra arguments at this
    // call site, so it is built here from `arguments`, before any of them
    // is evaluated. `frame` already holds the hidden `this`, if any.
    private void callVariadicNative(
        Expression callSite,
        Expressions* arguments,
        FuncDeclaration function_,
        ubyte* frame,
        const(FrameLayout)* layout,
        void* returnPlace,
    ) {
        auto preparation = CallAdapter.Arguments.of(
            typeFunctionOf(function_), arguments,
        );
        const plan = cachedCallPlan(callSite, function_,
            () => sitePlan(preparation, function_));
        bindArguments(function_, arguments, callSite.loc, frame, layout, true);

        const mark = _frames.mark;
        scope(exit) _frames.release(mark);
        auto slots = preparation.bind(
            layout.hiddenThis.variable is null ? null
                : frame + layout.hiddenThis.parameter.offset,
            (i) => frame + layout.parameters[i].offset,
            &evaluateBarrierArgument,
        );
        callPlan(plan, returnPlace, slots.values);
    }

    extern(D) private void* evaluateBarrierArgument(
        CallAdapter.Arguments.Value value,
    ) {
        auto storage = _frames.reserve(value.facts.size, value.facts.alignment);
        evaluate(value.expression, value.expression.type, value.facts, storage);
        if (!value.readsField)
            return storage;

        import core.stdc.string: memcpy;

        const field = *cast(ubyte**) storage + value.fieldOffset;
        auto result = _frames.reserve(
            value.fieldFacts.size, value.fieldFacts.alignment,
        );
        memcpy(result, field, value.fieldFacts.size);
        return result;
    }

    // The read of the header of an object that is null, which is the fault
    // that compiled D has at a virtual call and in druntime at a `throw`. The
    // load is volatile so that it is not removed.
    private noreturn faultOnNullObject(in void* object) {
        import core.volatile: volatileLoad;

        volatileLoad(cast(size_t*) object);
        internalFailure("a null object faults at the header read");
    }

    private void* _virtualAddress(
        FuncDeclaration method, void* receiver,
    ) {
        import snakebite.native.value: virtualFunctionWord;

        return virtualFunctionWord(receiver, method.vtblIndex);
    }

    private CallResult _callIndirect(
        CallExp expression, TypeFunction type, const(void)* address,
        void* context, bool hasContext, void* returnPlace,
    ) {
        import snakebite.frontend.ast: VarArg;
        if (type.parameterList.varargs == VarArg.variadic)
            return _callVariadicIndirect(
                expression, type, address, context, hasContext, returnPlace);

        const layout = FrameLayout.ofParameters(
            type, _shared.signatures, hasContext);
        auto frame = _frames.push(layout.size, layout.alignment);
        _bindArguments(type, expression.arguments, expression.loc,
            frame.base, &layout);
        auto arguments = CallArguments(layout.parameters.length + hasContext);
        auto values = arguments.values;
        if (hasContext)
            values[0] = &context;
        foreach (i, parameter; layout.parameters)
            values[i + hasContext] = frame.base + parameter.offset;
        return CallAdapter.ofType(type).invoke(returnPlace, null, values,
            (place, arguments) {
                crossNative({
                    _plans.signatureOf(type, hasContext).callAt(
                        address, place, arguments);
                });
            });
    }

    private CallResult _callVariadicIndirect(
        CallExp expression, TypeFunction type, const(void)* address,
        void* context, bool hasContext, void* returnPlace,
    ) {
        auto preparation = CallAdapter.Arguments.of(
            type, expression.arguments,
        );
        // Dropped after this execution: nothing keeps it.
        const plan = preparation.prepareAtAddress(
            *_plans, address, hasContext,
        );
        const layout = FrameLayout.ofParameters(
            type, _shared.signatures, hasContext);
        auto frame = _frames.push(layout.size, layout.alignment);
        _bindArguments(type, expression.arguments, expression.loc,
            frame.base, &layout, true);

        const mark = _frames.mark;
        scope(exit) _frames.release(mark);
        auto slots = preparation.bind(
            hasContext ? &context : null,
            (i) => frame.base + layout.parameters[i].offset,
            &evaluateBarrierArgument,
        );
        crossNative({ plan.callAt(address, returnPlace, slots.values); });
        return CallResult.init;
    }

    private struct Callee {
        FuncDeclaration function_;
        void* context;
        bool fromDelegate;
        void* address;
        TypeFunction type;
    }

    // The callee of a call dmd left unresolved: one reached through a
    // value rather than a name, which for this interpreter means either a
    // delegate or a plain function pointer. Stored values hold callable
    // addresses; callback writeback can also return a registered guest
    // word. A delegate's context word is passed directly into
    // the callee's hidden context slot, since the delegate may be called
    // after the function that created it has returned; a function pointer
    // has no context word, so it never carries one.
    //
    // dmd lowers `fn(args)` on a function-pointer-typed `fn` to
    // `(*fn)(args)`, so the call's `e1` is a `PtrExp` whose own type is the
    // pointed-to `Tfunction`, not `Tpointer` - `deref.e1` is the pointer
    // expression itself, read with `asPointer` the same way any other
    // dereference reads what it points at.
    //
    // The callee kind comes from `callee.type`, not from whether `callee`
    // is a `PtrExp` (`isIndirectDelegateCall`'s own doc): a pointer to a
    // delegate (`key in aa` on a delegate-valued associative array, or
    // `&someDelegateVariable`) dereferences with the same `(*p)(args)`
    // syntax dmd's own function-pointer-call lowering produces, but
    // `callee.type` there is `Tdelegate`, not the `Tfunction` a
    // dereferenced function pointer's type always is.
    private Callee calleeOf(CallExp expression) {
        import snakebite.language.call.selection: isIndirectDelegateCall;
        import snakebite.native.value:
            delegateContextOffset, delegateFunctionOffset, delegateValueSize,
            checkedLoadIntegral;
        import std.conv: text;

        auto callee = expression.e1;
        if (!isIndirectDelegateCall(callee.type)) {
            auto deref = callee.isPtrExp;
            if (deref is null)
                internalFailure("dmd wraps a call through a function pointer in a "
                    ~ "`PtrExp`");

            auto function_ = cast(FuncDeclaration) asPointer(deref.e1);
            auto type = deref.type.isTypeFunction;
            if (function_ is null) {
                static if (nullChecks)
                    failNullDeref(expression.loc);
                return Callee(null, null, false, null, type);
            }

            return Callee(null, null, false, cast(void*) function_, type);
        }

        const facts = factsOf(callee.type);
        assert(facts.size == delegateValueSize
                && facts.alignment <= size_t.sizeof,
            "a delegate is not two words on this target");

        align(size_t.sizeof) ubyte[delegateValueSize] value = void;
        evaluate(callee, callee.type, facts, value.ptr);

        const context = checkedLoadIntegral(
            value.ptr + delegateContextOffset, size_t.sizeof, false);

        auto function_ = cast(FuncDeclaration) cast(void*) checkedLoadIntegral(
            value.ptr + delegateFunctionOffset, size_t.sizeof, false);
        auto type = callee.type.nextOf.isTypeFunction;
        if (function_ is null) {
            static if (nullChecks)
                failNullDeref(expression.loc);
            return Callee(null, cast(void*) context, true, null, type);
        }
        return Callee(null, cast(void*) context, true,
            cast(void*) function_, type);
    }

    // The guest function that the word of a function pointer or delegate
    // names, and the adjustment of its context. A word is a guest function
    // itself, or the address of a callback entry; null for a word that is
    // neither, which host code runs.
    package FuncDeclaration guestFunctionOf(
        const(void)* word, out ptrdiff_t adjustment,
    ) {
        if (auto declaration = word in _shared.callableDeclarations)
            return *declaration;
        if (_plans.isGuestWord(word))
            return cast(FuncDeclaration) cast(void*) word;
        const target = _plans.guestTarget(word);
        adjustment = target.adjustment;
        return cast(FuncDeclaration) cast(void*) target.word;
    }

    private void* classReferenceOf(Expression expression) {
        import snakebite.native.value: checkedLoadIntegral;
        import std.conv: text;

        assert(expression.type.baseType.ty == Tclass,
            "dmd gives a member call a receiver expression of class type");

        const facts = factsOf(expression.type);
        align(size_t.sizeof) ubyte[size_t.sizeof] value = void;
        evaluate(expression, expression.type, facts, value.ptr);
        return cast(void*) checkedLoadIntegral(value.ptr, facts.size, false);
    }

    // The receiver is evaluated before argument binding starts. The shared
    // construction operation can then protect that receiver while arguments
    // and the callee run.
    private FrameStack.Frame bindFrame(
        CallExp expression,
        FuncDeclaration function_,
        const(FrameLayout)* layout,
        in bool allowExtra = false,
        void* classReceiver = null,
        void* delegateContext = null,
        ValueCall* valueCall = null,
    ) {
        import std.algorithm: max;
        import snakebite.native.value: checkedStoreIntegral;
        import snakebite.language.call.selection: arityMismatches;
        import snakebite.frontend.dmd.delegates: outerFunctionOf;

        // The callee's parameter types, which a body-less declaration has
        // just as much as one with a body - unlike `parameters`, which
        // only a body has.
        auto parameterList = typeFunctionOf(function_).parameterList;
        auto arguments = expression.arguments;
        const mismatch = valueCall is null
            ? arityMismatches(parameterList, arguments, allowExtra)
            : valueCall.mismatches(arguments);
        if (mismatch)
            internalFailure("dmd checks a call's arity; a variadic call allows "
                ~ "extra arguments");

        // The arguments of a call through a value sit in a frame that is as
        // large as the one of the value's type, which can need more room than
        // the callee's own.
        const slots = valueCall is null
            ? layout : valueCall.layoutFor(layout.hiddenThis.variable !is null);
        auto frame = pushCallFrame(_frames,
            max(layout.size, slots.size), max(layout.alignment, slots.alignment));

        // `vthis` is dmd's one declaration for both hidden context
        // kinds: a method's `this`, and a nested function's static
        // chain. Which one this callee has is what `isThis` says.
        // The shared layout excludes unused lambda contexts even when
        // dmd retains their `vthis` declarations.
        if (layout.hiddenThis.variable !is null) {
            const hidden = valueCall !is null
                ? cast(size_t) delegateContext
                : hiddenArgumentOf(expression, function_, classReceiver);
            checkedStoreIntegral(
                frame.base + layout.hiddenThis.parameter.offset,
                hidden, size_t.sizeof,
            );
        }

        return frame;
    }

    // The value of `function_`'s hidden argument for a direct call:
    // the receiver, or a nested callee's enclosing context, or the address
    // of the pair of contexts when the callee has two.
    private size_t hiddenArgumentOf(
        CallExp expression,
        FuncDeclaration function_,
        void* classReceiver,
    ) {
        const first = firstContextOf(expression, function_, classReceiver);
        const plan = pairPlanOf(_function, function_, expression.vthis2);
        return plan.variable is null ? first : storeContextPair(plan, first);
    }

    // Word 0 of a dual-context callee's pair, and the whole hidden
    // argument of any other callee.
    private size_t firstContextOf(
        CallExp expression,
        FuncDeclaration function_,
        void* classReceiver,
    ) {
        import snakebite.frontend.dmd.dispatch: CallReceiver, receiverOf;

        // DMD expressions must stay mutable for backend evaluation.
        auto receiver = receiverOf(expression, function_);
        final switch (receiver.kind) with (CallReceiver.Kind) {
        case enclosing:
            return callContextOf(*calleeContextPlanOf(expression, function_));
        case classValue:
            return cast(size_t) classReceiver;
        case aggregateAddress:
            return cast(size_t) addressOf(receiver.expression);
        case implicitThis:
            return thisValueOf(_function.vthis);
        }
    }

    extern(D) package const(ContextSource)* calleeContextPlanOf(
        CallExp expression,
        FuncDeclaration callee,
    ) {
        const key = CallSiteKey(cast(const(void)*) expression,
            cast(const(void)*) callee);
        auto recent = &_recentCalleeContexts[
            (cast(size_t) cast(void*) expression >> 4) & 15];
        if (key == recent.key)
            return recent.plan;

        // Preparation supplies its caller; execution supplies the active one.
        auto caller = plannedFunction;
        const plan = _shared.facts.contextOf(expression, caller, callee);
        *recent = CalleeContextSlot(key, plan);
        return plan;
    }

    // The context a direct call hands over, which is always reachable from
    // the caller.
    private size_t callContextOf(in ContextSource source) {
        const context = contextValueOf(source);
        assert(context != 0 || source.kind == ContextSource.Kind.none,
            "a direct call's enclosing function is on the static chain");
        return context;
    }

    private size_t contextValueOf(in ContextSource source) {
        import snakebite.native.value: checkedLoadIntegral;

        final switch (source.kind) with (ContextSource.Kind) {
        case none:
            return 0;
        case frame:
            return cast(size_t) tryContextOf(cast() source.function_);
        case receiver:
            auto value = source.throughPair
                ? hiddenValueOf(cast() source.function_.vthis, source.pairOffset)
                : thisValueOf(cast() source.function_.vthis);
            foreach (offset; source.fields)
                value = cast(size_t) checkedLoadIntegral(
                    cast(ubyte*) value + offset, size_t.sizeof, false);
            return value;
        case overrider:
            import snakebite.native.value: checkedStoreIntegral;

            auto word = _frames.reserve(size_t.sizeof, size_t.alignof);
            checkedStoreIntegral(
                word,
                thisValueOf(cast() _function.vthis) + source.receiverAdjustment,
                size_t.sizeof,
            );
            return cast(size_t) word - source.slotOffset;
        }
    }

    // Fills the pair in the storage of its variable and returns its
    // address, the hidden argument of a callee with two contexts.
    private size_t storeContextPair(in PairPlan plan, in size_t first) {
        import snakebite.native.value: checkedStoreIntegral;

        auto pair = storageOf(cast() plan.variable);
        checkedStoreIntegral(pair + plan.receiverOffset, first, size_t.sizeof);
        checkedStoreIntegral(
            pair + plan.outerOffset, callContextOf(plan.outer), size_t.sizeof);
        return cast(size_t) pair;
    }

    // The address a call hands back for `addressOf` when the call itself is
    // the lvalue - `pick(a, b, true) = 5;`'s left side, or a `ref` argument
    // bound to another call's `ref` result. The FFI call adapter validates
    // that the result is a reference.
    private void* refCallAddress(CallExp expression) {
        return _executeCallExpression(expression, null).address;
    }

    // The address of a call's own return value, for `addressOf` when the
    // call returns by value rather than by `ref` - a function returning a
    // struct that another constructor call takes by address, with no
    // variable of its own to hold it. A frame slot sized for the return
    // type stands in for that missing variable, and the call fills it the
    // same way it would fill any other destination.
    //
    // The slot itself outlives this function: whatever `addressOf` this
    // ran for (ordinarily binding another call's `this` or a by-address
    // argument) keeps using the address after this returns. The statement
    // that owns the enclosing full expression is what releases it
    // (`releaseTemporariesSince`) - not this function, and not `Frame`'s
    // own RAII, which would pop it the instant this returns instead.
    private void* valueCallAddress(
        CallExp expression,
    ) {
        const facts = factsOf(expression.type);
        auto base = _temporaries.reserveValue(
            facts.size,
            facts.alignment,
        );

        _executeCallExpression(expression, base);
        return base;
    }

    // A struct constructor call's rvalue temporary reaches its frame slot
    // here, whichever of its two visits (the constructor's hidden `this`,
    // or the `CommaExp` naming the result) runs first - see `_temporaries`.
    // The first visit reserves the slot and default-initializes the
    // literal's own fields into it, exactly as a plain struct literal
    // would into `_place`; the constructor that runs next (in
    // `CommaExp.e1`) then writes its own fields on top.
    //
    // Recursion can revisit the same node before the outer visit's slot
    // is released - a constructor whose body calls back into the
    // function that is itself mid-construction of this same literal (see
    // the re-entrancy test in `structs.d`). Without `_temporariesFloor`,
    // a plain search over every entry would find the outer, still-live
    // slot instead of reserving a fresh one for the inner activation, and
    // the two activations would clobber each other's fields. Bounding
    // the search to `_temporariesFloor .. $` keeps each activation's
    // pairing within its own full expression: the outer entry sits below
    // the floor the inner activation's full expression raised, so it is
    // invisible until that inner full expression ends and lowers the
    // floor again.
    private void* structLiteralAddress(StructLiteralExp literal) {
        const facts = factsOf(literal.type);

        return _temporaries.structLiteralAddress(
            literal,
            facts.size,
            facts.alignment,
            facts,
            &initializeTemporary,
        );
    }

    private extern(C++) void initializeTemporary(
        StructLiteralExp literal,
        in TypeFacts facts,
        ubyte* base,
    ) {
        evaluate(literal, literal.type, facts, base);
    }

    // Evaluates `expression` into `type.size` bytes at `place`, then
    // restores the surrounding destination.
    private void evaluate(Expression expression, Type type, void* place) {
        evaluate(expression, type, factsOf(type), place);
    }

    // As above, but for a caller that already holds `type`'s facts - from
    // a `FrameLayout` slot, or its own `factsOf` call a moment ago - so
    // this does not pay a second lookup for the same type.
    private void evaluate(
        Expression expression,
        Type type,
        in TypeFacts facts,
        void* place,
    ) {
        auto savedType = _type;
        auto savedFacts = _facts;
        auto savedPlace = _place;
        scope(exit) {
            _type = savedType;
            _facts = savedFacts;
            _place = savedPlace;
        }

        _type = type;
        _facts = facts;
        _place = place;
        expression.accept(this);
    }
}

private template complexOperation(string op) {
    import snakebite.native.value: ComplexOperation;

    static if (op == "+")
        enum complexOperation = ComplexOperation.add;
    else static if (op == "-")
        enum complexOperation = ComplexOperation.subtract;
    else static if (op == "*")
        enum complexOperation = ComplexOperation.multiply;
    else static if (op == "/")
        enum complexOperation = ComplexOperation.divide;
    else static if (op == "%")
        enum complexOperation = ComplexOperation.modulo;
    else
        static assert(0, "`" ~ op ~ "` is not a complex operator");
}

// Copies both halves of a complex value between part widths.
private void convertComplex(
    void* destination, in size_t destinationPart,
    in void* source, in size_t sourcePart,
) {
    import snakebite.native.value: loadFloating, storeFloating;

    const re = loadFloating(source, sourcePart);
    const im = loadFloating(cast(const(ubyte)*) source + sourcePart,
        sourcePart);
    storeFloating(destination, re, destinationPart);
    storeFloating(cast(ubyte*) destination + destinationPart, im,
        destinationPart);
}

// Both operands already have the operation's own type, and every narrower
// width widens to `real` exactly, so narrowing each operand back recovers
// it and the operation then rounds once, in that precision, as compiled D
// does.
private real floatingResult(string op)(in real a, in real b, in size_t size) {
    if (size == float.sizeof)
        return mixin("cast(float) a " ~ op ~ " cast(float) b");
    if (size == double.sizeof)
        return mixin("cast(double) a " ~ op ~ " cast(double) b");
    assert(size == real.sizeof, "no native layout for this floating width");
    return mixin("a " ~ op ~ " b");
}

// A (nested function, enclosing function) pair, by address: which chain of
// hops leads from the one's frame to the other's context is fixed for
// the pair.
private struct StaticChainKey {
    const(void)* from;
    const(void)* to;
}

// One evaluator's view of a shared table (ADR-0006): an answer worked
// out on a cold path, under the compiler lock, kept for the life of the
// program, and read back by key on a hot one without a lock. The number
// of times this evaluator has probed it is counted.
//
// The count is what makes it a type rather than a table declaration.
// Every probe of one of these is a hash of a pointer on a path the
// evaluator takes per node it visits, so how many of them a guest
// construct needs is a property worth asserting on, and a probe of a
// table that is already a `Cache` is counted without whoever adds it
// having to know the count exists.
//
// That is the whole of what the count covers: reads of the tables that
// are `Cache`s. A probe made inside `FrameLayout` or `PlanCache` to
// answer one query, and `build` below - itself a probe, though only ever
// on a cold path - are outside it. What this feeds is a budget on the
// paths it does cover, not a fence around the evaluator.
//
// The count itself is `bin/ut` only: an unconditional increment here
// would be exactly the per-node cost it exists to measure.
private struct Cache(Key, Value) {
    import snakebite.host.sharedtable: SharedTable;

    private SharedTable!(Key, Value)* _table;
    version(unittest) private size_t _lookups;

    public Value* opBinaryRight(string op: "in")(Key key) {
        version(unittest) ++_lookups;

        return key in *_table;
    }

    // The slow path: runs `make` and stores its answer, unless another
    // thread's own `build` for the same key already stored one first -
    // `_table.insert` (`SharedTable`, ADR-0006) keeps the first value
    // and hands every caller that same one back, under its own table
    // lock, so two threads racing the same miss cannot corrupt this
    // cache or disagree about the answer.
    //
    // `make` is never wrapped in the frontend compiler lock here: this
    // cache's own data is a `SharedTable`, which brings its own lock, so
    // nothing about *this* table needs the frontend one. The dmd forward
    // references a particular `make` (`buildLayout`, `buildCallShape`,
    // ...) can still need to resolve are its own concern, taken only
    // where they happen and only while dmd has not already resolved
    // them (`snakebite.frontend.compiler.forceIfNeeded`), not a blanket
    // lock around every `build` regardless of whether this key's own
    // `make` still needs one. A `make` that races another thread's
    // `make` for the same key redoes the same (by then always safe,
    // read-only) work twice; `insert` below throws the loser's answer
    // away, never both.
    public Value* build(Key key, scope Value delegate() make) {
        return _table.insert(key, make());
    }

    version(unittest)
    public size_t lookups() @safe @nogc nothrow pure const scope {
        return _lookups;
    }
}



// A function body is analysed only in the compile unit that compiles this
// module, whereas a module-scope `static assert` runs again in every unit
// that imports it.
private void assertEveryNodeHandled() {
    static assert(
        imported!"snakebite.language.traversal.coverage".AssertEveryNodeHandled!(Evaluator!false));
}
