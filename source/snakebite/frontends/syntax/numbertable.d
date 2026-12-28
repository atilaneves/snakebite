module snakebite.frontends.syntax.numbertable;


private:


import snakebite.memory.arrays: initialItems;


// The hash of numbers that follow each other: `hash` is the one of those before
// `number`.
package(snakebite.frontends) uint mixed(in uint hash, in ulong number)
    @safe @nogc nothrow pure
{
    // The multiplier of Fibonacci hashing for 64 bits.
    enum multiplier = 0x9E37_79B9_7F4A_7C15;
    enum halfBits = 32;

    // A bit of a product depends only on the bits below it, so the upper half
    // of the first product goes into the lower half before the second one. A
    // table finds an item by the low bits of the result. With one product, they
    // are the same for all numbers whose low bits are zero, as `1UL << 48`.
    const product = ((ulong(hash) << halfBits ^ number) ^ hash) * multiplier;
    const spread = (product ^ product >> halfBits) * multiplier;
    return cast(uint) (spread >> halfBits);
}


// A map from one kind of `Number` to another, with open addressing. A key is
// never text.
package(snakebite.frontends) struct NumberTable(Key, Value) {
    private struct Slot {
        private Key _key;
        private Value _value;
    }

    private Slot[] _slots;
    private size_t _numKeys;

    package(snakebite.frontends) NumberTable dup() const @safe nothrow pure {
        return NumberTable(_slots.dup, _numKeys);
    }

    // The value of `key`, or the number of no thing when the table does not
    // have the key.
    package(snakebite.frontends) Value find(in Key key) const
        @safe @nogc nothrow pure
    {
        return _slots.length == 0 ? Value.init : _slots[slotOf(key)]._value;
    }

    // Adds `key`, which the table does not have.
    package(snakebite.frontends) void add(in Key key, in Value value)
        @safe nothrow pure
    in (!key.isNone && !value.isNone)
    {
        // At most half of the slots are in use.
        enum minSlotsPerKey = 2;

        if (minSlotsPerKey * (_numKeys + 1) > _slots.length)
            grow;
        _slots[slotOf(key)] = Slot(key, value);
        ++_numKeys;
    }

    // Gives `key` the value `value`, whether the table has the key or not.
    package(snakebite.frontends) void set(in Key key, in Value value)
        @safe nothrow pure
    in (!value.isNone)
    {
        if (find(key).isNone)
            return add(key, value);
        _slots[slotOf(key)]._value = value;
    }

    // The slot that holds `key`, or the free one where it goes. At least half
    // of the slots are free, so the search ends.
    private size_t slotOf(in Key key) const @safe @nogc nothrow pure {
        // The multiplier of Fibonacci hashing, 2^32 divided by the golden
        // ratio: it spreads keys that follow each other.
        enum multiplier = 0x9E37_79B9;
        // The low bits of the product depend on few bits of the key.
        enum numWeakBits = 7;

        const mask = _slots.length - 1;
        // `auto`: it goes from slot to slot.
        auto index = (key.value * multiplier >> numWeakBits) & mask;
        while (!_slots[index]._key.isNone && _slots[index]._key != key)
            index = (index + 1) & mask;
        return index;
    }

    private void grow() @safe nothrow pure {
        enum firstCapacity = 16;
        enum growthFactor = 2;

        const old = _slots;
        _slots = initialItems!Slot(
            old.length == 0 ? firstCapacity : old.length * growthFactor,
        );
        foreach (slot; old)
            if (!slot._key.isNone)
                _slots[slotOf(slot._key)] = slot;
    }
}
