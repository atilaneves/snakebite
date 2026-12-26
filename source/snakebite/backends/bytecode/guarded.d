module snakebite.backends.bytecode.guarded;


// Runs a compiled function while the program that has it compiles. D refuses
// some operations then that a program can do when it runs, and a function has
// one compiled form for both. So such a run uses a copy of the instructions, in
// which each of these operations has a check before it. Most checks follow from
// the instruction. The compiler records a `Guard` for the others.
private:


import snakebite.backends.bytecode.runner: Runner;
import snakebite.backends.bytecode.vm;
import snakebite.failure.report: internalFailure;
import snakebite.language.operators.integral: CompoundRule;
import snakebite.native.value: loadSigned, loadUnsigned, storeIntegral;
import snakebite.stack.frames: FrameStack;


// What a run while the program compiles has to know of an instruction that the
// instruction does not say.
package(snakebite) struct Guard {
    package(snakebite) enum Kind : ubyte {
        // This frontend does not know if D permits the operation. `construct`
        // is what the host calls it, and `node` is where it is.
        stop,
        // As `stop`, but only when the slice at `target` is empty.
        stopIfEmpty,
        // dmd refuses the operation while it compiles.
        refused,
        // As `stop`, but only when the function takes an address in the
        // variable at `target`, which has `numBytes` bytes.
        stopIfAddressed,
        // The instruction loads the first one of two constants: whether the
        // program compiles now. The copy loads the second one.
        compiling,
        // The instruction is the first one of a compound assignment that dmd
        // computes by `rule` while it compiles.
        compound,
        // The instruction is the first one of a part that native code runs and
        // that dmd does not run while it compiles.
        skipped,
        // The instruction is the first one of an `is`, which dmd answers by
        // the contents of slices while it compiles.
        identical,
        // The instruction is the first one of a copy between the elements of two
        // slices, which can have common memory while the program compiles.
        moved,
        // As above, but only when the slice at `target` is empty.
        skippedIfEmpty,
        // The instruction is the last one of a part that native code runs after
        // the `numBefore` instructions in front of the part. dmd runs the part
        // first while it compiles.
        first,
    }

    // The right operand of a compound assignment or of an `is`, or the source of
    // a copy.
    package(snakebite) struct Operand {
        // Whether `bits` is the value itself and not its storage operand.
        package(snakebite) bool isConstant;
        package(snakebite) size_t bits;
    }

    package Kind kind;
    package ubyte construct;
    package CompoundRule rule;
    package uint instruction;
    package uint node;
    // The number of instructions of the assignment or of the part.
    package uint numInstructions;
    package uint numBefore;
    package uint numBytes;
    // What the host knows the type of the operands of an `is` by.
    package uint type;
    // The storage operand of what the assignment or the copy changes, that of
    // the left operand of the `is`, or that of the variable.
    package size_t target;
    package Operand value;
}


// What a run needs of the compiler that starts it.
package(snakebite) struct GuardedHost {
    // The guarded copy of the function that has the number `callee`
    // (`CallSite.calleeNumber`), or null when D refuses to call it.
    package(snakebite) GuardedFunction* delegate(in uint callee) functionFor;
    // Ends the compile: the function `key` came to the operation `construct`
    // at `node`.
    package(snakebite) void delegate(
        in uint key,
        in uint node,
        in ubyte construct,
    ) stopAt;
    // Ends the compile: the function `key` used memory in a way that this
    // frontend does not have.
    package(snakebite) void delegate(in uint key, in string construct) stop;
    // Calls `visit` with each pointer that the result of the function `key`,
    // at `value`, holds. `isElement` says that it is in an element of a slice.
    package(snakebite) void delegate(
        in uint key,
        ref const Run run,
        const(ubyte)* value,
        scope PointerVisitor visit,
    ) eachPointer;

    // Whether `is` of the values at `left` and `right`, in the function `key`,
    // is true while the program compiles. They have the type `Guard.type`.
    package(snakebite) bool delegate(
        in uint key,
        in uint type,
        const(ubyte)* left,
        const(ubyte)* right,
    ) areIdentical;

    package(snakebite) alias PointerVisitor =
        void delegate(const(void)* pointer, in bool isElement);

    // The run that is the innermost one now.
    private Run* _run;
    // The running activations of each run, the outermost run first.
    private Stack!(Activation*) _active;
    // The activations of each run whose storage stays until the run ends, in
    // the order of their addresses. They can have ended.
    private Stack!(Activation*) _kept;
}


// Elements that go in and out at the end. It keeps its memory.
private struct Stack(T) {
    private T[] _storage;
    private size_t _length;

    private inout(T)[] items() inout return @safe @nogc nothrow pure {
        return _storage[0 .. _length];
    }

    private void put(T item) @safe nothrow pure {
        if (_length == _storage.length) {
            enum firstCapacity = 64;
            _storage.length = _length == 0 ? firstCapacity : 2 * _length;
        }
        _storage[_length++] = item;
    }

    private void truncate(in size_t length) @safe @nogc nothrow pure {
        _length = length;
    }
}


// One execution of an expression while the program compiles, with all the calls
// in it. Storage of the run that can have an address is not used again before
// the run ends, so an address that a function keeps never refers to a different
// variable. The result can have addresses too, so the run has to live until
// nothing reads the result any more. A run can start in another one.
package(snakebite) struct Run {
    @disable this(this);
    @disable this();

    private GuardedHost* _host;
    private Runner* _runner;
    private FrameStack* _frames;
    private ubyte* _start;
    // No storage that has to stay is at this address or after it.
    private ubyte* _fresh;
    private size_t _firstActive;
    private size_t _firstKept;
    private bool _isRefused;

    package(snakebite) this(GuardedHost* host, ref Runner runner) {
        _host = host;
        _runner = &runner;
        _frames = runner.frames;
        _start = _frames.top;
        _fresh = _start;
        _firstActive = host._active.items.length;
        _firstKept = host._kept.items.length;
    }

    ~this() {
        _host._active.truncate(_firstActive);
        _host._kept.truncate(_firstKept);
        _frames.releaseTo(_start);
    }

    // Runs `function_`, which has no parameters. Its value goes to `result`.
    // False when D refuses it.
    package(snakebite) bool execute(
        ref GuardedFunction function_,
        scope void[] result,
    ) {
        // `auto`: it becomes the innermost run again.
        auto outer = _host._run;
        _host._run = &this;
        scope(exit) _host._run = outer;
        _runner.call(function_.compiled, result.ptr, /*args*/ null);
        _frames.raiseTo(_fresh);
        return !_isRefused;
    }

    // The `numBytes` bytes at `address`, which the result of the run gives. No
    // address of a guest comes from anywhere but the storage of the run, an
    // allocation or a constant, and each one was checked to be in its array.
    package(snakebite) const(ubyte)[] bytesAt(
        in ulong address,
        in size_t numBytes,
    ) const @trusted {
        import core.memory: GC;

        if (numBytes == 0)
            return null;
        const start = cast(const(ubyte)*) address;
        const end = start + numBytes;
        if (_frames.contains(start)) {
            if (start < _start || end > _frames.top)
                internalFailure("a result is not in the storage of its run");
            return start[0 .. numBytes];
        }
        const block = GC.query(cast(void*) start);
        if (block.base !is null && end > block.base + block.size)
            internalFailure("a result is not in its allocation");
        return start[0 .. numBytes];
    }

    private Activation*[] active() return {
        return _host._active.items[_firstActive .. $];
    }

    private Activation*[] kept() return {
        return _host._kept.items[_firstKept .. $];
    }

    // Makes `current` the last one of the running activations. The ones after
    // it have ended.
    private void returnTo(Activation* current) {
        // `auto`: the loop makes it shorter.
        auto running = active;
        while (running.length != 0 && running[$ - 1] !is current)
            running = running[0 .. $ - 1];
        _host._active.truncate(_firstActive + running.length);
        // The first activation is not made by a call of the guest.
        if (running.length == 0)
            _host._active.put(current);
    }
}


// The part of a frame that a variable has whose address an instruction takes by
// the name of the variable.
private struct NamedRange {
    private size_t start;
    private NamedStorage storage;

    private bool contains(in size_t offset) const @safe @nogc nothrow pure {
        // An offset before the start wraps around.
        return offset - start < storage.numBytes;
    }
}


// The checks of one instruction.
private struct Check {
    // The handler that the instruction has without its checks.
    private Instruction.Handler handler;
    // The place in the guards of the function of the first one that the
    // instruction has.
    private uint guardStart;
    private ubyte numGuards;
    // The operands that are at an address that the program computed, as a bit
    // mask of `1 << Field`.
    private ubyte places;
    // The operands that are at an address with no mark that says so, because
    // the handler has them nowhere else, as such a mask.
    private ubyte cleared;
    private Hazard hazard;
    // Whether the right operand is a value and not the place of one.
    private bool isRightConstant;
    // Whether the instruction returns a value of the frame. If not, the value
    // is at the place that the caller gave already.
    private bool isResultInFrame;
}


// A copy of a compiled function with its checks.
package(snakebite) struct GuardedFunction {
    @disable this(this);

    // The VM knows the running function by the address of this field.
    private Function _function;
    static assert(_function.offsetof == 0);
    // The checks of each instruction.
    private Check[] _checks;
    private const(Guard)[] _guards;
    // The guarded copy that each call site calls, or null before its first
    // call.
    private GuardedFunction*[] _callees;
    private NamedRange[] _named;
    private GuardedHost* _host;
    // What the host knows the function by.
    private uint _key;
    // Whether the storage of an activation can have an address.
    private bool _hasAddresses;
    // Whether the storage of the arguments of its calls can have one.
    private bool _givesAddresses;

    // What the host tells of a function.
    package(snakebite) struct Facts {
        // The guards of the function, in the order of its instructions.
        package(snakebite) const(Guard)[] guards;
        // What the host knows the function by.
        package(snakebite) uint key;
        // Whether its result can hold a pointer.
        package(snakebite) bool givesPointers;
    }

    // Makes `own` the function with the checks that its instructions and
    // `facts` ask for. Nothing else uses its code.
    package(snakebite) this(Function own, in Facts facts, GuardedHost* host) {
        _function = own;
        _guards = facts.guards;
        _key = facts.key;
        _host = host;
        // The JIT makes code from the instructions, with no checks.
        _function.keepInterpreted;
        _callees = new GuardedFunction*[_function.callSites.length];
        orderAsSource;
        addChecks(facts.givesPointers);
    }

    // The copy of `compiled`, which the program can use too. The parameters are
    // as above.
    package(snakebite) static GuardedFunction* copyOf(
        const(Function)* compiled,
        in Facts facts,
        GuardedHost* host,
    ) {
        // The copy changes only its instructions.
        // `auto`: it gets them.
        auto own = *cast(Function*) compiled;
        own.instructions = compiled.instructions.dup;
        const distance = cast(size_t) own.instructions.ptr
            - cast(size_t) compiled.instructions.ptr;
        foreach (record; own.targetWords)
            *targetWordAt(own.instructions, record) += distance;
        return new GuardedFunction(own, facts, host);
    }

    // Gives the parts of each expression the order that dmd has while it
    // compiles.
    private void orderAsSource() {
        import std.algorithm.searching: any;

        // Most functions have the right order.
        if (!_guards.any!(guard => guard.kind == Guard.Kind.first))
            return;
        // The program uses the ones of the function too.
        _function.targetWords = _function.targetWords.dup;
        // `auto`: they move with their instructions.
        auto guards = _guards.dup;
        // An expression in another one has its guard before the guard of that
        // one, and all its code moves with a part of that one.
        foreach (i; 0 .. guards.length)
            if (guards[i].kind == Guard.Kind.first)
                putFirst(guards[i], guards[0 .. i]);
        _guards = guards;
    }

    // Exchanges the part that `moved` is for with the code in front of it. The
    // guards `before` are of the code up to there.
    private void putFirst(in Guard moved, scope Guard[] before) {
        import std.algorithm.mutation: bringToFront;
        import std.algorithm.searching: countUntil;

        const end = moved.instruction + 1;
        const middle = end - moved.numInstructions;
        const start = middle - moved.numBefore;
        // Where the instruction at `index` goes.
        uint placeOf(in uint index) {
            return index < middle
                ? index + moved.numInstructions
                : index - moved.numBefore;
        }
        const instructions = _function.instructions.ptr;
        foreach (ref record; _function.targetWords) {
            if (record.instruction < start || record.instruction >= end)
                continue;
            // `auto`: it gets the target.
            auto target = targetWordAt(_function.instructions, record);
            const index = cast(uint)
                (cast(const(Instruction)*) *target - instructions);
            // A jump to the end of its part stays in that part.
            const isLater = record.instruction < middle;
            const newIndex = isLater
                ? index + moved.numInstructions
                : index - moved.numBefore;
            *target = cast(size_t) (instructions + newIndex);
            record.instruction = placeOf(record.instruction);
        }
        bringToFront(
            _function.instructions[start .. middle],
            _function.instructions[middle .. end],
        );

        const numOutside = before.countUntil!(
            guard => guard.instruction >= start
        );
        if (numOutside < 0)
            return;
        // `auto`: they change places.
        auto inside = before[numOutside .. $];
        const numLater =
            inside.countUntil!(guard => guard.instruction >= middle);
        foreach (ref guard; inside)
            guard.instruction = placeOf(guard.instruction);
        if (numLater > 0)
            bringToFront(inside[0 .. numLater], inside[numLater .. $]);
    }

    private void addChecks(in bool givesPointers) {
        const forms = handlerForms;
        _checks = new Check[_function.instructions.length];
        // `auto`: the loop takes the guards of each instruction from it.
        auto guards = _guards;
        Guard[] active;
        foreach (index, ref instruction; _function.instructions) {
            const form = forms.find(instruction.handler);
            if (form is null || form.isAmbiguous)
                internalFailure("the VM does not know what a handler does");
            Check check = {
                handler: cast(Instruction.Handler) form.plain,
                places: placesOf(instruction, *form),
                cleared: form.cleared,
                hazard: form.hazard,
                isRightConstant: !(form.storage & 1 << Field.right),
                isResultInFrame: form.general is &opReturn,
            };
            if (form.hazard == Hazard.address)
                noteAddress(instruction, *form);
            if (form.hazard == Hazard.address
                    || (form.hazard == Hazard.return_ && !givesPointers))
                check.hazard = Hazard.none;
            check.guardStart = cast(uint) active.length;
            for (; guards.length != 0 && guards[0].instruction == index;
                    guards = guards[1 .. $])
                if (isActive(guards[0], instruction, index))
                    active ~= guards[0];
            check.numGuards = cast(ubyte) (active.length - check.guardStart);
            _checks[index] = check;
            instruction.handler = checkingHandler(check);
        }
        _guards = active;
    }

    // Whether a run has to do something for `guard` at `instruction`, which has
    // the place `index`. A guard for a constant changes the instruction here.
    private bool isActive(
        in Guard guard,
        ref Instruction instruction,
        in size_t index,
    ) const {
        final switch (guard.kind) with (Guard.Kind) {
            case first:
                // `orderAsSource` did it.
                return false;
            case compiling:
                ++instruction.source;
                return false;
            case stopIfAddressed:
                return hasAddressIn(guard, index);
            case stop, refused, stopIfEmpty, compound, skipped, skippedIfEmpty,
                    identical, moved:
                return true;
        }
    }

    // Whether an instruction takes an address in the variable of `guard`. The
    // first `numChecked` instructions have their check already.
    private bool hasAddressIn(in Guard guard, in size_t numChecked) const {
        foreach (i, ref instruction; _function.instructions) {
            const form = handlerForms.find(
                i < numChecked ? _checks[i].handler : instruction.handler,
            );
            const isInFrame = form !is null && form.hazard == Hazard.address
                && instruction.source.isFrameOperand
                && !(form.cleared & 1 << Field.source);
            if (isInFrame && instruction.source - guard.target < guard.numBytes)
                return true;
        }
        return false;
    }

    private static Instruction.Handler checkingHandler(in Check check) {
        const isOnlyPlace = check.numGuards == 0 && check.hazard == Hazard.none;
        if (!isOnlyPlace)
            return &checkThenRun;
        switch (check.places) {
            case 0:
                return cast(Instruction.Handler) check.handler;
            static foreach (field; [
                Field.destination, Field.source, Field.right,
            ])
                case 1 << field:
                    return &checkPlaceThenRun!field;
            default:
                return &checkThenRun;
        }
    }

    // The operands of `instruction`, which has the form `form`, that are at an
    // address that the program computed. The addresses of the call windows and
    // of the place of the result are of the VM.
    private ubyte placesOf(in Instruction instruction, in HandlerForm form) {
        ubyte places;
        // A run refuses it in any case, and its result has no place.
        if (form.hazard == Hazard.nativeCall)
            return places;
        foreach (field; [Field.destination, Field.source, Field.right]) {
            const bit = 1 << field;
            const operand = *instruction.operandOf(field);
            const isIndirect = (form.storage & bit)
                && ((form.cleared & bit) || !operand.isFrameOperand);
            if (!isIndirect)
                continue;
            const slot = operand.addressSlotOf;
            if (slot != _function.windowSlot
                    && slot != _function.returnPlace.offset)
                places |= bit;
        }
        return places;
    }

    // Notes what the address that `instruction` writes is of.
    private void noteAddress(in Instruction instruction, in HandlerForm form) {
        const isInFrame = instruction.source.isFrameOperand
            && !(form.cleared & 1 << Field.source);
        if (!isInFrame) {
            const slot = instruction.source.addressSlotOf;
            _givesAddresses =
                _givesAddresses || slot == _function.windowSlot;
            // The storage is of the function that called this one.
            if (slot == _function.returnPlace.offset)
                internalFailure(
                    "a function takes the address of the place of its result",
                );
            return;
        }
        _hasAddresses = true;
        const storage = NamedStorage.of(instruction);
        if (!storage.isNone)
            _named ~= NamedRange(instruction.source, storage);
    }

    package(snakebite) const(Function)* compiled() const return {
        return &_function;
    }

    pragma(inline, true)
    private ref const(Check) checkAt(const(Instruction)* pc) const return {
        return _checks[pc - _function.instructions.ptr];
    }

    // What the run does at an instruction with a check.
    private enum Outcome {
        permitted,
        refused,
    }

    // Does the checks `check` of the instruction at `pc`.
    pragma(inline, false)
    private Outcome outcomeOf(
        in Check check,
        const(Instruction)* pc,
        Activation* active,
        ubyte* frame,
    ) {
        foreach (field; [Field.destination, Field.source, Field.right])
            if (check.places & 1 << field) {
                const operand = *(*pc).operandOf(field);
                if (outcomeAt(operand, active, frame) == Outcome.refused)
                    return Outcome.refused;
            }
        final switch (check.hazard) with (Hazard) {
            case signedDivision:
                return isDivision(
                    loadSigned(
                        storageOf(check, Field.source, pc, frame),
                        pc.width,
                    ),
                    loadSigned(rightOf(check, pc, frame), pc.width),
                    pc.width,
                );
            case unsignedDivision:
                return loadUnsigned(rightOf(check, pc, frame), pc.width) == 0
                    ? Outcome.refused
                    : Outcome.permitted;
            case shift:
                // D converts the count to `int` before the shift.
                return loadUnsigned(rightOf(check, pc, frame), int.sizeof)
                        >= pc.width * numBitsPerByte
                    ? Outcome.refused
                    : Outcome.permitted;
            case assertion:
                return loadUnsigned(
                        storageOf(check, Field.destination, pc, frame),
                        pc.width,
                    ) == 0
                    ? Outcome.refused
                    : Outcome.permitted;
            case return_:
                return outcomeOfResult(check, pc, active, frame);
            case nativeCall:
                // D has no source of a native function to run. The only ones
                // here are those of druntime that report a failed check.
                return Outcome.refused;
            case none, windowCall, address:
                return Outcome.permitted;
        }
    }

    // Whether the slice that `guard` is for has no elements.
    private static bool isEmpty(in Guard guard, ubyte* frame) {
        import snakebite.native.value: arrayLengthOffset;

        const slice = operandStorage(frame, guard.target);
        return *cast(const(size_t)*) (slice + arrayLengthOffset) == 0;
    }

    private static const(ubyte)* rightOf(
        in Check check,
        const(Instruction)* pc,
        ubyte* frame,
    ) {
        return check.isRightConstant
            ? cast(const(ubyte)*) pc.sourceWidth
            : storageOf(check, Field.right, pc, frame);
    }

    // Where the operand `field` is.
    private static const(ubyte)* storageOf(
        in Check check,
        in Field field,
        const(Instruction)* pc,
        ubyte* frame,
    ) {
        const operand = *(*pc).operandOf(field);
        const isCleared = (check.cleared & 1 << field) != 0;
        return operandStorage(
            frame,
            isCleared ? operand | indirectBit : operand,
        );
    }

    private static Outcome isDivision(
        in long left,
        in long right,
        in size_t width,
    ) {
        // The one quotient that the type does not have.
        const isOverflow = right == -1 && width >= int.sizeof
            && left == long.min >> (long.sizeof - width) * numBitsPerByte;
        return right == 0 || isOverflow ? Outcome.refused : Outcome.permitted;
    }

    // Whether D permits the use of the address in the frame slot that the
    // operand `operand` names.
    pragma(inline, true)
    private Outcome outcomeAt(
        in size_t operand,
        Activation* active,
        ubyte* frame,
    ) {
        const pointer = *cast(const(ubyte)**) (frame + operand.addressSlotOf);
        if (pointer is null)
            return Outcome.refused;
        const address = pointer + cast(uint) operand;
        // Most addresses are in an array or in the function that runs.
        const isKnown = !_host._run._frames.contains(address)
            || cast(size_t) address - cast(size_t) frame < _function.frameSize;
        return isKnown
            ? Outcome.permitted
            : outcomeInOther(address, active, Use.access);
    }

    private enum Use {
        access,
        // The function returns the address.
        return_,
        // As above, in an element of an array.
        returnInElement,
    }

    // Whether D permits the use `use` of `address`, which is in the frame stack
    // and, for an access, not in the frame of `active`, which runs.
    pragma(inline, false)
    private Outcome outcomeInOther(
        const(ubyte)* address,
        Activation* active,
        in Use use,
    ) {
        import std.algorithm.searching: canFind;
        import std.range: assumeSorted;

        // `auto`: it gets the activation.
        auto run = _host._run;
        run.returnTo(active);
        // `auto`: the elements are pointers to what the VM changes.
        auto running = run.active;
        foreach_reverse (i, activation; running) {
            const offset =
                cast(size_t) address - cast(size_t) activation.frame;
            if (offset >= activation.function_.frameSize)
                continue;
            const named = guardedOf(activation).namedAt(offset);
            if (named.isNone)
                return Outcome.permitted;
            const isOwn = activation is active;
            if (use != Use.access)
                return isOwn ? returned(named, use) : Outcome.permitted;
            // dmd finds the variable by its name, in the last call.
            const isHidden = running[i + 1 .. $]
                .canFind!(later => later.function_ is activation.function_);
            if (isHidden)
                _host.stop(_key, "a pointer to a variable of an earlier call "
                    ~ "of a function that runs again, at compile time");
            return Outcome.permitted;
        }

        const numBefore = run.kept
            .assumeSorted!((a, b) => cast(size_t) a < cast(size_t) b)
            .lowerBound(cast(Activation*) address)
            .length;
        if (numBefore != 0) {
            const owner = run.kept[numBefore - 1];
            const offset = cast(size_t) address - cast(size_t) owner.frame;
            if (offset < owner.function_.frameSize) {
                const isRunning = running
                    .canFind!(later => later.function_ is owner.function_);
                return outcomeInEnded(
                    *guardedOf(owner),
                    offset,
                    isRunning,
                    use,
                );
            }
        }
        _host.stop(_key, "the address of a temporary at compile time");
        return Outcome.refused;
    }

    // As above, for the address at `offset` in the frame of a call of `owner`
    // that has ended. `isRunning` says that another call of it runs.
    private Outcome outcomeInEnded(
        ref const GuardedFunction owner,
        in size_t offset,
        in bool isRunning,
        in Use use,
    ) {
        const named = owner.namedAt(offset);
        if (named.isNone) {
            // dmd can give the parameter the array of the caller.
            if (owner.isInParameter(offset))
                _host.stop(_key, "a pointer into a parameter of a function "
                    ~ "that has ended, at compile time");
            return Outcome.permitted;
        }
        if (use != Use.access)
            return returned(named, use);
        if (named.isAggregate || isRunning)
            _host.stop(_key, "a pointer to a variable of a function that has "
                ~ "ended, at compile time");
        return Outcome.refused;
    }

    // What D does with the return of the address of a variable of a call that
    // ends or has ended, when a function took it by the name of the variable.
    private Outcome returned(in NamedStorage named, in Use use) {
        // dmd permits an address in a variable but not that of the whole one,
        // and both can be one address.
        if (named.isAggregate || use == Use.returnInElement)
            _host.stop(_key, "the return of a pointer to a variable of a "
                ~ "function that ends, at compile time");
        return Outcome.refused;
    }

    private Outcome outcomeOfResult(
        in Check check,
        const(Instruction)* pc,
        Activation* active,
        ubyte* frame,
    ) {
        const value = check.isResultInFrame
            ? storageOf(check, Field.source, pc, frame)
            : cast(const(ubyte)*) active.returnPlace;
        Outcome outcome;
        void visit(const(void)* pointer, in bool isElement) {
            const isOther = pointer is null
                || !_host._run._frames.contains(pointer);
            if (isOther || outcome == Outcome.refused)
                return;
            outcome = outcomeInOther(
                cast(const(ubyte)*) pointer,
                active,
                isElement ? Use.returnInElement : Use.return_,
            );
        }
        _host.eachPointer(_key, *_host._run, value, &visit);
        return outcome;
    }

    private static inout(GuardedFunction)* guardedOf(
        inout(Activation)* activation,
    ) {
        return cast(inout(GuardedFunction)*) activation.function_;
    }

    // The variable whose storage has the byte `offset` of the frame, if an
    // instruction takes its address by its name.
    private NamedStorage namedAt(in size_t offset) const {
        foreach (range; _named)
            if (range.contains(offset))
                return range.storage;
        return NamedStorage.init;
    }

    private bool isInParameter(in size_t offset) const {
        import std.algorithm.searching: any;
        import std.range: zip;

        return zip(
            _function.parameterOffsets,
            _function.signature.parameters,
        ).any!(parameter => offset - parameter[0] < parameter[1].size);
    }

    // Does the call at `pc` of `active`, or returns null when D refuses it. The
    // called function gets a frame where no storage is that has to stay.
    private const(Instruction)* called(
        const(Instruction)* pc,
        Activation* active,
        DispatchState* state,
        ubyte* frame,
    ) {
        import core.stdc.string: memcpy;
        import std.algorithm.comparison: max;

        // dmd refuses a call when this many are in each other.
        enum maxDepth = 1000;

        // `auto`: it gets the activation.
        auto run = _host._run;
        run.returnTo(active);
        const site = &_function.callSites[pc.source];
        const base = *cast(ubyte**) (frame + site.windowSlot);
        const windowsEnd = base + _function.windowBytes;
        // `auto`: it runs.
        auto callee = _callees[pc.source];
        if (callee is null) {
            callee = calleeOf(*site, active, state, windowsEnd);
            if (callee is null)
                return null;
            _callees[pc.source] = callee;
        }
        if (run.active.length > maxDepth)
            return null;

        const facts = &callee._function.windowFacts;
        const written = base + site.windowDisp;
        const stays = callee._hasAddresses || _givesAddresses;
        // The next arguments go to the window, so what stays cannot be there.
        const canUseWindow = !stays && written >= run._fresh
            && callee._function.activationAlignment <= site.windowAlignment;
        const scratchSize = site.windowDisp - site.windowScratch;
        const place = canUseWindow
            ? written
            : alignedUp(
                max(run._fresh, windowsEnd) + scratchSize,
                facts.alignment,
            );
        // The VM changes it.
        auto activation = cast(Activation*) place;
        const end = place + facts.reachBytes;
        if (!state.frames.hasSpaceTo(end))
            _host.stop(_key, "so much storage of calls at compile time");
        if (!canUseWindow) {
            state.frames.commitTo(cast(ubyte*) end);
            const start = alignedUp(
                written + Activation.sizeof,
                site.windowAlignment,
            );
            memcpy(
                cast(ubyte*) place + facts.frameOffset,
                start,
                base + site.windowEnd - start,
            );
        }
        if (stays) {
            run._fresh =
                cast(ubyte*) alignedUp(end, FrameStack.topAlignment);
            _host._kept.put(activation);
        }
        _host._active.put(activation);
        return enterActivation(
            pc,
            active,
            state,
            frame,
            &callee._function,
            *facts,
            activation,
            cast(ubyte*) place - scratchSize,
        );
    }

    // The function that `site` calls, for its first call. `windowsEnd` is the
    // end of the storage of `active`.
    pragma(inline, false)
    private GuardedFunction* calleeOf(
        in CallSite site,
        Activation* active,
        DispatchState* state,
        const(ubyte)* windowsEnd,
    ) {
        import std.algorithm.comparison: max;

        // The compiler can start another run now, which gets its storage after
        // that of this one.
        state.current = active;
        const mark = state.frames.mark;
        const fresh = cast(const(ubyte)*) _host._run._fresh;
        state.frames.raiseTo(cast(ubyte*) max(fresh, windowsEnd));
        // `auto`: it runs.
        auto callee = _host.functionFor(site.calleeNumber);
        state.frames.release(mark);
        if (callee !is null && !callee._function.windowCallable)
            internalFailure("a call window cannot hold the called function");
        return callee;
    }

    // Does what the guards of the instruction at `pc` say. Returns the
    // instruction that the run goes on with, `pc` when they permit this one, or
    // null when D refuses it.
    pragma(inline, false)
    private const(Instruction)* afterGuards(
        in Check check,
        const(Instruction)* pc,
        Activation* active,
        ubyte* frame,
    ) {
        const end = check.guardStart + check.numGuards;
        foreach (ref guard; _guards[check.guardStart .. end]) {
            const next = afterGuard(guard, pc, active, frame);
            if (next !is pc)
                return next;
        }
        return pc;
    }

    // As above, for one guard.
    private const(Instruction)* afterGuard(
        ref const Guard guard,
        const(Instruction)* pc,
        Activation* active,
        ubyte* frame,
    ) {
        const(Instruction)* stopped() {
            _host.stopAt(_key, guard.node, guard.construct);
            return null;
        }

        final switch (guard.kind) with (Guard.Kind) {
            case stop, stopIfAddressed:
                return stopped;
            case stopIfEmpty:
                return isEmpty(guard, frame) ? stopped : pc;
            case refused:
                return null;
            case compound:
                return assigned(guard, pc, active, frame);
            case identical:
                return compared(guard, pc, active, frame);
            case moved:
                return this.moved(guard, pc, active, frame);
            case skippedIfEmpty:
                return isEmpty(guard, frame) ? pc + guard.numInstructions : pc;
            case skipped:
                return pc + guard.numInstructions;
            case compiling, first:
                internalFailure("a run has a guard that is not for it");
        }
    }

    // Does the compound assignment at `pc`, which has the guard `guard`, and
    // returns the instruction after it, or null when D refuses it.
    private const(Instruction)* assigned(
        in Guard guard,
        const(Instruction)* pc,
        Activation* active,
        ubyte* frame,
    ) {
        const isRefused = isRefusedAt(guard.target, active, frame)
            || (!guard.value.isConstant
                && isRefusedAt(guard.value.bits, active, frame));
        if (isRefused)
            return null;
        // `auto`: it gets the result.
        auto target = operandStorage(frame, guard.target);
        const left = extended(target, guard.rule.target);
        const right = guard.value.isConstant
            ? guard.value.bits
            : extended(
                operandStorage(frame, guard.value.bits),
                guard.rule.value,
            );
        ulong result;
        if (!guard.rule.compute(left, right, result))
            return null;
        storeIntegral(target, result, guard.rule.target.size);
        return pc + guard.numInstructions;
    }

    // Does the `is` at `pc`, which has the guard `guard`, and returns the
    // instruction after it, or null when D refuses it. The answer replaces the
    // first byte of the left operand.
    private const(Instruction)* compared(
        in Guard guard,
        const(Instruction)* pc,
        Activation* active,
        ubyte* frame,
    ) {
        const right = guard.value.bits;
        if (isRefusedAt(guard.target, active, frame)
                || isRefusedAt(right, active, frame))
            return null;
        // `auto`: it gets the answer.
        auto left = operandStorage(frame, guard.target);
        *cast(bool*) left = _host.areIdentical(
            _key,
            guard.type,
            left,
            operandStorage(frame, right),
        );
        return pc + guard.numInstructions;
    }

    // Does the copy at `pc`, which has the guard `guard`, when the slices have
    // common memory. Returns the instruction after it, `pc` when they have none,
    // or null when D refuses it.
    private const(Instruction)* moved(
        in Guard guard,
        const(Instruction)* pc,
        Activation* active,
        ubyte* frame,
    ) {
        import core.stdc.string: memmove;

        const source = guard.value.bits;
        if (isRefusedAt(guard.target, active, frame)
                || isRefusedAt(source, active, frame))
            return null;
        // `auto`: it gets the elements.
        auto to = *cast(ubyte[]*) operandStorage(frame, guard.target);
        const from = *cast(const(ubyte)[]*) operandStorage(frame, source);
        const numBytes = to.length * guard.numBytes;
        const isApart = to.ptr >= from.ptr + numBytes
            || from.ptr >= to.ptr + numBytes;
        if (to.length != from.length || isApart)
            return pc;
        memmove(to.ptr, from.ptr, numBytes);
        return pc + guard.numInstructions;
    }

    private bool isRefusedAt(
        in size_t operand,
        Activation* active,
        ubyte* frame,
    ) {
        return !operand.isFrameOperand
            && outcomeAt(operand, active, frame) == Outcome.refused;
    }

    private static ulong extended(
        const(ubyte)* place,
        in CompoundRule.Operand type,
    ) {
        return type.isUnsigned
            ? loadUnsigned(place, type.size)
            : loadSigned(place, type.size);
    }

    // Ends the run: D refuses it.
    private const(Instruction)* refuse(
        Activation* active,
        DispatchState* state,
    ) {
        _host._run._isRefused = true;
        return endDispatch(active, state);
    }
}


private enum numBitsPerByte = 8;


private const(ubyte)* alignedUp(
    const(ubyte)* address,
    in size_t alignment,
) @trusted @nogc nothrow pure {
    const mask = alignment - 1;
    return cast(const(ubyte)*) ((cast(size_t) address + mask) & ~mask);
}


// The handler of an instruction whose one check is that of the address of its
// operand `field`.
private const(Instruction)* checkPlaceThenRun(Field field)(
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    // `auto`: it can end the run.
    auto function_ = cast(GuardedFunction*) active.function_;
    const operand = *(*pc).operandOf(field);
    if (function_.outcomeAt(operand, active, frame)
            == GuardedFunction.Outcome.refused)
        return function_.refuse(active, state);
    return function_.checkAt(pc).handler(pc, active, state, frame, r0, fp0);
}


// The handler of another instruction with a check.
private const(Instruction)* checkThenRun(
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    // `auto`: a call changes the function.
    auto function_ = cast(GuardedFunction*) active.function_;
    const check = &function_.checkAt(pc);
    if (check.numGuards != 0) {
        const next = function_.afterGuards(*check, pc, active, frame);
        if (next is null)
            return function_.refuse(active, state);
        if (next !is pc)
            return next.handler(next, active, state, frame, r0, fp0);
    }
    const isPlainCall =
        check.hazard == Hazard.windowCall && check.places == 0;
    if (!isPlainCall && function_.outcomeOf(*check, pc, active, frame)
            == GuardedFunction.Outcome.refused)
        return function_.refuse(active, state);
    if (check.hazard != Hazard.windowCall)
        return check.handler(pc, active, state, frame, r0, fp0);
    const first = function_.called(pc, active, state, frame);
    return first is null ? function_.refuse(active, state) : first;
}
