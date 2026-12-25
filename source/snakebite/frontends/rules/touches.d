// dmd and ldc do not agree on some orders of evaluation, for example on
// whether `a == ++a` reads `a` before the right operand changes it. The rules
// note what the code of a function reads and changes, and stop at an expression
// whose result depends on such an order.
module snakebite.frontends.rules.touches;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;


// What a part of the code of a function does with some storage.
package struct Touch {
    package enum Kind : ubyte {
        read,
        // The code of a function that the code calls reads it. That is an
        // effect of the order of two calls, not of a late load.
        readByCall,
        change,
        // A pointer can refer to it from here on.
        address,
        // A slot of the frame has the address of a part of it.
        part,
    }

    private Kind _kind;
    // Whether it is storage that the code gets to through a pointer. The place
    // does not count then.
    private bool _isBehind;
    private size_t _place;
    private size_t _size;
    // For `part`.
    private size_t _slot;

    private bool overlaps(in Touch other) const @safe @nogc nothrow pure {
        return !_isBehind && !other._isBehind
            && _place < other._place + other._size
            && other._place < _place + _size;
    }
}


// The code reads the variable `value`, or finds an address in it.
package void noteRead(Reading)(ref Reading reading, in Value value) {
    note(reading, Touch.Kind.read, value);
}


// The code makes a pointer or a slice that refers to `value`.
package void noteAddress(Reading)(ref Reading reading, in Value value) {
    note(reading, Touch.Kind.address, value);
}


// The storage at `place` is a part of the variable `array`. When the code
// computed its address, the frame has it.
package void notePart(Reading)(
    ref Reading reading,
    in Value array,
    in size_t place,
) {
    static if (Reading.hasCode) {
        const slot = CodeWriter.slotOfAddress(place);
        if (!CodeWriter.isInFrame(array.place) || slot.isNull)
            return;
        const size = reading.factsOf(array.type).size;
        const isBehind = false;
        reading.elaboration.touches.put(
            Touch(Touch.Kind.part, isBehind, array.place, size, slot.get),
        );
    }
}


// The code changes `target`.
package void noteChange(Reading)(ref Reading reading, in Value target) {
    static if (Reading.hasCode) {
        note(reading, Touch.Kind.change, target);
        const slot = CodeWriter.slotOfAddress(target.place);
        if (slot.isNull)
            return;
        // `auto`: it gets the change.
        auto touches = &reading.elaboration.touches;
        foreach_reverse (touch; touches.items[reading.firstTouch .. $])
            if (touch._kind == Touch.Kind.part && touch._slot == slot.get) {
                touch._kind = Touch.Kind.change;
                touches.put(touch);
                return;
            }
    }
}


// The code calls a function that can read what a pointer refers to.
package void noteReadByCall(Reading)(ref Reading reading) {
    static if (Reading.hasCode)
        reading.elaboration.touches.put(
            Touch(Touch.Kind.readByCall, /*isBehind*/ true),
        );
}


// The code can change what a pointer refers to.
package void noteChangeBehind(Reading)(ref Reading reading) {
    static if (Reading.hasCode)
        reading.elaboration.touches.put(
            Touch(Touch.Kind.change, /*isBehind*/ true),
        );
}


private void note(Reading)(
    ref Reading reading,
    in Touch.Kind kind,
    in Value value,
) {
    static if (Reading.hasCode)
        if (!value.isConstant && value.isUsable && !value.isResult) {
            const isBehind = !CodeWriter.isInFrame(value.place);
            const size = isBehind ? 0 : reading.factsOf(value.type).size;
            reading.elaboration.touches
                .put(Touch(kind, isBehind, value.place, size));
        }
}


// Whether the code gets to `value` through an address that it has.
package bool isBehindPointer(in Value value) @safe @nogc nothrow pure {
    return value.isShared && !CodeWriter.isInFrame(value.place);
}


// The place of the next touch: where the code of a part starts.
package uint nextTouch(Reading)(ref Reading reading) {
    return reading.elaboration.touches.length;
}


// Stops at the expression at `node` when the code from the touch `middle` on
// changes what the code from the touch `start` to there reads.
package void checkOrder(Reading)(
    ref Reading reading,
    in uint start,
    in uint middle,
    in NodeIndex node,
) {
    static if (Reading.hasCode) {
        const touches = reading.elaboration.touches.items;
        const before = touches[start .. middle];
        const after = touches[middle .. $];
        if (isChangedBy(reading, before, after, Touch.Kind.read))
            stop(reading, node);
    }
}


// As above, for two parts that some compilers run in the other order: also
// when the first code changes what the second code reads.
package void checkBothOrders(Reading)(
    ref Reading reading,
    in uint start,
    in uint middle,
    in NodeIndex node,
) {
    static if (Reading.hasCode) {
        const touches = reading.elaboration.touches.items;
        const before = touches[start .. middle];
        const after = touches[middle .. $];
        const isChanged =
            isChangedBy(reading, before, after, Touch.Kind.readByCall)
            || isChangedBy(reading, after, before, Touch.Kind.readByCall);
        if (isChanged)
            stop(reading, node);
    }
}


private void stop(Reading)(ref Reading reading, in NodeIndex node) {
    reading.notImplemented(
        node,
        "an expression whose order of evaluation is not certain",
    );
}


// Whether one of `changes` can change what one of `reads` reads. The reads
// that count are those up to the kind `last`.
private bool isChangedBy(Reading)(
    ref Reading reading,
    in Touch[] reads,
    in Touch[] changes,
    in Touch.Kind last,
) {
    import std.algorithm.searching: any;

    const all = reading.elaboration.touches.items[reading.firstTouch .. $];

    bool hasAddress(in Touch touch) {
        return all.any!(
            other => other._kind == Touch.Kind.address && other.overlaps(touch),
        );
    }

    bool isSame(in Touch read, in Touch change) {
        if (read._isBehind && change._isBehind)
            return true;
        if (read._isBehind)
            return hasAddress(change);
        return change._isBehind ? hasAddress(read) : read.overlaps(change);
    }

    foreach (change; changes)
        if (change._kind == Touch.Kind.change)
            foreach (read; reads)
                if (read._kind <= last && isSame(read, change))
                    return true;
    return false;
}


// Whether code that has a value of `type` can change something through it.
package bool canChangeThrough(Reading)(ref Reading reading, in Type type) {
    import snakebite.frontends.rules.layouts: canHoldAddress, innermost;
    import snakebite.frontends.rules.typetable: TypeTable;
    import snakebite.frontends.syntax.representation: Qualifiers;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const inner = innermost(elaboration.types, type);
    const kind = elaboration.kindOf(inner);
    if (kind != TypeTable.Kind.pointer && kind != TypeTable.Kind.dynamicArray)
        return canHoldAddress(*elaboration, inner);
    enum constant = Qualifiers.const_ | Qualifiers.immutable_;
    return (elaboration.nextOf(inner).qualifiers & constant) == 0;
}
