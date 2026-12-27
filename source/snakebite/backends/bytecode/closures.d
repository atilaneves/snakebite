module snakebite.backends.bytecode.closures;


// Changes the code of a function after its last instruction, for the variables
// that the functions in it use. Whether these variables are in the frame or in
// a closure is known only then: a function near the end can be the first one
// that uses a variable, or the one that runs after this one returns.
private:


import snakebite.backends.bytecode.emitted: EmittedCode;
import snakebite.backends.bytecode.vm;
import snakebite.backends.bytecode.writer:
    indirectWindowCallHandler, windowCallHandler;
import snakebite.failure.report: internalFailure;
import std.traits: EnumMembers;


// A variable of a function that a function in it uses.
package(snakebite) struct CapturedVariable {
    import snakebite.native.value: TypeFacts;

    // Where the frame has it.
    package(snakebite) size_t place;
    package(snakebite) TypeFacts facts;
    // Whether the frame has its value when the function starts.
    package(snakebite) bool isParameter;
    // Whether nothing changes it, so that the function can use the one in its
    // frame.
    package(snakebite) bool isFixed;
    // Where the closure has it, if the function has one.
    package(snakebite) size_t closureOffset;

    // Whether the byte of the frame at `offset` is one of the variable.
    private bool has(in size_t offset) const @safe @nogc nothrow pure {
        return offset - place < facts.size;
    }
}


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


// Makes `code`, that of the function which has `variables`, use each of them in
// the closure whose address is in the frame slot `closureSlot`.
package void useClosure(
    ref EmittedCode code,
    in CapturedVariable[] variables,
    in size_t closureSlot,
) {
    // `auto`: it gets the frame slots that it loads addresses to.
    auto owner = ClosureOwner(&code, variables, closureSlot);
    code.rewrite((in size_t index, ref Instruction instruction) {
        owner.storeCaught(index);
        owner.change(instruction);
    });
}


// Makes `code`, that of a function which uses `variables` of a function around
// it, use them in the closure of that one. The frame slots `contexts` have the
// address of the closure.
package void useOuterClosure(
    ref EmittedCode code,
    in CapturedVariable[] variables,
    in size_t[] contexts,
) {
    code.eachPlaceBehind(contexts, (ref size_t place) {
        const offset = place.displacementOf;
        foreach (ref variable; variables)
            if (variable.has(offset)) {
                place += variable.closureOffset - variable.place;
                return;
            }
    });
}


// The function whose context `code` has in the frame slots `contexts` has no
// variable that another one uses, so it gave its own context and not the
// address of its frame: what was the first word of that frame is the slot.
package void skipOuterFrame(ref EmittedCode code, in size_t[] contexts) {
    code.eachPlaceBehind(contexts, (ref size_t place) {
        place = place.addressSlotOf;
    });
}


// Gives `change` each storage operand of `code` that is behind an address in
// one of the frame slots `slots`, the first one first.
private void eachPlaceBehind(Change)(
    ref EmittedCode code,
    in size_t[] slots,
    scope Change change,
) {
    import std.range: assumeSorted;

    // Most functions use only one of the functions around them.
    if (slots.length == 0)
        return;
    // `auto`: a search is not `const`.
    auto sorted = slots.assumeSorted;
    void changeIfBehind(ref size_t place) {
        if (!place.isFrameOperand && sorted.contains(place.addressSlotOf))
            change(place);
    }

    foreach (ref instruction; code.instructions.data) {
        instruction.eachStorage(
            (ref size_t place, in Field field) { changeIfBehind(place); },
        );
        if (instruction.isCall)
            code.callSites[instruction.source].eachArgument(&changeIfBehind);
    }
}


private bool isCall(in Instruction instruction) {
    return factsOf(instruction.handler).source == Facts.Word.callSite;
}


// Gives `change` each operand of `instruction` that is a place, and its field.
private void eachStorage(Change)(
    ref Instruction instruction,
    scope Change change,
) {
    const form = handlerForms.find(instruction.handler);
    if (form is null || form.isAmbiguous)
        internalFailure("the VM does not know what a handler does");
    const facts = factsOf(instruction.handler);
    foreach (field; EnumMembers!Field) {
        // `auto`: `change` can write to it.
        auto operand = instruction.operandOf(field);
        const isStorage = field == Field.destination
            ? facts.hasStorageDestination(*operand)
            : (form.storage & 1 << field) != 0;
        if (isStorage)
            change(*operand, field);
    }
}


private void eachArgument(Change)(ref CallSite site, scope Change change) {
    foreach (arguments; [site.args, site.nativeArgs, site.value.surplus])
        foreach (ref argument; arguments)
            change(argument.callerOffset);
}


// The code of a function while its variables get their places in its closure.
private struct ClosureOwner {
    import std.typecons: Nullable;

    // What an instruction can need the address of a variable for: each of its
    // fields, an index, which is only in the frame, and a callee, as the index.
    private enum indexOperand = EnumMembers!Field.length;
    private enum calleeOperand = indexOperand + 1;
    private enum numOperands = calleeOperand + 1;

    private EmittedCode* _code;
    private const(CapturedVariable)[] _variables;
    private size_t _closureSlot;
    // The frame slots that have a word of the closure for an operand.
    private Nullable!size_t[numOperands] _loaded;

    // Writes the exception that a handler at `index` has in the frame to its
    // variable, when the closure has that: the VM knows no other place for it.
    private void storeCaught(in size_t index) {
        foreach (offset; _code.caughtAt(index)) {
            const place = placeOfFrame(offset);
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
        instruction.eachStorage((ref size_t place, in Field field) {
            place = placeOf(place, field);
        });
        const indexSlot = instruction.checkedIndexSlot;
        if (indexSlot != size_t.max)
            instruction.setCheckedIndexSlot(wordOf(indexSlot, indexOperand));
        if (instruction.isCall)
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
        (*site).eachArgument((ref size_t place) {
            place = placeOfArgument(place);
        });
        const isThroughValue = site.kind == CallSite.Kind.value
            || site.kind == CallSite.Kind.indirect;
        if (isThroughValue)
            site.calleeSlotOffset =
                wordOf(site.calleeSlotOffset, calleeOperand);
    }

    // The other place of `place`, for the operand `operand`.
    private size_t placeOf(in size_t place, in size_t operand) {
        return place.isFrameOperand
            ? placeOfFrame(place)
            : place.withAddressSlot(wordOf(place.addressSlotOf, operand));
    }

    // As above, for an argument. The other ones can need an address too, so
    // each gets a slot of its own.
    private size_t placeOfArgument(in size_t place) {
        import snakebite.native.value: TypeFacts;

        if (place.isFrameOperand)
            return placeOfFrame(place);
        const word = placeOfFrame(place.addressSlotOf);
        if (word == place.addressSlotOf)
            return place;
        const slot = _code.growFrame(TypeFacts.pointer);
        _code.instructions ~= copyOfWord(slot, word);
        return place.withAddressSlot(slot);
    }

    // The place of the byte that the frame had at `offset`.
    private size_t placeOfFrame(in size_t offset) const {
        foreach (ref variable; _variables)
            if (!variable.isFixed && variable.has(offset))
                return indirectStorage(_closureSlot)
                    + variable.closureOffset + (offset - variable.place);
        return offset;
    }

    // A frame slot with the word that the frame had at `offset`, for the
    // operand `operand`.
    private size_t wordOf(in size_t offset, in size_t operand) {
        import snakebite.native.value: TypeFacts;

        const place = placeOfFrame(offset);
        if (place == offset)
            return offset;
        if (_loaded[operand].isNull)
            _loaded[operand] = _code.growFrame(TypeFacts.pointer);
        _code.instructions ~= copyOfWord(_loaded[operand].get, place);
        return _loaded[operand].get;
    }
}
