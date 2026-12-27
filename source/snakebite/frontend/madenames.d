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
        private string _prefix;
        private Loc _location;
        private uint _line;
        private uint _column;
    }

    private Array!Located _located;
    // What the names have before their number. The texts are in the table of
    // identifiers of dmd.
    private Array!(const(char)[]) _prefixes;

    // Adds a name with the start `prefix` for what is at `location`, which has
    // the line `line` and the column `column`.
    package void addLocated(
        in Loc location,
        string prefix,
        in uint line,
        in uint column,
    ) nothrow {
        _located.insertBack(Located(prefix, location, line, column));
    }

    // Adds `name`, which ends with a number and which dmd keeps.
    package void addNumbered(const(char)[] name) nothrow {
        import std.algorithm.searching: canFind;

        const prefix = withoutNumber(name);
        if (!_prefixes[].canFind(prefix))
            _prefixes.insertBack(prefix);
    }

    private static const(char)[] withoutNumber(return scope const(char)[] name)
        @safe @nogc nothrow pure
    {
        import std.algorithm.mutation: stripRight;
        import std.ascii: isDigit;
        import std.utf: byCodeUnit;

        return name.byCodeUnit.stripRight!isDigit.source;
    }

    // Whether a unit test can get the name `name`. dmd gives no unit test
    // another name.
    package static bool isOfUnitTest(in char[] name) @safe @nogc nothrow pure {
        import std.algorithm.searching: startsWith;

        return name.startsWith("__unittest" ~ lineMark);
    }

    // As `findIn`, for a name that the program looks for. It counts also when
    // nothing has the name now: a declaration that moves can get it. So the
    // locations are those of each declaration whose name can become this one.
    package bool findSearched(in char[] name, ref Array!Loc locations) const
        nothrow
    {
        import std.algorithm.searching: canFind, startsWith;

        const prefix = withoutNumber(name);
        // Most names are neither.
        if (prefix.length == name.length)
            return false;
        if (name.canFind(lineMark))
            foreach (ref const made; _located[])
                if (name.startsWith(made._prefix)
                        && name[made._prefix.length .. $].startsWith(lineMark))
                    locations.insertBack(made._location);
        return _prefixes[].canFind(prefix);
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

        if (!before.endsWith(columnMark))
            return;
        const lineEnd = before[0 .. $ - columnMark.length];
        foreach (ref const name; _located[]) {
            const isSame = lineEnd.endsWith(text(lineMark, name._line))
                && digits.startsWith(text(name._column));
            if (isSame)
                locations.insertBack(name._location);
        }
    }

    // What is before the line and before the column in a name.
    private enum lineMark = "_L";
    private enum columnMark = "_C";

    private static const(char)[] digitsAt(return scope const(char)[] text)
        @safe @nogc nothrow pure
    {
        import std.algorithm.searching: find;
        import std.ascii: isDigit;
        import std.utf: byCodeUnit;

        const rest = text.byCodeUnit.find!(c => !c.isDigit);
        return text[0 .. $ - rest.length];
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
        // A number has at least one digit.
        enum minDigits = 1;
        return isInName && !iota(numDigits).any!(
            numMore => outer.endsWith(
                text(prefix.length + minDigits + numMore),
            ),
        );
    }
}
