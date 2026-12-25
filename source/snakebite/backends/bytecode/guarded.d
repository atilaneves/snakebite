module snakebite.backends.bytecode.guarded;


// Runs a compiled function while the program that has it compiles. D refuses
// some operations then that a program can do when it runs, and a function has
// one compiled form for both. So such a run uses a copy of the instructions, in
// which each of these operations has a check before it.
private:


import snakebite.backends.bytecode.vm;
import snakebite.native.value: loadSigned, loadUnsigned;
import snakebite.stack.frames: FrameStack;


// A check before one instruction of a function, for a run while the program
// compiles.
package(snakebite) struct Guard {
    package(snakebite) enum Kind : ubyte {
        // The instruction calls the function that `fact` names.
        call,
        // The instruction divides `left` by `right`.
        signedDivision,
        unsignedDivision,
        // The instruction shifts by `right` and D refuses a count that is not
        // less than the number of bits of the value.
        shift,
        // As `shift`, for one where D accepts such a count, with a result that
        // the instruction does not give. `fact` says which part of the source
        // it is.
        compoundShift,
        // The instruction can use the pointer in the frame slot `left`. D
        // refuses one that is null or has the address of a variable of a
        // function that has ended.
        pointer,
        // D refuses the operation.
        refused,
        // It is not known here whether D refuses the operation. `fact` says
        // which part of the source it is.
        unknown,
        // The instruction loads the first one of two constants: whether the
        // program compiles now. The copy loads the second one.
        compiling,
    }

    package Kind kind;
    // Whether `right` is the address of a constant and not a storage operand.
    package bool isRightConstant;
    package uint instruction;
    package uint fact;
    package size_t left;
    package size_t right;
    package size_t width;
    // The handler that the instruction has without its checks.
    private Instruction.Handler _handler;
}


// What a run needs of the compiler that starts it.
package(snakebite) struct GuardedHost {
    // The guarded copy of the function that the fact of a `call` names, or
    // null when D refuses to call it.
    package(snakebite) GuardedFunction* delegate(in uint fact) functionFor;
    // Ends the compile: the function `key` came to the operation `fact`.
    package(snakebite) void delegate(in uint key, in uint fact) stop;

    // The first activation of the run.
    private const(Activation)* _root;
}


// A copy of a compiled function with its checks.
package(snakebite) struct GuardedFunction {
    @disable this(this);

    // The VM knows the running function by the address of this field.
    private Function _function;
    static assert(_function.offsetof == 0);
    private Guard[] _guards;
    private GuardedHost* _host;
    // What the host knows the function by.
    private uint _key;

    // Makes `own` the function with the checks `guards`, which are in the order
    // of its instructions. Nothing else uses its code or the checks. `key` is
    // for `GuardedHost.stop`.
    package(snakebite) this(
        Function own,
        Guard[] guards,
        in uint key,
        GuardedHost* host,
    ) {
        _function = own;
        _guards = guards;
        _key = key;
        _host = host;
        addGuards;
    }

    // The copy of `compiled`, which the program can use too. The parameters are
    // as above.
    package(snakebite) static GuardedFunction* copyOf(
        const(Function)* compiled,
        in Guard[] guards,
        in uint key,
        GuardedHost* host,
    ) {
        // The copy changes only what `copyCode` makes its own.
        Function own = *cast(Function*) compiled;
        copyCode(own);
        return new GuardedFunction(own, guards.dup, key, host);
    }

    private static void copyCode(ref Function function_) {
        const original = function_.instructions;
        function_.instructions = original.dup;
        const distance = cast(size_t) function_.instructions.ptr
            - cast(size_t) original.ptr;
        foreach (record; function_.targetWords)
            *targetWordAt(function_.instructions, record) += distance;
        function_.callSites = function_.callSites.dup;
        foreach (ref site; function_.callSites)
            site.fast = CallSite.FastCall.init;
    }

    private void addGuards() {
        foreach (ref guard; _guards) {
            // `auto`: it gets its check.
            auto instruction = &_function.instructions[guard.instruction];
            if (guard.kind == Guard.Kind.compiling) {
                ++instruction.source;
                continue;
            }
            // Only the first check of an instruction needs its handler.
            if (instruction.handler is &checkThenRun)
                continue;
            guard._handler = instruction.handler;
            instruction.handler = &checkThenRun;
        }
    }

    package(snakebite) const(Function)* compiled() const return {
        return &_function;
    }

    // Does the checks before the instruction at `pc`, and returns the handler
    // of the instruction.
    pragma(inline, false)
    private Instruction.Handler checked(
        const(Instruction)* pc,
        Activation* active,
        const(FrameStack)* frames,
        ubyte* frame,
    ) {
        // The position of a throw.
        active.pc = pc;
        const index = cast(uint) (pc - _function.instructions.ptr);
        const first = firstGuardOf(index);
        foreach (guard; _guards[first .. $]) {
            if (guard.instruction != index)
                break;
            check(guard, pc, active, frames, frame);
        }
        return _guards[first]._handler;
    }

    // The place in `_guards` of the first check of the instruction `index`,
    // which has one.
    private size_t firstGuardOf(in uint index) const @safe @nogc nothrow pure {
        size_t start;
        size_t end = _guards.length;
        while (start < end) {
            const middle = start + (end - start) / 2;
            if (_guards[middle].instruction < index)
                start = middle + 1;
            else
                end = middle;
        }
        return start;
    }

    private void check(
        in Guard guard,
        const(Instruction)* pc,
        const(Activation)* active,
        const(FrameStack)* frames,
        ubyte* frame,
    ) {
        final switch (guard.kind) with (Guard.Kind) {
            case call:
                return checkCall(guard.fact, pc.source, active);
            case signedDivision:
                return checkDivision(
                    loadSigned(operandStorage(frame, guard.left), guard.width),
                    loadSigned(rightOf(guard, frame), guard.width),
                    guard.width,
                );
            case unsignedDivision:
                if (loadUnsigned(rightOf(guard, frame), guard.width) == 0)
                    refuse;
                return;
            case shift:
                if (isCountTooLarge(guard, frame))
                    refuse;
                return;
            case compoundShift:
                if (isCountTooLarge(guard, frame))
                    _host.stop(_key, guard.fact);
                return;
            case pointer:
                const pointer = *cast(const(void)**) (frame + guard.left);
                if (pointer is null || frames.isReleased(pointer))
                    refuse;
                return;
            case refused:
                refuse;
                return;
            case unknown:
                _host.stop(_key, guard.fact);
                return;
            case compiling:
                return;
        }
    }

    private static bool isCountTooLarge(in Guard guard, ubyte* frame) {
        return loadUnsigned(rightOf(guard, frame), guard.width)
            >= guard.width * numBitsPerByte;
    }

    private static const(ubyte)* rightOf(in Guard guard, ubyte* frame)
        @trusted
    {
        return guard.isRightConstant
            ? cast(const(ubyte)*) guard.right
            : operandStorage(frame, guard.right);
    }

    // Prepares the call of the function `fact` through the call site
    // `siteIndex`.
    private void checkCall(
        in uint fact,
        in size_t siteIndex,
        const(Activation)* active,
    ) {
        if (active.parent is null)
            _host._root = active;
        if (isTooDeep(active))
            refuse;
        // `auto`: it gets its callee.
        auto site = &_function.callSites[siteIndex];
        if (site.fast.state != CallSite.FastCall.State.unprepared)
            return;
        // Other runs can start before it returns.
        const root = _host._root;
        const callee = _host.functionFor(fact);
        _host._root = root;
        if (callee is null)
            refuse;
        site.callee = callee.compiled;
        site.prepareFast;
    }

    // Whether D refuses one more call in `active`. dmd counts the calls that
    // are in each other.
    private bool isTooDeep(const(Activation)* active) const @trusted {
        enum maxDepth = 1000;

        // So many activations need more bytes of the stack than this.
        const numBytes = cast(size_t) active - cast(size_t) _host._root;
        if (numBytes < maxDepth * Activation.sizeof)
            return false;
        size_t depth;
        for (; active.parent !is null; active = active.parent)
            ++depth;
        return depth >= maxDepth;
    }
}


private enum numBitsPerByte = 8;


private void checkDivision(in long left, in long right, in size_t width) {
    // The one quotient that the type does not have.
    const isOverflow = right == -1 && width >= int.sizeof
        && left == long.min >> (long.sizeof - width) * numBitsPerByte;
    if (right == 0 || isOverflow)
        refuse;
}


// Ends the run. No code of the program sees the exception.
private void refuse() {
    import snakebite.failure.halt: Halted;

    throw new Halted;
}


// The handler of an instruction with a check.
private const(Instruction)* checkThenRun(
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    // `auto`: the check of a call changes the function.
    auto function_ = cast(GuardedFunction*) active.function_;
    const handler = function_.checked(pc, active, state.frames, frame);
    return handler(pc, active, state, frame, r0, fp0);
}
