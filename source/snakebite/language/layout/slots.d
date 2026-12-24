module snakebite.language.layout.slots;


private:


import snakebite.native.value: TypeFacts;


// How the frame of a function grows for its declared storage: each slot
// follows the one before it at its own alignment. It has no type of a
// frontend, so each frontend lays the parameters of a function out in the
// same way.
package(snakebite) struct SlotLayout {
    package(snakebite) size_t size;
    package(snakebite) uint alignment = 1;

    // Reserves one slot with `facts` and returns its offset.
    package(snakebite) size_t reserve(in TypeFacts facts)
        @safe @nogc nothrow pure
    {
        import snakebite.native.value: alignUp;
        import std.algorithm.comparison: max;

        const offset = alignUp(size, facts.alignment);
        // A captured zero-size local still needs an address in a live frame.
        size = offset + max(size_t(1), facts.size);
        if (facts.alignment > alignment)
            alignment = facts.alignment;
        return offset;
    }
}
