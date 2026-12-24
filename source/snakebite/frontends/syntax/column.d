module snakebite.frontends.syntax.column;


private:


// An array that a parse or a compile only appends to. Its storage is reserved
// one time from an estimate, so an append in the usual case is one store.
package(snakebite.frontends) struct Column(T) {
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

    package(snakebite.frontends) inout(T)[] items() inout
        @safe @nogc nothrow pure
    {
        return _storage[0 .. _length];
    }

    package(snakebite.frontends) ref inout(T) opIndex(in size_t index) inout
        @safe @nogc nothrow pure
    {
        return _storage[0 .. _length][index];
    }

    // Appends `item` and returns its index.
    package(snakebite.frontends) uint put(T item) @safe nothrow pure {
        if (_length == _storage.length)
            grow;
        _storage[_length] = item;
        return cast(uint) _length++;
    }

    // Puts `item` at `index`, before the items that are there.
    package(snakebite.frontends) void insert(in size_t index, T item)
        @safe nothrow pure
    {
        put(item);
        foreach_reverse (i; index + 1 .. _length)
            _storage[i] = _storage[i - 1];
        _storage[index] = item;
    }

    // Keeps the first `length` items.
    package(snakebite.frontends) void truncate(in size_t length)
        @safe @nogc nothrow pure
    {
        _length = length;
    }

    private void grow() @safe nothrow pure {
        enum firstCapacity = 16;

        auto storage = new T[
            _storage.length == 0 ? firstCapacity : _storage.length * 2];
        storage[0 .. _length] = _storage[0 .. _length];
        _storage = storage;
    }
}
