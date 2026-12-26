module snakebite.backends.bytecode.homes;


// Finds the elements of the static arrays of a run while the program compiles.
// In dmd a variable with a static array refers to an array, and a copy of it
// can make two variables refer to one array. The **home** of a variable is the
// storage of the array that it refers to. Each instruction of a run gets to
// the variable through its home, so two variables with one home are one array.
private:


import snakebite.backends.bytecode.addresses: AddressSet;


// The home of one variable of a call that runs. The frame of the call has it.
package struct Home {
    // Where the variable has its array now.
    package ubyte* place;
    package uint numBytes;
    // Whether another variable, or a part of one, can have the array too.
    package bool isShared;
    // Whether the array is a part of a variable or of an allocation.
    package bool isPart;
    // Whether another variable has the structs in the array, but has an array
    // of its own.
    package bool sharesElements;
    // Whether a parameter and its argument are the array.
    package bool isArgument;

    // The variable gets the array at `place`, which something else has too.
    package void bindTo(ubyte* place, in bool isPart) @safe @nogc nothrow pure {
        this = Home(place, numBytes, /*isShared*/ true, isPart);
    }

    // The variable gets the array at `place`, which nothing else has.
    package void renew(ubyte* place) @safe @nogc nothrow pure {
        this = Home(place, numBytes);
    }

    private bool overlaps(const(ubyte)* start, in size_t numBytes) const
        @trusted @nogc nothrow pure
    {
        return place < start + numBytes && start < place + this.numBytes;
    }

    private bool isInside(const(ubyte)* start, in size_t numBytes) const
        @trusted @nogc nothrow pure
    {
        return place >= start
            && place + this.numBytes <= start + numBytes;
    }
}


// The homes of the calls that run, and what a run has to know of the addresses
// in their arrays.
package struct Homes {
    // The home of an argument, before its call.
    private struct Argument {
        // Where the call window has the argument.
        private const(ubyte)* place;
        private ubyte* home;
        private bool sharesElements;
    }

    // A home of a call that runs.
    private struct Entry {
        private Home* home;
        alias home this;
        // The frame of the call.
        private const(ubyte)* frame;
    }

    private Entry[] _homes;
    private size_t _numHomes;
    private Argument[] _arguments;
    private size_t _numArguments;
    // The addresses that the program took of a part of an array or of a struct.
    // The set also keeps the memory of each one, so no later allocation gets
    // the address.
    private AddressSet _taken;
    // As above, only of parts of structs.
    private AddressSet _takenInStructs;
    // Whether a variable of a run got the structs of another one.
    private bool _hasSharedElements;

    // The run that is the outermost one ends.
    package void clear() nothrow {
        _numHomes = 0;
        _numArguments = 0;
        _taken.clear;
        _takenInStructs.clear;
        _hasSharedElements = false;
    }

    // Whether a call that runs, or that ended, has a home.
    pragma(inline, true)
    package bool hasHomes() const @safe @nogc nothrow pure {
        return _numHomes != 0;
    }

    // The call of `frame` runs, and each call after it has ended.
    pragma(inline, true)
    package void endAfter(const(ubyte)* frame) @nogc nothrow {
        while (_numHomes != 0 && _homes[_numHomes - 1].frame > frame)
            --_numHomes;
    }

    // Starts the variable of a new call, of `frame`, that has `numBytes` bytes
    // at `place`.
    package void start(
        Home* home,
        ubyte* place,
        in uint numBytes,
        const(ubyte)* frame,
    ) nothrow {
        *home = Home(place, numBytes);
        append(_homes, _numHomes, Entry(home, frame));
    }

    // Whether a new array for the variable with the home `home` has to have
    // other storage: something else can still use this one.
    package bool isUsed(const(Home)* home) const @nogc nothrow {
        return home.isShared || home.isPart
            || isTaken(home.place, home.numBytes);
    }

    // Whether a variable of a call before that of `frame` has an array in the
    // `numBytes` bytes at `place`.
    package bool hasBefore(
        const(ubyte)* frame,
        const(ubyte)* place,
        in size_t numBytes,
    ) const @nogc nothrow {
        foreach (entry; _homes[0 .. _numHomes])
            if (entry.frame < frame && entry.home.overlaps(place, numBytes))
                return true;
        return false;
    }

    // The parameter with the home `home`, whose argument is at `place` in the
    // call window, gets the array of the argument.
    package void startParameter(Home* home, const(ubyte)* place) @nogc nothrow {
        foreach_reverse (i; 0 .. _numArguments) {
            const argument = &_arguments[i];
            if (argument.place !is place)
                continue;
            home.bindTo(cast(ubyte*) argument.home, /*isPart*/ true);
            home.isArgument = true;
            home.sharesElements = argument.sharesElements;
            return;
        }
    }

    // No call uses the arguments from `place` on any more.
    package void dropArguments(const(ubyte)* place) @nogc nothrow {
        while (_numArguments != 0
                && _arguments[_numArguments - 1].place >= place)
            --_numArguments;
    }

    package bool hasArguments() const @safe @nogc nothrow pure {
        return _numArguments != 0;
    }

    // The argument at `place` in a call window is the array at `home`.
    package void addArgument(
        const(ubyte)* place,
        ubyte* home,
        in bool sharesElements,
    ) nothrow {
        append(
            _arguments,
            _numArguments,
            Argument(place, home, sharesElements),
        );
    }

    package void addTaken(const(ubyte)* address, in bool isInStruct) nothrow {
        _taken.add(address);
        if (isInStruct)
            _takenInStructs.add(address);
    }

    // Whether the program took an address in the `numBytes` bytes at `place`.
    package bool isTaken(const(ubyte)* place, in size_t numBytes) const
        @nogc nothrow
    {
        return _taken.hasIn(place, numBytes);
    }

    // As above, of a part of a struct there.
    package bool isTakenInStruct(const(ubyte)* place, in size_t numBytes) const
        @nogc nothrow
    {
        return _takenInStructs.hasIn(place, numBytes);
    }

    // Two variables have the same structs from now on.
    package void noteSharedElements(Home* first, Home* second) @nogc nothrow {
        if (first !is null)
            first.sharesElements = true;
        if (second !is null)
            second.sharesElements = true;
        _hasSharedElements = true;
    }

    // Whether the variable with the home `home` and a parameter have one array.
    package bool isOfArgument(const(Home)* home) const @nogc nothrow {
        foreach (other; _homes[0 .. _numHomes])
            if (other.isArgument && other.overlaps(home.place, home.numBytes))
                return true;
        return false;
    }

    // Whether another variable has structs in the `numBytes` bytes at `place`.
    package bool hasSharedElements(const(ubyte)* place, in size_t numBytes)
        const @nogc nothrow
    {
        if (!_hasSharedElements)
            return false;
        foreach (home; _homes[0 .. _numHomes])
            if (home.sharesElements && home.overlaps(place, numBytes))
                return true;
        return false;
    }

    // The part of a variable or of an allocation at `place` gets another array.
    // The variables that have the array that is there keep it. False when an
    // address can refer to that array, or when this cannot say what has it.
    package bool leave(ubyte* place, in uint numBytes) nothrow {
        import core.stdc.string: memcpy;

        if (isTaken(place, numBytes))
            return false;
        // `auto`: it gets the array when a variable needs it.
        ubyte* kept;
        foreach (home; _homes[0 .. _numHomes]) {
            if (!home.overlaps(place, numBytes))
                continue;
            // The variable has more than the part, so it sees the new array.
            const isWhole = home.place <= place
                && home.place + home.numBytes >= place + numBytes
                && home.numBytes > numBytes;
            if (isWhole)
                continue;
            if (!home.isPart || !home.isInside(place, numBytes))
                return false;
            if (kept is null) {
                kept = newArray(numBytes).ptr;
                memcpy(kept, place, numBytes);
            }
            home.bindTo(kept + (home.place - place), /*isPart*/ false);
        }
        return true;
    }

    // The part of a variable or of an allocation at `place` gets the array of
    // the variable with the home `source`. The array moves to `place`. False
    // when an address can refer to it, or when it is a part already.
    package bool moveTo(ubyte* place, Home* source) nothrow {
        import core.stdc.string: memcpy;

        // `auto`: the loop changes the home.
        auto old = source.place;
        const numBytes = source.numBytes;
        bool isMovable(in Home home) {
            return !home.overlaps(old, numBytes)
                || (home.isInside(old, numBytes)
                    && (!home.isPart || home.isArgument));
        }
        if (source.isPart && !source.isArgument || isTaken(old, numBytes))
            return false;
        bool hasOwner;
        foreach (home; _homes[0 .. _numHomes]) {
            if (!isMovable(*home.home))
                return false;
            hasOwner = hasOwner
                || (!home.isArgument && home.overlaps(old, numBytes));
        }
        // The array of an argument that is a part of something else.
        if (!hasOwner)
            return false;
        memcpy(place, old, numBytes);
        foreach (home; _homes[0 .. _numHomes])
            if (home.overlaps(old, numBytes)) {
                const isElements = home.sharesElements;
                home.bindTo(place + (home.place - old), /*isPart*/ true);
                home.sharesElements = isElements;
            }
        return true;
    }

    private static void append(T)(ref T[] items, ref size_t length, T item)
        nothrow
    {
        if (length == items.length) {
            enum firstCapacity = 64;
            items.length = length == 0 ? firstCapacity : 2 * length;
        }
        items[length++] = item;
    }
}


// The storage for a new array. Nothing says when its last use is, so the
// garbage collector owns it.
package ubyte[] newArray(in size_t numBytes) nothrow {
    // Memory for `void` can have pointers.
    return cast(ubyte[]) new void[](numBytes);
}
