module snakebite.frontends.syntax.numbertable;


private:


// The hash of numbers that follow each other: `hash` is the one of those before
// `number`.
package(snakebite.frontends) uint mixed(in uint hash, in uint number)
    @safe @nogc nothrow pure
{
    // The multiplier of Fibonacci hashing for 64 bits. The upper half of the
    // product depends on each bit of the two numbers.
    enum ulong multiplier = 0x9E37_79B9_7F4A_7C15;
    enum halfBits = 32;

    const product = ((ulong(hash) << halfBits | number) ^ hash) * multiplier;
    return cast(uint) (product >> halfBits);
}


// A map from a number to a number, with open addressing. A key is an index or
// the number of an identifier, never text.
package(snakebite.frontends) struct NumberTable {
    // What `find` gives for a key that the table does not have. It is no
    // value.
    package(snakebite.frontends) enum uint none = uint.max;

    private struct Slot {
        uint key = none;
        uint value;
    }

    private Slot[] _slots;
    private size_t _numKeys;

    package(snakebite.frontends) uint find(in uint key) const
        @safe @nogc nothrow pure
    {
        if (_slots.length == 0)
            return none;
        const slot = _slots[slotOf(key)];
        return slot.key == key ? slot.value : none;
    }

    // Adds `key`, which the table does not have.
    package(snakebite.frontends) void add(in uint key, in uint value)
        @safe nothrow pure
    {
        if (2 * (_numKeys + 1) > _slots.length)
            grow;
        _slots[slotOf(key)] = Slot(key, value);
        ++_numKeys;
    }

    // The slot that holds `key`, or the free one where it goes. At least half
    // of the slots are free, so the search ends.
    private size_t slotOf(in uint key) const @safe @nogc nothrow pure {
        // The multiplier of Fibonacci hashing, 2^32 divided by the golden
        // ratio: it spreads keys that follow each other.
        enum uint multiplier = 0x9E37_79B9;

        const mask = _slots.length - 1;
        size_t index = (key * multiplier >> 7) & mask;
        while (_slots[index].key != none && _slots[index].key != key)
            index = (index + 1) & mask;
        return index;
    }

    private void grow() @safe nothrow pure {
        enum firstCapacity = 16;

        const old = _slots;
        _slots = new Slot[old.length == 0 ? firstCapacity : old.length * 2];
        foreach (slot; old)
            if (slot.key != none)
                _slots[slotOf(slot.key)] = slot;
    }
}
