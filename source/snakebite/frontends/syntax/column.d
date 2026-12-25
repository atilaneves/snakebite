module snakebite.frontends.syntax.column;


private:


// An array that a parse or a compile only appends to. Its storage is reserved
// one time from an estimate, so an append in the usual case is one store.
// `Index` is the type of the place of an item.
package(snakebite.frontends) struct Column(T, Index = uint) {
    // A copy would share the free storage with the original.
    @disable this(this);

    private T[] _storage;
    private size_t _length;

    package(snakebite.frontends) this(in size_t capacity) @safe nothrow pure {
        _storage = new T[capacity];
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

    package(snakebite.frontends) ref inout(T) opIndex(in Index index) inout
        @safe @nogc nothrow pure
    {
        static if (is(Index == uint))
            return items[index];
        else
            return items[index.value];
    }

    // Appends `item` and returns its index.
    package(snakebite.frontends) Index put(T item) @safe nothrow pure {
        const index = next;
        if (_length == _storage.length)
            grow(_length + 1);
        _storage[_length++] = item;
        return index;
    }

    // Adds `numItems` items, which the caller then sets.
    package(snakebite.frontends) void extend(in size_t numItems)
        @safe nothrow pure
    {
        if (_length + numItems > _storage.length)
            grow(_length + numItems);
        _length += numItems;
    }

    // Keeps only the items of now when the result goes.
    package(snakebite.frontends) auto truncatedAtEnd() @safe @nogc nothrow pure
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

    private void grow(in size_t minCapacity) @safe nothrow pure {
        import std.algorithm.comparison: max;

        enum firstCapacity = 16;
        enum growthFactor = 2;

        // `auto`: the items go into it.
        auto storage = new T[
            max(firstCapacity, minCapacity, growthFactor * _storage.length)];
        storage[0 .. _length] = _storage[0 .. _length];
        _storage = storage;
    }
}


// Storage for arrays that something keeps, such as the arguments of a call
// that a compiled function refers to. An array stays where it is; many of them
// share one allocation.
package(snakebite.frontends) struct Arrays(T) {
    @disable this(this);

    private T[] _free;

    // An array of `numItems` items.
    package(snakebite.frontends) T[] take(in size_t numItems)
        @safe nothrow pure
    {
        import std.algorithm.comparison: max;

        enum numItemsAtOnce = 256;

        if (_free.length < numItems)
            _free = new T[max(numItems, numItemsAtOnce)];
        // `auto`: the caller sets the items.
        auto taken = _free[0 .. numItems];
        _free = _free[numItems .. $];
        return taken;
    }
}
