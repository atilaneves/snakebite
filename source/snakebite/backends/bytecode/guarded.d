module snakebite.backends.bytecode.guarded;


// Runs a compiled function while the program that has it compiles. D refuses
// some operations then that a program can do when it runs, and a function has
// one compiled form for both. So such a run uses a copy of the instructions, in
// which each of these operations has a check before it. Most checks follow from
// the instruction. The compiler records a `Guard` for the others.
private:


import snakebite.backends.bytecode.addresses: AddressSet;
import snakebite.backends.bytecode.homes;
import snakebite.backends.bytecode.positions;
import snakebite.backends.bytecode.runner: Runner;
import snakebite.backends.bytecode.vm;
import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.failure.report: internalFailure;
import snakebite.language.operators.integral:
    CompoundRule, numBitsPerByte;
import snakebite.native.value: loadSigned, loadUnsigned, storeIntegral;
import snakebite.stack.frames: FrameStack, ReturnPlace;
import std.algorithm.comparison: max;
import std.algorithm.iteration: filter;
import std.algorithm.searching: any, find;
import std.array: array;
import std.traits: EnumMembers;
import std.typecons: Flag, Nullable;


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
        // The declaration of the struct or the static array at `target`, which
        // has `numBytes` bytes, starts here. Another iteration of a loop can
        // come to it again, and dmd makes a new one each time.
        renewed,
        // The variable at `target`, which has `numBytes` bytes, has a part in
        // a `shared_` of the same function.
        holder,
        // The static array at `target`, which has `numBytes` bytes, gets
        // another one here. Native code copies the elements. In dmd the two are
        // one array while it compiles.
        shared_,
        // The function returns a static array here.
        returned,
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
        // The instruction is the first one of a copy between the elements of
        // two slices. Structs can have common memory while the program
        // compiles, and `result` is then the slice at `target` after the copy.
        moved,
        // As above, but only when the slice at `target` is empty.
        skippedIfEmpty,
        // The instruction is the last one of a part that native code runs after
        // the `numBefore` instructions in front of the part. dmd runs the part
        // first while it compiles.
        first,
        // The declaration of the variable at `target`, which the program takes
        // by its name, starts here.
        declared,
        // As above, and it has its value here.
        initialised,
        // The function returns the `ref` parameter that has its argument at
        // `target`, by `ref`.
        reference,
        // A function gets the address of the temporary at `target`, which has
        // `numBytes` bytes. It can have an address from an earlier value.
        temporary,
        // The function returns its `this`, whose address is at `target`, by
        // `ref`.
        object,
        // The next instruction gives the struct that the pointer at `target`
        // refers to a new value. dmd refuses that for the address of a `this`.
        whole,
        // The instruction compares the pointers at `target` and `value`, which
        // refer to `numBytes` bytes. For dmd two pointers to fields are equal
        // while it compiles when the fields have equal values.
        pointers,
        // The instruction compares the pointers to structs at `target` and
        // `value`. For dmd the address of a `this` that is a field of a struct
        // is a pointer to that field, and the address of another `this` is not
        // a pointer to the variable or to the element that it is.
        objects,
        // The instruction compares values that have pointers in them.
        valuesWithPointers,
        // The copy of the code puts the word at `target` in the frame slot
        // `value`, where the instruction can read it.
        loaded,
        // The guard reads an address that is in a variable with a home.
        hidden,
        // The run of an expression starts.
        entered,
    }

    // The right operand of a compound assignment or of an `is`, or the source
    // of a copy.
    package(snakebite) struct Operand {
        // Whether `bits` is the value itself and not its storage operand.
        package(snakebite) bool isConstant;
        package(snakebite) size_t bits;
    }

    // The value of a copy between the elements of two slices.
    package(snakebite) enum Result : ubyte {
        // The program does not use it.
        none,
        // New elements.
        copy,
        // The elements of the source.
        source,
    }

    // Where the array is that a `shared_` or a `returned` is of.
    package(snakebite) enum Source : ubyte {
        // Nothing else has it.
        new_,
        // At the operand `value`.
        place,
        // It is the elements of the slice at `value`.
        slice,
        // The call that is the instruction of the guard returns it.
        call,
    }

    // What a `shared_` or a `returned` says of its array.
    package(snakebite) struct Array {
        package(snakebite) Source source;
        // Whether the elements are structs. dmd then gives the target the
        // elements, and the target stays another array.
        package(snakebite) bool hasStructs;
        // Whether the array is all of a variable that the source names, and
        // whether the target is. A variable in the frame then has a home.
        package(snakebite) bool isVariable;
        package(snakebite) bool isTargetVariable;
    }

    package Kind kind;
    package Result result;
    package bool isOfStructs;
    package Array array;
    package ubyte construct;
    package CompoundRule rule;
    package uint instruction;
    package uint node;
    // The number of instructions of the assignment or of the part.
    package uint numInstructions;
    package uint numBefore;
    package uint numBytes;
    // The number of elements of a static array.
    package uint numElements;
    // What the host knows the type of the operands of an `is` by.
    package uint type;
    // The storage operand of what the assignment or the copy changes, that of
    // the left operand of the `is`, or that of the variable.
    package size_t target;
    package Operand value;
    // What a run knows the variable at `target` by.
    package uint variable;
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
    private Positions _positions;
    // The addresses of fields that the runs took.
    private AddressSet _fields;

    private Homes _homes;

    // Whether a call that runs, or that ended, has a position or a home.
    pragma(inline, true)
    private bool hasPlaces() const {
        return _positions.hasSaved || _homes.hasHomes;
    }

    // The homes, when the call of `frame` runs and each later one has ended.
    private ref Homes homesIn(const(ubyte)* frame) return {
        _homes.endAfter(frame);
        return _homes;
    }

    // The positions, when the call of `frame` runs and each later one ended.
    private ref Positions positionsIn(const(ubyte)* frame) return {
        _positions.endAfter(frame);
        return _positions;
    }

    // Makes `run` the innermost run, and returns the one that was.
    private Run* exchangeRun(Run* run) {
        // `auto`: it becomes the innermost run again.
        auto outer = _run;
        _run = run;
        return outer;
    }

    private ref Run run() return {
        return *_run;
    }

    // D refuses the innermost run.
    private void refuse() {
        _run.refuse;
    }

    // As `Run.unusedAfter`, for the innermost run.
    private const(ubyte)* unusedAfter(const(ubyte)* address) const {
        return _run.unusedAfter(address);
    }

    // The running activations after the first `numBefore` ones.
    private Activation*[] activationsFrom(in size_t numBefore) return {
        return _active.items[numBefore .. $];
    }

    private void enter(Activation* activation) {
        _active.put(activation);
    }

    // The activations after the first `numBefore` ones have ended.
    private void endActivationsFrom(in size_t numBefore) {
        _active.truncate(numBefore);
    }

    // The number of a variable of `function_` that the program takes by its
    // name.
    private uint numberFor(
        const(GuardedFunction)* function_,
        in bool isReference,
        in size_t offset,
        in size_t home,
    ) {
        return _positions.add(function_, isReference, offset, home);
    }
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
    private bool _isRefused;

    package(snakebite) this(GuardedHost* host, ref Runner runner) {
        _host = host;
        _runner = &runner;
        _frames = runner.frames;
        _start = _frames.top;
        _fresh = _start;
        _firstActive = host._active.items.length;
    }

    ~this() {
        _host.endActivationsFrom(_firstActive);
        _host.positionsIn(_start);
        _host.homesIn(_start);
        if (_firstActive == 0) {
            _host._homes.clear;
            _host._fields.clear;
        }
        _frames.releaseTo(_start);
    }

    // Runs `function_`, which has no parameters. Its value goes to `result`.
    // False when D refuses it.
    package(snakebite) bool execute(
        ref GuardedFunction function_,
        scope void[] result,
    ) {
        // `auto`: it becomes the innermost run again.
        auto outer = _host.exchangeRun(&this);
        scope(exit) _host.exchangeRun(outer);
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
        return _host.activationsFrom(_firstActive);
    }

    private size_t numActive() {
        return active.length;
    }

    private void enter(Activation* activation) {
        _host.enter(activation);
    }

    // Whether the array at `array` is in the storage of a call and does not
    // stay after it.
    private bool isLeft(const(ubyte)* array) const {
        return _frames.contains(array) && isUnusedFrom(array);
    }

    // Whether no storage that has to stay is at `address` or after it.
    private bool isUnusedFrom(const(ubyte)* address) const {
        return address >= _fresh;
    }

    // The first address from `address` on where no storage is that has to stay.
    private const(ubyte)* unusedAfter(const(ubyte)* address) const {
        const fresh = cast(const(ubyte)*) _fresh;
        return max(fresh, address);
    }

    // The storage up to `end` has to stay.
    private void keepTo(const(ubyte)* end) {
        _fresh = cast(ubyte*) alignedUp(end, FrameStack.topAlignment);
    }

    // Something from before the call that runs has the array at `array`. `end`
    // is the end of the storage of that call.
    private void keepArray(const(ubyte)* array, const(ubyte)* end) {
        if (isLeft(array))
            keepTo(end);
    }

    private void refuse() {
        _isRefused = true;
    }

    // Makes `current` the last one of the running activations. The ones after
    // it have ended.
    private void returnTo(Activation* current) {
        // `auto`: the loop makes it shorter.
        auto running = active;
        while (running.length != 0 && running[$ - 1] !is current)
            running = running[0 .. $ - 1];
        _host.endActivationsFrom(_firstActive + running.length);
        // The first activation is not made by a call of the guest.
        if (running.length == 0)
            _host.enter(current);
    }
}


// A variable of a function that the program takes by its name.
private struct NamedVariable {
    // Where the frame has it.
    private size_t offset;
    // What the table of positions knows it by.
    private uint number;
}


// A variable of a function that an instruction gets to through its home.
private struct HomedVariable {
    // Where the frame has it.
    private size_t offset;
    private uint numBytes;
    // Where the frame has its home.
    private size_t home;
    // Whether it is a parameter, which can get the array of its argument.
    private bool isParameter;
}


// A parameter that a call has to look at.
private struct CheckedParameter {
    private size_t offset;
    private bool isReference;
    // The number of the variable, when the program takes it by its name.
    private Nullable!uint number;
}


private enum numFields = Field.max + 1;

// Each operand can need a slot for the address that its check found, and one
// for a word that the instruction can read only from the frame.
private enum numAddressSlots = 2 * numFields;


// Whether a parameter is in a temporary of the caller.
private alias IsInCaller = Flag!"IsInCaller";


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
    // The number of the variable whose name the instruction takes.
    private uint variable;
    // For each of the operands in `places`, the frame slot that has the
    // address. The instruction reads the slot of the function for the address
    // that the check found.
    private uint[numFields] slots;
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
    private NamedVariable[] _named;
    private CheckedParameter[] _parameters;
    private HomedVariable[] _homed;
    // The first of the frame slots for the homes.
    private size_t _homeSlots;
    // The first of the frame slots, one for each field of an instruction, for
    // the addresses that the checks find.
    private size_t _addressSlots;
    private GuardedHost* _host;
    // What the host knows the function by.
    private uint _key;
    private CodeWriter.Kind _kind;
    // Whether the storage of an activation can have an address.
    private bool _hasAddresses;
    // Whether the program can take the address of an element that it finds with
    // an index.
    private bool _takesElements;
    // Whether the storage of the arguments of its calls can have one.
    private bool _givesAddresses;
    // Whether a call of it gives a variable a position or a home.
    private bool _hasEntry;

    // What the host tells of a function.
    package(snakebite) struct Facts {
        // The guards of the function, in the order of its instructions.
        package(snakebite) const(Guard)[] guards;
        // What the host knows the function by.
        package(snakebite) uint key;
        // Whether its result can hold a pointer.
        package(snakebite) bool givesPointers;
        // Which of its parameters are `ref`, in their order.
        package(snakebite) const(bool)[] areReferences;
        // The number of bytes of each parameter that is a static array and not
        // `ref`, or 0 for another one, in the same order.
        package(snakebite) const(uint)[] arraySizes;
        // What the writer completed it as, which says what handlers it has.
        package(snakebite) CodeWriter.Kind kind;
    }

    // Makes `own` the function with the checks that its instructions and
    // `facts` ask for. Nothing else uses its code.
    package(snakebite) this(Function own, in Facts facts, GuardedHost* host) {
        _function = own;
        _guards = inOrder(facts.guards);
        _key = facts.key;
        _kind = facts.kind;
        _host = host;
        // The JIT makes code from the instructions, with no checks.
        _function.keepInterpreted;
        // A check that fails ends the run, so no exception passes the code.
        _function.exceptionHandlers = null;
        _callees = new GuardedFunction*[_function.callSites.length];
        orderAsSource;
        ownResult;
        noteElements;
        findHomed(facts.arraySizes);
        addAddressSlots;
        // No call makes the homes of an expression, whose code has no loop.
        if (facts.kind == CodeWriter.Kind.expression && _homed.length != 0)
            _guards = Guard(Guard.Kind.entered) ~ _guards;
        foreach (i, isReference; facts.areReferences)
            _parameters ~= CheckedParameter(
                _function.parameterOffsets[i],
                isReference,
            );
        addChecks(facts.givesPointers);
        _parameters = _parameters
            .filter!(each => each.isReference || !each.number.isNull)
            .array;
        _hasEntry = _parameters.length != 0 || _homed.length != 0;
    }

    // A function can make its result where its caller wants it, and so the
    // caller sees the result before the function ends. In dmd the function has
    // a variable of its own while it compiles. The copy gets one, and copies it
    // to the caller when it returns.
    private void ownResult() {
        const place = _function.returnPlace;
        if (place.offset == size_t.max || isResultWrittenLast)
            return;
        const start = _function.frameSize;
        const own = start + (place.alignment - start % place.alignment)
            % place.alignment;
        size_t moved(in size_t operand) {
            return own + cast(uint) operand;
        }
        foreach (ref instruction; _function.instructions) {
            const form = knownFormOf(instruction.handler);
            if (form.general is &opReturnVoid) {
                instruction.handler = &opReturn;
                instruction.source = own;
                instruction.width = place.size;
                continue;
            }
            const fields = resultFieldsOf(instruction, *form);
            if (fields == 0)
                continue;
            useGeneral(instruction, *form);
            foreach (field; [EnumMembers!Field])
                if (fields & 1 << field) {
                    // `auto`: it gets the other place.
                    auto operand = instruction.operandOf(field);
                    *operand = moved(*operand);
                }
        }
        // `auto`: they get the place.
        auto guards = _guards.dup;
        foreach (ref guard; guards) {
            if (isInResult(guard.target))
                guard.target = moved(guard.target);
            if (!guard.value.isConstant && isInResult(guard.value.bits))
                guard.value.bits = moved(guard.value.bits);
        }
        _guards = guards;
        _function.frameSize = own + place.size;
        _function.returnPlace = ReturnPlace.init;
    }

    // The form of `handler`, one of the instructions of this function, or null.
    private const(HandlerForm)* formOf(in Instruction.Handler handler) const
        nothrow
    {
        final switch (_kind) with (CodeWriter.Kind) {
            case function_:
                return handlerForms.find(handler);
            case expression:
                return generalForms.find(handler);
        }
    }

    // As above, for a handler whose form has to be certain. That of a function
    // can be ambiguous. That of an expression cannot, because each general
    // handler has one entry.
    private const(HandlerForm)* knownFormOf(in Instruction.Handler handler)
        const nothrow
    {
        const form = formOf(handler);
        if (form is null || form.isAmbiguous)
            internalFailure("the VM does not know what a handler does");
        return form;
    }

    // Whether the function has nothing left to do after each instruction that
    // writes its result where its caller wants it.
    private bool isResultWrittenLast() const {
        const instructions = _function.instructions;
        foreach (i, ref instruction; instructions) {
            const form = formOf(instruction.handler);
            if (form is null || resultFieldsOf(instruction, *form) == 0)
                continue;
            const isLast = form.hazard != Hazard.address
                && i + 1 < instructions.length
                && instructions[i + 1].handler is &opReturnVoid;
            if (!isLast)
                return false;
        }
        return true;
    }

    // The operands of `instruction`, which has the form `form`, that are where
    // the caller wants the result.
    private ubyte resultFieldsOf(
        in Instruction instruction,
        in HandlerForm form,
    ) const {
        ubyte fields;
        foreach (field; [EnumMembers!Field]) {
            const bit = 1 << field;
            const operand = *instruction.operandOf(field);
            const isIndirect = (form.storage & bit)
                && ((form.cleared & bit) || !operand.isFrameOperand);
            if (isIndirect
                    && operand.addressSlotOf == _function.returnPlace.offset)
                fields |= bit;
        }
        return fields;
    }

    private bool isInResult(in size_t operand) const {
        return !operand.isFrameOperand
            && operand.addressSlotOf == _function.returnPlace.offset;
    }

    // Makes `instruction`, which has the form `form`, have the general handler,
    // which finds each operand by its first bit.
    private static void useGeneral(
        ref Instruction instruction,
        in HandlerForm form,
    ) {
        foreach (field; [EnumMembers!Field])
            if (form.cleared & 1 << field)
                *instruction.operandOf(field) |= indirectBit;
        instruction.handler = cast(Instruction.Handler) form.general;
    }

    private void addAddressSlots() {
        _addressSlots = (_function.frameSize + size_t.sizeof - 1)
            / size_t.sizeof * size_t.sizeof;
        _homeSlots = _addressSlots + numAddressSlots * size_t.sizeof;
        foreach (i, ref variable; _homed)
            variable.home = _homeSlots + i * Home.sizeof;
        _function.frameSize = _homeSlots + _homed.length * Home.sizeof;
        _function.fixWindowFacts;
    }

    // Finds the variables that can have the array of another variable, or whose
    // array something else can have.
    private void findHomed(in uint[] arraySizes) {
        void add(in size_t offset, in uint numBytes, in bool isParameter) {
            const isKnown = _homed.any!(each => each.offset == offset);
            if (!isKnown && numBytes != 0)
                _homed ~= HomedVariable(
                    offset,
                    numBytes,
                    /*home*/ 0,
                    isParameter,
                );
        }
        foreach (i, numBytes; arraySizes)
            add(_function.parameterOffsets[i], numBytes, /*isParameter*/ true);
        foreach (guard; _guards) {
            const isCopy = guard.kind == Guard.Kind.shared_;
            const isTarget = guard.kind == Guard.Kind.holder
                || (isCopy && guard.array.isTargetVariable
                    && guard.target.isFrameOperand)
                || (guard.kind == Guard.Kind.renewed && hasAddressIn(guard));
            if (isTarget)
                add(guard.target, guard.numBytes, /*isParameter*/ false);
            const isSource = isCopy && guard.array.isVariable
                && guard.array.source == Guard.Source.place
                && guard.value.bits.isFrameOperand;
            if (isSource)
                add(guard.value.bits, guard.numBytes, /*isParameter*/ false);
        }
        // Another function can give one of these another array.
        foreach (ref instruction; _function.instructions) {
            const form = formOf(instruction.handler);
            if (form !is null && form.hazard == Hazard.address
                    && instruction.addressKindOf == AddressOf.array)
                add(
                    instruction.source,
                    cast(uint) instruction.width,
                    /*isParameter*/ false,
                );
        }
    }

    // The home of the variable at the storage operand `operand`, which an
    // instruction gets to through it, or null.
    private Home* homeAt(in size_t operand, ubyte* frame) const {
        return !operand.isFrameOperand && operand.addressSlotOf >= _homeSlots
            ? cast(Home*) (frame + operand.addressSlotOf)
            : null;
    }

    // The variable with a home that has the byte `offset` of the frame, or
    // null.
    private const(HomedVariable)* homedAt(in size_t offset) const {
        foreach (ref variable; _homed)
            if (offset - variable.offset < variable.numBytes)
                return &variable;
        return null;
    }

    // Makes `instruction`, which has the form `form`, get to each variable with
    // a home through it. Some operands can only be in the frame: `loads` gets
    // the guards that copy them to there.
    private const(HandlerForm)* throughHomes(
        ref Instruction instruction,
        const(HandlerForm)* form,
        in uint index,
        ref Guard[] loads,
    ) {
        // Reads the word at `offset` of a variable with a home from a slot.
        size_t loaded(in size_t offset, in size_t slot) {
            const place = throughHome(offset);
            if (place == offset)
                return offset;
            Guard load = {
                kind: Guard.Kind.loaded,
                instruction: index,
                target: place,
                value: Guard.Operand(/*isConstant*/ false, slot),
            };
            loads ~= load;
            return slot;
        }
        bool isChanged;
        foreach (field; [EnumMembers!Field]) {
            if (!(form.storage & 1 << field))
                continue;
            // `auto`: it gets the other place.
            auto operand = instruction.operandOf(field);
            const isIndirect = (form.cleared & 1 << field)
                || !(*operand).isFrameOperand;
            if (isIndirect) {
                const slot = (*operand).addressSlotOf;
                *operand = (*operand)
                    .withAddressSlot(loaded(slot, loadSlotFor(field)));
                continue;
            }
            const place = throughHome(*operand);
            isChanged = isChanged || place != *operand;
            *operand = place;
        }
        const indexSlot = instruction.checkedIndexSlot;
        if (indexSlot != size_t.max)
            instruction.width = (instruction.width & ~size_t(uint.max))
                | loaded(indexSlot, loadSlotFor(Field.right));
        if (!isChanged)
            return form;
        useGeneral(instruction, *form);
        return formOf(form.general);
    }

    // The storage operand for the byte `offset` of the frame.
    private size_t throughHome(in size_t offset) const {
        const variable = homedAt(offset);
        return variable is null
            ? offset
            : indirectStorage(variable.home) + (offset - variable.offset);
    }

    // As above, for an operand of a guard. The word that has an address cannot
    // be in a variable with a home.
    private size_t guardOperand(in size_t operand, ref Guard guard) const {
        if (operand.isFrameOperand)
            return throughHome(operand);
        if (homedAt(operand.addressSlotOf) !is null)
            guard.kind = Guard.Kind.hidden;
        return operand;
    }

    // The slot for a word that `loaded` copies, for the operand `field`.
    private size_t loadSlotFor(in Field field) const {
        return _addressSlots + (numFields + field) * size_t.sizeof;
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

    // The guards of a function, those of one instruction in the order in which
    // a run looks at them.
    private static const(Guard)[] inOrder(const(Guard)[] guards) {
        import std.algorithm.mutation: SwapStrategy;
        import std.algorithm.sorting: sort;

        enum Turn {
            initialised,
            declared,
            // Such a guard can go past the first two.
            other,
        }
        static Turn turnOf(in Guard guard) {
            switch (guard.kind) with (Guard.Kind) {
                case initialised:
                    return Turn.initialised;
                case declared:
                    return Turn.declared;
                default:
                    return Turn.other;
            }
        }
        // The writer adds only the guards of the declarations out of order.
        if (!guards.any!(guard => turnOf(guard) != Turn.other))
            return guards;
        // `auto`: the sort changes it.
        auto ordered = guards.dup;
        ordered.sort!(
            (a, b) => a.instruction == b.instruction
                ? turnOf(a) < turnOf(b)
                : a.instruction < b.instruction,
            SwapStrategy.stable,
        );
        return ordered;
    }

    // Finds out if the function takes the address of an element of a static
    // array. An index finds the element, and another instruction writes its
    // address where the program wants it.
    private void noteElements() {
        bool isElementAt(in Instruction instruction, in size_t slot) {
            const form = formOf(instruction.handler);
            return form !is null && form.general is &opIndexStatic
                && instruction.destination == slot;
        }
        bool takesElement(in Instruction instruction) {
            const form = formOf(instruction.handler);
            if (form is null || form.hazard != Hazard.address
                    || isInFrame(instruction, *form))
                return false;
            const slot = instruction.source.addressSlotOf;
            return _function.instructions
                .any!(each => isElementAt(each, slot));
        }
        _takesElements = _function.instructions.any!takesElement;
        _hasAddresses = _takesElements;
    }

    // Whether the source of `instruction`, which has the form `form`, is in the
    // frame.
    private static bool isInFrame(
        in Instruction instruction,
        in HandlerForm form,
    ) {
        return instruction.source.isFrameOperand
            && !(form.cleared & 1 << Field.source);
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
        _checks = new Check[_function.instructions.length];
        // `auto`: the loop takes the guards of each instruction from it.
        auto guards = _guards;
        Guard[] active;
        foreach (index, ref instruction; _function.instructions) {
            // Not `auto`, which is `const` here: a home gives another one.
            const(HandlerForm)* form = knownFormOf(instruction.handler);
            Guard[] loads;
            if (_homed.length != 0)
                form = throughHomes(
                    instruction,
                    form,
                    cast(uint) index,
                    loads,
                );
            Check check = {
                handler: cast(Instruction.Handler) form.plain,
                places: placesOf(instruction, *form),
                cleared: form.cleared,
                hazard: form.hazard,
                isRightConstant: !(form.storage & 1 << Field.right),
                isResultInFrame: form.general is &opReturn,
            };
            if (form.hazard == Hazard.address) {
                noteAddress(instruction, *form);
                check.handler = &takeAddress;
                check.places &= ~(1 << Field.source);
                check.variable = variableOf(instruction);
            }
            moveAddresses(instruction, check);
            if (form.hazard == Hazard.address
                    || (form.hazard == Hazard.return_ && !givesPointers))
                check.hazard = Hazard.none;
            check.guardStart = cast(uint) active.length;
            active ~= loads;
            for (; guards.length != 0 && guards[0].instruction == index;
                    guards = guards[1 .. $]) {
                // Not `auto`, which is `const` here: it can get a variable.
                Guard guard = guards[0];
                if (isActive(guard, instruction, index))
                    active ~= guard;
            }
            check.numGuards = cast(ubyte) (active.length - check.guardStart);
            _checks[index] = check;
            instruction.handler = checkingHandler(check);
        }
        _guards = active;
    }

    // Whether a run has to do something for `guard` at `instruction`, which has
    // the place `index`. A guard for a constant changes the instruction here,
    // and one for a variable gets the number of it.
    private bool isActive(
        ref Guard guard,
        ref Instruction instruction,
        in size_t index,
    ) {
        final switch (guard.kind) with (Guard.Kind) {
            case first:
                // `orderAsSource` did it.
                return false;
            case declared, initialised, reference:
                guard.variable = numberAt(guard.target);
                return true;
            case temporary:
                guard.target = guardOperand(guard.target, guard);
                return true;
            case compiling:
                ++instruction.source;
                return false;
            case renewed:
                guard.target = guardOperand(guard.target, guard);
                return !guard.target.isFrameOperand;
            case holder:
                return false;
            case stopIfEmpty, compound, skippedIfEmpty, identical, moved,
                    shared_, returned:
                guard.target = guardOperand(guard.target, guard);
                if (!guard.value.isConstant)
                    guard.value.bits = guardOperand(guard.value.bits, guard);
                return true;
            case pointers, objects:
                guard.target = guardOperand(guard.target, guard);
                guard.value.bits = guardOperand(guard.value.bits, guard);
                return true;
            case stop, refused, skipped, valuesWithPointers, entered, object,
                    whole:
                return true;
            case loaded, hidden:
                internalFailure("only a run makes such a guard");
        }
    }

    // Whether an instruction takes an address in the variable of `guard`.
    private bool hasAddressIn(in Guard guard) const {
        foreach (ref instruction; _function.instructions) {
            const form = formOf(instruction.handler);
            const isAddress = form !is null
                && (form.hazard == Hazard.address
                    || (_takesElements && form.general is &opIndexStatic));
            if (!isAddress || !isInFrame(instruction, *form))
                continue;
            if (instruction.source - guard.target < guard.numBytes)
                return true;
        }
        return false;
    }

    private static Instruction.Handler checkingHandler(ref const Check check) {
        const isOnlyPlace = check.numGuards == 0 && check.hazard == Hazard.none;
        if (!isOnlyPlace)
            return &checkThenRun;
        static foreach (places; 1 .. 1 << numFields)
            if (check.places == places)
                return &checkPlacesThenRun!places;
        return cast(Instruction.Handler) check.handler;
    }

    // The operands of `instruction`, which has the form `form`, that are at an
    // address that the program computed. The addresses of the call windows and
    // of the place of the result are of the VM.
    private ubyte placesOf(in Instruction instruction, in HandlerForm form) {
        ubyte places;
        // A run refuses it in any case, and its result has no place.
        if (form.hazard == Hazard.nativeCall)
            return places;
        foreach (field; [EnumMembers!Field]) {
            const bit = 1 << field;
            const operand = *instruction.operandOf(field);
            const isIndirect = (form.storage & bit)
                && ((form.cleared & bit) || !operand.isFrameOperand);
            if (!isIndirect)
                continue;
            const slot = operand.addressSlotOf;
            if (slot != _function.windowSlot
                    && slot != _function.returnPlace.offset
                    && slot < _homeSlots)
                places |= bit;
        }
        return places;
    }

    // Makes `instruction` read the addresses of its operands where its check
    // `check` writes them.
    private void moveAddresses(ref Instruction instruction, ref Check check) {
        foreach (i, field; [EnumMembers!Field]) {
            if (!(check.places & 1 << field))
                continue;
            // `auto`: it gets the other slot.
            auto operand = instruction.operandOf(field);
            check.slots[field] = cast(uint) (*operand).addressSlotOf;
            // One address can be that of two operands, as in `*p += 1`. The
            // check then finds it one time.
            // Not `auto`, which is `const` here: the loop changes it.
            Field first = field;
            foreach (earlier; [EnumMembers!Field][0 .. i])
                if (check.places & 1 << earlier
                        && check.slots[earlier] == check.slots[field]) {
                    first = earlier;
                    check.places &= ~(1 << field);
                    break;
                }
            *operand = (*operand).withAddressSlot(addressSlotFor(first));
        }
    }

    private size_t addressSlotFor(in Field field) const {
        return _addressSlots + field * size_t.sizeof;
    }

    // Notes which storage has to stay because of the address that `instruction`
    // writes.
    private void noteAddress(in Instruction instruction, in HandlerForm form) {
        const slot = instruction.source.addressSlotOf;
        if (!isInFrame(instruction, form) && slot < _homeSlots) {
            _givesAddresses =
                _givesAddresses || slot == _function.windowSlot;
            // The storage is of the function that called this one.
            if (slot == _function.returnPlace.offset)
                internalFailure(
                    "a function takes the address of the place of its result",
                );
            return;
        }
        // Nothing gets the address of a variable that has no parts.
        _hasAddresses = _hasAddresses
            || instruction.addressKindOf != AddressOf.variable;
    }

    // The number of the variable whose name `instruction` takes, or 0.
    private uint variableOf(in Instruction instruction) {
        const source = instruction.source;
        // The frame has the address of a parameter in a temporary of the
        // caller.
        const isInCaller = !source.isFrameOperand
            && !_homed.any!(each => each.home == source.addressSlotOf);
        // The frame offset of the variable.
        size_t offsetOf() {
            const operand = instruction.source;
            foreach (variable; _homed)
                if (!operand.isFrameOperand
                        && operand.addressSlotOf == variable.home)
                    return variable.offset;
            return operand;
        }
        final switch (instruction.addressKindOf) with (AddressOf) {
            case place, field, pointee, partOfStruct, object, receiver,
                    wholeFrame:
                return 0;
            case variable, aggregate, array:
                return isInCaller
                    ? numberAt(source.addressSlotOf, IsInCaller.yes)
                    : numberAt(offsetOf);
            case reference:
                return numberAt(instruction.source.addressSlotOf);
        }
    }

    // The number of the variable at `offset` in the frame, or of the parameter
    // whose address in a temporary of the caller is there. It gets one if it
    // has none.
    private uint numberAt(
        in size_t offset,
        in IsInCaller isInCaller = IsInCaller.no,
    ) {
        foreach (variable; _named)
            if (variable.offset == offset)
                return variable.number;
        // `auto`: the parameter gets the number.
        auto parameters = _parameters.find!(each => each.offset == offset);
        const isReference =
            parameters.length != 0 && parameters[0].isReference;
        const homed = homedAt(offset);
        // Such an address is where a home has the address of its array.
        const home = isInCaller
            ? offset
            : homed is null ? noHome : homed.home;
        const number = _host.numberFor(&this, isReference, offset, home);
        _named ~= NamedVariable(offset, number);
        if (parameters.length != 0)
            parameters[0].number = number;
        return number;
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
        ref const Check check,
        const(Instruction)* pc,
        Activation* active,
        ubyte* frame,
    ) {
        foreach (field; [EnumMembers!Field])
            if (check.places & 1 << field
                    && outcomeAt(check, field, frame) == Outcome.refused)
                return Outcome.refused;
        final switch (check.hazard) with (Hazard) {
            case signedDivision:
                return outcomeOfDivision(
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
    private bool isEmpty(ref const Guard guard, ubyte* frame) {
        import snakebite.native.value: arrayLengthOffset;

        const slice = placeOf(guard.target, frame);
        // The instruction refuses it.
        return slice !is null
            && *cast(const(size_t)*) (slice + arrayLengthOffset) == 0;
    }

    private static const(ubyte)* rightOf(
        ref const Check check,
        const(Instruction)* pc,
        ubyte* frame,
    ) {
        return check.isRightConstant
            ? cast(const(ubyte)*) pc.sourceWidth
            : storageOf(check, Field.right, pc, frame);
    }

    // Where the operand `field` is.
    private static const(ubyte)* storageOf(
        ref const Check check,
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

    private static Outcome outcomeOfDivision(
        in long left,
        in long right,
        in size_t width,
    ) {
        // The one quotient that the type does not have.
        const isOverflow = right == -1 && width >= int.sizeof
            && left == long.min >> (long.sizeof - width) * numBitsPerByte;
        return right == 0 || isOverflow ? Outcome.refused : Outcome.permitted;
    }

    // Whether D permits the use of the address that the operand `field` of an
    // instruction with the check `check` is at. The instruction gets it.
    pragma(inline, true)
    private Outcome outcomeAt(
        ref const Check check,
        in Field field,
        ubyte* frame,
    ) {
        const address = addressIn(check.slots[field], frame);
        *cast(const(ubyte)**) (frame + addressSlotFor(field)) = address;
        return address is null ? Outcome.refused : Outcome.permitted;
    }

    // The address that the frame slot `slot` has, or null when D refuses to use
    // it.
    pragma(inline, true)
    private const(ubyte)* addressIn(in size_t slot, ubyte* frame) {
        const word = *cast(const(size_t)*) (frame + slot);
        return word.isHandle
            ? addressOfVariable(word, frame)
            : cast(const(ubyte)*) word;
    }

    pragma(inline, false)
    private const(ubyte)* addressOfVariable(in size_t handle, ubyte* frame) {
        return _host.positionsIn(frame).addressOf(handle);
    }

    // Where the storage operand `operand` is, or null when D refuses to use it.
    private ubyte* placeOf(in size_t operand, ubyte* frame) {
        if (operand.isFrameOperand)
            return frame + operand;
        const address = addressIn(operand.addressSlotOf, frame);
        return address is null
            ? null
            : cast(ubyte*) address + cast(uint) operand;
    }

    // Writes the address that the instruction at `pc`, with the check `check`,
    // takes. The frame can have a handle in its place.
    private Outcome outcomeOfAddress(
        ref const Check check,
        const(Instruction)* pc,
        ubyte* frame,
    ) {
        const operand = pc.source;
        size_t wordInSlot() {
            return *cast(const(size_t)*) (frame + operand.addressSlotOf);
        }
        size_t address;
        final switch ((*pc).addressKindOf) with (AddressOf) {
            case variable, aggregate, array:
                address = handleOf(check.variable);
                break;
            case reference:
                address = _host.positionsIn(frame)
                    .referenceTo(check.variable, wordInSlot);
                break;
            case pointee:
                address = wordInSlot;
                break;
            case object: {
                const place = addressIn(operand.addressSlotOf, frame);
                if (place is null)
                    return Outcome.refused;
                noteTaken(place, AddressOf.object);
                address = objectAt(cast(size_t) place);
                break;
            }
            case place, field, partOfStruct, receiver, wholeFrame: {
                const isCleared = (check.cleared & 1 << Field.source) != 0;
                const place = placeOf(
                    isCleared ? operand | indirectBit : operand,
                    frame,
                );
                address = cast(size_t) place;
                const isTaken = (*pc).addressKindOf != receiver;
                if (isTaken && place !is null)
                    noteTaken(place, (*pc).addressKindOf);
                break;
            }
        }
        if (address == 0)
            return Outcome.refused;
        // `auto`: it gets the address.
        auto destination = cast(size_t*)
            storageOf(check, Field.destination, pc, frame);
        *destination = address;
        return Outcome.permitted;
    }

    // The program takes the address `place` of what `kind` says. The address of
    // a full variable does not pay for this.
    pragma(inline, false)
    private void noteTaken(const(ubyte)* place, in AddressOf kind) {
        _host._homes.addTaken(place, /*isInStruct*/ kind != AddressOf.place);
        if (kind == AddressOf.field)
            _host._fields.add(place);
    }

    private Outcome outcomeOfResult(
        ref const Check check,
        const(Instruction)* pc,
        Activation* active,
        ubyte* frame,
    ) {
        const value = check.isResultInFrame
            ? storageOf(check, Field.source, pc, frame)
            : cast(const(ubyte)*) active.returnPlace;
        const positions = &_host.positionsIn(frame);
        Outcome outcome;
        void visit(const(void)* pointer, in bool isElement) {
            const isLeaving =
                positions.isLeaving(cast(size_t) pointer, frame);
            if (!isLeaving || outcome == Outcome.refused)
                return;
            // dmd looks at the elements of an array, and not at those of a
            // slice of one.
            if (isElement)
                _host.stop(_key, "the return of a pointer to a variable in an "
                    ~ "element of a slice at compile time");
            outcome = Outcome.refused;
        }
        _host.eachPointer(_key, _host.run, value, &visit);
        return outcome;
    }

    // Gives the parameters of a new call of this function, of `frame`, their
    // positions in `positions`.
    private void enterParameters(ref Positions positions, ubyte* frame) {
        foreach (parameter; _parameters) {
            // `auto`: it can get another variable.
            auto argument = cast(size_t*) (frame + parameter.offset);
            const isNamed = !parameter.number.isNull;
            if (isNamed)
                positions.enter(parameter.number.get, frame);
            bool isAlias;
            if (parameter.isReference && positions.isOwn(*argument, &this)) {
                const isItself = isNamed
                    && *argument == handleOf(parameter.number.get);
                // dmd takes the value of that parameter away.
                if (!isItself && positions.isIn(*argument, frame))
                    _host.stop(_key, "a `ref` argument that is a parameter "
                        ~ "of the same function at compile time");
                *argument = positions.aliased(*argument, frame, isAlias);
            }
            if (!isNamed)
                continue;
            positions.setValue(parameter.number.get);
            if (isAlias)
                positions.setAlias(parameter.number.get);
        }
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

        // dmd refuses a call when this many are in each other.
        enum maxDepth = 1000;

        // `auto`: it gets the activation.
        auto run = &_host.run();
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
        if (run.numActive > maxDepth)
            return null;

        const facts = &callee._function.windowFacts;
        const written = base + site.windowDisp;
        const stays = callee._hasAddresses || _givesAddresses;
        // The next arguments go to the window, so what stays cannot be there.
        const canUseWindow = !stays && run.isUnusedFrom(written)
            && callee._function.activationAlignment <= site.windowAlignment;
        const scratchSize = site.windowDisp - site.windowScratch;
        const place = canUseWindow
            ? written
            : alignedUp(
                run.unusedAfter(windowsEnd) + scratchSize,
                facts.alignment,
            );
        // The VM changes it.
        auto activation = cast(Activation*) place;
        const end = place + facts.reachBytes;
        if (!state.frames.hasSpaceTo(end))
            _host.stop(_key, "so much storage of calls at compile time");
        // The first argument is not before it.
        const start =
            alignedUp(written + Activation.sizeof, site.windowAlignment);
        if (!canUseWindow) {
            state.frames.commitTo(cast(ubyte*) end);
            memcpy(
                cast(ubyte*) place + facts.frameOffset,
                start,
                base + site.windowEnd - start,
            );
        }
        if (stays)
            run.keepTo(end);
        run.enter(activation);
        // The new frame can have the address of one that ended. Most functions
        // and most runs have nothing to do here.
        if (callee._hasEntry || _host.hasPlaces) {
            // It writes in the frame before the VM takes the storage.
            state.frames.commitTo(cast(ubyte*) end);
            callee.enterVariables(
                frame,
                cast(ubyte*) place + facts.frameOffset,
                start,
            );
        }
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

    // Starts the variables of a new call, of `frame`, that dmd knows by their
    // names or that have a home. The call of `caller` is the one that makes it,
    // with its arguments at `window`.
    pragma(inline, true)
    private void enterVariables(
        const(ubyte)* caller,
        ubyte* frame,
        const(ubyte)* window,
    ) {
        // `auto`: the parameters change it.
        auto positions = &_host.positionsIn(caller);
        if (_parameters.length != 0)
            enterParameters(*positions, frame);
        // Most runs have no home.
        if (_homed.length != 0 || _host._homes.hasHomes)
            enterHomes(_host.homesIn(caller), frame, window);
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
        // The compiler can start another run now, which gets its storage after
        // that of this one.
        state.current = active;
        const mark = state.frames.mark;
        state.frames
            .raiseTo(cast(ubyte*) _host.unusedAfter(windowsEnd));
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
        ref const Check check,
        const(Instruction)* pc,
        Activation* active,
        ubyte* frame,
    ) {
        const end = check.guardStart + check.numGuards;
        foreach (ref guard; _guards[check.guardStart .. end]) {
            // Most guards of a run are of a variable that has a name.
            if (guard.kind == Guard.Kind.declared) {
                _host.positionsIn(frame).enter(guard.variable, frame);
                continue;
            }
            if (guard.kind == Guard.Kind.initialised) {
                _host.positionsIn(frame).setValue(guard.variable);
                continue;
            }
            const next = afterGuard(guard, pc, active, frame);
            if (next !is pc)
                return next;
        }
        return pc;
    }

    // As above, for one guard that is not of a name.
    pragma(inline, false)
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
            case stop:
                return stopped;
            case stopIfEmpty:
                return isEmpty(guard, frame) ? stopped : pc;
            case refused:
                return null;
            case compound:
                return assigned(guard, pc, frame);
            case identical:
                return compared(guard, pc, frame);
            case moved:
                return this.moved(guard, pc, frame);
            case skippedIfEmpty:
                return isEmpty(guard, frame) ? pc + guard.numInstructions : pc;
            case skipped:
                return pc + guard.numInstructions;
            case reference: {
                // The call ends, so nothing else reads the parameter.
                // `auto`: it gets the variable.
                auto word = cast(size_t*) (frame + guard.target);
                *word = _host.positionsIn(frame)
                    .referenceTo(guard.variable, *word);
                return pc;
            }
            case temporary: {
                const place = placeOf(guard.target, frame);
                if (_host._homes.isTaken(place, guard.numBytes))
                    _host.stop(_key, "another value in a temporary that has an "
                        ~ "address at compile time");
                return pc;
            }
            case object: {
                // The call ends, as above.
                // `auto`: it gets the address.
                auto word = cast(size_t*) (frame + guard.target);
                const place = addressIn(guard.target, frame);
                if (place is null)
                    return null;
                noteTaken(place, AddressOf.object);
                *word = objectAt(cast(size_t) place);
                return pc;
            }
            case whole: {
                const word = *cast(const(size_t)*) (frame + guard.target);
                return _host.positionsIn(frame).isOfObject(word) ? null : pc;
            }
            case pointers:
                checkPointers(guard, frame);
                return pc;
            case objects:
                checkObjects(guard, frame);
                return pc;
            case valuesWithPointers:
                if (!_host._fields.isEmpty)
                    stopAtFields;
                return pc;
            case loaded: {
                import core.stdc.string: memcpy;

                memcpy(
                    frame + guard.value.bits,
                    placeOf(guard.target, frame),
                    size_t.sizeof,
                );
                return pc;
            }
            case renewed:
                renew(guard.target, frame);
                return pc;
            case shared_:
                return afterShared(guard, pc, frame);
            case returned:
                noteReturned(guard, pc, active, frame);
                return pc;
            case entered:
                // It has no arguments, and no other call has one after it.
                enterHomes(_host.homesIn(frame), frame, frame);
                return pc;
            case hidden:
                stopSharing("an address in a static array that is copied");
                return null;
            case declared, initialised:
                internalFailure("the guard of a name has no other step");
            case compiling, first, holder:
                internalFailure("a run has a guard that is not for it");
        }
    }

    // Does the compound assignment at `pc`, which has the guard `guard`, and
    // returns the instruction after it, or null when D refuses it.
    private const(Instruction)* assigned(
        ref const Guard guard,
        const(Instruction)* pc,
        ubyte* frame,
    ) {
        // `auto`: it gets the result.
        auto target = placeOf(guard.target, frame);
        const value = guard.value.isConstant
            ? null
            : placeOf(guard.value.bits, frame);
        if (target is null || (value is null && !guard.value.isConstant))
            return null;
        const left = extended(target, guard.rule.target);
        const right = guard.value.isConstant
            ? guard.value.bits
            : extended(value, guard.rule.value);
        ulong result;
        if (!guard.rule.compute(left, right, result))
            return null;
        storeIntegral(target, result, guard.rule.target.size);
        return pc + guard.numInstructions;
    }

    // Ends the compile when dmd says that the two pointers of `guard` are equal
    // and native code does not, or when this cannot say what dmd does.
    private void checkPointers(ref const Guard guard, ubyte* frame) {
        const left = addressAt(guard.target, frame);
        const right = addressAt(guard.value.bits, frame);
        const numBytes = guard.numBytes;
        const areFields = left !is right
            && _host._fields.has(left) && _host._fields.has(right);
        if (areFields && left[0 .. numBytes] == right[0 .. numBytes])
            stopAtFields;
    }

    // Ends the compile when dmd says that the two pointers of `guard` are equal
    // because one is the `this` that is the field of the other.
    private void checkObjects(ref const Guard guard, ubyte* frame) {
        const left = cast(size_t) addressAt(guard.target, frame);
        const right = cast(size_t) addressAt(guard.value.bits, frame);
        const isSamePlace = left == right.objectAt || right == left.objectAt;
        if (!isSamePlace)
            return;
        const plain = cast(const(ubyte)*) (left.isObject ? right : left);
        if (_host._fields.has(plain))
            stopAtFields;
    }

    private void stopAtFields() {
        _host.stop(_key, "a comparison of pointers to fields at compile time");
    }

    // The pointer at the storage operand `operand`, or null when D refuses to
    // read it.
    private const(ubyte)* addressAt(in size_t operand, ubyte* frame) {
        const place = placeOf(operand, frame);
        return place is null ? null : *cast(const(ubyte)**) place;
    }

    // Does the `is` at `pc`, which has the guard `guard`, and returns the
    // instruction after it, or null when D refuses it. The answer replaces the
    // first byte of the left operand.
    private const(Instruction)* compared(
        ref const Guard guard,
        const(Instruction)* pc,
        ubyte* frame,
    ) {
        // `auto`: it gets the answer.
        auto left = placeOf(guard.target, frame);
        const right = placeOf(guard.value.bits, frame);
        if (left is null || right is null)
            return null;
        *cast(bool*) left = _host.areIdentical(
            _key,
            guard.type,
            left,
            right,
        );
        return pc + guard.numInstructions;
    }

    // Does the copy at `pc`, which has the guard `guard`, when native code does
    // something else. Returns the instruction after it, `pc` when the
    // instructions do the same, or null when D refuses it.
    private const(Instruction)* moved(
        ref const Guard guard,
        const(Instruction)* pc,
        ubyte* frame,
    ) {
        import core.stdc.string: memmove;
        import snakebite.native.value: arrayPointerOffset;

        // `auto`: it gets the value of the copy.
        auto target = placeOf(guard.target, frame);
        const source = placeOf(guard.value.bits, frame);
        if (target is null || source is null)
            return null;
        // `auto`: it gets the elements.
        auto to = *cast(ubyte[]*) target;
        // `auto`: the value can be these elements.
        auto from = *cast(ubyte[]*) source;
        const numBytes = to.length * guard.numBytes;
        // dmd makes new structs, and the old ones stay for what has them.
        // `auto`: the check changes them.
        auto homes = &_host.homesIn(frame);
        const isStop = guard.isOfStructs
            && (homes.isTakenInStruct(to.ptr, numBytes)
                || homes.hasSharedElements(to.ptr, numBytes));
        if (isStop)
            stopSharing("new structs in an array that has an address");
        const isApart = to.ptr >= from.ptr + numBytes
            || from.ptr >= to.ptr + numBytes;
        // The instructions find what is not valid.
        const isSame = guard.isOfStructs
            ? isApart && guard.result == Guard.Result.none
            : !isApart;
        if (to.length != from.length || isSame)
            return pc;
        memmove(to.ptr, from.ptr, numBytes);
        // `auto`: it gets the elements.
        auto pointer = cast(void**) (target + arrayPointerOffset);
        final switch (guard.result) with (Guard.Result) {
            case none:
                break;
            case copy: {
                // Memory for `void` can have pointers.
                // `auto`: the program can change the elements.
                auto elements = new void[](numBytes);
                memmove(elements.ptr, to.ptr, numBytes);
                *pointer = elements.ptr;
                break;
            }
            case source:
                *pointer = from.ptr;
                break;
        }
        return pc + guard.numInstructions;
    }

    // Ends the compile: the layout of D has one place for what dmd has as two
    // static arrays while it compiles, or two places for one. `reason` says
    // which copy needs it.
    private void stopSharing(in string reason) {
        _host.stop(_key, reason ~ " at compile time");
    }

    // The array that `guard`, which is not of a call, gives something, or null
    // for a new one. `home` gets the home of the variable that it is the array
    // or a part of.
    private ubyte* arrayOf(ref const Guard guard, ubyte* frame, out Home* home)
    {
        final switch (guard.array.source) with (Guard.Source) {
            case new_, call:
                return null;
            case slice: {
                import snakebite.native.value:
                    arrayLengthOffset, arrayPointerOffset;

                // `auto`: another variable gets the array.
                auto slice = placeOf(guard.value.bits, frame);
                const numElements =
                    *cast(const(size_t)*) (slice + arrayLengthOffset);
                if (numElements != guard.numElements)
                    stopSharing("a slice of another length as a static array");
                return *cast(ubyte**) (slice + arrayPointerOffset);
            }
            case place: {
                const operand = guard.value.bits;
                home = homeAt(operand, frame);
                if (home is null && guard.array.isVariable
                        && !operand.isFrameOperand)
                    home = _host.positionsIn(frame).homeOf(
                        *cast(const(size_t)*) (frame + operand.addressSlotOf),
                    );
                return placeOf(operand, frame);
            }
        }
    }

    // Gives the variable with a home at the storage operand `operand` a new
    // array, if something else can have the one that it has.
    private void renew(in size_t operand, ubyte* frame) {
        // `auto`: it gets another place.
        auto home = homeAt(operand, frame);
        if (_host.homesIn(frame).isUsed(home))
            home.renew(newArray(home.numBytes).ptr);
    }

    // Does the copy of a static array at `pc`, which has the guard `guard`.
    // Returns the instruction that the run goes on with, or null when D refuses
    // the copy.
    private const(Instruction)* afterShared(
        ref const Guard guard,
        const(Instruction)* pc,
        ubyte* frame,
    ) {
        if (guard.numBytes == 0)
            return pc;
        // The call gives the target its array when it returns. The target can
        // have another one from the last time.
        if (guard.array.source == Guard.Source.call) {
            renew(guard.target, frame);
            return pc;
        }
        Home* source;
        // `auto`: another variable gets it.
        auto array = arrayOf(guard, frame, source);
        const isNew = guard.array.source == Guard.Source.new_;
        return array is null && !isNew
            ? null
            : sharedWith(guard, pc, frame, array, source);
    }

    // As above: the target of the copy and `array`, or a new array for null,
    // become one array. `source` is the home of the variable that has it.
    private const(Instruction)* sharedWith(
        ref const Guard guard,
        const(Instruction)* pc,
        ubyte* frame,
        ubyte* array,
        Home* source,
    ) {
        // `auto`: they get what the program does.
        auto homes = &_host.homesIn(frame);
        const after = pc + guard.numInstructions;
        const isArgument = !guard.target.isFrameOperand
            && guard.target.addressSlotOf == _function.windowSlot;
        if (isArgument) {
            if (array is null)
                return pc;
            if (source !is null)
                source.isShared = true;
            homes.addArgument(
                placeInFrame(guard.target, frame),
                array,
                source !is null && source.sharesElements,
            );
            return pc;
        }
        // `auto`: it gets another array.
        auto target = targetHome(guard, frame);
        if (target is null)
            return partShared(guard, pc, frame, array, source);
        if (guard.array.hasStructs
                && !canLeaveStructs(*homes, target, array !is null))
            stopSharing("new structs in an array that has an address");
        if (array is null) {
            const isOther = guard.array.hasStructs
                ? target.sharesElements
                : homes.isUsed(target);
            if (isOther)
                target.renew(newArray(target.numBytes).ptr);
            return pc;
        }
        if (array is target.place)
            return after;
        const isPart = source is null || source.isPart
            || !guard.array.isVariable;
        if (source !is null)
            source.isShared = true;
        target.bindTo(array, isPart);
        if (guard.array.hasStructs)
            homes.noteSharedElements(target, source);
        if (cast(const(ubyte)*) target < frame)
            _host.run.keepArray(array, endOfStorage(frame));
        return after;
    }

    // Whether the array of structs with the home `target` can get other
    // structs. An address of the array sees them in dmd, and one of a part of a
    // struct does not. `isOther` says that the array is then at another place.
    private static bool canLeaveStructs(
        ref const Homes homes,
        const(Home)* target,
        in bool isOther,
    ) {
        const place = target.place;
        const numBytes = target.numBytes;
        if (homes.isTakenInStruct(place, numBytes))
            return false;
        if (!isOther && !target.sharesElements)
            return true;
        return !homes.isOfArgument(target) && !homes.isTaken(place, numBytes);
    }

    // As `sharedWith`, for a target that is a part of a variable or of an
    // allocation: it gets `array`, or a new one for null.
    private const(Instruction)* partShared(
        ref const Guard guard,
        const(Instruction)* pc,
        ubyte* frame,
        ubyte* array,
        Home* source,
    ) {
        // `auto`: they get the change.
        auto homes = &_host.homesIn(frame);
        const target = placeOf(guard.target, frame);
        if (target is null)
            return null;
        // `auto`: another iteration of a loop needs another variable.
        auto root = homeAt(guard.target, frame);
        if (root !is null)
            root.isShared = true;
        const after = pc + guard.numInstructions;
        // The variable `ref` can be all of what a pointer refers to, and dmd
        // then copies the elements.
        if (guard.array.isTargetVariable)
            stopSharing("a copy to a `ref` to a part of a variable");
        if (target is array)
            return after;
        if (!homes.leave(cast(ubyte*) target, guard.numBytes))
            stopSharing("a copy to a static array that has an address");
        if (array is null)
            return pc;
        const isAll = guard.array.isVariable && source !is null;
        if (!isAll || !homes.moveTo(cast(ubyte*) target, source))
            stopSharing("one static array for two parts of variables");
        if (guard.array.hasStructs)
            homes.noteSharedElements(source, null);
        if (homes.hasBefore(frame, target, guard.numBytes))
            _host.run.keepArray(target, endOfStorage(frame));
        return after;
    }

    // The home of the variable that `guard` gives an array, or null when it
    // changes a part of something.
    private Home* targetHome(ref const Guard guard, ubyte* frame) {
        if (!guard.array.isTargetVariable)
            return null;
        // `auto`: it gets the array.
        auto home = homeAt(guard.target, frame);
        if (home !is null || guard.target.isFrameOperand)
            return home;
        return _host.positionsIn(frame).homeOf(
            *cast(const(size_t)*) (frame + guard.target.addressSlotOf),
        );
    }

    // The call `active` of `frame` returns the array of `guard`, at `pc`.
    private void noteReturned(
        ref const Guard guard,
        const(Instruction)* pc,
        Activation* active,
        ubyte* frame,
    ) {
        import core.stdc.string: memcpy;

        // The call at `pc` says it when it returns.
        if (guard.array.source == Guard.Source.call || guard.numBytes == 0)
            return;
        Home* home;
        // `auto`: the caller can give it to a variable.
        auto array = arrayOf(guard, frame, home);
        if (array is null)
            return;
        // The last instruction wrote the elements only for the caller.
        if (!checkAt(pc).isResultInFrame)
            memcpy(array, active.returnPlace, guard.numBytes);
        giveReturned(active, array, home);
    }

    // Gives `array`, the one of the variable with the home `home`, to what the
    // caller of `active` has for the result of the call.
    private static void giveReturned(
        Activation* active,
        ubyte* array,
        Home* home,
    ) {
        while (active.parent !is null) {
            // `auto`: the caller changes the storage.
            auto function_ = cast(GuardedFunction*) active.function_;
            // Nothing but the call has what does not stay after it.
            if (array >= active.frame && function_._host.run.isLeft(array))
                return;
            active = active.parent;
            // `auto`: as above.
            auto caller = cast(GuardedFunction*) active.function_;
            const guard = caller.guardOfResult(active.resume - 1);
            if (guard is null)
                return;
            if (guard.kind == Guard.Kind.returned)
                continue;
            caller.sharedWith(
                *guard,
                active.resume - 1,
                active.frame,
                array,
                home,
            );
            return;
        }
    }

    // The guard for the result of the call at `pc`, or null.
    private const(Guard)* guardOfResult(const(Instruction)* pc) const {
        const check = &checkAt(pc);
        const end = check.guardStart + check.numGuards;
        foreach (ref guard; _guards[check.guardStart .. end])
            if ((guard.kind == Guard.Kind.shared_
                    || guard.kind == Guard.Kind.returned)
                    && guard.array.source == Guard.Source.call)
                return &guard;
        return null;
    }

    // The place of `operand`, whose address is one of the VM.
    private static ubyte* placeInFrame(in size_t operand, ubyte* frame) {
        return cast(ubyte*) operandStorage(frame, operand);
    }

    // The end of the storage of the call of `frame`, with its call windows.
    private const(ubyte)* endOfStorage(ubyte* frame) const {
        const end = _function.windowSlot == size_t.max
            ? frame + _function.frameSize
            : *cast(ubyte**) (frame + _function.windowSlot)
                + _function.windowBytes;
        return end;
    }

    // Gives the variables of a new call of this function, of `frame`, their
    // homes. `window` is where the call window has what the frame starts with.
    pragma(inline, false)
    private void enterHomes(
        ref Homes homes,
        ubyte* frame,
        const(ubyte)* window,
    ) {
        foreach (ref variable; _homed) {
            // `auto`: the call gets it.
            auto home = cast(Home*) (frame + variable.home);
            homes.start(
                home,
                frame + variable.offset,
                variable.numBytes,
                frame,
            );
            if (variable.isParameter && homes.hasArguments)
                homes.startParameter(home, window + variable.offset);
        }
        if (_homed.length != 0)
            homes.dropArguments(window);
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
        _host.refuse;
        return endDispatch(active, state);
    }
}


private const(ubyte)* alignedUp(
    const(ubyte)* address,
    in size_t alignment,
) @trusted @nogc nothrow pure {
    const mask = alignment - 1;
    return cast(const(ubyte)*) ((cast(size_t) address + mask) & ~mask);
}


// The handler of an instruction whose only checks are those of the addresses of
// its operands `places`, a bit mask of `1 << Field`.
private const(Instruction)* checkPlacesThenRun(ubyte places)(
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    // `auto`: it can end the run.
    auto function_ = cast(GuardedFunction*) active.function_;
    const check = &function_.checkAt(pc);
    static foreach (field; EnumMembers!Field)
        static if (places & 1 << field)
            if (function_.outcomeAt(*check, field, frame)
                    == GuardedFunction.Outcome.refused)
                return function_.refuse(active, state);
    return check.handler(pc, active, state, frame, r0, fp0);
}


// The handler of an instruction that takes an address.
private const(Instruction)* takeAddress(
    const(Instruction)* pc,
    Activation* active,
    DispatchState* state,
    ubyte* frame,
    ulong r0,
    double fp0,
) {
    // `auto`: it can end the run.
    auto function_ = cast(GuardedFunction*) active.function_;
    if (function_.outcomeOfAddress(function_.checkAt(pc), pc, frame)
            == GuardedFunction.Outcome.refused)
        return function_.refuse(active, state);
    const next = pc + 1;
    return next.handler(next, active, state, frame, r0, fp0);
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
