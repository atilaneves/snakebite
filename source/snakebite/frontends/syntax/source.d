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

    package(snakebite.frontends) string text() const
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
