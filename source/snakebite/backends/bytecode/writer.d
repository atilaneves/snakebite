module snakebite.backends.bytecode.writer;


// The functions that write the instructions of one function, for each compiler
// that makes bytecode: the one that reads the tree of dmd and the fused
// frontend. They take a handler, places in the frame, widths and other plain
// facts, and no type of a frontend. A caller decides what the code does; a
// function here knows which instruction does it and what its fields hold.
private:


import snakebite.backends.bytecode.emitted: EmittedCode, FinishedCode,
    pointerFacts;
import snakebite.backends.bytecode.program: Program;
import snakebite.backends.bytecode.relocation: Place, Reloc;
import snakebite.backends.bytecode.runner: Runner;
import snakebite.backends.bytecode.vm;
import snakebite.failure.report: internalFailure;
import snakebite.language.layout.slots: SlotLayout;
import snakebite.language.operators.integral: ShiftPlan;
import snakebite.native.address: Address, Target;
import snakebite.native.signature: Signature;
import snakebite.native.value: CastKind, TypeFacts;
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


// `kind` as the compile-time argument of `opCastAs`. A cast that no
// instruction does (`copy`, `classReference`, `zero`) and the truth of a value
// have no handler here.
private Instruction.Handler castOp(in CastKind kind) @safe {
    import std.traits: EnumMembers;

    final switch (kind) with (CastKind) {
    case copy:
    case classReference:
    case zero:
    case truth:
        internalFailure();
    static foreach (member; EnumMembers!CastKind) {
        static if (member != copy && member != classReference
                && member != zero && member != truth)
            case member:
                return &opCastAs!member;
    }
    }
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
    // Whether the last instruction waits for `placeResult`.
    private bool _hasUnplacedResult;
    private bool _isAbandoned;

    package(snakebite) this(Program* program) @safe @nogc nothrow pure {
        _program = program;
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
        return code.reserveStorage(facts);
    }

    // Storage in the frame for a value that only the code itself reads.
    package(snakebite) size_t reserveTemporary(in TypeFacts facts) {
        return code.reserveTemp(facts);
    }

    // Where an instruction leaves its result: a place in the frame, or null
    // when `placeResult` gives the place before the next instruction.
    package(snakebite) alias Destination = Nullable!size_t;

    // The compiler found that the program is not valid: nothing runs the
    // code, so no rule for its results holds any more.
    package(snakebite) void abandon() @safe @nogc nothrow pure {
        _isAbandoned = true;
    }

    package(snakebite) bool isAbandoned() const @safe @nogc nothrow pure {
        return _isAbandoned;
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
        if (_hasUnplacedResult && !_isAbandoned)
            internalFailure("the result of an instruction has no place");
        code.emit(handler, destination, source, width, sourceWidth);
    }

    // What an instruction has as its destination until `placeResult` gives it
    // the place.
    private enum size_t noPlace = 0;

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
        _hasUnplacedResult = destination.isNull;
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
        _hasUnplacedResult = destination.isNull;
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

    // Replaces the first byte at `left` with the answer whether the `size`
    // bytes there and at `right` are equal.
    package(snakebite) void compareBytes(
        in size_t left,
        in size_t right,
        in size_t size,
    ) {
        emit(&opStaticArrayEqual, left, right, size);
    }

    // As above, for the elements of the slices at `left` and at `right`, which
    // have `elementSize` bytes.
    package(snakebite) void compareElements(
        in size_t left,
        in size_t right,
        in size_t elementSize,
    ) {
        emit(&opArrayEqual, left, right, elementSize);
    }

    // Replaces the slice at `left`, a copy, with the byte that says whether an
    // assignment of the elements of the slice at `right` to its elements is
    // valid: they have one length and no common memory.
    package(snakebite) void compareSlices(
        in size_t left,
        in size_t right,
        in size_t elementSize,
    ) {
        emit(&opSlicesConform, left, right, elementSize);
    }

    // Copies the elements of the slice at `source` to those of the one at
    // `target`, for which `compareSlices` says yes.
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

    // Whether `place` is in the frame, and not at an address that the frame
    // has.
    package(snakebite) static bool isInFrame(in size_t place)
        @safe @nogc nothrow pure
    {
        return place.isFrameOperand;
    }

    // Writes the address of `place` to the frame at `destination`.
    package(snakebite) void loadAddress(
        in size_t destination,
        in size_t place,
    ) {
        if (place.isFrameOperand) {
            emit(&opFrameAddress, destination, place, size_t.sizeof);
            return;
        }
        emit(
            &opCopy,
            destination,
            place.addressSlotOf,
            size_t.sizeof,
        );
        const displacement = cast(uint) place;
        if (displacement != 0) {
            const offset = reserveTemporary(pointerFacts);
            loadWord(offset, displacement);
            emit(&opAdd, destination, offset, size_t.sizeof);
        }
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

    // Writes the address of the element `index` of the slice at `array`, whose
    // elements have `stride` bytes, to the frame at `destination`.
    package(snakebite) void loadElementAddress(
        in size_t destination,
        in size_t array,
        in size_t stride,
        in size_t index,
    ) {
        emit(&opIndexSlice, destination, array, stride, index);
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

    // Calls a druntime hook, which has the call plan `plan`. The hook takes the
    // file and the line of a check that failed, and then `extraArguments`.
    package(snakebite) void callFileLineHook(
        const(imported!"snakebite.ffi.callplan".CallPlan)* plan,
        Arg[] extraArguments,
        in Address fileName,
        in size_t line,
    ) {
        const fileOffset = reserveTemporary(pointerFacts);
        emit(
            &opConstant,
            fileOffset,
            addConstant(fileName),
            size_t.sizeof,
        );
        const lineOffset = reserveTemporary(pointerFacts);
        emit(
            &opConstant,
            lineOffset,
            addConstant(cast(long) line),
            uint.sizeof,
        );
        // `auto`: the site keeps it.
        auto arguments = [
            Arg(fileOffset, 0, size_t.sizeof),
            Arg(lineOffset, 0, uint.sizeof),
        ] ~ extraArguments;
        code.callSites ~= CallSite.native(plan, arguments, 0);
        ++code.hookSites;
        emit(&opCall, discardResult, code.callSites.length - 1, 0);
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
        while (!pending.isEmpty) {
            // `auto`: it gets the target.
            auto field = targetOf(pending._last);
            pending._last = *field;
            *field = target;
        }
    }

    // As above, for the next instruction as the target.
    package(snakebite) void resolveHere(ref PendingJumps pending) {
        resolve(pending, numInstructions);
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
        emit(
            &opAssert,
            zero,
            code.assertSites.length - 1,
            size_t.sizeof,
        );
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
    // result at `destination` or, for `discardResult`, nowhere.
    package(snakebite) void callInWindow(
        CallSite site,
        in CallSite.Window window,
        in size_t destination,
    ) {
        const siteIndex = code.callSites.length;
        site.useWindow(window);
        code.callSites ~= site;
        emit(windowCallHandler(destination), destination, siteIndex, unused);
    }

    // As above, for a result that waits for its place.
    package(snakebite) void callInWindow(
        CallSite site,
        in CallSite.Window window,
    ) {
        callInWindow(site, window, discardResult);
        _hasUnplacedResult = true;
    }

    // Gives the result of the last instruction, which waits for it, the place
    // `destination`. `facts` is of that result.
    package(snakebite) void placeResult(
        in size_t destination,
        in TypeFacts facts,
    ) {
        if (!_hasUnplacedResult && !_isAbandoned)
            internalFailure("no result waits for a place");
        // A call takes the address 0 for a result that nothing uses, and a
        // write through a null pointer has to fail.
        const isCall =
            code.instructions.data[$ - 1].handler is &opCallWindowDiscard;
        if (isCall && !isInFrame(destination)) {
            const result = reserveTemporary(facts);
            placeResult(result, facts);
            copyValue(destination, result, facts.size);
            return;
        }
        _hasUnplacedResult = false;
        // `auto`: it gets its destination.
        auto last = &code.instructions.data[$ - 1];
        if (last.handler is &opCallWindowDiscard)
            last.handler = windowCallHandler(destination);
        last.destination = destination;
    }

    // Nothing uses the result of the last instruction, which waits for its
    // place. `facts` is of that result.
    package(snakebite) void dropResult(in TypeFacts facts) {
        // A call has a form with no result. Another instruction stays with its
        // result, because it can fail: a division by zero does.
        if (code.instructions.data[$ - 1].handler is &opCallWindowDiscard)
            _hasUnplacedResult = false;
        else
            placeResult(reserveTemporary(facts), facts);
    }

    // How much code there is, to take back what comes after it.
    package(snakebite) struct Mark {
        private size_t _numInstructions;
        private size_t _numCallSites;
        private size_t _numRelocs;
    }

    package(snakebite) Mark mark() const @safe @nogc nothrow pure {
        return Mark(
            numInstructions,
            code.callSites.data.length,
            code.relocs.length,
        );
    }

    // Takes back the instructions since `mark`: the code of a part that no
    // path reaches. Nothing before the mark refers to them.
    package(snakebite) void discardSince(in Mark mark)
        @safe @nogc nothrow pure
    {
        _hasUnplacedResult = false;
        code.instructions.truncate(mark._numInstructions);
        code.callSites.truncate(mark._numCallSites);
        code.relocs = code.relocs[0 .. mark._numRelocs];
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
            finished.resultPlace,
        );
        result.hostCall = shape.hostCall;
        result.relocs = code.relocs;
        if (_program.recordsAddresses)
            recordRelocs(result.relocs, 0, result);
        result.windowSlot = _windowSlot;
        result.windowBytes = code.windowReach;
        result.windowCallable = shape.windowCallable;
        recordLocalReferences(result);
        writeHostCodeDistances(result);
        return result;
    }

    // Completes a function that no other function copies and that has no
    // exception handler, no closure and no context, and makes it ready to run
    // on `runner`. `returnFacts` is of the value that it returns, or `init`.
    package(snakebite) void completeInto(
        Function* function_,
        in TypeFacts returnFacts,
        const(Signature)* signature,
        HostCallLayout hostCall,
        ref Runner runner,
    ) {
        import snakebite.backends.bytecode.emitted: finish, FinishPlan;
        import snakebite.stack.frames: ReturnPlace;
        import std.algorithm.iteration: map;
        import std.array: array;

        const plan = FinishPlan(
            ReturnPlace.init,
            returnFacts,
            /*redirectsReturns*/ returnFacts.size != 0,
            /*copyable*/ false,
            /*recursiveTarget*/ null,
        );
        const finished = code.finish!(() => CallSite.init)(plan);
        Shape shape;
        shape.parameterOffsets = hostCall.parameters
            .map!(parameter => parameter.offset)
            .array;
        shape.signature = signature;
        shape.hostCall = hostCall;
        shape.windowCallable = true;
        *function_ = functionOf(shape, finished);
        if (const reason = Program.complete(
            function_,
            _program.plans,
            runner.jitSetting,
            runner.jitInstance,
        ))
            internalFailure(reason);
    }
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
