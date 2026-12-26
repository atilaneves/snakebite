module snakebite.frontends.syntax.textliterals;


private:


import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.lineends: lineEndLength;
import snakebite.frontends.syntax.representation: BasicType;
import std.typecons: nullable, Nullable;


// What reading a literal found besides its value.
package enum Finding : ubyte {
    valid,
    // It is not D.
    invalid,
    // This frontend does not read such a literal.
    missing,
}


package struct Character {
    package Finding finding;
    package BasicType type;
    package dchar value;
}


// The value of the character literal `literal`, with its quotation marks.
package Character characterOf(in char[] literal) @safe @nogc nothrow pure {
    enum markLength = 1;

    // `auto`: reading the character makes it shorter.
    auto rest = literal[markLength .. $ - markLength];
    if (rest.length == 0 || lineEndLength(rest, /*position*/ 0) != 0)
        return Character(Finding.invalid);
    if (rest[0] == '\\') {
        const isWide = rest.length > 1 && rest[1] == 'u';
        const isWidest = rest.length > 1 && rest[1] == 'U';
        const escape = takeEscape(rest);
        const isAlone = rest.length == 0;
        const narrowType = isWide ? BasicType.wchar_ : BasicType.char_;
        const type = isWidest ? BasicType.dchar_ : narrowType;
        return escape.finding == Finding.valid && !isAlone
            ? Character(Finding.invalid)
            : Character(escape.finding, type, escape.value);
    }
    const c = takeSourceCharacter(rest);
    if (c.isNull || rest.length != 0)
        return Character(Finding.invalid);
    // As dmd, which takes a character from here on as a `dchar`.
    enum dchar firstWidest = 0xFFFE;
    const narrowType = c.get.isAsciiCode ? BasicType.char_ : BasicType.wchar_;
    const type = c.get < firstWidest ? narrowType : BasicType.dchar_;
    return Character(Finding.valid, type, c.get);
}


// The text of a string literal is in UTF-8.
package struct StringLiteral {
    package Finding finding;
    // The type of its characters that a letter after the literal names, or
    // `void`.
    package BasicType postfix;
}


// Adds the text of the string literal `literal`, with its quotation marks and
// the letters around them, to `text`.
package StringLiteral readString(in char[] literal, ref Column!char text)
    @safe pure
{
    import std.algorithm.comparison: among;

    enum markLength = 1;

    const isRaw = literal[0] == 'r';
    const isTokens = literal[0] == 'q' && literal[1] == '{';
    if (literal[0] == 'x' || (literal[0] == 'q' && !isTokens))
        return StringLiteral(Finding.missing);
    const start = isRaw || isTokens ? markLength + 1 : markLength;
    const hasPostfix = literal[$ - 1].among('c', 'w', 'd') != 0;
    const end = literal.length - markLength - hasPostfix;
    const hasEscapes = literal[0] == '"';
    const postfix = hasPostfix ? postfixOf(literal[$ - 1]) : BasicType.void_;

    // `auto`: each character makes it shorter.
    auto rest = literal[start .. end];
    while (rest.length != 0) {
        const c = rest[0];
        if (c == '\r' && !isTokens) {
            // Each end of a line is one character of the text, but the text of
            // `q{...}` is that of the source.
            rest = rest[lineEndLength(rest, /*position*/ 0) .. $];
            text.put('\n');
        } else if (hasEscapes && c == '\\') {
            const escape = takeEscape(rest);
            if (escape.finding != Finding.valid)
                return StringLiteral(escape.finding);
            if (escape.isByte)
                text.put(cast(char) escape.value);
            else
                put(text, escape.value);
        } else if (c.isAsciiCode) {
            text.put(c);
            rest = rest[1 .. $];
        } else {
            // Only a literal with escapes has U+2028 as a line feed.
            const isEnd = hasEscapes
                && lineEndLength(rest, /*position*/ 0) != 0;
            const wide = takeSourceCharacter(rest);
            if (wide.isNull)
                return StringLiteral(Finding.invalid);
            const character = isEnd ? '\n' : wide.get;
            put(text, character);
        }
    }
    return StringLiteral(Finding.valid, postfix);
}


private BasicType postfixOf(in char letter) @safe @nogc nothrow pure {
    switch (letter) {
        case 'w': return BasicType.wchar_;
        case 'd': return BasicType.dchar_;
        default: return BasicType.char_;
    }
}


private bool isAsciiCode(in dchar c) @safe @nogc nothrow pure {
    import std.ascii: isASCII;

    return isASCII(c);
}


// Whether `text` is in UTF-8.
package(snakebite.frontends) bool isUtf8(const(char)[] text)
    @safe @nogc nothrow pure
{
    while (text.length != 0)
        if (takeCharacter(text).isNull)
            return false;
    return true;
}


private void put(ref Column!char text, in dchar c) @safe pure {
    import std.utf: encode;

    enum maxCodeUnits = 4;

    char[maxCodeUnits] units;
    foreach (unit; units[0 .. encode(units, c)])
        text.put(unit);
}


// Takes the first character of `rest`, or gives null when it is not UTF-8.
private Nullable!dchar takeCharacter(ref const(char)[] rest)
    @safe @nogc nothrow pure
{
    import std.typecons: Yes;
    import std.utf: decodeFront, replacementDchar;

    const before = rest;
    size_t numUnits;
    const c = decodeFront!(Yes.useReplacementDchar)(rest, numUnits);
    // A text can have the replacement character itself.
    const isReplaced = c == replacementDchar
        && before[0 .. numUnits] != "\uFFFD";
    return isReplaced ? Nullable!dchar.init : Nullable!dchar(c);
}


// As `takeCharacter`, for a character that the source has as it is. It gives
// null also for one that D does not permit there: one that changes the
// direction of the text can hide what the source does.
package Nullable!dchar takeSourceCharacter(ref const(char)[] rest)
    @safe @nogc nothrow pure
{
    const result = takeCharacter(rest);
    return !result.isNull && changesDirection(result.get)
        ? Nullable!dchar.init
        : result;
}


private bool changesDirection(in dchar c) @safe @nogc nothrow pure {
    switch (c) {
        case '\u061C', '\u200E', '\u200F':
        case '\u202A': .. case '\u202E':
        case '\u2066': .. case '\u2069':
            return true;
        default:
            return false;
    }
}


package struct Escape {
    package Finding finding;
    package dchar value;
    // Whether it gives one byte of a text, and not a character.
    package bool isByte;
}


// Takes the escape sequence that `rest` starts with.
package Escape takeEscape(ref const(char)[] rest) @safe @nogc nothrow pure {
    import std.algorithm.searching: countUntil;
    import std.ascii: isOctalDigit;
    import std.utf: byCodeUnit, isValidDchar;

    // The characters and the byte that each of them means.
    enum letters = `'"?\abfnrtv`;
    enum values = "'\"?\\\a\b\f\n\r\t\v";
    enum numByteDigits = 2;
    enum numWideDigits = 4;
    enum numWidestDigits = 8;
    enum maxOctalDigits = 3;
    enum hexBase = 16;
    enum octalBase = 8;

    enum markLength = 1;
    if (rest.length == markLength)
        return Escape(Finding.invalid);
    const letter = rest[markLength];
    const digits = rest[markLength .. $];
    const known = letters.byCodeUnit.countUntil(letter);
    if (known != -1) {
        rest = digits[1 .. $];
        return Escape(Finding.valid, values[known], /*isByte*/ true);
    }
    if (letter.isOctalDigit) {
        const numDigits = numDigitsOf(digits, octalBase, maxOctalDigits);
        const value = numberOf(digits[0 .. numDigits], octalBase);
        rest = digits[numDigits .. $];
        return value > char.max
            ? Escape(Finding.invalid)
            : Escape(Finding.valid, value, /*isByte*/ true);
    }
    if (letter == '&')
        return Escape(Finding.missing);

    size_t numDigits;
    switch (letter) {
        case 'x': numDigits = numByteDigits; break;
        case 'u': numDigits = numWideDigits; break;
        case 'U': numDigits = numWidestDigits; break;
        default: return Escape(Finding.invalid);
    }
    const hexDigits = digits[1 .. $];
    if (numDigitsOf(hexDigits, hexBase, numDigits) != numDigits)
        return Escape(Finding.invalid);
    const value = numberOf(hexDigits[0 .. numDigits], hexBase);
    rest = hexDigits[numDigits .. $];
    const isByte = letter == 'x';
    return isByte || isValidDchar(value)
        ? Escape(Finding.valid, value, isByte)
        : Escape(Finding.invalid);
}


// How many digits of `base` the text `digits` starts with, up to `maxDigits`.
private size_t numDigitsOf(
    in char[] digits,
    in uint base,
    in size_t maxDigits,
) @safe @nogc nothrow pure {
    size_t numDigits;
    while (numDigits < maxDigits && numDigits < digits.length
            && digits[numDigits].valueOf < base)
        ++numDigits;
    return numDigits;
}


private dchar numberOf(in char[] digits, in uint base)
    @safe @nogc nothrow pure
{
    uint number;
    foreach (digit; digits)
        number = number * base + digit.valueOf;
    return number;
}


// The value of `digit`, which is more than each base when it is no digit.
private uint valueOf(in char digit) @safe @nogc nothrow pure {
    import std.ascii: isDigit, isHexDigit, toLower;

    if (digit.isDigit)
        return digit - '0';
    enum firstLetterValue = 10;
    return digit.isHexDigit
        ? digit.toLower - 'a' + firstLetterValue
        : uint.max;
}
