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
    package(snakebite.frontends) uint placeOfMixed(in uint position) const
        @safe @nogc nothrow pure
    {
        return mixedAt(position)._place;
    }

    // The byte of the file at `position`, or the one of the mixin that is around
    // all of the texts of mixins that have the byte.
    package(snakebite.frontends) uint placeInFile(uint position) const
        @safe @nogc nothrow pure
    {
        while (isMixed(position))
            position = placeOfMixed(position);
        return position;
    }

    // Whether dmd reads the byte `one` before the byte `other`: the text of a
    // mixin is in the place of the mixin.
    package(snakebite.frontends) bool isBefore(in uint one, in uint other) const
        @safe nothrow pure
    {
        import std.algorithm.comparison: cmp;

        return cmp(placesOf(one), placesOf(other)) < 0;
    }

    // The byte of the file at `position`, and then the byte of each text of a
    // mixin that is in the one before it.
    private uint[] placesOf(uint position) const @safe nothrow pure {
        import std.algorithm.mutation: reverse;

        uint[] places = [position];
        while (isMixed(position)) {
            position = placeOfMixed(position);
            places ~= position;
        }
        return places.reverse;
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

    private size_t lineOf(in uint position) const @safe @nogc nothrow pure {
        return placeOf(position).line;
    }

    // The place of the byte at `position` as dmd counts it, counted now. The
    // first line of the text of a mixin has the number of the line that the
    // mixin is in.
    package TextPlace placeOf(in uint position) const
        @safe @nogc nothrow pure
    {
        import snakebite.frontends.syntax.lineends: eachLineStart;

        const first = isMixed(position) ? mixedAt(position)._start : 0;
        const numBefore =
            first == 0 ? 0 : lineOf(placeOfMixed(position)) - 1;
        // `auto`: each start of a line up to the position changes it.
        auto place = TextPlace(numBefore);
        _text[first .. $].eachLineStart!((start) {
            if (first + start <= position) {
                ++place.line;
                place.column = position - first - start + 1;
            }
        });
        return place;
    }

    // Stops the compile with the message that the fused frontend does not have
    // `construct`, which is at `position`. The frontend never goes on without
    // the construct, and never gives a program that has it to dmd.
    package(snakebite) noreturn notImplemented(
        in uint position,
        in char[] construct,
    ) const @safe pure {
        import std.conv: text;

        const name = fileNameAt(position, fileName);
        .notImplemented(construct, text(name, "(", lineOf(position), ")"));
    }

    // Stops the compile with the error `message` in the program, which is at
    // `position`. It is for an error after which dmd does not go on.
    package(snakebite.frontends) noreturn refuse(
        in uint position,
        in char[] message,
    ) const @safe pure {
        import std.conv: text;

        const place = text(fileName, "(", lineOf(position), ")");
        throw new RefusedException(text(place, ": ", message));
    }
}


// The line and the column of a byte of a source file, from 1 on.
package(snakebite.frontends) struct TextPlace {
    package(snakebite.frontends) size_t line;
    package(snakebite.frontends) size_t column;
}


// A compile-time stop of the fused frontend: either a construct that it does
// not implement, or an error after which dmd does not go on.
public class FusedStopException: Exception {
    public this(
        string message,
        string file = __FILE__,
        size_t line = __LINE__,
    ) @safe @nogc nothrow pure scope {
        super(message, file, line);
    }
}


// Thrown when the fused frontend stops at a construct that it does not
// implement (ADR-0022).
public final class NotImplementedException: FusedStopException {
    public this(
        string message,
        string file = __FILE__,
        size_t line = __LINE__,
    ) @safe @nogc nothrow pure scope {
        super(message, file, line);
    }
}


// Thrown when the fused frontend stops at an error after which dmd does not
// go on.
public final class RefusedException: FusedStopException {
    public this(
        string message,
        string file = __FILE__,
        size_t line = __LINE__,
    ) @safe @nogc nothrow pure scope {
        super(message, file, line);
    }
}


// As `Source.notImplemented`, for a construct that is not in the text of a
// source file. `place` is the file or the directory that has it, or null for
// an option of the command line.
package(snakebite) noreturn notImplemented(
    in char[] construct,
    in string place = null,
) @safe pure {
    import std.conv: text;

    throw new NotImplementedException(text(
        place,
        place.length ? ": " : "",
        "fused frontend: not implemented: ",
        construct,
    ));
}


// Whether `fileName` is the one of the module of a package.
package(snakebite.frontends) bool isPackageFile(in string fileName)
    @safe nothrow pure
{
    import std.path: baseName, stripExtension;

    return fileName.baseName.stripExtension == "package";
}
