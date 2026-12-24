module snakebite.frontends.syntax.identifiers;


private:

import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.token: keywords;


// The identifiers of one compile. Each spelling has one number, so code after
// the lexer compares numbers and no text. The keywords have the first ones.
package(snakebite) struct Identifiers {
    // Spellings that the rules of D name and that are not keywords, after the
    // keywords.
    package(snakebite.frontends) enum WellKnown : uint {
        main = keywords.length,
    }
    private enum string[] wellKnown = ["main"];

    @disable this(this);

    private struct Entry {
        uint start;
        uint length;
        uint hash;
    }

    private Column!Entry _entries;
    private Column!char _spellings;
    // The index in `_entries` plus one, or 0 for a free slot.
    private uint[] _slots;

    // A table made with no argument would have no keywords.
    @disable this();

    // `numExpected` is an estimate of the number of identifiers.
    package(snakebite) this(in size_t numExpected) @safe nothrow pure {
        import std.math.algebraic: nextPow2;

        const expected = keywords.length + numExpected;
        _entries = Column!Entry(expected);
        _spellings = Column!char(8 * expected);
        _slots = new uint[nextPow2(2 * expected)];
        foreach (keyword; keywords)
            numberOf(keyword, hashOf(keyword));
        foreach (name; wellKnown)
            numberOf(name, hashOf(name));
    }

    // The hash that `numberOf` takes, one character at a time.
    package(snakebite.frontends) struct Hash {
        // The start and the multiplier of the 32-bit FNV-1a hash.
        private uint _value = 0x811C_9DC5;
        private enum uint multiplier = 0x0100_0193;

        package(snakebite.frontends) void put(in char c)
            @safe @nogc nothrow pure
        {
            _value = (_value ^ c) * multiplier;
        }
    }

    private static Hash hashOf(in char[] spelling) @safe @nogc nothrow pure {
        import std.utf: byCodeUnit;

        Hash hash;
        foreach (c; spelling.byCodeUnit)
            hash.put(c);
        return hash;
    }

    // The number of `spelling`, whose hash is `hash`.
    package(snakebite.frontends) uint numberOf(
        in char[] spelling, in Hash hash,
    ) @safe nothrow pure {
        const mask = _slots.length - 1;
        size_t index = hash._value & mask;
        while (_slots[index] != 0) {
            const number = _slots[index] - 1;
            if (_entries[number].hash == hash._value
                    && spellingOf(number) == spelling)
                return number;
            index = (index + 1) & mask;
        }

        const start = _spellings.length;
        foreach (i; 0 .. spelling.length)
            _spellings.put(spelling[i]);
        const number = _entries.put(
            Entry(start, cast(uint) spelling.length, hash._value));
        _slots[index] = number + 1;
        if (2 * _entries.length > _slots.length)
            grow;
        return number;
    }

    package(snakebite.frontends) const(char)[] spellingOf(in uint number) const
        @safe @nogc nothrow pure
    {
        const entry = _entries[number];
        return _spellings.items[entry.start .. entry.start + entry.length];
    }

    private void grow() @safe nothrow pure {
        _slots = new uint[2 * _slots.length];
        const mask = _slots.length - 1;
        foreach (number, entry; _entries.items) {
            size_t index = entry.hash & mask;
            while (_slots[index] != 0)
                index = (index + 1) & mask;
            _slots[index] = cast(uint) number + 1;
        }
    }
}
