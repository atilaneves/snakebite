module snakebite.backends.bytecode.inlining;


private:


import snakebite.backends.bytecode.emitted: EmittedCode, writesWholeWord;
import snakebite.backends.bytecode.relocation: Place, Reloc;
import snakebite.backends.bytecode.vm;
import snakebite.failure.report: internalFailure;


// What a caller needs to copy a small function into its own
// instruction stream: the instructions before the compiler fuses them and
// resolves their branches, so a branch target is still an index.
package struct InlineBody {
    package Instruction[] instructions;
    package long[] constants;
    package size_t frameSize;
    package uint frameAlignment;
    // The addresses in `instructions` and `constants`.
    package Reloc[] relocs;
    package CallSite[] callSites;
    package struct FrameRange {
        package size_t offset;
        package size_t size;
    }
    package FrameRange[] allocations;
    package bool exposesFrame;
    package FrameRange[] exposedFrames;

    package const(CallSite)* callWindow() const {
        const(CallSite)* farthest;
        foreach (ref site; callSites)
            if (site.windowSlot != size_t.max
                    && (farthest is null || site.windowEnd > farthest.windowEnd))
                farthest = &site;
        return farthest;
    }

    // Whether the caller's operands can stand for the callee's parameters:
    // nothing in the body writes through a pointer, and nothing in it makes
    // the address of a frame slot that other code can write through. Then
    // only its direct writes can change a parameter or a caller operand.
    // The address of an element of a static array exposes a frame address
    // too, but it reaches only the operands that name it, and each of those
    // is checked by `appendInlined`, so it does not stop the binding.
    package bool writesOnlyItsFrame() const {
        if (callWindow !is null)
            return false;
        foreach (instruction; instructions) {
            const facts = factsOf(instruction.handler);
            const exposesSlot = facts.exposed == Facts.Exposed.source
                && !facts.indexesElement;
            if (facts.writesThroughPointer || exposesSlot)
                return false;
            if (!leavesDestination(instruction)
                    && (instruction.destination & (1UL << 63)) != 0)
                return false;
        }
        return true;
    }
}

// Whether an instruction of a copied body leaves its `destination`
// field unwritten: it only reads it, it is a store through it, or it is
// a hook call, which writes no frame slot.
private bool leavesDestination(in Instruction instruction) {
    const facts = factsOf(instruction.handler);
    return facts.leavesDestination
        || (facts.destination == Facts.Word.result
            && instruction.destination == discardResult);
}

// A copy of an argument into the frame of a copied body, which
// `bindDeferredArguments` removes when no address of the operand of the
// caller can reach the copied body.
package struct DeferredBinding {
    // The index of the copy.
    size_t copy;
    Arg arg;
    // The instructions of the copied body.
    size_t start;
    size_t end;
}

// Copies `body_` into `code` in place of a call whose arguments are already
// in `args`. Its frame becomes a region of the frame of `code`, and each
// return copies the result to `destOffset` and jumps past the copy.
// `windowSlot` is the frame slot of `code` that holds where its call
// windows start.
//
// A parameter that nothing in the body writes shares the storage of
// the caller's operand instead of a copy of it. `args` is reordered:
// the shared arguments move to its front. A value that the last
// instruction before a return computes goes straight to `destOffset`.
package void appendInlined(
    ref EmittedCode code,
    in InlineBody body_,
    Arg[] args,
    in size_t destOffset,
    in size_t windowSlot,
) {
    import snakebite.native.value: alignUp;

    const window = body_.callWindow;
    if (window !is null && window.windowEnd > code.windowReach)
        code.windowReach = window.windowEnd;
    const base = alignUp(code.frameSize, body_.frameAlignment);
    code.frameSize = base + body_.frameSize;
    if (body_.frameAlignment > code.frameAlignment)
        code.frameAlignment = body_.frameAlignment;

    foreach (allocation; body_.allocations)
        code.allocations ~= InlineBody.FrameRange(
            base + allocation.offset, allocation.size);
    if (body_.exposesFrame)
        code.exposedFrames ~= InlineBody.FrameRange(base, body_.frameSize);
    foreach (range; body_.exposedFrames)
        code.exposedFrames ~= InlineBody.FrameRange(
            base + range.offset, range.size);

    const deferredStart = code.deferredBindings.length;
    bool canDefer = !body_.exposesFrame && window is null;
    foreach (instruction; body_.instructions)
        if (factsOf(instruction.handler).exposed != Facts.Exposed.nothing)
            canDefer = false;
    size_t boundCount;
    const mayBind = body_.writesOnlyItsFrame;
    foreach (arg; args) {
        if (mayBind && arg.width != 0
                && (arg.callerOffset & (1UL << 63)) == 0
                && !bodyWrites(body_, arg.calleeOffset, arg.width))
            args[boundCount++] = arg;
        else {
            if (!mayBind && canDefer && arg.width != 0
                    && isFrameOperand(arg.callerOffset)
                    && !bodyWrites(body_, arg.calleeOffset, arg.width))
                code.deferredBindings ~= DeferredBinding(
                    code.instructions.length,
                    Arg(arg.callerOffset, base + arg.calleeOffset,
                        arg.width));
            code.emit(&opCopy, base + arg.calleeOffset, arg.callerOffset,
                arg.width);
        }
    }
    const bound = args[0 .. boundCount];
    size_t rebase(in size_t offset) {
        if (window !is null && offset == window.windowSlot)
            return windowSlot;
        foreach (arg; bound)
            if (offset >= arg.calleeOffset
                    && offset < arg.calleeOffset + arg.width)
                return arg.callerOffset + (offset - arg.calleeOffset);
        return offset + base;
    }
    size_t place(in size_t operand) {
        return isFrameOperand(operand) ? rebase(operand)
            : withAddressSlot(operand, rebase(addressSlotOf(operand)));
    }

    const instructions = body_.instructions;
    // `positions` first marks the branch targets, then holds the new
    // index of each instruction.
    auto positions = new size_t[instructions.length + 1];
    enum targetMark = 1;
    foreach (instruction; instructions) {
        Instruction probe = instruction;
        if (auto target = branchTargetField(probe))
            positions[*target] = targetMark;
    }
    // A return whose copy to `destOffset` the instruction before it
    // does instead. `direct` is indexed by the return, `writesDirect`
    // by the instruction that writes the value.
    auto direct = new bool[instructions.length];
    auto writesDirect = new bool[instructions.length];
    foreach (i, instruction; instructions) {
        if (instruction.handler !is &opReturn || destOffset == discardResult
                || i == 0 || (instruction.source & (1UL << 63)) != 0)
            continue;
        if (positions[i] != targetMark) {
            const previous = instructions[i - 1];
            if (previous.destination == instruction.source
                    && writesWholeWord(previous, instruction.width)) {
                direct[i] = true;
                writesDirect[i - 1] = true;
            }
            continue;
        }
        const load = checkedLoadBefore(instructions, i);
        if (load != size_t.max) {
            direct[i] = true;
            writesDirect[load] = true;
        }
    }

    const constantBase = code.constants.length;
    foreach (constant; body_.constants)
        code.constants ~= constant;
    const start = code.instructions.length;
    size_t next = start;
    foreach (i, instruction; instructions) {
        positions[i] = next;
        if (instruction.handler is &opReturn)
            next += (destOffset != discardResult && !direct[i] ? 1 : 0)
                + (i + 1 == instructions.length ? 0 : 1);
        else if (instruction.handler is &opReturnVoid)
            next += i + 1 == instructions.length ? 0 : 1;
        else if (instruction.handler is &opColdThrow)
            next += bound.length + 1;
        else
            ++next;
    }
    positions[$ - 1] = next;
    const end = next;

    foreach (i, instruction; instructions) {
        const facts = factsOf(instruction.handler);
        const isReturn = instruction.handler is &opReturn;
        if (isReturn || instruction.handler is &opReturnVoid) {
            if (isReturn && destOffset != discardResult && !direct[i])
                code.emit(&opCopy, destOffset, place(instruction.source),
                    instruction.width);
            if (i + 1 != instructions.length)
                code.emit(&opJump, end, 0, 0);
            continue;
        }
        const isCold = instruction.handler is &opColdThrow;
        // The cold entry runs the original function on the callee frame,
        // which must hold the parameters that share caller operands.
        if (isCold)
            foreach (arg; bound) {
                code.emit(&opCopy, base + arg.calleeOffset, arg.callerOffset,
                    arg.width);
            }
        Instruction copied = instruction;
        if (isCold)
            copied.destination = base + instruction.destination;
        else if (facts.hasStorageDestination(copied.destination))
            copied.destination = writesDirect[i]
                ? destOffset : place(copied.destination);
        if (facts.source == Facts.Word.storage)
            copied.source = place(copied.source);
        else if (facts.source == Facts.Word.constant)
            copied.source += constantBase;
        else if (facts.source == Facts.Word.callSite) {
            auto site = cast(CallSite) body_.callSites[instruction.source];
            site.args = site.args.dup;
            foreach (ref arg; site.args)
                arg.callerOffset = place(arg.callerOffset);
            if (site.windowSlot != size_t.max)
                site.windowSlot = windowSlot;
            if (copied.handler is &opCallIndirectWindowFrame) {
                site.calleeSlotOffset = rebase(site.calleeSlotOffset);
                site.nativeArgs = site.args;
            } else if (site.windowSlot == size_t.max) {
                ++code.hookSites;
            }
            code.callSites ~= site;
            copied.source = code.callSites.length - 1;
        }
        if (facts.right == Facts.Word.storage)
            copied.sourceWidth = place(copied.sourceWidth);
        if (widthHoldsIndexSlot(copied.handler)) {
            const low = 0xffff_ffffUL;
            copied.width = (copied.width & ~low)
                | rebase(copied.width & low);
        }
        if (auto target = branchTargetField(copied))
            *target = positions[*target];
        code.instructions ~= copied;
    }

    foreach (ref binding; code.deferredBindings[deferredStart .. $]) {
        binding.start = start;
        binding.end = end;
    }

    foreach (original; body_.relocs) {
        Reloc reloc = original;
        final switch (reloc.place.section) with (Place.Section) {
            case instruction:
                reloc.place.index = positions[reloc.place.index];
                break;
            case constant:
                reloc.place.index += constantBase;
                break;
            case function_, callSite, exceptionHandler, datum:
                internalFailure("a copied body has no call or catch site");
        }
        code.relocs ~= reloc;
    }
}

// Whether any instruction of `body_` writes the bytes
// `[offset, offset + width)` of its frame.
private bool bodyWrites(
    in InlineBody body_, in size_t offset, in size_t width,
) {
    // An indexing instruction's width field is the element size; it
    // writes one pointer. A checked load writes one element of at most a
    // word; its width field is packed.
    enum indexWidth = size_t.sizeof;
    foreach (instruction; body_.instructions) {
        if (leavesDestination(instruction))
            continue;
        size_t written = instruction.handler is &opCall
            ? body_.callSites[instruction.source].returnWidth
            : instruction.width == 0 ? 1 : instruction.width;
        const facts = factsOf(instruction.handler);
        if (facts.indexesElement || facts.widthHoldsIndexSlot)
            written = indexWidth;
        if (instruction.destination < offset + width
                && instruction.destination + written > offset)
            return true;
    }
    return false;
}

// The index of the checked load that is the only way into the return
// `returnIndex` of `instructions` and writes the value it returns, or
// `size_t.max`. The failure code between them ends in a call. It is a
// hook that does not return. A failed load writes nothing, so the
// load can write the place of the caller itself.
private size_t checkedLoadBefore(
    in Instruction[] instructions, in size_t returnIndex,
) {
    const returned = instructions[returnIndex];
    if (instructions[returnIndex - 1].handler !is &opCall)
        return size_t.max;
    size_t load = size_t.max;
    foreach (index, instruction; instructions) {
        Instruction probe = instruction;
        auto target = branchTargetField(probe);
        if (target is null || *target != returnIndex)
            continue;
        const width = checkedLoadWidth(instruction.handler);
        if (load != size_t.max || index >= returnIndex || width == 0
                || instruction.destination != returned.source
                || width != returned.width)
            return size_t.max;
        load = index;
    }
    return load;
}

// A pointer store cannot change a value whose allocation has never
// supplied an address. Check the complete caller, including loop backs
// and addresses formed after an inline call.
package void bindDeferredArguments(ref EmittedCode code) {
    if (code.deferredBindings.length == 0 || code.exposesFrame)
        return;
    const allocations = code.allocations.data;
    auto exposed = new bool[allocations.length];
    size_t allocationOf(in size_t offset, in size_t width) {
        size_t low;
        size_t high = allocations.length;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const allocation = allocations[middle];
            if (offset < allocation.offset)
                high = middle;
            else if (offset - allocation.offset >= allocation.size)
                low = middle + 1;
            else
                return width <= allocation.size
                        - (offset - allocation.offset)
                    ? middle : allocations.length;
        }
        return allocations.length;
    }
    bool expose(in size_t operand) {
        if (!isFrameOperand(operand))
            return true;
        const at = allocationOf(operand, 1);
        if (at == allocations.length)
            return false;
        exposed[at] = true;
        return true;
    }
    foreach (range; code.exposedFrames)
        foreach (i, allocation; allocations)
            if (EmittedCode.overlaps(range.offset, range.size,
                    allocation.offset, allocation.size))
                exposed[i] = true;

    foreach (instruction; code.instructions) {
        const handler = instruction.handler;
        if (handler is null)
            continue;
        const facts = factsOf(handler);
        final switch (facts.exposed) with (Facts.Exposed) {
            case nothing:
                break;
            case source:
                if (!expose(instruction.source))
                    return;
                continue;
            case destination:
                if (!expose(instruction.destination))
                    return;
                continue;
            case wholeFrame:
                // The original cold body can expose addresses absent
                // here.
                return;
        }
        if (facts.isCall) {
            const site = code.callSites[instruction.source];
            if (instruction.destination != discardResult
                    && site.returnWidth != 0
                    && !expose(instruction.destination))
                return;
            final switch (site.kind) with (CallSite.Kind) {
                case guest:
                    break;
                case native, builtin:
                    foreach (arg; site.args)
                        if (arg.width != 0 && !expose(arg.callerOffset))
                            return;
                    break;
                case indirect, value, named:
                    foreach (arg; site.nativeArgs)
                        if (arg.width != 0 && !expose(arg.callerOffset))
                            return;
                    foreach (arg; site.value.surplus)
                        if (arg.width != 0 && !expose(arg.callerOffset))
                            return;
                    break;
            }
            continue;
        }
        if (facts.known < Facts.Known.exposure)
            return;
    }

    foreach (binding; code.deferredBindings) {
        const arg = binding.arg;
        const at = allocationOf(arg.callerOffset, arg.width);
        if (at == allocations.length || exposed[at])
            continue;
        size_t rebase(in size_t offset) {
            return offset >= arg.calleeOffset
                    && offset - arg.calleeOffset < arg.width
                ? arg.callerOffset + (offset - arg.calleeOffset)
                : offset;
        }
        size_t place(in size_t operand) {
            return isFrameOperand(operand) ? rebase(operand)
                : withAddressSlot(operand, rebase(addressSlotOf(operand)));
        }
        foreach (ref instruction;
                code.instructions[binding.start .. binding.end]) {
            const facts = factsOf(instruction.handler);
            if (facts.known < Facts.Known.words)
                internalFailure("a deferred inline body has known operands");
            if (facts.hasStorageDestination(instruction.destination))
                instruction.destination = place(instruction.destination);
            if (facts.source == Facts.Word.storage)
                instruction.source = place(instruction.source);
            else if (facts.source == Facts.Word.callSite)
                foreach (ref argument;
                        code.callSites[instruction.source].args)
                    argument.callerOffset = place(argument.callerOffset);
            if (facts.right == Facts.Word.storage)
                instruction.sourceWidth = place(instruction.sourceWidth);
            if (widthHoldsIndexSlot(instruction.handler)) {
                enum low = 0xffff_ffffUL;
                instruction.width = (instruction.width & ~low)
                    | rebase(instruction.width & low);
            }
        }
        code.instructions[binding.copy].handler = null;
    }
}

// The longest code that a caller copies in place of a call. A longer
// callee stays a call.
private enum maxInlineInstructions = 100;

// The copyable form of `code`, or null. Called once the instructions are
// final except for fusing and the resolution of branch targets to
// addresses. `recursiveTarget` is the function that a call of the code to
// itself names, or null. `makeSelfSite` makes the call site through which
// the copy of a cold range runs the original function.
package InlineBody* copyableBody(alias makeSelfSite)(
    ref EmittedCode code,
    in Function* recursiveTarget,
) {
    import std.algorithm.searching: any;

    bool isSelfWindow(in CallSite site) {
        return recursiveTarget !is null && site.kind == CallSite.Kind.guest
            && site.callee is recursiveTarget && site.windowSlot != size_t.max;
    }

    size_t coldSites, coldHooks;
    foreach (range; code.cold) {
        coldSites += range.siteEnd - range.siteFirst;
        coldHooks += range.hooks;
    }
    const ordinaryCalls = code.callSites.length - coldSites
        - (code.hookSites - coldHooks);
    const recursive = code.callSites.data.any!(site => isSelfWindow(site));
    if ((!recursive && ordinaryCalls > 1)
            || (ordinaryCalls != 0 && code.cold.length != 0)
            || code.assertSites.length != 0
            || code.exceptionHandlers.length != 0
            || code.instructions.length > maxInlineInstructions)
        return null;
    size_t delegateCalls;
    foreach (i, instruction; code.instructions) {
        if (code.inCold(i))
            continue;
        if (factsOf(instruction.handler).known < Facts.Known.words)
            return null;
        if (ordinaryCalls != 0 && !recursive) {
            Instruction probe = instruction;
            const target = branchTargetField(probe);
            if (target !is null && *target <= i)
                return null;
        }
        if (instruction.handler is &opCallIndirectWindowFrame) {
            const site = &code.callSites[instruction.source];
            if (site.kind != CallSite.Kind.value || !site.hasContext)
                return null;
            ++delegateCalls;
        }
    }
    if (!recursive && delegateCalls != ordinaryCalls)
        return null;
    auto instructions = code.instructions.dup;
    CallSite[] sites;
    auto siteMap = new size_t[code.callSites.length];
    foreach (index, site; code.callSites) {
        bool cold;
        foreach (range; code.cold)
            cold |= index >= range.siteFirst && index < range.siteEnd;
        if (cold)
            continue;
        if (site.cleanupStartIndex != size_t.max)
            return null;
        if (recursive) {
            const nativeCall = site.kind == CallSite.Kind.native
                && site.nativePlan !is null;
            if (!nativeCall && !isSelfWindow(site))
                return null;
        }
        siteMap[index] = sites.length;
        site.args = site.args.dup;
        sites ~= site;
    }
    foreach (i, ref instruction; instructions) {
        if (!code.inCold(i)
                && factsOf(instruction.handler).source
                    == Facts.Word.callSite)
            instruction.source = siteMap[instruction.source];
    }
    if (code.cold.length != 0) {
        const selfSite = sites.length;
        sites ~= makeSelfSite();
        foreach (range; code.cold) {
            instructions[range.first] = Instruction(
                &opColdThrow, 0, selfSite, range.first);
            foreach (i; range.first + 1 .. range.end)
                instructions[i] = Instruction(&opJump, range.end, 0, 0);
        }
    }
    Reloc[] relocs;
    foreach (reloc; code.relocs)
        if (reloc.place.section != Place.Section.instruction
                || !code.inCold(reloc.place.index))
            relocs ~= reloc;
    return new InlineBody(
        instructions, code.constants.dup, code.frameSize, code.frameAlignment,
        relocs, sites, code.allocations.dup, code.exposesFrame,
        code.exposedFrames.dup);
}
