module snakebite.backends.bytecode.closures;


// Changes complete code so that it uses some variables in the memory of a
// closure and not in the frame.
private:


import snakebite.backends.bytecode.emitted: EmittedCode;
import snakebite.backends.bytecode.vm;
import snakebite.backends.bytecode.writer:
    ClosureVariable, indirectWindowCallHandler, windowCallHandler;
import snakebite.failure.report: internalFailure;
import std.traits: EnumMembers;


// Whether `instruction` writes the address of its frame for another function.
package bool isOfFrame(in Instruction instruction) @safe @nogc nothrow pure {
    return instruction.handler is &opFrameAddress
        && instruction.addressKindOf == AddressOf.wholeFrame;
}


// The instruction that copies a word from `source` to `destination`.
package Instruction copyOfWord(in size_t destination, in size_t source)
    @safe @nogc nothrow pure
{
    return Instruction(
        handler: &opCopyFixed!(size_t.sizeof),
        destination: destination,
        source: source,
        width: size_t.sizeof,
    );
}


// Makes `code` use each of `variables` at the same distance from the address in
// the frame slot `closureSlot` as from the start of the frame. An address of
// the frame for another function becomes the one in that slot.
package void throughClosure(
    ref EmittedCode code,
    in ClosureVariable[] variables,
    in size_t closureSlot,
) {
    import snakebite.backends.bytecode.relocation: Place;

    const instructions = code.instructions.data.dup;
    // Where each instruction goes, and where a jump to it goes: to the code
    // that loads the addresses for it.
    auto places = new size_t[instructions.length];
    auto targets = new size_t[instructions.length + 1];
    code.instructions.truncate(0);
    auto moved = Moved(&code, variables, closureSlot);
    foreach (index, instruction; instructions) {
        targets[index] = code.instructions.length;
        moved.storeCaught(index);
        // Not `auto`, which is `const` here: it gets other places.
        Instruction changed = instruction;
        moved.change(changed);
        places[index] = code.instructions.length;
        code.instructions ~= changed;
    }
    targets[$ - 1] = code.instructions.length;
    foreach (ref instruction; code.instructions)
        if (auto target = branchTargetField(instruction))
            *target = targets[*target];
    foreach (ref handler; code.exceptionHandlers.data) {
        handler._bodyStart = targets[handler._bodyStart];
        handler._bodyEnd = targets[handler._bodyEnd];
        handler._handler = targets[handler._handler];
        if (handler._cleanupEnd != size_t.max)
            handler._cleanupEnd = targets[handler._cleanupEnd];
    }
    foreach (ref reloc; code.relocs)
        if (reloc.place.section == Place.Section.instruction)
            reloc.place.index = places[reloc.place.index];
}


private struct Moved {
    private EmittedCode* _code;
    private const(ClosureVariable)[] _variables;
    private size_t _closureSlot;
    // The frame slot for each operand whose address is in a moved variable, or
    // 0 for one that has none yet: that is the place of a parameter.
    private size_t[numOperands] _slots;

    // An index and a callee can only be in the frame.
    private enum indexOperand = EnumMembers!Field.length;
    private enum calleeOperand = indexOperand + 1;
    private enum numOperands = calleeOperand + 1;

    // Writes the exception that a handler at `index` has in the frame to its
    // variable, when that is a moved one: the VM knows no other place for it.
    private void storeCaught(in size_t index) {
        foreach (ref handler; _code.exceptionHandlers.data) {
            const offset = handler._catchOffset;
            if (handler._handler != index || offset == size_t.max)
                continue;
            const place = storage(offset);
            if (place != offset)
                _code.instructions ~= copyOfWord(place, offset);
        }
    }

    private void change(ref Instruction instruction) {
        if (instruction.isOfFrame) {
            instruction = copyOfWord(instruction.destination, _closureSlot);
            instruction.destination =
                placeOf(instruction.destination, Field.destination);
            return;
        }
        const form = handlerForms.find(instruction.handler);
        if (form is null || form.isAmbiguous)
            internalFailure("the VM does not know what a handler does");
        const facts = factsOf(instruction.handler);
        foreach (field; EnumMembers!Field) {
            // `auto`: it gets the other place.
            auto operand = instruction.operandOf(field);
            const isStorage = field == Field.destination
                ? facts.hasStorageDestination(*operand)
                : (form.storage & 1 << field) != 0;
            if (isStorage)
                *operand = placeOf(*operand, field);
        }
        const indexSlot = instruction.checkedIndexSlot;
        if (indexSlot != size_t.max)
            instruction.width = (instruction.width & ~size_t(uint.max))
                | inFrame(indexSlot, indexOperand);
        if (facts.source == Facts.Word.callSite)
            changeCall(instruction);
    }

    private void changeCall(ref Instruction instruction) {
        const destination = instruction.destination;
        if (instruction.handler is &opCallWindowFrame)
            instruction.handler = windowCallHandler(destination);
        else if (instruction.handler is &opCallIndirectWindowFrame)
            instruction.handler = indirectWindowCallHandler(destination);
        // `auto`: its arguments get other places.
        auto site = &_code.callSites[instruction.source];
        foreach (arguments; [site.args, site.nativeArgs, site.value.surplus])
            foreach (ref argument; arguments)
                argument.callerOffset = ofArgument(argument.callerOffset);
        const isThroughValue = site.kind == CallSite.Kind.value
            || site.kind == CallSite.Kind.indirect;
        if (isThroughValue)
            site.calleeSlotOffset =
                inFrame(site.calleeSlotOffset, calleeOperand);
    }

    // The place of an argument at `place`. The other arguments can need a load
    // too.
    private size_t ofArgument(in size_t place) {
        import snakebite.native.value: TypeFacts;

        if (place.isFrameOperand)
            return storage(place);
        const pointer = storage(place.addressSlotOf);
        if (pointer == place.addressSlotOf)
            return place;
        const slot = _code.growFrame(TypeFacts.pointer);
        _code.instructions ~= copyOfWord(slot, pointer);
        return place.withAddressSlot(slot);
    }

    // The place of the storage operand `place`, which is the one of the kind
    // `operand` of its instruction.
    private size_t placeOf(in size_t place, in size_t operand) {
        return place.isFrameOperand
            ? storage(place)
            : place.withAddressSlot(inFrame(place.addressSlotOf, operand));
    }

    // The place of the byte that the frame had at `offset`.
    private size_t storage(in size_t offset) const {
        if (!offset.isFrameOperand)
            return offset;
        foreach (ref variable; _variables)
            if (!variable.isFixed && offset - variable.place < variable.size)
                return indirectStorage(_closureSlot) + offset;
        return offset;
    }

    // A frame slot with the word at `offset`, for `operand`.
    private size_t inFrame(in size_t offset, in size_t operand) {
        import snakebite.native.value: TypeFacts;

        const place = storage(offset);
        if (place == offset)
            return offset;
        if (_slots[operand] == 0)
            _slots[operand] = _code.growFrame(TypeFacts.pointer);
        _code.instructions ~= copyOfWord(_slots[operand], place);
        return _slots[operand];
    }
}
