module snakebite.backends.bytecode.vm;

version = ObserveGuestPath;


private:


import snakebite.failure.report: internalFailure;
import snakebite.backends.bytecode.jit: jitSupported;
import snakebite.backends.bytecode.jitsetting: JitSetting;
static if (jitSupported)
    import snakebite.backends.bytecode.jit: ObservedEdge, Scratch;


import snakebite.ffi.callplanstore: CallPlanStore;
import snakebite.ffi.callplan:
    CallPlan, directWordCallTarget, executeCallPlan, executeHostCallPlan,
    executeIndirectCallPlan, guestWordOf;
import snakebite.native.signature: ArgumentFlow, Shape, Signature;
import snakebite.backends.bytecode.handlertable: HandlerTable;
import snakebite.backends.bytecode.relocation:
    hostCode, Place, plain, Reloc, relocated, setBy, unsaved;
import snakebite.native.address: Address, Target;
import snakebite.builtin.call: BuiltinCall;
import snakebite.stack.hostcall: HostCallLayout;
import snakebite.failure.halt: HaltAction, isHalt;
import snakebite.failure.inflight:
    catchMatches, ExceptionsInFlight, GuestCall, InFlight, isLost,
    runForHost, Taker;
import snakebite.native.arguments: CallArguments;
import snakebite.ffi.load: callDirectWords, Load, loadWidth, loadWord;
import snakebite.native.value: TypeFacts;
import snakebite.native.value:
    CastKind, ComplexOperation, floatingToBool, loadFloating, loadSigned,
    loadUnsigned, shiftCount, storeFloating, storeIntegral;
import object: Throwable, TypeInfo_Class;
import std.meta: AliasSeq, staticIndexOf;
import std.algorithm.searching: canFind;
import std.traits: EnumMembers, TemplateArgsOf, TemplateOf;
import std.typecons: Nullable;

private alias storeWidth = storeIntegral;


// One argument a call instruction copies from the caller's frame into the
// callee's, at compile time already resolved to both sides' byte offsets
// and the width to copy - the same three numbers `opCopy` needs for a
// same-frame copy, just crossing into a frame that does not exist yet
// when the call instruction runs.
public struct Arg {
    @plain package size_t callerOffset;
    @plain package size_t calleeOffset;
    @plain package size_t width;
}


// One call site: how `opCall` reaches its callee, the arguments to hand
// it, and the width of the value it hands back (`0` for a `void` callee).
// This is the whole interface the bytecode compiler and this VM agree on
// for a call: the compiler picks a `Kind` and builds the site through
// that kind's own factory below, and `opCall`'s `final switch` reads back
// only the fields its `Kind` names: `guest` and `native` each read either
// the prepared value or the delegate that prepares it on first execution.
public struct CallSite {
    public enum Kind {
        // `callee` names a compiled function, or `prepareGuest` compiles
        // and caches it when the call first executes.
        guest,
        // `nativePlan` is a `snakebite.ffi.callplan.CallPlan`, run
        // through `executeCallPlan` - prepared either for a
        // guest-declared `extern(C)` function or for a druntime hook the
        // compiler resolved by linker symbol (an allocation, a `~=`
        // dchar append, a bounds check): the same shape either way, so
        // this VM hardcodes no druntime signature for any of them.
        // A target that the process does not have is an unbound plan, which
        // the first execution binds (`snakebite.ffi.callplanstore.bound`).
        native,
        // `calleeSlotOffset` is the caller's own frame offset holding a
        // `const(Function)*` value read back at run time in place of a
        // fixed `callee` - a call through a function pointer or delegate
        // value. Native addresses, including vtable entries, use the
        // call site's prepared native plan.
        indirect,
        // An `indirect` call through a function pointer or a delegate value:
        // `value.signature` is the signature of the value's type, and a callee
        // with another signature reads its parameters by register. A virtual
        // call is an `indirect` site that also sets `value.signature`, for
        // the check of its call window.
        value,
        // `builtinEntry` is a `snakebite.builtin.call.BuiltinCall`,
        // resolved once by `CallSelection` (`snakebite.language.call.selection`)
        // and never re-resolved: a compiler intrinsic (`core.math.fabs`
        // and the like), which has no host symbol FFI could ever find, so this VM calls the entry
        // directly instead of going through `executeCallPlan`.
        builtin,
        // A call that a compile to a file makes to a function that the
        // compile does not define: a call to the name of `nativePlan`, made
        // from the signature alone. When the program is made ready to run,
        // `connect` makes it a `guest` or a `native` site, so no `named`
        // site runs. The member stays because the file holds the site before
        // its definition is known: the site keeps the arguments of a guest
        // definition and those of a native one, which differ for a variadic
        // call, and a `guest` or a `native` site keeps one list.
        named,
    }

    // `callee` already compiled, called directly.
    public static CallSite guest(
        const(Function)* callee, Arg[] args, size_t returnWidth,
    ) {
        CallSite site;
        site.kind = Kind.guest;
        site.callee = callee;
        site.args = args;
        site.returnWidth = returnWidth;
        return site;
    }

    public static CallSite guest(
        const(Function)* delegate() prepare, Arg[] args, size_t returnWidth,
    ) {
        auto site = guest(cast(const(Function)*) null, args, returnWidth);
        site.prepareGuest = prepare;
        return site;
    }

    // A `guest` site whose caller laid the callee's activation and parameter
    // slots out in a window of its own frame: `args` name the window slots,
    // and `opCall` writes nothing into them. See `Window`.
    public static CallSite guest(
        const(Function)* delegate() prepare, Arg[] args, size_t returnWidth,
        in Window window,
    ) {
        auto site = guest(prepare, args, returnWidth);
        site.useWindow(window);
        return site;
    }

    package void useWindow(in Window window) {
        windowSlot = window.baseSlot;
        windowDisp = window.activation;
        windowScratch = window.scratch;
        windowEnd = window.end;
        windowAlignment = window.alignment;
    }

    // Where a caller lays out one call. The frame of the caller holds a
    // pointer slot, `baseSlot`, that points past the end of its frame; all
    // offsets here are from that address. The callee activation starts at
    // `activation`, its parameter slots follow the activation header, and a
    // result that nothing reads goes to `scratch`. `end` is the first byte
    // after the parameter slots.
    public struct Window {
        package size_t baseSlot;
        package size_t activation;
        // The first parameter slot of the callee, which is the start of
        // its frame.
        package size_t frame;
        package size_t scratch;
        package size_t end;
        package uint alignment;

        // The callee frame alignment is only final when the callee is
        // compiled, because its temporaries can raise it. A window is never
        // less aligned than the temporaries that are usual, so such a callee
        // still fits.
        private enum uint minimumAlignment = 16;

        // The window of a call whose callee has parameters up to
        // `parametersEnd` and frame alignment `calleeAlignment`, laid out from
        // `depth`: the end of the windows that are still open around it.
        // `scratchBytes` is the size of a result that nothing reads.
        public static Window of(
            in size_t baseSlot, in size_t depth, in uint calleeAlignment,
            in size_t parametersEnd, in size_t scratchBytes,
            in uint scratchAlignment,
        ) {
            Window window;
            window.baseSlot = baseSlot;
            window.alignment = calleeAlignment > minimumAlignment
                ? calleeAlignment : minimumAlignment;
            const mask = size_t(window.alignment) - 1;
            window.scratch = (depth + scratchAlignment - 1)
                & ~(size_t(scratchAlignment) - 1);
            window.activation =
                (window.scratch + scratchBytes + mask) & ~mask;
            window.frame = window.activation
                + ((Activation.sizeof + mask) & ~mask);
            window.end = window.frame + parametersEnd;
            return window;
        }
    }

    // A prepared FFI plan for a native symbol, called through
    // `executeCallPlan`.
    public static CallSite native(
        const(CallPlan)* nativePlan, Arg[] args, size_t returnWidth,
    ) {
        CallSite site;
        site.kind = Kind.native;
        site.nativePlan = nativePlan;
        site.args = args;
        site.returnWidth = returnWidth;
        return site;
    }

    // `calleeSlotOffset` names the caller frame slot `opCall` reads the
    // callee's own address back out of at run time.
    // `args` feed a guest callee's frame; `nativeArgs` feed `nativePlan`.
    public static CallSite indirect(
        size_t calleeSlotOffset, Arg[] args, Arg[] nativeArgs,
        size_t returnWidth,
        const(CallPlan)* nativePlan = null,
        bool hasContext = false,
        const(Signature)* signature = null,
    ) {
        CallSite site;
        site.value.signature = signature;
        site.kind = Kind.indirect;
        site.nativePlan = nativePlan;
        site.calleeSlotOffset = calleeSlotOffset;
        site.hasContext = hasContext;
        site.args = args;
        site.nativeArgs = nativeArgs;
        site.returnWidth = returnWidth;
        return site;
    }

    // A call to the code that `nativePlan` names, from a declaration with
    // `signature` and a context when `hasContext`. `args` are what a guest
    // callee of the signature reads in its frame, and `nativeArgs` what the
    // plan reads. The two lists differ only for a variadic call, which has
    // no window: the frame of a variadic guest callee takes the `TypeInfo`
    // tuple of a D variadic and a cursor over the extra values, and the plan
    // takes the extra values themselves. A site with a window has one list
    // for both.
    public static CallSite named(
        const(CallPlan)* nativePlan,
        const(Signature)* signature,
        Arg[] args,
        Arg[] nativeArgs,
        in size_t returnWidth,
        in bool hasContext,
    ) {
        CallSite site;
        site.kind = Kind.named;
        site.nativePlan = nativePlan;
        site.value.signature = signature;
        site.args = args;
        site.nativeArgs = nativeArgs;
        site.returnWidth = returnWidth;
        site.hasContext = hasContext;
        return site;
    }

    // Makes a `named` site the call to the definition of its name, as a
    // linker connects a reference: a `guest` site when an SBC file defines
    // the name, else a `native` site, whose plan binds the code of the name
    // or throws the failure of a symbol that no object defines. A site of
    // any other kind stays as it is. A `native` site that the compiler makes
    // by itself, such as a call to a bounds failure function of druntime,
    // can call a name that an SBC file defines: its plan is bound here,
    // because `bindNewPlans` does not bind the plan of such a name.
    package void connect(ref const CallPlanStore plans) {
        final switch (kind) with (Kind) {
        case native:
            CallPlanStore.bindDefinedHere(nativePlan);
            return;
        case guest, indirect, value, builtin:
            return;
        case named:
            break;
        }
        const definition = plans.guestDefinitionOf(nativePlan);
        if (definition is null) {
            kind = Kind.native;
            args = nativeArgs;
            return;
        }
        kind = Kind.guest;
        // The names of a program (`snakebite.ffi.names`) keep a guest
        // function as an untyped address: the module of names is below the
        // bytecode backend and does not know its types.
        callee = cast(const(Function)*) definition;
        // The window was laid out from the declaration, before the callee
        // was known. A callee that a window cannot hold, or that reads the
        // arguments by register, takes the generic path, which copies the
        // arguments out of the window.
        if (!callee.windowCallable || readsByRegister(*callee))
            windowSlot = size_t.max;
    }

    // Whether `callee`, the definition of the name of a `guest` site that
    // `connect` made, has another signature or another context than the
    // declaration that the call uses. Native code then reads each parameter
    // from the register that the caller filled, and so does the call
    // (`redirectArguments`).
    package bool readsByRegister(ref const Function callee) const
            @safe pure nothrow @nogc {
        const calleeHasContext = callee.contextOffset != size_t.max;
        return value.signature !is null
            && (value.signature !is callee.signature
                || hasContext != calleeHasContext);
    }

    // No lazy-preparation overload: unlike `native`, a builtin's entry
    // is already resolved and never depends on a linker symbol lookup.
    public static CallSite builtin(
        BuiltinCall entry, Arg[] args, size_t returnWidth,
    ) {
        CallSite site;
        site.kind = Kind.builtin;
        site.builtinEntry = entry;
        site.args = args;
        site.returnWidth = returnWidth;
        return site;
    }

    // What a call through a value of a function type adds: the signature of
    // the type, and the variadic arguments of the call with their shapes. A
    // callee with another signature reads its parameters from the arguments
    // that are in the same registers (`ArgumentFlow`). `signature` is the
    // signature the call site expects of its callee: null for every call
    // that is neither through a value nor virtual.
    public struct ValueArguments {
        @relocated(Place.Section.callSite, Place.Field.valueSignature,
            Target.Kind.signature)
        package const(Signature)* signature;
        @plain package Arg[] surplus;
        @plain package const(Shape)[] surplusShapes;
    }

    @plain package Kind kind;
    @plain package ValueArguments value;
    @plain package Arg[] args;
    @plain package Arg[] nativeArgs;
    @plain package size_t returnWidth;
    @relocated(Place.Section.callSite, Place.Field.callee,
        Target.Kind.functionWord)
    package const(Function)* callee;
    // Null in a compiled program that is saved: every site is filled first.
    @plain package const(Function)* delegate() prepareGuest;
    // `size_t.max` unless the caller laid this call out in a `Window`.
    @plain package size_t windowSlot = size_t.max;
    @plain package size_t windowDisp;
    @plain package size_t windowScratch;
    @unsaved package size_t windowEnd;
    @plain package uint windowAlignment;
    // The number by which the compiler that made the call knows the callee, for
    // a call in a window.
    @unsaved package uint calleeNumber;

    // What `opCall` needs of a `guest` site whose callee is compiled, in
    // one place. The fields other than `state` are valid once `state` is
    // `ready`, and only a site with a call window becomes `ready`.
    package struct FastCall {
        package enum State : uint {
            unprepared,
            preparing,
            ready,
            notEligible,
        }

        @plain package uint state;
        @plain package const(Function)* callee;
        @plain package size_t frameBytes;
        @plain package size_t frameOffset;
        @plain package uint alignment;
        // Where the call stores the address of the result, and where it
        // stores the base of the call windows of the callee, both from the
        // frame of the callee. A callee that keeps neither gets them in a
        // field of its activation that nothing has read yet.
        @plain package size_t placeStore;
        @plain package size_t windowStore;
        // Where that base lies from the activation of the callee.
        @plain package size_t windowBase;
        // How far past the activation the committed bytes must reach: the
        // frame and the call windows of the callee.
        @plain package size_t reachBytes;

        // Copies every field but `state` and `callee` from `facts`.
        package void adopt(in FastCall facts) {
            frameBytes = facts.frameBytes;
            frameOffset = facts.frameOffset;
            alignment = facts.alignment;
            placeStore = facts.placeStore;
            windowStore = facts.windowStore;
            windowBase = facts.windowBase;
            reachBytes = facts.reachBytes;
        }

        // Sets every field but `state` and `callee` to what a call needs of
        // `function_`, a callee that a call window can hold.
        package static void measure(
            ref FastCall slot, in Function function_,
        ) {
            const alignment = function_.activationAlignment;
            slot.frameOffset =
                (Activation.sizeof + alignment - 1) & ~(size_t(alignment) - 1);
            slot.alignment = alignment;
            const frameEnd = slot.frameOffset + function_.frameSize;
            // Where the frame stack's top lies once the call claims the
            // frame: the activation is 16-aligned (a window is), so the
            // rounding lands on a multiple of `FrameStack.topAlignment`
            // with no work at the call.
            slot.frameBytes = (frameEnd + FrameStack.topAlignment - 1)
                & ~(size_t(FrameStack.topAlignment) - 1);
            const unusedStore = Activation.resume.offsetof - slot.frameOffset;
            slot.placeStore = function_.returnPlace.offset == size_t.max
                ? unusedStore : function_.returnPlace.offset;
            slot.windowStore = function_.windowSlot == size_t.max
                ? unusedStore : function_.windowSlot;
            slot.windowBase = (frameEnd + alignment - 1)
                & ~(size_t(alignment) - 1);
            slot.reachBytes = function_.windowSlot == size_t.max
                ? slot.frameBytes : slot.windowBase + function_.windowBytes;
        }
    }

    @setBy("prepareFast") package FastCall fast;

    package enum maxIndirectTargets = 4;

    static if (jitSupported && chainedDispatch) {
        // An eligible indirect target. The entry publishes the
        // callee and adjustment. Only the thread that claims callee writes
        // the other fields.
        package struct IndirectTarget {
            @plain package const(void)* entry;
            @plain package const(Function)* callee;
            @plain package ptrdiff_t adjustment;

            // Only the instance JIT lock can inspect or consume this record.
            @unsaved package const(ubyte)* coldHit;
            @unsaved package size_t unprofiledCall;

            pragma(inline, true)
            private const(void)* remember(const(void)* entry,
                const(Function)* callee, in ptrdiff_t adjustment,
            ) {
                import core.atomic: atomicLoad, atomicStore, cas, MemoryOrder;

                const published = atomicLoad!(MemoryOrder.acq)(this.entry);
                if (published !is null)
                    return published;
                if (atomicLoad!(MemoryOrder.raw)(this.callee) !is null
                        || !cas(&this.callee, cast(const(Function)*) null,
                            callee))
                    return null;
                this.adjustment = adjustment;
                atomicStore!(MemoryOrder.rel)(this.entry, entry);
                return entry;
            }
        }

        @setBy("rememberIndirectTarget") package IndirectTarget indirectTarget;
        @setBy("rememberIndirectTarget")
        package IndirectTarget[maxIndirectTargets - 1] moreIndirectTargets;

        // Keep the destination in process-private memory so a child can
        // link new code without changing the parent's dispatch.
        @unsaved package const(ubyte)* lateWindowEntry;

        pragma(inline, true)
        private size_t rememberIndirectTarget(bool link = false)(const(void)* entry,
            const(Function)* callee, in ptrdiff_t adjustment,
        ) const {
            import core.atomic: atomicLoad, MemoryOrder;

            static if (!link)
                if (atomicLoad!(MemoryOrder.raw)(
                        moreIndirectTargets[$ - 1].callee) !is null)
                    return maxIndirectTargets;
            foreach (index; 0 .. maxIndirectTargets) {
                const target = indirectTargetAt(index);
                const observed = (cast(IndirectTarget*) target)
                    .remember(entry, callee, adjustment);
                if (observed is entry)
                    return index;
                if (observed is null)
                    break;
            }
            return maxIndirectTargets;
        }

        package const(IndirectTarget)* indirectTargetAt(size_t index)
            const return pure @safe nothrow @nogc
        {
            return index == 0 ? &indirectTarget
                : &moreIndirectTargets[index - 1];
        }
    }

    // Compiles the callee of a `guest` site on its first call and keeps it
    // in `callee`: a later call reads the field, not `prepareGuest`. Two
    // threads that race here store the same value.
    package const(Function)* cacheCallee() const {
        import core.atomic: atomicLoad, atomicStore, MemoryOrder;

        auto cached = atomicLoad!(MemoryOrder.acq)(
            *cast(const(Function)**) &callee);
        if (cached !is null)
            return cached;
        auto compiled = prepareGuest();
        atomicStore!(MemoryOrder.rel)(
            *cast(const(Function)**) &callee, compiled);
        return compiled;
    }

    // True when `opCall` builds the activation of this site itself. The
    // first call decides once, for good: a site whose callee has a closure
    // or needs a context conversion stays `notEligible`. Only the thread
    // that wins the `preparing` state writes the fields, and it publishes
    // `state` last; a thread that loses takes the generic path for that
    // call.
    package bool prepareFast() const {
        import core.atomic: atomicLoad, atomicStore, cas, MemoryOrder;

        auto slot = cast(FastCall*) &fast;
        const state = atomicLoad!(MemoryOrder.acq)(
            *cast(shared(uint)*) &slot.state);
        if (state == FastCall.State.ready)
            return true;
        if (state != FastCall.State.unprepared)
            return false;
        if (!cas(cast(shared(uint)*) &slot.state,
                uint(FastCall.State.unprepared),
                uint(FastCall.State.preparing)))
            return false;
        const eligible = kind == Kind.guest && fill(*slot);
        atomicStore!(MemoryOrder.rel)(
            *cast(shared(uint)*) &slot.state,
            uint(eligible ? FastCall.State.ready : FastCall.State.notEligible));
        return eligible;
    }

    // Fills `slot` for a callee that a call window can hold: no closure and
    // no frame that needs a stricter alignment than the window gives. A
    // site that is not eligible takes the generic path, which copies the
    // arguments out of the window.
    private bool fill(ref FastCall slot) const {
        if (windowSlot == size_t.max)
            return false;
        const function_ = cacheCallee();
        if (function_.closureOffset != size_t.max)
            return false;
        assert(function_.frameAlignment > 0
            && (function_.frameAlignment & (function_.frameAlignment - 1)) == 0);
        assert(function_.windowCallable);
        if (function_.activationAlignment > windowAlignment)
            return false;
        slot.adopt(function_.windowFacts);
        slot.callee = function_;
        return true;
    }

    @relocated(Place.Section.callSite, Place.Field.nativePlan,
        Target.Kind.nativePlan)
    package const(CallPlan)* nativePlan;

    // A `native` site whose plan is zero to three word arguments and no
    // result or an integer result of one or two words called directly.
    // At run time, the thread that wins `preparing` writes the `direct*`
    // fields, then publishes the shape in `directState`. `direct` is one or
    // two whole arguments with a result of at most one word.
    // `twoWordsPairResult` passes two frame words in register order and
    // keeps a two-word frame result. `twoWordsIndirectPairResult` resolves
    // the result place through a frame address slot. `wide` handles other
    // direct shapes using `directLoads[a]`, how an argument is read, and
    // `directOrder[r]`, the argument that goes in integer register `r` (see
    // `directWordCallTarget`). `directSwapped` says the arguments are not in
    // register order.
    package enum DirectState : uint {
        unprepared,
        preparing,
        direct,
        general,
        wide,
        threeWordsSign32,
        threeWordsZero32,
        twoWordsPairResult,
        twoWordsIndirectPairResult,
    }

    @setBy("opCallNative") package uint directState;
    @setBy("opCallNative") package const(void)* directTarget;
    @setBy("opCallNative") package bool directSwapped;
    @setBy("opCallNative") package ubyte[3] directOrder;
    @setBy("opCallNative") package Load[3] directLoads;
    @hostCode package BuiltinCall builtinEntry;
    @plain package size_t calleeSlotOffset;
    @plain package bool hasContext;
    @plain package size_t cleanupStartIndex = size_t.max;
    @plain package size_t cleanupEndIndex = size_t.max;
    // Whether an exception runs the cleanup of a temporary: see
    // `snakebite.language.control.unwinding.endsTemporaries`.
    @plain package bool cleansOnThrow;
    // The number in the function of the full expression that has the temporary.
    @plain package size_t expression;
    @setBy("bindInstructionReferences") package const(void)* cleanupStart;
    @setBy("bindInstructionReferences") package const(void)* cleanupEnd;

    public static CallSite temporary() {
        CallSite site;
        return site;
    }
}


// One value moved from a function's activation frame into its closure.
// Both offsets and the width are resolved by the compiler before the VM
// runs.
package struct ClosureSlot {
    @plain package size_t sourceOffset;
    @plain package size_t closureOffset;
    @plain package size_t width;
}


// `opCall`'s own `pc.destination` operand, when the caller has nowhere for
// the call's result to go - a `void` callee, or a non-`void` one run at
// statement level for its effects alone. Not a byte offset any frame ever
// has, so it cannot collide with one: the frame of a compiled function
// stays far short of `size_t.max` bytes.
public enum discardResult = size_t.max;


// Storage operands retain byte-offset arithmetic for aggregate fields. The
// upper word names an address slot when the high bit is set; the lower word
// is the displacement from that address. Other instruction operands (branch
// targets, constants, and call sites) are decoded separately from storage.
package size_t indirectStorage(in size_t addressSlot) @safe pure nothrow @nogc {
    assert(addressSlot < (1UL << 31));
    return indirectBit | (addressSlot << 32);
}

package enum indirectBit = 1UL << 63;

// Whether a storage operand is a plain frame offset.
package bool isFrameOperand(in size_t operand) @safe pure nothrow @nogc {
    return (operand & indirectBit) == 0;
}

// The frame slot that holds the address of an indirect operand.
package size_t addressSlotOf(in size_t operand) @safe pure nothrow @nogc {
    return (operand >> 32) & addressSlotMask;
}

// How many bytes after its address the storage of an indirect operand is.
package size_t displacementOf(in size_t operand) @safe pure nothrow @nogc {
    return cast(uint) operand;
}

// The indirect operand `operand` with its address held in `addressSlot`.
package size_t withAddressSlot(in size_t operand, in size_t addressSlot)
        @safe pure nothrow @nogc {
    assert(addressSlot <= addressSlotMask);
    return (operand & ~(addressSlotMask << 32)) | (addressSlot << 32);
}

private enum addressSlotMask = 0x7fff_ffffUL;

// The fields of an instruction that name storage, in instruction order.
package enum Field : ubyte { destination, source, right }

// The handler adapter owns operand decoding. An operation receives native
// addresses for storage and integer words for immediates, so it cannot
// accidentally interpret a branch target or constant index as frame storage.
private enum OperandKind {
    storage,
    immediate,
    result,
    // Storage known to be a plain frame offset, never an address slot plus a
    // displacement: decoding has no test of the indirect bit.
    frame,
    // Storage known to be an address slot plus a displacement: decoding has no
    // test of the indirect bit either.
    split,
    // An operand the handler does not read, because the register argument
    // holds it. Its specialised form is `frame`, so that the handler's other
    // operands are decoded without the test too.
    unused,
}

// The kind a specialised handler decodes in place of `kind`.
private enum frameKind(OperandKind kind) = kind == OperandKind.storage
        || kind == OperandKind.unused
    ? OperandKind.frame : kind;

// `fixedWidth` is the width of the instruction's operands when the compiler
// chose a handler for exactly that width, or 0 to read it from the instruction.
// `rightKind` is the kind of the right operand, which only `rightStorage`
// decodes; `storage` decodes any other operand and ignores it.
private struct Execution(OperandKind destinationKind, OperandKind sourceKind,
    size_t fixedWidth = 0, OperandKind rightKind = OperandKind.storage)
{
    private enum frameOnly = destinationKind == OperandKind.frame
        || sourceKind == OperandKind.frame;

    static if (destinationKind == OperandKind.immediate
            || destinationKind == OperandKind.unused)
        public size_t destination;
    else
        public ubyte* destination;
    static if (sourceKind == OperandKind.immediate
            || sourceKind == OperandKind.unused)
        public size_t source;
    else
        public ubyte* source;

    public void* returnPlace;
    public const(long)[] constants;
    public const(CallSite)[] callSites;
    public const(AssertSite)[] assertSites;
    public FrameStack* frames;
    private DispatchState* _dispatch;

    private const(Instruction)* _pc;
    private ubyte* _frame;
    private size_t _cleanupMark;
    private Activation* _activation;

    // The register arguments: what the previous handler left, and what this
    // one leaves for the next. An operation that leaves nothing leaves
    // `void`, so the tail call below sets no register for it.
    public ulong inR0 = void;
    public double inFp0 = void;
    public ulong outR0 = void;
    public double outFp0 = void;

    public this(
        const(Instruction)* pc, Activation* activation, DispatchState* state,
        ubyte* frame,
    ) pure nothrow @nogc {
        _pc = pc;
        _frame = frame;
        _activation = activation;
        _cleanupMark = activation.cleanupMark;
        this.returnPlace = activation.returnPlace;
        this.constants = activation.constants;
        this.callSites = activation.callSites;
        this.assertSites = activation.assertSites;
        this.frames = state.frames;
        _dispatch = state;
        static if (destinationKind == OperandKind.split)
            destination = splitStorage(pc.splitDestination);
        else
            destination = decode!destinationKind(pc.destination);
        static if (sourceKind == OperandKind.split)
            source = splitStorage(pc.splitSource);
        else
            source = decode!sourceKind(pc.source);
    }

    public const(Instruction)* next() const pure nothrow @nogc {
        return _pc + 1;
    }

    public Activation* activation() pure nothrow @nogc {
        return _activation;
    }

    public size_t width() const @safe pure nothrow @nogc {
        static if (fixedWidth == 0)
            return _pc.width;
        else
            return fixedWidth;
    }

    public size_t sourceWidth() const @safe pure nothrow @nogc {
        return _pc.sourceWidth;
    }

    private auto decode(OperandKind kind)(in size_t operand)
        pure nothrow @nogc
    {
        static if (kind == OperandKind.immediate
                || kind == OperandKind.unused)
            return operand;
        else static if (kind == OperandKind.frame)
            return _frame + operand;
        else static if (kind == OperandKind.result)
            return operand == discardResult ? null : storage(operand);
        else
            return storage(operand);
    }

    public ubyte* storage(in size_t operand) pure nothrow @nogc {
        static if (frameOnly)
            return _frame + operand;
        else
            return operandStorage(_frame, operand);
    }

    private ubyte* splitStorage(ref const SplitOperand operand)
            pure nothrow @nogc {
        return *cast(ubyte**) (_frame + operand.addressSlot)
            + operand.displacement;
    }

    public ubyte* rightStorage() pure nothrow @nogc {
        static if (rightKind == OperandKind.frame)
            return _frame + _pc.sourceWidth;
        else static if (rightKind == OperandKind.split)
            return splitStorage(_pc.splitRight);
        else
            return storage(_pc.sourceWidth);
    }
}

// The address held in a frame slot plus an offset, for an operand that the
// compiler knows has the top bit set.
pragma(inline, true)
private ubyte* indirectStorageAt(ubyte* frame, in size_t operand)
        pure nothrow @nogc {
    return *cast(ubyte**) (frame + addressSlotOf(operand))
        + cast(uint) operand;
}

// A frame offset, or an address held in a frame slot plus an offset when the
// top bit is set.
pragma(inline, true)
package ubyte* operandStorage(ubyte* frame, in size_t operand)
        pure nothrow @nogc {
    if (isFrameOperand(operand))
        return frame + operand;
    return indirectStorageAt(frame, operand);
}

// An optimising build chains handlers: each one ends with a tail call to the
// next instruction's handler, so every handler has its own indirect jump and
// the branch predictor sees one history per handler instead of one per loop.
// Only a compiler that makes the tail call lets the stack stay flat. Other
// builds return to `dispatchLoop` after each instruction.
version (LDC) {
    version (D_Optimized)
        package enum chainedDispatch = true;
    else
        package enum chainedDispatch = false;
} else
    package enum chainedDispatch = false;

version (ObserveGuestPath)
    private enum observeGuestPaths = jitSupported && chainedDispatch;
else
    private enum observeGuestPaths = false;

// Operations that cannot throw a D exception or call out. They never need
// the position of the running instruction, so their handlers do not store it.
private alias positionFree = AliasSeq!(
    runAdd, runArrayEqual, runBitAnd, runBitOr, runBitXor, runBranchFalse,
    runBranchTrue, runCastAs, runCastToBool, runCastWidenSigned,
    runCastWidenUnsigned, runCompare3, runComplement, runComplexNegate,
    runConstant, runCopy, runCopyFixed, runEqual, runFloat3, runFloatBinary,
    runFloatCompare3, runFloatComparison, runFloatToBool, runFloatUnary,
    runFloatWidthCast, runFrameAddress, runFusedBranch, runGreaterOrEqualSigned,
    runGreaterOrEqualUnsigned, runGreaterThanSigned, runGreaterThanUnsigned,
    runIndex, runCheckedIndex,
    runInt3, runJump, runLessOrEqualSigned, runLessOrEqualUnsigned,
    runLessThanSigned, runLessThanUnsigned, runLoadBitfield, runLoadIndirect,
    runLogicalNot, runMultiply, runNegate, runNotEqual, runRangeEndPass,
    runShift3, runShiftLeft, runShiftRightArithmetic,
    runShiftRightLogical, runSliceCopy, runSliceFill, runSlicesConform,
    runStaticAddress, runStaticArrayEqual, runStaticLoad, runStaticStore,
    runStoreBitfield, runStoreIndirect, runSubtract, runZero,
);

private enum storesPosition(alias operation) =
    staticIndexOf!(operation, positionFree) < 0;

// `width` is 0 to read the operand width from the instruction.
private const(Instruction)* executeWith(
    alias operation,
    OperandKind destinationKind,
    OperandKind sourceKind,
    size_t width,
    OperandKind rightKind,
    Parameters...,
)(
    const(Instruction)* pc,
    Activation* activation,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    // The position of a throw selects its handler.
    static if (storesPosition!operation)
        activation.pc = pc;
    // const would prevent operations from writing through storage pointers.
    auto execution = Execution!(destinationKind, sourceKind, width, rightKind)(
        pc, activation, state, frame,
    );
    const next = operation!Parameters(execution);
    static if (observeGuestPaths)
        observeGuestPath(state, activation, pc, next);
    static if (chainedDispatch) {
        // Every instruction stream ends in an instruction that ends the
        // activation, and that one does not use `execute`. This handler
        // leaves nothing in the registers.
        ulong none0 = void;
        double none1 = void;
        return next.handler(next, activation, state, frame, none0, none1);
    } else
        return next;
}

private alias execute(
    alias operation,
    OperandKind destinationKind,
    OperandKind sourceKind,
    Parameters...,
) = executeWith!(operation, destinationKind, sourceKind, 0, OperandKind.storage,
    Parameters);

// As `execute`, for an operation that reads and writes the register
// arguments: `execution.inR0` and `inFp0` hold what the previous handler left,
// `outR0` and `outFp0` what the next one gets.
private const(Instruction)* executeRegister(
    alias operation,
    OperandKind destinationKind,
    OperandKind sourceKind,
    size_t fixedWidth,
    OperandKind rightKind,
    Parameters...,
)(
    const(Instruction)* pc,
    Activation* activation,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    static if (storesPosition!operation)
        activation.pc = pc;
    auto execution = Execution!(destinationKind, sourceKind, fixedWidth,
        rightKind)(
        pc, activation, state, frame,
    );
    execution.inR0 = r0;
    execution.inFp0 = fp0;
    // An operation writes the register its family uses; the other stays.
    execution.outR0 = r0;
    execution.outFp0 = fp0;
    const next = operation!Parameters(execution);
    static if (observeGuestPaths)
        observeGuestPath(state, activation, pc, next);
    static if (chainedDispatch)
        return next.handler(next, activation, state, frame,
            execution.outR0, execution.outFp0);
    else {
        state.r0 = execution.outR0;
        state.fp0 = execution.outFp0;
        return next;
    }
}

// As `execute`, for an operation that LDC does not inline. Such an operation
// receives the address of `execution`, a local of this function, so the frame
// stays live during the call and the call to the next handler cannot be a
// tail call. This one returns to `dispatchLoop` rather than grow the stack.
// `runAssert` throws, so LDC does not inline it, and it needs this.
private const(Instruction)* executeOnce(
    alias operation,
    OperandKind destinationKind,
    OperandKind sourceKind,
    Parameters...,
)(
    const(Instruction)* pc,
    Activation* activation,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    activation.pc = pc;
    auto execution = Execution!(destinationKind, sourceKind)(
        pc, activation, state, frame,
    );
    return operation!Parameters(execution);
}

// As `execute`, for the instruction that can switch the activation. Outside a
// chained build it returns to `dispatchLoop`, which owns that switch; a chained
// build switches in the handler itself.
private const(Instruction)* executeCall(
    alias operation,
    OperandKind destinationKind,
    OperandKind sourceKind,
)(
    const(Instruction)* pc,
    Activation* activation,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    activation.pc = pc;
    state.current = activation;
    auto execution = Execution!(destinationKind, sourceKind)(
        pc, activation, state, frame,
    );
    return operation(execution);
}


package struct SplitOperand {
    @plain uint displacement;
    @plain uint addressSlot;
}

static assert(SplitOperand.sizeof == size_t.sizeof);
static assert(SplitOperand.addressSlot.offsetof == uint.sizeof);
version (LittleEndian) {} else static assert(false);

public struct Instruction {
    // A handler stores `activation.pc = pc` before it can throw, because the
    // position of a throw selects the exception handler. In an optimised LDC
    // build it also ends with a tail call to the handler of the instruction it
    // returns, unless that is null or `activation.end`, so it must not keep a
    // local alive over that call. `dispatchLoop` runs what the chain returns.
    public alias Handler = const(Instruction)* function(
        const(Instruction)* pc,
        Activation* activation,
        DispatchState* state,
        ubyte* frame,
        ulong r0,
        double fp0,
    );

    // In a static load's sourceWidth, this distinguishes bytes owned by
    // the compiler from mutable data-segment storage.
    package enum size_t immutableSource = 1;

    // A built function holds the distance (`hostCodeOffset`) until
    // `Program.complete` binds it. This holds for each `@hostCode` field:
    // `Instruction.handler`, `CountingSite.counted`, `CallSite.builtinEntry`
    // and `AssertSite.halt`.
    @hostCode package Handler handler;
    // What a field means is decided by the opcode alone - never dmd's own
    // numeric types, so this VM has none of them to import. `0` means an
    // opcode does not use a given field. The roles a field plays, across
    // every opcode this VM has:
    //
    //  - a storage operand, for `opCopy`/`opReturn` and for every arithmetic,
    //    comparison, unary and cast opcode below, whose `destination` is
    //    also where their one or two operands already sit: a binary
    //    opcode reads its left operand from `destination` and its right
    //    one from `source`, then overwrites `destination` with the
    //    answer, in `width` bytes for one that produces a value of the
    //    operands' own type, or in the compiler's own choosing of a
    //    single byte for one that produces a `bool` (a comparison, `!`,
    //    `cast(bool)`) - the compiler copies that byte out to wherever it
    //    is actually needed, the same way it already copies an
    //    `opCopy`/`opCall` result out of a slot it does not itself own.
    //  - a constant index, for `opConstant`'s `source`.
    //  - a call-site index, for `opCall`'s `source`.
    //  - a source width, for `opCastWidenSigned`/`opCastWidenUnsigned`'s
    //    `source`: the one thing a widening cast needs besides its own
    //    `destination`/`width` (the destination width) that neither
    //    already carries.
    //  - a resolved static-storage address, cast to a `size_t`: the
    //    `source` of `opStaticLoad`/`opStaticAddress` and the
    //    `destination` of `opStaticStore`.
    //  - a source offset's width, for floating-point conversions whose
    //    destination and source widths can differ.
    //  - a resolved instruction address, cast to a `size_t`: `opJump`'s
    //    `destination`, and `opBranchFalse`/`opBranchTrue`'s `source`.
    //    The compiler patches every branch with a plain instruction
    //    index while it is still emitting code - the same currency
    //    `resolveBranches` validates every one of before this VM ever
    //    sees it - then rewrites each index to the address it names, once
    //    the function's instructions have stopped growing and so can no
    //    longer move.
    // The file holds each of the three as the instruction index that
    // `Function.targetWords` names, as the relocation that `rolesOf` says it
    // is, or as it is. The split forms are the same bytes.
    union {
        @plain package size_t destination;
        @plain package SplitOperand splitDestination;
    }
    union {
        @plain package size_t source;
        @plain package SplitOperand splitSource;
    }
    @plain package size_t width;
    union {
        @plain package size_t sourceWidth;
        @plain package SplitOperand splitRight;
    }

    public this(Handler handler, size_t destination = 0, size_t source = 0,
        size_t width = 0, size_t sourceWidth = 0) @safe pure nothrow @nogc {
        this.handler = handler;
        this.destination = destination;
        this.source = source;
        this.width = width;
        this.sourceWidth = sourceWidth;
    }

    static assert(destination.offsetof == size_t.sizeof);
    static assert(source.offsetof == 2 * size_t.sizeof);
    static assert(width.offsetof == 3 * size_t.sizeof);
    static assert(sourceWidth.offsetof == 4 * size_t.sizeof);
    static assert(Instruction.sizeof == 5 * size_t.sizeof);
}


// One run-time check site, resolved to plain values at compile time so this
// VM never has to reach into dmd's own `Loc`. Assertions use all fields;
// range checks only need the source location.
package struct AssertSite {
    // Null for an `assert` with no message. An empty message is not null.
    @plain package string message;
    @plain package string file;
    @plain package size_t line;
    // Not null for a check that halts rather than throws.
    @hostCode package HaltAction halt;
}


// One guest catch clause. The four places are indices of the instructions of
// the function that holds it. Only a thrown exception reads them: the VM
// takes the address of an instruction from `Function.instructions` there.
// `cleanupEndIndex` is `size_t.max` when there is no cleanup end.
package struct ExceptionHandler {
    // A class of the program (a datum) or a class of the host (a symbol).
    @relocated(Place.Section.exceptionHandler, Place.Field.type,
        Target.Kind.staticData)
    package TypeInfo_Class type;
    @plain package size_t catchOffset;
    @plain package size_t bodyStartIndex;
    @plain package size_t bodyEndIndex;
    @plain package size_t handlerIndex;
    @plain package size_t cleanupEndIndex = size_t.max;

    private bool isCatch() const @safe @nogc nothrow pure {
        return cleanupEndIndex == size_t.max;
    }
}


// A word of `Function.instructions` that holds the index of an instruction of
// the same function (a branch target) until `bindInstructionReferences` makes
// it the address of that instruction.
package struct TargetWord {
    @plain package uint instruction;
    // The word of the instruction, with the handler as word 0.
    @plain package uint word;
}

// An instruction that counts an event of its function for the JIT: a call, or
// a branch whose target is at or before it. `prepareForExecution` puts the
// counting handler in when the functions count their events.
package struct CountingSite {
    @plain package uint instruction;
    @hostCode package Instruction.Handler counted;
}


public struct Function {
    @plain package Instruction[] instructions;
    @plain package long[] constants;
    @plain package CallSite[] callSites;
    @plain package AssertSite[] assertSites;
    @plain package ExceptionHandler[] exceptionHandlers;
    @plain package size_t frameSize;
    @plain package uint frameAlignment;
    // `size_t.max` means this function's locals stay in its activation
    // frame. Otherwise this private frame slot holds its closure pointer.
    @plain package size_t closureOffset = size_t.max;
    // The hidden context slot is copied into the first word of the closure.
    @plain package size_t contextOffset = size_t.max;
    @plain package size_t closureSize;
    @plain package uint closureAlignment = 1;
    @plain package ClosureSlot[] closureSlots;
    @plain package size_t[] parameterOffsets;
    // Where a C-variadic function reads its cursor; `size_t.max` for any
    // other function.
    @plain package size_t cursorOffset = size_t.max;
    @relocated(Place.Section.function_, Place.Field.signature,
        Target.Kind.signature)
    package const(Signature)* signature;
    @plain package imported!"snakebite.stack.frames".ReturnPlace returnPlace;
    // Where a host caller writes the arguments, fixed once compiled.
    @plain package HostCallLayout hostCall;
    // The mangled name of the function, or empty. The compiler fills it only
    // when the perf map is on, for a compile to RAM and for a save; the JIT
    // names its code by it.
    @plain package const(char)[] mangledName;
    // Every word of this function that holds a process address, except the
    // handler of each instruction. The compiler records them only when
    // the program records addresses (`Program.recordsAddresses`). A file holds the list; a load applies
    // it and drops it.
    @plain package Reloc[] relocs;
    // The local records of the instructions: `recordLocalReferences` writes
    // them when the instructions are final, and `Program.complete` reads
    // them after a compile to RAM and after a load.
    @plain package TargetWord[] targetWords;
    @plain package CountingSite[] countingSites;
    // `size_t.max` unless this function lays out call windows. Otherwise
    // this frame slot holds the address where they start, and `windowBytes`
    // is how far they reach from it.
    @plain package size_t windowSlot = size_t.max;
    @plain package size_t windowBytes;
    // Facts about this function as a callee, fixed once it is compiled.
    // Whether a caller can write the arguments into a call window: the
    // layout has no D-variadic slots, no frame asks for a page of
    // alignment, and there is no closure. The signature to compare against
    // is `signature`, and the context slot, if any, is `contextOffset`.
    @plain package bool windowCallable;
    // `frameAlignment`, raised to what an `Activation` needs.
    @setBy("fixWindowFacts") package uint activationAlignment
        = uint(Activation.alignof);

    // What a call of this function through a call window needs, but for
    // `callee` and `state`.
    @setBy("fixWindowFacts") package CallSite.FastCall windowFacts;

    // Tier-up. `jitHeat` wraps around after `jitThreshold` events; `jitState`
    // is a `JitTier`.
    @setBy("prepareForExecution") package uint jitHeat;
    @setBy("prepareForExecution") package uint jitState;
    // Whether calls of this function count towards `jitHeat`.
    @setBy("prepareForExecution") package bool jitCounts;
    @setBy("prepareForExecution") package const(char)[] jitName;
    // The JIT state of the `Bytecode` instance that compiled this function.
    static if (jitSupported)
        @setBy("prepareForExecution")
        package imported!"snakebite.backends.bytecode.jit".JitInstance* jit;
    static if (jitSupported)
        @setBy("jitFunction")
        package const(Instruction.Handler)* jitHandlers;

    package void fixWindowFacts() {
        activationAlignment = frameAlignment > uint(Activation.alignof)
            ? frameAlignment : uint(Activation.alignof);
        CallSite.FastCall.measure(windowFacts, this);
    }
}


// Records the process addresses that `record` holds: a `Function`, or entry
// `index` of its call sites or of its exception handlers. The `@relocated`
// attribute of a field says where the word sits and what it points at. A
// field with no attribute stops the build (`classificationOf`), so no address
// stays unrecorded by accident. The handler of an instruction and the entry
// of a builtin call are code of the host executable: the file holds them by
// themselves and they have no `Reloc`.
// `known` is the target of one of the words, for a word that points at a
// datum: only the caller knows the datum.
// `relocs` is an array or a buffer that a record can be appended to.
package void recordRelocs(Relocs, T)(
    ref Relocs relocs, in size_t index, in T record,
    in Target known = Target.init,
) {
    import snakebite.backends.bytecode.relocation: eachRelocated, Relocated;

    eachRelocated(record, (in Relocated relocated, size_t word) {
        if (word == 0)
            return;
        relocs ~= Reloc(Place(relocated.section, relocated.field, index),
            known.address == word ? cast() known : Target(relocated.kind, word));
    });
}

// The word of `compiled` at `place`, or null when the function has no such
// place. This is the one map from a place to a word: a load writes through
// it.
package inout(size_t)* wordAt(ref inout Function compiled, in Place place) {
    import snakebite.backends.bytecode.relocation: relocatedWord;

    const index = place.index;
    final switch (place.section) with (Place.Section) {
        case function_:
            return relocatedWord(compiled, place.field);
        case instruction:
            if (index >= compiled.instructions.length)
                return null;
            return operandAt(compiled.instructions[index], place.field);
        case constant:
            if (index >= compiled.constants.length
                    || place.field != Place.Field.word)
                return null;
            return cast(inout(size_t)*) &compiled.constants[index];
        case callSite:
            if (index >= compiled.callSites.length)
                return null;
            return relocatedWord(compiled.callSites[index], place.field);
        case exceptionHandler:
            if (index >= compiled.exceptionHandlers.length)
                return null;
            return relocatedWord(
                compiled.exceptionHandlers[index], place.field);
        case datum:
            return null;
    }
}

// The operand of `instruction` at `field`, or null when `field` names no
// operand.
private inout(size_t)* operandAt(
    ref inout Instruction instruction, in Place.Field field,
) {
    switch (field) with (Place.Field) {
        case destination: return &instruction.destination;
        case source: return &instruction.source;
        case sourceWidth: return &instruction.sourceWidth;
        default: return null;
    }
}


import snakebite.stack.frames: FrameStack;

public struct Vm {
    private FrameStack _frames;
    private ExceptionsInFlight _inFlight;

    @disable this();
    @disable this(this);

    import snakebite.stack.tls: TlsSlots;

    public this(in size_t frameCapacity, TlsSlots* tls = null) {
        _frames = FrameStack(frameCapacity, tls);
    }

    package inout(FrameStack)* frames() inout return {
        return &_frames;
    }

    // `throwable` ends the code of `active`, as `Passing` says.
    // `firstHandler` is the first handler of `active` that it can meet.
    private Passing passing(
        Throwable throwable,
        Activation* active,
        DispatchState* state,
        in size_t firstHandler,
    ) {
        const isCatchable = throwable !is null
            && !isHalt(throwable)
            && !isLost(throwable);
        // `auto`: a `const` pointer is no `InFlight*`.
        auto flight = isCatchable
            ? _inFlight.enter(
                throwable,
                classIn => takerOf(active, state, firstHandler, classIn),
            )
            : null;
        return Passing(throwable, flight, &_inFlight);
    }

    // One argument the host hands a guest function: the callee frame
    // slot it fills, and the bytes that fill it.
    public struct HostArgument {
        public size_t offset;
        public const(void)* source;
        public size_t width;
    }

    public void call(
        scope const ref Function function_,
        void* returnPlace,
    ) {
        call(function_, returnPlace, null);
    }

    // As `call`, with the callee's parameter slots filled from `arguments`
    // first - the way `callFunction` fills them from a caller's frame for
    // a guest call site.
    public void call(
        scope const ref Function function_,
        void* returnPlace,
        scope const HostArgument[] arguments,
    ) {
        import core.stdc.string: memcpy;

        assert(function_.instructions.length > 0);
        assert(function_.frameAlignment > 0);

        // A guest function that called out to the host may be mid-way through
        // laying out a call; its window lies above the reserved bytes.
        const outer = _frames.mark;
        scope(exit) _frames.release(outer);
        if (auto entry = cast(DispatchState*) _frames.backendEntry)
            if (entry.current !is null
                    && entry.current.function_.windowSlot != size_t.max) {
                auto running = entry.current;
                _frames.raiseTo(
                    *cast(ubyte**) (running.frame
                        + running.function_.windowSlot)
                    + running.function_.windowBytes);
            }
        auto frame = _frames.push(
            function_.frameSize,
            function_.frameAlignment,
        );
        if (function_.contextOffset != size_t.max)
            *cast(size_t*) (frame.base + function_.contextOffset) = 0;
        foreach (argument; arguments)
            memcpy(frame.base + argument.offset, argument.source,
                argument.width);
        returnPlace = function_.returnPlace.bind(
            &_frames, frame.base, returnPlace);
        initializeClosure(&function_, frame.base, &_frames);
        initializeWindow(&function_, frame.base, &_frames);
        countCallIfOn(&function_);
        auto pc = function_.instructions.ptr;
        const isOutermost = _frames.backendEntry is null;
        runForHost(isOutermost, () {
            dispatch(pc, frame.base, returnPlace, &function_, &_frames, &this);
        });
    }
}


// Points the window slot of `function_`, if it has one, past every byte that
// is reserved now: the calls of this function lay their activations out from
// there. Whatever reserves bytes later does so above the windows (see
// `Vm.call`) or moves them (`opAlloca`).
private void initializeWindow(
    const(Function)* function_,
    ubyte* frame,
    FrameStack* frames,
) {
    if (function_.windowSlot == size_t.max)
        return;
    const alignment = function_.frameAlignment > uint(Activation.alignof)
        ? function_.frameAlignment : uint(Activation.alignof);
    auto base = cast(ubyte*) ((cast(size_t) frames.top + alignment - 1)
        & ~(size_t(alignment) - 1));
    frames.commitTo(base + function_.windowBytes);
    *cast(ubyte**) (frame + function_.windowSlot) = base;
}

private void initializeClosure(
    const(Function)* function_,
    ubyte* frame,
    FrameStack* frames,
) {
    import core.stdc.string: memcpy, memset;

    if (function_.closureOffset == size_t.max)
        return;

    auto closure = frames.allocate(
        function_.closureSize, function_.closureAlignment);
    memset(closure, 0, function_.closureSize);

    if (function_.contextOffset != size_t.max)
        memcpy(
            closure,
            frame + function_.contextOffset,
            size_t.sizeof,
        );
    foreach (slot; function_.closureSlots)
        memcpy(
            closure + slot.closureOffset,
            frame + slot.sourceOffset,
            slot.width,
        );

    *cast(void**)(frame + function_.closureOffset) = closure;
}


// Guest calls reserve activations beside their values. Native stack use
// therefore depends on barrier crossings, not guest call depth.
package struct Activation {
    const(Instruction)* pc;
    const(Instruction)* resume;
    ubyte* frame;
    void* returnPlace;
    // The tables of the running function: constants, call sites, assert
    // sites and exception handlers.
    const(Function)* function_;
    size_t cleanupMark;
    FrameStack.Mark frameMark;
    Activation* parent;

    ref const(long[]) constants() const pure nothrow @nogc return {
        return function_.constants;
    }

    ref const(CallSite[]) callSites() const pure nothrow @nogc return {
        return function_.callSites;
    }

    ref const(AssertSite[]) assertSites() const pure nothrow @nogc return {
        return function_.assertSites;
    }

    // Every activation whose parent is null is the `base` of a
    // `RootActivation`, made only by `dispatch`. The three accessors below
    // rely on that to read the root's extra fields.
    static assert(RootActivation.base.offsetof == 0);

    // The root has no parent. A cleanup root has no handlers at all.
    const(ExceptionHandler)[] exceptionHandlers() const pure nothrow @nogc return {
        if (parent is null && (cast(const(RootActivation)*) &this).noHandlers)
            return null;
        return function_.exceptionHandlers;
    }

    // Only a root activation limits the instructions it runs.
    const(Instruction)* end() const pure nothrow @nogc {
        return parent is null
            ? (cast(const(RootActivation)*) &this).end : null;
    }

    const(Instruction)* start() const pure nothrow @nogc {
        return parent is null
            ? (cast(const(RootActivation)*) &this).start : null;
    }

    // Whether it is the whole call, and not one cleanup of it.
    bool isWhole() const pure nothrow @nogc {
        return end is null;
    }

    GuestCall call() const pure nothrow @nogc {
        return GuestCall(function_, frame);
    }

    // The clause for exactly the class `type` of the `try` that has `handler`,
    // or null.
    const(ExceptionHandler)* clauseOf(
        in ExceptionHandler* handler,
        in TypeInfo_Class type,
    ) const return {
        foreach (ref clause; exceptionHandlers)
            if (clause.isCatch && clause.type is type
                    && clause.bodyStartIndex == handler.bodyStartIndex
                    && clause.bodyEndIndex == handler.bodyEndIndex)
                return &clause;
        return null;
    }

    // Whether an exception at the position can get to `handler`.
    bool canReach(in ref ExceptionHandler handler) const pure nothrow @nogc {
        const first = function_.instructions.ptr;
        const target = first + handler.handlerIndex;
        return pc >= first + handler.bodyStartIndex
            && pc < first + handler.bodyEndIndex
            && (isWhole || (target >= start && target < end));
    }

    void cleanup(FrameStack* frames) {
        // Most activations leave no temporary to destroy.
        if (frames.cleanupMark > cleanupMark)
            cleanupSince(cleanupMark, &this, frames);
    }

    // As above, when the exception `passing` ends the code.
    void cleanupThrown(FrameStack* frames, ref Passing passing) {
        if (frames.cleanupMark > cleanupMark)
            cleanupThrownSince(cleanupMark, &this, frames, passing);
    }

    // Forgets the temporaries that `cleanup` would destroy.
    void discardCleanups(FrameStack* frames) {
        frames.finishCleanups(cleanupMark, (in size_t) {});
    }
}

// An activation that `dispatch` builds on the native stack: the entry of a
// function from the host, a `finally` body or a temporary's cleanup.
private struct RootActivation {
    Activation base;
    const(Instruction)* start;
    const(Instruction)* end;
    bool noHandlers;
}

package struct DispatchState {

    FrameStack* frames;
    // The activation that runs. A chained build keeps it up to date at every
    // call and return; other builds set it only where a handler can throw.
    Activation* current;
    Activation* pending;
    // The first handler of `current` that an exception that is no
    // `Throwable` must still unwind, while a `finally` body of `current`
    // runs. Zero at all other times.
    size_t nextHandler;
    Vm* vm;
    DispatchState* parent;
    // Whether the cleanup of `current` that ran last does not let the exception
    // go on: see `opValueEnd`.
    bool isExceptionDropped;
    // The register arguments between two handlers when `dispatchLoop` runs
    // each of them.
    ulong r0;
    double fp0;
    // What `guestWordOf` found for `decodedAddress`, kept for the slow path of
    // the same call so that it does not look the address up again. Null when
    // nothing is kept.
    const(void)* decodedAddress;
    const(void)* decodedWord;
    ptrdiff_t decodedAdjustment;
    // STMXCSR needs a memory operand. This word belongs to the dispatch
    // that checks the floating-point masks and is not part of the guest.
    static if (jitSupported)
        uint jitFloatEnvironment;
    static if (observeGuestPaths) {
        const(Function)* observedFunction;
        Scratch!ObservedEdge observedEdges;
        size_t observedEvents;
    }

    // As `Vm.passing`, for an exception of the code that this dispatch runs.
    private Passing passing(
        Throwable throwable,
        Activation* active,
        in size_t firstHandler = 0,
    ) {
        return vm.passing(throwable, active, &this, firstHandler);
    }
}

static if (observeGuestPaths)
private void observeGuestCall(DispatchState* state, Activation* active,
    const(Instruction)* pc, const(Function)* callee)
{
    import core.atomic: atomicLoad, MemoryOrder;

    if (callee !is active.function_)
        return;
    const tier = atomicLoad!(MemoryOrder.acq)(
        *cast(shared(uint)*) &callee.jitState);
    if (tier == JitTier.compiled || tier == JitTier.failed) {
        if (state.observedFunction is callee)
            state.observedFunction = null;
        return;
    }
    if (tier != JitTier.interpreted || callee.jitHeat >= cast(uint) -jitStep
            || callee.instructions.length >= ObservedEdge.return_)
        return;
    const previous = state.observedFunction;
    if (previous !is callee) {
        if (previous !is null) {
            const previousTier = atomicLoad!(MemoryOrder.acq)(
                *cast(shared(uint)*) &previous.jitState);
            if (previousTier != JitTier.compiled && previousTier != JitTier.failed
                    && callee.jitHeat <= previous.jitHeat)
                return;
        }
        // A thread suspended by the GC can hold the allocator lock.
        if (GC.inFinalizer)
            return;
        if (state.observedEdges.reserve(ObservedEdge.limit) is null)
            return;
        state.observedFunction = callee;
        state.observedEvents = 0;
    }
    observeGuestPath(state, active, pc, null, ObservedEdge.call);
}

static if (observeGuestPaths)
private void observeGuestPath(DispatchState* state, Activation* active,
    const(Instruction)* pc, const(Instruction)* next,
    ushort transfer = ushort.max)
{
    if (state.observedFunction !is active.function_
            || state.observedFunction is null
            || state.observedEvents == ObservedEdge.limit)
        return;
    const first = active.function_.instructions.ptr;
    const index = pc - first;
    const target = next is null ? transfer : next - first;
    if (index < 0 || index >= ObservedEdge.return_
            || target < 0 || target > ushort.max)
        return;
    state.observedEdges.ptr[state.observedEvents++] =
        ObservedEdge(cast(ushort) index, cast(ushort) target);
}


// Thrown after guest code has resumed from a handler that took an exception
// that cleanup threw while an exception that is no `Throwable` unwound. It
// replaces the foreign exception, as the exception that cleanup threw does
// in compiled D, and `dispatch` stops it.
private class ForeignUnwindEnd : Throwable {
    this() @safe pure nothrow @nogc {
        super("foreign exception replaced");
    }
}

private void dispatch(
    const(Instruction)* pc,
    ubyte* frame,
    void* returnPlace,
    const(Function)* function_,
    FrameStack* frames,
    Vm* vm,
    const(Instruction)* end = null,
    bool noHandlers = false,
) {
    RootActivation root = void;
    root.start = pc;
    root.end = end;
    root.noHandlers = noHandlers;
    root.base.pc = pc;
    root.base.resume = null;
    root.base.frame = frame;
    root.base.returnPlace = returnPlace;
    root.base.function_ = function_;
    root.base.cleanupMark = frames.cleanupMark;
    root.base.frameMark = FrameStack.Mark.init;
    root.base.parent = null;
    auto state = DispatchState(frames, null, null, 0, vm,
        cast(DispatchState*) frames.backendEntry);
    // A halt must also discard a partially reserved activation.
    const frameMark = frames.mark;
    scope(exit) frames.backendEntry = state.parent;
    static if (observeGuestPaths)
        scope(exit) state.observedEdges.release;
    frames.backendEntry = &state;
    bool returned;
    bool thrown;
    scope(exit) if (!returned) {
        frames.finishCleanups(root.base.cleanupMark, (in size_t) {});
        frames.release(frameMark);
    }
    try {
        // Only `finally` and `scope(exit)` run for an exception that is no
        // `Throwable`, such as one a C++ callee throws, and `dispatchLoop`
        // has not seen it. A `Throwable` has already run the cleanups of
        // every activation by the time it leaves `dispatchLoop`.
        scope(exit) if (!returned && !thrown && state.current !is null) {
            auto resumed = handleException(
                state.current, frames, null, state.nextHandler);
            if (resumed !is null) {
                dispatchLoop(resumed.pc, resumed, &state);
                throw new ForeignUnwindEnd;
            }
        }
        scope(failure) thrown = true;
        dispatchLoop(pc, &root.base, &state);
        returned = true;
    } catch (ForeignUnwindEnd) {
        returned = true;
    }
}

pragma(inline, true)
private void dispatchLoop(
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
) {
    // Cleanup writes the frame stack.
    auto frames = state.frames;

    // A chain of handlers calls and returns by itself, so the activation
    // that runs when the chain ends or throws is `state.current`.
    static if (chainedDispatch)
        state.current = active;

    while (true) {
        try {
            static if (chainedDispatch)
                active = state.current;
            if (pc is null) {
                active.pc = pc;
                active.cleanup(frames);
                if (active.parent is null)
                    return;
                active = popActivation(active, frames);
                static if (chainedDispatch)
                    state.current = active;
                pc = active.resume;
                continue;
            }

            // A call returns the first instruction of its callee.
            pc = pc.handler(pc, active, state, active.frame, state.r0, state.fp0);
            if (state.pending !is null) {
                active = state.pending;
                state.pending = null;
                static if (chainedDispatch)
                    state.current = active;
            }
        } catch (Throwable throwable) {
            static if (chainedDispatch)
                active = state.current;
            active = handleException(active, frames, throwable);
            static if (chainedDispatch)
                state.current = active;
            pc = active.pc;
        }
    }
}

// The exception that ends the code of an activation. An exception that is no
// `Throwable`, such as one a C++ callee throws, has no `_throwable`. Only one
// that guest code can catch has a `_flight`.
private struct Passing {
    private Throwable _throwable;
    private InFlight* _flight;
    private ExceptionsInFlight* _inFlight;

    // Whether it is no `Throwable`: only cleanups run for it.
    private bool isForeign() const @safe @nogc nothrow pure {
        return _throwable is null;
    }

    private bool isHalting() const @safe @nogc nothrow pure {
        return isHalt(_throwable);
    }

    // It gets to the code of `active`. The result is the class that a `catch`
    // there has to match, or null when no `catch` takes it.
    private TypeInfo_Class arrive(Activation* active) {
        return _flight is null
            ? null
            : _inFlight.arrive(_flight, active.call);
    }

    // Runs `cleanup`, code of the function of `active`, as
    // `ExceptionsInFlight.runCleanup`. An exception out of it is the one that
    // ends the code from then on.
    private void run(Cleanup)(
        Activation* active,
        DispatchState* state,
        scope Cleanup cleanup,
    ) {
        // `auto`: a `const` object cannot be thrown.
        auto next = _inFlight.runCleanup(_flight, active.call, cleanup);
        if (next !is null)
            this = state.passing(next, active);
    }

    // The clause that runs for it when `handler` of `active` takes it.
    private const(ExceptionHandler)* clauseThatRuns(
        Activation* active,
        in ExceptionHandler* handler,
    ) {
        return _inFlight.clauseThatRuns(
            _flight,
            active.call,
            cast(TypeInfo_Class) handler.type,
            (in TypeInfo_Class type) => active.clauseOf(handler, type),
        );
    }

    // The object that the `catch` gets.
    private Throwable take() {
        return _inFlight.take(_flight);
    }

    // What to throw to the handlers of the same call.
    private Throwable handOn() {
        return _flight is null ? _throwable : _inFlight.handOn(_flight);
    }

    // What to throw to the host code that called the function.
    private Throwable leave(in bool isOutermost) {
        return _inFlight.leave(_throwable, _flight, isOutermost);
    }
}


// The `catch` that takes a new exception of `active`: the first one, on the way
// out through all guest code of this native stack, that matches the class that
// `classIn` gives for its function. `firstHandler` is the first handler of
// `active` that the exception can meet.
private Taker takerOf(
    Activation* active,
    DispatchState* state,
    size_t firstHandler,
    scope TypeInfo_Class delegate(in void* function_) classIn,
) {
    while (true) {
        if (active.exceptionHandlers.length > firstHandler) {
            // `auto`: a `const` class is no `TypeInfo_Class`.
            auto actual = classIn(active.function_);
            foreach (ref handler; active.exceptionHandlers[firstHandler .. $])
                if (handler.isCatch && active.canReach(handler)
                        && catchMatches(handler.type, actual))
                    return Taker(
                        active.call,
                        cast(TypeInfo_Class) handler.type,
                    );
        }
        firstHandler = 0;
        if (active.parent !is null) {
            active = active.parent;
            continue;
        }
        state = state.parent;
        if (state is null || state.current is null)
            return Taker.init;
        active = state.current;
        firstHandler = state.nextHandler;
    }
}


// Cleanup delegates must not capture the normal dispatch loop's state:
// an escaped activation pointer forces a reload after every instruction.
// A `null` throwable is an exception that is no `Throwable`: no handler
// takes it, so it unwinds every activation, and the result is `null`.
private Activation* handleException(
    Activation* active,
    FrameStack* frames,
    Throwable throwable,
    size_t firstHandler = 0,
) {
    auto state = stateOf(frames); // Not `const`: it changes.
    auto passing = state.passing(throwable, active, firstHandler);
    while (true) {
        // A halt that ends a cell is not an error guest code handles: no
        // temporary's destructor, `catch` or `finally` sees it.
        if (passing.isHalting)
            active.discardCleanups(frames);
        else
            active.cleanupThrown(frames, passing);
        // `auto`: a `const` class is no `TypeInfo_Class`.
        auto actual = passing.arrive(active);
        const handler = passing.isHalting
            ? null
            : handlerOf(active, firstHandler, actual);
        if (handler is null) {
            if (active.parent is null) {
                if (passing.isForeign)
                    return null;
                const isOutermost = state.parent is null;
                throw active.isWhole
                    ? passing.leave(isOutermost)
                    : passing.handOn;
            }
            active = popActivation(active, frames);
            firstHandler = 0;
            continue;
        }

        const instructions = active.function_.instructions.ptr;
        if (!handler.isCatch) {
            state.nextHandler = handler - active.exceptionHandlers.ptr + 1;
            state.isExceptionDropped = false;
            passing.run(active, state, () {
                state.current = active;
                dispatch(
                    instructions + handler.handlerIndex,
                    active.frame,
                    active.returnPlace,
                    active.function_,
                    frames,
                    state.vm,
                    instructions + handler.cleanupEndIndex,
                );
                return !state.isExceptionDropped;
            });
            firstHandler = state.nextHandler;
            state.nextHandler = 0;
            if (state.isExceptionDropped) {
                active.pc = instructions + handler.cleanupEndIndex + 1;
                return active;
            }
            continue;
        }

        const taken = passing.clauseThatRuns(active, handler);
        // Not `const`: the program can change it.
        auto object = passing.take;
        if (taken.catchOffset != size_t.max)
            *cast(void**)(active.frame + taken.catchOffset) =
                cast(void*) object;
        active.pc = instructions + taken.handlerIndex;
        return active;
    }
}


private Activation* popActivation(Activation* active, FrameStack* frames) {
    const mark = active.frameMark;
    auto parent = active.parent;
    frames.release(mark);
    return parent;
}


// Destroys the temporaries from `mark` on of an expression that is complete.
private void cleanupSince(
    in size_t mark,
    Activation* active,
    FrameStack* frames,
) {
    // Only a destructor that throws pays for the exceptions in flight.
    // `scope`: it lives as long as the frame.
    scope destroy = (in size_t siteIndex) {
        destroyTemporary(&active.callSites[siteIndex], active, frames);
    };
    try
        frames.finishCleanupsUntilThrow(mark, destroy);
    catch (Throwable thrown)
        endWithThrow(thrown, mark, active, frames);
}


// A destructor of an expression that is complete threw `thrown`. The other
// temporaries from `mark` on end before that goes on, and not as the exception
// leaves the destructor: guest code runs with no exception in flight in the
// host.
private noreturn endWithThrow(
    Throwable thrown,
    in size_t mark,
    Activation* active,
    FrameStack* frames,
) {
    // `auto`: a destructor that throws too changes it.
    auto passing = stateOf(frames).passing(thrown, active);
    // `scope`: it lives as long as the frame.
    scope destroy = (in size_t siteIndex) {
        destroyThrown(&active.callSites[siteIndex], active, frames, passing);
    };
    frames.finishCleanups(mark, destroy);
    throw passing.handOn;
}


// As above, when the exception `passing` ends the expressions.
private void cleanupThrownSince(
    in size_t mark,
    Activation* active,
    FrameStack* frames,
    ref Passing passing,
) {
    // `scope`: it lives as long as the frame.
    scope destroy = (in size_t siteIndex) {
        destroyThrown(&active.callSites[siteIndex], active, frames, passing);
    };
    const sites = active.callSites;
    frames.finishThrownCleanups(
        mark,
        (in size_t one, in size_t other) =>
            sites[one].expression == sites[other].expression,
        destroy,
    );
}


private void destroyThrown(
    in CallSite* site,
    Activation* active,
    FrameStack* frames,
    ref Passing passing,
) {
    if (site.cleansOnThrow && !passing.isHalting)
        passing.run(
            active,
            stateOf(frames),
            () { destroyTemporary(site, active, frames); },
        );
}


pragma(inline, true)
private void destroyTemporary(
    in CallSite* site,
    Activation* active,
    FrameStack* frames,
) {
    assert(site.cleanupStart !is null, "temporary cleanup start missing");
    assert(site.cleanupEnd !is null, "temporary cleanup end missing");
    auto state = stateOf(frames);
    state.current = active;
    dispatch(
        cast(const(Instruction)*) site.cleanupStart,
        active.frame,
        null,
        active.function_,
        frames,
        state.vm,
        cast(const(Instruction)*) site.cleanupEnd,
        true,
    );
}


private DispatchState* stateOf(FrameStack* frames) {
    return cast(DispatchState*) frames.backendEntry;
}


public alias opTemporaryBegin =
    execute!(runTemporaryBegin, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runTemporaryBegin(Decoded)(
    ref Decoded execution,
) {
    storeIntegral(execution.destination, execution.frames.cleanupMark,
        size_t.sizeof);
    return execution.next;
}


public alias opTemporaryRegister =
    execute!(runTemporaryRegister, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runTemporaryRegister(Decoded)(
    ref Decoded execution,
) {
    execution.frames.registerCleanup(execution.source, execution.destination);
    return execution.next;
}


public alias opTemporarySuspend =
    execute!(runTemporarySuspend, OperandKind.immediate, OperandKind.storage);

private const(Instruction)* runTemporarySuspend(Decoded)(
    ref Decoded execution,
) {
    execution.frames.suspendCleanup(*cast(ubyte**) execution.source,
        execution._cleanupMark);
    return execution.next;
}


public alias opTemporaryArm =
    execute!(runTemporaryArm, OperandKind.immediate, OperandKind.storage);

private const(Instruction)* runTemporaryArm(Decoded)(
    ref Decoded execution,
) {
    execution.frames.armCleanup(*cast(ubyte**) execution.source,
        execution._cleanupMark);
    return execution.next;
}


public alias opTemporaryArmAddress =
    execute!(runTemporaryArmAddress, OperandKind.immediate, OperandKind.storage);

private const(Instruction)* runTemporaryArmAddress(Decoded)(
    ref Decoded execution,
) {
    execution.frames.armCleanup(execution.source,
        execution._cleanupMark);
    return execution.next;
}


public const(Instruction)* opTemporaryEnd(
    const(Instruction)* pc,
    Activation* activation,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    auto execution = Execution!(OperandKind.storage, OperandKind.immediate)(
        pc, activation, state, frame);
    const mark = loadUnsigned(execution.destination, size_t.sizeof);
    activation.pc = pc;
    cleanupSince(mark, activation, execution.frames);
    return execution.next;
}


// The first handler of `active`, from the one with the number `first` on, for
// an exception at the position: a cleanup, or a `catch` that matches `actual`.
// Null when the exception leaves the activation.
private const(ExceptionHandler)* handlerOf(
    Activation* active,
    in size_t first,
    in TypeInfo_Class actual,
) {
    foreach (ref handler; active.exceptionHandlers[first .. $])
        if (active.canReach(handler)
                && (!handler.isCatch || catchMatches(handler.type, actual)))
            return &handler;
    return null;
}


// Writes a constant into the decoded destination storage.
public alias opConstant =
    execute!(runConstant, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runConstant(Decoded)(
    ref Decoded execution,
) {
    storeWidth(execution.destination, execution.constants[execution.source],
        execution.width);
    return execution.next;
}


// Copies `execution.width` bytes from `execution.source` to
// `execution.destination`: a parameter or local read into another slot, or
// an
// assignment's right side already evaluated into the target's own slot
// copied out to wherever the assignment's value is also needed.
package alias opCopy =
    execute!(runCopy, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runCopy(Decoded)(
    ref Decoded execution,
) {
    import core.stdc.string: memcpy;

    memcpy(execution.destination, execution.source, execution.width);
    return execution.next;
}


package enum frameCopyWidths = [1, 2, 4, 8, 16];

// Constant lengths let the native compiler inline copies without requiring
// aligned frame slots or typed pointer access.
package alias opCopyFixed(size_t width, bool staticSource = false) =
    execute!(runCopyFixed, OperandKind.storage,
        staticSource ? OperandKind.immediate : OperandKind.storage,
        width, staticSource);

private const(Instruction)* runCopyFixed(size_t width, bool staticSource = false, Decoded)(
    ref Decoded execution,
) {
    import core.stdc.string: memcpy;

    static if (staticSource)
        const source = cast(const(void)*) execution.source;
    else
        const source = execution.source;
    memcpy(execution.destination, source, width);
    return execution.next;
}


// Persistent storage can belong to a constant or a data-segment variable.
package alias opStaticLoad =
    execute!(runStaticLoad, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runStaticLoad(Decoded)(
    ref Decoded execution,
) {
    import core.stdc.string: memcpy;

    memcpy(execution.destination, cast(const(void)*) execution.source, execution.width);
    return execution.next;
}


package alias opStaticStore =
    execute!(runStaticStore, OperandKind.immediate, OperandKind.storage);

private const(Instruction)* runStaticStore(Decoded)(
    ref Decoded execution,
) {
    import core.stdc.string: memcpy;

    memcpy(cast(void*) execution.destination, execution.source, execution.width);
    return execution.next;
}


// Writes the address of a function-local static into the current frame.
// The address remains stable for the lifetime of the compiled function and
// is used by native druntime calls such as array append.
package alias opStaticAddress =
    execute!(runStaticAddress, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runStaticAddress(Decoded)(
    ref Decoded execution,
) {
    *cast(void**) (execution.destination) = cast(void*) execution.source;
    return execution.next;
}


// A thread-local guest variable's own storage differs by thread, so its
// address is never a compile-time constant (finding 1.3, ADR-0006) the
// way a `shared`/`__gshared` variable's is: `opStatic*`'s `source`/
// `destination` immediate holds a resolved address directly, but
// `opTls*`'s holds a `snakebite.stack.tls.TlsDescriptor*` instead,
// resolved through `frames.tlsSlotFor` - this thread's own storage, on
// this thread's own frame stack - on every access, never cached in the
// instruction itself.
package alias opTlsLoad =
    execute!(runTlsLoad, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runTlsLoad(Decoded)(
    ref Decoded execution,
) {
    import core.stdc.string: memcpy;
    import snakebite.stack.tls: TlsDescriptor;

    auto slot = execution.frames.tlsSlotFor(
        cast(const(TlsDescriptor)*) execution.source);
    memcpy(execution.destination, slot.ptr, execution.width);
    return execution.next;
}


package alias opTlsStore =
    execute!(runTlsStore, OperandKind.immediate, OperandKind.storage);

private const(Instruction)* runTlsStore(Decoded)(
    ref Decoded execution,
) {
    import core.stdc.string: memcpy;
    import snakebite.stack.tls: TlsDescriptor;

    auto slot = execution.frames.tlsSlotFor(
        cast(const(TlsDescriptor)*) execution.destination);
    memcpy(slot.ptr, execution.source, execution.width);
    return execution.next;
}


package alias opTlsAddress =
    execute!(runTlsAddress, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runTlsAddress(Decoded)(
    ref Decoded execution,
) {
    import snakebite.stack.tls: TlsDescriptor;

    auto slot = execution.frames.tlsSlotFor(
        cast(const(TlsDescriptor)*) execution.source);
    *cast(void**) (execution.destination) = slot.ptr;
    return execution.next;
}


// `assert(cond)`: when the `execution.width` bytes at
// `execution.destination` are
// nonzero, execution just continues. Otherwise druntime reports the failure
// that `assertSites[execution.source]` describes, as it does for compiled D:
// its `AssertError` is one object for each thread, so a second failure changes
// the message of the first one. Each `opCall` this throw unwinds through pops
// its own callee `Frame` via that struct's destructor (see
// `snakebite.stack.frames`), so no explicit cleanup is needed here.
package alias opAssert =
    executeOnce!(runAssert, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runAssert(Decoded)(
    ref Decoded execution,
) {
    if (loadUnsigned(execution.destination, execution.width) != 0)
        return execution.next;

    import snakebite.failure.assertion: failAssertion;

    const site = execution.assertSites[execution.source];
    if (site.halt !is null)
        site.halt();
    failAssertion(site.message, site.file, site.line);
    return execution.next;
}


// Throws the Throwable reference at `execution.destination`. The expression has
// already been evaluated into the frame, so this preserves the original
// object while dispatch unwinds through guest catch handlers and frames.
package const(Instruction)* opThrow(
    const(Instruction)* pc,
    Activation* activation,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    activation.pc = pc;
    auto execution = Execution!(OperandKind.storage, OperandKind.immediate)(
        pc, activation, state, frame);
    auto throwable = cast(Throwable) *cast(void**) (execution.destination);
    throw throwable;
}


// The copied frame remains owned by the caller. Only the throw operand runs
// here, with its original function's tables and its own call windows.
package alias opColdThrow =
    executeCall!(runColdThrow, OperandKind.frame, OperandKind.immediate);

private const(Instruction)* runColdThrow(Decoded)(ref Decoded execution) {
    const site = &execution.callSites[execution.source];
    const callee = site.callee !is null ? site.callee : site.prepareGuest();
    const mark = execution.frames.mark;
    scope(failure) execution.frames.release(mark);
    const running = execution.activation.function_;
    if (running.windowSlot != size_t.max)
        execution.frames.raiseTo(
            *cast(ubyte**) execution.storage(running.windowSlot)
            + running.windowBytes);
    auto activation = cast(Activation*) execution.frames.reserve(
        Activation.sizeof, uint(Activation.alignof));
    activation.frameMark = mark;
    activation.frame = execution.destination;
    activation.returnPlace = null;
    initializeWindow(callee, activation.frame, execution.frames);
    activation.pc = callee.instructions.ptr + execution.width;
    activation.function_ = callee;
    activation.cleanupMark = execution.frames.cleanupMark;
    activation.parent = execution._dispatch.current;
    activation.parent.resume = execution.next;
    execution._dispatch.pending = activation;
    return activation.pc;
}


// Calls the callee of `callSites[execution.source]`, of one of the
// `CallSite.Kind`s that run: a guest callee compiled to `Instruction`s
// (`guest`), a native one reached through a prepared FFI plan (`native`), one
// whose address is in the frame of the caller (`indirect`, and `value` for a
// call through a function pointer or a delegate), or a builtin one reached
// through its resolved entry (`builtin`). `execution.width` is unused.
private alias opCallGeneral =
    executeCall!(runCall, OperandKind.result, OperandKind.immediate);

// Every call that is not a window call: `opCallSlow` takes it.
public alias opCall = callGeneral!false;

// `counted` makes the twin that counts the calls it makes (see `Counting`).
private const(Instruction)* callGeneral(bool counted)(
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    return opCallSlow!counted(pc, active, state, frame, r0, fp0);
}

// Where a call writes its result, which the compiler knows when it chooses
// the handler.
package enum Destination {
    frame,
    indirect,
    discard,
}

public alias opCallWindowFrame = callWindow!(Destination.frame);
public alias opCallWindowIndirect = callWindow!(Destination.indirect);
public alias opCallWindowDiscard = callWindow!(Destination.discard);

// A call of a compiled guest function through a call window: the caller
// wrote the arguments into the parameter slots of the callee, so the
// activation only has to be linked and the frame stack to grow. Nothing is
// copied. A site that is not ready, and a window call that does not fit the
// committed frame stack, take `opCallSlow`. In a chained build it ends with a
// tail call to the callee's first handler, so it keeps no value in a
// callee-saved register over that call.
private const(Instruction)* callWindow(Destination destination,
    bool counted = false)(
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    import core.atomic: atomicLoad, MemoryOrder;

    const site = &active.callSites[pc.source];
    const fast = &site.fast;
    if (atomicLoad!(MemoryOrder.acq)(
            *cast(shared(uint)*) &fast.state) != CallSite.FastCall.State.ready)
        return opCallSlow!counted(pc, active, state, frame, r0, fp0);

    return enterWindow!(destination, false, counted)(
        pc, active, state, frame, r0, fp0, site, fast, fast.callee, 0);
}

public alias opCallIndirectWindowFrame =
    callIndirectWindow!(Destination.frame);
public alias opCallIndirectWindowIndirect =
    callIndirectWindow!(Destination.indirect);
public alias opCallIndirectWindowDiscard =
    callIndirectWindow!(Destination.discard);

// A call through a function pointer or a delegate, with the arguments in a
// call window that the compiler laid out from the signature of the value.
// When the value is an entry of this backend for a function whose frame
// reads the window as it is, the call enters that function like a window
// call. Any other value, and a callee that the window does not fit, take
// `opCallSlow`, which reads the arguments from the window.
private const(Instruction)* callIndirectWindow(Destination destination,
    bool counted = false, bool link = false, bool refresh = false)(
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    const site = &active.callSites[pc.source];
    const address = *cast(const(void)**) (frame + site.calleeSlotOffset);
    ptrdiff_t adjustment;
    const callee = cast(const(Function)*)
        guestWordOf(site.nativePlan, address, adjustment);
    if (callee is null
            || !callee.windowCallable
            || callee.signature !is site.value.signature
            || callee.activationAlignment > site.windowAlignment
            || (callee.contextOffset != size_t.max) != site.hasContext) {
        state.decodedAddress = address;
        state.decodedWord = callee;
        state.decodedAdjustment = adjustment;
        return opCallSlow!counted(pc, active, state, frame, r0, fp0);
    }

    static if (jitSupported && chainedDispatch && counted) {
        const index = site.rememberIndirectTarget!(link || refresh)(address,
            callee, adjustment);
        static if (link || refresh)
            if (index != CallSite.maxIndirectTargets)
                linkIndirectWindow!refresh(pc, active.function_, site, index,
                    destination);
    }

    return enterWindow!(destination, true, counted)(
        pc, active, state, frame, r0, fp0, site, &callee.windowFacts, callee,
        adjustment);
}

static if (jitSupported && chainedDispatch) {
    package Instruction.Handler indirectWindowFallback(bool link,
        bool refresh = false)(
        Destination destination,
    ) nothrow @nogc {
        final switch (destination) with (Destination) {
            static foreach (kind; EnumMembers!Destination)
                case kind: return &callIndirectWindow!(kind, true, link, refresh);
        }
    }

    pragma(inline, false)
    private void linkIndirectWindow(bool refresh)(const(Instruction)* pc,
        const(Function)* caller, const(CallSite)* site, size_t index,
        Destination destination,
    ) nothrow @nogc {
        if (GC.inFinalizer)
            return;
        auto lock = JitLock.tryTake(*(cast(Function*) caller).jit);
        if (lock.held) {
            void link() nothrow @nogc {
                if (lock.jitUsable)
                    lock.state.linkWindow!refresh(pc, caller, site, index, destination);
            }
            lock.onCompilerStack(&link);
        }
    }
}

// Links the activation of `fast.callee` in the window of `site` and enters
// it. `adjustment` is added to the context slot of the callee.
pragma(inline, true)
private const(Instruction)* enterWindow(Destination destination, bool indirect,
    bool counted)(
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
    const(CallSite)* site,
    const(CallSite.FastCall)* fast,
    const(Function)* callee,
    in ptrdiff_t adjustment,
) {
    ubyte* base = *cast(ubyte**) (frame + site.windowSlot);
    auto activation = cast(Activation*) (base + site.windowDisp);
    auto frames = state.frames;
    const mark = frames.mark;
    assert((cast(size_t) activation) % FrameStack.topAlignment == 0,
        "a window activation lies on the alignment of the frame stack's top");
    if (!frames.claimFast(cast(ubyte*) activation + fast.frameBytes,
            cast(ubyte*) activation + fast.reachBytes))
        return opCallSlow!counted(pc, active, state, frame, r0, fp0);

    // The position of a throw selects its handler, and the new activation
    // resumes this one.
    active.pc = pc;
    static if (!chainedDispatch)
        state.current = active;
    activation.frameMark = mark;
    ubyte* calleeFrame = cast(ubyte*) activation + fast.frameOffset;
    activation.frame = calleeFrame;
    static if (indirect)
        if (adjustment != 0) {
            assert(callee.contextOffset != size_t.max,
                "an adjustment only reaches a callee with a context slot");
            *cast(ubyte**) (calleeFrame + callee.contextOffset) +=
                adjustment;
        }

    // A result nobody reads still has a place to go.
    static if (destination == Destination.frame)
        void* place = frame + pc.destination;
    else static if (destination == Destination.indirect)
        void* place = indirectStorageAt(frame, pc.destination);
    else
        void* place = base + site.windowScratch;
    activation.returnPlace = place;
    // A callee without a slot gets its address stored in a field that nothing
    // reads yet, so that no branch tests for it.
    *cast(void**) (calleeFrame + fast.placeStore) = place;
    *cast(ubyte**) (calleeFrame + fast.windowStore) =
        cast(ubyte*) activation + fast.windowBase;
    static if (observeGuestPaths && counted && !indirect)
        observeGuestCall(state, active, pc, callee);
    static if (counted)
        countCall(callee, state);
    activation.pc = callee.instructions.ptr;
    activation.function_ = callee;
    activation.cleanupMark = frames.cleanupMark;
    activation.parent = active;
    active.resume = pc + 1;
    static if (!chainedDispatch)
        state.pending = activation;

    static if (chainedDispatch) {
        // The callee's first handler runs from here, so the native stack
        // stays flat however deep the guest calls go.
        state.current = activation;
        const first = callee.instructions.ptr;
        ulong none0 = void;
        double none1 = void;
        return first.handler(first, activation, state, calleeFrame, none0, none1);
    } else
        return callee.instructions.ptr;
}

// A `native` site: decided once whether the plan is a direct word call.
// Only the thread that wins the `preparing` state decides and writes the
// fields; it publishes `directState` last. A thread that loses takes the
// general path for that call.
pragma(inline, false)
private const(Instruction)* opCallNative(
    CallSite* site,
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    import core.atomic: atomicLoad, atomicStore, cas, MemoryOrder;

    alias State = CallSite.DirectState;
    auto stateSlot = cast(shared(uint)*) &site.directState;
    auto current = atomicLoad!(MemoryOrder.acq)(*stateSlot);
    if (current != State.direct) {
    if (current == State.unprepared) {
        if (!cas(stateSlot, uint(State.unprepared), uint(State.preparing)))
            return opCallNotDirect(pc, active, state, frame, r0, fp0);
        const plan = CallPlanStore.bound(site.nativePlan);
        ubyte[3] order;
        Load[3] loads;
        size_t resultWidth;
        size_t parameterCount;
        const target = directWordCallTarget(
            plan, order, loads, resultWidth, parameterCount);
        // A site whose `returnWidth` is `0` keeps no result, whatever the
        // callee returns.
        bool eligible = target !is null
            && site.args.length == parameterCount
            && (site.returnWidth == 0 || site.returnWidth == resultWidth);
        bool wholeWords = resultWidth != 16
            && site.args.length >= 1 && site.args.length <= 2;
        if (eligible)
            foreach (i, argument; site.args) {
                eligible = eligible
                    && argument.width == loadWidth(loads[i]);
                wholeWords = wholeWords && loads[i] == Load.word64;
            }
        site.directTarget = target;
        site.directSwapped = order != [0, 1, 2];
        site.directOrder = order;
        site.directLoads = loads;
        current = !eligible ? State.general
            : wholeWords ? State.direct : State.wide;
        // The compiler gives each native call instruction its own site,
        // including copies made by inlining. Tier-up changes only handlers,
        // so the frame destination is fixed when this site is first run.
        if (current == State.wide && site.returnWidth == 16
                && parameterCount == 2 && !site.directSwapped
                && loads[0] == Load.word64 && loads[1] == Load.word64
                && isFrameOperand(site.args[0].callerOffset)
                && isFrameOperand(site.args[1].callerOffset)
                && pc.destination != discardResult)
            current = isFrameOperand(pc.destination) ? State.twoWordsPairResult
                : State.twoWordsIndirectPairResult;
        if (current == State.wide && parameterCount == 3
                && site.returnWidth == ulong.sizeof
                && pc.destination != discardResult
                && isFrameOperand(pc.destination)
                && !site.directSwapped
                && loads[0] == Load.word64 && loads[2] == Load.word64
                && isFrameOperand(site.args[0].callerOffset)
                && isFrameOperand(site.args[1].callerOffset)
                && isFrameOperand(site.args[2].callerOffset)) {
            if (loads[1] == Load.sign32)
                current = State.threeWordsSign32;
            else if (loads[1] == Load.zero32)
                current = State.threeWordsZero32;
        }
        atomicStore!(MemoryOrder.rel)(*stateSlot, uint(current));
    }
    if (current != State.direct) {
        if (current == State.twoWordsPairResult)
            return opCallDirectTwoWordsPairResult!false(site, pc, active, state, frame);
        if (current == State.wide)
            return opCallDirectWide(site, pc, active, state, frame);
        if (current == State.threeWordsSign32)
            return opCallDirectThreeWords!(Load.sign32)(
                site, pc, active, state, frame);
        if (current == State.threeWordsZero32)
            return opCallDirectThreeWords!(Load.zero32)(
                site, pc, active, state, frame);
        if (current == State.twoWordsIndirectPairResult)
            return opCallDirectTwoWordsPairResult!true(site, pc, active, state, frame);
        return opCallNotDirect(pc, active, state, frame, r0, fp0);
    }
    }

    alias Word2 = extern(C) ulong function(ulong, ulong);
    // The position of a throw selects its handler.
    active.pc = pc;
    state.current = active;
    ulong first = *cast(ulong*) operandStorage(frame, site.args[0].callerOffset);
    ulong second = site.args.length == 2
        ? *cast(ulong*) operandStorage(frame, site.args[1].callerOffset) : 0;
    if (site.directSwapped) {
        const swap = first;
        first = second;
        second = swap;
    }
    const result = (cast(Word2) site.directTarget)(first, second);
    if (pc.destination != discardResult) {
        auto place = operandStorage(frame, pc.destination);
        switch (site.returnWidth) {
        case 0: break;
        case 1: *place = cast(ubyte) result; break;
        case 2: *cast(ushort*) place = cast(ushort) result; break;
        case 4: *cast(uint*) place = cast(uint) result; break;
        case 8: *cast(ulong*) place = result; break;
        default:
            assert(false, "a direct word call result has a width of "
                ~ "0, 1, 2, 4 or 8 here");
        }
    }
    return pc + 1;
}

pragma(inline, false)
private const(Instruction)* opCallDirectTwoWordsPairResult(bool indirect)(
    const(CallSite)* site,
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
) {
    // The position of a throw selects its handler.
    active.pc = pc;
    state.current = active;
    const first = loadWord(frame + site.args[0].callerOffset, Load.word64);
    const second = loadWord(frame + site.args[1].callerOffset, Load.word64);
    auto place = indirect ? indirectStorageAt(frame, pc.destination)
        : frame + pc.destination;
    callDirectWords(site.directTarget, first, second,
        /* third */ 0, /* resultWidth */ 16, place);
    return pc + 1;
}

// A direct call whose arguments are extended or reordered, or that has no
// argument, three arguments or a result of two words.
pragma(inline, false)
private const(Instruction)* opCallDirectWide(
    CallSite* site,
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
) {
    // The position of a throw selects its handler.
    active.pc = pc;
    state.current = active;
    const count = site.args.length;
    const loads = site.directLoads;
    // A register past the last argument is passed zero.
    ulong first = count > 0 ? loadWord(
        operandStorage(frame, site.args[0].callerOffset), loads[0]) : 0;
    ulong second = count > 1 ? loadWord(
        operandStorage(frame, site.args[1].callerOffset), loads[1]) : 0;
    ulong third = count > 2 ? loadWord(
        operandStorage(frame, site.args[2].callerOffset), loads[2]) : 0;
    if (site.directSwapped) {
        const ulong[3] words = [first, second, third];
        const order = site.directOrder;
        first = words[order[0]];
        second = words[order[1]];
        third = words[order[2]];
    }
    // A discarded result goes to a scratch of the widest result.
    ulong[2] scratch = void;
    callDirectWords(
        site.directTarget, first, second, third, site.returnWidth,
        pc.destination != discardResult
            ? operandStorage(frame, pc.destination) : cast(ubyte*) scratch.ptr);
    return pc + 1;
}

pragma(inline, false)
private const(Instruction)* opCallDirectThreeWords(Load middle)(
    const(CallSite)* site,
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
) {
    active.pc = pc;
    state.current = active;
    const first = loadWord(frame + site.args[0].callerOffset, Load.word64);
    const second = loadWord(frame + site.args[1].callerOffset, middle);
    const third = loadWord(frame + site.args[2].callerOffset, Load.word64);
    callDirectWords(
        site.directTarget, first, second, third, ulong.sizeof,
        frame + pc.destination);
    return pc + 1;
}


// Every call `opCall` does not take. A native site is a direct word call
// when it can be; any other call goes to `opCallPlain`.
pragma(inline, false)
private const(Instruction)* opCallSlow(bool counted = false)(
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    import core.atomic: atomicLoad, MemoryOrder;

    auto nativeSite = cast(CallSite*) &active.callSites[pc.source];
    // A native site that is decided to be general pays for no extra call.
    if (nativeSite.kind == CallSite.Kind.native
            && atomicLoad!(MemoryOrder.acq)(
                *cast(shared(uint)*) &nativeSite.directState)
                != CallSite.DirectState.general)
        return opCallNative(nativeSite, pc, active, state, frame, r0, fp0);
    return opCallPlain!counted(pc, active, state, frame, r0, fp0);
}

// `opCallPlain` for `opCallNative`, as a call and not a second copy of the
// body.
pragma(inline, false)
private const(Instruction)* opCallNotDirect(
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    return opCallPlain(pc, active, state, frame, r0, fp0);
}

// Every call that `opCall` and `opCallNative` do not take. `opCallSlow`
// holds it inline, so that a call that is not native pays for no extra
// call.
pragma(inline, true)
private const(Instruction)* opCallPlain(bool counted = false)(
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    import core.atomic: atomicLoad, MemoryOrder;

    // The position of a throw selects its handler, and the new activation
    // resumes this one.
    active.pc = pc;
    state.current = active;
    const site = &active.callSites[pc.source];
    const ready = atomicLoad!(MemoryOrder.acq)(
        *cast(shared(uint)*) &site.fast.state) == CallSite.FastCall.State.ready;
    if (!ready && !site.prepareFast)
        return opCallGeneral(pc, active, state, frame, r0, fp0);

    ubyte* base = *cast(ubyte**) (frame + site.windowSlot);
    auto activation = cast(Activation*) (base + site.windowDisp);
    static if (counted)
        countCall(site.fast.callee);
    return enterActivation(
        pc,
        active,
        state,
        frame,
        site.fast.callee,
        site.fast,
        activation,
        base + site.windowScratch,
    );
}

// Enters `callee`, which has the call facts `facts`, for the call at `pc` of
// `active`. Its arguments are in the frame that `activation` gets. A result
// that nothing reads goes to `scratch`.
package const(Instruction)* enterActivation(
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
    const(Function)* callee,
    const ref CallSite.FastCall facts,
    Activation* activation,
    void* scratch,
) {
    auto frames = state.frames;
    const mark = frames.mark;
    frames.claim(cast(ubyte*) activation + facts.frameBytes,
        cast(ubyte*) activation + facts.reachBytes);

    activation.frameMark = mark;
    ubyte* calleeFrame = cast(ubyte*) activation + facts.frameOffset;
    activation.frame = calleeFrame;
    void* place = pc.destination == discardResult
        ? scratch : operandStorage(frame, pc.destination);
    activation.returnPlace = place;
    *cast(void**) (calleeFrame + facts.placeStore) = place;
    *cast(ubyte**) (calleeFrame + facts.windowStore) =
        cast(ubyte*) activation + facts.windowBase;
    activation.pc = callee.instructions.ptr;
    activation.function_ = callee;
    activation.cleanupMark = frames.cleanupMark;
    activation.parent = active;
    active.resume = pc + 1;
    state.pending = activation;
    return callee.instructions.ptr;
}

// Ends all the activations of the dispatch that runs `active`, as if each had
// returned and with no cleanup. A handler returns the result. The caller of
// the dispatch knows by itself that its function gave no value.
package const(Instruction)* endDispatch(
    Activation* active,
    DispatchState* state,
) {
    while (active.parent !is null)
        active = active.parent;
    active.discardCleanups(state.frames);
    state.pending = active;
    return null;
}

private const(Instruction)* runCall(Decoded)(
    ref Decoded execution,
) {
    const site = &execution.callSites[execution.source];
    final switch (site.kind) with (CallSite.Kind) {
    case guest:
        const callee = site.callee !is null ? site.callee : site.prepareGuest();
        if (site.readsByRegister(*callee))
            return callFunction!true(execution, *site, callee);
        return callFunction(execution, *site, callee);
    case indirect:
        return runIndirect!false(execution, site);
    case value:
        return runIndirect!true(execution, site);
    case native:
        auto arguments = gatherArguments(execution, site.args);
        auto values = arguments.values;
        auto result = execution.destination;
        executeCallPlan(
            CallPlanStore.bound(site.nativePlan),
            result, values.ptr, values.length,
        );
        return execution.next;
    case named:
        internalFailure("`Program.complete` connects each call to a name");
    case builtin:
        auto arguments = gatherArguments(execution, site.args);
        auto values = arguments.values;
        site.builtinEntry(execution.destination, values.ptr, values.length);
        return execution.next;
    }
}


pragma(inline, true)
private const(Instruction)* runIndirect(bool isValue, Decoded)(
    ref Decoded execution, const(CallSite)* site,
) {
    auto callee =
        *cast(const(void)**) (execution.storage(site.calleeSlotOffset));
    ptrdiff_t contextAdjustment;
    if (site.nativePlan !is null) {
        auto arguments = gatherArguments(execution, site.nativeArgs);
        auto values = arguments.values;
        auto dispatch = execution._dispatch;
        if (callee !is null && dispatch.decodedAddress is callee) {
            // `callIndirectWindow` already decoded this address.
            if (dispatch.decodedWord is null) {
                executeHostCallPlan(site.nativePlan, callee,
                    execution.destination, values.ptr, values.length);
                return execution.next;
            }
            callee = dispatch.decodedWord;
            contextAdjustment = dispatch.decodedAdjustment;
        } else if (executeIndirectCallPlan(site.nativePlan, callee,
                execution.destination, values.ptr, values.length,
                contextAdjustment))
            return execution.next;
    }
    auto function_ = cast(const(Function)*) callee;
    static if (isValue)
        if (site.value.signature !is function_.signature)
            return callFunction!true(
                execution, *site, function_, contextAdjustment);
    return callFunction(execution, *site, function_, contextAdjustment);
}


// A call through a value whose type has another signature than the callee,
// or a call to a name whose definition has another signature or context than
// the declaration that the call uses (`CallSite.readsByRegister`). Each
// parameter takes the argument that is in its register. A C-variadic callee
// gets a cursor over the arguments that no named parameter reads.
pragma(inline, false)
private void redirectArguments(Decoded)(
    ref Decoded execution, scope const ref CallSite site,
    const(Function)* callee, ubyte* frame,
) {
    import core.stdc.string: memcpy, memset;
    import snakebite.native.variadic: VariadicLayout;
    import std.algorithm: min;

    const value = &site.value;
    const parameters = callee.signature.parameters;
    const declared = value.signature.parameters.length;
    const first = site.hasContext ? 1 : 0;
    const calleeHasContext = callee.contextOffset != size_t.max;
    // A call to a name passes a context as native code does: in the first
    // integer register, which the other side can read as an argument or a
    // parameter. A call through a value passes a context only to a callee
    // that reads one, because a function literal that converts to a delegate
    // can have no context slot (`callFunction`).
    const byRegister = site.kind == CallSite.Kind.guest;
    const bothHaveContext = site.hasContext && calleeHasContext;
    const declaredContext = byRegister ? site.hasContext : bothHaveContext;
    const calleeContext = byRegister ? calleeHasContext : bothHaveContext;
    const flow = ArgumentFlow(
        value.signature.parameters,
        value.surplusShapes,
        parameters,
        declaredContext,
        calleeContext,
    );
    const(ubyte)* addressOf(in size_t argument) {
        if (argument == ArgumentFlow.contextArgument)
            return execution.storage(site.args[0].callerOffset);
        return execution.storage(argument < declared
            ? site.args[first + argument].callerOffset
            : value.surplus[argument - declared].callerOffset);
    }
    size_t sizeOf(in size_t argument) {
        return argument == ArgumentFlow.contextArgument
            ? size_t.sizeof
            : flow.argumentAt(argument).size;
    }
    // A parameter with no argument in its register is zero.
    void read(ubyte* place, in size_t size, in size_t source) {
        memset(place, 0, size);
        if (source != size_t.max)
            memcpy(place, addressOf(source), min(size, sizeOf(source)));
    }

    if (calleeHasContext) {
        const source = calleeContext ? flow.contextSource : size_t.max;
        read(frame + callee.contextOffset, size_t.sizeof, source);
    }
    foreach (i, shape; parameters)
        read(frame + callee.parameterOffsets[i], shape.size, flow.sourceOf(i));

    if (callee.cursorOffset != size_t.max) {
        const unread = flow.unread;
        TypeFacts[] facts;
        foreach (argument; unread)
            facts ~= flow.argumentAt(argument).facts;
        const plan = VariadicLayout.of(facts);
        auto storage = execution.frames.reserve(plan.size, plan.alignment);
        plan.initialize(storage);
        foreach (i, offset; plan.offsets)
            memcpy(storage + offset, addressOf(unread[i]), facts[i].size);
        *cast(ubyte**) (frame + callee.cursorOffset) = storage;
        return;
    }

    // `types` and `cursor` are the last two arguments of the site and the two
    // parameters of the callee after the declared ones.
    if (callee.signature.variadic == Signature.Variadic.d
            && value.signature.variadic == Signature.Variadic.d)
        foreach (i; 0 .. 2) {
            const argument = site.args[$ - 2 + i];
            memcpy(frame + callee.parameterOffsets[parameters.length + i],
                execution.storage(argument.callerOffset), argument.width);
        }
}


// Copies each argument's address out of the caller's frame, in the order
// `args` names, for a call reached through a plan or a resolved entry
// (`indirect`, `native`, `builtin` in `runCall`'s switch) rather than a
// callee frame `callFunction` copies into directly.
private CallArguments gatherArguments(Decoded)(
    ref Decoded execution, in Arg[] args,
) {
    auto arguments = CallArguments(args.length);
    // const would make the address slots read-only.
    auto values = arguments.values;
    foreach (i, arg; args)
        values[i] = execution.storage(arg.callerOffset);
    return arguments;
}


// The dispatcher starts the callee after this opcode returns. The saved
// caller pc remains the call site until the callee returns, so exceptions
// can find the caller's handler while unwinding guest activations.
private const(Instruction)* callFunction(bool redirected = false, Decoded)(
    ref Decoded execution,
    scope const ref CallSite site,
    const(Function)* callee,
    in ptrdiff_t contextAdjustment = 0,
) {
    import core.stdc.string: memcpy;
    import std.algorithm: max;

    const mark = execution.frames.mark;
    scope(failure) execution.frames.release(mark);
    // The caller may have arguments waiting in a window of its frame, above
    // the reserved bytes. This callee gets its frame above every window.
    const running = execution.activation.function_;
    if (running.windowSlot != size_t.max)
        execution.frames.raiseTo(
            *cast(ubyte**) execution.storage(running.windowSlot)
            + running.windowBytes);
    assert(callee.frameAlignment > 0
        && (callee.frameAlignment & (callee.frameAlignment - 1)) == 0);
    const alignment = max(callee.frameAlignment, uint(Activation.alignof));
    const mask = size_t(alignment) - 1;
    const frameOffset = (Activation.sizeof + mask) & ~mask;
    auto activation = cast(Activation*) execution.frames.reserve(
        frameOffset + callee.frameSize, alignment);
    activation.frameMark = mark;
    activation.frame = cast(ubyte*) activation + frameOffset;

    // An inferred function literal can convert to a delegate without
    // gaining a context parameter. Use its declared parameter layout;
    // removing a context word can also change argument alignment.
    static if (redirected)
        redirectArguments(execution, site, callee, activation.frame);
    else if (site.hasContext && callee.contextOffset == size_t.max) {
        foreach (i, arg; site.args[1 .. $]) {
            if (i >= callee.parameterOffsets.length)
                internalFailure("a callee with the signature of the value has a "
                    ~ "parameter for each argument");
            memcpy(activation.frame + callee.parameterOffsets[i],
                execution.storage(arg.callerOffset), arg.width);
        }
    } else {
        foreach (arg; site.args)
            memcpy(activation.frame + arg.calleeOffset,
                execution.storage(arg.callerOffset), arg.width);
    }

    if (contextAdjustment != 0) {
        static if (redirected)
            const contextOffset = callee.contextOffset;
        else
            const contextOffset = site.args[0].calleeOffset;
        if (contextOffset != size_t.max)
            *cast(ubyte**) (activation.frame + contextOffset) +=
                contextAdjustment;
    }
    initializeClosure(callee, activation.frame, execution.frames);

    activation.returnPlace = callee.returnPlace.bind(
        execution.frames, activation.frame,
        site.returnWidth == 0 ? null : execution.destination);
    initializeWindow(callee, activation.frame, execution.frames);
    countCallIfOn(callee);
    activation.pc = callee.instructions.ptr;
    activation.function_ = callee;
    activation.cleanupMark = execution.frames.cleanupMark;
    activation.parent = execution._dispatch.current;
    activation.parent.resume = execution.next;
    execution._dispatch.pending = activation;
    return callee.instructions.ptr;
}


// Copies `Instruction.width` bytes from `Instruction.source` to `returnPlace` -
// `null` when the caller discarded the result, the same convention every
// backend uses for a call whose value nothing reads. `Instruction.destination`
// is unused: there is no frame slot on the receiving end, only `returnPlace`.
// `width` is 0 to read the width from the instruction, and `frameOnly` says the
// source is a plain frame offset. In a chained build an activation with no
// cleanup resumes its caller by tail call; in every other case it returns
// `null`, which ends the activation.
package const(Instruction)* returnHandler(size_t width, bool frameOnly)(
    const(Instruction)* pc,
    Activation* activation,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    import core.stdc.string: memcpy;

    static if (frameOnly)
        const source = frame + pc.source;
    else
        const source = operandStorage(frame, pc.source);
    auto place = activation.returnPlace;
    if (place !is null && place != source) {
        static if (width == 0)
            memcpy(place, source, pc.width);
        else
            memcpy(place, source, width);
    }
    static if (chainedDispatch) {
        static if (observeGuestPaths)
            observeGuestPath(state, activation, pc, null, ObservedEdge.return_);
        const resume = leaveToCaller(activation, state);
        if (resume !is null) {
            ulong none0 = void;
            double none1 = void;
            return resume.handler(resume, state.current, state, state.current.frame,
                none0, none1);
        }
    }
    return null;
}

// An activation with no temporary to destroy leaves for its caller from the
// returning handler: it releases its frame, makes the caller current and
// gives the caller's resume point. `null` means `dispatchLoop` must end the
// activation, because it has a cleanup to run or no caller.
private const(Instruction)* leaveToCaller(
    Activation* activation,
    DispatchState* state,
) {
    auto parent = activation.parent;
    auto frames = state.frames;
    if (parent is null || frames.cleanupMark != activation.cleanupMark)
        return null;
    frames.release(activation.frameMark);
    state.current = parent;
    return parent.resume;
}

public alias opReturn = returnHandler!(0, false);

package const(Instruction)* opThenReturn(alias operation)(
    const(Instruction)* pc,
    Activation* activation,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    static if (chainedDispatch)
        // The chain reaches the separate return by itself.
        return operation(pc, activation, state, frame, r0, fp0);
    else {
        const next = operation(pc, activation, state, frame, r0, fp0);
        return opReturn(next, activation, state, frame, r0, fp0);
    }
}

public const(Instruction)* opReturnVoid(
    const(Instruction)* pc,
    Activation* activation,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    activation.pc = pc;
    static if (chainedDispatch) {
        static if (observeGuestPaths)
            observeGuestPath(state, activation, pc, null, ObservedEdge.return_);
        const resume = leaveToCaller(activation, state);
        if (resume !is null) {
            ulong none0 = void;
            double none1 = void;
            return resume.handler(resume, state.current, state, state.current.frame,
                none0, none1);
        }
    }
    return null;
}

// Ends a cleanup range, which `dispatch` runs up to the instruction at
// `Activation.end`. Anywhere else it does nothing.
package const(Instruction)* opRangeEnd(
    const(Instruction)* pc,
    Activation* activation,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    if (pc is activation.end)
        return null;
    return opRangeEndPass(pc, activation, state, frame, r0, fp0);
}

// Ends, as `opRangeEnd`, the cleanup of a value that a full expression can
// destroy with no exception. The destination has the `EndFlag` of the value:
// the exception goes on, or the function goes on with the next instruction.
package const(Instruction)* opValueEnd(
    const(Instruction)* pc,
    Activation* activation,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    import snakebite.language.control.protection: EndFlag, goesOnAfterEnd;

    if (pc !is activation.end)
        return opRangeEndPass(pc, activation, state, frame, r0, fp0);
    // `auto`: a `const` one gives no storage.
    auto execution = Execution!(OperandKind.storage, OperandKind.immediate)(
        pc, activation, state, frame);
    const flag = loadUnsigned(execution.destination, EndFlag.sizeof);
    state.parent.isExceptionDropped = !goesOnAfterEnd(cast(ubyte) flag);
    return null;
}

private alias opRangeEndPass =
    execute!(runRangeEndPass, OperandKind.immediate, OperandKind.immediate);

private const(Instruction)* runRangeEndPass(Decoded)(
    ref Decoded execution,
) {
    return execution.next;
}


// Unconditionally transfers control to the instruction `execution.destination`
// already names, resolved (see `Instruction.destination`'s own doc) to
// that instruction's address by the compiler before this VM ever runs it.
package alias opJump =
    execute!(runJump, OperandKind.immediate, OperandKind.immediate);

private const(Instruction)* runJump(Decoded)(
    ref Decoded execution,
) {
    const target = cast(const(Instruction)*) execution.destination;
    return target;
}


// Transfers control to `execution.source` (resolved the same way `opJump`'s own
// target is) when the `execution.width` bytes at `execution.destination` are
// all
// zero - an `if` whose condition was false, a loop whose condition no
// longer holds, the left side of a short-circuiting `&&` - and falls
// through to the next instruction otherwise.
package alias opBranchFalse =
    execute!(runBranchFalse, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runBranchFalse(Decoded)(
    ref Decoded execution,
) {
    if (loadUnsigned(execution.destination, execution.width) == 0) {
        const target = cast(const(Instruction)*) execution.source;
        return target;
    }

    return execution.next;
}


// As `opBranchFalse`, taking the branch when the tested bytes are instead
// nonzero - the left side of a short-circuiting `||`.
package alias opBranchTrue =
    execute!(runBranchTrue, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runBranchTrue(Decoded)(
    ref Decoded execution,
) {
    if (loadUnsigned(execution.destination, execution.width) != 0) {
        const target = cast(const(Instruction)*) execution.source;
        return target;
    }

    return execution.next;
}


// The arithmetic and bitwise opcodes whose bits do not depend on either
// operand's signedness: dmd's usual arithmetic conversions already bring
// both operands to `destination`'s own type before the compiler emits
// one of these, so the low bits `+`, `-`, `*`, `&`, `|`, `^` and `<<`
// leave are the same whichever way the wider intermediate was extended.
// `destination` holds the left operand on entry and the answer on exit;
// `source` holds the right operand, read but not written.
public alias opAdd =
    execute!(runAdd, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runAdd(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    const b = loadUnsigned(execution.source, execution.width);
    storeWidth(place, cast(long) (a + b), execution.width);
    return execution.next;
}

package alias opSubtract =
    execute!(runSubtract, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runSubtract(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    const b = loadUnsigned(execution.source, execution.width);
    storeWidth(place, cast(long) (a - b), execution.width);
    return execution.next;
}

package alias opMultiply =
    execute!(runMultiply, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runMultiply(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    const b = loadUnsigned(execution.source, execution.width);
    storeWidth(place, cast(long) (a * b), execution.width);
    return execution.next;
}

private T applyFloatBinary(string operation, T)(T left, T right)
        @nogc nothrow pure {
    return mixin("left " ~ operation ~ " right");
}

private alias opFloatBinary(string operation) =
    execute!(runFloatBinary, OperandKind.storage, OperandKind.storage, operation);

private const(Instruction)* runFloatBinary(string operation, Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    if (execution.width == float.sizeof)
        *cast(float*) place = applyFloatBinary!operation(
            *cast(float*) place,
            *cast(const float*) (execution.source),
        );
    else if (execution.width == double.sizeof)
        *cast(double*) place = applyFloatBinary!operation(
            *cast(double*) place,
            *cast(const double*) (execution.source),
        );
    else {
        assert(execution.width == real.sizeof);
        *cast(real*) place = applyFloatBinary!operation(
            *cast(real*) place,
            *cast(const real*) (execution.source),
        );
    }
    return execution.next;
}

// A complex operation: `destination` holds the left operand on entry and
// the answer on exit, `source` the right operand, `width` the part width,
// and `sourceWidth` what each operand holds, as `ComplexOperands.packed`.
package alias opComplex(ComplexOperation operation) =
    executeOnce!(runComplex, OperandKind.storage, OperandKind.storage, operation);

private const(Instruction)* runComplex(ComplexOperation operation, Decoded)(
    ref Decoded execution,
) {
    import snakebite.native.value: applyComplex, ComplexOperands;

    applyComplex!operation(execution.destination, execution.destination,
        execution.source, ComplexOperands.unpack(execution.sourceWidth),
        execution.width);
    return execution.next;
}

// `-x` for a complex `x` in `destination`, whose part width is `width`.
package alias opComplexNegate =
    execute!(runComplexNegate, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runComplexNegate(Decoded)(
    ref Decoded execution,
) {
    import snakebite.native.value: negateComplex;

    negateComplex(execution.destination, execution.destination,
        execution.width);
    return execution.next;
}

package alias opFloatAdd = opFloatBinary!"+";
package alias opFloatSubtract = opFloatBinary!"-";
package alias opFloatMultiply = opFloatBinary!"*";
package alias opFloatDivide = opFloatBinary!"/";
package alias opFloatModulo = opFloatBinary!"%";

package alias opBitAnd =
    execute!(runBitAnd, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runBitAnd(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    const b = loadUnsigned(execution.source, execution.width);
    storeWidth(place, cast(long) (a & b), execution.width);
    return execution.next;
}

package alias opBitOr =
    execute!(runBitOr, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runBitOr(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    const b = loadUnsigned(execution.source, execution.width);
    storeWidth(place, cast(long) (a | b), execution.width);
    return execution.next;
}

package alias opBitXor =
    execute!(runBitXor, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runBitXor(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    const b = loadUnsigned(execution.source, execution.width);
    storeWidth(place, cast(long) (a ^ b), execution.width);
    return execution.next;
}

package alias opShiftLeft =
    execute!(runShiftLeft, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runShiftLeft(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    const b = shiftCount(
        loadUnsigned(execution.source, execution.width), execution.width);
    storeWidth(place, cast(long) (a << b), execution.width);
    return execution.next;
}

// `>>` on an unsigned left operand, and `>>>` whatever the left operand's
// signedness: both fill the vacated high bits with zero.
package alias opShiftRightLogical =
    execute!(runShiftRightLogical, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runShiftRightLogical(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    const b = shiftCount(
        loadUnsigned(execution.source, execution.width), execution.width);
    storeWidth(place, cast(long) (a >> b), execution.width);
    return execution.next;
}

// `>>` on a signed left operand: the vacated high bits copy the sign bit
// down instead, so the left operand is read signed - the one binary
// opcode besides the divisions and comparisons below whose bits depend on
// an operand's signedness, and the only one of those where reading
// `source` signed as well would be wrong: the right operand is a shift
// count, not a value in the left operand's own domain.
package alias opShiftRightArithmetic =
    execute!(runShiftRightArithmetic, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runShiftRightArithmetic(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadSigned(place, execution.width);
    const b = shiftCount(
        loadUnsigned(execution.source, execution.width), execution.width);
    storeWidth(place, a >> b, execution.width);
    return execution.next;
}

// Division and modulo, unlike every other binary opcode above, answer
// differently depending on how both operands were read - so unlike those,
// this pair (and their `Unsigned` counterparts below) read `source`
// according to the same signedness as `destination` rather than always
// unsigned. D's own `/` and `%` on `long` already truncate toward zero
// and take the dividend's sign the way this needs, so this opcode is
// nothing more than that operator applied to the widened execution.
package alias opDivideSigned =
    execute!(runDivideSigned, OperandKind.storage, OperandKind.storage);

package alias opDivideSigned32 =
    execute!(runSigned32, OperandKind.storage, OperandKind.storage, "/");

package alias opModuloSigned32 =
    execute!(runSigned32, OperandKind.storage, OperandKind.storage, "%");

private const(Instruction)* runSigned32(string operation, Decoded)(
    ref Decoded execution,
) {
    const dividend = *cast(int*) execution.destination;
    const divisor = *cast(int*) execution.source;
    mixin("*cast(int*) execution.destination = dividend "
        ~ operation ~ " divisor;");
    return execution.next;
}

private const(Instruction)* runDivideSigned(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadSigned(place, execution.width);
    const b = loadSigned(execution.source, execution.width);
    storeWidth(place, a / b, execution.width);
    return execution.next;
}

package alias opModuloSigned =
    execute!(runModuloSigned, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runModuloSigned(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadSigned(place, execution.width);
    const b = loadSigned(execution.source, execution.width);
    storeWidth(place, a % b, execution.width);
    return execution.next;
}

package alias opDivideUnsigned =
    execute!(runDivideUnsigned, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runDivideUnsigned(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    const b = loadUnsigned(execution.source, execution.width);
    storeWidth(place, cast(long) (a / b), execution.width);
    return execution.next;
}

package alias opModuloUnsigned =
    execute!(runModuloUnsigned, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runModuloUnsigned(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    const b = loadUnsigned(execution.source, execution.width);
    storeWidth(place, cast(long) (a % b), execution.width);
    return execution.next;
}


// The eight relational-comparison opcodes: `destination` holds the left
// operand and `source` the right one on entry, both read at `execution.width`
// with the signedness the opcode's own name commits to, since an
// ordering answers differently depending on it - `uint.max < 1u` is
// false, but the same bits read signed (`-1 < 1`) are true. Only the
// answer's single byte at `destination` is written; the compiler copies
// it out to wherever the `bool` result is actually needed.
package alias opLessThanSigned =
    execute!(runLessThanSigned, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runLessThanSigned(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadSigned(place, execution.width);
    const b = loadSigned(execution.source, execution.width);
    *cast(ubyte*) place = (a < b) ? 1 : 0;
    return execution.next;
}

package alias opLessThanUnsigned =
    execute!(runLessThanUnsigned, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runLessThanUnsigned(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    const b = loadUnsigned(execution.source, execution.width);
    *cast(ubyte*) place = (a < b) ? 1 : 0;
    return execution.next;
}

package alias opLessOrEqualSigned =
    execute!(runLessOrEqualSigned, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runLessOrEqualSigned(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadSigned(place, execution.width);
    const b = loadSigned(execution.source, execution.width);
    *cast(ubyte*) place = (a <= b) ? 1 : 0;
    return execution.next;
}

package alias opLessOrEqualUnsigned =
    execute!(runLessOrEqualUnsigned, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runLessOrEqualUnsigned(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    const b = loadUnsigned(execution.source, execution.width);
    *cast(ubyte*) place = (a <= b) ? 1 : 0;
    return execution.next;
}

package alias opGreaterThanSigned =
    execute!(runGreaterThanSigned, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runGreaterThanSigned(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadSigned(place, execution.width);
    const b = loadSigned(execution.source, execution.width);
    *cast(ubyte*) place = (a > b) ? 1 : 0;
    return execution.next;
}

package alias opGreaterThanUnsigned =
    execute!(runGreaterThanUnsigned, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runGreaterThanUnsigned(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    const b = loadUnsigned(execution.source, execution.width);
    *cast(ubyte*) place = (a > b) ? 1 : 0;
    return execution.next;
}

package alias opGreaterOrEqualSigned =
    execute!(runGreaterOrEqualSigned, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runGreaterOrEqualSigned(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadSigned(place, execution.width);
    const b = loadSigned(execution.source, execution.width);
    *cast(ubyte*) place = (a >= b) ? 1 : 0;
    return execution.next;
}

package alias opGreaterOrEqualUnsigned =
    execute!(runGreaterOrEqualUnsigned, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runGreaterOrEqualUnsigned(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    const b = loadUnsigned(execution.source, execution.width);
    *cast(ubyte*) place = (a >= b) ? 1 : 0;
    return execution.next;
}

// `==`/`!=`: both operands share one type by the time the compiler emits
// either of these, so the same bits compare equal whichever way they are
// read - neither needs a signed and an unsigned form.
package alias opEqual =
    execute!(runEqual, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runEqual(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    const b = loadUnsigned(execution.source, execution.width);
    *cast(ubyte*) place = (a == b) ? 1 : 0;
    return execution.next;
}

// Bytewise equality for two native dynamic-array values. The compiler emits
// this only when DMD left EqualExp.lowering null, which means the element
// types are safe for memcmp. `destination` holds the left array on entry and
// the bool result on exit; `source` holds the right array; `width` is the
// element size.
package alias opArrayEqual =
    execute!(runArrayEqual, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runArrayEqual(Decoded)(
    ref Decoded execution,
) {
    import core.stdc.string: memcmp;

    const left = *cast(const(void)[]*) (execution.destination);
    const right = *cast(const(void)[]*) (execution.source);
    const byteLength = left.length * execution.width;
    const equal = left.length == right.length
        && (byteLength == 0 || memcmp(left.ptr, right.ptr, byteLength) == 0);
    *cast(ubyte*) (execution.destination) = equal ? 1 : 0;
    return execution.next;
}

// Bytewise equality for two native static-array values, laid out in place
// in the frame with no length/pointer header of their own - unlike
// `opArrayEqual`'s dynamic arrays, `destination` and `source` already are
// the arrays' own bytes, not a `{length, pointer}` pair pointing at them.
// `width` is the whole array's own byte size, every element's bytes
// together, since a static array's dimension is part of its type rather
// than a run-time value to compare separately.
package alias opStaticArrayEqual =
    execute!(runStaticArrayEqual, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runStaticArrayEqual(Decoded)(
    ref Decoded execution,
) {
    import core.stdc.string: memcmp;

    const equal = execution.width == 0
        || memcmp(execution.destination, execution.source, execution.width) == 0;
    *cast(ubyte*) (execution.destination) = equal ? 1 : 0;
    return execution.next;
}

package alias opNotEqual =
    execute!(runNotEqual, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runNotEqual(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    const b = loadUnsigned(execution.source, execution.width);
    *cast(ubyte*) place = (a != b) ? 1 : 0;
    return execution.next;
}

// Floating comparisons read values in their declared precision instead of
// reusing integral bit comparisons. This preserves IEEE 754 equality for
// NaN and signed zero and gives ordering the host's floating semantics.
private bool applyFloatComparison(string operation, T)(T left, T right)
        @nogc nothrow pure {
    return mixin("left " ~ operation ~ " right");
}

private alias opFloatComparison(string operation) =
    execute!(runFloatComparison, OperandKind.storage, OperandKind.storage, operation);

private const(Instruction)* runFloatComparison(string operation, Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    bool result;
    if (execution.width == float.sizeof)
        result = applyFloatComparison!operation(
            *cast(float*) place,
            *cast(const float*) (execution.source),
        );
    else if (execution.width == double.sizeof)
        result = applyFloatComparison!operation(
            *cast(double*) place,
            *cast(const double*) (execution.source),
        );
    else {
        assert(execution.width == real.sizeof);
        result = applyFloatComparison!operation(
            *cast(real*) place,
            *cast(const real*) (execution.source),
        );
    }
    *cast(ubyte*) place = result ? 1 : 0;
    return execution.next;
}

package alias opFloatEqual = opFloatComparison!"==";
package alias opFloatNotEqual = opFloatComparison!"!=";
package alias opFloatLessThan = opFloatComparison!"<";
package alias opFloatLessOrEqual = opFloatComparison!"<=";
package alias opFloatGreaterThan = opFloatComparison!">";
package alias opFloatGreaterOrEqual = opFloatComparison!">=";


// Element addressing. `destination` receives the address of an element:
// `source` is the array operand, `sourceWidth` the index operand (a
// `size_t`) and `width` the element size. The compiler emits the bounds
// check as a branch before them, so they cannot throw.
package(snakebite) enum IndexBase {
    // `source` holds a `{length, pointer}` slice.
    slice,
    // `source` is the storage of the elements.
    staticArray,
    // `source` holds a pointer to the elements.
    pointer,
}

private alias opIndex(IndexBase base) =
    execute!(runIndex, OperandKind.storage, OperandKind.storage, base);

private const(Instruction)* runIndex(IndexBase base, Decoded)(
    ref Decoded execution,
) {
    import snakebite.native.value: arrayPointerOffset;

    static if (base == IndexBase.slice)
        auto first = *cast(ubyte**) (execution.source + arrayPointerOffset);
    else static if (base == IndexBase.staticArray)
        auto first = execution.source;
    else
        auto first = *cast(ubyte**) execution.source;
    const index = *cast(const(size_t)*) execution.rightStorage;
    *cast(ubyte**) execution.destination = first + index * execution.width;
    return execution.next;
}

// The accesses of `opCheckedIndex`. A store whose value can fail is split in
// two: `check` tests the bounds and does nothing else, and `storeUnchecked`
// stores, without a test, after the value ran. The error order stays native:
// the left side fails first.
package enum CheckedAccess {
    load,
    store,
    check,
    storeUnchecked,
}

// A bounds-checked element access in one instruction. `destination` is the
// value operand (read by a store, written by a load), `source` the operand
// that holds the elements, `width` the frame offset of the index in its low
// 32 bits and, in the high 32 bits, either a signed 32-bit offset that is
// added to the index, in the index's own width, or (with `fixedLength`) the
// length of a static array. `sourceWidth` is the instruction that runs when
// the access succeeded. When the index is out of bounds, the next
// instruction runs: the failure code the compiler emitted after this one.
// With `constantValue`, a store reads the value from the constant pool: its
// `destination` is the address of the value.
private alias opCheckedIndex(CheckedAccess access, bool fixedLength,
        size_t indexWidth, bool signed, size_t elementSize,
        bool constantValue, bool sharedAccess) =
    execute!(runCheckedIndex,
        constantValue ? OperandKind.immediate : OperandKind.storage,
        OperandKind.storage, access, fixedLength, indexWidth, signed,
        elementSize, sharedAccess);

private const(Instruction)* runCheckedIndex(CheckedAccess access,
    bool fixedLength, size_t indexWidth, bool signed, size_t elementSize,
    bool sharedAccess, Decoded)(
    ref Decoded execution,
) {
    import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;

    const packed = execution.width;
    static if (fixedLength)
        enum offset = 0;
    else
        const offset = cast(int) (packed >> 32);
    const indexPlace = execution.storage(cast(uint) packed);
    static if (indexWidth == 4 && signed) {
        const sum = *cast(const(int)*) indexPlace + offset;
        const index = cast(size_t) cast(long) sum;
    } else static if (indexWidth == 4) {
        const sum = *cast(const(uint)*) indexPlace + cast(uint) offset;
        const index = cast(size_t) sum;
    } else
        const index = *cast(const(size_t)*) indexPlace
            + cast(size_t) cast(long) offset;
    static if (access != CheckedAccess.storeUnchecked) {
        static if (fixedLength)
            const length = packed >> 32;
        else
            const length = *cast(const(size_t)*) (execution.source
                + arrayLengthOffset);
        if (index >= length)
            return execution.next;
    }
    static if (access == CheckedAccess.check)
        return cast(const(Instruction)*) execution.sourceWidth;
    else {
        static if (elementSize == 1)
            alias Element = ubyte;
        else static if (elementSize == 2)
            alias Element = ushort;
        else static if (elementSize == 4)
            alias Element = uint;
        else
            alias Element = ulong;
        static if (fixedLength)
            auto element = cast(Element*) (execution.source
                + index * elementSize);
        else
            auto element = cast(Element*) (*cast(ubyte**) (execution.source
                + arrayPointerOffset) + index * elementSize);
        static if (access == CheckedAccess.load)
            *cast(Element*) execution.destination = *element;
        else
            *element = *cast(const(Element)*) execution.destination;
        static if (access == CheckedAccess.storeUnchecked)
            return execution.next;
        else
            return cast(const(Instruction)*) execution.sourceWidth;
    }
}

// One instantiation of `opCheckedIndex`.
private struct CheckedInstance {
    Instruction.Handler handler;
    CheckedAccess access;
    bool fixedLength;
    size_t indexWidth;
    bool signed;
    size_t elementSize;
    bool constantValue;
    bool sharedAccess;
}

private enum checkedIndexShapes = [[4UL, 1UL], [4UL, 0UL], [8UL, 0UL]];
private enum checkedIndexElementSizes = [1UL, 2UL, 4UL, 8UL];

// Every instantiation of `opCheckedIndex`: the one list that the lookups and
// the roles below are built from.
private immutable CheckedInstance[] checkedInstances =
    allCheckedInstances();

private alias CheckedTable =
    HandlerTable!(CheckedInstance, checkedInstances.length);

private immutable CheckedTable checkedTable;

private CheckedInstance[] allCheckedInstances() {
    CheckedInstance[] all;
    static foreach (kind; [EnumMembers!CheckedAccess])
        static foreach (fixed; [false, true])
            static foreach (shape; checkedIndexShapes)
                static foreach (size; checkedIndexElementSizes)
                    static if (kind != CheckedAccess.check || size == 1)
                        static foreach (sharedAccess; [false, true]) {
                            all ~= CheckedInstance(
                                &opCheckedIndex!(kind, fixed, shape[0],
                                    shape[1] == 1, size, false, sharedAccess),
                                kind, fixed, shape[0], shape[1] == 1, size,
                                false, sharedAccess);
                            static if (kind == CheckedAccess.store)
                                all ~= CheckedInstance(
                                    &opCheckedIndex!(kind, fixed, shape[0],
                                        shape[1] == 1, size, true, sharedAccess),
                                    kind, fixed, shape[0], shape[1] == 1, size,
                                    true, sharedAccess);
                        }
    return all;
}

shared static this() {
    CheckedTable table;
    foreach (instance; checkedInstances)
        table.addOnly(instance);
    checkedTable = cast(immutable) table;
}

// The bytes that `handler` writes to its destination when it is a checked
// load, otherwise 0.
package size_t checkedLoadWidth(in Instruction.Handler handler) {
    const found = checkedTable.find(handler);
    return found !is null && found.access == CheckedAccess.load
        ? found.elementSize : 0;
}

// A `check` does not read an element, so one size stands for all.
package Instruction.Handler checkedIndexHandler(
    in CheckedAccess access, in bool fixedLength, in size_t indexWidth,
    in bool signed, in size_t elementSize, in bool constantValue,
    in bool sharedAccess,
) {
    import std.conv: text;

    const handlerSize = access == CheckedAccess.check ? 1 : elementSize;
    foreach (instance; checkedInstances)
        if (instance.access == access && instance.fixedLength == fixedLength
                && instance.indexWidth == indexWidth
                && instance.signed == signed
                && instance.sharedAccess == sharedAccess
                && instance.elementSize == handlerSize) {
            if (instance.constantValue == constantValue)
                return instance.handler;
            if (constantValue && access != CheckedAccess.store)
                internalFailure("only a checked store has a constant");
        }
    internalFailure(text("no checked-index handler for a ", indexWidth,
        "-byte ", signed ? "signed" : "unsigned", " index and ", handlerSize,
        "-byte elements"));
}

package alias opIndexSlice = opIndex!(IndexBase.slice);
package alias opIndexStatic = opIndex!(IndexBase.staticArray);
package alias opIndexPointer = opIndex!(IndexBase.pointer);


// Three-address forms. `source` is the left operand,
// `sourceWidth` the right operand, `destination` the result. All three are
// storage operands, except that with `constant` the right operand is the
// address of a constant in the native constant pool; the result is written
// after both operands are read.
private ubyte* rightOperand(bool constant, Decoded)(ref Decoded execution) {
    static if (constant)
        return cast(ubyte*) execution.sourceWidth;
    else
        return execution.rightStorage;
}

private alias opInt3(string operation, bool constant = false) =
    execute!(runInt3, OperandKind.storage, OperandKind.storage, operation,
        constant);

private const(Instruction)* runInt3(string operation, bool constant, Decoded)(
    ref Decoded execution,
) {
    const a = loadUnsigned(execution.source, execution.width);
    const b = loadUnsigned(rightOperand!constant(execution), execution.width);
    storeWidth(execution.destination,
        cast(long) mixin("a " ~ operation ~ " b"), execution.width);
    return execution.next;
}

private alias opShift3(string operation, bool signed, bool constant = false) =
    execute!(runShift3, OperandKind.storage, OperandKind.storage, operation,
        signed, constant);

private const(Instruction)* runShift3(string operation, bool signed,
    bool constant, Decoded)(
    ref Decoded execution,
) {
    static if (signed)
        const a = loadSigned(execution.source, execution.width);
    else
        const a = loadUnsigned(execution.source, execution.width);
    const b = shiftCount(
        loadUnsigned(rightOperand!constant(execution), execution.width),
        execution.width);
    storeWidth(execution.destination,
        cast(long) mixin("a " ~ operation ~ " b"), execution.width);
    return execution.next;
}

// `/` and `%` read both operands with the signedness of the operation.
private alias opDivide3(string operation, bool signed, bool constant = false) =
    execute!(runDivide3, OperandKind.storage, OperandKind.storage, operation,
        signed, constant);

private const(Instruction)* runDivide3(string operation, bool signed,
    bool constant, Decoded)(
    ref Decoded execution,
) {
    // Signed 32-bit division is native `int` division, so `int.min / -1`
    // traps as it does in compiled D. The widened path below would not.
    static if (signed) {
        if (execution.width == int.sizeof) {
            const dividend = *cast(const int*) execution.source;
            const divisor = *cast(const int*) rightOperand!constant(execution);
            *cast(int*) execution.destination = mixin("dividend "
                ~ operation ~ " divisor");
            return execution.next;
        }
    }
    static if (signed)
        alias load = loadSigned;
    else
        alias load = loadUnsigned;
    const a = load(execution.source, execution.width);
    const b = load(rightOperand!constant(execution), execution.width);
    storeWidth(execution.destination, cast(long) mixin("a " ~ operation ~ " b"),
        execution.width);
    return execution.next;
}

private alias opFloat3(string operation, bool constant = false) =
    execute!(runFloat3, OperandKind.storage, OperandKind.storage, operation,
        constant);

private const(Instruction)* runFloat3(string operation, bool constant, Decoded)(
    ref Decoded execution,
) {
    const right = rightOperand!constant(execution);
    if (execution.width == double.sizeof)
        *cast(double*) execution.destination = applyFloatBinary!operation(
            *cast(const double*) execution.source,
            *cast(const double*) right);
    else if (execution.width == float.sizeof)
        *cast(float*) execution.destination = applyFloatBinary!operation(
            *cast(const float*) execution.source,
            *cast(const float*) right);
    else
        *cast(real*) execution.destination = applyFloatBinary!operation(
            *cast(const real*) execution.source,
            *cast(const real*) right);
    return execution.next;
}

private alias opCompare3(string operation, bool signed, bool constant = false) =
    execute!(runCompare3, OperandKind.storage, OperandKind.storage,
        operation, signed, constant);

private const(Instruction)* runCompare3(string operation, bool signed,
    bool constant, Decoded)(
    ref Decoded execution,
) {
    static if (signed)
        alias load = loadSigned;
    else
        alias load = loadUnsigned;
    const a = load(execution.source, execution.width);
    const b = load(rightOperand!constant(execution), execution.width);
    *cast(ubyte*) execution.destination = mixin("a " ~ operation ~ " b")
        ? 1 : 0;
    return execution.next;
}

private alias opFloatCompare3(string operation, bool constant = false) =
    execute!(runFloatCompare3, OperandKind.storage, OperandKind.storage,
        operation, constant);

private const(Instruction)* runFloatCompare3(string operation, bool constant,
    Decoded)(
    ref Decoded execution,
) {
    const right = rightOperand!constant(execution);
    bool result;
    if (execution.width == double.sizeof)
        result = applyFloatComparison!operation(
            *cast(const double*) execution.source, *cast(const double*) right);
    else if (execution.width == float.sizeof)
        result = applyFloatComparison!operation(
            *cast(const float*) execution.source, *cast(const float*) right);
    else
        result = applyFloatComparison!operation(
            *cast(const real*) execution.source, *cast(const real*) right);
    *cast(ubyte*) execution.destination = result ? 1 : 0;
    return execution.next;
}

// A three-address handler: its name, the template that makes it, the operator
// that the template takes and, for some templates, a flag (`signed` for
// comparisons and divisions, `arithmetic` for a right shift).
private struct ThreeAddress {
    string name;
    string family;
    string symbol;
    bool hasFlag;
    bool flag;

    // The arguments of the template, as D source.
    string arguments() const {
        return '"' ~ symbol ~ '"' ~ (hasFlag ? (flag ? ", true" : ", false") : "");
    }
}

private enum threeAddressNames = [
    ThreeAddress("opAdd3", "opInt3", "+"),
    ThreeAddress("opSubtract3", "opInt3", "-"),
    ThreeAddress("opMultiply3", "opInt3", "*"),
    ThreeAddress("opBitAnd3", "opInt3", "&"),
    ThreeAddress("opBitOr3", "opInt3", "|"),
    ThreeAddress("opBitXor3", "opInt3", "^"),
    ThreeAddress("opShiftLeft3", "opShift3", "<<", hasFlag: true, flag: false),
    ThreeAddress("opShiftRightLogical3", "opShift3", ">>",
        hasFlag: true, flag: false),
    ThreeAddress("opShiftRightArithmetic3", "opShift3", ">>",
        hasFlag: true, flag: true),
    ThreeAddress("opDivideSigned3", "opDivide3", "/",
        hasFlag: true, flag: true),
    ThreeAddress("opDivideUnsigned3", "opDivide3", "/",
        hasFlag: true, flag: false),
    ThreeAddress("opModuloSigned3", "opDivide3", "%",
        hasFlag: true, flag: true),
    ThreeAddress("opModuloUnsigned3", "opDivide3", "%",
        hasFlag: true, flag: false),
    ThreeAddress("opFloatAdd3", "opFloat3", "+"),
    ThreeAddress("opFloatSubtract3", "opFloat3", "-"),
    ThreeAddress("opFloatMultiply3", "opFloat3", "*"),
    ThreeAddress("opFloatDivide3", "opFloat3", "/"),
    ThreeAddress("opLessThanSigned3", "opCompare3", "<",
        hasFlag: true, flag: true),
    ThreeAddress("opLessThanUnsigned3", "opCompare3", "<",
        hasFlag: true, flag: false),
    ThreeAddress("opLessOrEqualSigned3", "opCompare3", "<=",
        hasFlag: true, flag: true),
    ThreeAddress("opLessOrEqualUnsigned3", "opCompare3", "<=",
        hasFlag: true, flag: false),
    ThreeAddress("opGreaterThanSigned3", "opCompare3", ">",
        hasFlag: true, flag: true),
    ThreeAddress("opGreaterThanUnsigned3", "opCompare3", ">",
        hasFlag: true, flag: false),
    ThreeAddress("opGreaterOrEqualSigned3", "opCompare3", ">=",
        hasFlag: true, flag: true),
    ThreeAddress("opGreaterOrEqualUnsigned3", "opCompare3", ">=",
        hasFlag: true, flag: false),
    ThreeAddress("opEqual3", "opCompare3", "==", hasFlag: true, flag: false),
    ThreeAddress("opNotEqual3", "opCompare3", "!=", hasFlag: true, flag: false),
    ThreeAddress("opFloatEqual3", "opFloatCompare3", "=="),
    ThreeAddress("opFloatNotEqual3", "opFloatCompare3", "!="),
    ThreeAddress("opFloatLessThan3", "opFloatCompare3", "<"),
    ThreeAddress("opFloatLessOrEqual3", "opFloatCompare3", "<="),
    ThreeAddress("opFloatGreaterThan3", "opFloatCompare3", ">"),
    ThreeAddress("opFloatGreaterOrEqual3", "opFloatCompare3", ">="),
];

static foreach (triple; threeAddressNames) {
    mixin("package alias " ~ triple.name ~ " = " ~ triple.family ~ "!("
        ~ triple.arguments ~ ", false);");
    mixin("package alias " ~ triple.name ~ "K = " ~ triple.family ~ "!("
        ~ triple.arguments ~ ", true);");
}

// Every three-address handler, and the form of each with a constant right
// operand at the same position.
package alias threeAddressHandlers = mixin(handlerList(""));
package alias threeAddressConstantHandlers = mixin(handlerList("K"));

// The index in `threeAddressHandlers` of the first comparison, which writes
// one byte whatever its operand width. Every later handler is a comparison.
package enum firstComparisonHandler = () {
    foreach (index, triple; threeAddressNames)
        if (triple.family == "opCompare3")
            return index;
    assert(false, "no comparison handler");
}();

private string handlerList(in string suffix) {
    string list = "AliasSeq!(";
    foreach (triple; threeAddressNames)
        list ~= triple.name ~ suffix ~ ", ";
    return list ~ ")";
}

// The form of a three-address handler whose right operand is a constant, or
// null.
package Instruction.Handler constantForm(Instruction.Handler handler) {
    static foreach (triple; threeAddressNames)
        if (handler is mixin("&" ~ triple.name))
            return mixin("&" ~ triple.name ~ "K");
    return null;
}

// How a fused compare-and-branch reads its operands. A floating compare is
// never rewritten as the opposite compare (`!(a < b)` is not `a >= b` for
// NaN): each handler jumps when its own answer equals `jumpWhen`.
package(snakebite) enum CompareKind {
    signed,
    unsigned,
    floating,
}

package(snakebite) enum Comparison {
    lessThan,
    lessOrEqual,
    greaterThan,
    greaterOrEqual,
    equal,
    notEqual,
}

private enum comparisonSymbols = ["<", "<=", ">", ">=", "==", "!="];

// Compare and branch in one instruction. `destination` is the left operand,
// `source` the right operand (or, with `constant`, the address of a
// constant in the native constant pool), `sourceWidth` the branch target.
private alias opFusedBranch(Comparison comparison, CompareKind kind,
    bool jumpWhen, bool constant) =
    execute!(runFusedBranch, OperandKind.storage,
        constant ? OperandKind.immediate : OperandKind.storage,
        comparisonSymbols[comparison], kind, jumpWhen);

private const(Instruction)* runFusedBranch(string operation, CompareKind kind,
    bool jumpWhen, Decoded)(
    ref Decoded execution,
) {
    static if (is(typeof(execution.source) == size_t))
        const right = cast(const(ubyte)*) execution.source;
    else
        const right = execution.source;
    bool result;
    static if (kind == CompareKind.floating) {
        if (execution.width == double.sizeof)
            result = applyFloatComparison!operation(
                *cast(const double*) execution.destination,
                *cast(const double*) right);
        else if (execution.width == float.sizeof)
            result = applyFloatComparison!operation(
                *cast(const float*) execution.destination,
                *cast(const float*) right);
        else
            result = applyFloatComparison!operation(
                *cast(const real*) execution.destination,
                *cast(const real*) right);
    } else {
        static if (kind == CompareKind.signed)
            alias load = loadSigned;
        else
            alias load = loadUnsigned;
        const a = load(execution.destination, execution.width);
        const b = load(right, execution.width);
        result = mixin("a " ~ operation ~ " b");
    }
    if (result == jumpWhen)
        return cast(const(Instruction)*) execution.sourceWidth;
    return execution.next;
}

private enum fusedCount = EnumMembers!Comparison.length
    * EnumMembers!CompareKind.length * 2 * 2;

private size_t fusedIndex(
    in Comparison comparison, in CompareKind kind, in bool jumpWhen,
    in bool constant,
) nothrow @nogc {
    return ((comparison * EnumMembers!CompareKind.length + kind) * 2
        + jumpWhen) * 2 + constant;
}

// The comparison kind of the fused handler at `index`: `fusedIndex` inverted.
private CompareKind fusedKindOf(in size_t index) @safe pure nothrow @nogc {
    return cast(CompareKind) ((index / 4) % EnumMembers!CompareKind.length);
}

static foreach (comparison; EnumMembers!Comparison)
    static foreach (kind; EnumMembers!CompareKind)
        static assert(fusedKindOf(fusedIndex(comparison, kind, true, true))
            == kind);

private immutable Instruction.Handler[fusedCount] fusedHandlers = () {
    Instruction.Handler[fusedCount] handlers;
    static foreach (comparison; EnumMembers!Comparison)
        static foreach (kind; EnumMembers!CompareKind)
            static foreach (jumpWhen; [false, true])
                static foreach (constant; [false, true])
                    handlers[fusedIndex(comparison, kind, jumpWhen,
                        constant)] = &opFusedBranch!(comparison, kind,
                        jumpWhen, constant);
    return handlers;
}();
package Instruction.Handler fusedBranchHandler(
    in Comparison comparison, in CompareKind kind, in bool jumpWhen,
    in bool constant,
) nothrow @nogc {
    return fusedHandlers[fusedIndex(comparison, kind, jumpWhen, constant)];
}



// Register forms. A result that only the next instruction reads travels in
// the `r0` (integer) or `fp0` (double) argument of the handler chain instead
// of through its frame slot. The compiler picks these forms; see
// `registerForm`. An integer travels with its high bits unspecified: the
// reader applies its own width.
private ulong registerUnsigned(in ulong value, in size_t width) @safe {
    switch (width) {
        case 1: return cast(ubyte) value;
        case 2: return cast(ushort) value;
        case 4: return cast(uint) value;
        case 8: return value;
        default: internalFailure("no native layout for this integral width");
    }
    internalFailure();
    return 0;
}

private long registerSigned(in ulong value, in size_t width) @safe {
    switch (width) {
        case 1: return cast(byte) value;
        case 2: return cast(short) value;
        case 4: return cast(int) value;
        case 8: return cast(long) value;
        default: internalFailure("no native layout for this integral width");
    }
    internalFailure();
    return 0;
}

// The operand a register form takes from or leaves in a register is not
// decoded.
private enum registerKind(bool inRegister) = inRegister
    ? OperandKind.unused : OperandKind.storage;

private alias opInt3R(string operation, bool constant, bool fromRegister,
        bool toRegister) =
    executeRegister!(runInt3R, registerKind!toRegister,
        registerKind!fromRegister, 0, OperandKind.storage, operation, constant,
        fromRegister, toRegister);

private const(Instruction)* runInt3R(string operation, bool constant,
    bool fromRegister, bool toRegister, Decoded)(
    ref Decoded execution,
) {
    static if (fromRegister)
        const a = registerUnsigned(execution.inR0, execution.width);
    else
        const a = loadUnsigned(execution.source, execution.width);
    const b = loadUnsigned(rightOperand!constant(execution), execution.width);
    const result = cast(long) mixin("a " ~ operation ~ " b");
    static if (toRegister)
        execution.outR0 = result;
    else
        storeWidth(execution.destination, result, execution.width);
    return execution.next;
}

// Only `double`: a `float` or `real` result keeps its slot.
private alias opFloat3R(string operation, bool constant, bool fromRegister,
        bool toRegister) =
    executeRegister!(runFloat3R, registerKind!toRegister,
        registerKind!fromRegister, 0, OperandKind.storage, operation, constant,
        fromRegister, toRegister);

private const(Instruction)* runFloat3R(string operation, bool constant,
    bool fromRegister, bool toRegister, Decoded)(
    ref Decoded execution,
) {
    static if (fromRegister)
        const a = execution.inFp0;
    else
        const a = *cast(const double*) execution.source;
    const b = *cast(const double*) rightOperand!constant(execution);
    const result = applyFloatBinary!operation(a, b);
    static if (toRegister)
        execution.outFp0 = result;
    else
        *cast(double*) execution.destination = result;
    return execution.next;
}

// A fused compare-and-branch whose left operand is in the register.
private alias opFusedBranchR(Comparison comparison, CompareKind kind,
    bool jumpWhen, bool constant) =
    executeRegister!(runFusedBranchR, OperandKind.unused,
        constant ? OperandKind.immediate : OperandKind.storage, 0,
        OperandKind.storage, comparisonSymbols[comparison], kind, jumpWhen);

private const(Instruction)* runFusedBranchR(string operation, CompareKind kind,
    bool jumpWhen, Decoded)(
    ref Decoded execution,
) {
    static if (is(typeof(execution.source) == size_t))
        const right = cast(const(ubyte)*) execution.source;
    else
        const right = execution.source;
    bool result;
    static if (kind == CompareKind.floating)
        result = applyFloatComparison!operation(
            execution.inFp0, *cast(const double*) right);
    else static if (kind == CompareKind.signed) {
        const a = registerSigned(execution.inR0, execution.width);
        const b = loadSigned(right, execution.width);
        result = mixin("a " ~ operation ~ " b");
    } else {
        const a = registerUnsigned(execution.inR0, execution.width);
        const b = loadUnsigned(right, execution.width);
        result = mixin("a " ~ operation ~ " b");
    }
    if (result == jumpWhen)
        return cast(const(Instruction)*) execution.sourceWidth;
    return execution.next;
}

private immutable Instruction.Handler[fusedCount]
fusedRegisterHandlers = () {
    Instruction.Handler[fusedCount] handlers;
    static foreach (comparison; EnumMembers!Comparison)
        static foreach (kind; EnumMembers!CompareKind)
            static foreach (jumpWhen; [false, true])
                static foreach (constant; [false, true])
                    handlers[fusedIndex(comparison, kind, jumpWhen,
                        constant)] = &opFusedBranchR!(comparison, kind,
                        jumpWhen, constant);
    return handlers;
}();

package enum RegisterFamily {
    none,
    integer,
    floating,
}

private enum registerNames = [
    ["opAdd3", "opInt3R", "+", "integer"],
    ["opSubtract3", "opInt3R", "-", "integer"],
    ["opMultiply3", "opInt3R", "*", "integer"],
    ["opFloatAdd3", "opFloat3R", "+", "floating"],
    ["opFloatSubtract3", "opFloat3R", "-", "floating"],
    ["opFloatMultiply3", "opFloat3R", "*", "floating"],
    ["opFloatDivide3", "opFloat3R", "/", "floating"],
];

// The register family a three-address handler produces and consumes.
package RegisterFamily registerFamily(
    Instruction.Handler handler, in size_t width,
) {
    static foreach (triple; registerNames)
        static foreach (suffix; ["", "K"])
            if (handler is mixin("&" ~ triple[0] ~ suffix))
                return mixin("RegisterFamily." ~ triple[3])
                        == RegisterFamily.integer ? RegisterFamily.integer
                    : width == double.sizeof ? RegisterFamily.floating
                    : RegisterFamily.none;
    return RegisterFamily.none;
}

// The family of the left operand of a fused branch, or `none`.
package RegisterFamily fusedRegisterFamily(
    Instruction.Handler handler, in size_t width,
) {
    foreach (index, candidate; fusedHandlers)
        if (candidate is handler) {
            if (fusedKindOf(index) == CompareKind.floating)
                return width == double.sizeof
                    ? RegisterFamily.floating : RegisterFamily.none;
            return width == 1 || width == 2 || width == 4 || width == 8
                ? RegisterFamily.integer : RegisterFamily.none;
        }
    return RegisterFamily.none;
}

// The variant of a three-address handler that reads its left operand from the
// register, writes its result to it, or both; null when there is none.
package Instruction.Handler registerForm(
    Instruction.Handler handler, in bool fromRegister, in bool toRegister,
) nothrow @nogc {
    static foreach (triple; registerNames)
        static foreach (constant; [false, true])
            if (handler is mixin("&" ~ triple[0] ~ (constant ? "K" : "")))
                static foreach (from; [false, true])
                    static foreach (to; [false, true])
                        static if (from || to)
                            if (from == fromRegister && to == toRegister)
                                return mixin("&" ~ triple[1] ~ "!(\""
                                    ~ triple[2] ~ "\", " ~ constant.stringof
                                    ~ ", " ~ from.stringof ~ ", "
                                    ~ to.stringof ~ ")");
    return null;
}

// The variant of a fused branch that reads its left operand from the
// register, or null.
package Instruction.Handler fusedRegisterForm(Instruction.Handler handler) {
    foreach (index, candidate; fusedHandlers)
        if (candidate is handler)
            return fusedRegisterHandlers[index];
    return null;
}


// `-x` and `~x`: `destination` holds the one operand on entry and the
// answer on exit; `source` is unused. Neither depends on the operand's
// signedness - the same low bits result whichever way it was widened.
package alias opNegate =
    execute!(runNegate, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runNegate(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    storeWidth(place, cast(long) (-a), execution.width);
    return execution.next;
}

private T negateOf(T)(T value) @nogc nothrow pure {
    return -value;
}

private T sqrtOf(T)(T value) @nogc nothrow pure {
    import core.math: sqrt;
    return sqrt(value);
}

private T absOf(T)(T value) @nogc nothrow pure {
    import core.math: fabs;
    return fabs(value);
}

// `core.math.sqrt` and `core.math.fabs` run in place, like `opFloatNegate`.
package alias opFloatNegate = opFloatUnary!negateOf;
package alias opFloatSqrt = opFloatUnary!sqrtOf;
package alias opFloatAbs = opFloatUnary!absOf;

private alias opFloatUnary(alias function_) =
    execute!(runFloatUnary, OperandKind.storage, OperandKind.immediate, function_);

private const(Instruction)* runFloatUnary(alias function_, Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    if (execution.width == float.sizeof)
        *cast(float*) place = function_(*cast(float*) place);
    else if (execution.width == double.sizeof)
        *cast(double*) place = function_(*cast(double*) place);
    else {
        assert(execution.width == real.sizeof);
        *cast(real*) place = function_(*cast(real*) place);
    }
    return execution.next;
}

package alias opComplement =
    execute!(runComplement, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runComplement(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    storeWidth(place, cast(long) (~a), execution.width);
    return execution.next;
}

// `!x`: true when `x` is zero. `destination` holds the operand, at
// `execution.width`, on entry and the single-byte `bool` answer on exit.
package alias opLogicalNot =
    execute!(runLogicalNot, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runLogicalNot(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    *cast(ubyte*) place = (a == 0) ? 1 : 0;
    return execution.next;
}

// `cast(bool) x`: true when `x` is nonzero - dmd classifies `bool` as an
// integral type, so a plain narrowing copy of the operand's low byte would
// answer wrongly for an operand like `256`, whose low byte is zero.
package alias opCastToBool =
    execute!(runCastToBool, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runCastToBool(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const a = loadUnsigned(place, execution.width);
    *cast(ubyte*) place = (a != 0) ? 1 : 0;
    return execution.next;
}

// Widens the `execution.source`-byte operand already at `destination` to fill
// `execution.width` bytes there instead, copying the sign bit into the new high
// bits. This op is for `snakebite.backends.bytecode.compiler`'s own
// internal widening of an already-evaluated operand into a wider storage
// slot - `readScalar`/`evalOperandInto` - where there is no `CastExp` to
// drive `compileCast`. A source-level cast, narrowing included, reaches
// `compileCast`, which always emits the `opCastAs!(CastKind)` instance
// for its own kind instead, `narrow`/`widenSigned`/`widenUnsigned`
// included. Reinterpreting a same-width operand as a differently signed
// one changes no bits at all, so neither caller emits a copy for that.
package alias opCastWidenSigned =
    execute!(runCastWidenSigned, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runCastWidenSigned(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const value = loadSigned(place, execution.source);
    storeWidth(place, value, execution.width);
    return execution.next;
}

// As `opCastWidenSigned`, filling the new high bits with zero instead.
package alias opCastWidenUnsigned =
    execute!(runCastWidenUnsigned, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runCastWidenUnsigned(Decoded)(
    ref Decoded execution,
) {
    auto place = execution.destination;
    const value = loadUnsigned(place, execution.source);
    storeWidth(place, cast(long) value, execution.width);
    return execution.next;
}

// A cast whose `CastKind` is a pure transformation of its source's own
// bytes into its destination's - `snakebite.native.value.applyCastAs`
// carries out every one, with `kind` itself a template parameter, so
// `snakebite.backends.bytecode.compiler.compileCast`'s own `final
// switch` on `CastPlan.kind` picks one instance of this op per
// `CastKind`, at compile time, rather than one op that reads its
// `CastKind` back out of `execution.constants` on every execution. The
// two sizes every kind but `sarrayToSlice`/`reinterpretSlice` needs
// come from `width`/`sourceWidth` directly, the same fields
// `opCastWidenSigned` above already spends on the one size it needs;
// `sarrayToSlice` reads `width` as its element count instead, and
// `reinterpretSlice` reads both as its two element sizes. Only
// `integralToFloat`, `floatToIntegral`, `complexToIntegral`, and
// `integralToComplex` also need a signedness bit that neither field
// has room for on top of its own size - `castSizeWithSignedness` below
// packs that bit into the same field's own top bit, the way
// `indirectStorage` above already tells an address slot from a plain
// displacement, rather than spending an `execution.constants` entry
// on it. Only `classReference` and `zero` still reach
// for a `CastExp` opcode of their own.
package alias opCastAs(CastKind kind) =
    execute!(runCastAs, OperandKind.storage, OperandKind.storage, kind);

// Whether `opCastAs` has an instance for `kind`. No instruction does the first
// three, and the truth of a value has handlers of its own.
package enum hasCastHandler(CastKind kind) = kind != CastKind.copy
    && kind != CastKind.classReference && kind != CastKind.zero
    && kind != CastKind.truth;

private const(Instruction)* runCastAs(CastKind kind, Decoded)(
    ref Decoded execution,
) {
    import snakebite.native.value: applyCastAs, CastLayout;

    with (CastKind) {
    static if (kind == integralToFloat || kind == integralToComplex)
        applyCastAs!kind(
            CastLayout(
                kind, castSize(execution.sourceWidth), execution.width,
                castUnsigned(execution.sourceWidth),
            ),
            execution.source, execution.destination,
        );
    else static if (kind == floatToIntegral || kind == complexToIntegral)
        applyCastAs!kind(
            CastLayout(
                kind, execution.sourceWidth, castSize(execution.width),
                false, castUnsigned(execution.width),
            ),
            execution.source, execution.destination,
        );
    else static if (kind == reinterpretSlice)
        applyCastAs!kind(
            CastLayout(
                kind, 0, 0, false, false,
                execution.sourceWidth, execution.width,
            ),
            execution.source, execution.destination,
        );
    else static if (kind == sarrayToSlice)
        applyCastAs!kind(
            CastLayout(kind, 0, 0, false, false, 0, 0, execution.width),
            execution.source, execution.destination,
        );
    else static if (kind == sarrayToPointer || kind == sliceToPointer
            || kind == pointerToArray || kind == pointerToIntegral
            || kind == delegateToPointer)
        applyCastAs!kind(
            CastLayout(kind, 0, execution.width),
            execution.source, execution.destination,
        );
    else
        // complexToReal, complexToImaginary, complexWidth, realToComplex,
        // imaginaryToComplex, floatWidth, narrow, widenSigned,
        // widenUnsigned: `applyCastAs` needs nothing beyond the two
        // plain sizes.
        applyCastAs!kind(
            CastLayout(kind, execution.sourceWidth, execution.width),
            execution.source, execution.destination,
        );
    }
    return execution.next;
}

// The one bit `integralToFloat`/`floatToIntegral`/`complexToIntegral`/
// `integralToComplex` need beyond the size `width`/`sourceWidth` above
// already carry for every cast op: their source's or destination's own
// signedness. `size` here is always small - a source or destination
// byte count - so its own top bit is always free to hold that one
// extra bit instead, the same trick `indirectStorage` above already
// uses to tell an address slot from a plain displacement.
package size_t castSizeWithSignedness(
    in size_t size, in bool unsigned,
) @safe pure nothrow @nogc {
    assert(size < (1UL << 63));
    return unsigned ? (size | (1UL << 63)) : size;
}

package size_t castSize(in size_t packed) @safe pure nothrow @nogc {
    return packed & ~(1UL << 63);
}

package bool castUnsigned(in size_t packed) @safe pure nothrow @nogc {
    return (packed & (1UL << 63)) != 0;
}

// As `opCastAs`, but for `narrow`/`widenSigned`/`widenUnsigned`
// only, and with both sizes template parameters instead of `width`/
// `sourceWidth` - the same idea as `opCopyFixed!size` above for a
// fixed-width `opCopy`: every D integral width is one of `1`/`2`/`4`/
// `8`, known at compile time to whichever `compileCast` call site
// reaches one of these four kinds, so `applyCastAs!kind`'s two
// `storeIntegral`/`loadIntegral` calls see compile-time-constant sizes
// and fold their own `switch` away entirely, the same straight-line
// code `opCopyFixed!size` already gets for a plain copy.
// `snakebite.backends.bytecode.emitted.EmittedCode.emit`'s peephole is what
// actually picks this over `opCastAs!kind`, once it sees both sizes
// are one of those four.
package alias opCastFixedAs(CastKind kind, size_t destSize, size_t sourceSize) =
    execute!(
        runCastFixedAs, OperandKind.storage, OperandKind.storage,
        kind, destSize, sourceSize,
    );

private const(Instruction)* runCastFixedAs(
    CastKind kind, size_t destSize, size_t sourceSize, Decoded,
)(
    ref Decoded execution,
) {
    import snakebite.native.value: applyCastAs, CastLayout;

    applyCastAs!kind(
        CastLayout(kind, sourceSize, destSize),
        execution.source, execution.destination,
    );
    return execution.next;
}

package alias opFloatToBool =
    execute!(runFloatToBool, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runFloatToBool(Decoded)(
    ref Decoded execution,
) {
    floatingToBool(
        execution.destination,
        execution.source,
        execution.width,
    );
    return execution.next;
}

package alias opFloatWidthCast =
    execute!(runFloatWidthCast, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runFloatWidthCast(Decoded)(
    ref Decoded execution,
) {
    const value = loadFloating(execution.source, execution.sourceWidth);
    storeFloating(execution.destination, value, execution.width);
    return execution.next;
}


// Reads `execution.width` bytes from the address held at `execution.source` -
// a dynamic array's element, at an address the compiler computed from its
// pointer word and an index - and writes them to `execution.destination`.
public alias opLoadIndirect =
    execute!(runLoadIndirect, OperandKind.storage, OperandKind.storage);

package alias opLoadIndirectFixed(size_t width) =
    execute!(runLoadIndirect, OperandKind.storage, OperandKind.storage, width);

// These memory operations cannot throw a D exception or transfer control.
// Decode the copy after the load: its address slot can alias the load target.
package const(Instruction)* opLoadThenCopy(size_t loadWidth, size_t copyWidth,
    bool frameOnly = false)(
    const(Instruction)* pc,
    Activation* activation,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    static if (frameOnly) {
        alias load = executeWith!(runLoadIndirect, OperandKind.frame,
            OperandKind.frame, 0, OperandKind.storage, loadWidth);
    } else {
        alias load = opLoadIndirectFixed!loadWidth;
    }
    static if (chainedDispatch)
        // The chain reaches the copy by itself.
        return load(pc, activation, state, frame, r0, fp0);
    else {
        const next = load(pc, activation, state, frame, r0, fp0);
        return next.handler(next, activation, state, frame, r0, fp0);
    }
}

private const(Instruction)* runLoadIndirect(size_t width = 0, Decoded)(
    ref Decoded execution,
) {
    import core.stdc.string: memcpy;

    auto address = *cast(void**) (execution.source);
    static if (width)
        memcpy(execution.destination, address, width);
    else
        memcpy(execution.destination, address, execution.width);
    return execution.next;
}

package alias opLoadBitfield =
    execute!(runLoadBitfield, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runLoadBitfield(Decoded)(
    ref Decoded execution,
) {
    import snakebite.native.value: BitfieldAccess;

    auto address = *cast(void**) (execution.source);
    const metadata = execution.sourceWidth;
    const value = BitfieldAccess.decode(metadata).load(address);
    storeWidth(execution.destination, value,
        BitfieldAccess.resultWidth(metadata));
    return execution.next;
}


// Writes `execution.source` itself - not the bytes stored there, the
// address of that slot - to `execution.destination`, always `size_t.sizeof`
// bytes: the one place this VM turns a frame slot into a value a `ref`
// binding, a `~=`'s `ref` argument to druntime, or a `ref` return can carry
// around and dereference later through `opLoadIndirect`/`opStoreIndirect`.
// The handler does not read `sourceWidth`, which holds a `NamedStorage`.
package alias opFrameAddress =
    execute!(runFrameAddress, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runFrameAddress(Decoded)(
    ref Decoded execution,
) {
    *cast(void**) (execution.destination) = execution.source;
    return execution.next;
}

// What the address that `opFrameAddress` writes is of, for a run while the
// program compiles. dmd has a rule of its own for a variable that the program
// takes by its name (ADR 0024).
package(snakebite) enum AddressOf : ubyte {
    // A part of a variable, or other storage.
    place,
    // A field of a struct.
    field,
    // A full variable.
    variable,
    // As above, for a `struct`.
    aggregate,
    // As above, for a static array. `width` is its number of bytes.
    array,
    // A part of a struct, or a part of such a part.
    partOfStruct,
    // All of what a `ref` parameter refers to.
    reference,
    // All of what another address refers to.
    pointee,
    // The value that the function is called on: `this`.
    object,
    // The value that the function calls another one on, when that value is no
    // variable. The called function can take the address of it.
    receiver,
    // All of the frame, for a function in this one.
    wholeFrame,
}

// The frame slot of the index of `instruction`, or `size_t.max` when it is not
// an access to an element with a check of its index.
package size_t checkedIndexSlot(in Instruction instruction) @nogc nothrow {
    return checkedTable.find(instruction.handler) !is null
        ? cast(uint) instruction.width
        : size_t.max;
}

// Gives `instruction`, an access to an element with a check of its index, the
// index in the frame slot `slot`.
package void setCheckedIndexSlot(ref Instruction instruction, in size_t slot)
    @safe @nogc nothrow pure
{
    enum size_t slotBits = uint.max;
    instruction.width = (instruction.width & ~slotBits) | slot;
}

package AddressOf addressKindOf(in Instruction instruction)
    @safe @nogc nothrow pure
{
    return cast(AddressOf) instruction.sourceWidth;
}

// Reserves the `size_t` bytes held at `execution.source` and writes their
// address to `execution.destination`. The reservation lies above the
// running activation, so it goes when that activation returns - how long
// `alloca` memory lives.
package alias opAlloca =
    execute!(runAlloca, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runAlloca(Decoded)(
    ref Decoded execution,
) {
    import core.stdc.string: memmove;

    const size = *cast(const(size_t)*) (execution.source);
    *cast(void**) (execution.destination) =
        execution.frames.reserve(size, 16);
    // The call windows of this function lay out above the reserved bytes.
    // Move them above the new memory, with what they hold so far.
    const function_ = execution.activation.function_;
    if (function_.windowSlot != size_t.max) {
        auto slot = cast(ubyte**) execution.storage(function_.windowSlot);
        const alignment = function_.frameAlignment > uint(Activation.alignof)
            ? function_.frameAlignment : uint(Activation.alignof);
        auto moved = cast(ubyte*) ((cast(size_t) execution.frames.top
            + alignment - 1) & ~(size_t(alignment) - 1));
        execution.frames.commitTo(moved + function_.windowBytes);
        memmove(moved, *slot, function_.windowBytes);
        *slot = moved;
    }
    return execution.next;
}


// Zeroes `execution.width` bytes at `execution.destination`: a zero-init
// struct, a `null` of any shape, or a temporary. Widths 1, 4, 8 and 16 are
// stored directly; any other width calls `memset`.
package alias opZero =
    execute!(runZero, OperandKind.storage, OperandKind.immediate);

private const(Instruction)* runZero(Decoded)(
    ref Decoded execution,
) {
    import core.stdc.string: memset;

    auto destination = execution.destination;
    switch (execution.width) {
        case 1: *destination = 0; break;
        case 4: *cast(uint*) destination = 0; break;
        case 8: *cast(ulong*) destination = 0; break;
        case 16:
            (cast(ulong*) destination)[0] = 0;
            (cast(ulong*) destination)[1] = 0;
            break;
        default: memset(destination, 0, execution.width);
    }
    return execution.next;
}


// As `opLoadIndirect`, the other way: writes `execution.width` bytes from
// `execution.source` to the address held at `execution.destination`.
package alias opStoreIndirect =
    execute!(runStoreIndirect, OperandKind.storage, OperandKind.storage);

package alias opStoreIndirectFixed(size_t width) =
    execute!(runStoreIndirect, OperandKind.storage, OperandKind.storage, width);

private const(Instruction)* runStoreIndirect(size_t width = 0, Decoded)(
    ref Decoded execution,
) {
    import core.stdc.string: memcpy;

    auto address = *cast(void**) (execution.destination);
    static if (width)
        memcpy(address, execution.source, width);
    else
        memcpy(address, execution.source, execution.width);
    return execution.next;
}

package alias opStoreBitfield =
    execute!(runStoreBitfield, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runStoreBitfield(Decoded)(
    ref Decoded execution,
) {
    import snakebite.native.value: BitfieldAccess;

    auto address = *cast(void**) (execution.destination);
    BitfieldAccess.decode(execution.sourceWidth).store(
        address, loadUnsigned(execution.source, execution.width));
    return execution.next;
}


// `dest[] = src[]`, `{length, pointer}` pairs at `execution.destination`
// and `execution.source`, with `execution.width` the element size baked in at
// compile time (both sides share one element size - the compiler checked
// that before emitting this). It copies `dest.length` elements and checks
// nothing: the compiler has already decided the length and overlap checks
// (`opSlicesConform`), or the flags have none.
package alias opSliceCopy =
    execute!(runSliceCopy, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runSliceCopy(Decoded)(
    ref Decoded execution,
) {
    import snakebite.native.value: copyUnchecked;

    copyUnchecked(
        *cast(void[]*) execution.destination,
        *cast(void[]*) execution.source,
        execution.width);

    return execution.next;
}


// Whether `dest[] = src[]` passes dmd's length and overlap check, as one
// byte that replaces the `{length, pointer}` pair at `execution.destination`
// (a scratch copy: a binary opcode overwrites its left operand).
package alias opSlicesConform =
    execute!(runSlicesConform, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runSlicesConform(Decoded)(
    ref Decoded execution,
) {
    import snakebite.native.value: slicesConform;

    auto dest = execution.destination;
    *cast(ubyte*) dest = slicesConform(
        *cast(void[]*) dest, *cast(void[]*) execution.source,
        execution.width);

    return execution.next;
}


// `p[a .. b] = v;`/`a[] = v;` for a dynamic-length target and a scalar
// right side (`v` is a single element, not an array): the run-time
// counterpart to `compileSliceAssign`'s own compile-time-unrolled fill
// loop for a static array, whose element count is not known until the
// program runs here. `v`'s bytes (`execution.width` wide, at
// `execution.source`) are copied into every element of the `{length,
// pointer}`
// pair at `execution.destination`.
package alias opSliceFill =
    execute!(runSliceFill, OperandKind.storage, OperandKind.storage);

private const(Instruction)* runSliceFill(Decoded)(
    ref Decoded execution,
) {
    import core.stdc.string: memcpy;
    import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;

    auto dest = execution.destination;
    auto value = execution.source;
    const length = *cast(const(size_t)*) (dest + arrayLengthOffset);
    auto destPtr = *cast(ubyte**) (dest + arrayPointerOffset);
    foreach (_; 0 .. length) {
        memcpy(destPtr, value, execution.width);
        destPtr += execution.width;
    }

    return execution.next;
}


// What the operand fields of an instruction hold, decided by its handler. A
// field that is neither names a frame offset, a width, an index into a table
// of the function, or a plain number.
package enum Role : ubyte {
    other,
    // A process address: the compiler records it, and the loader of a stored
    // image fixes it.
    address,
    // The address of an instruction of the same function. The compiler
    // handles it as an index until the function is complete.
    instruction,
}

// What the loader of a stored image needs from the facts of a handler.
package struct Roles {
    package Role destination;
    package Role source;
    package Role sourceWidth;
    // The low 32 bits of `width` hold the frame offset of an index.
    package bool widthHoldsIndexSlot;
}

// Everything that a pass of the compiler or the loader asks about what a
// handler does. An operation states its facts one time, in `factsOfOperation`;
// a specialised, counted, register or fused form of the operation does not
// state them again. `Facts.init` claims nothing.
package struct Facts {
    // What one operand field holds.
    enum Word : ubyte {
        // The field holds nothing that matters.
        unused,
        // A frame offset, or an indirect operand.
        storage,
        // An index into the constants of the function.
        constant,
        // An index into the call sites of the function.
        callSite,
        // The frame offset where a call puts its result, or `discardResult`.
        result,
        // A process address.
        address,
        // An instruction of the same function.
        instruction,
    }

    // How much the passes know about the handler. Each level also knows what
    // the levels before it know.
    enum Known : ubyte {
        // Only the loader reads the words, for the roles of the handler.
        roles,
        // The analysis of frame addresses knows what the handler exposes.
        exposure,
        // A pass can copy the instruction into another function and move
        // each field.
        words,
        // Each storage operand names one object of at most `width` bytes. The
        // operand analyses of copy forwarding rely on it.
        operands,
    }

    // How a handler treats its `destination`.
    enum Use : ubyte {
        // Not known well enough to change a field.
        opaque,
        // Reads its operands, then writes `destination` alone and reads
        // nothing from it.
        pureWriter,
        // Reads `destination` and writes it with a result of the same width.
        inPlace,
        // Writes none of its storage operands.
        reader,
    }

    // Which frame address the handler makes visible to code outside the
    // instruction.
    enum Exposed : ubyte {
        nothing,
        // The address of the slot in `source`.
        source,
        // The address of the slot in `destination`.
        destination,
        // The handler runs the original function on the copy of its frame.
        wholeFrame,
    }

    Known known;
    Word destination;
    Word source;
    // The `sourceWidth` field.
    Word right;
    Use use;
    // The bytes that the handler touches through `destination` or `source`
    // whatever the width of the instruction, or 0.
    ubyte destinationExtent;
    ubyte sourceExtent;
    // The width of a copy, or 0.
    ubyte copyWidth;
    // The low 32 bits of `width` hold the frame offset of an index.
    bool widthHoldsIndexSlot;
    // Writes an element address: `width` is an element size.
    bool indexesElement;
    Exposed exposed;
    // Stores through an address that an operand holds.
    bool writesThroughPointer;
    // Does not write the slot that `destination` names.
    bool leavesDestination;
    // A call that counts for the JIT.
    bool isCall;
    // A return that follows the instruction can run in the same handler.
    bool fusesReturn;

    // The address of `source` is what the handler uses, not its value.
    package bool takesAddress() @safe @nogc nothrow pure const {
        return exposed == Exposed.source || indexesElement;
    }

    package bool isWriter() @safe @nogc nothrow pure const {
        return use == Use.pureWriter || use == Use.inPlace;
    }

    // Whether the instruction writes the slot that `destination` names.
    package bool hasStorageDestination(in size_t operand)
        @safe @nogc nothrow pure const
    {
        return destination == Word.storage
            || (destination == Word.result && operand != discardResult);
    }

    // The fields from which the handler only reads a value, as a bit mask of
    // `1 << Field`.
    package uint readOnlyFields() @safe @nogc nothrow pure const {
        if (use == Use.opaque || takesAddress)
            return 0;
        uint mask;
        foreach (field; EnumMembers!Field) {
            const readsOnly = !(field == Field.destination && isWriter);
            if (namesStorage(field) && readsOnly)
                mask |= 1 << cast(int) field;
        }
        return mask;
    }

    // A handler whose operands no pass knows may name storage in every field.
    package bool namesStorage(in Field field) @safe @nogc nothrow pure const {
        if (known < Known.operands)
            return true;
        final switch (field) {
            case Field.destination: return destination == Word.storage;
            case Field.source: return source == Word.storage;
            case Field.right: return right == Word.storage;
        }
    }

    package Roles roles() @safe @nogc nothrow pure const {
        static Role roleOf(in Word word) {
            final switch (word) with (Word) {
                case address: return Role.address;
                case instruction: return Role.instruction;
                case unused, storage, constant, callSite, result:
                    return Role.other;
            }
        }
        return Roles(roleOf(destination), roleOf(source), roleOf(right),
            widthHoldsIndexSlot);
    }
}

// Whether `symbol` is one of `Symbols`.
private enum isOneOf(alias symbol, Symbols...) =
    staticIndexOf!(symbol, Symbols) >= 0;

// The facts of an operation and its template parameters. An operation that
// `specialise` or the module constructor meets and that is not here stops
// the build, so a new operation has to say what its fields hold and what it
// does.
private template factsOfOperation(alias operation, OperandKind sourceKind,
    Parameters...)
{
    alias Known = Facts.Known;
    alias Word = Facts.Word;
    alias Use = Facts.Use;
    alias Exposed = Facts.Exposed;
    enum S = Word.storage;
    enum N = Word.unused;

    static if (__traits(isSame, operation, runStaticLoad))
        enum factsOfOperation = Facts(Known.operands, S, Word.address,
            use: Use.pureWriter);
    else static if (__traits(isSame, operation, runStaticAddress))
        enum factsOfOperation = Facts(Known.exposure, S, Word.address);
    else static if (isOneOf!(operation, runTlsLoad, runTlsAddress))
        enum factsOfOperation = Facts(Known.roles, S, Word.address);
    else static if (__traits(isSame, operation, runStaticStore))
        enum factsOfOperation = Facts(Known.exposure, Word.address, S);
    else static if (__traits(isSame, operation, runTlsStore))
        enum factsOfOperation = Facts(Known.roles, Word.address, S);
    else static if (__traits(isSame, operation, runCopyFixed)) {
        // The second parameter is `staticSource`: the source is an address.
        static if (Parameters[1])
            enum factsOfOperation = Facts(Known.roles, S, Word.address,
                fusesReturn: true);
        else
            enum factsOfOperation = Facts(Known.operands, S, S,
                use: Use.pureWriter, copyWidth: Parameters[0],
                fusesReturn: true);
    }
    else static if (isOneOf!(operation, runFusedBranch, runFusedBranchR)) {
        // With a constant, `source` is the address of a pool constant.
        enum source = sourceKind == OperandKind.immediate ? Word.address : S;
        enum factsOfOperation = Facts(Known.operands, S, source,
            Word.instruction, use: Use.reader, leavesDestination: true);
    }
    else static if (isOneOf!(operation, runBranchFalse, runBranchTrue))
        enum factsOfOperation = Facts(Known.operands, S, Word.instruction,
            use: Use.reader, leavesDestination: true);
    else static if (__traits(isSame, operation, runJump))
        enum factsOfOperation = Facts(Known.operands, Word.instruction, N,
            leavesDestination: true);
    else static if (isOneOf!(operation, runInt3, runShift3, runDivide3,
            runFloat3, runCompare3, runFloatCompare3))
    {
        // The last parameter is `constant`: the right operand is the address
        // of a pool constant.
        enum right = Parameters[$ - 1] ? Word.address : S;
        // A comparison writes one byte whatever its operand width.
        enum ubyte written =
            isOneOf!(operation, runCompare3, runFloatCompare3) ? 1 : 0;
        enum factsOfOperation = Facts(Known.operands, S, S, right,
            use: Use.pureWriter, destinationExtent: written);
    }
    else static if (isOneOf!(operation, runInt3R, runFloat3R))
        // The second parameter is `constant`. An operand that travels in a
        // register holds nothing.
        enum factsOfOperation = Facts(Known.roles, S, S,
            Parameters[1] ? Word.address : N);
    else static if (isOneOf!(operation, runAdd, runSubtract, runMultiply,
            runBitAnd, runBitOr, runBitXor, runShiftLeft, runShiftRightLogical,
            runShiftRightArithmetic))
        enum factsOfOperation = Facts(Known.operands, S, S, use: Use.inPlace);
    else static if (isOneOf!(operation, runLessThanSigned, runLessThanUnsigned,
            runLessOrEqualSigned, runLessOrEqualUnsigned, runGreaterThanSigned,
            runGreaterThanUnsigned, runGreaterOrEqualSigned,
            runGreaterOrEqualUnsigned, runEqual, runNotEqual))
        enum factsOfOperation = Facts(Known.operands, S, S);
    else static if (__traits(isSame, operation, runCopy))
        enum factsOfOperation = Facts(Known.operands, S, S, fusesReturn: true);
    else static if (__traits(isSame, operation, runFrameAddress))
        enum factsOfOperation = Facts(Known.operands, S, S,
            use: Use.pureWriter, destinationExtent: size_t.sizeof,
            exposed: Exposed.source, fusesReturn: true);
    else static if (__traits(isSame, operation, runLoadIndirect)) {
        // A fixed-width load reads one pointer through `source`.
        enum ubyte read = Parameters.length == 0 ? 0 : size_t.sizeof;
        enum factsOfOperation = Facts(Known.operands, S, S,
            use: read == 0 ? Use.opaque : Use.pureWriter, sourceExtent: read,
            fusesReturn: true);
    }
    else static if (__traits(isSame, operation, runStoreIndirect)) {
        // A fixed-width store reads one pointer from `destination`.
        enum ubyte read = Parameters.length == 0 ? 0 : size_t.sizeof;
        enum factsOfOperation = Facts(Known.operands, S, S,
            use: read == 0 ? Use.opaque : Use.reader, destinationExtent: read,
            writesThroughPointer: true, leavesDestination: true);
    }
    else static if (__traits(isSame, operation, runIndex)) {
        // The address of an element of a static array is an address in the
        // frame. The one of a slice or a pointer is not.
        enum exposed = Parameters[0] == IndexBase.staticArray
            ? Exposed.source : Exposed.nothing;
        enum factsOfOperation = Facts(Known.operands, S, S, S,
            use: Use.pureWriter, destinationExtent: size_t.sizeof,
            indexesElement: true, exposed: exposed);
    }
    else static if (isOneOf!(operation, runArrayEqual, runStaticArrayEqual))
        // The left array is read from `destination`, which then takes the
        // result; `width` is an element size.
        enum factsOfOperation = Facts(Known.words, S, S);
    else static if (__traits(isSame, operation, runConstant))
        enum factsOfOperation = Facts(Known.operands, S, Word.constant,
            use: Use.pureWriter, fusesReturn: true);
    else static if (__traits(isSame, operation, runZero))
        enum factsOfOperation = Facts(Known.operands, S, N,
            use: Use.pureWriter);
    else static if (isOneOf!(operation, runNegate, runComplement,
            runLogicalNot, runCastToBool))
        enum factsOfOperation = Facts(Known.operands, S, N, use: Use.inPlace);
    else static if (isOneOf!(operation, runCastWidenSigned,
            runCastWidenUnsigned))
        enum factsOfOperation = Facts(Known.operands, S, N);
    else static if (__traits(isSame, operation, runCastFixedAs)) {
        enum kind = Parameters[0];
        enum destinationSize = Parameters[1];
        enum sourceSize = Parameters[2];
        static if ((kind == CastKind.narrow || kind == CastKind.widenSigned
                || kind == CastKind.widenUnsigned)
                && integralWidths.canFind(destinationSize)
                && integralWidths.canFind(sourceSize))
            enum factsOfOperation = Facts(Known.operands, S, S,
                use: Use.pureWriter, destinationExtent: destinationSize,
                sourceExtent: sourceSize);
        else
            enum factsOfOperation = Facts(Known.roles, S, S);
    }
    else static if (__traits(isSame, operation, runCastAs)) {
        enum known = Parameters[0] == CastKind.sliceToPointer
            ? Known.words : Known.roles;
        enum factsOfOperation = Facts(known, S, S);
    }
    else static if (isOneOf!(operation, runDivideSigned, runDivideUnsigned,
            runModuloSigned, runModuloUnsigned, runSigned32))
        enum factsOfOperation = Facts(Known.words, S, S);
    else static if (__traits(isSame, operation, runFloatBinary)) {
        // Modulo does not run in place.
        enum use = Parameters[0] == "%" ? Use.opaque : Use.inPlace;
        enum factsOfOperation = Facts(Known.exposure, S, S, use: use);
    }
    else static if (__traits(isSame, operation, runFloatUnary)) {
        enum use = __traits(isSame, Parameters[0], negateOf)
            ? Use.inPlace : Use.opaque;
        enum factsOfOperation = Facts(Known.exposure, S, N, use: use);
    }
    else static if (__traits(isSame, operation, runCall))
        enum factsOfOperation = Facts(Known.words, Word.result, Word.callSite);
    else static if (__traits(isSame, operation, runColdThrow))
        enum factsOfOperation = Facts(Known.words, S, Word.callSite,
            exposed: Exposed.wholeFrame, leavesDestination: true);
    else static if (__traits(isSame, operation, runTemporaryRegister))
        enum factsOfOperation = Facts(Known.exposure, S, S,
            exposed: Exposed.destination);
    else static if (__traits(isSame, operation, runTemporaryArmAddress))
        enum factsOfOperation = Facts(Known.exposure, S, S,
            exposed: Exposed.source);
    else static if (isOneOf!(operation, runAlloca, runAssert,
            runTemporaryBegin, runTemporarySuspend, runTemporaryArm,
            runFloatComparison, runFloatToBool, runFloatWidthCast,
            runLoadBitfield, runStoreBitfield))
        // No pass changes them, and they expose no frame address.
        enum factsOfOperation = Facts(Known.exposure);
    else static if (isOneOf!(operation, runComplex, runComplexNegate,
            runRangeEndPass, runSliceCopy, runSlicesConform, runSliceFill))
        // No pass changes them. The analysis of frame addresses does not
        // know what they expose.
        enum factsOfOperation = Facts.init;
    else
        static assert(false, "no facts for " ~ __traits(identifier, operation));
}

// The facts of a handler that is an instance of an `execute` template: those
// of its operation.
private template factsOfExecuted(alias handler) {
    alias Arguments = TemplateArgsOf!handler;
    static if (isOneOf!(TemplateOf!handler, executeWith, executeRegister))
        enum factsOfExecuted = factsOfOperation!(Arguments[0],
            Arguments[2], Arguments[5 .. $]);
    else static if (isOneOf!(TemplateOf!handler, executeOnce, executeCall))
        enum factsOfExecuted = factsOfOperation!(Arguments[0],
            Arguments[2], Arguments[3 .. $]);
    else
        static assert(false, "not an instance of an execute template");
}

private enum isExecuted(alias handler) = __traits(compiles, TemplateOf!handler)
    && isOneOf!(TemplateOf!handler, executeWith, executeRegister, executeOnce,
        executeCall);

// The facts of a handler that is not an instance of an `execute` template.
private template factsOfFunction(alias handler) {
    alias Known = Facts.Known;
    alias Word = Facts.Word;
    enum S = Word.storage;
    enum N = Word.unused;

    static if (isOneOf!(handler, opCall, opCallWindowFrame,
            opCallWindowIndirect))
        enum factsOfFunction = Facts(Known.words, Word.result, Word.callSite,
            isCall: true);
    else static if (__traits(isSame, handler, opCallWindowDiscard))
        enum factsOfFunction = Facts(Known.words, N, Word.callSite,
            isCall: true);
    else static if (__traits(isSame, handler, opCallIndirectWindowFrame))
        enum factsOfFunction = Facts(Known.words, S, Word.callSite,
            isCall: true);
    else static if (isOneOf!(handler, opCallIndirectWindowIndirect,
            opCallIndirectWindowDiscard))
        enum factsOfFunction = Facts(Known.exposure, Word.result,
            Word.callSite, isCall: true);
    else static if (__traits(isSame, handler, opReturn))
        enum factsOfFunction = Facts(Known.operands, N, S,
            use: Facts.Use.reader, leavesDestination: true);
    else static if (__traits(isSame, handler, opReturnVoid))
        enum factsOfFunction = Facts(Known.operands, N, N,
            leavesDestination: true);
    else static if (__traits(isSame, handler, opThrow))
        enum factsOfFunction = Facts(Known.operands, S, N,
            leavesDestination: true);
    else static if (__traits(isSame, handler, opTemporaryEnd))
        enum factsOfFunction = Facts(Known.exposure);
    else static if (__traits(isSame, handler, opRangeEnd))
        enum factsOfFunction = Facts.init;
    else static if (__traits(isSame, handler, opValueEnd))
        enum factsOfFunction = Facts(Known.operands, S, N,
            leavesDestination: true);
    else
        static assert(false, "no facts for " ~ __traits(identifier, handler));
}

// The fields of `handler`, which has the facts `facts`, that name storage, as
// a bit mask of `1 << Field`. The operand kinds of an `execute` template say it
// exactly.
private ubyte storageFields(alias handler)(in Facts facts) {
    static bool isStorage(in OperandKind kind) {
        return kind == OperandKind.storage || kind == OperandKind.result;
    }
    static bool isStorageWord(in Facts.Word word) {
        return word == Facts.Word.storage || word == Facts.Word.result;
    }
    static if (isExecuted!handler) {
        alias Arguments = TemplateArgsOf!handler;
        enum destinationKind = 1;
        enum sourceKind = 2;
        const destination = isStorage(Arguments[destinationKind]);
        const source = isStorage(Arguments[sourceKind]);
    } else {
        const destination = isStorageWord(facts.destination);
        const source = isStorageWord(facts.source);
    }
    return maskOf(destination, source, isStorageWord(facts.right));
}

// A bit mask of `1 << Field`.
private ubyte maskOf(in bool destination, in bool source, in bool right)
    @safe @nogc nothrow pure
{
    return cast(ubyte) (destination << Field.destination
        | source << Field.source
        | right << Field.right);
}

// The names that stand for a handler of the VM: `op`, then a capital letter.
private enum isHandlerName(string name) = name.length > 2
    && name[0 .. 2] == "op" && name[2] >= 'A' && name[2] <= 'Z'
    && __traits(compiles, &__traits(getMember,
        snakebite.backends.bytecode.vm, name));

// A function that only other handlers call, so that no instruction holds it.
// An alias to a template instance takes the visibility of the template, so
// only a plain function can tell.
private enum isInternalFunction(alias handler) =
    !__traits(compiles, TemplateArgsOf!handler)
    && __traits(getVisibility, handler) == "private";

// The facts of one instance of `opCheckedIndex`. A check has no value
// operand, and a constant value is the address of a pool constant.
private Facts factsOfChecked(in CheckedInstance instance)
    @safe @nogc nothrow pure
{
    alias Word = Facts.Word;
    const value = instance.access == CheckedAccess.check
        ? Word.unused
        : Word.storage;
    const destination = instance.constantValue ? Word.address : value;
    const right = instance.access == CheckedAccess.storeUnchecked
        ? Word.unused
        : Word.instruction;
    // `auto`: the access sets more facts below.
    auto facts = Facts(Facts.Known.words, destination, Word.storage, right,
        widthHoldsIndexSlot: true);
    final switch (instance.access) with (CheckedAccess) {
        case load:
            break;
        case check:
            facts.leavesDestination = true;
            break;
        case store, storeUnchecked:
            facts.writesThroughPointer = true;
            facts.leavesDestination = true;
            break;
    }
    return facts;
}

private struct RoleEntry {
    Instruction.Handler handler;
    Roles roles;
}

private enum maxRoles = 4096;

private alias RoleTable = HandlerTable!(RoleEntry, maxRoles);

private immutable RoleTable roleTable;

// Whether the table holds the handler's roles, and what they are. A handler
// that is not in the table holds no address and no instruction address.
package bool rolesOf(in Instruction.Handler handler, out Roles roles) @nogc nothrow {
    const entry = roleTable.find(handler);
    if (entry is null)
        return false;
    roles = entry.roles;
    return true;
}

// Turns every index that a complete `Function` holds for one of its own
// instructions into the instruction's address: the target of each branch
// (`Function.targetWords`) and the cleanup range of each call site, and
// checks the four places of each exception handler and the place of each
// counting site. Returns null, or why an index is out of range. A cleanup may
// branch to its exclusive end, which can be one past the last instruction:
// the VM stops at that address before it reads an instruction. The function
// must not move or grow its instructions after this call.
package string bindInstructionReferences(ref Function function_) {
    import std.conv: text;

    auto instructions = function_.instructions;
    const(Instruction)* addressOf(in size_t index) {
        return instructions.ptr + index;
    }
    bool isCleanupEndBranch(in size_t index, in size_t target) {
        foreach (handler; function_.exceptionHandlers)
            if (handler.cleanupEndIndex == target
                    && index >= handler.handlerIndex && index < target)
                return true;

        return false;
    }

    foreach (record; function_.targetWords) {
        auto target = targetWordAt(instructions, record);
        if (target is null)
            return "a branch target record names no instruction operand";

        if (!(*target < instructions.length
                || (*target == instructions.length
                    && isCleanupEndBranch(record.instruction, *target))))
            return text("branch target ", *target, " is out of range");

        *target = cast(size_t) addressOf(*target);
    }

    foreach (site; function_.countingSites)
        if (site.instruction >= instructions.length)
            return "a counting record names no instruction";

    foreach (handler; function_.exceptionHandlers) {
        if (!(handler.handlerIndex < instructions.length
                || handler.cleanupEndIndex != size_t.max))
            return "a catch handler is followed by the code after the "
                ~ "statement, or by the function's closing instruction";

    }

    foreach (ref site; function_.callSites)
        if (site.cleanupStartIndex != size_t.max) {
            site.cleanupStart = cast(void*) addressOf(site.cleanupStartIndex);
            site.cleanupEnd = cast(void*) addressOf(site.cleanupEndIndex);
        }

    return null;
}

// Code of the host executable (a handler, a builtin wrapper, the action of a
// halt) as the compiler writes it and a file holds it: the distance from
// `opReturnVoid`. The distance means something only to the build that made it.
package ptrdiff_t hostCodeOffset(in size_t address) {
    return cast(ptrdiff_t) address - cast(ptrdiff_t) &opReturnVoid;
}

package size_t hostCodeAt(in ptrdiff_t offset) {
    return cast(size_t) (cast(ptrdiff_t) &opReturnVoid + offset);
}

// Each word of `function_` that holds code of the host executable: each field
// that says `@hostCode`, in each record of each array of `function_`. This is
// the same classification that the file reads (`transferClassified`), so a new
// `@hostCode` field joins the walk with no other edit. An entry or an action
// that is absent is null in both forms, and the visit does not get it. The
// test for null is right for a distance too, because no entry and no halt
// action is `opReturnVoid`, so no distance of one is zero.
private void eachHostCodeWord(alias visit)(ref Function function_) {
    import snakebite.backends.bytecode.relocation:
        classificationOf, HostCode, isClassified;
    import std.range.primitives: ElementType;
    import std.traits: FieldNameTuple, isDynamicArray, Unqual;

    static foreach (index, name; FieldNameTuple!Function) {{
        alias Records = typeof(Function.tupleof[index]);
        static if (isDynamicArray!Records) {
            alias Record = Unqual!(ElementType!Records);
            static if (isClassified!Record) {
                foreach (ref record; function_.tupleof[index]) {
                    static foreach (field, fieldName; FieldNameTuple!Record)
                        static if (is(typeof(classificationOf!(Record, field)) == HostCode)) {
                            // A handler is never absent, and it can be
                            // `opReturnVoid`, whose distance is zero.
                            static if (is(typeof(record.tupleof[field])
                                    == Instruction.Handler))
                                visit(*cast(size_t*) &record.tupleof[field]);
                            else if (record.tupleof[field] !is null)
                                visit(*cast(size_t*) &record.tupleof[field]);
                        }
                }
            }
        }
    }}
}

// Writes each word of host code of a function that the compiler has built as
// its distance (`hostCodeOffset`): the form that a file holds and that
// `bindHostCode` binds.
package void writeHostCodeDistances(ref Function function_) {
    eachHostCodeWord!((ref size_t word) {
        word = cast(size_t) hostCodeOffset(word);
    })(function_);
}

// Makes each distance of host code in `function_` an address: one add for
// each word.
package void bindHostCode(ref Function function_) {
    const base = cast(size_t) &opReturnVoid;
    eachHostCodeWord!((ref size_t word) {
        word += base;
    })(function_);
}

// The word of `instructions` that `record` names, or null when it names no
// operand of an instruction.
package size_t* targetWordAt(Instruction[] instructions, in TargetWord record) {
    enum words = Instruction.sizeof / size_t.sizeof;
    if (record.instruction >= instructions.length
            || record.word == 0 || record.word >= words)
        return null;
    return cast(size_t*) &instructions[record.instruction] + record.word;
}

// Writes the local records of `function_` from its final instructions: a
// `TargetWord` for each branch target (`branchTargetField`), and a
// `CountingSite` for each instruction that counts for the JIT, with its
// counting handler. The records do not depend on the JIT setting.
package void recordLocalReferences(ref Function function_) {
    TargetWord[] targets;
    CountingSite[] counting;
    recordLocalReferences(function_.instructions, targets, counting);
    function_.targetWords = targets;
    function_.countingSites = counting;
}

// As above, for `instructions`. `Targets` and `Counting` have `~=`.
package void recordLocalReferences(Targets, Counting)(
    Instruction[] instructions,
    ref Targets targets,
    ref Counting counting,
) {
    checkRecordsCanName(instructions);
    foreach (index, ref instruction; instructions) {
        const target = recordTarget(instruction, index, targets);
        static if (jitSupported) {
            const counts = target is null
                ? isCountedCall(instruction.handler)
                : *target <= index;
            // A handler with no twin stays: that instruction does not count.
            if (counts) {
                const counted =
                    _countingTwins.countedOf.find(instruction.handler);
                if (counted !is null)
                    counting ~= CountingSite(cast(uint) index,
                        cast(Instruction.Handler) counted.twin);
            }
        }
    }
}

// As above, for instructions that never count for the JIT.
package void recordTargets(Targets)(
    Instruction[] instructions,
    ref Targets targets,
) {
    checkRecordsCanName(instructions);
    foreach (index, ref instruction; instructions)
        recordTarget(instruction, index, targets);
}

private void checkRecordsCanName(in Instruction[] instructions)
    @safe @nogc nothrow pure
{
    if (instructions.length > uint.max)
        internalFailure("a function has more instructions than a record can name");
}

// Writes the record of `instruction`, which has the place `index`, when it is a
// branch. Returns the field of the target, or null.
private const(size_t)* recordTarget(Targets)(
    ref Instruction instruction,
    in size_t index,
    ref Targets targets,
) {
    // Each instruction of each function comes here.
    pragma(inline, true);

    const target = branchTargetField(instruction);
    if (target !is null)
        targets ~= TargetWord(cast(uint) index,
            cast(uint) (target - cast(size_t*) &instruction));
    return target;
}

// The field of `instruction` that holds the instruction of the same function
// where control continues, or null.
package size_t* branchTargetField(ref Instruction instruction) @nogc nothrow {
    Roles roles;
    if (!rolesOf(instruction.handler, roles))
        return null;
    if (roles.destination == Role.instruction)
        return &instruction.destination;
    if (roles.source == Role.instruction)
        return &instruction.source;
    if (roles.sourceWidth == Role.instruction)
        return &instruction.sourceWidth;
    return null;
}

// The specialised handlers whose roles the table does not hold. A handler
// that holds an address or an instruction address has an entry for each
// instance that a specialisation makes of it, so that the roles stay known
// after `specialiseHandlers` swaps the handler.
version (unittest)
public size_t specialisedHandlersWithoutRoles() {
    size_t missing;
    foreach (ref entry; specialisationTable.byEntry) {
        if (entry.facts.roles == Roles.init)
            continue;
        foreach (frame; entry.handlers)
            foreach (handler; frame)
                if (!hasRoles(handler, entry.facts.roles))
                    ++missing;
        if (entry.masked !is null)
            foreach (frame; *entry.masked)
                foreach (handler; frame)
                    if (!hasRoles(handler, entry.facts.roles))
                        ++missing;
    }
    return missing;
}

version (unittest)
private bool hasRoles(in Instruction.Handler handler, in Roles expected) {
    Roles roles;
    return handler is null
        || (rolesOf(handler, roles) && roles == expected);
}

// The register form of a handler is a different handler that replaces the
// original after the compiler recorded the original's addresses, so it has to
// hold the same roles. Counts the register forms whose roles differ.
version (unittest)
public size_t registerFormsWithChangedRoles() {
    size_t changed;
    void compare(Instruction.Handler original, Instruction.Handler form) {
        // A handler that is not in the table has `Roles.init`.
        Roles before;
        Roles after;
        rolesOf(original, before);
        rolesOf(form, after);
        if (before != after)
            ++changed;
    }
    static foreach (triple; registerNames)
        static foreach (constant; [false, true])
            static foreach (from; [false, true])
                static foreach (to; [false, true])
                    static if (from || to)
                        compare(mixin("&" ~ triple[0] ~ (constant ? "K" : "")),
                            registerForm(mixin("&" ~ triple[0]
                                ~ (constant ? "K" : "")), from, to));
    foreach (index, original; fusedHandlers)
        compare(original, fusedRegisterForm(original));
    return changed;
}


// Handler specialisation. The compiler emits general handlers; once a
// function is complete, `specialiseHandlers` swaps each for the instance that
// decodes frame operands without testing the indirect bit and/or has its
// operand width fixed at compile time. Both are decided by the instruction
// alone, so behaviour does not change.
private enum widthSlots = 5;
private enum integralWidths = [1UL, 2, 4, 8];
private enum floatingWidths = [4UL, 8];
private enum noWidths = cast(ulong[]) [];

// Slot 0 is the instance that reads the width from the instruction.
private size_t widthSlot(in size_t width) @safe pure nothrow @nogc {
    switch (width) {
        case 1: return 1;
        case 2: return 2;
        case 4: return 3;
        case 8: return 4;
        default: return 0;
    }
}

// The operations whose instances exist for each mix of frame and indirect
// storage operands, so that none of them tests the indirect bit.
private alias kindOperations = AliasSeq!(
    runCopyFixed, runIndex, runInt3, runFloat3, runFusedBranch,
    runLoadIndirect, runStoreIndirect, runCompare3, runShift3, runDivide3,
    runFloatCompare3, runInt3R, runFloat3R, runFusedBranchR,
);

private alias MaskedHandlers = Instruction.Handler[widthSlots][7];

private struct Specialisation {
    Instruction.Handler general;
    alias handler = general;
    // [0] keeps indirect operands possible, [1] is frame-only. By width slot.
    Instruction.Handler[widthSlots][2] handlers;
    // Only an operation in `kindOperations` has these, so most entries do not
    // pay for them: `masked[mask - 1]` is for the operands that `mask` names
    // as indirect (bit 0 the destination, bit 1 the source, bit 2 the right
    // operand) and the others frame.
    MaskedHandlers* masked;
    bool destination;
    bool source;
    bool right;
    // As a bit mask of `1 << Field`: the fields that name storage in a handler
    // that has no other form. No pass gives such a handler another one, so
    // only the forms of the handlers (`HandlerForm`) have it.
    private ubyte aloneStorage;
    // The fused load-then-copy also runs the next instruction.
    bool pairWithNext;
    Facts facts;
    // The handler that runs this one and the return after it, or null.
    Instruction.Handler withReturn;
}

private enum maxSpecialisations = 512;

private alias SpecialisationTable =
    HandlerTable!(Specialisation, maxSpecialisations);

private immutable SpecialisationTable specialisationTable;

// An instruction that counts its event, by its handler; and back.
private struct CountingTwins {
    HandlerTable!(Counted, maxTwins) countedOf;
    HandlerTable!(Uncounted, maxTwins) uncountedOf;
}

private enum maxTwins = 2048;

// The handler `twin` runs the instruction of `handler` and also counts an event
// of the function for the JIT.
private struct Counted {
    Instruction.Handler handler;
    Instruction.Handler twin;
}

// As `Counted`, found by the handler that counts: `plain` does not count.
private struct Uncounted {
    Instruction.Handler handler;
    Instruction.Handler plain;
}

// What the module constructor fills, before it makes the tables immutable.
private struct Tables {
    RoleTable roles;
    SpecialisationTable specialisations;
    static if (jitSupported)
        CountingTwins twins;

    void addSpecialisation(Specialisation entry, in Facts facts) {
        entry.facts = facts;
        const roles = facts.roles;
        // The role table keeps only the handlers that hold an address or an
        // instruction address. It is searched for every instruction of a
        // function, so it stays small.
        if (roles != Roles.init)
        {
            // The fused return keeps the roles of the producer it replaces.
            if (entry.withReturn !is null)
                this.roles.add(RoleEntry(entry.withReturn, roles));
            foreach (frame; entry.handlers)
                foreach (handler; frame)
                    if (handler !is null)
                        this.roles.add(RoleEntry(handler, roles));
            if (entry.masked !is null)
                foreach (frame; *entry.masked)
                    foreach (handler; frame)
                        if (handler !is null)
                            this.roles.add(RoleEntry(handler, roles));
        }
        specialisations.add(entry);
    }

    // A handler that no specialisation covers has an entry that stands for
    // itself, so that one lookup finds the facts of every handler that the
    // compiler emits.
    void addAlone(alias handler)(in Facts facts) {
        if (specialisations.find(&handler) !is null)
            return;
        Specialisation entry;
        entry.general = &handler;
        entry.handlers[0][0] = &handler;
        entry.handlers[1][0] = &handler;
        entry.aloneStorage = storageFields!handler(facts);
        addSpecialisation(entry, facts);
    }
}

// The instance of `executor`, or, with `counted`, its counting twin (see
// `countedHandler`).
private template instance(bool counted, alias executor, alias operation,
    OperandKind destinationKind, OperandKind sourceKind, size_t width,
    OperandKind rightKind, Parameters...)
{
    alias plain = executor!(operation, destinationKind, sourceKind,
        width, rightKind, Parameters);
    static if (counted)
        alias instance = countedHandler!plain;
    else
        alias instance = plain;
}

// Fills `entry` with the instances for the operands named by `mask`, if the
// operation has all of them.
private void maskedInstances(bool counted, alias executor, alias operation,
    OperandKind destinationKind,
    OperandKind sourceKind, immutable(ulong)[] widths, bool right, int mask,
    Parameters...)(ref Specialisation entry)
{
    enum destinationIndirect = (mask & 1) != 0;
    enum sourceIndirect = (mask & 2) != 0;
    enum rightIndirect = (mask & 4) != 0;
    static if ((!destinationIndirect || destinationKind == OperandKind.storage)
            && (!sourceIndirect || sourceKind == OperandKind.storage)
            && (!rightIndirect || right))
    {
        enum d = destinationKind != OperandKind.storage ? destinationKind
            : destinationIndirect ? OperandKind.split : OperandKind.frame;
        enum s = sourceKind != OperandKind.storage ? sourceKind
            : sourceIndirect ? OperandKind.split : OperandKind.frame;
        enum r = rightIndirect ? OperandKind.split : OperandKind.frame;
        if (entry.masked is null)
            entry.masked = &(new MaskedHandlers[1])[0];
        (*entry.masked)[mask - 1][0] = &instance!(counted, executor, operation,
            d, s, 0, r, Parameters);
        static foreach (width; widths)
            (*entry.masked)[mask - 1][widthSlot(width)] = &instance!(counted,
                executor, operation, d, s, width, r, Parameters);
    }
}

private void specialise(alias operation, OperandKind destinationKind,
    OperandKind sourceKind, immutable(ulong)[] widths, bool right,
    Parameters...)(ref Tables tables)
{
    specialiseWith!(executeWith, operation, destinationKind, sourceKind,
        widths, right, Parameters)(tables);
}

private void specialiseWith(alias executor, alias operation,
    OperandKind destinationKind, OperandKind sourceKind,
    immutable(ulong)[] widths, bool right, Parameters...)(ref Tables tables)
{
    // `auto`: `addSpecialisation` takes a mutable copy, and the entry has
    // pointers.
    auto entry = specialisationOf!(false, executor, operation, destinationKind,
        sourceKind, widths, right, Parameters);
    enum facts = factsOfOperation!(operation, sourceKind, Parameters);
    static if (facts.fusesReturn)
        entry.withReturn = &opThenReturn!(instance!(false, executor, operation,
            destinationKind, sourceKind, 0, OperandKind.storage, Parameters));
    tables.addSpecialisation(entry, facts);
    static if (jitSupported && countsEvents!operation)
        tables.addCountedTwins(entry, specialisationOf!(true, executor,
            operation, destinationKind, sourceKind, widths, right,
            Parameters));
}

// The branches that count an event of the function for the JIT when they jump
// backward.
private enum countsEvents(alias operation) = isOneOf!(operation,
    runBranchFalse, runBranchTrue, runFusedBranch, runFusedBranchR);

private Specialisation specialisationOf(bool counted, alias executor,
    alias operation, OperandKind destinationKind, OperandKind sourceKind,
    immutable(ulong)[] widths, bool right, Parameters...)()
{
    alias general = instance!(counted, executor, operation, destinationKind,
        sourceKind, 0, OperandKind.storage, Parameters);
    Specialisation entry;
    entry.general = &general;
    entry.handlers[0][0] = &general;
    entry.handlers[1][0] = &instance!(counted, executor, operation,
        frameKind!destinationKind, frameKind!sourceKind, 0, OperandKind.storage,
        Parameters);
    entry.destination = destinationKind == OperandKind.storage;
    entry.source = sourceKind == OperandKind.storage;
    entry.right = right;
    static foreach (width; widths) {
        entry.handlers[0][widthSlot(width)] = &instance!(counted, executor,
            operation, destinationKind, sourceKind, width, OperandKind.storage,
            Parameters);
        entry.handlers[1][widthSlot(width)] = &instance!(counted, executor,
            operation, frameKind!destinationKind, frameKind!sourceKind, width,
            OperandKind.storage, Parameters);
    }
    static if (staticIndexOf!(operation, kindOperations) >= 0)
        static foreach (mask; 1 .. 8)
            maskedInstances!(counted, executor, operation, destinationKind,
                sourceKind, widths, right, mask, Parameters)(entry);
    return entry;
}

// `opCopyFixed` takes a `size_t` width, and a handler registered with another
// type of width would never be found.
private void specialiseCopyFixed(size_t width, bool staticSource)(
    ref Tables tables,
) {
    specialise!(runCopyFixed, OperandKind.storage,
        staticSource ? OperandKind.immediate : OperandKind.storage, noWidths,
        false, width, staticSource)(tables);
}

// `opLoadIndirectFixed` and `opStoreIndirectFixed` take a `size_t` width, and
// a handler registered with another type of width would never be found.
private void specialiseIndirect(size_t width)(ref Tables tables) {
    specialise!(runLoadIndirect, OperandKind.storage, OperandKind.storage,
        noWidths, false, width)(tables);
    specialise!(runStoreIndirect, OperandKind.storage, OperandKind.storage,
        noWidths, false, width)(tables);
}

shared static this() {
    Tables tables;
    enum S = OperandKind.storage;
    enum I = OperandKind.immediate;
    foreach (instance; checkedInstances)
        tables.roles.add(
            RoleEntry(instance.handler, factsOfChecked(instance).roles),
        );
    static foreach (triple; threeAddressNames) {{
        static if (triple.family == "opInt3" || triple.family == "opCompare3")
            enum widths = integralWidths;
        else static if (triple.family == "opFloat3"
                || triple.family == "opFloatCompare3")
            enum widths = floatingWidths;
        else
            enum widths = noWidths;
        enum runner = "run" ~ triple.family[2 .. $];
        mixin("specialise!(" ~ runner ~ ", S, S, widths, true, "
            ~ triple.arguments ~ ", false)(tables);");
        mixin("specialise!(" ~ runner ~ ", S, S, widths, false, "
            ~ triple.arguments ~ ", true)(tables);");
    }}
    static foreach (comparison; EnumMembers!Comparison)
        static foreach (kind; EnumMembers!CompareKind)
            static foreach (jumpWhen; [false, true])
                static foreach (constant; [false, true])
                    specialise!(runFusedBranch, S, constant ? I : S,
                        kind == CompareKind.floating
                            ? floatingWidths : integralWidths,
                        false, comparisonSymbols[comparison], kind,
                        jumpWhen)(tables);
    static foreach (name; AliasSeq!("runBranchFalse", "runBranchTrue",
        "runCastToBool", "runLogicalNot"))
        specialise!(mixin(name), S, I, integralWidths, false)(tables);
    static foreach (name; AliasSeq!("runAdd", "runSubtract", "runMultiply",
        "runBitAnd", "runBitOr", "runBitXor", "runLessThanSigned",
        "runLessThanUnsigned", "runLessOrEqualSigned", "runLessOrEqualUnsigned",
        "runGreaterThanSigned", "runGreaterThanUnsigned",
        "runGreaterOrEqualSigned", "runGreaterOrEqualUnsigned", "runEqual",
        "runNotEqual"))
        specialise!(mixin(name), S, S, integralWidths, false)(tables);
    static foreach (name; AliasSeq!("runShiftLeft", "runShiftRightLogical",
        "runShiftRightArithmetic", "runCopy", "runFrameAddress",
        "runLoadIndirect", "runStoreIndirect", "runStaticArrayEqual"))
        specialise!(mixin(name), S, S, noWidths, false)(tables);
    static foreach (name; AliasSeq!("runConstant", "runZero", "runNegate",
        "runStaticLoad"))
        specialise!(mixin(name), S, I, noWidths, false)(tables);
    static foreach (triple; registerNames)
        static foreach (constant; [false, true])
            static foreach (from; [false, true])
                static foreach (to; [false, true])
                    static if (from || to)
                        specialiseWith!(executeRegister,
                            mixin("run" ~ triple[1][2 .. $]),
                            registerKind!to, registerKind!from,
                            triple[1] == "opInt3R"
                                ? integralWidths : noWidths,
                            !constant, triple[2], constant, from, to)(tables);
    static foreach (comparison; EnumMembers!Comparison)
        static foreach (kind; EnumMembers!CompareKind)
            static foreach (jumpWhen; [false, true])
                static foreach (constant; [false, true])
                    specialiseWith!(executeRegister, runFusedBranchR,
                        OperandKind.unused,
                        constant ? I : S,
                        kind == CompareKind.floating
                            ? noWidths : integralWidths,
                        false, comparisonSymbols[comparison], kind,
                        jumpWhen)(tables);
    static foreach (width; [1, 2, 4, 8, 16, 32]) {
        specialiseIndirect!width(tables);
        static foreach (copyWidth; [1, 2, 4, 8, 16]) {{
            Specialisation entry;
            entry.general = &opLoadThenCopy!(width, copyWidth);
            entry.handlers[0][0] = entry.general;
            entry.handlers[1][0] = &opLoadThenCopy!(width, copyWidth, true);
            entry.destination = true;
            entry.source = true;
            entry.pairWithNext = true;
            tables.addSpecialisation(entry, Facts.init);
        }}
    }
    static foreach (width; [1, 2, 4, 8, 16])
        specialiseCopyFixed!(width, false)(tables);
    static foreach (width; 1 .. 17)
        specialiseCopyFixed!(width, true)(tables);
    static foreach (base; EnumMembers!IndexBase)
        specialise!(runIndex, S, S, noWidths, true, base)(tables);
    {
        Specialisation entry;
        entry.general = &opReturn;
        entry.handlers[0][0] = entry.general;
        entry.handlers[1][0] = &returnHandler!(0, true);
        entry.source = true;
        static foreach (width; integralWidths) {
            entry.handlers[0][widthSlot(width)] = &returnHandler!(width, false);
            entry.handlers[1][widthSlot(width)] = &returnHandler!(width, true);
        }
        tables.addSpecialisation(entry, factsOfFunction!opReturn);
    }
    static foreach (kind; [
        CastKind.narrow, CastKind.widenSigned, CastKind.widenUnsigned,
    ])
        static foreach (destinationSize; integralWidths)
            static foreach (sourceSize; integralWidths)
                tables.addAlone!(
                    opCastFixedAs!(kind, destinationSize, sourceSize),
                )(factsOfExecuted!(opCastFixedAs!(kind, destinationSize,
                        sourceSize)));
    static foreach (kind; EnumMembers!CastKind)
        static if (hasCastHandler!kind)
            tables.addAlone!(opCastAs!kind)(factsOfExecuted!(opCastAs!kind));
    // A handler that no specialisation covers states its facts here, by the
    // name that the compiler uses for it. A handler without facts stops the
    // build.
    static foreach (name; __traits(allMembers, snakebite.backends.bytecode.vm))
        static if (isHandlerName!name) {{
            alias handler = __traits(getMember,
                snakebite.backends.bytecode.vm, name);
            static if (isExecuted!handler)
                tables.addAlone!handler(factsOfExecuted!handler);
            else static if (!isInternalFunction!handler)
                tables.addAlone!handler(factsOfFunction!handler);
        }}
    roleTable = cast(immutable) tables.roles;
    specialisationTable = cast(immutable) tables.specialisations;
    static if (jitSupported) {
        tables.addCounted(&opJump, &countedHandler!opJump);
        static foreach (destination; EnumMembers!Destination) {
            tables.addCounted(&callWindow!destination,
                &callWindow!(destination, true));
            tables.addCounted(&callIndirectWindow!destination,
                &callIndirectWindow!(destination, true));
        }
        tables.addCounted(&callGeneral!false, &callGeneral!true);
        _countingTwins = cast(immutable) tables.twins;
    }
    checkSpecialised;
}

// The table finds a handler by its address, so a specialisation registered
// under a different template instance than the one the compiler emits (an
// `int` where `size_t` is declared) would never match. This checks, at start
// up, the handler families that have value template parameters (widths and
// flags). It does not check the other families.
private void checkSpecialised() {
    void check(in Instruction.Handler handler, in string family) {
        if (specialisationTable.find(handler) is null)
            internalFailure(family ~ " has no specialisation");
    }
    static foreach (handler; threeAddressHandlers)
        check(&handler, "a three-address handler");
    static foreach (handler; threeAddressConstantHandlers)
        check(&handler, "a three-address handler with a constant");
    foreach (handler; fusedHandlers)
        check(handler, "a fused branch");
    foreach (base; EnumMembers!IndexBase)
        check(&opIndex!base, "opIndex");
    static foreach (width; [1, 2, 4, 8, 16]) {
        check(&opCopyFixed!width, "opCopyFixed");
        static foreach (loadWidth; [1, 2, 4, 8, 16, 32])
            check(&opLoadThenCopy!(loadWidth, width), "opLoadThenCopy");
    }
    static foreach (width; 1 .. 17)
        check(&opCopyFixed!(width, true), "opCopyFixed");
    static foreach (width; [1, 2, 4, 8, 16, 32]) {
        check(&opLoadIndirectFixed!width, "opLoadIndirectFixed");
        check(&opStoreIndirectFixed!width, "opStoreIndirectFixed");
    }
    static foreach (handler; AliasSeq!(opLoadIndirect, opStoreIndirect))
        check(&handler, "an indirect memory operation");
    foreach (handler; fusedHandlers)
        check(fusedRegisterForm(handler), "a fused register branch");
    static foreach (triple; registerNames)
        static foreach (constant; [false, true])
            static foreach (from; [false, true])
                static foreach (to; [false, true])
                    static if (from || to)
                        check(registerForm(mixin("&" ~ triple[0]
                            ~ (constant ? "K" : "")), from, to),
                            "a register form");
}

// The specialised instance of `instruction`'s handler: frame-only when every
// storage operand it reads is a plain frame offset, and fixed-width when one
// exists for the instruction's width. Else the handler itself.
package void specialiseHandlers(Instruction[] instructions) {
    foreach (index, ref instruction; instructions) {
        const entry = specialisationTable.find(instruction.handler);
        if (entry is null)
            continue;
        const mask = (entry.destination
                && (instruction.destination & indirectBit) ? 1 : 0)
            | (entry.source && (instruction.source & indirectBit) ? 2 : 0)
            | (entry.right && (instruction.sourceWidth & indirectBit) ? 4 : 0);
        bool frame = mask == 0;
        if (frame && entry.pairWithNext) {
            const next = index + 1 < instructions.length
                ? &instructions[index + 1] : null;
            frame = next !is null
                && !((next.destination | next.source) & indirectBit);
        }
        const slot = widthSlot(instruction.width);
        const(Instruction.Handler)[] row = entry.handlers[0][];
        if (frame)
            row = entry.handlers[1][];
        const split = !frame && entry.masked !is null
            && (*entry.masked)[mask - 1][0] !is null;
        if (split)
            row = (*entry.masked)[mask - 1][];
        Instruction.Handler chosen = row[slot];
        if (chosen is null)
            chosen = row[0];
        if (split) {
            if (mask & 1)
                instruction.destination &= ~indirectBit;
            if (mask & 2)
                instruction.source &= ~indirectBit;
            if (mask & 4)
                instruction.sourceWidth &= ~indirectBit;
        }
        instruction.handler = chosen;
    }
}

// What an instruction does that a program can do when it runs and that D can
// refuse while the program compiles.
package enum Hazard : ubyte {
    none,
    signedDivision,
    unsignedDivision,
    shift,
    assertion,
    windowCall,
    nativeCall,
    return_,
    address,
}

private Hazard hazardOf(in Instruction.Handler general) nothrow @nogc {
    static foreach (triple; threeAddressNames) {
        static if (triple.family == "opShift3" || triple.family == "opDivide3")
            if (general is mixin("&" ~ triple.name)
                    || general is mixin("&" ~ triple.name ~ "K")) {
                static if (triple.family == "opShift3")
                    return Hazard.shift;
                else
                    return triple.flag
                        ? Hazard.signedDivision
                        : Hazard.unsignedDivision;
            }
    }
    if (general is &opAssert)
        return Hazard.assertion;
    if (general is &opCallWindowFrame || general is &opCallWindowIndirect
            || general is &opCallWindowDiscard)
        return Hazard.windowCall;
    if (general is &opCall)
        return Hazard.nativeCall;
    if (general is &opReturn || general is &opReturnVoid)
        return Hazard.return_;
    if (general is &opFrameAddress)
        return Hazard.address;
    return Hazard.none;
}

// What a handler of a complete function was before `chooseHandlers`.
package struct HandlerForm {
    package Instruction.Handler handler;
    package Instruction.Handler general;
    // The one that runs only the instruction: another one than `handler` when
    // that also runs the return after it, or counts an event for the JIT.
    package Instruction.Handler plain;
    // The fields that name storage, as a bit mask of `1 << Field`.
    package ubyte storage;
    // Those of them that are indirect and whose bit the handler does not need,
    // so that the instruction does not have it.
    package ubyte cleared;
    package Hazard hazard;
    // Whether the linker gave two handlers with different forms one address.
    package bool isAmbiguous;
}

private enum maxForms = 8192;

private alias HandlerForms = HandlerTable!(HandlerForm, maxForms);

// The form of each handler.
package immutable(HandlerForms)* handlerForms() nothrow {
    return formsOf!(HandlerForms, addAllForms);
}

private alias GeneralForms = HandlerTable!(HandlerForm, maxSpecialisations);

// The form of each handler that the code has before `chooseHandlers`. There are
// much fewer of them, so a program that needs no others starts faster.
package immutable(GeneralForms)* generalForms() nothrow {
    return formsOf!(GeneralForms, addGeneralForms);
}

// The table that `fill` fills, made by the first thread that asks: most
// programs do not need it. Two threads can make it at the same time; the first
// to publish wins and the other copy is garbage. Nobody waits.
private immutable(Forms)* formsOf(Forms, alias fill)() nothrow {
    import core.atomic: atomicLoad, cas, MemoryOrder;

    static shared(immutable(Forms)*) published;
    if (const made = atomicLoad!(MemoryOrder.acq)(published))
        return made;
    // `auto`: it gets the forms.
    auto fresh = new Forms;
    fill(*fresh);
    const frozen = cast(immutable(Forms)*) fresh;
    if (cas(&published, cast(immutable(Forms)*) null, frozen))
        return frozen;
    return atomicLoad!(MemoryOrder.acq)(published);
}

private void addGeneralForms(ref GeneralForms forms) nothrow {
    foreach (ref entry; specialisationTable.byEntry)
        forms.add(generalFormOf(entry));
}

private void addAllForms(ref HandlerForms forms) nothrow {
    foreach (ref entry; specialisationTable.byEntry)
        addForms(forms, entry);
    static if (jitSupported)
        foreach (ref counted; _countingTwins.countedOf.byEntry)
            if (const known = forms.find(counted.handler)) {
                // Not `auto`, which is `const` here: it gets the handler.
                HandlerForm form = *known;
                form.handler = cast(Instruction.Handler) counted.twin;
                forms.add(form);
            }
}

private void addForms(
    ref HandlerForms forms,
    in Specialisation entry,
) nothrow {
    // `auto`: the form of each handler starts as a copy of it.
    auto general = generalFormOf(entry);
    void add(
        in Instruction.Handler handler,
        in size_t cleared,
        in Instruction.Handler plain,
    ) {
        if (handler is null)
            return;
        // `auto`: another form can make it ambiguous.
        auto known = forms.find(handler);
        if (known is null) {
            // `auto`: it gets what the handler does not share.
            auto form = general;
            form.handler = cast(Instruction.Handler) handler;
            form.plain = cast(Instruction.Handler) plain;
            form.cleared = cast(ubyte) cleared;
            forms.add(form);
            return;
        }
        if (known.general !is entry.general || known.cleared != cleared)
            known.isAmbiguous = true;
    }
    foreach (frame; entry.handlers)
        foreach (handler; frame)
            add(handler, /*cleared*/ 0, handler);
    if (entry.masked !is null)
        foreach (index, frame; *entry.masked)
            foreach (handler; frame)
                add(handler, index + 1, handler);
    add(entry.withReturn, /*cleared*/ 0, entry.general);
}

// The form of the general handler of `entry`.
private HandlerForm generalFormOf(in Specialisation entry) nothrow @nogc {
    const handler = cast(Instruction.Handler) entry.general;
    const storage = entry.aloneStorage
        | maskOf(entry.destination, entry.source, entry.right);
    // The names of the fields say what each value is, and that needs the type.
    HandlerForm form = {
        handler: handler,
        general: handler,
        plain: handler,
        storage: cast(ubyte) storage,
        hazard: hazardOf(handler),
    };
    return form;
}

// Whether the handler reads an indirect operand in `field`. A handler
// without a specialisation entry is not known to.
package bool decodesIndirect(in Instruction.Handler handler, in Field field) {
    const entry = specialisationTable.find(handler);
    if (entry is null)
        return false;
    final switch (field) {
        case Field.destination: return entry.destination;
        case Field.source: return entry.source;
        case Field.right: return entry.right;
    }
}

// The operand of `instruction` in `field`.
package inout(size_t)* operandOf(
    return ref inout Instruction instruction,
    in Field field,
) @safe @nogc nothrow pure {
    final switch (field) with (Field) {
        case destination: return &instruction.destination;
        case source: return &instruction.source;
        case right: return &instruction.sourceWidth;
    }
}

// Whether the handler reads the frame offset of an index from the low 32
// bits of `width`. Every `opCheckedIndex` instance says so in its roles.
package bool widthHoldsIndexSlot(in Instruction.Handler handler) @nogc nothrow {
    Roles roles;
    return rolesOf(handler, roles) && roles.widthHoldsIndexSlot;
}

// What `handler` does. Only a handler that the compiler emits has facts: a
// specialised, counted, register or fused form of it is made after the
// passes that ask, and has none. Such a handler gets `Facts.init`, which
// claims nothing.
package Facts factsOf(in Instruction.Handler handler) @nogc nothrow {
    if (const entry = specialisationTable.find(handler))
        return entry.facts;
    if (const found = checkedTable.find(handler))
        return factsOfChecked(*found);
    return Facts.init;
}

// The handler that runs the one in `handler` and the return after it, or
// null.
package Instruction.Handler withReturnOf(in Instruction.Handler handler)
    @nogc nothrow
{
    const entry = specialisationTable.find(handler);
    return entry is null ? null : entry.withReturn;
}


// The JIT: tier-up, counting and the classification of handlers. The code
// generator is `jit.d`; docs/adr/0016-template-jit.md explains the design.
// A build for another platform or compiler (`jitSupported`) has none of this.

static if (jitSupported) {

    import core.memory: GC;
    import snakebite.backends.bytecode.jit: JitLock, JitOp, jitStep, jitUsable;

    // What `Function.jitHeat` starts with.
    private uint jitStartHeat(in JitSetting setting) nothrow @nogc {
        return setting.eager ? cast(uint) -jitStep : 0;
    }

    // Prepares a compiled `function_` to run under `setting`, the JIT setting
    // of the `Bytecode` backend that compiled it; backends in one process can
    // differ. The function compiler does not know it: a compiled function is
    // the same for each setting. When the functions count their
    // events, this puts the counting handler of each `CountingSite` in. It
    // always sets the heat, state, counts and `jit` fields of the function,
    // and sets `jitName` only when the JIT and the perf map are on.
    // `bindInstructionReferences` checks the counting sites first.
    // `name` is only evaluated when the perf map is on.
    package void prepareForExecution(Function* function_,
        in JitSetting setting,
        imported!"snakebite.backends.bytecode.jit".JitInstance* jit,
        lazy const(char)[] name)
    {
        function_.jitHeat = setting.jitStartHeat;
        function_.jitState = cast(uint) JitTier.interpreted;
        function_.jitCounts = setting.enabled;
        function_.jit = jit;
        if (!setting.enabled)
            return;
        foreach (site; function_.countingSites)
            function_.instructions[site.instruction].handler = site.counted;
        if (setting.perfMap)
            function_.jitName = name;
    }

    // Makes no JIT code of `function_`.
    package void keepInterpreted(ref Function function_) {
        function_.jitState = JitTier.failed;
        function_.jitCounts = false;
    }

    // For the paths that cannot know at compile time whether the JIT is on.
    pragma(inline, true)
    private void countCallIfOn(const(Function)* callee) {
        if (callee.jitCounts)
            countCall(callee);
    }

    pragma(inline, true)
    private void countCall(const(Function)* callee, DispatchState* state = null) {
        auto function_ = cast(Function*) callee;
        if (addHeat(function_, jitStep))
            jitTierUp(function_, state);
    }

    private bool isCountedCall(in Instruction.Handler handler) nothrow @nogc {
        return factsOf(handler).isCall;
    }

    // Whether the code in `function_` runs as JIT code, for tests.
    version (unittest)
    package bool jitCompiled(const(Function)* function_) {
        import core.atomic: atomicLoad, MemoryOrder;
        return atomicLoad!(MemoryOrder.acq)(
            *cast(shared(uint)*) &function_.jitState) == JitTier.compiled;
    }

    // `original` with a count of the event in front of it. The slow path is a
    // call of its own, so that the counting path has no stack frame, and the
    // step is an immediate: the count is a load of the function, an add and a
    // branch.
    private const(Instruction)* countedHandler(alias original)(
        const(Instruction)* pc,
        Activation* active,
        DispatchState* state,
        ubyte* frame,
        ulong r0,
        double fp0,
    ) {
        if (addHeat(cast(Function*) active.function_, jitStep))
            return countedTierUp!original(pc, active, state, frame, r0, fp0);
        return original(pc, active, state, frame, r0, fp0);
    }

    pragma(inline, false)
    private const(Instruction)* countedTierUp(alias original)(
        const(Instruction)* pc,
        Activation* active,
        DispatchState* state,
        ubyte* frame,
        ulong r0,
        double fp0,
    ) {
        if (jitTierUp(cast(Function*) active.function_, state)) {
            // The word of this instruction now holds JIT code.
            import core.atomic: atomicLoad, MemoryOrder;
            const compiled = cast(Instruction.Handler)
                atomicLoad!(MemoryOrder.acq)(
                    *cast(shared(size_t)*) &pc.handler);
            return compiled(pc, active, state, frame, r0, fp0);
        }
        return original(pc, active, state, frame, r0, fp0);
    }

    pragma(inline, true)
    private bool addHeat(Function* function_, uint step) {
        import core.checkedint: addu;

        bool overflow;
        function_.jitHeat = addu(function_.jitHeat, step, overflow);
        return overflow;
    }

    // `specialiseWith` adds the twins of the branches to `Tables.twins`, and
    // the module constructor those of the jump and the calls; then it makes
    // them `_countingTwins`, before any thread reads them.
    private immutable CountingTwins _countingTwins;

    // The twin of each handler that `original` has, by the place of the handler
    // in `counted`, which holds the twins.
    private void addCountedTwins(ref Tables tables, in Specialisation original,
        in Specialisation counted)
    {
        foreach (frame; 0 .. original.handlers.length)
            foreach (slot; 0 .. widthSlots)
                if (original.handlers[frame][slot] !is null)
                    tables.addCounted(
                        cast(Instruction.Handler)
                            original.handlers[frame][slot],
                        cast(Instruction.Handler)
                            counted.handlers[frame][slot]);
        if (original.masked !is null)
            foreach (mask; 0 .. (*original.masked).length)
                foreach (slot; 0 .. widthSlots)
                    if ((*original.masked)[mask][slot] !is null)
                        tables.addCounted(cast(Instruction.Handler)
                                (*original.masked)[mask][slot],
                            cast(Instruction.Handler)
                                (*counted.masked)[mask][slot]);
    }

    private void addCounted(ref Tables tables, Instruction.Handler original,
        Instruction.Handler counted)
    {
        tables.twins.countedOf.addOnly(Counted(original, counted));
        tables.twins.uncountedOf.addOnly(Uncounted(counted, original));
    }

    // What a function is in: `compiling` while one thread makes its code, and
    // `failed` when it cannot have any.
    package enum JitTier : uint { interpreted, compiling, compiled, failed }

    // The tables that classify handlers. They are the same for each
    // instance and nothing writes them after they are built, so they are
    // `immutable` and shared by all instances.
    private struct JitTables {
        // The handlers that have a template, with how to emit them.
        JitOp[Instruction.Handler] jitTable;
        immutable(HandlerForms)* forms;
    }

    private shared(immutable(JitTables)*) _jitTables;

    // The tables, built by the first thread that needs them. Two threads can
    // build them at the same time; the first to publish wins and the other
    // copy is garbage. Nobody waits.
    private immutable(JitTables)* jitTables() nothrow {
        import core.atomic: atomicLoad, cas, MemoryOrder;

        if (auto built = atomicLoad!(MemoryOrder.acq)(_jitTables))
            return built;
        auto fresh = new JitTables;
        (*fresh).buildJitTable;
        fresh.forms = handlerForms;
        auto frozen = cast(immutable(JitTables)*) fresh;
        if (cas(&_jitTables, cast(immutable(JitTables)*) null, frozen))
            return frozen;
        return atomicLoad!(MemoryOrder.acq)(_jitTables);
    }

    // Makes JIT code for `function_`, once; returns true when it has JIT code.
    // A thread that loses the race, finds the JIT busy, or is in a GC
    // finalizer, runs the handlers: it does not wait, because the thread that
    // holds the lock can be one that the GC suspended. The function then counts
    // another `jitThreshold` events and tries again.
    pragma(inline, false)
    private bool jitTierUp(Function* function_, DispatchState* dispatch) nothrow {
        import core.atomic: atomicLoad, atomicStore, cas, MemoryOrder;

        auto state = cast(shared(uint)*) &function_.jitState;
        const seen = atomicLoad!(MemoryOrder.acq)(*state);
        if (seen != JitTier.interpreted)
            return seen == JitTier.compiled;
        if (!cas(state, cast(uint) JitTier.interpreted,
                cast(uint) JitTier.compiling))
            return false;
        // A guest destructor in a GC finalizer can make a function hot. The
        // function keeps its handlers until a later event outside the
        // finalizer.
        if (function_.jit is null)
            internalFailure("a function that counts events has no JIT state");
        auto lock = GC.inFinalizer
            ? JitLock.init : JitLock.tryTake(*function_.jit);
        if (!lock.held) {
            atomicStore!(MemoryOrder.rel)(*state,
                cast(uint) JitTier.interpreted);
            return false;
        }

        const(ObservedEdge)[] observed;
        static if (observeGuestPaths) {
            if (dispatch !is null && dispatch.observedFunction is function_) {
                observed = dispatch.observedEdges.ptr[0 .. dispatch.observedEvents];
                dispatch.observedFunction = null;
            }
        }
        bool ok;
        void compile() nothrow {
            ok = compileUnderLock(lock, function_, observed);
        }
        lock.onCompilerStack(&compile);
        atomicStore!(MemoryOrder.rel)(*state,
            cast(uint) (ok ? JitTier.compiled : JitTier.failed));
        return ok;
    }

    private bool compileUnderLock(ref JitLock lock, Function* function_,
        const(ObservedEdge)[] observed) nothrow
    {
        if (!lock.jitUsable)
            return false;
        if (jitTables is null)
            return false;
        ref scratch = lock.state;
        const n = function_.instructions.length;
        auto snapshotMemory = scratch.snapshotScratch.reserve(n);
        auto opMemory = scratch.opScratch.reserve(n);
        auto originalMemory = scratch.originalScratch.reserve(n);
        if (snapshotMemory is null || opMemory is null
                || originalMemory is null)
            return false;
        auto snapshot = snapshotMemory[0 .. n];
        auto ops = opMemory[0 .. n];
        auto originals = originalMemory[0 .. n];
        if (!readJitBody(function_, snapshot, ops, originals))
            return false;
        return lock.jitFunction(function_, snapshot, ops, originals, observed);
    }

    // The instance lock protects the switch from handler words to saved
    // handler identities. Operands stay in the original instructions.
    package bool readJitBody(const(Function)* function_,
        scope Instruction[] snapshot, scope JitOp[] ops,
        scope Instruction.Handler[] originals) nothrow @nogc
    {
        import core.atomic: atomicLoad, MemoryOrder;

        ref tables = *atomicLoad!(MemoryOrder.acq)(_jitTables);
        foreach (i, ref instruction; snapshot) {
            // The live handler can already contain generated code.
            const handler = function_.jitHandlers is null
                ? function_.instructions[i].handler : function_.jitHandlers[i];
            originals[i] = handler;
            instruction = function_.instructions[i];
            instruction.handler = withoutBranchCounting(handler);
            if (handler is null) {
                ops[i] = JitOp.init;
                continue;
            }
            if (!tables.unspecialise(instruction))
                return false;
            ops[i] = tables.jitGet(instruction.handler);
        }
        return true;
    }

    package Instruction.Handler jitFallback(const(Function)* function_,
        in Instruction snapshot, Instruction.Handler handler) nothrow @nogc
    {
        handler = withoutBranchCounting(handler);
        if (handler is &callGeneral!true || handler is &callGeneral!false)
            return nativeCallJitEntry(&function_.callSites[snapshot.source],
                handler);
        return handler;
    }

    package bool jitCountsBranch(Instruction.Handler handler) nothrow @nogc {
        return withoutBranchCounting(handler) !is handler;
    }

    // JIT branches do not count. Calls keep the handler that counts the callee.
    private Instruction.Handler withoutBranchCounting(
        in Instruction.Handler handler,
    ) nothrow @nogc {
        if (handler !is null)
            if (const found = _countingTwins.uncountedOf.find(handler))
                if (!isCountedCall(found.plain))
                    return found.plain;
        return handler;
    }

    private Instruction.Handler nativeCallJitEntry(
        const(CallSite)* site, Instruction.Handler original,
    ) nothrow @nogc {
        import core.atomic: atomicLoad, MemoryOrder;

        if (site.kind != CallSite.Kind.native)
            return original;
        // A final state publishes the call shape for the lifetime of the site.
        const current = atomicLoad!(MemoryOrder.acq)(
            *cast(shared const(uint)*) &site.directState);
        switch (current) with (CallSite.DirectState) {
            case threeWordsSign32:
                return &callPreparedNative!(opCallDirectThreeWords!(Load.sign32));
            case threeWordsZero32:
                return &callPreparedNative!(opCallDirectThreeWords!(Load.zero32));
            case twoWordsPairResult:
                return &callPreparedNative!(opCallDirectTwoWordsPairResult!false);
            case twoWordsIndirectPairResult:
                return &callPreparedNative!(opCallDirectTwoWordsPairResult!true);
            default:
                return original;
        }
    }

    private const(Instruction)* callPreparedNative(alias call)(
        const(Instruction)* pc,
        Activation* active,
        DispatchState* state,
        ubyte* frame,
        ulong r0,
        double fp0,
    ) {
        return call(&active.callSites[pc.source], pc, active, state, frame);
    }

    private void buildJitTable(ref JitTables tables) nothrow {
        alias Kind = JitOp.Kind;
        alias IntOperation = JitOp.IntOperation;
        alias ShiftKind = JitOp.ShiftKind;

        void put(Instruction.Handler handler, JitOp op) {
            if (handler !is null)
                tables.jitTable[handler] = op;
        }

        void putCopy(alias handler, bool fusesReturn = true)(JitOp op) {
            put(&handler, op);
            static if (chainedDispatch && fusesReturn)
                // The producer falls through to the separate return.
                put(&opThenReturn!handler, op);
        }

        static if (chainedDispatch) {
            static foreach (destination; EnumMembers!Destination)
                static foreach (counted; [false, true]) {
                    put(&callWindow!(destination, counted),
                        JitOp.make!(Kind.callWindow)(JitOp.CallWindow(
                            destination, counted, indirect: false)));
                    put(&callIndirectWindow!(destination, counted),
                        JitOp.make!(Kind.callWindow)(JitOp.CallWindow(
                            destination, counted, indirect: true)));
                }
            put(&opReturn, JitOp.plain(Kind.returnValue));
            put(&opReturnVoid, JitOp.plain(Kind.returnVoid));
        }

        put(&opTemporarySuspend, JitOp.plain(Kind.temporaryTransition));
        put(&opTemporaryArm, JitOp.plain(Kind.temporaryTransition));
        put(&opTemporaryArmAddress, JitOp.plain(Kind.temporaryTransition));

        static foreach (triple; threeAddressNames) {{
            static foreach (constant; [false, true]) {{
                const handler =
                    mixin("&" ~ triple.name ~ (constant ? "K" : ""));
                static if (triple.family == "opInt3")
                    put(handler, threeAddressInt(intOperationOf(triple.symbol),
                        constant));
                else static if (triple.family == "opShift3")
                    put(handler, threeAddressShift(
                        shiftKindOf(triple.symbol, triple.flag), constant));
                else static if (triple.family == "opDivide3" && triple.flag)
                    put(handler, JitOp.make!(Kind.signedDivide)(
                        JitOp.SignedDivide(remainder: triple.symbol == "%",
                            constantRight: constant)));
                else static if (triple.family == "opFloat3")
                    put(handler, threeAddressFloat(
                        floatOperationOf(triple.symbol), constant));
                else static if (triple.family == "opCompare3")
                    put(handler, threeAddressCompare(
                        comparisonOf(triple.symbol), triple.flag, constant));
                else static if (triple.family == "opFloatCompare3")
                    put(handler, floatCompare(comparisonOf(triple.symbol),
                        constant));
            }}
        }}
        static foreach (triple; registerNames) {{
            static foreach (constant; [false, true])
                static foreach (from; [false, true])
                    static foreach (to; [false, true])
                        static if (from || to) {{
                            const handler = registerForm(mixin("&" ~ triple[0]
                                ~ (constant ? "K" : "")), from, to);
                            static if (triple[1] == "opInt3R")
                                put(handler, registerInt(
                                    intOperationOf(triple[2]), constant, from,
                                    to));
                            else
                                put(handler, registerFloat(
                                    floatOperationOf(triple[2]), constant, from,
                                    to));
                        }}
        }}
        static foreach (comparison; EnumMembers!Comparison)
            static foreach (kind; EnumMembers!CompareKind)
                static foreach (jumpWhen; [false, true])
                    static foreach (constant; [false, true]) {
                        put(fusedBranchHandler(comparison, kind, jumpWhen,
                                constant),
                            fusedBranch(comparison, kind, jumpWhen, constant,
                                leftInR0: false));
                        put(fusedRegisterHandlers[fusedIndex(comparison, kind,
                                jumpWhen, constant)],
                            fusedBranch(comparison, kind, jumpWhen, constant,
                                leftInR0: true));
                    }
        put(&opAdd, twoAddressInt(IntOperation.add));
        put(&opSubtract, twoAddressInt(IntOperation.subtract));
        put(&opMultiply, twoAddressInt(IntOperation.multiply));
        put(&opBitAnd, twoAddressInt(IntOperation.and));
        put(&opBitOr, twoAddressInt(IntOperation.or));
        put(&opBitXor, twoAddressInt(IntOperation.xor));
        put(&opLessThanSigned,
            twoAddressCompare(Comparison.lessThan, signed: true));
        put(&opLessOrEqualSigned,
            twoAddressCompare(Comparison.lessOrEqual, signed: true));
        put(&opGreaterThanSigned,
            twoAddressCompare(Comparison.greaterThan, signed: true));
        put(&opGreaterOrEqualSigned,
            twoAddressCompare(Comparison.greaterOrEqual, signed: true));
        put(&opLessThanUnsigned,
            twoAddressCompare(Comparison.lessThan, signed: false));
        put(&opLessOrEqualUnsigned,
            twoAddressCompare(Comparison.lessOrEqual, signed: false));
        put(&opGreaterThanUnsigned,
            twoAddressCompare(Comparison.greaterThan, signed: false));
        put(&opGreaterOrEqualUnsigned,
            twoAddressCompare(Comparison.greaterOrEqual, signed: false));
        put(&opEqual, twoAddressCompare(Comparison.equal, signed: false));
        put(&opNotEqual, twoAddressCompare(Comparison.notEqual, signed: false));

        put(&opShiftLeft, twoAddressShift(ShiftKind.left));
        put(&opShiftRightLogical, twoAddressShift(ShiftKind.logicalRight));
        put(&opShiftRightArithmetic,
            twoAddressShift(ShiftKind.arithmeticRight));
        put(&opArrayEqual, JitOp.plain(Kind.arrayEqual));
        put(&opSliceFill, JitOp.plain(Kind.sliceFill));
        put(&opDivideSigned, JitOp.make!(Kind.signedDivide)(
            JitOp.SignedDivide(twoAddress: true, widenInt: true)));
        put(&opModuloSigned, JitOp.make!(Kind.signedDivide)(
            JitOp.SignedDivide(remainder: true, twoAddress: true,
                widenInt: true)));
        put(&opDivideSigned32, JitOp.make!(Kind.signedDivide)(
            JitOp.SignedDivide(twoAddress: true)));
        put(&opModuloSigned32, JitOp.make!(Kind.signedDivide)(
            JitOp.SignedDivide(remainder: true, twoAddress: true)));
        import std.algorithm.searching: canFind;

        putCopy!opCopy(JitOp.plain(Kind.copy));
        static foreach (width; 1 .. 17)
            static foreach (staticSource; [false, true])
                putCopy!(opCopyFixed!(width, staticSource),
                    staticSource || frameCopyWidths.canFind(width))(
                    JitOp.make!(Kind.copy)(JitOp.Copy(staticSource), width));
        put(&opConstant, JitOp.plain(Kind.constant));
        put(&opZero, JitOp.plain(Kind.zero));
        put(&opJump, JitOp.plain(Kind.jump));
        put(&opBranchFalse,
            JitOp.make!(Kind.branch)(JitOp.Branch(jumpIfNonzero: false)));
        put(&opBranchTrue,
            JitOp.make!(Kind.branch)(JitOp.Branch(jumpIfNonzero: true)));
        put(&opStaticLoad, JitOp.plain(Kind.staticLoad));
        put(&opStaticStore, JitOp.plain(Kind.staticStore));
        put(&opStaticAddress, JitOp.plain(Kind.staticAddr));
        put(&opLoadIndirect, JitOp.plain(Kind.loadInd));
        put(&opStoreIndirect, JitOp.plain(Kind.storeInd));
        static foreach (width; [1, 2, 4, 8, 16, 32]) {
            put(&opLoadIndirectFixed!width, JitOp.plain(Kind.loadInd, width));
            put(&opStoreIndirectFixed!width, JitOp.plain(Kind.storeInd, width));
            static foreach (copyWidth; [1, 2, 4, 8, 16])
                put(&opLoadThenCopy!(width, copyWidth),
                    JitOp.plain(Kind.loadInd, width));
        }
        static foreach (base; EnumMembers!IndexBase)
            put(&opIndex!base, JitOp.make!(Kind.index)(JitOp.Index(base)));
        foreach (instance; checkedInstances)
            put(instance.handler, JitOp.make!(Kind.checked)(
                JitOp.Checked(instance.access, instance.fixedLength,
                    cast(ubyte) instance.indexWidth, instance.signed,
                    instance.constantValue, instance.sharedAccess),
                cast(ubyte) instance.elementSize));
        put(&opFrameAddress, JitOp.plain(Kind.frameAddr));
        put(&opLogicalNot,
            JitOp.make!(Kind.boolOp)(JitOp.BoolOp(nonzero: false)));
        put(&opCastToBool,
            JitOp.make!(Kind.boolOp)(JitOp.BoolOp(nonzero: true)));
        put(&opNegate, JitOp.make!(Kind.unary)(JitOp.Unary(complement: false)));
        put(&opComplement,
            JitOp.make!(Kind.unary)(JitOp.Unary(complement: true)));
        put(&opCastWidenSigned,
            JitOp.make!(Kind.widen)(JitOp.Widen(zeroExtend: false)));
        put(&opCastWidenUnsigned,
            JitOp.make!(Kind.widen)(JitOp.Widen(zeroExtend: true)));
        put(&opCastAs!(CastKind.sliceToPointer), JitOp.plain(Kind.sliceToPointer));
        static if (chainedDispatch)
            put(&opCastAs!(CastKind.integralToFloat), JitOp.plain(Kind.intToFloat));
        static foreach (kind; AliasSeq!(CastKind.narrow, CastKind.widenSigned,
            CastKind.widenUnsigned))
            static foreach (destSize; [1, 2, 4, 8])
                static foreach (sourceSize; [1, 2, 4, 8])
                    put(&opCastFixedAs!(kind, destSize, sourceSize),
                        JitOp.make!(Kind.castFixed)(
                            JitOp.CastFixed(kind == CastKind.widenUnsigned,
                                sourceSize),
                            destSize));
    }

    // The operand layouts of the handlers. `threeAddress` ones have a
    // destination, a left and a right operand; `twoAddress` ones have the
    // destination as the left operand; `register` ones read the left operand
    // from the register argument, write the result there, or both.
    private JitOp threeAddressInt(JitOp.IntOperation operation,
        bool constantRight) nothrow @nogc
    {
        return intOp(operation, constantRight, leftInR0: false,
            resultInR0: false, twoAddress: false);
    }

    private JitOp registerInt(JitOp.IntOperation operation, bool constantRight,
        bool leftInR0, bool resultInR0) nothrow @nogc
    {
        return intOp(operation, constantRight, leftInR0, resultInR0,
            twoAddress: false);
    }

    private JitOp twoAddressInt(JitOp.IntOperation operation) nothrow @nogc {
        return intOp(operation, constantRight: false, leftInR0: false,
            resultInR0: false, twoAddress: true);
    }

    private JitOp threeAddressCompare(Comparison comparison, bool signed,
        bool constantRight) nothrow @nogc
    {
        return JitOp.make!(JitOp.Kind.cmp3)(
            JitOp.Cmp3(comparison, signed, constantRight, twoAddress: false));
    }

    private JitOp twoAddressCompare(Comparison comparison, bool signed)
        nothrow @nogc
    {
        return JitOp.make!(JitOp.Kind.cmp3)(
            JitOp.Cmp3(comparison, signed, constantRight: false,
                twoAddress: true));
    }

    private JitOp threeAddressShift(JitOp.ShiftKind kind, bool constantRight)
        nothrow @nogc
    {
        return JitOp.make!(JitOp.Kind.shift)(
            JitOp.Shift(kind, constantRight, twoAddress: false));
    }

    private JitOp twoAddressShift(JitOp.ShiftKind kind) nothrow @nogc {
        return JitOp.make!(JitOp.Kind.shift)(JitOp.Shift(kind,
            constantRight: false, twoAddress: true));
    }

    private JitOp threeAddressFloat(JitOp.FloatOperation operation,
        bool constantRight) nothrow @nogc
    {
        return registerFloat(operation, constantRight, leftInFp0: false,
            resultInFp0: false);
    }

    private JitOp registerFloat(JitOp.FloatOperation operation,
        bool constantRight, bool leftInFp0, bool resultInFp0) nothrow @nogc
    {
        return JitOp.make!(JitOp.Kind.fp3)(
            JitOp.Fp3(operation, constantRight, leftInFp0, resultInFp0));
    }

    private JitOp floatCompare(Comparison comparison, bool constantRight)
        nothrow @nogc
    {
        return JitOp.make!(JitOp.Kind.fpcmp3)(
            JitOp.FpCmp3(comparison, constantRight));
    }

    private JitOp fusedBranch(Comparison comparison, CompareKind kind,
        bool jumpWhen, bool constantRight, bool leftInR0) nothrow @nogc
    {
        return JitOp.make!(JitOp.Kind.fused)(JitOp.Fused(comparison, kind,
            jumpWhen, constantRight, leftInR0));
    }

    private JitOp intOp(JitOp.IntOperation operation, bool constantRight,
        bool leftInR0, bool resultInR0, bool twoAddress) nothrow @nogc
    {
        return JitOp.make!(JitOp.Kind.int3)(JitOp.Int3(operation, constantRight,
            leftInR0, resultInR0, twoAddress));
    }

    private JitOp.IntOperation intOperationOf(string symbol) nothrow @nogc {
        switch (symbol) {
            case "+": return JitOp.IntOperation.add;
            case "|": return JitOp.IntOperation.or;
            case "&": return JitOp.IntOperation.and;
            case "-": return JitOp.IntOperation.subtract;
            case "^": return JitOp.IntOperation.xor;
            case "*": return JitOp.IntOperation.multiply;
            default:
                internalFailure("an integer operator without a template");
        }
    }

    private JitOp.FloatOperation floatOperationOf(string symbol) nothrow @nogc {
        switch (symbol) {
            case "+": return JitOp.FloatOperation.add;
            case "-": return JitOp.FloatOperation.subtract;
            case "*": return JitOp.FloatOperation.multiply;
            case "/": return JitOp.FloatOperation.divide;
            default:
                internalFailure("a floating operator without a template");
        }
    }

    private JitOp.ShiftKind shiftKindOf(string symbol, bool arithmetic)
        nothrow @nogc
    {
        if (symbol == "<<")
            return JitOp.ShiftKind.left;
        return arithmetic
            ? JitOp.ShiftKind.arithmeticRight : JitOp.ShiftKind.logicalRight;
    }

    private Comparison comparisonOf(string symbol) nothrow @nogc {
        foreach (index, candidate; comparisonSymbols)
            if (candidate == symbol)
                return cast(Comparison) index;
        internalFailure("a comparison operator without a template");
    }

    // The instruction as it was before `specialiseHandlers`.
    private bool unspecialise(const ref JitTables tables,
        ref Instruction instruction) nothrow @nogc
    {
        const form = tables.forms.find(instruction.handler);
        if (form is null || form.plain !is form.handler)
            return true;
        if (form.isAmbiguous)
            return false;
        instruction.handler = cast(Instruction.Handler) form.general;
        foreach (field; EnumMembers!Field)
            if (form.cleared & 1 << field)
                *instruction.operandOf(field) |= indirectBit;
        return true;
    }

    private JitOp jitGet(const ref JitTables tables,
        in Instruction.Handler handler) nothrow @nogc
    {
        if (const op = handler in tables.jitTable)
            return *op;
        return JitOp.init;
    }

} else {

    package void prepareForExecution(Function*, in JitSetting, void*,
        lazy const(char)[]) pure nothrow @nogc @safe {}

    private void countCall(const(Function)*, DispatchState* = null)
        pure nothrow @nogc @safe {}

    private void countCallIfOn(const(Function)*) pure nothrow @nogc @safe {}

    version (unittest)
    package bool jitCompiled(const(Function)*) pure nothrow @nogc @safe {
        return false;
    }

}
