module snakebite.backends.bytecode.handlertable;


private:


import snakebite.failure.report: internalFailure;
import snakebite.memory.arrays: initialItems;
import std.math.algebraic: nextPow2;


// Entries that a handler finds by its address, with open addressing: the
// address is known only at load time, so the program fills the table when it
// runs. An `Entry` names its handler `handler`, which is null in a free place.
//
// The program fills most of these tables at each start. So a table does not
// grow: it has storage for `maxEntries` from its first entry on, and more
// entries are a fault of snakebite, which ends the process.
public struct HandlerTable(Entry, size_t maxEntries) {
    private alias Handler = typeof(Entry.handler);

    // At least half of the places are free, so that a search is short.
    private enum numPlaces = nextPow2(2 * maxEntries - 1);

    private Entry[] _places;
    private size_t _numEntries;

    private static size_t firstPlaceOf(in Handler handler)
        @trusted @nogc nothrow pure
    {
        import core.bitop: bsf;

        // The multiplier of Fibonacci hashing: the upper bits of the product
        // depend on each bit of the address.
        enum multiplier = 0x9E37_79B9_7F4A_7C15UL;
        enum shift = ulong.sizeof * 8 - bsf(numPlaces);

        return (cast(size_t) handler * multiplier) >> shift;
    }

    // The entry of `handler`, or null.
    public inout(Entry)* find(in Handler handler) inout @nogc nothrow pure {
        if (_places.length == 0)
            return null;
        // `auto`: it gets the entry, or a free place.
        auto place = &_places[placeOf(handler)];
        return place.handler is null ? null : place;
    }

    // The place of the entry of `handler`, or the free one that it can get.
    private size_t placeOf(in Handler handler) const @nogc nothrow pure {
        // `auto`: it goes from place to place.
        auto place = firstPlaceOf(handler);
        while (_places[place].handler !is null
                && _places[place].handler !is handler)
            place = (place + 1) & (numPlaces - 1);
        return place;
    }

    // Adds `entry`, unless the table has one for its handler. Returns the one
    // that the table has then.
    public const(Entry)* add(Entry entry) nothrow pure {
        if (_places.length == 0)
            _places = initialItems!Entry(numPlaces);
        // `auto`: a free place gets the entry.
        auto place = &_places[placeOf(entry.handler)];
        if (place.handler is null) {
            if (_numEntries == maxEntries)
                internalFailure("a table of handlers is too small");
            *place = entry;
            ++_numEntries;
        }
        return place;
    }

    // Adds `entry`. The linker can give two handlers one address, and then one
    // of two entries would be lost, so that is a fault.
    public void addOnly(Entry entry) nothrow pure {
        if (*add(entry) != entry)
            internalFailure("two handlers of one table have one address");
    }

    // The entries, in no order.
    public auto byEntry() const @nogc nothrow pure {
        import std.algorithm.iteration: filter;

        return _places.filter!((in ref entry) => entry.handler !is null);
    }
}
