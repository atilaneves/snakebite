module snakebite.frontends.syntax.lexer;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.lineends:
    hasScriptLine, isAfterUnicodeEnd, lineEndLength;
import snakebite.frontends.syntax.numbers: IdentifierNumber;
import snakebite.frontends.syntax.representation: BasicType;
import snakebite.frontends.syntax.moduletext: ModuleText;
import snakebite.frontends.syntax.textliterals: Finding;
import snakebite.frontends.syntax.token: Token;


// Gives the tokens of a source file, one for each call of `next`, and skips a
// block without its tokens.
package struct Lexer {
    // `const`: the lexer reads the text only.
    private const(char)[] _text;
    private Identifiers* _identifiers;
    private uint _position;
    private string _missing;

    package this(ModuleText source, Identifiers* identifiers)
        @safe @nogc nothrow pure
    {
        _text = source.text;
        _identifiers = identifiers;
        skipScriptLine;
    }

    // What the lexer does not have, when that is why a token is malformed or a
    // block has no end; null when the text is not D.
    package string missing() const @safe @nogc nothrow pure {
        return _missing;
    }

    // `#!` at the start of a file names the program that runs it.
    private void skipScriptLine() @safe @nogc nothrow pure {
        if (!_text.hasScriptLine)
            return;
        while (_text[_position] != '\n' && !isAtEnd)
            ++_position;
    }

    // The byte after the last token, or after the last block that was skipped.
    package uint position() const @safe @nogc nothrow pure {
        return _position;
    }

    package void moveTo(in uint position) @safe @nogc nothrow pure {
        _position = position;
    }

    // Goes to `position` in `source`, which got more text.
    package void moveTo(in ModuleText source, in uint position)
        @safe @nogc nothrow pure
    {
        _text = source.text;
        moveTo(position);
    }

    private char at(in uint distance) const @safe @nogc nothrow pure {
        const index = _position + distance;
        return index < _text.length ? _text[index] : ModuleText.end;
    }

    // Whether the next byte ends an argument, so that no `:` comes next. It
    // costs less than to read the next token.
    package bool isAtEndOfArgument() const @safe @nogc nothrow pure {
        const c = at(0);
        return c == ',' || c == ')';
    }

    package Token next() @safe nothrow pure {
        while (true) {
            const c = _text[_position];
            final switch (classes[c]) with (Class) {
                case space:
                    ++_position;
                    continue;
                case letter:
                    return word;
                case foreign:
                    if (!skipUnicodeLineEnd)
                        return word;
                    continue;
                case digit:
                    return number;
                case end:
                    return Token(Token.Kind.end, _position, _position);
                case quote:
                    return quoted(_position);
                case slash:
                    if (at(1) != '/' && at(1) != '*' && at(1) != '+')
                        return symbol;
                    if (!skipComment)
                        return malformedToken(_position);
                    continue;
                case brace:
                case star:
                case other:
                    return symbol;
            }
        }
    }

    // Moves to the byte after the `}` of the block whose `{` is the byte
    // before `start`. False if the text has no such `}`.
    package bool skipBlock(in uint start) @safe @nogc nothrow pure {
        _position = start;
        // `auto`: each start and each end of a block or comment changes it.
        auto depth = size_t(1);
        while (true) {
            // Most of the bytes mean nothing here, so they have a loop of their
            // own, with no jump for the class.
            skipTo!countsInBlock;
            const c = _text[_position];
            final switch (classes[c]) with (Class) {
                case space:
                case letter:
                case digit:
                case foreign:
                case star:
                case other:
                    continue;
                case end:
                    return false;
                case quote:
                    if (!skipQuoted(prefixBefore(_position)))
                        return false;
                    continue;
                case slash:
                    if (!skipComment)
                        return false;
                    continue;
                case brace:
                    ++_position;
                    depth += c == '{' ? 1 : -1;
                    if (depth == 0)
                        return true;
                    continue;
            }
        }
    }

    // Moves to the first byte that `isStop` says yes to, or stays there.
    // `isStop` says yes to each character that ends the text, and it says the
    // same for all bytes that are not ASCII.
    private void skipTo(alias isStop)() @safe @nogc nothrow pure {
        import std.ascii: isASCII;

        // The loop over a block has no jump and reads no table, so the compiler
        // makes instructions of it that each compare all the bytes of a block.
        enum blockSize = 16;

        // `auto`: it goes over the bytes.
        auto position = size_t(_position);
        while (_text.length - position >= blockSize) {
            const char[blockSize] block =
                _text[position .. position + blockSize];
            ubyte numStops;
            foreach (c; block) {
                static foreach (stop; asciiWhere!isStop)
                    numStops += c == stop;
                static if (isStop(notAscii))
                    numStops += !c.isASCII;
            }
            if (numStops != 0)
                break;
            position += blockSize;
        }
        while (!isStop(_text[position]))
            ++position;
        _position = cast(uint) position;
    }

    // Moves after the U+2028 or the U+2029 at the position, if there is one.
    private bool skipUnicodeLineEnd() @safe @nogc nothrow pure {
        const length = lineEndLength(_text, _position);
        _position += length;
        return length != 0;
    }

    // Moves from the byte after a token that opens a group to the byte after
    // the token that closes it. False if the text has no such token.
    package bool skipGroup() @safe nothrow pure {
        // `auto`: each start and each end of a group changes it.
        auto depth = size_t(1);
        while (depth != 0) {
            const token = next;
            with (Token.Kind) switch (token.kind) {
                case parenOpen, bracketOpen:
                    ++depth;
                    break;
                case parenClose, bracketClose:
                    --depth;
                    break;
                case braceOpen:
                    if (!skipBlock(token.end))
                        return false;
                    break;
                case end, malformed, braceClose:
                    return false;
                default:
            }
        }
        return true;
    }

    // Moves past an attribute of the source, such as `@a!int(1)` or `@(b, 2)`.
    // `next` is the token after its `@`, which was read, and gets the one after
    // the attribute. False if the text of it does not end.
    package bool skipAttribute(ref Token next) @safe nothrow pure {
        if (next.isName) {
            next = this.next;
            if (next == Token.Kind.bang) {
                next = this.next;
                if (next == Token.Kind.parenOpen && !skipGroup)
                    return false;
                next = this.next;
            }
            if (next != Token.Kind.parenOpen)
                return true;
        }
        if (next == Token.Kind.parenOpen && !skipGroup)
            return false;
        next = this.next;
        return true;
    }

    private Token malformedToken(in uint start) const @safe @nogc nothrow pure {
        return Token(Token.Kind.malformed, start, _position);
    }

    private Token word() @safe nothrow pure {
        import std.ascii: isASCII;

        const start = _position;
        Identifiers.Hash hash;
        // `auto`: a byte can change it.
        auto isAscii = true;
        do {
            const c = _text[_position++];
            isAscii = isAscii && isASCII(c);
            hash.put(c);
        } while (_text[_position].isOfWord);
        if (!isAscii)
            return foreignWord(start);

        const spelling = _text[start .. _position];
        // The prefixes of a string literal: raw, hexadecimal, delimited or of
        // tokens, and interpolated.
        const next = _text[_position];
        if (spelling.length == 1 && next == '"' && (spelling[0] == 'r'
                || spelling[0] == 'x' || spelling[0] == 'q'))
            return quoted(start);
        if (spelling == "i" && (next == '"' || next == '`')
                || spelling == "iq" && next == '{') {
            _missing = interpolatedString;
            return malformedToken(start);
        }
        if (spelling == "q" && next == '{') {
            ++_position;
            return skipTokens ? stringToken(start) : malformedToken(start);
        }
        // `__EOF__` ends the text.
        if (spelling == "__EOF__")
            return Token(Token.Kind.end, start, start);
        return Token(
            Token.Kind.identifier,
            start,
            _position,
            _identifiers.numberOf(spelling, hash),
        );
    }

    // As `word`, for the word from `start` up to the position that has a
    // character that is not ASCII. dmd takes U+2028 and U+2029 in a word as
    // characters that a word cannot have, and not as the end of a line.
    private Token foreignWord(in uint start) const
        @safe @nogc nothrow pure
    {
        foreach (position; start .. _position)
            if (lineEndLength(_text, position) != 0)
                return malformedToken(start);
        return Token(Token.Kind.foreignIdentifier, start, _position);
    }

    // Moves from the byte after the `{` of a literal of tokens to the byte
    // after its `}`. False if the text between them is not of tokens.
    private bool skipTokens() @safe nothrow pure {
        // `auto`: each start and each end of a block changes it.
        auto depth = size_t(1);
        while (depth != 0)
            with (Token.Kind) switch (next.kind) {
                case braceOpen:
                    ++depth;
                    break;
                case braceClose:
                    --depth;
                    break;
                case end, malformed:
                    return false;
                // D does not permit each such character.
                case foreignIdentifier:
                    _missing =
                        "an identifier with a character that is not ASCII";
                    return false;
                default:
            }
        return true;
    }

    private enum interpolatedString = "an interpolated string";

    private Token quoted(in uint start) @safe @nogc nothrow pure {
        const kind = _text[_position] == '\''
            ? Token.Kind.character
            : Token.Kind.string_;
        const quote = _position;
        const prefix = quote == start ? ModuleText.end : _text[start];
        if (!skipQuoted(prefix) || !isWellFormed(start, quote))
            return malformedToken(start);
        return kind == Token.Kind.string_
            ? stringToken(start)
            : Token(kind, start, _position);
    }

    // The token of the string literal up to the position. A letter after the
    // last quote gives the size of its characters.
    private Token stringToken(in uint start) @safe @nogc nothrow pure {
        const c = _text[_position];
        if (c == 'c' || c == 'w' || c == 'd')
            ++_position;
        return Token(Token.Kind.string_, start, _position);
    }

    // Whether D permits the characters of the literal up to the position, which
    // starts at the byte `start` and has its first quote at the byte `quote`.
    private bool isWellFormed(in uint start, in uint quote)
        @safe @nogc nothrow pure
    {
        import snakebite.frontends.syntax.textliterals:
            characterOf, takeEscape;

        // `auto`: each step takes a part.
        auto rest = _text[quote + 1 .. _position - 1];
        if (_text[quote] == '`')
            return true;
        if (start != quote)
            return _text[start] != 'x' || areHexadecimalPairs(rest);
        if (_text[quote] == '\'')
            return permits(characterOf(_text[quote .. _position]).finding);
        while (rest.length != 0)
            if (rest[0] != '\\')
                rest = rest[1 .. $];
            else if (!permits(takeEscape(rest).finding))
                return false;
        return true;
    }

    // Whether `finding` permits a literal, whose cause of `missing` is a named
    // character.
    private bool permits(in Finding finding) @safe @nogc nothrow pure {
        if (finding == Finding.missing)
            _missing = "a named character";
        return finding == Finding.valid;
    }

    private static bool areHexadecimalPairs(in char[] digits)
        @safe @nogc nothrow pure
    {
        import std.algorithm.searching: all, count;
        import std.ascii: isWhite;
        import std.utf: byCodeUnit;

        enum numDigitsOfByte = 2;

        const numDigits = digits.byCodeUnit.count!(c => !c.isWhite);
        return numDigits % numDigitsOfByte == 0 && digits.byCodeUnit
            .all!(c => c.isWhite || digitOf(c) < Base.hexadecimal);
    }

    // Moves after the literal that starts with the quote at the position.
    // `prefix` is the letter before it that says how to read the literal, or
    // `ModuleText.end`. False if the literal has no end.
    private bool skipQuoted(in char prefix) @safe @nogc nothrow pure {
        const quote = _text[_position];
        ++_position;
        if (prefix == afterNumber) {
            _missing = "a literal that a number comes directly before";
            return false;
        }
        if (prefix == 'i') {
            _missing = interpolatedString;
            return false;
        }
        if (quote == '"' && prefix == 'q')
            return skipDelimited;

        const hasEscapes = quote != '`' && prefix != 'r';
        while (_text[_position] != quote) {
            if (hasEscapes && _text[_position] == '\\')
                ++_position;
            if (isAtEnd || !skipCharacter)
                return false;
        }
        ++_position;
        return true;
    }

    // Whether a character that ends the text is at the position. No literal
    // and no comment goes past it.
    private bool isAtEnd() const @safe @nogc nothrow pure {
        return classes[_text[_position]] == Class.end;
    }

    // The one letter that makes the word before the quote at `position`, or
    // `ModuleText.end`. It is `afterNumber` when only the tokens before the quote
    // can say if there is one.
    private char prefixBefore(in uint position) const
        @safe @nogc nothrow pure
    {
        if (_text[position] == '\'')
            return ModuleText.end;
        // Not `auto`, which is `const` here: it goes to the start of the word.
        uint start = position;
        while (start != 0 && _text[start - 1].isOfWord
                && !isAfterUnicodeEnd(_text, start))
            --start;
        const length = position - start;
        if (length == 1)
            return _text[start];
        // In `2r"a"` the word is a number and then the letter.
        const isNumber = length != 0 && classes[_text[start]] == Class.digit;
        return isNumber ? afterNumber : ModuleText.end;
    }

    // Is no prefix of a literal.
    private enum char afterNumber = '0';

    // Moves after a `q"..."` literal, from the byte after its first quote.
    private bool skipDelimited() @safe @nogc nothrow pure {
        import std.ascii: isWhite;

        const open = _text[_position];
        if (classes[open] == Class.foreign) {
            _missing = "a delimiter that is not ASCII";
            return false;
        }
        if (classes[open] == Class.letter)
            return skipHeredoc;
        if (isWhite(open))
            return false;

        const close = closerOf(open);
        size_t depth;
        while (true) {
            const c = _text[_position];
            if (isAtEnd || !skipCharacter)
                return false;
            if (c == close && close != open) {
                if (--depth == 0)
                    break;
            } else if (c == open) {
                ++depth;
                if (close == open && depth == 2)
                    break;
            }
        }
        return _text[_position++] == '"';
    }

    // As `skipDelimited`, for a delimiter that is an identifier: the text is
    // the lines after it, up to a line that starts with the same identifier.
    private bool skipHeredoc() @safe @nogc nothrow pure {
        import snakebite.frontends.syntax.token: keywords;
        import std.algorithm.searching: canFind;

        static immutable reserved = keywords;

        const delimiter = lineWord;
        if (delimiter.length == 0 || reserved.canFind(delimiter))
            return false;
        while (true) {
            // Nothing else can be on the line of the first identifier.
            if (!skipEndOfLine)
                return false;
            if (classes[_text[_position]] == Class.letter) {
                const word = lineWord;
                if (word.length == 0)
                    return false;
                if (word == delimiter)
                    return _text[_position++] == '"';
            }
            while (lineEndLength(_text, _position) == 0)
                if (isAtEnd || !skipCharacter)
                    return false;
        }
    }

    // Moves after the word at the position and returns it, or an empty text
    // when D takes it for something else than an identifier.
    private const(char)[] lineWord() return @safe @nogc nothrow pure {
        import std.algorithm.comparison: among;
        import std.algorithm.searching: any;
        import std.ascii: isASCII;
        import std.utf: byCodeUnit;

        const start = _position;
        while (_text[_position].isOfWord
                && lineEndLength(_text, _position) == 0)
            ++_position;
        const word = _text[start .. _position];
        const next = _text[_position];
        const startsLiteral = next.among('"', '`', '{') != 0
            && word.among("r", "x", "q", "i", "iq") != 0;
        if (!startsLiteral && !word.byCodeUnit.any!(c => !c.isASCII))
            return word;
        _missing = "a line of a delimited literal that starts with this word";
        return null;
    }

    // Moves after the end of the line at the position. False if there is none.
    private bool skipEndOfLine() @safe @nogc nothrow pure {
        const length = lineEndLength(_text, _position);
        _position += length;
        return length != 0;
    }

    // The character that ends a literal whose delimiter is `open`.
    private static char closerOf(in char open) @safe @nogc nothrow pure {
        switch (open) {
            case '(': return ')';
            case '[': return ']';
            case '<': return '>';
            case '{': return '}';
            default: return open;
        }
    }

    // Moves to the end of the line. False if a character on the way is one that
    // D does not permit.
    private bool skipLine() @safe @nogc nothrow pure {
        while (true) {
            const c = _text[_position];
            if (c == '\n' || c == '\r' || classes[c] == Class.end)
                return true;
            const isEnd = classes[c] == Class.foreign
                && lineEndLength(_text, _position) != 0;
            if (isEnd)
                return true;
            if (!skipCharacter)
                return false;
        }
    }

    // Moves after the character at the position. False if D does not permit it
    // in a comment or a literal.
    private bool skipCharacter() @safe @nogc nothrow pure {
        import snakebite.frontends.syntax.textliterals: takeSourceCharacter;

        if (classes[_text[_position]] != Class.foreign) {
            ++_position;
            return true;
        }
        // `auto`: it loses the character.
        auto rest = _text[_position .. $];
        const isValid = !takeSourceCharacter(rest).isNull;
        _position = cast(uint) (_text.length - rest.length);
        return isValid;
    }

    // Moves after the comment at the position, or after a `/` that starts
    // none. False if the comment has no end or is not one of D.
    private bool skipComment() @safe @nogc nothrow pure {
        const kind = at(1);
        if (kind == '/') {
            return skipLine;
        }
        if (kind != '*' && kind != '+') {
            ++_position;
            return true;
        }

        // The start and the end of a comment have this many characters.
        enum markLength = 2;

        _position += markLength;
        // `auto`: each start and each end of a block or comment changes it.
        auto depth = size_t(1);
        while (true) {
            // Most of the bytes mean nothing here, so they have a loop of their
            // own.
            skipTo!countsInComment;
            if (isAtEnd)
                return false;
            if (_text[_position] == kind && at(1) == '/') {
                _position += markLength;
                if (--depth == 0)
                    return true;
            } else if (kind == '+' && _text[_position] == '/' && at(1) == '+') {
                _position += markLength;
                ++depth;
            } else if (!skipCharacter)
                return false;
        }
    }

    private Token number() @safe @nogc nothrow pure {
        import core.checkedint: addu, mulu;
        import std.algorithm.comparison: max;

        const start = _position;
        const base = baseHere;
        _position += prefixLengthOf(base);

        ulong value;
        bool isWrong;
        // The `0` that starts an octal literal is a digit of it.
        // `auto`: a digit changes it.
        auto hasDigits = base == Base.octal;
        while (true) {
            const c = _text[_position];
            if (c == '_') {
                ++_position;
                continue;
            }
            const digit = digitOf(c);
            // `9` is a digit after `0b` too, and then a wrong one.
            if (digit >= max(base, Base.decimal)) {
                // A letter of a hexadecimal digit is a wrong digit too, but
                // not the first one after a single digit.
                const isWrongLetter = digit < Base.hexadecimal
                    && _position != start + 1 && !isFloating(base, value);
                if (isWrongLetter && isFloatingAfterLetters(base, value))
                    return floatingLiteral(start, base);
                isWrong = isWrong || isWrongLetter;
                break;
            }
            isWrong = isWrong || digit >= base;
            value = addu(mulu(value, base, isWrong), digit, isWrong);
            hasDigits = true;
            ++_position;
        }
        if (isFloating(base, value))
            return floatingLiteral(start, base);

        bool isUnsigned, isLong;
        while (true) {
            const c = _text[_position];
            if (c == 'u' || c == 'U') {
                isWrong = isWrong || isUnsigned;
                isUnsigned = true;
            } else if (c == 'L') {
                isWrong = isWrong || isLong;
                isLong = true;
            } else {
                isWrong = isWrong || c == 'l';
                break;
            }
            ++_position;
        }
        const isDecimal = base == Base.decimal;
        const type = literalType(value, isDecimal, isUnsigned, isLong);
        // A decimal `L` literal must be a `long`.
        isWrong = isWrong || !hasDigits
            || (base == Base.octal && value >= Base.octal)
            || (isDecimal && isLong && !isUnsigned && value > long.max);
        if (isWrong)
            return malformedToken(start);
        return Token(
            Token.Kind.integer,
            start,
            _position,
            IdentifierNumber.init,
            type,
            value,
        );
    }

    // The base of the integer literal at the position.
    private Base baseHere() const @safe @nogc nothrow pure {
        if (_text[_position] != '0')
            return Base.decimal;
        switch (at(1)) {
            case 'x', 'X': return Base.hexadecimal;
            case 'b', 'B': return Base.binary;
            // D has an octal literal for a value below 8 only.
            case '_': return Base.octal;
            default:
                return classes[at(1)] == Class.digit
                    ? Base.octal
                    : Base.decimal;
        }
    }

    // Whether the digits before the position, whose value is `value`, are the
    // start of a floating literal.
    private bool isFloating(in Base base, in ulong value) const
        @safe @nogc nothrow pure
    {
        const c = _text[_position];
        // dmd takes `00.e5` as a literal, and not as a property of `00`.
        if (c == '.' && base == Base.octal && value == 0)
            return at(1) != '.';
        if (c == '.')
            // `1..2` is a range and `1.max` is a property.
            return base == Base.hexadecimal
                ? digitOf(at(1)) < base
                : base != Base.binary && at(1) != '.'
                    && classes[at(1)] != Class.letter;
        // D takes the exponent only after `0x`.
        if (c == 'p' || c == 'P')
            return true;
        if (c == 'L')
            return at(1) == 'i';
        return c == 'i' || (base != Base.hexadecimal
            && (c == 'e' || c == 'E' || c == 'f' || c == 'F'));
    }

    // Whether the wrong digits from the position on, of which the first is a
    // letter, come before something that makes the literal a floating one. D
    // then reads the literal again from its start, and that ends before the
    // letter: `12abci` is `12` and `abci`. `value` is that of the digits before
    // the position.
    private bool isFloatingAfterLetters(in Base base, in ulong value)
        @safe @nogc nothrow pure
    {
        // `auto`: it moves over the digits.
        auto lexer = this;
        while (true) {
            const c = lexer._text[lexer._position];
            const isFloating = lexer.isFloating(base, value);
            if (isFloating || (c != '_' && digitOf(c) >= Base.hexadecimal))
                return isFloating;
            ++lexer._position;
        }
    }

    // A floating literal. The position is after the digits before its `.` or
    // its exponent, or after the `.` that starts it.
    private Token floatingLiteral(in uint start, in Base base)
        @safe @nogc nothrow pure
    {
        import std.algorithm.comparison: max;

        // For D, only the `0` of `0b1f` is the literal.
        if (base == Base.binary) {
            _position = start + 1;
            return Token(Token.Kind.floating, start, _position);
        }
        const isHexadecimal = base == Base.hexadecimal;
        // `08.5` is no octal literal.
        const digitBase = max(base, Base.decimal);
        if (_text[_position] == '.')
            ++_position;
        skipDigits(digitBase);

        const c = _text[_position];
        const hasExponent = isHexadecimal
            ? c == 'p' || c == 'P'
            : c == 'e' || c == 'E';
        // `auto`: the exponent changes it.
        auto isWrong = isHexadecimal && !hasExponent;
        if (hasExponent) {
            ++_position;
            if (at(0) == '+' || at(0) == '-')
                ++_position;
            isWrong = isWrong || !skipExponent;
        }

        const suffix = _text[_position];
        const isFloat = suffix == 'f' || suffix == 'F';
        const isReal = suffix == 'L';
        if (isFloat || isReal || suffix == 'l')
            ++_position;
        isWrong = isWrong || suffix == 'l' || _text[_position] == 'I';
        if (_text[_position] == 'i') {
            _missing = "an imaginary literal";
            return malformedToken(start);
        }
        if (isWrong)
            return malformedToken(start);
        const type = isFloat
            ? BasicType.float_
            : isReal ? BasicType.real_ : BasicType.double_;
        return Token(
            Token.Kind.floating,
            start,
            _position,
            IdentifierNumber.init,
            type,
        );
    }

    private void skipDigits(in uint base) @safe @nogc nothrow pure {
        while (_text[_position] == '_' || digitOf(_text[_position]) < base)
            ++_position;
    }

    // Moves after the digits of an exponent. False when there is no digit.
    private bool skipExponent() @safe @nogc nothrow pure {
        const start = _position;
        skipDigits(Base.decimal);
        foreach (c; _text[start .. _position])
            if (c != '_')
                return true;
        return false;
    }

    // The token of a character that is no letter and no digit, and of the
    // characters after it that belong to it.
    private Token symbol() @safe @nogc nothrow pure {
        const start = _position;
        const c = _text[_position++];
        with (Token.Kind) {
            Token token(in Token.Kind kind, in uint numMore = 0) {
                _position += numMore;
                return Token(kind, start, _position);
            }
            // An operator, or the same operator with `=` after it.
            Token withAssign(in Token.Kind plain, in Token.Kind assigning) {
                return at(0) == '=' ? token(assigning, 1) : token(plain);
            }

            switch (c) {
                case '{': return token(braceOpen);
                case '}': return token(braceClose);
                case '(': return token(parenOpen);
                case ')': return token(parenClose);
                case '[': return token(bracketOpen);
                case ']': return token(bracketClose);
                case ';': return token(semicolon);
                case ',': return token(comma);
                case ':': return token(colon);
                case '?': return token(question);
                case '$': return token(dollar);
                case '@': return token(at_);
                case '#':
                    _missing = "a special token sequence";
                    return malformedToken(start);
                case '.':
                    if (classes[at(0)] == Class.digit)
                        return floatingLiteral(start, Base.decimal);
                    if (at(0) != '.')
                        return token(dot);
                    return at(1) == '.' ? token(ellipsis, 2) : token(range, 1);
                case '=':
                    return at(0) == '>'
                        ? token(arrow, 1)
                        : withAssign(assign, equal);
                case '!': return withAssign(bang, notEqual);
                case '+':
                    return at(0) == '+'
                        ? token(increment, 1)
                        : withAssign(plus, addAssign);
                case '-':
                    return at(0) == '-'
                        ? token(decrement, 1)
                        : withAssign(minus, subtractAssign);
                case '*': return withAssign(star, multiplyAssign);
                case '/': return withAssign(slash, divideAssign);
                case '%': return withAssign(percent, moduloAssign);
                case '~': return withAssign(tilde, concatenateAssign);
                case '^':
                    if (at(0) != '^')
                        return withAssign(caret, bitXorAssign);
                    ++_position;
                    return withAssign(power, powerAssign);
                case '&':
                    return at(0) == '&'
                        ? token(andAnd, 1)
                        : withAssign(ampersand, bitAndAssign);
                case '|':
                    return at(0) == '|'
                        ? token(orOr, 1)
                        : withAssign(pipe, bitOrAssign);
                case '<':
                    if (at(0) != '<')
                        return withAssign(lessThan, lessOrEqual);
                    ++_position;
                    return withAssign(shiftLeft, shiftLeftAssign);
                case '>':
                    if (at(0) != '>')
                        return withAssign(greaterThan, greaterOrEqual);
                    ++_position;
                    if (at(0) != '>')
                        return withAssign(shiftRight, shiftRightAssign);
                    ++_position;
                    return withAssign(
                        unsignedShiftRight,
                        unsignedShiftRightAssign,
                    );
                default:
                    return malformedToken(start);
            }
        }
    }
}


// What a character is for the lexer. `next`, `skipBlock` and `skipTo` read it
// from the table `classes`, so that one read replaces many compares. The order
// counts: `countsInBlock` and `countsInComment` are each true for a range of
// classes.
private enum Class : ubyte {
    // A character that starts no token but itself, or is of no token.
    other,
    space,
    // A letter or `_`.
    letter,
    digit,
    // A byte of a character that is not ASCII. Such a character can be in a
    // word, and two of them end a line.
    foreign,
    // `*` or `+`, which with a `/` start a comment and end one.
    star,
    end,
    slash,
    quote,
    brace,
}


private immutable Class[256] classes = () {
    import std.ascii: isAlpha, isASCII, isDigit;

    Class[256] result;
    foreach (i, ref class_; result) {
        const c = cast(char) i;
        with (Class) switch (c) {
            case ' ', '\t', '\v', '\f', '\r', '\n': class_ = space; break;
            case '"', '\'', '`': class_ = quote; break;
            case '/': class_ = slash; break;
            case '*', '+': class_ = star; break;
            case '{', '}': class_ = brace; break;
            // The two characters that end the text of a D file.
            case '\0', '\x1A': class_ = end; break;
            case '_': class_ = letter; break;
            default:
                if (isDigit(c))
                    class_ = digit;
                else if (isAlpha(c))
                    class_ = letter;
                else if (!isASCII(c))
                    class_ = foreign;
        }
    }
    return result;
}();


private enum numAscii = 0x80;

// One of the bytes that are not ASCII. `classes` gives all of them one class.
private enum char notAscii = numAscii;


// The ASCII characters that `isWanted` says yes to.
private template asciiWhere(alias isWanted) {
    import std.algorithm.iteration: filter, map;
    import std.array: array;
    import std.range: iota;

    enum asciiWhere = numAscii
        .iota
        .map!(code => cast(char) code)
        .filter!isWanted
        .array;
}


// Whether `c` matters in a block that nothing reads.
private bool countsInBlock(in char c) @safe @nogc nothrow pure {
    return classes[c] > Class.star;
}


// Whether `c` can end a comment, start one, or be wrong in one.
private bool countsInComment(in char c) @safe @nogc nothrow pure {
    const class_ = classes[c];
    return class_ >= Class.foreign && class_ <= Class.slash;
}


private bool isOfWord(in char c) @safe @nogc nothrow pure {
    const class_ = classes[c];
    return class_ == Class.letter || class_ == Class.digit
        || class_ == Class.foreign;
}


// The base of an integer literal.
private enum Base : uint {
    binary = 2,
    octal = 8,
    decimal = 10,
    hexadecimal = 16,
}


// The number of characters that say that a literal has the base `base`.
private uint prefixLengthOf(in Base base) @safe @nogc nothrow pure {
    final switch (base) with (Base) {
        case binary: return "0b".length;
        case octal: return "0".length;
        case decimal: return 0;
        case hexadecimal: return "0x".length;
    }
}


// The value of the hexadecimal digit `c`, or a greater one than a digit has
// for another character.
private uint digitOf(in char c) @safe @nogc nothrow pure {
    if (c >= '0' && c <= '9')
        return c - '0';
    // The bit that makes a letter lower case.
    enum lowerCaseBit = 0x20;
    const lower = c | lowerCaseBit;
    return lower >= 'a' && lower <= 'f' ? lower - 'a' + Base.decimal : uint.max;
}


// The first type of the list for the form of the literal that `value` fits.
private imported!"snakebite.frontends.syntax.representation".BasicType
literalType(
    in ulong value,
    in bool isDecimal,
    in bool isUnsigned,
    in bool isLong,
) @safe @nogc nothrow pure {
    import snakebite.frontends.syntax.representation: BasicType;

    with (BasicType) {
        if (isUnsigned)
            return isLong || value > uint.max ? ulong_ : uint_;
        if (value > long.max)
            return ulong_;
        if (isLong || value > uint.max)
            return long_;
        if (value > int.max)
            return isDecimal ? long_ : uint_;
        return int_;
    }
}
