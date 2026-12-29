module snakebite.backends.bytecode.writer;


// The functions that write the instructions of one function, for each compiler
// that makes bytecode: the one that reads the tree of dmd and the fused
// frontend. They take a handler, places in the frame, widths and other plain
// facts, and no type of a frontend. A caller decides what the code does; a
// function here knows which instruction does it and what its fields hold.
private:


import snakebite.backends.bytecode.closures:
    CapturedVariable, copyOfWord, isOfFrame;
import snakebite.backends.bytecode.emitted: CompileBuffer, EmittedCode,
    FinishedCode, PendingExceptionHandler, pointerFacts, writesReturnPlace;
import snakebite.backends.bytecode.guarded: Guard;
import snakebite.backends.bytecode.program: Program;
import snakebite.backends.bytecode.relocation: Place, Reloc;
import snakebite.backends.bytecode.runner: Runner;
import snakebite.backends.bytecode.vm;
import snakebite.failure.report: internalFailure;
import snakebite.ffi.callplan: CallPlan;
import snakebite.ffi.names: Linked;
import snakebite.language.context.closure: ClosureFrame;
import snakebite.language.control.protection: CodeRange;
import snakebite.language.layout.slots: SlotLayout;
import snakebite.language.operators.equality: EqualityPlan;
import snakebite.language.operators.integral: CompoundRule, ShiftPlan;
import snakebite.memory.arrays: Arrays;
import snakebite.native.address: Address, Target;
import snakebite.native.signature: Signature;
import snakebite.native.value: CastKind, TypeFacts;
import snakebite.stack.frames: ReturnPlace;
import snakebite.stack.hostcall: HostCallLayout;
import std.typecons: Nullable;


// The binary operations on integers that are neither a shift nor a
// comparison.
package(snakebite) enum Arithmetic {
    add,
    subtract,
    multiply,
    divide,
    modulo,
    bitAnd,
    bitOr,
    bitXor,
}


// The two-address handler of `operation`. Only a division and its remainder
// depend on the sign of the type.
package(snakebite) Instruction.Handler arithmeticHandler(
    in Arithmetic operation,
    in bool unsigned,
) @safe @nogc nothrow pure {
    final switch (operation) with (Arithmetic) {
        case add: return &opAdd;
        case subtract: return &opSubtract;
        case multiply: return &opMultiply;
        case divide: return unsigned ? &opDivideUnsigned : &opDivideSigned;
        case modulo: return unsigned ? &opModuloUnsigned : &opModuloSigned;
        case bitAnd: return &opBitAnd;
        case bitOr: return &opBitOr;
        case bitXor: return &opBitXor;
    }
}


package(snakebite) Instruction.Handler shiftHandler(in ShiftPlan plan)
    @safe @nogc nothrow pure
{
    final switch (plan.direction) with (ShiftPlan.Direction) {
        case left: return &opShiftLeft;
        case rightArithmetic: return &opShiftRightArithmetic;
        case rightLogical: return &opShiftRightLogical;
    }
}


// The two-address handler that compares two integers.
package(snakebite) Instruction.Handler comparisonHandler(
    in Comparison comparison,
    in bool unsigned,
) @safe @nogc nothrow pure {
    final switch (comparison) with (Comparison) {
        case lessThan:
            return unsigned ? &opLessThanUnsigned : &opLessThanSigned;
        case lessOrEqual:
            return unsigned ? &opLessOrEqualUnsigned : &opLessOrEqualSigned;
        case greaterThan:
            return unsigned ? &opGreaterThanUnsigned : &opGreaterThanSigned;
        case greaterOrEqual:
            return unsigned
                ? &opGreaterOrEqualUnsigned
                : &opGreaterOrEqualSigned;
        case equal:
            return &opEqual;
        case notEqual:
            return &opNotEqual;
    }
}


// The two-address handler of `operation` on floating point values.
package(snakebite) Instruction.Handler floatingHandler(
    in Arithmetic operation,
) @safe @nogc nothrow pure {
    final switch (operation) with (Arithmetic) {
        case add: return &opFloatAdd;
        case subtract: return &opFloatSubtract;
        case multiply: return &opFloatMultiply;
        case divide: return &opFloatDivide;
        case modulo: return &opFloatModulo;
        case bitAnd, bitOr, bitXor:
            internalFailure("a floating point value has no such operator");
    }
}


// The two-address handler that compares two floating point values. The
// operators of the host keep the rules of D for NaN and for the sign of zero.
package(snakebite) Instruction.Handler floatingComparisonHandler(
    in Comparison comparison,
) @safe @nogc nothrow pure {
    final switch (comparison) with (Comparison) {
        case lessThan: return &opFloatLessThan;
        case lessOrEqual: return &opFloatLessOrEqual;
        case greaterThan: return &opFloatGreaterThan;
        case greaterOrEqual: return &opFloatGreaterOrEqual;
        case equal: return &opFloatEqual;
        case notEqual: return &opFloatNotEqual;
    }
}


// The comparison that gives the same answer with its operands swapped.
package(snakebite) Comparison mirrored(
    in Comparison operation,
) @safe @nogc nothrow pure {
    final switch (operation) with (Comparison) {
        case lessThan: return greaterThan;
        case lessOrEqual: return greaterOrEqual;
        case greaterThan: return lessThan;
        case greaterOrEqual: return lessOrEqual;
        case equal: return equal;
        case notEqual: return notEqual;
    }
}


// The three-address form of a two-address handler, or null.
package(snakebite) Instruction.Handler threeAddress(
    Instruction.Handler handler,
) @safe @nogc nothrow pure {
    static foreach (pair; [
        ["opAdd", "opAdd3"], ["opSubtract", "opSubtract3"],
        ["opMultiply", "opMultiply3"],
        ["opBitAnd", "opBitAnd3"], ["opBitOr", "opBitOr3"],
        ["opBitXor", "opBitXor3"], ["opShiftLeft", "opShiftLeft3"],
        ["opShiftRightLogical", "opShiftRightLogical3"],
        ["opShiftRightArithmetic", "opShiftRightArithmetic3"],
        ["opDivideSigned", "opDivideSigned3"],
        ["opDivideUnsigned", "opDivideUnsigned3"],
        ["opModuloSigned", "opModuloSigned3"],
        ["opModuloUnsigned", "opModuloUnsigned3"],
        ["opFloatAdd", "opFloatAdd3"],
        ["opFloatSubtract", "opFloatSubtract3"],
        ["opFloatMultiply", "opFloatMultiply3"],
        ["opFloatDivide", "opFloatDivide3"],
        ["opLessThanSigned", "opLessThanSigned3"],
        ["opLessThanUnsigned", "opLessThanUnsigned3"],
        ["opLessOrEqualSigned", "opLessOrEqualSigned3"],
        ["opLessOrEqualUnsigned", "opLessOrEqualUnsigned3"],
        ["opGreaterThanSigned", "opGreaterThanSigned3"],
        ["opGreaterThanUnsigned", "opGreaterThanUnsigned3"],
        ["opGreaterOrEqualSigned", "opGreaterOrEqualSigned3"],
        ["opGreaterOrEqualUnsigned", "opGreaterOrEqualUnsigned3"],
        ["opEqual", "opEqual3"], ["opNotEqual", "opNotEqual3"],
        ["opFloatEqual", "opFloatEqual3"],
        ["opFloatNotEqual", "opFloatNotEqual3"],
        ["opFloatLessThan", "opFloatLessThan3"],
        ["opFloatLessOrEqual", "opFloatLessOrEqual3"],
        ["opFloatGreaterThan", "opFloatGreaterThan3"],
        ["opFloatGreaterOrEqual", "opFloatGreaterOrEqual3"],
    ])
        if (handler is mixin("&" ~ pair[0]))
            return mixin("&" ~ pair[1]);
    return null;
}


// The handler that gives the same answer with its operands swapped, or
// null. A literal on the left is moved to the right through it.
package(snakebite) Instruction.Handler swappedForm(
    Instruction.Handler handler,
) @safe @nogc nothrow pure {
    static foreach (pair; [
        ["opAdd3", "opAdd3"], ["opMultiply3", "opMultiply3"],
        ["opBitAnd3", "opBitAnd3"], ["opBitOr3", "opBitOr3"],
        ["opBitXor3", "opBitXor3"],
        ["opFloatAdd3", "opFloatAdd3"],
        ["opFloatMultiply3", "opFloatMultiply3"],
        ["opEqual3", "opEqual3"], ["opNotEqual3", "opNotEqual3"],
        ["opFloatEqual3", "opFloatEqual3"],
        ["opFloatNotEqual3", "opFloatNotEqual3"],
        ["opLessThanSigned3", "opGreaterThanSigned3"],
        ["opGreaterThanSigned3", "opLessThanSigned3"],
        ["opLessThanUnsigned3", "opGreaterThanUnsigned3"],
        ["opGreaterThanUnsigned3", "opLessThanUnsigned3"],
        ["opLessOrEqualSigned3", "opGreaterOrEqualSigned3"],
        ["opGreaterOrEqualSigned3", "opLessOrEqualSigned3"],
        ["opLessOrEqualUnsigned3", "opGreaterOrEqualUnsigned3"],
        ["opGreaterOrEqualUnsigned3", "opLessOrEqualUnsigned3"],
        ["opFloatLessThan3", "opFloatGreaterThan3"],
        ["opFloatGreaterThan3", "opFloatLessThan3"],
        ["opFloatLessOrEqual3", "opFloatGreaterOrEqual3"],
        ["opFloatGreaterOrEqual3", "opFloatLessOrEqual3"],
    ])
        if (handler is mixin("&" ~ pair[0]))
            return mixin("&" ~ pair[1]);
    return null;
}


// `kind` as the compile-time argument of `opCastAs`, for the kinds that have
// such a handler.
private Instruction.Handler castOp(in CastKind kind) @safe {
    import std.traits: EnumMembers;

    final switch (kind) with (CastKind) {
    case copy:
    case classReference:
    case zero:
    case truth:
        internalFailure();
    static foreach (member; EnumMembers!CastKind) {
        static if (hasCastHandler!member)
            case member:
                return &opCastAs!member;
    }
    }
}


// The closure of a function, which has some of its variables.
private struct OwnClosure {
    // The frame slot with its address.
    private size_t _slot;
    private ClosureFrame _layout;
    // What the VM copies to it when the function starts.
    private ClosureSlot[] _copied;
}


// The code of one function while a compiler writes it, and the call windows
// that are open in it.
package(snakebite) struct CodeWriter {
    // The program that the function belongs to: it says which addresses get a
    // record.
    private Program* _program;
    // The instructions and the tables that they index.
    package EmittedCode code;
    alias code this;
    // The frame slot that holds where the call windows start, past the end of
    // this frame, so that nothing the callee of a call can write is a
    // temporary of this function. `size_t.max` until a call needs it.
    private size_t _windowSlot = size_t.max;
    // How many bytes of the windows around the code being written are in use.
    private size_t _windowDepth;
    // How many instructions wait for `placeResult`.
    private size_t _numUnplaced;
    // The number of instructions up to and with the last call in a window.
    private size_t _callsEnd;
    private bool _isAbandoned;
    // The last instruction that a jump goes to, but for a jump back.
    private size_t _lastTarget;
    // Where the code was when `mark` was called last: the instructions before
    // it stay when the ones after it are taken back.
    private size_t _lastMark;
    // The frame slot that holds the address of the place for the result, or
    // `size_t.max` when no instruction writes to that place.
    private size_t _returnSlot = size_t.max;
    // Whether an instruction of `loadFrameAddress` is there.
    private bool _hasFrameAddresses;
    // What `moveToClosure` made, or null for a function with no closure.
    private OwnClosure* _closure;
    // The checks for a run while the program compiles.
    private CompileBuffer!Guard _guards;
    // The declarations of the variables that the program takes by their names.
    private CompileBuffer!Declaration _declarations;
    // The records of the instructions, while `completeInto` makes them.
    private CompileBuffer!TargetWord _targetWords;
    private CompileBuffer!CountingSite _countingSites;

    package(snakebite) this(Program* program) @safe @nogc nothrow pure {
        _program = program;
    }

    // Takes back the code, to write another function of the same program.
    package(snakebite) void clear() @safe @nogc nothrow pure {
        // `auto`: they go to the next code.
        auto code = this.code;
        auto targetWords = _targetWords;
        auto countingSites = _countingSites;
        auto guards = _guards;
        auto declarations = _declarations;
        code.clear;
        targetWords.truncate(0);
        countingSites.truncate(0);
        guards.truncate(0);
        declarations.truncate(0);
        this = CodeWriter(_program);
        this.code = code;
        _targetWords = targetWords;
        _countingSites = countingSites;
        _guards = guards;
        _declarations = declarations;
    }

    // The same code in arrays of its own, for a function that has to run before
    // its code is final.
    package(snakebite) CodeWriter copy() {
        // `auto`: its arrays change.
        auto result = this;
        foreach (ref field; result.code.tupleof)
            separate(field);
        foreach (ref field; result.tupleof)
            separate(field);
        return result;
    }

    // Gives `field` its own array, if it is a buffer.
    private static void separate(Field)(ref Field field) {
        static if (is(Field == CompileBuffer!Item, Item)) {
            field._storage = field.data.dup;
            field.data = field._storage;
        }
    }

    // Gives the next instruction a guard for a run while the program compiles.
    // The parameters are fields of `Guard`.
    package(snakebite) void guardNext(
        in Guard.Kind kind,
        in uint node = 0,
        in ubyte construct = 0,
    ) {
        Guard guard = {
            kind: kind,
            construct: construct,
            instruction: cast(uint) numInstructions,
            node: node,
        };
        _guards ~= guard;
    }

    // Gives the code since `start` a guard: it is a compound assignment to the
    // storage at `target`, and `rule` can give another result than the code.
    // `value` is the other operand.
    package(snakebite) void guardCompound(
        in Position start,
        in CompoundRule rule,
        in size_t target,
        in Guard.Operand value,
    ) {
        const first = start._numInstructions;
        Guard guard = {
            kind: Guard.Kind.compound,
            rule: rule,
            instruction: cast(uint) first,
            numInstructions: cast(uint) (numInstructions - first),
            target: target,
            value: value,
        };
        _guards ~= guard;
    }

    // Gives the code since `start` a guard: it is the `is` of the values at
    // `left` and `right`, whose type the host knows by `type`.
    package(snakebite) void guardIdentity(
        in Position start,
        in size_t left,
        in size_t right,
        in uint type,
    ) {
        const first = start._numInstructions;
        Guard guard = {
            kind: Guard.Kind.identical,
            instruction: cast(uint) first,
            numInstructions: cast(uint) (numInstructions - first),
            type: type,
            target: left,
            value: Guard.Operand(/*isConstant*/ false, right),
        };
        _guards ~= guard;
    }

    // Gives the code since `start` a guard: it copies the elements, which have
    // `elementSize` bytes, of the slice at `source` to those of the one at
    // `target`. dmd permits common memory of structs. The others are fields of
    // `Guard`.
    package(snakebite) void guardMove(
        in Position start,
        in size_t target,
        in size_t source,
        in size_t elementSize,
        in bool isOfStructs,
        in Guard.Result result,
    ) {
        const first = start._numInstructions;
        Guard guard = {
            kind: Guard.Kind.moved,
            result: result,
            isOfStructs: isOfStructs,
            instruction: cast(uint) first,
            numInstructions: cast(uint) (numInstructions - first),
            numBytes: cast(uint) elementSize,
            target: target,
            value: Guard.Operand(/*isConstant*/ false, source),
        };
        _guards ~= guard;
    }

    // Gives the next instruction a guard: it compares the pointers at `left`
    // and `right`, which refer to `numBytes` bytes. For 0 bytes the guard takes
    // the values that they refer to as equal.
    package(snakebite) void guardPointers(
        in size_t left,
        in size_t right,
        in size_t numBytes,
    ) {
        Guard guard = {
            kind: Guard.Kind.pointers,
            instruction: cast(uint) numInstructions,
            numBytes: cast(uint) numBytes,
            target: left,
            value: Guard.Operand(/*isConstant*/ false, right),
        };
        _guards ~= guard;
    }

    // Gives the next instruction a guard: it compares the pointers to structs
    // at `left` and `right`.
    package(snakebite) void guardObjects(in size_t left, in size_t right) {
        Guard guard = {
            kind: Guard.Kind.objects,
            instruction: cast(uint) numInstructions,
            target: left,
            value: Guard.Operand(/*isConstant*/ false, right),
        };
        _guards ~= guard;
    }

    // Gives the next instruction a guard of the kind `kind` for the address in
    // the frame slot `slot`.
    package(snakebite) void guardAddress(in Guard.Kind kind, in size_t slot) {
        Guard guard = {
            kind: kind,
            instruction: cast(uint) numInstructions,
            target: slot,
        };
        _guards ~= guard;
    }

    // Gives the next instruction a guard: a function gets the address of the
    // temporary at `place`, which has `size` bytes.
    package(snakebite) void guardTemporary(in size_t place, in size_t size) {
        Guard guard = {
            kind: Guard.Kind.temporary,
            instruction: cast(uint) numInstructions,
            numBytes: cast(uint) size,
            target: place,
        };
        _guards ~= guard;
    }

    // Gives the code since `start` a guard: it copies `array`, a static array
    // of `numElements` elements and `numBytes` bytes that is at `source`, to
    // `target`. dmd has one array for the two while it compiles.
    package(snakebite) void guardShared(
        in Position start,
        in Guard.Array array,
        in size_t target,
        in size_t source,
        in size_t numBytes,
        in size_t numElements,
    ) {
        const first = start._numInstructions;
        Guard guard = {
            kind: Guard.Kind.shared_,
            array: array,
            instruction: cast(uint) first,
            numInstructions: cast(uint) (numInstructions - first),
            numBytes: cast(uint) numBytes,
            numElements: cast(uint) numElements,
            target: target,
            value: Guard.Operand(/*isConstant*/ false, source),
        };
        insertGuard(guard);
    }

    // Gives the call `instruction` a guard: the variable or the temporary at
    // `target` gets the static array `array`, of `numBytes` bytes, that the
    // function returns.
    package(snakebite) void guardResult(
        in size_t instruction,
        in Guard.Array array,
        in size_t target,
        in size_t numBytes,
    ) {
        if (_isAbandoned)
            return;
        Guard guard = {
            kind: Guard.Kind.shared_,
            array: array,
            instruction: cast(uint) instruction,
            numBytes: cast(uint) numBytes,
            target: target,
        };
        insertGuard(guard);
    }

    // Gives the call `instruction` a guard: the function returns the static
    // array, of `numBytes` bytes, that the call returns.
    package(snakebite) void guardReturnedResult(
        in size_t instruction,
        in size_t numBytes,
    ) {
        if (_isAbandoned)
            return;
        Guard guard = {
            kind: Guard.Kind.returned,
            array: Guard.Array(Guard.Source.call),
            instruction: cast(uint) instruction,
            numBytes: cast(uint) numBytes,
        };
        insertGuard(guard);
    }

    // Gives the next instruction a guard: the function returns the static array
    // `array`, which is at `source` and has `numBytes` bytes.
    package(snakebite) void guardReturned(
        in Guard.Array array,
        in size_t source,
        in size_t numBytes,
    ) {
        Guard guard = {
            kind: Guard.Kind.returned,
            array: array,
            instruction: cast(uint) numInstructions,
            numBytes: cast(uint) numBytes,
            value: Guard.Operand(/*isConstant*/ false, source),
        };
        _guards ~= guard;
    }

    // The variable at `place`, which has `size` bytes, has a part in a copy
    // that `guardShared` or `guardReturned` is for.
    package(snakebite) void noteHolder(in size_t place, in size_t size) {
        Guard guard = {
            kind: Guard.Kind.holder,
            instruction: cast(uint) numInstructions,
            numBytes: cast(uint) size,
            target: place,
        };
        _guards ~= guard;
    }

    // Another iteration of a loop can come again to the declaration, which
    // starts at `start`, of the struct or the static array at `place`, which
    // has `size` bytes.
    package(snakebite) void guardRenewed(
        in Position start,
        in size_t place,
        in size_t size,
    ) {
        Guard guard = {
            kind: Guard.Kind.renewed,
            instruction: cast(uint) start._numInstructions,
            numBytes: cast(uint) size,
            target: place,
        };
        insertGuard(guard);
    }

    // Adds `guard`, whose instruction can be before those of other guards. It
    // comes first at its instruction.
    private void insertGuard(in Guard guard) {
        import std.algorithm.mutation: bringToFront;

        // Not `auto`, which is `const` here: the loop changes it.
        size_t index = _guards.length;
        while (index != 0
                && _guards.data[index - 1].instruction >= guard.instruction)
            --index;
        const isLast = index == _guards.length;
        _guards ~= guard;
        if (!isLast)
            bringToFront(_guards.data[index .. $ - 1], _guards.data[$ - 1 .. $]);
    }

    // Writes the code in `part` again. dmd does not run it again while it
    // compiles.
    package(snakebite) void repeatWhenRun(in Part part) {
        const start = position;
        repeatInstructions(part);
        skipWhileCompiling(start);
    }

    // The code since `middle` finds a part of an expression that comes in the
    // source before the part whose code is from `first` to there. Native code
    // finds it where it is. While the program compiles, it is the first of the
    // two. Each is complete, as for `exchange`.
    package(snakebite) void runFirst(in Position first, in Position middle) {
        const numFirst = numInstructions - middle._numInstructions;
        const numLater = middle._numInstructions - first._numInstructions;
        if (numFirst == 0 || numLater == 0)
            return;
        // It is at its last instruction, so the guards stay in order.
        Guard guard = {
            kind: Guard.Kind.first,
            instruction: cast(uint) lastInstruction,
            numInstructions: cast(uint) numFirst,
            numBefore: cast(uint) numLater,
        };
        _guards ~= guard;
    }

    // As `guardNext` with the kind `stopIfEmpty`, for the slice at `slice`.
    package(snakebite) void stopIfEmpty(
        in size_t slice,
        in uint node,
        in ubyte construct,
    ) {
        Guard guard = {
            kind: Guard.Kind.stopIfEmpty,
            construct: construct,
            instruction: cast(uint) numInstructions,
            node: node,
            target: slice,
        };
        _guards ~= guard;
    }

    // The code since `start` copies the elements of a slice to those of the one
    // at `target`. dmd does nothing for a target with none while it compiles.
    package(snakebite) void skipIfEmpty(in Position start, in size_t target) {
        const first = start._numInstructions;
        Guard guard = {
            kind: Guard.Kind.skippedIfEmpty,
            instruction: cast(uint) first,
            numInstructions: cast(uint) (numInstructions - first),
            target: target,
        };
        _guards ~= guard;
    }

    // dmd does not run the code since `start` while it compiles.
    package(snakebite) void skipWhileCompiling(in Position start) {
        const first = start._numInstructions;
        if (numInstructions == first)
            return;
        // No run comes to the other guards of the code. Its first instruction
        // can be the first one of a shorter part that no run needs.
        bool isInside(in Guard guard) {
            return guard.instruction > first || (guard.instruction == first
                && guard.kind == Guard.Kind.skipped);
        }
        while (_guards.length != 0 && isInside(_guards.data[$ - 1]))
            _guards.truncate(_guards.length - 1);
        Guard guard = {
            kind: Guard.Kind.skipped,
            instruction: cast(uint) first,
            numInstructions: cast(uint) (numInstructions - first),
        };
        _guards ~= guard;
    }

    // Writes to `destination` whether the program compiles while the code
    // runs: one byte.
    package(snakebite) void loadIsCompiling(in size_t destination) {
        guardNext(Guard.Kind.compiling);
        emit(&opConstant, destination, addConstant(false), bool.sizeof);
        // The guard selects this one.
        addConstant(true);
    }

    // Starts the frame with the storage that the function declares.
    package(snakebite) void beginFrame(in SlotLayout declared)
        @safe @nogc nothrow pure
    {
        code.frameSize = declared.size;
        code.frameAlignment = declared.alignment;
    }

    // Records that the declared storage at `offset` holds a value of `size`
    // bytes. A zero-size value has an address of its own.
    package(snakebite) void addDeclared(in size_t offset, in size_t size) {
        import snakebite.backends.bytecode.inlining: InlineBody;

        code.allocations ~= InlineBody.FrameRange(offset, size == 0 ? 1 : size);
    }

    // Storage in the frame for a variable of the function.
    package(snakebite) size_t reserveVariable(in TypeFacts facts) {
        return code.growFrame(facts);
    }

    // Storage in the frame for a value that only the code itself reads.
    package(snakebite) size_t reserveTemporary(in TypeFacts facts) {
        return code.growFrame(facts);
    }

    // Where an instruction leaves its result: a place in the frame, or null
    // when `placeResult` gives the place later.
    package(snakebite) alias Destination = Nullable!size_t;

    // The compiler found that the program is not valid: nothing runs the
    // code, so no rule for its results holds any more.
    package(snakebite) void abandon() @safe @nogc nothrow pure {
        _isAbandoned = true;
    }

    package(snakebite) bool isAbandoned() const @safe @nogc nothrow pure {
        return _isAbandoned;
    }

    // The instruction that was written last.
    package(snakebite) size_t lastInstruction() const
        @safe @nogc nothrow pure
    {
        return numInstructions - 1;
    }

    package(snakebite) size_t numInstructions() const @safe @nogc nothrow pure {
        return code.instructions.data.length;
    }

    package void emit(
        Instruction.Handler handler,
        in size_t destination,
        in size_t source,
        in size_t width,
        in size_t sourceWidth = 0,
    ) {
        code.emit(handler, destination, source, width, sourceWidth);
    }

    // What an instruction has as its destination until `placeResult` gives it
    // the place.
    private enum size_t noPlace = discardResult - 1;

    // An instruction whose `destination` is an address.
    package void emit(
        Instruction.Handler handler,
        in Address destination,
        in size_t source,
        in size_t width,
    ) {
        recordOperand(handler, Place.Field.destination, destination);
        emit(handler, destination.word, source, width);
    }

    // An instruction whose `source` is an address.
    package void emit(
        Instruction.Handler handler,
        in size_t destination,
        in Address source,
        in size_t width,
        in size_t sourceWidth = 0,
    ) {
        recordOperand(handler, Place.Field.source, source);
        emit(handler, destination, source.word, width, sourceWidth);
    }

    // An instruction whose `sourceWidth` is an address.
    package void emit(
        Instruction.Handler handler,
        in size_t destination,
        in size_t source,
        in size_t width,
        in Address sourceWidth,
    ) {
        recordOperand(handler, Place.Field.sourceWidth, sourceWidth);
        emit(handler, destination, source, width, sourceWidth.word);
    }

    // The address goes into the instruction that `emit` appends next. The
    // handler says which fields may hold one.
    private void recordOperand(
        in Instruction.Handler handler,
        in Place.Field field,
        in Address address,
    ) {
        import std.conv: text;

        if (!recordsAddress(address.target))
            return;
        Roles roles;
        const known = rolesOf(handler, roles);
        const sourceRole = field == Place.Field.source
            ? roles.source
            : roles.sourceWidth;
        const role = field == Place.Field.destination
            ? roles.destination
            : sourceRole;
        if (!known || role != Role.address)
            internalFailure(text(
                "this handler holds no address in `",
                field,
                "`",
            ));
        if (!address.isNull)
            code.relocs ~= Reloc(
                Place(
                    Place.Section.instruction,
                    field,
                    code.instructions.length,
                ),
                address.target,
            );
    }

    // Whether the word of `target` has a record: in a save each word does,
    // and in a compile to RAM a name does, which `Program.complete` turns
    // into the address of its symbol.
    package bool recordsAddress(in Target target) {
        return _program.recordsAddresses || _program.plans.isNamed(target);
    }

    package size_t addConstant(in long value) {
        code.constants ~= value;
        return code.constants.length - 1;
    }

    package size_t addConstant(in Address address) {
        if (!address.isNull && recordsAddress(address.target))
            code.relocs ~= Reloc(
                Place(
                    Place.Section.constant,
                    Place.Field.word,
                    code.constants.length,
                ),
                address.target,
            );
        return addConstant(cast(long) address.word);
    }

    // Copies the `width` bytes of a constant at `constant` to `destination`.
    package(snakebite) void loadConstant(
        in size_t destination,
        in Address constant,
        in size_t width,
    ) {
        emit(
            &opStaticLoad,
            destination,
            constant,
            width,
            Instruction.immutableSource,
        );
    }

    // Copies a value, unless it is in its place in the frame already. A copy to
    // its own place behind a pointer stays: it fails when the pointer is null.
    package(snakebite) void copyValue(
        in size_t destination,
        in size_t source,
        in size_t width,
    ) {
        if (destination != source || !isInFrame(destination))
            emit(&opCopy, destination, source, width);
    }

    // `destination = left op right` for a three-address handler.
    package(snakebite) void combine(
        Instruction.Handler handler,
        in size_t destination,
        in size_t left,
        in size_t right,
        in size_t width,
    ) {
        emit(handler, destination, left, width, right);
    }

    // As above, for a result that can wait for its place.
    package(snakebite) void combine(Right)(
        Instruction.Handler handler,
        in Destination destination,
        in size_t left,
        in Right right,
        in size_t width,
    ) {
        combine(handler, destination.get(noPlace), left, right, width);
        _numUnplaced += destination.isNull;
    }

    // As above, with a constant right operand.
    package(snakebite) void combine(
        Instruction.Handler handler,
        in size_t destination,
        in size_t left,
        in Address right,
        in size_t width,
    ) {
        emit(constantForm(handler), destination, left, width, right);
    }

    // Converts the value at `source` to `destination`, for a kind of cast that
    // one instruction does.
    package(snakebite) void convert(
        in CastKind kind,
        in size_t destination,
        in size_t source,
        in size_t width,
        in size_t sourceWidth = 0,
    ) {
        emit(castOp(kind), destination, source, width, sourceWidth);
    }

    // As above, for a result that can wait for its place.
    package(snakebite) void convert(
        in CastKind kind,
        in Destination destination,
        in size_t source,
        in size_t width,
        in size_t sourceWidth,
    ) {
        convert(kind, destination.get(noPlace), source, width, sourceWidth);
        _numUnplaced += destination.isNull;
    }

    // Converts the value at `source`, of a type with the facts `from`, to one
    // of a type with the facts `to`, for a kind that reads the whole value.
    package(snakebite) void convertNumber(
        in CastKind kind,
        in Destination destination,
        in size_t source,
        in TypeFacts to,
        in TypeFacts from,
    ) {
        with (CastKind) final switch (kind) {
            case complexToReal, complexToImaginary, complexWidth,
                    realToComplex, imaginaryToComplex, floatToPointer,
                    pointerToFloat, floatWidth:
                return convert(kind, destination, source, to.size, from.size);
            case complexToIntegral, floatToIntegral:
                return convert(
                    kind,
                    destination,
                    source,
                    castSizeWithSignedness(to.size, to.isUnsigned),
                    from.size,
                );
            case integralToComplex, integralToFloat:
                return convert(
                    kind,
                    destination,
                    source,
                    to.size,
                    castSizeWithSignedness(from.size, from.isUnsigned),
                );
            case copy, classReference, zero, truth, sarrayToSlice,
                    sarrayToPointer, sliceToPointer, pointerToArray,
                    pointerToIntegral, delegateToPointer, reinterpretSlice,
                    narrow, widenSigned, widenUnsigned:
                internalFailure("this kind does not read a whole number");
        }
    }

    // Replaces the floating point value at `left`, `width` bytes, with the
    // remainder of its division by the one at `right`.
    package(snakebite) void floatingRemainder(
        in size_t left,
        in size_t right,
        in size_t width,
    ) {
        emit(&opFloatModulo, left, right, width);
    }

    // As `negate`, for a floating point value.
    package(snakebite) void negateFloating(in size_t place, in size_t width) {
        emit(&opFloatNegate, place, unused, width);
    }

    // As `reduceToBool`, for a floating point value.
    package(snakebite) void reduceFloatingToBool(
        in size_t place,
        in size_t width,
    ) {
        emit(&opFloatToBool, place, place, width);
    }

    // Replaces the value at `place`, `width` bytes, with its negation.
    package(snakebite) void negate(in size_t place, in size_t width) {
        emit(&opNegate, place, unused, width);
    }

    // Replaces the value at `place`, `width` bytes, with its complement.
    package(snakebite) void complement(in size_t place, in size_t width) {
        emit(&opComplement, place, unused, width);
    }

    // Replaces the value at `place`, `width` bytes, with its truth: one byte.
    package(snakebite) void reduceToBool(in size_t place, in size_t width) {
        emit(&opCastToBool, place, unused, width);
    }

    // Replaces the value at `place`, `width` bytes, with the negation of its
    // truth: one byte.
    package(snakebite) void reduceToNot(in size_t place, in size_t width) {
        emit(&opLogicalNot, place, unused, width);
    }

    // Replaces the first byte at `left` with the answer whether the values
    // there and at `right` are equal, as `plan` says, or are not when
    // `isNegated`.
    package(snakebite) void compareValues(
        in EqualityPlan plan,
        in size_t left,
        in size_t right,
        in bool isNegated,
    ) {
        final switch (plan.kind) with (EqualityPlan.Kind) {
            case equal, different: {
                const answer = (plan.kind == equal) != isNegated;
                emit(&opConstant, left, addConstant(answer), bool.sizeof);
                return;
            }
            case bytes:
                emit(&opStaticArrayEqual, left, right, plan.size);
                break;
            case elements:
                emit(&opArrayEqual, left, right, plan.size);
                break;
        }
        if (isNegated)
            reduceToNot(left, bool.sizeof);
    }

    // Copies the elements of the slice at `source` to those of the one at
    // `target` when D permits it: they have one length and no common memory.
    // The byte at `conforms`, where there is space for a slice, then says yes.
    // `check` writes the code that does not go on when it says no.
    package(snakebite) void copyConformingElements(Check)(
        in size_t target,
        in size_t source,
        in size_t elementSize,
        in size_t conforms,
        scope Check check,
    ) {
        import snakebite.native.value: arrayValueSize;

        copyValue(conforms, target, arrayValueSize);
        emit(&opSlicesConform, conforms, source, elementSize);
        check();
        copyElements(target, source, elementSize);
    }

    // Copies the elements of the slice at `source` to those of the one at
    // `target`, with no check.
    package(snakebite) void copyElements(
        in size_t target,
        in size_t source,
        in size_t elementSize,
    ) {
        emit(&opSliceCopy, target, source, elementSize);
    }

    // Copies the `elementSize` bytes at `value` to each element of the slice at
    // `target`.
    package(snakebite) void fillElements(
        in size_t target,
        in size_t value,
        in size_t elementSize,
    ) {
        emit(&opSliceFill, target, value, elementSize);
    }

    // The place of the bytes at `displacement` after the ones at `place`.
    package(snakebite) static size_t placeAfter(
        in size_t place,
        in size_t displacement,
    ) @safe @nogc nothrow pure {
        // The displacement of an indirect place is in its low bits.
        return place + displacement;
    }

    // The place of the value whose address is in the frame at `slot`.
    package(snakebite) static size_t placeBehind(in size_t slot)
        @safe @nogc nothrow pure
    {
        return indirectStorage(slot);
    }

    // The place that `place`, which is at or after an address in the frame of
    // another function, has for this one. `frame` is the place of that frame.
    package(snakebite) size_t behindAddressOf(
        in size_t frame,
        in size_t place,
    )
    in (!isInFrame(place))
    {
        const slot = reserveTemporary(TypeFacts.pointer);
        copyValue(slot, placeAfter(frame, place.addressSlotOf), size_t.sizeof);
        return withAddressSlot(place, slot);
    }

    // Where the frame has what says where `place` is: the storage itself, or
    // the address before it.
    package(snakebite) static size_t frameSlotOf(in size_t place)
        @safe @nogc nothrow pure
    {
        return isInFrame(place) ? place : place.addressSlotOf;
    }

    // `place`, which is at or after an address in a frame slot that the program
    // can change, as a place whose address the program cannot change.
    package(snakebite) size_t withOwnAddress(in size_t place)
    in (!isInFrame(place))
    {
        const slot = reserveTemporary(TypeFacts.pointer);
        copyValue(slot, addressSlotOf(place), size_t.sizeof);
        return withAddressSlot(place, slot);
    }

    // Whether `place` is in the frame, and not at an address that the frame
    // has.
    package(snakebite) static bool isInFrame(in size_t place)
        @safe @nogc nothrow pure
    {
        return place.isFrameOperand;
    }

    // Writes the address of `place` to `destination`. `named` says if it is the
    // address of a variable that the program takes by its name, and `width` is
    // the size of a static array that is one.
    package(snakebite) void loadAddress(
        in size_t destination,
        in size_t place,
        in AddressOf named = AddressOf.place,
        in size_t width = size_t.sizeof,
    ) {
        emit(
            &opFrameAddress,
            destination,
            place,
            width,
            named,
        );
    }

    // Writes the address of the frame to `destination`, for a function in this
    // one that uses its variables. `settleFrameAddresses` or `moveToClosure`
    // can give the code another value there. The other parameters are for
    // `guardNext`: a run while the program compiles stops at it.
    package(snakebite) void loadFrameAddress(
        in size_t destination,
        in uint node,
        in ubyte construct,
    ) {
        guardNext(Guard.Kind.stop, node, construct);
        loadAddress(destination, firstWord, AddressOf.wholeFrame);
        _hasFrameAddresses = true;
    }

    // The place of the word of the frame that a function gets first: where the
    // variables of the function around it are, or `this`.
    package(snakebite) enum size_t firstWord = 0;

    // Whether another function gets the address of the frame.
    package(snakebite) bool givesFrame() const @safe @nogc nothrow pure {
        return _hasFrameAddresses;
    }

    // No function uses a variable of this one, so what `loadFrameAddress`
    // writes is the first word of the frame, or null when the function gets no
    // such word.
    package(snakebite) void giveOwnContext(in bool hasFirstWord) {
        import std.algorithm.mutation: remove;

        if (!_hasFrameAddresses)
            return;
        foreach (index, ref instruction; code.instructions.data) {
            if (!instruction.isOfFrame)
                continue;
            const destination = instruction.destination;
            if (hasFirstWord) {
                instruction = copyOfWord(destination, firstWord);
                continue;
            }
            instruction = Instruction(
                handler: &opConstant,
                destination: destination,
                source: addConstant(/*value*/ 0),
                width: size_t.sizeof,
            );
            // Nothing differs while the program compiles.
            _guards.truncate(_guards.data.remove!(each =>
                each.instruction == index && each.kind == Guard.Kind.stop,
            ).length);
        }
    }

    // Puts `variables` in the closure `closure`, because a function that uses
    // them can run after this one. `hasFirstWord` is as for `giveOwnContext`. A run while the program compiles stops,
    // as for `guardNext`.
    //
    // This writes the instructions of the function again. It cannot be known
    // before: see `snakebite.backends.bytecode.closures`. A function with no
    // closure does not come here.
    package(snakebite) void moveToClosure(
        in CapturedVariable[] variables,
        in ClosureFrame closure,
        in bool hasFirstWord,
        in uint node,
        in ubyte construct,
    ) {
        import snakebite.backends.bytecode.closures: useClosure;

        endCode;
        _closure = new OwnClosure(reserveTemporary(TypeFacts.pointer), closure);
        code.useClosure(variables, _closure._slot);
        if (hasFirstWord)
            _closure._copied ~= ClosureSlot(
                sourceOffset: firstWord,
                closureOffset: 0,
                width: size_t.sizeof,
            );
        foreach (ref variable; variables)
            if (variable.isParameter)
                _closure._copied ~= ClosureSlot(
                    sourceOffset: variable.place,
                    closureOffset: variable.closureOffset,
                    width: variable.facts.size,
                );
        _declarations.truncate(0);
        _guards.truncate(0);
        Guard stop = {
            kind: Guard.Kind.stop,
            construct: construct,
            node: node,
        };
        _guards ~= stop;
    }

    // The function around this one whose context is in the frame slots
    // `contexts` has `variables` in a closure.
    package(snakebite) void useOuterClosure(
        in CapturedVariable[] variables,
        in size_t[] contexts,
    ) {
        import snakebite.backends.bytecode.closures: useOuterClosure;

        code.useOuterClosure(variables, contexts);
    }

    // The function around this one whose context is in the frame slots
    // `contexts` did `giveOwnContext`.
    package(snakebite) void skipOuterFrame(in size_t[] contexts) {
        import snakebite.backends.bytecode.closures: skipOuterFrame;

        code.skipOuterFrame(contexts);
    }

    // The frame slot that holds the address of `place` already, or null.
    package(snakebite) static Destination slotWithAddressOf(in size_t place)
        @safe @nogc nothrow pure
    {
        const isWhole = !place.isFrameOperand && cast(uint) place == 0;
        return isWhole ? Destination(place.addressSlotOf) : Destination.init;
    }

    package(snakebite) void loadWord(in size_t destination, in long value) {
        emit(&opConstant, destination, addConstant(value), size_t.sizeof);
    }

    // Writes `address`, a fixed one, to the frame at `destination`.
    package(snakebite) void loadFixedAddress(
        in size_t destination,
        in Address address,
    ) {
        emit(&opConstant, destination, addConstant(address), size_t.sizeof);
    }

    // Writes the address of the storage that the present thread has of a
    // thread-local variable to the frame at `destination`. `descriptor` is the
    // address of the `TlsDescriptor` of the variable.
    package(snakebite) void loadThreadAddress(
        in size_t destination,
        in Address descriptor,
    ) {
        emit(&opTlsAddress, destination, descriptor, size_t.sizeof);
    }

    // Writes the address of the element `index`, whose size is `stride`, to the
    // frame at `destination`. `base` says what `array` is.
    package(snakebite) void loadElementAddress(
        in size_t destination,
        in IndexBase base,
        in size_t array,
        in size_t stride,
        in size_t index,
    ) {
        final switch (base) with (IndexBase) {
            case slice:
                return emit(&opIndexSlice, destination, array, stride, index);
            case staticArray:
                return emit(&opIndexStatic, destination, array, stride, index);
            case pointer:
                return emit(
                    &opIndexPointer,
                    destination,
                    array,
                    stride,
                    index,
                );
        }
    }

    // Ends the program with an `AssertError` unless one of the `width` bytes
    // at `place` is not zero.
    package(snakebite) void checkAssertion(
        in size_t place,
        in size_t width,
        in string message,
        in string fileName,
        in size_t line,
    ) {
        code.assertSites ~= AssertSite(message, fileName, line);
        emit(&opAssert, place, code.assertSites.length - 1, width);
    }

    // Raises an assertion with a message stored as a slice in the frame.
    package(snakebite) void raiseAssertion(
        const(CallPlan)* plan,
        in size_t message,
        in size_t fileLength,
        in Address fileName,
        in size_t line,
    ) {
        import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;

        const sourceLength = reserveTemporary(pointerFacts);
        loadWord(sourceLength, cast(long) fileLength);
        const location = fileAndLine(fileName, line);
        enum calleeOffset = 0;
        enum fileArgument = 0;
        enum lineArgument = 1;
        callNative(
            plan,
            [
                Arg(message + arrayLengthOffset, calleeOffset, size_t.sizeof),
                Arg(message + arrayPointerOffset, calleeOffset, size_t.sizeof),
                Arg(sourceLength, calleeOffset, size_t.sizeof),
                location[fileArgument],
                location[lineArgument],
            ],
            /*returnWidth*/ 0,
            discardResult,
        );
    }

    // The first arguments of a druntime hook that takes the file and the line
    // of a check that failed.
    package(snakebite) Arg[2] fileAndLine(in Address fileName, in size_t line)
    {
        const fileOffset = reserveTemporary(pointerFacts);
        emit(&opConstant, fileOffset, addConstant(fileName), size_t.sizeof);
        const lineOffset = reserveTemporary(pointerFacts);
        emit(
            &opConstant,
            lineOffset,
            addConstant(cast(long) line),
            uint.sizeof,
        );
        return [
            Arg(fileOffset, /*calleeOffset*/ 0, size_t.sizeof),
            Arg(lineOffset, /*calleeOffset*/ 0, uint.sizeof),
        ];
    }

    // Writes the address of the class information of the object that the
    // reference in the frame at `object` refers to into the frame at
    // `destination`.
    package(snakebite) void loadClassInfo(
        in size_t destination,
        in size_t object,
    ) {
        // The first word of an object has the address of its virtual table, and
        // the first word of the table the one of the class information.
        emit(&opLoadIndirect, destination, object, size_t.sizeof);
        emit(&opLoadIndirect, destination, destination, size_t.sizeof);
    }

    // The test of the class of an object that a cast to a derived class does.
    package(snakebite) static struct ClassTest {
        // The places in the frame of the reference to the object, and of what
        // only the test uses: the class information of the object and the one
        // of the class, and the answer. Each has one word.
        package(snakebite) size_t object;
        package(snakebite) size_t objectInfo;
        package(snakebite) size_t targetInfo;
        package(snakebite) size_t result;
        // The class information of the class.
        package(snakebite) Address target;
        // Whether no class derives from the class.
        package(snakebite) bool isFinal;
    }

    // Makes the reference of `test` null when its object is not of the class.
    // `isBaseOf` is the plan of that hook of druntime.
    package(snakebite) void castObject(
        in ClassTest test,
        const(CallPlan)* isBaseOf,
    ) {
        PendingJumps isDone;
        addPending(
            isDone,
            branch(/*jumpWhen*/ false, test.object, size_t.sizeof),
        );
        loadClassInfo(test.objectInfo, test.object);
        loadFixedAddress(test.targetInfo, test.target);
        // The `final` rule of druntime's `_d_cast`: no class derives from a
        // `final` target, so `_d_paint_cast` compares the exact class of the
        // object.
        if (test.isFinal) {
            emit(&opEqual, test.objectInfo, test.targetInfo, size_t.sizeof);
            addPending(
                isDone,
                branch(/*jumpWhen*/ true, test.objectInfo, bool.sizeof),
            );
        } else {
            enum resultWidth = int.sizeof;
            callNative(
                isBaseOf,
                [
                    Arg(test.objectInfo, /*calleeOffset*/ 0, size_t.sizeof),
                    Arg(test.targetInfo, /*calleeOffset*/ 0, size_t.sizeof),
                ],
                resultWidth,
                test.result,
            );
            addPending(
                isDone,
                branch(/*jumpWhen*/ true, test.result, resultWidth),
            );
        }
        emit(&opZero, test.object, 0, size_t.sizeof);
        resolveHere(isDone);
    }

    // Calls a druntime hook, which has the call plan `plan`.
    package(snakebite) void callHook(
        const(CallPlan)* plan,
        Arg[] arguments,
    ) {
        ++code.hookSites;
        callNative(plan, arguments, /*returnWidth*/ 0, discardResult);
    }

    // Calls the native code that `plan` is of. `arguments` are places in the
    // frame. The result of `returnWidth` bytes goes to `destination`, which is
    // `discardResult` for a function that gives none.
    package(snakebite) void callNative(
        const(imported!"snakebite.ffi.callplan".CallPlan)* plan,
        Arg[] arguments,
        in size_t returnWidth,
        in size_t destination,
    ) {
        call(CallSite.native(plan, arguments, returnWidth), destination);
    }

    // Calls the callee of `site`, whose arguments are not in a call window. The
    // result goes to `destination`, as for `callNative`.
    package(snakebite) void call(CallSite site, in size_t destination) {
        code.callSites ~= site;
        emit(&opCall, destination, code.callSites.length - 1, unused);
    }

    // As above, for a result that waits for its place.
    package(snakebite) void call(CallSite site) {
        call(site, noPlace);
        ++_numUnplaced;
    }

    // A jump to `target`, or to where `patchTarget` says later. Returns the
    // index of the instruction.
    package(snakebite) size_t jump(in size_t target = 0) {
        const index = numInstructions;
        emit(&opJump, target, unused, unused);
        return index;
    }

    // A branch that is taken when the truth of the value at `place` is
    // `jumpWhen`. `patchTarget` says where it goes. Returns the index of the
    // instruction.
    package(snakebite) size_t branch(
        in bool jumpWhen,
        in size_t place,
        in size_t width,
    ) {
        const index = numInstructions;
        emit(jumpWhen ? &opBranchTrue : &opBranchFalse, place, unused, width);
        return index;
    }

    // A branch that is taken when the answer of the comparison is `jumpWhen`,
    // as `branch`.
    package(snakebite) size_t branchOnComparison(
        in Comparison comparison,
        in CompareKind kind,
        in bool jumpWhen,
        in size_t left,
        in size_t right,
        in size_t width,
    ) {
        const index = numInstructions;
        emit(
            fusedBranchHandler(comparison, kind, jumpWhen, /*constant*/ false),
            left,
            right,
            width,
        );
        return index;
    }

    // As above, with a constant right operand.
    package(snakebite) size_t branchOnComparison(
        in Comparison comparison,
        in CompareKind kind,
        in bool jumpWhen,
        in size_t left,
        in Address right,
        in size_t width,
    ) {
        const index = numInstructions;
        emit(
            fusedBranchHandler(comparison, kind, jumpWhen, /*constant*/ true),
            left,
            right,
            width,
        );
        return index;
    }

    // Patches a still-pending jump or branch with the instruction index its
    // own target is now known to start at - the same instruction-index
    // currency `bindInstructionReferences` later turns into a real address,
    // via the same field each opcode keeps it in (`branchTargetField`).
    package(snakebite) void patchTarget(
        in size_t instructionIndex,
        in size_t target,
    ) {
        *targetOf(instructionIndex) = target;
    }

    // What a field gets that the handler of the instruction does not read.
    private enum size_t unused = 0;

    private size_t* targetOf(in size_t instructionIndex) {
        // `auto`: the caller writes the target.
        auto field = branchTargetField(code.instructions[instructionIndex]);
        if (field is null)
            internalFailure(
                "patchTarget met an instruction without a branch target",
            );
        return field;
    }

    // Jumps and branches with one target that is not known yet. Each keeps
    // the index of the one before it where its target goes, so that a list
    // takes no memory.
    package(snakebite) struct PendingJumps {
        private enum size_t noJump = size_t.max;
        private size_t _last = noJump;

        package(snakebite) bool isEmpty() const @safe @nogc nothrow pure {
            return _last == noJump;
        }
    }

    package(snakebite) void addPending(
        ref PendingJumps pending,
        in size_t instructionIndex,
    ) {
        patchTarget(instructionIndex, pending._last);
        pending._last = instructionIndex;
    }

    // Gives each jump of `pending` the target `target`.
    package(snakebite) void resolve(
        ref PendingJumps pending,
        in size_t target,
    ) {
        import std.algorithm.comparison: max;

        while (!pending.isEmpty) {
            // `auto`: it gets the target.
            auto field = targetOf(pending._last);
            pending._last = *field;
            *field = target;
            _lastTarget = max(_lastTarget, target);
        }
    }

    // The next instruction, to which jumps can go that come later.
    package(snakebite) size_t targetHere() @safe @nogc nothrow pure {
        return _lastTarget = numInstructions;
    }

    // As above, for the next instruction as the target.
    package(snakebite) void resolveHere(ref PendingJumps pending) {
        resolve(pending, numInstructions);
    }

    // Returns the result of `instruction`, which waits for its place. `facts`
    // is of that result.
    package(snakebite) void returnResult(
        in size_t instruction,
        in TypeFacts facts,
    ) {
        if (_isAbandoned)
            return;
        // It is in the frame only when the instruction cannot write the place
        // of the result of the function.
        const place = code.nextStorage(facts);
        placeResult(instruction, place, facts);
        if (returnsInPlace(place, facts.size)) {
            returnVoid;
            return;
        }
        code.growFrame(facts);
        returnValue(place, facts.size);
    }

    // As `returnValue`, for the value at `place`, which can be the one that the
    // last instruction made.
    package(snakebite) void returnLast(in size_t place, in size_t width) {
        if (returnsInPlace(place, width))
            returnVoid;
        else
            returnValue(place, width);
    }

    // Whether the last instruction makes the `width` bytes at `place` and now
    // writes them where the caller wants them.
    private bool returnsInPlace(in size_t place, in size_t width) {
        // A jump can come here with another value, and an instruction before a
        // mark can stay without the return.
        const isAlone = numInstructions > _lastTarget
            && numInstructions > _lastMark;
        return isAlone && code.writesReturnPlace(
            code.instructions.data[lastInstruction],
            place,
            width,
            _returnSlot,
        );
    }

    // The place where the caller wants the result, for a function that makes it
    // there. The caller always gives storage: see `ReturnPlace.bind`.
    package(snakebite) size_t returnPlace() {
        if (_returnSlot == size_t.max)
            _returnSlot = code.reserveTemp(pointerFacts);
        return placeBehind(_returnSlot);
    }

    // Whether `place` is in that place.
    package(snakebite) bool isInReturnPlace(in size_t place) const {
        return _returnSlot != size_t.max && !isInFrame(place)
            && addressSlotOf(place) == _returnSlot;
    }

    // Returns the value at `place`, or nothing.
    package(snakebite) void returnValue(in size_t place, in size_t width) {
        emit(&opReturn, unused, place, width);
    }

    package(snakebite) void returnVoid() {
        emit(&opReturnVoid, unused, unused, unused);
    }

    // Ends a function that returns a value, for a path that does not return
    // one. A program that dmd accepts can have such a path, because the rules
    // of dmd for the end of a function are not exact. The program then stops
    // with a message that names the function by `fileName` and `line`.
    package(snakebite) void trapAtEnd(in string fileName, in size_t line) {
        const zero = reserveTemporary(pointerFacts);
        emit(&opConstant, zero, addConstant(0), size_t.sizeof);
        code.assertSites ~= AssertSite(
            "internal error: control reached the end of a non-void function",
            fileName,
            line,
        );
        emit(&opAssert, zero, code.assertSites.length - 1, size_t.sizeof);
    }

    package size_t windowBaseSlot() {
        if (_windowSlot == size_t.max)
            // The VM writes it when the function starts, with no
            // instruction naming it, so copy forwarding must not see it.
            _windowSlot = code.reserveStorage(pointerFacts);
        return _windowSlot;
    }

    // The window of a call from the windows that are open now. `parameters` is
    // the part of the callee's frame that holds its parameters, with the
    // alignment of that frame. `result` is of a result that nothing reads. It
    // takes the frame slot that holds where the windows start.
    package(snakebite) CallSite.Window windowOf(
        in SlotLayout parameters,
        in TypeFacts result,
    ) {
        const window = CallSite.Window.of(
            windowBaseSlot,
            _windowDepth,
            parameters.alignment,
            parameters.size,
            result.size,
            result.alignment,
        );
        if (window.alignment > code.frameAlignment)
            code.frameAlignment = window.alignment;
        if (result.alignment > code.frameAlignment)
            code.frameAlignment = result.alignment;
        if (window.end > code.windowReach)
            code.windowReach = window.end;
        return window;
    }

    package size_t windowDepth() const @safe @nogc nothrow pure {
        return _windowDepth;
    }

    // Opens `window` for the arguments of its call: a call among them gets a
    // window after it. The window is open while the result lives, and the
    // writer must not move in that time.
    package(snakebite) OpenWindow openWindow(in CallSite.Window window)
        return @safe @nogc nothrow pure
    {
        return openWindow(window.end);
    }

    // As above, for windows that use `depth` bytes together.
    package OpenWindow openWindow(in size_t depth)
        return @safe @nogc nothrow pure
    {
        const outer = _windowDepth;
        _windowDepth = depth;
        return OpenWindow(&_windowDepth, outer);
    }

    package(snakebite) struct OpenWindow {
        private size_t* _depth;
        private size_t _outer;

        @disable this(this);

        ~this() @safe @nogc nothrow pure {
            // It is null in the initial value alone.
            if (_depth !is null)
                *_depth = _outer;
        }
    }

    // Calls through `site`, whose arguments are in `window`, and leaves the
    // result at `destination` or, for `discardResult`, nowhere. `calleeNumber`
    // is a field of the site. A site is large, so the caller lends its own, and
    // it gets the fields of the window here.
    package(snakebite) void callInWindow(
        ref CallSite site,
        in CallSite.Window window,
        in size_t destination,
        in uint calleeNumber = 0,
    ) {
        const siteIndex = code.callSites.length;
        site.useWindow(window);
        site.calleeNumber = calleeNumber;
        code.callSites.append(site);
        const handler = site.kind == CallSite.Kind.indirect
            ? indirectWindowCallHandler(destination)
            : windowCallHandler(destination);
        emit(handler, destination, siteIndex, unused);
        _callsEnd = numInstructions;
    }

    // As above, for a `site` whose callee is the value of a pointer to a
    // function. `signature` is that of the type of the function.
    package(snakebite) void callThroughPointer(
        ref CallSite site,
        const(imported!"snakebite.native.signature".Signature)* signature,
        in CallSite.Window window,
        in size_t destination,
    ) {
        const siteIndex = code.callSites.length;
        site.kind = CallSite.Kind.value;
        site.value.signature = signature;
        site.useWindow(window);
        code.callSites.append(site);
        emit(
            indirectWindowCallHandler(destination),
            destination,
            siteIndex,
            unused,
        );
        _callsEnd = numInstructions;
    }

    // As `callInWindow`, for a result that waits for its place.
    package(snakebite) void callInWindow(
        ref CallSite site,
        in CallSite.Window window,
        in uint calleeNumber,
    ) {
        callInWindow(site, window, noPlace, calleeNumber);
        ++_numUnplaced;
    }

    // Whether the result of `instruction` can go into a window that opens now.
    // The frame of a function that was called starts where that window does, so
    // neither a call after `instruction` nor `instruction` itself can be one.
    package(snakebite) bool canPlaceInWindow(in size_t instruction) const
        @safe @nogc nothrow pure
    {
        return instruction >= _callsEnd;
    }

    // Gives the result of `instruction`, which waits for it, the place
    // `destination`. Nothing read or wrote that place after the instruction.
    // `facts` is of that result.
    package(snakebite) void placeResult(
        in size_t instruction,
        in size_t destination,
        in TypeFacts facts,
    ) {
        if (_isAbandoned)
            return;
        // A call takes the address 0 for a result that nothing uses, and a
        // write through a null pointer has to fail. An instruction before the
        // last one can run before the frame has the address. The frame has the
        // address of the result of the function from the start, and it is not
        // 0.
        const isOfFunction = _returnSlot != size_t.max
            && destination == placeBehind(_returnSlot);
        const isDirect = isInFrame(destination)
            || destination == discardResult
            || isOfFunction
            || (instruction == lastInstruction
                && !isWaitingCall(code.instructions.data[instruction]));
        if (!isDirect) {
            const result = reserveTemporary(facts);
            placeResult(instruction, result, facts);
            copyValue(destination, result, facts.size);
            return;
        }
        placeResultThere(instruction, destination);
    }

    // Whether `instruction` is a call in a window whose result has no place
    // yet.
    private static bool isWaitingCall(in Instruction instruction)
        @safe @nogc nothrow pure
    {
        return instruction.handler is windowCallHandler(noPlace)
            || instruction.handler is indirectWindowCallHandler(noPlace);
    }

    // As above, for a `destination` that the instruction can write itself: one
    // in the frame, or one behind a pointer that is not null and that the frame
    // has before the instruction runs.
    package(snakebite) void placeResultThere(
        in size_t instruction,
        in size_t destination,
    ) {
        if (_isAbandoned)
            return;
        // `auto`: it gets its destination.
        auto waiting = &code.instructions.data[instruction];
        if (waiting.destination != noPlace)
            internalFailure("this result does not wait for a place");
        --_numUnplaced;
        if (waiting.handler is windowCallHandler(noPlace))
            waiting.handler = windowCallHandler(destination);
        else if (waiting.handler is indirectWindowCallHandler(noPlace))
            waiting.handler = indirectWindowCallHandler(destination);
        waiting.destination = destination;
    }

    // Nothing uses the result of `instruction`, which waits for its place.
    // `facts` is of that result.
    package(snakebite) void dropResult(
        in size_t instruction,
        in TypeFacts facts,
    ) {
        // A call has a form with no result. Another instruction stays with its
        // result, because it can fail: a division by zero does.
        const isCall = isWaitingCall(code.instructions.data[instruction]);
        placeResult(
            instruction,
            isCall ? discardResult : reserveTemporary(facts),
            facts,
        );
    }

    // A place in the code: the instructions before it, and their records.
    package(snakebite) struct Position {
        // `uint`, as in a guard: the rules copy positions often.
        private uint _numInstructions;
        private uint _numRelocs;

        // How many instructions are before it.
        package(snakebite) size_t numInstructions() const
            @safe @nogc nothrow pure
        {
            return _numInstructions;
        }

        private Position opBinary(string op)(in Position other) const
        if (op == "+" || op == "-")
        {
            return mixin("Position(_numInstructions ", op,
                " other._numInstructions, _numRelocs ", op,
                " other._numRelocs)");
        }
    }

    package(snakebite) Position position() const @safe @nogc nothrow pure {
        return Position(
            cast(uint) numInstructions,
            cast(uint) code.relocs.length,
        );
    }

    // The code of one part of an expression.
    package(snakebite) struct Part {
        package(snakebite) Position first;
        package(snakebite) Position end;

        package(snakebite) bool hasCode() const @safe @nogc nothrow pure {
            return first != end;
        }

        // Where the part is after `exchange` moved the code of `before`, which
        // was before it, to a place after it.
        package(snakebite) Part without(in Part before) const {
            const moved = before.end - before.first;
            return Part(first - moved, end - moved);
        }
    }

    // The code that declares the variable at `place`.
    private struct Declaration {
        private size_t place;
        private Part code;
    }

    // Exchanges the code from `first` to `middle` with the code from there to
    // the end. Each of the two is complete: it jumps only to its own code or to
    // its end, no result in it waits for a place, and nothing outside jumps
    // into it. Returns where the first one starts now.
    package(snakebite) Position exchange(
        in Position first,
        in Position middle,
    ) {
        import std.algorithm.mutation: bringToFront;

        const end = position;
        const boundary = first + (end - middle);
        if (first == middle || middle == end)
            return boundary;
        const early = Part(first, middle);
        const late = Part(middle, end);
        // `auto`: they change places.
        auto earlyGuards = guardsOf(early);
        auto lateGuards = guardsOf(late);
        shift(early, early, boundary);
        shift(late, late, first);
        shift(earlyGuards, early, boundary);
        shift(lateGuards, late, first);
        bringToFront(
            code.instructions.data
                [first._numInstructions .. middle._numInstructions],
            code.instructions.data[middle._numInstructions .. $],
        );
        bringToFront(
            code.relocs.data[first._numRelocs .. middle._numRelocs],
            code.relocs.data[middle._numRelocs .. $],
        );
        bringToFront(earlyGuards, lateGuards);
        if (_callsEnd > first._numInstructions)
            _callsEnd = numInstructions;
        // A jump to the end of a part can go to the end of the code now.
        _lastTarget = numInstructions;
        return boundary;
    }

    // Writes the code of `part` again: the program runs it a second time and
    // gets its results in the same places. The part is complete, as for
    // `exchange`.
    package(snakebite) void repeat(in Part part) {
        // `auto`: the copies get their place. The array can move, so they are
        // not in it yet.
        auto guards = guardsOf(part).dup;
        shift(guards, part, position);
        repeatInstructions(part);
        foreach (guard; guards)
            _guards ~= guard;
    }

    private void repeatInstructions(in Part part) {
        const start = position;
        if (part.first == part.end)
            return;
        foreach (i; part.first._numInstructions .. part.end._numInstructions) {
            // Not `auto`, which is a reference to an item that can move.
            Instruction copied = code.instructions[i];
            if (factsOf(copied.handler).source == Facts.Word.callSite) {
                // Each call has a site of its own.
                code.callSites ~= code.callSites[copied.source];
                copied.source = code.callSites.length - 1;
                _callsEnd = numInstructions + 1;
            }
            code.instructions ~= copied;
        }
        foreach (i; part.first._numRelocs .. part.end._numRelocs)
            if (code.relocs[i].place.section == Place.Section.instruction)
                code.relocs ~= code.relocs[i];
        const repeated = Part(start, position);
        shift(repeated, part, start);
        _lastTarget = numInstructions;
    }

    // Makes the code in `part`, which was written at `origin`, right for a
    // place that starts at `destination`.
    private void shift(in Part part, in Part origin, in Position destination) {
        const from = origin.first._numInstructions;
        const end = origin.end._numInstructions;
        const to = destination._numInstructions;
        foreach (ref instruction; code.instructions.data
                [part.first._numInstructions .. part.end._numInstructions]) {
            // `auto`: it gets the target.
            auto target = branchTargetField(instruction);
            if (target is null)
                continue;
            if (*target < from || *target > end)
                internalFailure("a jump leaves the code that moves");
            *target = *target - from + to;
        }
        foreach (ref reloc; code.relocs.data
                [part.first._numRelocs .. part.end._numRelocs])
            if (reloc.place.section == Place.Section.instruction)
                reloc.place.index = reloc.place.index - from + to;
    }

    // As above, for the guards `guards` of such a part.
    private static void shift(
        Guard[] guards,
        in Part origin,
        in Position destination,
    ) {
        const from = origin.first._numInstructions;
        const to = destination._numInstructions;
        foreach (ref guard; guards)
            guard.instruction = cast(uint) (guard.instruction - from + to);
    }

    // The guards of the instructions in `part`. They are in the order of the
    // instructions, and most functions have none.
    private Guard[] guardsOf(in Part part) {
        import std.algorithm.iteration: map;
        import std.range: assumeSorted;

        if (_guards.data.length == 0)
            return null;
        // `auto`: a search is not `const`.
        auto instructions =
            _guards.data.map!(guard => guard.instruction).assumeSorted;
        const first =
            instructions.lowerBound(part.first._numInstructions).length;
        const end = instructions.lowerBound(part.end._numInstructions).length;
        return _guards.data[first .. end];
    }

    // The code of an exception.

    // Throws the object whose reference is in the frame at `place`.
    package(snakebite) void throwObject(in size_t place) {
        emit(&opThrow, place, unused, unused);
    }

    // Ends the code of a cleanup. A path that comes here with no exception
    // goes on.
    package(snakebite) void endRange() {
        emit(&opRangeEnd, unused, unused, unused);
    }

    // An exception that the class `type` or a class under it has, and that
    // passes the instructions in `code`, runs the instructions in `cleanup`,
    // which has the `endRange` after it, and then goes on. The first handler
    // that has the instruction is the innermost one.
    package(snakebite) void addCleanup(
        ThrownClass type,
        in CodeRange code,
        in CodeRange cleanup,
    ) {
        addHandler(PendingExceptionHandler(
            type,
            code.first,
            code.end,
            cleanup.first,
            /*catchOffset*/ size_t.max,
            cleanup.end,
        ));
    }

    // As above, for a handler that ends the exception. The code from `handler`
    // on gets the reference to it in the frame at `exception`.
    package(snakebite) void addCatch(
        ThrownClass type,
        in CodeRange code,
        in size_t handler,
        in size_t exception,
    ) {
        addHandler(PendingExceptionHandler(
            type,
            code.first,
            code.end,
            handler,
            exception,
        ));
    }

    private void addHandler(PendingExceptionHandler handler) {
        this.code.exceptionHandlers ~= handler;
    }

    package alias ThrownClass = Linked!TypeInfo_Class;

    // Puts the handlers of the exceptions for the complete function in
    // `handlers`, which has a place for each. `targetOf` says what the word of
    // a class information points at.
    package ExceptionHandler[] putHandlers(TargetOf)(
        ExceptionHandler[] handlers,
        scope TargetOf targetOf,
    ) {
        foreach (index, pending; code.exceptionHandlers.data) {
            handlers[index] = ExceptionHandler(
                pending._type.unready,
                pending._catchOffset,
                pending._bodyStart,
                pending._bodyEnd,
                pending._handler,
                pending._cleanupEnd,
            );
            const target = targetOf(pending._type);
            if (recordsAddress(target))
                recordRelocs(code.relocs, index, handlers[index], target);
        }
        return handlers;
    }

    package size_t numHandlers() const @safe @nogc nothrow pure {
        return code.exceptionHandlers.data.length;
    }

    // How much code there is, to take back what comes after it.
    package(snakebite) struct Mark {
        package(snakebite) Position position;
        private size_t _numCallSites;
        private size_t _lastTarget;
        private size_t _returnSlot;
        private size_t _numGuards;
    }

    package(snakebite) Mark mark() @safe @nogc nothrow pure {
        _lastMark = numInstructions;
        return Mark(
            position,
            code.callSites.data.length,
            _lastTarget,
            _returnSlot,
            _guards.length,
        );
    }

    // Takes back the instructions since `mark`: the code of a part that no
    // path reaches. Nothing before the mark refers to them.
    package(snakebite) void discardSince(in Mark mark)
        @safe @nogc nothrow pure
    {
        import std.algorithm.comparison: min;

        foreach (ref instruction; code.instructions.data
                [mark.position._numInstructions .. $])
            _numUnplaced -= instruction.destination == noPlace;
        code.instructions.truncate(mark.position._numInstructions);
        _callsEnd = min(_callsEnd, mark.position._numInstructions);
        _lastTarget = mark._lastTarget;
        _returnSlot = mark._returnSlot;
        code.callSites.truncate(mark._numCallSites);
        code.relocs.truncate(mark.position._numRelocs);
        // One from before the mark can be for the next instruction.
        _guards.truncate(mark._numGuards);
    }

    // What a complete function holds in addition to its code.
    package struct Shape {
        package ExceptionHandler[] exceptionHandlers;
        package size_t closureOffset = size_t.max;
        package size_t contextOffset = size_t.max;
        package size_t closureSize;
        package uint closureAlignment = 1;
        package ClosureSlot[] closureSlots;
        package size_t[] parameterOffsets;
        package size_t cursorOffset = size_t.max;
        package const(Signature)* signature;
        package HostCallLayout hostCall;
        package bool windowCallable;
    }

    // The function that the code is, after `finish` gave `finished`.
    package Function functionOf(Shape shape, in FinishedCode finished) {
        // `auto`: it gets its records.
        auto result = withFacts(shape, finished.resultPlace);
        recordLocalReferences(result);
        writeHostCodeDistances(result);
        return result;
    }

    // The function that the code is, with no records of its instructions.
    // `resultPlace` is where it writes its result for the caller.
    private Function withFacts(
        Shape shape,
        in ReturnPlace resultPlace,
    ) {
        // `auto`: it gets the parts that the code itself does not give.
        auto result = Function(
            code.instructions,
            code.constants,
            code.callSites,
            code.assertSites,
            shape.exceptionHandlers,
            code.frameSize,
            code.frameAlignment,
            shape.closureOffset,
            shape.contextOffset,
            shape.closureSize,
            shape.closureAlignment,
            shape.closureSlots,
            shape.parameterOffsets,
            shape.cursorOffset,
            shape.signature,
            resultPlace,
        );
        result.hostCall = shape.hostCall;
        result.relocs = code.relocs.data;
        if (_program.recordsAddresses)
            recordRelocs(result.relocs, 0, result);
        result.windowSlot = _windowSlot;
        result.windowBytes = code.windowReach;
        result.windowCallable = shape.windowCallable;
        return result;
    }

    // What the code is. `completeInto` and the run with checks
    // (`GuardedFunction`) have to agree on it.
    package(snakebite) enum Kind {
        // A function of the program. It can run often, so it gets the handlers
        // of `chooseHandlers`, and it counts its events for the JIT.
        function_,
        // An expression that runs one time while the program compiles. To
        // choose its handlers takes longer than that run, so it keeps the
        // general ones. The JIT does not compile it, so it counts no events.
        expression,
    }

    // Makes the function ready to run on `runner`. The instructions have their
    // final operands. `returnFacts` describes the returned value, or is `init`.
    // The function keeps its arrays in `arrays`. This returns the guards for
    // runs at compile time.
    package(snakebite) Guard[] completeInto(
        in Kind kind,
        Function* function_,
        in TypeFacts returnFacts,
        const(Signature)* signature,
        HostCallLayout hostCall,
        ref Runner runner,
        ref FunctionArrays arrays,
    ) {
        import snakebite.backends.bytecode.emitted: chooseHandlers;

        if (_numUnplaced != 0)
            internalFailure("the result of an instruction has no place");
        endCode;
        if (kind == Kind.function_)
            code.chooseHandlers;
        guardDeclarations;
        const resultPlace = _returnSlot == size_t.max
            ? ReturnPlace.init
            : ReturnPlace(_returnSlot, returnFacts.size, returnFacts.alignment);

        Shape shape;
        shape.parameterOffsets =
            arrays.offsets.take(hostCall.parameters.length);
        foreach (i, parameter; hostCall.parameters)
            shape.parameterOffsets[i] = parameter.offset;
        // The caller gives an object as it gives a context.
        if (hostCall.hasHiddenThis)
            shape.contextOffset = hostCall.hiddenThis.offset;
        shape.signature = signature;
        shape.hostCall = hostCall;
        shape.windowCallable = true;
        if (_closure !is null) {
            shape.closureOffset = _closure._slot;
            shape.closureSize = _closure._layout.size;
            shape.closureAlignment = _closure._layout.alignment;
            shape.closureSlots = _closure._copied;
        }
        shape.exceptionHandlers = putHandlers(
            arrays.exceptionHandlers.take(numHandlers),
            (in ThrownClass type) =>
                Target(Target.Kind.hostSymbol, type.word),
        );
        code.instructions.data = arrays.instructions.keep(code.instructions);
        code.constants.data = arrays.constants.keep(code.constants);
        code.callSites.data = arrays.callSites.keep(code.callSites);
        code.assertSites.data = arrays.assertSites.keep(code.assertSites);
        // `auto`: it gets its records.
        auto result = withFacts(shape, resultPlace);
        final switch (kind) with (Kind) {
            case function_:
                recordLocalReferences(
                    result.instructions,
                    _targetWords,
                    _countingSites,
                );
                result.countingSites =
                    arrays.countingSites.keep(_countingSites);
                break;
            case expression:
                recordTargets(result.instructions, _targetWords);
                break;
        }
        result.targetWords = arrays.targetWords.keep(_targetWords);
        writeHostCodeDistances(result);
        *function_ = result;
        if (const reason = Program.complete(
            function_,
            _program.plans,
            runner.jitSetting,
            runner.jitInstance,
        ))
            internalFailure(reason);
        return _guards.data.length == 0
            ? null
            : arrays.guards.keep(_guards.data);
    }

    // Notes that the program takes the address of the variable at `place` by its
    // name. The instructions `declaration` give the variable its first value.
    package(snakebite) void noteNamed(in size_t place, in Part declaration) {
        const declared = Declaration(place, declaration);
        foreach (each; _declarations.data)
            if (each == declared)
                return;
        _declarations ~= declared;
    }

    // Gives the noted declarations their guards, after all the others.
    private void guardDeclarations() {
        // Most functions have none.
        if (_declarations.length == 0)
            return;
        void add(in Guard.Kind kind, in size_t place, in Position position) {
            Guard guard = {
                kind: kind,
                instruction: cast(uint) position._numInstructions,
                target: place,
            };
            _guards ~= guard;
        }
        foreach (declared; _declarations.data) {
            add(Guard.Kind.declared, declared.place, declared.code.first);
            add(Guard.Kind.initialised, declared.place, declared.code.end);
        }
    }

    // Dispatch tests no end of the code: the last instruction leaves it, and no
    // jump goes past it.
    private void endCode() {
        const isOpen = numInstructions == _lastTarget
            || (code.instructions.data[$ - 1].handler !is &opReturn
                && code.instructions.data[$ - 1].handler !is &opReturnVoid
                && code.instructions.data[$ - 1].handler !is &opJump);
        if (isOpen)
            returnVoid;
    }
}


// The arrays that the functions of a compile keep.
package(snakebite) struct FunctionArrays {
    private Arrays!Instruction instructions;
    private Arrays!long constants;
    private Arrays!CallSite callSites;
    private Arrays!AssertSite assertSites;
    private Arrays!TargetWord targetWords;
    private Arrays!CountingSite countingSites;
    private Arrays!size_t offsets;
    private Arrays!Guard guards;
    private Arrays!ExceptionHandler exceptionHandlers;
}


// The operand of the slot at `offset` from the start of `window`.
package(snakebite) size_t inWindow(
    in CallSite.Window window,
    in size_t offset,
) @safe @nogc nothrow pure {
    return indirectStorage(window.baseSlot) + window.frame + offset;
}


package Instruction.Handler windowCallHandler(in size_t destOffset)
    @safe @nogc nothrow pure
{
    if (destOffset == discardResult)
        return &opCallWindowDiscard;
    return (destOffset & (1UL << 63)) != 0
        ? &opCallWindowIndirect
        : &opCallWindowFrame;
}


// As above, for a call of the function that a word of the frame says.
package Instruction.Handler indirectWindowCallHandler(in size_t destOffset)
    @safe @nogc nothrow pure
{
    if (destOffset == discardResult)
        return &opCallIndirectWindowDiscard;
    return (destOffset & (1UL << 63)) != 0
        ? &opCallIndirectWindowIndirect
        : &opCallIndirectWindowFrame;
}
