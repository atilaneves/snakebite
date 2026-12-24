module snakebite.frontends.syntax.lexer;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.source: Source;
import snakebite.frontends.syntax.token: Token;


// Gives the tokens of a source file, one for each call of `next`, and skips a
// block without its tokens.
package struct Lexer {
    // `const`: the lexer reads the text only.
    private const(char)[] _text;
    private Identifiers* _identifiers;
    private uint _position;

    package this(Source source, Identifiers* identifiers)
        @safe @nogc nothrow pure
    {
        _text = source.text;
        _identifiers = identifiers;
        skipScriptLine;
    }

    // `#!` at the start of a file names the program that runs it.
    private void skipScriptLine() @safe @nogc nothrow pure {
        if (_text[0] == '#' && at(1) == '!')
            skipLine;
    }

    // The byte after the last token, or after the last block that was skipped.
    package uint position() const @safe @nogc nothrow pure {
        return _position;
    }

    package void moveTo(in uint position) @safe @nogc nothrow pure {
        _position = position;
    }

    private char at(in uint distance) const @safe @nogc nothrow pure {
        const index = _position + distance;
        return index < _text.length ? _text[index] : Source.end;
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
                case other:
                    return symbol;
            }
        }
    }

    // Moves to the byte after the `}` of the block whose `{` is the byte
    // before `start`. False if the text has no such `}`.
    package bool skipBlock(in uint start) @safe @nogc nothrow pure {
        _position = start;
        size_t depth = 1;
        while (true) {
            // Most of the bytes mean nothing here, so they have a loop of their
            // own, with no jump for the class.
            uint position = _position;
            while (classes[_text[position]] <= lastPlain)
                ++position;
            _position = position;
            const c = _text[position];
            final switch (classes[c]) with (Class) {
                case space:
                case letter:
                case digit:
                case other:
                    continue;
                case end:
                    return false;
                case quote:
                    if (!skipQuoted)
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

    private Token malformedToken(in uint start) const @safe @nogc nothrow pure {
        return Token(Token.Kind.malformed, start, _position);
    }

    private Token word() @safe nothrow pure {
        const start = _position;
        Identifiers.Hash hash;
        bool isAscii = true;
        do {
            const c = _text[_position++];
            isAscii = isAscii && c < 0x80;
            hash.put(c);
        } while (classes[_text[_position]] == Class.letter
            || classes[_text[_position]] == Class.digit);

        const spelling = _text[start .. _position];
        // The prefixes of a string literal: raw, hexadecimal, and delimited or
        // of tokens.
        if (spelling.length == 1 && (_text[_position] == '"'
                && (spelling[0] == 'r' || spelling[0] == 'x'
                    || spelling[0] == 'q')))
            return quoted(start);
        if (spelling.length == 1 && spelling[0] == 'q'
                && _text[_position] == '{') {
            if (!skipBlock(_position + 1))
                return malformedToken(start);
            return Token(Token.Kind.string_, start, _position);
        }
        // `__EOF__` ends the text.
        if (spelling == "__EOF__")
            return Token(Token.Kind.end, start, start);
        if (!isAscii)
            return Token(Token.Kind.foreignIdentifier, start, _position);
        return Token(Token.Kind.identifier, start, _position,
            _identifiers.numberOf(spelling, hash));
    }

    private Token quoted(in uint start) @safe @nogc nothrow pure {
        const kind = _text[_position] == '\''
            ? Token.Kind.character : Token.Kind.string_;
        if (!skipQuoted)
            return malformedToken(start);
        return Token(kind, start, _position);
    }

    // Moves after the literal that starts with the quote at the position. A
    // letter before the quote says how the literal is read. False if the
    // literal has no end.
    private bool skipQuoted() @safe @nogc nothrow pure {
        const quote = _text[_position];
        const prefix = quote == '"' ? prefixBefore(_position) : Source.end;
        ++_position;
        if (prefix == 'q')
            return skipDelimited;

        const hasEscapes = quote != '`' && prefix != 'r';
        while (_text[_position] != quote) {
            if (_position + 1 == _text.length)
                return false;
            if (hasEscapes && _text[_position] == '\\')
                ++_position;
            if (_position + 1 == _text.length)
                return false;
            ++_position;
        }
        ++_position;
        return true;
    }

    // The one letter that makes the word before the quote at `position`, or
    // `Source.end`.
    private char prefixBefore(in uint position) const
        @safe @nogc nothrow pure
    {
        if (position == 0)
            return Source.end;
        if (position == 1)
            return _text[0];
        const before = classes[_text[position - 2]];
        return before == Class.letter || before == Class.digit
            ? Source.end : _text[position - 1];
    }

    // Moves after a `q"..."` literal, from the byte after its first quote.
    private bool skipDelimited() @safe @nogc nothrow pure {
        const open = _text[_position];
        const start = _position;
        if (classes[open] == Class.letter) {
            // The delimiter is an identifier, and ends the text at the start
            // of a line.
            while (classes[_text[_position]] == Class.letter
                    || classes[_text[_position]] == Class.digit)
                ++_position;
            const delimiter = _text[start .. _position];
            while (true) {
                while (_text[_position] != '\n') {
                    if (_position + 1 == _text.length)
                        return false;
                    ++_position;
                }
                ++_position;
                const end = _position + delimiter.length;
                if (end < _text.length && _text[end] == '"'
                        && _text[_position .. end] == delimiter) {
                    _position = cast(uint) end + 1;
                    return true;
                }
            }
        }

        const close = open == '(' ? ')' : open == '[' ? ']'
            : open == '<' ? '>' : open == '{' ? '}' : open;
        size_t depth;
        while (true) {
            const c = _text[_position];
            if (_position + 1 == _text.length)
                return false;
            ++_position;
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

    private void skipLine() @safe @nogc nothrow pure {
        while (_text[_position] != '\n' && classes[_text[_position]] != Class.end)
            ++_position;
    }

    // Moves after the comment at the position, or after a `/` that starts
    // none. False if the comment has no end.
    private bool skipComment() @safe @nogc nothrow pure {
        const kind = at(1);
        if (kind == '/') {
            skipLine;
            return true;
        }
        if (kind != '*' && kind != '+') {
            ++_position;
            return true;
        }

        _position += 2;
        size_t depth = 1;
        while (_position + 1 < _text.length) {
            if (_text[_position] == kind && at(1) == '/') {
                _position += 2;
                if (--depth == 0)
                    return true;
            } else if (kind == '+' && _text[_position] == '/'
                    && at(1) == '+') {
                _position += 2;
                ++depth;
            } else
                ++_position;
        }
        return false;
    }

    private Token number() @safe @nogc nothrow pure {
        import core.checkedint: addu, mulu;

        const start = _position;
        uint base = 10;
        if (_text[_position] == '0') {
            const next = at(1);
            if (next == 'x' || next == 'X')
                base = 16;
            else if (next == 'b' || next == 'B')
                base = 2;
            else if (next == '_' || classes[next] == Class.digit)
                // An octal literal, which D has for a value below 8 only.
                base = 8;
            if (base != 10)
                _position += base == 8 ? 1 : 2;
        }

        ulong value;
        bool isWrong;
        // The `0` that starts an octal literal is a digit of it.
        bool hasDigits = base == 8;
        while (true) {
            const c = _text[_position];
            if (c == '_') {
                ++_position;
                continue;
            }
            const digit = digitOf(c);
            if (digit >= 16 || (digit >= 10 && base != 16))
                break;
            isWrong = isWrong || digit >= base;
            value = addu(mulu(value, base, isWrong), digit, isWrong);
            hasDigits = true;
            ++_position;
        }
        if (isFloating(base))
            return floatingLiteral(start);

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
        const type = literalType(value, base == 10, isUnsigned, isLong);
        // A decimal `L` literal must be a `long`.
        isWrong = isWrong || !hasDigits || (base == 8 && value >= 8)
            || (base == 10 && isLong && !isUnsigned && value > long.max);
        if (isWrong)
            return malformedToken(start);
        return Token(Token.Kind.integer, start, _position, 0, type, value);
    }

    // Whether the digits before the position are the start of a floating
    // literal.
    private bool isFloating(in uint base) const @safe @nogc nothrow pure {
        const c = _text[_position];
        if (c == '.')
            // `1..2` is a range and `1.max` is a property.
            return base != 2 && at(1) != '.'
                && classes[at(1)] != Class.letter;
        if (c == 'p' || c == 'P')
            return base == 16;
        if (c == 'L')
            return at(1) == 'i';
        return c == 'i' || (base != 16
            && (c == 'e' || c == 'E' || c == 'f' || c == 'F'));
    }

    // A floating literal, whose value nothing reads yet.
    private Token floatingLiteral(in uint start) @safe @nogc nothrow pure {
        while (true) {
            const c = _text[_position];
            const isExponent = c == 'e' || c == 'E' || c == 'p' || c == 'P';
            const isPart = c == '.' || classes[c] == Class.letter
                || classes[c] == Class.digit;
            if (!isPart)
                break;
            ++_position;
            if (isExponent && (at(0) == '+' || at(0) == '-'))
                ++_position;
        }
        return Token(Token.Kind.floating, start, _position);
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
                case '#': return token(hash);
                case '.':
                    if (classes[at(0)] == Class.digit)
                        return floatingLiteral(start);
                    if (at(0) != '.')
                        return token(dot);
                    return at(1) == '.' ? token(ellipsis, 2) : token(range, 1);
                case '=':
                    return at(0) == '=' ? token(equal, 1)
                        : at(0) == '>' ? token(arrow, 1)
                        : token(assign);
                case '!': return withAssign(bang, notEqual);
                case '+':
                    return at(0) == '+' ? token(increment, 1)
                        : withAssign(plus, addAssign);
                case '-':
                    return at(0) == '-' ? token(decrement, 1)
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
                    return at(0) == '&' ? token(andAnd, 1)
                        : withAssign(ampersand, bitAndAssign);
                case '|':
                    return at(0) == '|' ? token(orOr, 1)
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
                    return withAssign(unsignedShiftRight,
                        unsignedShiftRightAssign);
                default:
                    return malformedToken(start);
            }
        }
    }
}


// What a character is for the lexer. `next` and `skipBlock` read the table one
// time for each character. The order matters: see `lastPlain`.
private enum Class : ubyte {
    // A character that starts no token but itself, or is of no token.
    other,
    space,
    // A letter, `_`, or a byte of a character that is not ASCII.
    letter,
    digit,
    quote,
    slash,
    brace,
    end,
}


// The last class of a character that does not matter in a block that nothing
// reads.
private enum lastPlain = Class.digit;


private immutable Class[256] classes = () {
    import std.ascii: isAlpha, isDigit;

    Class[256] result;
    foreach (i, ref class_; result) {
        const c = cast(char) i;
        with (Class) switch (c) {
            case ' ', '\t', '\v', '\f', '\r', '\n': class_ = space; break;
            case '"', '\'', '`': class_ = quote; break;
            case '/': class_ = slash; break;
            case '{', '}': class_ = brace; break;
            // The two characters that end the text of a D file.
            case '\0', '\x1A': class_ = end; break;
            case '_': class_ = letter; break;
            default:
                class_ = isDigit(c) ? digit
                    : isAlpha(c) || i >= 0x80 ? letter : other;
        }
    }
    return result;
}();


// The value of the hexadecimal digit `c`, or 16 or more for another character.
private uint digitOf(in char c) @safe @nogc nothrow pure {
    if (c >= '0' && c <= '9')
        return c - '0';
    // The bit that makes a letter lower case.
    const lower = c | 0x20;
    return lower >= 'a' && lower <= 'f' ? lower - 'a' + 10 : 16;
}


// The first type of the list for the form of the literal that `value` fits.
private imported!"snakebite.frontends.syntax.representation".BasicType
literalType(
    in ulong value, in bool isDecimal, in bool isUnsigned, in bool isLong,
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
