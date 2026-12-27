module snakebite.memory.arrays;


private:


// An array of `numItems` items with their initial value, as `new T[numItems]`.
// When that value is not zero, druntime copies it with a call of `memcpy` for
// each item; the loop here has no call.
package(snakebite) T[] initialItems(T)(in size_t numItems)
    @safe nothrow pure
{
    static if (__traits(isZeroInit, T))
        return new T[numItems];
    else {
        import std.array: minimallyInitializedArray;

        // `auto`: it gets the items.
        auto items = minimallyInitializedArray!(T[])(numItems);
        foreach (ref item; items)
            item = T.init;
        return items;
    }
}


// Appends `item` to `items`, which has room for `capacity` items. When it is
// full, the items move to a new array from `newArray`, which gets its length.
// `~=` on a GC array looks for the block of the array in the GC at each append.
package(snakebite) void appendWithin(alias newArray, T)(
    ref T[] items,
    ref size_t capacity,
    T item,
) @trusted {
    if (items.length == capacity) {
        capacity = grownCapacity(capacity);
        // `auto`: the items go into it.
        auto grown = newArray(capacity);
        grown[0 .. items.length] = items[];
        items = grown[0 .. items.length];
    }
    items = items.ptr[0 .. items.length + 1];
    items[$ - 1] = item;
}


// As above, with an array from the GC heap.
package(snakebite) void appendWithin(T)(
    ref T[] items,
    ref size_t capacity,
    T item,
) @safe nothrow pure {
    items.appendWithin!(length => new T[length])(capacity, item);
}


// The room that an array of `appendWithin` with the room `capacity` gets next.
package(snakebite) size_t grownCapacity(in size_t capacity)
    @safe pure nothrow @nogc
{
    enum firstCapacity = 16;
    enum growthFactor = 2;

    return capacity == 0 ? firstCapacity : growthFactor * capacity;
}


// Storage for arrays that something keeps, such as the arguments of a call
// that a compiled function refers to. An array stays where it is; many of them
// share one allocation.
package(snakebite) struct Arrays(T) {
    @disable this(this);

    private T[] _free;

    // An array of `numItems` items.
    package(snakebite) T[] take(in size_t numItems) @safe nothrow pure {
        import std.algorithm.comparison: max;

        enum numItemsAtOnce = 256;

        if (_free.length < numItems)
            _free = initialItems!T(max(numItems, numItemsAtOnce));
        // `auto`: the caller sets the items.
        auto taken = _free[0 .. numItems];
        _free = _free[numItems .. $];
        return taken;
    }

    // A copy of `items`.
    package(snakebite) T[] keep(Item: T)(Item[] items) @safe nothrow pure {
        // Most functions of a program have none of some items.
        if (items.length == 0)
            return null;
        // `auto`: it gets the items.
        auto kept = take(items.length);
        kept[] = items[];
        return kept;
    }
}
