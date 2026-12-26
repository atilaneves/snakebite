module snakebite.memory.arrays;


private:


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
            _free = new T[max(numItems, numItemsAtOnce)];
        // `auto`: the caller sets the items.
        auto taken = _free[0 .. numItems];
        _free = _free[numItems .. $];
        return taken;
    }

    // A copy of `items`.
    package(snakebite) T[] keep(Item: T)(Item[] items) @safe nothrow pure {
        // Most of the arrays of a small function are empty, and a copy costs
        // a call also then.
        if (items.length == 0)
            return null;
        // `auto`: it gets the items.
        auto kept = take(items.length);
        kept[] = items[];
        return kept;
    }
}
