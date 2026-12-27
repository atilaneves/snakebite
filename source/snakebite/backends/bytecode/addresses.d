module snakebite.backends.bytecode.addresses;


private:


// Addresses that a run while the program compiles keeps, for a search of a
// range. The set also keeps the memory of each one, so no later allocation gets
// the address.
package struct AddressSet {
    private const(ubyte)*[] _slots;
    private size_t _length;

    package void clear() nothrow {
        if (_length == 0)
            return;
        _slots[] = null;
        _length = 0;
    }

    package void add(const(ubyte)* address) nothrow {
        // One slot in two stays free, so each search ends soon.
        if (2 * _length >= _slots.length)
            grow;
        // `auto`: it gets the address.
        auto slot = &_slots[slotFor(address)];
        if (*slot !is null)
            return;
        *slot = address;
        ++_length;
    }

    private void grow() nothrow {
        const old = _slots;
        enum firstCapacity = 64;
        _slots = new const(ubyte)*[](
            old.length == 0 ? firstCapacity : 2 * old.length,
        );
        foreach (address; old)
            if (address !is null)
                _slots[slotFor(address)] = address;
    }

    // The place of `address`, or the free one for it.
    private size_t slotFor(const(ubyte)* address) const @nogc nothrow {
        const mask = _slots.length - 1;
        enum multiplier = 0x9E37_79B9_7F4A_7C15UL;
        enum numLowBits = 32;
        // Not `auto`, which is `const` here: the search changes it.
        size_t index = ((cast(size_t) address * multiplier) >> numLowBits)
            & mask;
        while (_slots[index] !is null && _slots[index] !is address)
            index = (index + 1) & mask;
        return index;
    }

    package bool isEmpty() const @safe @nogc nothrow pure {
        return _length == 0;
    }

    package bool has(const(ubyte)* address) const @nogc nothrow {
        return !isEmpty && _slots[slotFor(address)] !is null;
    }

    // Whether one of the addresses is in the `numBytes` bytes at `place`.
    package bool hasIn(const(ubyte)* place, in size_t numBytes) const
        @nogc nothrow
    {
        if (_length == 0)
            return false;
        if (numBytes < _slots.length) {
            foreach (i; 0 .. numBytes)
                if (_slots[slotFor(place + i)] !is null)
                    return true;
            return false;
        }
        foreach (address; _slots)
            if (address >= place && address < place + numBytes)
                return true;
        return false;
    }
}
