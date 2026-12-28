module snakebite.frontends.syntax.column;


private:


import std.array: minimallyInitializedArray;


// An array that a parse or a compile only appends to. Its storage is reserved
// one time from an estimate, so an append in the usual case is one store.
// `Index` is the type of the place of an item.
package(snakebite.frontends) struct Column(T, Index = uint) {
    // A copy would share the free storage with the original.
    @disable this(this);

    // What is after the last item has no meaning: an item gets its value when
    // the column gets the item. So new storage gets no initial values, which
    // the other tables need (`initialItems`).
    private T[] _storage;
    private size_t _length;

    package(snakebite.frontends) this(in size_t capacity) @safe nothrow pure {
        _storage = minimallyInitializedArray!(T[])(capacity);
    }

    package(snakebite.frontends) uint length() const @safe @nogc nothrow pure {
        return cast(uint) _length;
    }

    // The place that the next item gets.
    package(snakebite.frontends) Index next() const @safe @nogc nothrow pure {
        return Index(length);
    }

    package(snakebite.frontends) inout(T)[] items() inout
        @safe @nogc nothrow pure
    {
        return _storage[0 .. _length];
    }

    // The place of each item.
    package(snakebite.frontends) auto indices() const @safe @nogc nothrow pure {
        import std.algorithm.iteration: map;
        import std.range: iota;

        return iota(length).map!(index => Index(index));
    }

    // It is one read, so there is no call for it.
    pragma(inline, true)
    package(snakebite.frontends) ref inout(T) opIndex(in Index index) inout
        @trusted @nogc nothrow pure
    {
        static if (is(Index == uint))
            const place = index;
        else
            const place = index.value;
        // Not an `assert`, which a release build does not have: the storage
        // after the last item can have the items of before.
        if (place >= _length)
            stopAtMissingItem;
        // Its length is not less than `_length`, and the rules read columns all
        // the time, so there is no second check.
        return _storage.ptr[place];
    }

    // Appends `item` and returns its index. It is almost always one store, so
    // there is no call for it.
    pragma(inline, true)
    package(snakebite.frontends) Index put(T item) @safe nothrow pure {
        const index = next;
        // With `>=`, and not `==`, the compiler sees that the store is in the
        // storage.
        if (_length >= _storage.length)
            grow(_length + 1);
        _storage[_length++] = item;
        return index;
    }

    // Adds `numItems` items with their initial value.
    package(snakebite.frontends) void extend(in size_t numItems)
        @safe nothrow pure
    {
        foreach (ref item; addUnset(numItems))
            item = T.init;
    }

    // Adds `numItems` items with no value, and returns them for the caller to
    // set: a caller that sets each of them does not pay for initial values.
    package(snakebite.frontends) T[] addUnset(in size_t numItems)
        @safe nothrow pure
    {
        const first = _length;
        if (first + numItems > _storage.length)
            grow(first + numItems);
        _length = first + numItems;
        return _storage[first .. _length];
    }

    // Takes the last item out.
    package(snakebite.frontends) T takeLast() @safe @nogc nothrow pure
    in (_length != 0)
    {
        return _storage[--_length];
    }

    // Keeps only the items of now when the result goes.
    package(snakebite.frontends) auto truncatedAtEnd() return
        @safe @nogc nothrow pure
    {
        import snakebite.frontends.syntax.restored: setUntilEnd;

        return setUntilEnd(_length, _length);
    }

    // Keeps the first `numItems` items.
    package(snakebite.frontends) void truncate(in size_t numItems)
        @safe @nogc nothrow pure
    in (numItems <= _length)
    {
        _length = numItems;
    }

    // It is seldom needed, so its code stays out of its caller.
    pragma(inline, false)
    private void grow(in size_t minCapacity) @safe nothrow pure {
        import std.algorithm.comparison: max;

        enum firstCapacity = 16;
        enum growthFactor = 2;

        // `auto`: the items go into it.
        auto storage = minimallyInitializedArray!(T[])(
            max(firstCapacity, minCapacity, growthFactor * _storage.length),
        );
        storage[0 .. _length] = _storage[0 .. _length];
        _storage = storage;
    }
}


// It keeps its code out of each read of a column.
pragma(inline, false)
private noreturn stopAtMissingItem() @safe @nogc nothrow pure {
    import snakebite.failure.report: internalFailure;

    internalFailure("this column does not have the item");
}
