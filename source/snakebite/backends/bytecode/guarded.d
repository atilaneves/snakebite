module snakebite.backends.bytecode.guarded;


// Runs a compiled function while the program that has it compiles. D refuses
// some operations then that a program can do when it runs, and a function has
// one compiled form for both. So such a run uses a copy of the instructions, in
// which each of these operations has a check before it.
private:


import snakebite.backends.bytecode.vm;
import snakebite.native.value: loadSigned, loadUnsigned;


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
        // The instruction can use the pointer in the frame slot `left`.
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
    // For each instruction, the handler that it has without a check, or null.
    private Instruction.Handler[] _handlers;
    // For each instruction, the place in `_guards` of its first check.
    private uint[] _firstGuards;
    private GuardedHost* _host;
    // What the host knows the function by.
    private uint _key;

    // The copy of `compiled`, which has the checks `guards` in the order of
    // its instructions. `key` is for `GuardedHost.stop`.
    package(snakebite) static GuardedFunction* of(
        const(Function)* compiled,
        in Guard[] guards,
        in uint key,
        GuardedHost* host,
    ) {
        // `auto`: it gets its parts.
        auto result = new GuardedFunction;
        result._function = *cast(Function*) compiled;
        result._host = host;
        result._key = key;
        result._guards = guards.dup;
        result.copyCode;
        result.addGuards;
        return result;
    }

    private void copyCode() {
        const original = _function.instructions;
        _function.instructions = original.dup;
        const distance = cast(size_t) _function.instructions.ptr
            - cast(size_t) original.ptr;
        foreach (record; _function.targetWords)
            *targetWordAt(_function.instructions, record) += distance;
        _function.callSites = _function.callSites.dup;
        foreach (ref site; _function.callSites)
            site.fast = CallSite.FastCall.init;
    }

    private void addGuards() {
        const numInstructions = _function.instructions.length;
        _handlers = new Instruction.Handler[numInstructions];
        _firstGuards = new uint[numInstructions];
        foreach (i, guard; _guards) {
            // `auto`: it gets its check.
            auto instruction = &_function.instructions[guard.instruction];
            if (guard.kind == Guard.Kind.compiling) {
                ++instruction.source;
                continue;
            }
            if (instruction.handler is &checkThenRun)
                continue;
            _handlers[guard.instruction] = instruction.handler;
            _firstGuards[guard.instruction] = cast(uint) i;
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
        ubyte* frame,
    ) {
        // The position of a throw.
        active.pc = pc;
        const index = pc - _function.instructions.ptr;
        for (uint i = _firstGuards[index]; i < _guards.length; ++i) {
            const guard = _guards[i];
            if (guard.instruction != index)
                break;
            check(guard, pc, active, frame);
        }
        return _handlers[index];
    }

    private void check(
        in Guard guard,
        const(Instruction)* pc,
        const(Activation)* active,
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
                if (*cast(const(void)**) (frame + guard.left) is null)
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
    const handler = function_.checked(pc, active, frame);
    return handler(pc, active, state, frame, r0, fp0);
}
