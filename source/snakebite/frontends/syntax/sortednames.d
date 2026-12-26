module snakebite.frontends.syntax.sortednames;


// Finds the names of a template that has many of them.
private:


import snakebite.frontends.syntax.numbers: IdentifierNumber, Number;
import snakebite.frontends.syntax.representation: noEnd, TemplateName;


// The place of a name among those of its template.
package alias NamePlace = Number!"name of a template";


// The names of one template in the order of their identifiers, so the time to
// find one does almost not depend on how many the template has.
package struct SortedNames {
    @safe nothrow pure:

    private static struct Entry {
        // The identifier, and then the byte that the name starts at. A number
        // of no identifier is for a mixin.
        private ulong _key;
        private uint _end;
        private NamePlace _place;
        // The last entry before this one with the same identifier and a later
        // end, or none. The entries between them end with this one or before
        // it.
        private Number!"sorted name" _before;
    }

    private Entry[] _entries;

    package this(in TemplateName[] names) {
        import std.algorithm.sorting: sort;
        import std.array: appender;

        // `auto`: it gets the entries.
        auto entries = appender!(Entry[]);
        foreach (i, name; names) {
            const place = NamePlace(cast(uint) i);
            if (!name.identifier.isNone)
                entries ~= Entry(
                    keyOf(name.identifier, name.start),
                    name.end,
                    place,
                );
            if (name.isMixin)
                entries ~= Entry(
                    keyOf(IdentifierNumber.init, name.start),
                    name.end,
                    place,
                );
        }
        _entries = entries[];
        // The text can declare two names at one byte.
        _entries.sort!((a, b) => a._key < b._key
            || (a._key == b._key && a._place.value < b._place.value));
        foreach (i, ref entry; _entries) {
            // `auto`: it goes to the one with a later end.
            auto before = i;
            if (before != 0 && isSame(before - 1, entry._key))
                --before;
            else
                continue;
            while (_entries[before]._end <= entry._end) {
                if (_entries[before]._before.isNone)
                    break;
                before = _entries[before]._before.value;
            }
            if (_entries[before]._end > entry._end)
                entry._before = Number!"sorted name"(cast(uint) before);
        }
    }

    // The bits of a key that have the byte.
    private enum numStartBits = 32;

    private static ulong keyOf(in IdentifierNumber identifier, in uint start)
        @nogc
    {
        return ulong(identifier.value) << numStartBits | start;
    }

    // Whether the entry `index` has the identifier of `key`.
    private bool isSame(in size_t index, in ulong key) const @nogc {
        return _entries[index]._key >> numStartBits == key >> numStartBits;
    }

    // How many entries have `identifier` and start at `position` or before it,
    // or have an identifier before it.
    private size_t numUpTo(in IdentifierNumber identifier, in uint position)
        const @nogc
    {
        import std.algorithm.iteration: map;
        import std.range: assumeSorted;

        return _entries
            .map!(entry => entry._key)
            .assumeSorted
            .lowerBound(keyOf(identifier, position) + 1)
            .length;
    }

    // The last name `identifier` that starts at `position` or before it and
    // ends after it, or none. With no identifier, the last such mixin.
    package NamePlace lastAt(
        in IdentifierNumber identifier,
        in uint position,
    ) const @nogc {
        // `auto`: it goes out of the blocks that end before the position.
        auto numBefore = numUpTo(identifier, position);
        const key = keyOf(identifier, position);
        if (numBefore == 0 || !isSame(numBefore - 1, key))
            return NamePlace.init;
        while (true) {
            const entry = _entries[numBefore - 1];
            if (entry._end > position)
                return entry._place;
            if (entry._before.isNone)
                return NamePlace.init;
            numBefore = entry._before.value + 1;
        }
    }

    // The last name `identifier` that has no end, or none. With no identifier,
    // the last such mixin.
    package NamePlace lastWithNoEnd(in IdentifierNumber identifier) const
        @nogc
    {
        // Each other name ends at this byte or before it.
        enum lastByte = noEnd - 1;

        return lastAt(identifier, lastByte);
    }

    // Each name `identifier`, in the order of the text.
    package const(Entry)[] all(in IdentifierNumber identifier) const return
        @nogc
    {
        const start = identifier.value == 0
            ? 0
            : numUpTo(IdentifierNumber(identifier.value - 1), uint.max);
        return _entries[start .. numUpTo(identifier, uint.max)];
    }
}


// The names of a template that are one identifier, the last one first.
package(snakebite.frontends) struct NamesWith {
    @safe @nogc nothrow pure:

    // The names that can come, up to the present one, when there are no
    // entries, and all the names when there are.
    private const(TemplateName)[] _names;
    private IdentifierNumber _identifier;
    private bool _isSorted;
    // Those that come.
    private const(SortedNames.Entry)[] _entries;

    package this(
        return const(TemplateName)[] names,
        in IdentifierNumber identifier,
    ) {
        _names = upToLast(names, identifier);
        _identifier = identifier;
    }

    package this(
        return const(TemplateName)[] names,
        return const(SortedNames.Entry)[] entries,
    ) {
        _names = names;
        _entries = entries;
        _isSorted = true;
    }

    // `names` up to the last one that is `identifier`.
    private static const(TemplateName)[] upToLast(
        return scope const(TemplateName)[] names,
        in IdentifierNumber identifier,
    ) {
        while (names.length != 0 && names[$ - 1].identifier != identifier)
            names = names[0 .. $ - 1];
        return names;
    }

    // Phobos uses the functions of a range, so they are `public`.
    public bool empty() const scope {
        return _isSorted ? _entries.length == 0 : _names.length == 0;
    }

    public TemplateName front() const scope {
        return _isSorted
            ? _names[_entries[$ - 1]._place.value]
            : _names[$ - 1];
    }

    public void popFront() scope {
        if (_isSorted)
            _entries = _entries[0 .. $ - 1];
        else
            _names = upToLast(_names[0 .. $ - 1], _identifier);
    }
}
