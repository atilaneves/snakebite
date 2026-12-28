module snakebite.backends.bytecode.emitted;


private:


import snakebite.backends.bytecode.inlining:
    bindDeferredArguments, copyableBody, DeferredBinding, InlineBody;
import snakebite.backends.bytecode.relocation: Place, Reloc;
import snakebite.backends.bytecode.vm;
import snakebite.failure.report: internalFailure;
import snakebite.native.value: TypeFacts;
import snakebite.stack.frames: ReturnPlace;
import object: TypeInfo_Class;


// Each active compiler owns its capacity. Published slices keep their GC
// allocation; no later compile can reuse it, including a nested compile.
package static struct CompileBuffer(T) {
    package T[] _storage;
    T[] data;
    alias data this;

    void opOpAssign(string op)(T value) if (op == "~") {
        append(value);
    }

    // As `~=`, for a large element: it is copied one time.
    package void append(ref T value) {
        const count = data.length;
        if (count == _storage.length) {
            const capacity = count == 0 ? 4 : count * 2;
            if (capacity <= count || capacity > size_t.max / T.sizeof)
                internalFailure("compile buffer capacity overflows");
            auto storage = new T[capacity];
            storage[0 .. count] = data[];
            _storage = storage;
        }
        _storage[count] = value;
        data = _storage[0 .. count + 1];
    }

    // Takes back the elements after the first `numElements`.
    void truncate(in size_t numElements) {
        data = _storage[0 .. numElements];
    }
}

package struct PendingExceptionHandler {
    // The class information that the handler catches, or its name.
    package imported!"snakebite.ffi.names".Linked!TypeInfo_Class _type;
    package size_t _bodyStart;
    package size_t _bodyEnd;
    package size_t _handler;
    package size_t _catchOffset;
    package size_t _cleanupEnd = size_t.max;

    // Each instruction that the handler names is now where `places` says.
    private void moveTo(in size_t[] places) @safe @nogc nothrow pure {
        _bodyStart = places[_bodyStart];
        _bodyEnd = places[_bodyEnd];
        _handler = places[_handler];
        if (_cleanupEnd != size_t.max)
            _cleanupEnd = places[_cleanupEnd];
    }
}

package struct ColdRange {
    size_t first, end, siteFirst, siteEnd, hooks;
}

package enum indirectCopyWidths = [1, 2, 4, 8, 16, 32];


// The code of one function while the compiler emits it: the instructions and
// the tables that they index, and the passes that work on them after the
// last instruction. It holds nothing of the frontend. An instruction is
// known by its index here; the indices become addresses when the function is
// complete.
package struct EmittedCode {
    package bool inCold(in size_t index) const {
        foreach (range; cold)
            if (index >= range.first && index < range.end)
                return true;
        return false;
    }


    package CompileBuffer!Instruction instructions;

    package CompileBuffer!long constants;

    // Every word of the instructions and constants that holds an address.
    package CompileBuffer!Reloc relocs;

    package CompileBuffer!CallSite callSites;

    package CompileBuffer!AssertSite assertSites;

    package CompileBuffer!PendingExceptionHandler exceptionHandlers;

    package ColdRange[] cold;

    // Temporaries made for an operand and read by its one parent.
    package CompileBuffer!size_t operandTemps;

    // The offset and size of every temporary `reserveTemp` made, in
    // increasing order of offset.
    package CompileBuffer!size_t tempStarts;

    package CompileBuffer!size_t tempSizes;

    // The size and alignment of the frame of the code: the declared storage
    // of the function, its temporaries and the frames of the copied bodies.
    package size_t frameSize;
    package uint frameAlignment;
    // The storage of the frame that holds a value, in increasing order of
    // offset.
    package CompileBuffer!(InlineBody.FrameRange) allocations;
    // Whether the code makes the address of its whole frame.
    package bool exposesFrame;
    package CompileBuffer!(InlineBody.FrameRange) exposedFrames;
    package CompileBuffer!DeferredBinding deferredBindings;
    // The farthest that a call window of the code reaches.
    package size_t windowReach;
    // The call sites of failure hooks and of cold throw continuations.
    package size_t hookSites;

    // Bound handler growth while letting LDC inline small unaligned copies.
    package void emit(
        Instruction.Handler handler,
        in size_t destination,
        in size_t source,
        in size_t width,
        in size_t sourceWidth = 0,
    ) {
        import snakebite.native.value: CastKind;

        if (width == int.sizeof) {
            if (handler is &opDivideSigned)
                handler = &opDivideSigned32;
            else if (handler is &opModuloSigned)
                handler = &opModuloSigned32;
        }
        if (handler is &opCopy) {
            static foreach (size; frameCopyWidths) {
                if (width == size)
                    handler = &opCopyFixed!size;
            }
        }
        static foreach (size; indirectCopyWidths) {
            if (width == size) {
                if (handler is &opLoadIndirect)
                    handler = &opLoadIndirectFixed!size;
                else if (handler is &opStoreIndirect)
                    handler = &opStoreIndirectFixed!size;
            }
        }
        // `narrow`/`widenSigned`/`widenUnsigned` only ever see
        // `width`/`sourceWidth` in `1`/`2`/`4`/`8` - every D integral's
        // own byte count - so this is the same peephole as `opCopy`'s
        // own above, just over both sizes `opCastFixedAs` takes as
        // template parameters instead of reading off the instruction.
        static foreach (kind; [
            CastKind.narrow, CastKind.widenSigned, CastKind.widenUnsigned,
        ]) {
            if (handler is &opCastAs!kind) {
                static foreach (destSize; [1UL, 2, 4, 8])
                    static foreach (sourceSize; [1UL, 2, 4, 8])
                        if (width == destSize && sourceWidth == sourceSize)
                            handler =
                                &opCastFixedAs!(kind, destSize, sourceSize);
            }
        }
        instructions ~= Instruction(
            handler, destination, source, width, sourceWidth);
    }

    // Grows the frame past the declared storage of the function, for a
    // value that only the code itself reads or writes: an argument of a
    // call, a return value on its way to the return place, an operand of an
    // expression.
    package size_t reserveTemp(in TypeFacts facts) {
        const offset = reserveStorage(facts);
        if (facts.size != 0) {
            tempStarts ~= offset;
            tempSizes ~= facts.size;
        }
        return offset;
    }

    // Storage like `reserveTemp`, for a value that the VM writes with no
    // instruction naming it. Copy forwarding does not see it.
    package size_t reserveStorage(in TypeFacts facts) {
        const offset = growFrame(facts);
        if (facts.size != 0)
            allocations ~= InlineBody.FrameRange(offset, facts.size);
        return offset;
    }

    // Storage like `reserveStorage`, in code that no pass changes and that no
    // caller copies: nothing asks where its storage is.
    package size_t growFrame(in TypeFacts facts) @safe @nogc nothrow pure {
        const offset = nextStorage(facts);
        frameSize = offset + facts.size;
        if (facts.alignment > frameAlignment)
            frameAlignment = facts.alignment;
        return offset;
    }

    // Where the next storage of the frame is.
    package size_t nextStorage(in TypeFacts facts) const
        @safe @nogc nothrow pure
    {
        import snakebite.native.value: alignUp;

        return alignUp(frameSize, facts.alignment);
    }

    // Writes each instruction again after `change` changed it. `change` gets
    // the index that the instruction had, and can emit other instructions
    // before it: a jump to the instruction goes to these.
    package void rewrite(Change)(scope Change change) {
        import snakebite.backends.bytecode.relocation: Place;

        const old = instructions.data.dup;
        // Where the new code for each instruction starts, and where the
        // instruction itself is.
        auto starts = new size_t[old.length + 1];
        auto places = new size_t[old.length];
        instructions.truncate(0);
        foreach (index, each; old) {
            starts[index] = instructions.length;
            // Not `auto`, which is `const` here: it changes.
            Instruction instruction = each;
            change(index, instruction);
            places[index] = instructions.length;
            instructions ~= instruction;
        }
        starts[$ - 1] = instructions.length;
        foreach (ref instruction; instructions.data)
            if (auto target = branchTargetField(instruction))
                *target = starts[*target];
        foreach (ref handler; exceptionHandlers.data)
            handler.moveTo(starts);
        foreach (ref reloc; relocs.data)
            if (reloc.place.section == Place.Section.instruction)
                reloc.place.index = places[reloc.place.index];
    }

    // The frame slots where the handlers that start at `index` find what they
    // catch.
    package auto caughtAt(in size_t index) const {
        import std.algorithm.iteration: filter, map;

        return exceptionHandlers.data
            .filter!(each => each._handler == index)
            .map!(each => each._catchOffset)
            .filter!(offset => offset != size_t.max);
    }

    // Takes back the code, and keeps the storage of the arrays for another
    // function.
    package void clear() @safe @nogc nothrow pure {
        foreach (ref field; this.tupleof) {
            static if (is(typeof(field) == CompileBuffer!Item, Item))
                field.truncate(0);
            else
                field = typeof(field).init;
        }
    }

    package void optimizeStaticLoads() {
        foreach (ref instruction; instructions) {
            if (instruction.handler is &opStaticLoad) {
                static foreach (width; 1 .. 17)
                    if (instruction.width == width)
                        instruction.handler = &opCopyFixed!(width, true);
            }
        }
    }

    // The arrays of `assignRegisters`, kept for the next compile on the same
    // thread so that the pass allocates nothing once they are big enough. A
    // compile runs on one thread and the pass does not call out, so thread
    // local storage is enough.
    package static uint[] _mentionsStorage;
    package static bool[] _isTargetStorage;
    package static bool[] _readsRegisterStorage;
    package static bool[] _writesRegisterStorage;
    package static bool[] _fusedStorage;

    // The first `length` elements of `storage`, set to `T.init`. A short
    // `storage` doubles at least, so a run of larger compiles allocates
    // O(log n) times.
    package static T[] zeroed(T)(ref T[] storage, in size_t length)
        @safe nothrow pure
    {
        if (storage.length < length)
            storage = new T[length > storage.length * 2
                ? length : storage.length * 2];
        else
            storage[0 .. length] = T.init;
        return storage[0 .. length];
    }

    // Keeps the result of an arithmetic instruction in a register when the
    // next instruction is its only reader: the operand temporary is read by
    // that instruction alone, and the next instruction is not a branch
    // target, an exception handler entry or a cleanup bound.
    package void assignRegisters() {
        const count = instructions.length;
        if (count < 2 || operandTemps.length == 0)
            return;
        // Only operand temporaries are ever looked up, so a value that is
        // not one is not counted. `operandTemps` grows in increasing offset
        // order (`frameSize` never shrinks), so the position of an offset in
        // it, found by binary search, is a dense index. Cost does not depend
        // on the frame size.
        import std.range: assumeSorted;

        auto mentions = zeroed(_mentionsStorage, operandTemps.length);
        auto isTarget = zeroed(_isTargetStorage, count + 1);
        size_t tempIndex(in size_t offset) {
            const index = operandTemps.data.assumeSorted.lowerBound(offset).length;
            return index < operandTemps.length
                    && operandTemps[index] == offset
                ? index : operandTemps.length;
        }
        void mention(in size_t operand) {
            const index = tempIndex(operand);
            if (index < mentions.length)
                mentions[index]++;
        }
        foreach (ref instruction; instructions) {
            mention(instruction.destination);
            if (instruction.source != instruction.destination)
                mention(instruction.source);
            if (instruction.sourceWidth != instruction.source
                    && instruction.sourceWidth != instruction.destination)
                mention(instruction.sourceWidth);
            // A temp that holds an address is mentioned by every indirect
            // operand that reads through it. A field that is not an operand
            // can only add mentions, which only stops a pairing.
            static foreach (field; ["destination", "source", "sourceWidth"])
                if (mixin("instruction." ~ field) & (1UL << 63))
                    mention((mixin("instruction." ~ field) >> 32)
                        & 0x7fff_ffffUL);
            if (auto field = branchTargetField(instruction)) {
                if (*field < isTarget.length)
                    isTarget[*field] = true;
            }
        }
        markScopeTargets(isTarget);

        auto readsRegister = zeroed(_readsRegisterStorage, count);
        auto writesRegister = zeroed(_writesRegisterStorage, count);
        auto fused = zeroed(_fusedStorage, count);
        foreach (index; 0 .. count - 1) {
            auto producer = &instructions[index];
            auto consumer = &instructions[index + 1];
            if (isTarget[index + 1])
                continue;
            const family = registerFamily(producer.handler, producer.width);
            if (family == RegisterFamily.none)
                continue;
            const temp = producer.destination;
            const tempSlot = tempIndex(temp);
            if (tempSlot == mentions.length || mentions[tempSlot] != 2)
                continue;
            if (consumer.width != producer.width)
                continue;
            if (registerFamily(consumer.handler, consumer.width) == family) {
                if (consumer.source != temp || consumer.sourceWidth == temp
                        || consumer.destination == temp)
                    continue;
            } else if (fusedRegisterFamily(consumer.handler, consumer.width)
                    == family) {
                if (consumer.destination != temp || consumer.source == temp)
                    continue;
                fused[index + 1] = true;
            } else
                continue;
            writesRegister[index] = true;
            readsRegister[index + 1] = true;
        }
        foreach (index, ref instruction; instructions) {
            if (fused[index]) {
                instruction.handler = fusedRegisterForm(instruction.handler);
            } else if (readsRegister[index] || writesRegister[index]) {
                instruction.handler = registerForm(instruction.handler,
                    readsRegister[index], writesRegister[index]);
            }
        }
    }



    package static void eachCallArgument(Visit)(in CallSite site,
        scope Visit visit)
    {
        foreach (arg; site.args)
            visit(arg.callerOffset, arg.width);
        foreach (arg; site.nativeArgs)
            visit(arg.callerOffset, arg.width);
        foreach (arg; site.value.surplus)
            visit(arg.callerOffset, arg.width);
    }

    // Copy forwarding. A temporary that one instruction fills and one copy
    // empties makes the producer write the copy's destination instead; a
    // copy into a temporary that one instruction reads makes that
    // instruction read the copy's source instead. A temporary counts only
    // when `reserveTemp` made it, and a pass counts every access that
    // overlaps it: an instruction field, a call argument or a catch
    // offset. The VM can write storage with no instruction naming it (the
    // closure pointer), so `reserveStorage` makes that and the pass never
    // sees it.
    package void forwardCopies() {
        const count = instructions.length;
        if (count < 2 || tempStarts.length == 0)
            return;

        auto isTarget = new bool[count + 1];
        markTargets(isTarget);

        auto state = CopyForwarding(
            instructions, tempStarts, tempSizes, isTarget);
        foreach (ref site; callSites) {
            eachCallArgument(site, (size_t offset, size_t width)
                => state.count(offset, width, 1));
            if (site.kind == CallSite.Kind.indirect
                    || site.kind == CallSite.Kind.value)
                state.count(site.calleeSlotOffset, size_t.sizeof, 1);
        }
        foreach (handler; exceptionHandlers)
            if (handler._catchOffset != size_t.max)
                state.count(handler._catchOffset, size_t.sizeof, 1);
        state.run;
    }

    // Calls `visit` with each place of the tables that holds the index of an
    // instruction: the bounds of each cold range, the four places of each
    // exception handler and the cleanup range of each call site. With the
    // target of each branch (`branchTargetField`) these are all the holders
    // of an instruction index, and this is the one list of them: a pass that
    // needs the jump targets, or that moves instructions, reads it.
    package void eachScopeIndex(scope void delegate(ref size_t index) visit) {
        foreach (ref range; cold) {
            visit(range.first);
            visit(range.end);
        }
        foreach (ref handler; exceptionHandlers) {
            visit(handler._bodyStart);
            visit(handler._bodyEnd);
            visit(handler._handler);
            if (handler._cleanupEnd != size_t.max)
                visit(handler._cleanupEnd);
        }
        foreach (ref site; callSites)
            if (site.cleanupStartIndex != size_t.max) {
                visit(site.cleanupStartIndex);
                visit(site.cleanupEndIndex);
            }
    }

    // Marks the instructions that a cold range, an exception handler or a
    // cleanup range starts or ends at. `isTarget` has one more element than
    // there are instructions.
    package void markScopeTargets(bool[] isTarget) {
        eachScopeIndex((ref size_t index) {
            if (index < isTarget.length)
                isTarget[index] = true;
        });
    }

    // Marks each instruction that control can reach from another place than
    // the instruction before it. `isTarget` has one more element than there
    // are instructions.
    package void markTargets(bool[] isTarget) {
        foreach (ref instruction; instructions) {
            if (instruction.handler is null)
                continue;
            if (auto field = branchTargetField(instruction))
                if (*field < isTarget.length)
                    isTarget[*field] = true;
        }
        markScopeTargets(isTarget);
    }


    package static immutable Field[3] allFields = [
        Field.destination, Field.source, Field.right,
    ];

    // The bytes that a writer writes to `destination`.
    package static size_t writtenSize(
        in Instruction instruction, in Facts access,
    ) {
        return access.destinationExtent != 0
            ? access.destinationExtent : instruction.width;
    }

    // The bytes that an instruction reads or writes through `field`. A
    // handler outside the role table is assumed to touch one object at the
    // field's base.
    package static size_t extentOf(
        in Instruction instruction, in Facts access, in Field field,
    ) @nogc nothrow {
        if (field == Field.destination && access.destinationExtent != 0)
            return access.destinationExtent;
        if (field == Field.source && access.sourceExtent != 0)
            return access.sourceExtent;
        if (access.known < Facts.Known.operands || access.takesAddress)
            return 1;
        return instruction.width == 0 ? 1 : instruction.width;
    }

    package static ref inout(size_t) operandOf(ref inout Instruction instruction,
        in Field field) @nogc nothrow {
        final switch (field) {
            case Field.destination: return instruction.destination;
            case Field.source: return instruction.source;
            case Field.right: return instruction.sourceWidth;
        }
    }

    package static bool overlaps(
        in size_t a, in size_t aWidth, in size_t b, in size_t bWidth,
    ) pure @safe @nogc nothrow {
        return a < b + bWidth && b < a + aWidth;
    }

    // The analysis state of copy forwarding: for each temporary, how many
    // accesses overlap it.
    package static struct CopyForwarding {
        Instruction[] instructions;
        // The temporaries, in increasing order of offset, and their sizes.
        const(size_t)[] starts;
        const(size_t)[] sizes;
        long[] counts;
        // The end of the last temporary.
        size_t tempsEnd;
        // An instruction that control may enter from outside the previous one.
        const(bool)[] isTarget;

        this(
            Instruction[] instructions, const(size_t)[] starts,
            const(size_t)[] sizes, const(bool)[] isTarget,
        ) {
            this.instructions = instructions;
            this.starts = starts;
            this.sizes = sizes;
            this.isTarget = isTarget;
            tempsEnd = starts[$ - 1] + sizes[$ - 1];
            counts = new long[starts.length];
            foreach (ref instruction; instructions)
                if (instruction.handler !is null)
                    adjust(instruction, 1);
        }

        void run() {
            foreach (index; 1 .. instructions.length) {
                if (instructions[index].handler is null || isTarget[index])
                    continue;
                if (redirectProducer(index))
                    continue;
                forwardSource(index);
            }
        }

        // Adds `delta` to every temporary that the `extent` bytes from `base`
        // overlap, or to the temporary at the address slot of an indirect
        // `base`.
        void count(in size_t base, in size_t extent, in long delta) {
            if (!isFrameOperand(base)) {
                countFrame(addressSlotOf(base), size_t.sizeof, delta);
                return;
            }
            countFrame(base, extent, delta);
        }

        package void countFrame(
            in size_t base, in size_t extent, in long delta,
        ) {
            if (base >= tempsEnd || base + extent <= starts[0])
                return;
            // The first temporary that ends after `base`.
            size_t low;
            size_t high = starts.length;
            while (low < high) {
                const middle = (low + high) / 2;
                if (starts[middle] + sizes[middle] <= base)
                    low = middle + 1;
                else
                    high = middle;
            }
            const end = base + extent;
            for (size_t at = low; at < starts.length && starts[at] < end; ++at)
                counts[at] += delta;
        }

        // Counts or uncounts every access of `instruction`.
        package void adjust(ref Instruction instruction, in long delta) {
            const access = factsOf(instruction.handler);
            foreach (field; allFields) {
                if (access.namesStorage(field))
                    count(operandOf(instruction, field),
                        extentOf(instruction, access, field), delta);
            }
            if (access.widthHoldsIndexSlot)
                countFrame(cast(uint) instruction.width, size_t.sizeof, delta);
        }

        package void set(
            ref Instruction instruction, in Field field, in size_t value,
        ) {
            adjust(instruction, -1);
            operandOf(instruction, field) = value;
            adjust(instruction, 1);
        }

        package void drop(ref Instruction instruction) {
            adjust(instruction, -1);
            instruction.handler = null;
        }

        // The index into `starts` of the temporary at `offset`, or the
        // length of `starts`.
        package size_t tempAt(in size_t offset) const {
            size_t low;
            size_t high = starts.length;
            while (low < high) {
                const middle = (low + high) / 2;
                if (starts[middle] < offset)
                    low = middle + 1;
                else
                    high = middle;
            }
            return low < starts.length && starts[low] == offset
                ? low : starts.length;
        }

        // The size of the temporary at `offset`, or 0.
        package size_t sizeOf(in size_t offset) const {
            const at = tempAt(offset);
            return at == starts.length ? 0 : sizes[at];
        }

        // How many accesses overlap the temporary at `offset`.
        package long mentions(in size_t offset) const {
            const at = tempAt(offset);
            return at == starts.length ? 0 : counts[at];
        }

        // The number of fields of `instruction` that have `temp` as base or
        // as address slot.
        package size_t fieldsNaming(ref Instruction instruction, in size_t temp) {
            const access = factsOf(instruction.handler);
            size_t found;
            foreach (field; allFields) {
                if (!access.namesStorage(field))
                    continue;
                const operand = operandOf(instruction, field);
                if ((isFrameOperand(operand) ? operand : addressSlotOf(operand))
                        == temp)
                    ++found;
            }
            return found;
        }

        // `copy` empties a temporary that a run of earlier instructions
        // fills. The run is one pure writer, then in-place operations on the
        // same temporary, with constants loaded in between. They write the
        // destination of the copy, and the copy goes.
        package bool redirectProducer(in size_t copyIndex) {
            auto copy = &instructions[copyIndex];
            const width = factsOf(copy.handler).copyWidth;
            if (width == 0 || width > size_t.sizeof)
                return false;
            const temp = copy.source;
            const destination = copy.destination;
            const direct = isFrameOperand(destination);
            if (!isFrameOperand(temp) || sizeOf(temp) != width
                    || destination == temp
                    || (direct && overlaps(destination, width, temp, width)))
                return false;

            // One mention of the temporary is the copy.
            long need = mentions(temp);
            if (need < 2)
                return false;
            --need;
            size_t[] run;
            size_t writer = size_t.max;
            enum maxScan = 16;
            for (size_t at = copyIndex; at > 0 && copyIndex - at < maxScan;) {
                --at;
                auto candidate = &instructions[at];
                if (candidate.handler is null || isTarget[at + 1])
                    return false;
                const found = fieldsNaming(*candidate, temp);
                if (found == 0) {
                    // Only a load of a constant to a frame slot elsewhere may
                    // sit in between. It is not between an indirect
                    // destination and its writer: it could write the address
                    // slot or the pointee.
                    if (!direct
                            || (candidate.handler !is &opConstant
                                && candidate.handler !is &opZero)
                            || !isFrameOperand(candidate.destination)
                            || overlaps(candidate.destination, candidate.width,
                                destination, width))
                        return false;
                    continue;
                }
                if (found != 1 || need == 0)
                    return false;
                --need;
                const access = factsOf(candidate.handler);
                if (candidate.destination == temp
                        && access.use == Facts.Use.pureWriter
                        && writtenSize(*candidate, access) == width) {
                    if (need != 0)
                        return false;
                    writer = at;
                    break;
                }
                if (candidate.destination != temp
                        || access.use != Facts.Use.inPlace
                        || candidate.width != width
                        || !readsAwayFrom(*candidate, access, temp,
                            destination, width))
                    return false;
                run ~= at;
            }
            if (writer == size_t.max)
                return false;

            auto first = &instructions[writer];
            if (!direct && (run.length != 0
                    || !decodesIndirect(first.handler, Field.destination)))
                return false;
            // A copy now writes over a source that it reads, which a copy
            // through the temporary did not.
            if (factsOf(first.handler).copyWidth != 0
                    && partlyOverlaps(first.source, destination, width))
                return false;

            set(*first, Field.destination, destination);
            foreach (at; run)
                set(instructions[at], Field.destination, destination);
            drop(*copy);
            return true;
        }

        // Whether every frame operand that `instruction` reads besides
        // `destination` is a plain frame offset away from both `temp` and
        // the `width` bytes at `destination`.
        package bool readsAwayFrom(
            ref Instruction instruction, in Facts access, in size_t temp,
            in size_t destination, in size_t width,
        ) {
            foreach (field; [Field.source, Field.right]) {
                if (!access.namesStorage(field))
                    continue;
                const operand = operandOf(instruction, field);
                if (!isFrameOperand(operand) || operand == temp
                        || overlaps(operand, width, destination, width))
                    return false;
            }
            return true;
        }

        // Whether `source` partly overlaps the `width` bytes at
        // `destination`, which a copy cannot do and a copy through a
        // temporary could.
        package static bool partlyOverlaps(
            in size_t source, in size_t destination, in size_t width,
        ) {
            return isFrameOperand(source) && isFrameOperand(destination)
                && source != destination
                && overlaps(source, width, destination, width);
        }

        // A cast in place over a temporary that a copy has just filled
        // writes all of it, so the copy is dead once the cast reads the
        // copy's source.
        package bool forwardIntoCast(
            ref Instruction producer, ref Instruction consumer,
            in size_t temp, in size_t value, in size_t width, in size_t size,
        ) {
            // Only a fixed-width cast has the size of both its operands.
            const cast_ = factsOf(consumer.handler);
            const destSize = cast_.destinationExtent;
            const sourceSize = cast_.sourceExtent;
            if (destSize == 0 || sourceSize == 0)
                return false;
            if (consumer.destination != temp
                    || consumer.source != temp
                    || width != sourceSize
                    || destSize != size
                    || (!isFrameOperand(value)
                        && !decodesIndirect(consumer.handler, Field.source)))
                return false;
            set(consumer, Field.source, value);
            drop(producer);
            return true;
        }

        // `producer` copies a temporary that the next instruction reads. That
        // instruction reads the copy's source instead, and the copy goes.
        package bool forwardSource(in size_t consumerIndex) {
            auto producer = &instructions[consumerIndex - 1];
            auto consumer = &instructions[consumerIndex];
            const width = factsOf(producer.handler).copyWidth;
            if (width == 0)
                return false;
            const temp = producer.destination;
            const value = producer.source;
            const size = sizeOf(temp);
            if (!isFrameOperand(temp) || size < width)
                return false;
            // The copy of a wide value feeds a return alone.
            if (width > size_t.sizeof && consumer.handler !is &opReturn)
                return false;

            if (forwardIntoCast(*producer, *consumer, temp, value, width, size))
                return true;

            const access = factsOf(consumer.handler);
            const readOnly = access.readOnlyFields;
            long named;
            Field[3] patched;
            size_t patchedCount;
            foreach (field; allFields) {
                if (!access.namesStorage(field))
                    continue;
                const current = operandOf(*consumer, field);
                const isSlot = !isFrameOperand(current);
                if ((isSlot ? addressSlotOf(current) : current) != temp)
                    continue;
                ++named;
                if (isSlot) {
                    // An address slot read by a handler that decodes operands.
                    if (access.use == Facts.Use.opaque
                            || !isFrameOperand(value)
                            || size_t.sizeof > width)
                        return false;
                } else if (field == Field.destination
                        && access.use == Facts.Use.pureWriter) {
                    // The consumer overwrites the temporary.
                    continue;
                } else {
                    if (!(readOnly & (1 << cast(int) field))
                            || extentOf(*consumer, access, field) > width)
                        return false;
                    if (!isFrameOperand(value)
                            && !decodesIndirect(consumer.handler, field))
                        return false;
                }
                patched[patchedCount++] = field;
            }
            if (patchedCount == 0 || mentions(temp) != 1 + named)
                return false;
            // The consumer writes where it now reads, which a copy through
            // the temporary did not allow.
            if (access.copyWidth != 0
                    && partlyOverlaps(value, consumer.destination,
                        consumer.width))
                return false;

            foreach (field; patched[0 .. patchedCount]) {
                const current = operandOf(*consumer, field);
                set(*consumer, field, isFrameOperand(current)
                    ? value : withAddressSlot(current, value));
            }
            drop(*producer);
            return true;
        }
    }

    package void fuseLoadCopies() {
        foreach (index, ref instruction; instructions) {
            if (index + 1 == instructions.length)
                break;
            const next = &instructions[index + 1];
            // Keep both writes and the separate copy as a branch target.
            static foreach (loadWidth; indirectCopyWidths) {
                if (instruction.handler is &opLoadIndirectFixed!loadWidth) {
                    static foreach (copyWidth; [1, 2, 4, 8, 16]) {
                        if (next.handler is &opCopyFixed!copyWidth)
                            instruction.handler = &opLoadThenCopy!(
                                loadWidth, copyWidth);
                    }
                }
            }
        }
    }

    package void fuseReturns() {
        foreach (index, ref instruction; instructions) {
            if (index + 1 == instructions.length)
                break;
            const next = &instructions[index + 1];
            if (next.handler !is &opReturn
                    || next.source != instruction.destination
                    || next.width != instruction.width)
                continue;

            // Keep the separate return as a possible branch target. The
            // fused path must still write the producer's destination.
            if (auto fused = withReturnOf(instruction.handler))
                instruction.handler = fused;
        }
    }

    // Empty lifetimes have no runtime work. Remove their placeholders
    // before indices become pointers, including exception and cleanup bounds.
    package void removeEmptyLifetimes() {
        auto offsets = new size_t[instructions.length + 1];
        size_t count;
        foreach (index, instruction; instructions) {
            offsets[index] = count;
            if (instruction.handler !is null) {
                instructions[count++] = instruction;
            }
        }
        offsets[$ - 1] = count;
        instructions.length = count;

        foreach (ref reloc; relocs)
            if (reloc.place.section == Place.Section.instruction)
                reloc.place.index = offsets[reloc.place.index];

        foreach (ref instruction; instructions) {
            auto target = branchTargetField(instruction);
            if (target !is null)
                *target = offsets[*target];
        }
        eachScopeIndex((ref size_t index) {
            index = offsets[index];
        });
    }

}

// What the passes of `finish` need to know of the function, which its code
// does not say.
package struct FinishPlan {
    // Where the caller wants the result, from the layout of the function.
    ReturnPlace returnPlace;
    TypeFacts returnFacts;
    // Whether a return can write its value where the caller wants it. A
    // void return has no value. The value of a `ref` return is an address
    // in a slot of the caller, not a copy.
    bool redirectsReturns;
    // Whether a caller may copy the code in place of a call.
    bool copyable;
    // The function that a call of the code to itself names, or null.
    const(Function)* recursiveTarget;
}

// What `finish` makes in addition to the final instructions.
package struct FinishedCode {
    // Where the function writes its result for the caller.
    ReturnPlace resultPlace;
    // The body that a caller can copy in place of a call, or null.
    InlineBody* inlineBody;
}

// Runs the passes on `code` after its last instruction. Branch targets and
// the bounds of exception handlers stay indices. `makeSelfSite` makes the
// call site through which the copy of a cold range runs the original
// function.
package FinishedCode finish(alias makeSelfSite)(
    ref EmittedCode code,
    in FinishPlan plan,
) {
    // It needs the complete code, and the copies that it removes keep a
    // null handler until `removeEmptyLifetimes`.
    code.bindDeferredArguments;
    code.forwardCopies;
    code.removeEmptyLifetimes;
    // Dispatch tests no end of stream: the last instruction ends the
    // activation, and no branch may target one past it. A copy of a
    // function that ends in a throw jumps from its cold range to the
    // end of the copy.
    if (code.instructions.length == 0
            || (code.instructions[$ - 1].handler !is &opReturn
                && code.instructions[$ - 1].handler !is &opReturnVoid
                && code.instructions[$ - 1].handler !is &opJump)
            || code.branchesPastEnd)
        code.emit(&opReturnVoid, 0, 0, 0);
    // A copy keeps the returns that `redirectReturns` changes.
    auto inlineBody = plan.copyable
        ? code.copyableBody!makeSelfSite(plan.recursiveTarget)
        : null;
    const resultPlace = code.redirectReturns(plan);
    // A cold entry uses the complete original frame, including its
    // return-place slot. Nested copies already reserve that frame.
    if (inlineBody !is null && code.cold.length != 0) {
        inlineBody.frameSize = code.frameSize;
        inlineBody.frameAlignment = code.frameAlignment;
    }

    code.chooseHandlers;
    return FinishedCode(resultPlace, inlineBody);
}

// Gives each instruction the handler that does its work, and that of the next
// one if possible, in the least time. No instruction moves.
package void chooseHandlers(ref EmittedCode code) {
    code.optimizeStaticLoads;
    code.fuseReturns;
    code.fuseLoadCopies;
    code.assignRegisters;
    // The passes before it compare handlers with the generic ones.
    specialiseHandlers(code.instructions);
}

// Whether a branch instruction targets one past the last instruction.
// Handler and cleanup ranges may end there; they are not branches.
private bool branchesPastEnd(ref EmittedCode code) {
    foreach (ref instruction; code.instructions) {
        if (instruction.handler is null)
            continue;
        if (auto field = branchTargetField(instruction))
            if (*field >= code.instructions.length)
                return true;
    }
    return false;
}

// Makes a return leave without a copy, where its value is already written
// where the caller wants it. A `return` whose value the instruction
// before it computes in one write has that instruction write the place
// directly: the place holds the destination of the call, and the write
// comes after every read of the callee, so the callee still sees the
// old destination until then. A function whose returns are all of that
// kind keeps a pointer to the place in a frame slot; the callers store it
// there. Returns the place of the function.
private ReturnPlace redirectReturns(ref EmittedCode code, in FinishPlan plan) {
    const place = plan.returnPlace;
    if (!plan.redirectsReturns)
        return place;
    if (place.offset != size_t.max) {
        // The value was written through the place already.
        const written = indirectStorage(place.offset);
        foreach (ref instruction; code.instructions)
            if (instruction.handler is &opReturn
                    && instruction.source == written)
                instruction.handler = &opReturnVoid;
        return place;
    }

    auto targets = new bool[code.instructions.length + 1];
    code.markTargets(targets);

    size_t slot = size_t.max;
    foreach (index; 1 .. code.instructions.length) {
        auto instruction = &code.instructions[index];
        auto previous = &code.instructions[index - 1];
        if (instruction.handler is &opReturn && !targets[index]
                && code.writesReturnPlace(
                    *previous, instruction.source, instruction.width, slot))
            instruction.handler = &opReturnVoid;
    }
    if (slot == size_t.max)
        return place;
    return ReturnPlace(slot, plan.returnFacts.size, plan.returnFacts.alignment);
}

// Whether `previous`, the instruction before a return of the `width` bytes at
// `source`, computes that value in one write. If so, it now writes the place of
// the result, whose address is in the frame at `slot`. The first such return
// makes that slot, which is `size_t.max` before.
package bool writesReturnPlace(
    ref EmittedCode code,
    ref Instruction previous,
    in size_t source,
    in size_t width,
    ref size_t slot,
) {
    if (source != previous.destination || !isFrameOperand(source))
        return false;
    // A call that hands its own place on writes the result of this function
    // when it returns.
    const forwardsCall = (previous.handler is &opCallWindowFrame
            || previous.handler is &opCallIndirectWindowFrame
            || previous.handler is &opCall)
        && code.callSites[previous.source].returnWidth == width;
    if (!forwardsCall && !writesWholeWord(previous, width)
            && !copiesValue(previous, width))
        return false;
    if (slot == size_t.max)
        slot = code.reserveTemp(pointerFacts);
    previous.destination = indirectStorage(slot);
    if (previous.handler is &opCallWindowFrame)
        previous.handler = &opCallWindowIndirect;
    else if (previous.handler is &opCallIndirectWindowFrame)
        previous.handler = &opCallIndirectWindowIndirect;
    return true;
}

// Whether `instruction` writes the whole of `destination` with a result
// of `width` bytes in one machine word or less, from operands that do
// not include `destination` itself (a two-address instruction reads it).
// A comparison writes one byte whatever its operand width, so it is not
// one of them.
package bool writesWholeWord(in Instruction instruction, in size_t width) {
    import std.meta: AliasSeq;

    if (width > size_t.sizeof || instruction.width != width)
        return false;
    static foreach (operation; AliasSeq!(
        opCopy, opLoadIndirect,
        opCopyFixed!1, opCopyFixed!2, opCopyFixed!4, opCopyFixed!8,
    ))
        if (instruction.handler is &operation)
            return true;
    static foreach (copyWidth; indirectCopyWidths)
        static if (copyWidth <= size_t.sizeof)
            if (instruction.handler is &opLoadIndirectFixed!copyWidth)
                return true;
    static foreach (index, operation; threeAddressHandlers)
        static if (index < firstComparisonHandler) {
            if (instruction.handler is &operation)
                return true;
            if (instruction.handler is &threeAddressConstantHandlers[index])
                return true;
        }
    return false;
}

// Whether `instruction` copies a value of `width` bytes from a frame
// slot to `destination` in one write. A copy from the frame of the
// function never overlaps the place of its result.
private bool copiesValue(in Instruction instruction, in size_t width) {
    if (instruction.width != width
            || (instruction.source & (1UL << 63)) != 0)
        return false;
    const copyWidth = factsOf(instruction.handler).copyWidth;
    return instruction.handler is &opCopy
        || (copyWidth != 0 && copyWidth == width);
}

// A pointer-sized temporary's facts: the shape every address the compiler
// computes at run time - a `ref` binding, an array element's, an
// allocation's result - shares, whatever the value living behind it
// eventually is.
package TypeFacts pointerFacts() {
    return TypeFacts(size_t.sizeof, size_t.sizeof, false, true);
}
