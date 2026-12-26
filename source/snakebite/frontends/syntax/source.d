module snakebite.frontends.syntax.source;


private:


// The text of one source file. The lexer needs an end that it can read, so the
// text has the character `end` after its last one. The text of each string
// mixin comes after the text of the file, with such an end too: so one number
// says where a byte is, whichever text has it.
package(snakebite) struct Source {
    package(snakebite.frontends) enum char end = '\0';

    package(snakebite) string fileName;
    private string _text;
    // The length of the text of the file, with its end.
    private uint _fileLength;
    private Mixed[] _mixed;

    // The text of a mixin.
    private static struct Mixed {
        // Its first byte.
        private uint _start;
        // Where the mixin is.
        private uint _place;
    }

    // `text` ends with the character `end`.
    package(snakebite) this(string fileName, string text)
        @safe @nogc nothrow pure
    in (text.length != 0 && text[$ - 1] == end)
    {
        this.fileName = fileName;
        _text = text;
        _fileLength = cast(uint) text.length;
    }

    // Adds the text of the mixin at the byte `place`. Returns its first byte.
    package uint addMixed(in char[] text, in uint place) @safe nothrow pure {
        const start = cast(uint) _text.length;
        _mixed ~= Mixed(start, place);
        _text ~= text;
        _text ~= end;
        return start;
    }

    // Whether the byte at `position` is in the text of a mixin.
    package(snakebite.frontends) bool isMixed(in uint position) const
        @safe @nogc nothrow pure
    {
        return position >= _fileLength;
    }

    private Mixed mixedAt(in uint position) const @safe @nogc nothrow pure
    in (isMixed(position))
    {
        import std.algorithm.iteration: map;
        import std.range: assumeSorted;

        // `auto`: such a range has no length when it is `const`.
        auto before = _mixed
            .map!(mixed => mixed._start)
            .assumeSorted
            .lowerBound(position + 1);
        return _mixed[before.length - 1];
    }

    // The byte of the mixin whose text has the byte at `position`.
    package uint placeOfMixed(in uint position) const
        @safe @nogc nothrow pure
    {
        return mixedAt(position)._place;
    }

    package bool areInOneText(in uint one, in uint other) const
        @safe @nogc nothrow pure
    {
        if (!isMixed(one) || !isMixed(other))
            return isMixed(one) == isMixed(other);
        return mixedAt(one) == mixedAt(other);
    }

    // The name of the file that has the byte at `position`, when the program
    // sees the name of the file of the module as `ofModule`. D gives the text
    // of a mixin a name of its own.
    package(snakebite.frontends) string fileNameAt(
        in uint position,
        in string ofModule,
    ) const @safe pure {
        import std.conv: text;

        if (!isMixed(position))
            return ofModule;
        const place = placeOfMixed(position);
        return text(fileNameAt(place, ofModule), "-mixin-", lineOf(place));
    }

    package(snakebite.frontends) string text() const
        @safe @nogc nothrow pure
    {
        return _text;
    }

    // The line of the byte at `position`, counted now: only a message and an
    // instruction that can fail need one. The first line of the text of a mixin
    // has the number of the line that the mixin is in.
    package(snakebite.frontends) size_t lineOf(in uint position) const
        @safe @nogc nothrow pure
    {
        import std.algorithm.searching: count;
        import std.utf: byCodeUnit;

        const start = isMixed(position) ? mixedAt(position)._start : 0;
        const first = start == 0 ? 1 : lineOf(placeOfMixed(position));
        return first + _text[start .. position].byCodeUnit.count('\n');
    }

    // Ends the process with the message that the fused frontend does not have
    // `construct`, which is at `position`. The frontend never goes on without
    // the construct, and never gives a program that has it to dmd.
    package(snakebite) noreturn notImplemented(
        in uint position,
        in char[] construct,
    ) const @safe {
        import std.conv: text;

        const name = fileNameAt(position, fileName);
        .notImplemented(construct, text(name, "(", lineOf(position), ")"));
    }

    // Ends the process with the error `message` in the program, which is at
    // `position`. It is for an error after which dmd does not go on.
    package(snakebite.frontends) noreturn refuse(
        in uint position,
        in char[] message,
    ) const @safe {
        import std.conv: text;

        const place = text(fileName, "(", lineOf(position), ")");
        endWith(text("snakebite: ", place, ": ", message));
    }
}


// As `Source.notImplemented`, for a construct that is not in the text of a
// source file. `place` is the file or the directory that has it, or null for
// an option of the command line.
package(snakebite) noreturn notImplemented(
    in char[] construct,
    in string place = null,
) @safe {
    import std.conv: text;

    endWith(text(
        place,
        place.length ? ": " : "",
        "fused frontend: not implemented: ",
        construct,
    ));
}


// Prints `message` and ends the process with a failure. `@trusted`: `stderr`
// is a global variable that other threads can use, and `_Exit` is a C function
// that takes only a number. No other thread runs while a frontend does.
private noreturn endWith(in string message) @trusted {
    import core.stdc.stdlib: _Exit, EXIT_FAILURE;
    import std.stdio: stderr;

    stderr.writeln(message);
    stderr.flush;
    _Exit(EXIT_FAILURE);
}
