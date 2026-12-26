module snakebite.frontends.syntax.source;


private:


// The text of one source file. The lexer needs an end that it can read, so the
// text has the character `end` after its last one.
package(snakebite) struct Source {
    package(snakebite.frontends) enum char end = '\0';

    package(snakebite) string fileName;
    private string _text;

    // `text` ends with the character `end`.
    package(snakebite) this(string fileName, string text)
        @safe @nogc nothrow pure
    in (text.length != 0 && text[$ - 1] == end)
    {
        this.fileName = fileName;
        _text = text;
    }

    package(snakebite) string text() const
        @safe @nogc nothrow pure
    {
        return _text;
    }

    // The line of the byte at `position`, counted now: only a message and an
    // instruction that can fail need one.
    package size_t lineOf(in uint position) const @safe @nogc nothrow pure {
        import std.algorithm.searching: count;
        import std.utf: byCodeUnit;

        return 1 + _text[0 .. position].byCodeUnit.count('\n');
    }

    // Ends the process with the message that the fused frontend does not have
    // `construct`, which is at `position`. The frontend never goes on without
    // the construct, and never gives a program that has it to dmd.
    package(snakebite) noreturn notImplemented(
        in uint position,
        in char[] construct,
    ) const @safe {
        import std.conv: text;

        .notImplemented(construct, text(fileName, "(", lineOf(position), ")"));
    }
}


// The source in the file `fileName`. Ends the process when the frontend does
// not have what the file needs.
package(snakebite) Source sourceOf(in string fileName) {
    const file = SourceFile.read(fileName);
    if (file.missing.length)
        notImplemented(file.missing, fileName);
    return file.source;
}


// What is in a source file, or why the frontend cannot read it.
package(snakebite) struct SourceFile {
    package(snakebite) Source source;
    // What the frontend does not have, when there is no source; else null.
    package(snakebite) string missing;

    package(snakebite) static SourceFile read(in string fileName) {
        import std.exception: assumeUnique;
        import std.stdio: File;

        // `auto`: a read changes it.
        auto file = File(fileName, "rb");
        // An index of the representation has 32 bits.
        if (file.size >= uint.max)
            return SourceFile(Source.init, "a source file of 4 GiB");
        // `auto`: it gets the bytes of the file.
        auto text = new char[cast(size_t) file.size + 1];
        const read = file.rawRead(text[0 .. $ - 1]);
        text[read.length .. $] = Source.end;
        return decoded(fileName, text.assumeUnique);
    }

    // As if the file `fileName` had the text `text`.
    package(snakebite) static SourceFile of(
        in string fileName,
        in char[] text,
    ) {
        return decoded(fileName, text.idup ~ Source.end);
    }

    // `text` ends with `Source.end`. It is decoded as dmd does it
    // (`processSource` in `dmd.dmodule`). dmd finds UTF-16 and UTF-32 by
    // their byte order mark, or by a zero in the first two bytes.
    private static SourceFile decoded(in string fileName, in string text) {
        import std.algorithm.comparison: among;
        import std.algorithm.searching: canFind, skipOver;
        import std.string: representation;

        static immutable ubyte[] utf8Mark = [0xEF, 0xBB, 0xBF];
        static immutable ubyte[] littleEndianMark = [0xFF, 0xFE];
        static immutable ubyte[] bigEndianMark = [0xFE, 0xFF];

        const content = text[0 .. $ - 1].representation;
        if (content.length >= littleEndianMark.length) {
            const start = content[0 .. littleEndianMark.length];
            if (start.among(littleEndianMark, bigEndianMark)
                    || start.canFind(ubyte(0)))
                return SourceFile(
                    Source.init,
                    "a source file in UTF-16 or UTF-32",
                );
        }
        auto bytes = text.representation; // `auto`: `skipOver` changes it
        bytes.skipOver(utf8Mark);
        return SourceFile(Source(fileName, cast(string) bytes));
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
