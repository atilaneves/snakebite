module snakebite.frontends.syntax.lineends;


private:


// D ends a line at a line feed, at a carriage return, at both of them as one
// end, at U+2028 and at U+2029.


// The number of bytes of the end of a line that starts at the byte `position`
// of `text`, or 0 when none starts there.
package uint lineEndLength(in char[] text, in size_t position)
    @safe @nogc nothrow pure
{
    switch (text[position]) {
        case '\n':
            return "\n".length;
        case '\r':
            const isTwo = position + 1 < text.length
                && text[position + 1] == '\n';
            return isTwo ? "\r\n".length : "\r".length;
        case lineSeparator[0]:
            return isUnicodeEnd(text[position .. $])
                ? lineSeparator.length
                : 0;
        default:
            return 0;
    }
}


private enum lineSeparator = "\u2028";
private enum paragraphSeparator = "\u2029";


private bool isUnicodeEnd(in char[] text) @safe @nogc nothrow pure {
    if (text.length < lineSeparator.length)
        return false;
    const start = text[0 .. lineSeparator.length];
    return start == lineSeparator || start == paragraphSeparator;
}


// Whether the byte before `position` is the last one of U+2028 or U+2029.
package bool isAfterUnicodeEnd(in char[] text, in size_t position)
    @safe @nogc nothrow pure
{
    return position >= lineSeparator.length
        && isUnicodeEnd(text[position - lineSeparator.length .. $]);
}


// Whether the first line of `text` names the program that runs it. Only a line
// feed ends that line.
package bool hasScriptLine(in char[] text) @safe @nogc nothrow pure {
    enum mark = "#!";

    return text.length >= mark.length && text[0 .. mark.length] == mark;
}


// Calls `take` with the byte that each line of `text` starts at.
package void eachLineStart(alias take)(in char[] text) {
    import std.algorithm.searching: canFind, find;
    import std.string: representation;

    // Phobos uses the fast search of the C library only for a number, and not
    // for a `char`.
    enum ubyte carriageReturn = '\r';
    enum ubyte lineFeed = '\n';

    // Most texts have line feeds only, and a search for those is fast.
    const bytes = text.representation;
    const hasOther = bytes.canFind(carriageReturn) || text.hasUnicodeEnd;
    for (size_t start = 0; start != text.length;) {
        take(start);
        const isScriptLine = start == 0 && text.hasScriptLine;
        if (!hasOther || isScriptLine) {
            const rest = bytes[start .. $].find(lineFeed);
            start = text.length - rest.length;
            if (rest.length != 0)
                ++start;
        } else
            start = nextLineStart(text, start);
    }
}


// Whether U+2028 or U+2029 is in `text`. Many texts have another character that
// starts with the same byte.
private bool hasUnicodeEnd(in char[] text) @safe @nogc nothrow pure {
    import std.algorithm.searching: find;
    import std.string: representation;

    // Phobos uses the fast search of the C library only for a number, and not
    // for a `char`.
    enum ubyte firstByte = lineSeparator[0];

    // `auto`: the loop goes over the characters that start with that byte.
    auto rest = text.representation.find(firstByte);
    while (rest.length != 0) {
        if (isUnicodeEnd(text[$ - rest.length .. $]))
            return true;
        rest = rest[1 .. $].find(firstByte);
    }
    return false;
}


// Where the line after the one that starts at the byte `start` of `text`
// starts, or the length of `text` when there is none.
private size_t nextLineStart(in char[] text, in size_t start)
    @safe @nogc nothrow pure
{
    foreach (position; start .. text.length) {
        const length = text.lineEndLength(position);
        if (length != 0)
            return position + length;
    }
    return text.length;
}
