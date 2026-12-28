module snakebite.memory.arrays;


private:


import std.array: minimallyInitializedArray;


// An array of `numItems` items with their initial value, as `new T[numItems]`.
// When that value is not zero, druntime copies it with a call of `memcpy` for
// each item; the loop here has no call.
package(snakebite) T[] initialItems(T)(in size_t numItems)
    @safe nothrow pure
{
    static if (__traits(isZeroInit, T))
        return new T[numItems];
    else {
        // `auto`: it gets the items.
        auto items = minimallyInitializedArray!(T[])(numItems);
        items.setInitial;
        return items;
    }
}


// Gives each of `items` its initial value.
private void setInitial(T)(T[] items) @safe @nogc nothrow pure {
    foreach (ref item; items)
        item = T.init;
}


// An array that grows at its end. Its capacity is the number of items that it
// can hold before they move to a new array. `~=` on a GC array looks for the
// block of the array in the GC at each append; this does not.
public struct GrowingArray(T) {
    // A copy would write its items over those of the original.
    @disable this(this);

    // Its length is the capacity.
    private T[] _storage;
    private size_t _numItems;

    // Has `items`, and no capacity for more of them.
    public this(T[] items) @safe @nogc nothrow pure {
        _storage = items;
        _numItems = items.length;
    }

    public inout(T)[] items() inout @safe @nogc nothrow pure {
        return _storage[0 .. _numItems];
    }

    // Appends `item`, with storage from the GC heap.
    public void append(T item) @safe nothrow pure {
        append(item, (in size_t capacity) => new T[capacity]);
    }

    // Appends `item`. `newStorage` makes an array of a given length, for when
    // the items have to move.
    public void append(NewStorage)(
        T item,
        scope NewStorage newStorage,
    ) {
        if (_numItems == _storage.length) {
            // `auto`: the items go into it.
            auto grown = newStorage(grownCapacity(_storage.length));
            grown[0 .. _numItems] = items;
            _storage = grown;
        }
        _storage[_numItems++] = item;
    }

    // Takes out the item at `index`. The items after it keep their order.
    public void removeAt(in size_t index) @safe @nogc nothrow pure {
        foreach (i; index + 1 .. _numItems)
            _storage[i - 1] = _storage[i];
        // The GC would find what it points to.
        items[$ - 1] = T.init;
        --_numItems;
    }
}


// The capacity that a `GrowingArray` with the capacity `capacity` gets next.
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

    // Its items are not `T.init`: most of them get a copy of another item. They
    // are zero when `T` has pointers, because the GC reads them.
    private T[] _free;
    // The number of items of the last allocation.
    private size_t _numAllocated;

    // An array of `numItems` items.
    package(snakebite) T[] take(in size_t numItems) @safe nothrow pure {
        // `auto`: the items get their value here.
        auto taken = takeUnset(numItems);
        taken.setInitial;
        return taken;
    }

    // As above, for a caller that sets each item.
    private T[] takeUnset(in size_t numItems) @safe nothrow pure {
        import std.algorithm.comparison: max, min;

        enum maxItemsAtOnce = 256;

        if (_free.length < numItems) {
            // Each collection of the program that runs scans the free items
            // too, so a small program gets a small allocation.
            _numAllocated =
                max(numItems, min(grownCapacity(_numAllocated), maxItemsAtOnce));
            _free = minimallyInitializedArray!(T[])(_numAllocated);
        }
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
        auto kept = takeUnset(items.length);
        kept[] = items[];
        return kept;
    }
}
