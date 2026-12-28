// The names that dmd makes from a position.
module snakebite.frontend.madenames;


private:


// The name of a unit test, a function literal or a static constructor ends with
// the line and the column of the declaration: `__unittest_L3_C12`.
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

    // Whether `text` can have the name of a mixin of a template that has no
    // name in the source: `__mixin5`. dmd makes it from how many names the
    // scope of the mixin has, and a unit test is one of them. Another name can
    // look the same: the worst is a check that is not needed.
    package static bool hasMixin(in char[] text) @safe @nogc nothrow pure {
        import std.algorithm.searching: find, startsWith;
        import std.ascii: isDigit;
        import std.utf: byCodeUnit;

        enum mark = "__mixin";
        // `auto`: the loop goes to the next one.
        auto rest = text.byCodeUnit;
        while (true) {
            rest = rest.find(mark.byCodeUnit);
            if (rest.length <= mark.length)
                return false;
            rest = rest[mark.length .. $];
            if (rest.startsWith!isDigit)
                return true;
        }
    }

    // As `findIn`, for a name that the program looks for. It counts also when
    // nothing has the name now: a declaration that moves can get it. So the
    // locations are those of each declaration whose name can become this one.
    package void findSearched(in char[] name, ref Array!Loc locations) const
        nothrow
    {
        import std.algorithm.searching: canFind, startsWith;

        // Most names are not one.
        if (!name.canFind(lineMark))
            return;
        foreach (ref const made; _located[])
            if (name.startsWith(made._prefix)
                    && name[made._prefix.length .. $].startsWith(lineMark))
                locations.insertBack(made._location);
    }

    // Finds the names in `text` and adds the locations that they are made from
    // to `locations`. Another name can look the same: the worst is a check that
    // is not needed.
    package void findIn(in char[] text, ref Array!Loc locations) const nothrow {
        import std.ascii: isDigit;

        foreach (index, c; text) {
            const isStart = c.isDigit
                && (index == 0 || !text[index - 1].isDigit);
            if (isStart)
                findLocated(
                    text[0 .. index],
                    digitsAt(text[index .. $]),
                    locations,
                );
        }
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
}
