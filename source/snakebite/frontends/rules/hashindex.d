module snakebite.frontends.rules.hashindex;


private:


// Finds the items of a list by their hash. The list has the items; this has
// only the place of each one, an `Index`.
package struct HashIndex(Index) {
    @safe nothrow pure:

    import snakebite.memory.arrays: initialItems;

    @disable this(this);

    private static struct Slot {
        private uint _hash;
        // None for a free slot.
        private Index _index;
    }

    // At most half of the slots are in use, so that a search is short.
    private enum minSlotsPerItem = 2;

    private Slot[] _slots;
    private size_t _numItems;

    // A table made with no argument would have no slots.
    @disable this();

    // `numExpected` is an estimate of the number of items.
    package this(in size_t numExpected) {
        import std.math.algebraic: nextPow2;

        _slots = initialItems!Slot(nextPow2(minSlotsPerItem * numExpected));
    }

    // The item with the hash `hash` that `isWanted` says yes to, or none.
    package Index find(IsWanted)(in uint hash, scope IsWanted isWanted) const {
        const mask = _slots.length - 1;
        // `auto`: it goes from slot to slot.
        auto place = hash & mask;
        while (!_slots[place]._index.isNone) {
            const slot = _slots[place];
            if (slot._hash == hash && isWanted(slot._index))
                return slot._index;
            place = (place + 1) & mask;
        }
        return Index.init;
    }

    // Adds an item that `find` does not find.
    package void add(in uint hash, in Index index) {
        if (minSlotsPerItem * (_numItems + 1) > _slots.length)
            grow;
        put(Slot(hash, index));
        ++_numItems;
    }

    private void put(in Slot slot) @nogc {
        const mask = _slots.length - 1;
        // `auto`: it goes from slot to slot.
        auto place = slot._hash & mask;
        while (!_slots[place]._index.isNone)
            place = (place + 1) & mask;
        _slots[place] = slot;
    }

    private void grow() {
        enum growthFactor = 2;

        const old = _slots;
        _slots = initialItems!Slot(growthFactor * old.length);
        foreach (slot; old)
            if (!slot._index.isNone)
                put(slot);
    }
}


// The hash of the fields of `item`. Each is an integer, an enum, or a struct
// with one integer.
package uint hashOf(T)(in T item) @safe @nogc nothrow pure {
    import core.stdc.limits: CHAR_BIT;
    import snakebite.frontends.syntax.numbertable: mixed;

    uint hash;
    foreach (field; item.tupleof) {
        static if (is(typeof(field) == struct))
            hash = mixed(hash, hashOf(field));
        else {
            hash = mixed(hash, cast(uint) field);
            enum numLowBits = CHAR_BIT * uint.sizeof;
            static if (field.sizeof > uint.sizeof)
                hash = mixed(hash, cast(uint) (field >> numLowBits));
        }
    }
    return hash;
}
