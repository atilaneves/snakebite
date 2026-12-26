module snakebite.backends.bytecode.guarded;


// Runs a compiled function while the program that has it compiles. D refuses
// some operations then that a program can do when it runs, and a function has
// one compiled form for both. So such a run uses a copy of the instructions, in
// which each of these operations has a check before it. Most checks follow from
// the instruction. The compiler records a `Guard` for the others.
private:


import snakebite.backends.bytecode.addresses: AddressSet;
import snakebite.backends.bytecode.positions;
import snakebite.backends.bytecode.runner: Runner;
import snakebite.backends.bytecode.vm;
import snakebite.failure.report: internalFailure;
import snakebite.language.operators.integral:
    CompoundRule, numBitsPerByte;
import snakebite.native.value: loadSigned, loadUnsigned, storeIntegral;
import snakebite.stack.frames: FrameStack;
import std.algorithm.comparison: max;
import std.algorithm.iteration: filter;
import std.algorithm.searching: find;
import std.array: array;
import std.traits: EnumMembers;
import std.typecons: Nullable;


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
        // The instruction compares the pointers at `target` and `value`, which
        // refer to `numBytes` bytes. For dmd two pointers to fields are equal
        // while it compiles when the fields have equal values.
        pointers,
        // The instruction compares values that have pointers in them.
        valuesWithPointers,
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

    package Kind kind;
    package Result result;
    package bool isOfStructs;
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

    // The positions, when the call of `frame` runs and each later one has ended.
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
    ) {
        return _positions.add(function_, isReference, offset);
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
        if (_firstActive == 0)
            _host._fields.clear;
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


// A parameter that a call has to look at.
private struct CheckedParameter {
    private size_t offset;
    private bool isReference;
    // The number of the variable, when the program takes it by its name.
    private Nullable!uint number;
}


private enum numFields = Field.max + 1;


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
    // The first of the frame slots, one for each field of an instruction, for
    // the addresses that the checks find.
    private size_t _addressSlots;
    private GuardedHost* _host;
    // What the host knows the function by.
    private uint _key;
    // Whether the storage of an activation can have an address.
    private bool _hasAddresses;
    // Whether the program can take the address of an element that it finds with
    // an index.
    private bool _takesElements;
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
        // Which of its parameters are `ref`, in their order.
        package(snakebite) const(bool)[] areReferences;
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
        addAddressSlots;
        foreach (i, isReference; facts.areReferences)
            _parameters ~= CheckedParameter(
                _function.parameterOffsets[i],
                isReference,
            );
        orderAsSource;
        noteElements;
        addChecks(facts.givesPointers);
        _parameters = _parameters
            .filter!(each => each.isReference || !each.number.isNull)
            .array;
    }

    private void addAddressSlots() {
        _addressSlots = (_function.frameSize + size_t.sizeof - 1)
            / size_t.sizeof * size_t.sizeof;
        _function.frameSize = _addressSlots + numFields * size_t.sizeof;
        _function.fixWindowFacts;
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

    // Finds out if the function takes the address of an element of a static
    // array. An index finds the element, and another instruction writes its
    // address where the program wants it.
    private void noteElements() {
        import std.algorithm.searching: any;

        const forms = handlerForms;
        const(HandlerForm)* formOf(in Instruction instruction) {
            return forms.find(instruction.handler);
        }
        bool isElementAt(in Instruction instruction, in size_t slot) {
            const form = formOf(instruction);
            return form !is null && form.general is &opIndexStatic
                && instruction.destination == slot;
        }
        bool takesElement(in Instruction instruction) {
            const form = formOf(instruction);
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
            case compiling:
                ++instruction.source;
                return false;
            case stopIfAddressed:
                return hasAddressIn(guard, index);
            case stop, refused, stopIfEmpty, compound, skipped, skippedIfEmpty,
                    identical, moved, pointers, valuesWithPointers:
                return true;
        }
    }

    // Whether an instruction takes an address in the variable of `guard`. The
    // first `numChecked` instructions have their check already.
    private bool hasAddressIn(in Guard guard, in size_t numChecked) const {
        foreach (i, ref instruction; _function.instructions) {
            const isTaken = i < numChecked
                && _checks[i].handler is &takeAddress;
            const form = handlerForms.find(
                i < numChecked ? _checks[i].handler : instruction.handler,
            );
            const isAddress = isTaken
                || (form !is null && (form.hazard == Hazard.address
                    || (_takesElements && form.general is &opIndexStatic)));
            if (!isAddress)
                continue;
            const cleared = isTaken ? _checks[i].cleared : form.cleared;
            const isInFrame = instruction.source.isFrameOperand
                && !(cleared & 1 << Field.source);
            if (isInFrame && instruction.source - guard.target < guard.numBytes)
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
                    && slot != _function.returnPlace.offset)
                places |= bit;
        }
        return places;
    }

    // Makes `instruction` read the addresses of its operands where its check
    // `check` writes them.
    private void moveAddresses(ref Instruction instruction, ref Check check) {
        foreach (field; [EnumMembers!Field]) {
            if (!(check.places & 1 << field))
                continue;
            // `auto`: it gets the other slot.
            auto operand = instruction.operandOf(field);
            check.slots[field] = cast(uint) (*operand).addressSlotOf;
            *operand = (*operand).withAddressSlot(addressSlotFor(field));
        }
    }

    private size_t addressSlotFor(in Field field) const {
        return _addressSlots + field * size_t.sizeof;
    }

    // Notes which storage has to stay because of the address that `instruction`
    // writes.
    private void noteAddress(in Instruction instruction, in HandlerForm form) {
        if (!isInFrame(instruction, form)) {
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
        // Nothing gets the address of a variable that has no parts.
        _hasAddresses = _hasAddresses
            || instruction.addressKindOf != AddressOf.variable;
    }

    // The number of the variable whose name `instruction` takes, or 0.
    private uint variableOf(in Instruction instruction) {
        final switch (instruction.addressKindOf) with (AddressOf) {
            case place, field, pointee:
                return 0;
            case variable, aggregate:
                return numberAt(instruction.source);
            case reference:
                return numberAt(instruction.source.addressSlotOf);
        }
    }

    // The number of the variable at `offset` in the frame. It gets one if it
    // has none.
    private uint numberAt(in size_t offset) {
        foreach (variable; _named)
            if (variable.offset == offset)
                return variable.number;
        // `auto`: the parameter gets the number.
        auto parameters = _parameters.find!(each => each.offset == offset);
        const isReference =
            parameters.length != 0 && parameters[0].isReference;
        const number = _host.numberFor(&this, isReference, offset);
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
            case variable, aggregate:
                address = handleOf(check.variable);
                break;
            case reference:
                address = _host.positionsIn(frame)
                    .referenceTo(check.variable, wordInSlot);
                break;
            case pointee:
                address = wordInSlot;
                break;
            case place, field: {
                const isCleared = (check.cleared & 1 << Field.source) != 0;
                address = cast(size_t) placeOf(
                    isCleared ? operand | indirectBit : operand,
                    frame,
                );
                break;
            }
        }
        if (address == 0)
            return Outcome.refused;
        if ((*pc).addressKindOf == AddressOf.field)
            _host._fields.add(cast(const(ubyte)*) address);
        // `auto`: it gets the address.
        auto destination = cast(size_t*)
            storageOf(check, Field.destination, pc, frame);
        *destination = address;
        return Outcome.permitted;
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
        if (stays)
            run.keepTo(end);
        run.enter(activation);
        // The new frame can have the address of one that ended.
        // `auto`: the parameters change it.
        auto positions = &_host.positionsIn(frame);
        if (callee._parameters.length != 0)
            callee.enterParameters(
                *positions,
                cast(ubyte*) place + facts.frameOffset,
            );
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
        ubyte* frame,
    ) {
        const end = check.guardStart + check.numGuards;
        foreach (ref guard; _guards[check.guardStart .. end]) {
            const next = afterGuard(guard, pc, frame);
            if (next !is pc)
                return next;
        }
        return pc;
    }

    // As above, for one guard.
    private const(Instruction)* afterGuard(
        ref const Guard guard,
        const(Instruction)* pc,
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
                return assigned(guard, pc, frame);
            case identical:
                return compared(guard, pc, frame);
            case moved:
                return this.moved(guard, pc, frame);
            case skippedIfEmpty:
                return isEmpty(guard, frame) ? pc + guard.numInstructions : pc;
            case skipped:
                return pc + guard.numInstructions;
            case declared:
                _host.positionsIn(frame).enter(guard.variable, frame);
                return pc;
            case initialised:
                _host.positionsIn(frame).setValue(guard.variable);
                return pc;
            case reference: {
                // The call ends, so nothing else reads the parameter.
                // `auto`: it gets the variable.
                auto word = cast(size_t*) (frame + guard.target);
                *word = _host.positionsIn(frame)
                    .referenceTo(guard.variable, *word);
                return pc;
            }
            case pointers:
                checkPointers(guard, frame);
                return pc;
            case valuesWithPointers:
                if (!_host._fields.isEmpty)
                    stopAtFields;
                return pc;
            case compiling, first:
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
        const next = function_.afterGuards(*check, pc, frame);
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
