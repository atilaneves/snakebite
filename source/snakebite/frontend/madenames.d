// The names that dmd makes from a position or from a number.
module snakebite.frontend.madenames;


private:


// dmd has two kinds of such names. The one of a unit test, a function literal
// or a static constructor ends with the line and the column of the
// declaration: `__unittest_L3_C12`. The one of a class with no name, or of a
// variable that dmd adds, ends with the number of a counter for all files:
// `__anonclass7`.
//
// It has no GC arrays: dmd calls it from its analysis (ADR-0015).
package struct MadeNames {
    import dmd.location: Loc;
    import std.container.array: Array;

    @disable this(this);

    private static struct Located {
        private Loc _location;
        private uint _line;
        private uint _column;
    }

    private Array!Located _located;
    // What the names have before their number. The texts are in the table of
    // identifiers of dmd.
    private Array!(const(char)[]) _prefixes;

    // Adds a name for what is at `location`, which has the line `line` and the
    // column `column`.
    package void addLocated(
        in Loc location,
        in uint line,
        in uint column,
    ) nothrow {
        _located.insertBack(Located(location, line, column));
    }

    // Adds `name`, which ends with a number and which dmd keeps.
    package void addNumbered(const(char)[] name) nothrow {
        import std.algorithm.searching: canFind;
        import std.ascii: isDigit;

        // `auto` would be `const`: the loop makes it shorter.
        const(char)[] prefix = name;
        while (prefix.length && prefix[$ - 1].isDigit)
            prefix = prefix[0 .. $ - 1];
        if (!_prefixes[].canFind(prefix))
            _prefixes.insertBack(prefix);
    }

    // Finds the names in `text`. Adds the locations that they are made from to
    // `locations`, and returns whether one of them has a number. Another name
    // can look the same: the worst is a check that is not needed.
    package bool findIn(in char[] text, ref Array!Loc locations) const nothrow {
        import std.algorithm.searching: any, endsWith;
        import std.ascii: isDigit;

        bool hasNumbered;
        foreach (index, c; text) {
            const isStart = c.isDigit
                && (index == 0 || !text[index - 1].isDigit);
            if (!isStart)
                continue;
            const before = text[0 .. index];
            findLocated(before, digitsAt(text[index .. $]), locations);
            hasNumbered = hasNumbered || _prefixes[].any!(
                prefix => before.endsWith(prefix)
                    && !startsInstance(before, prefix, text[index .. $]),
            );
        }
        return hasNumbered;
    }

    // Adds the locations whose line ends `before` and whose column starts
    // `digits`. In a mangled name the length of the next part can follow the
    // column.
    private void findLocated(
        in char[] before,
        in char[] digits,
        ref Array!Loc locations,
    ) const nothrow {
        import std.algorithm.searching: endsWith, startsWith;
        import std.conv: text;

        enum columnMark = "_C";
        if (!before.endsWith(columnMark))
            return;
        const lineEnd = before[0 .. $ - columnMark.length];
        foreach (ref const name; _located[]) {
            const isSame = lineEnd.endsWith(text("_L", name._line))
                && digits.startsWith(text(name._column));
            if (isSame)
                locations.insertBack(name._location);
        }
    }

    private static const(char)[] digitsAt(return scope const(char)[] text)
        @safe @nogc nothrow pure
    {
        import std.ascii: isDigit;

        size_t length;
        while (length != text.length && text[length].isDigit)
            ++length;
        return text[0 .. length];
    }

    // Whether `prefix`, the end of `before`, starts the mangled name of a
    // template instance, and not a name that dmd made: the two starts are the
    // same text. The mangled name of a name has the length of the name before
    // it.
    private static bool startsInstance(
        in char[] before,
        in char[] prefix,
        in char[] rest,
    ) nothrow {
        import std.algorithm.searching: any, endsWith;
        import std.ascii: isAlphaNum;
        import std.conv: text;
        import std.range: iota;

        if (prefix != "__T")
            return false;
        const outer = before[0 .. $ - prefix.length];
        const isInName = outer.length
            && (outer[$ - 1].isAlphaNum || outer[$ - 1] == '_');
        const numDigits = digitsAt(rest).length;
        return isInName && !iota(1, numDigits + 1).any!(
            length => outer.endsWith(text(prefix.length + length)),
        );
    }
}
