module snakebite.frontends.syntax.imports;


private:


// The part of a source file that decides, at module level, which modules dmd
// loads and in which order it analyses them. An import declaration is only one
// part of that: a declaration that uses a name of an imported module makes dmd
// analyse what has that name first, and a condition decides if there is an
// import at all.
package(snakebite) struct ImportText {
    package(snakebite) alias Digest = imported!"std.digest".DigestType!(
        imported!"std.digest.sha".SHA256);

    // The text of the file.
    private string _source;
    // The tokens outside the function bodies, and the import declarations in
    // the function bodies, in the order of the text and with a space after
    // each token.
    private string _text;
    // The function bodies, in the order of the text. A body can decide too,
    // for example when dmd runs the function to know a condition, but only
    // dmd knows which bodies it read.
    private const(FunctionBody)[] _bodies;
    // How much of the text decides, besides some of the function bodies.
    package(snakebite) enum Extent : uint {
        // The tokens outside the function bodies.
        declarations,
        // These tokens, with the line and the column of each one.
        positions,
        // Each byte.
        everything,
    }

    // A function body that decides.
    package(snakebite) static struct DecidingBody {
        // Its index in the order of the text.
        private uint _number;
        // Whether its position decides too: 0 or 1, so that the struct has no
        // padding.
        private uint _hasPosition;
    }

    // Whether the byte `offset` of the source is in a function body.
    package(snakebite) bool isInBody(in uint offset) const
        @safe @nogc nothrow pure
    {
        import std.algorithm.searching: any;

        return _bodies.any!(body_ => body_.has(offset));
    }

    // The function bodies that have one of the offsets `statements` or
    // `located`. The position of what is at one of the second ones decides.
    package(snakebite) DecidingBody[] decidingBodies(
        in uint[] statements,
        in uint[] located,
    ) const @safe nothrow pure {
        import std.algorithm.searching: any;

        DecidingBody[] result;
        foreach (number, body_; _bodies) {
            const isLocated = located.any!(offset => body_.has(offset));
            if (isLocated || statements.any!(offset => body_.has(offset)))
                result ~= DecidingBody(cast(uint) number, isLocated);
        }
        return result;
    }

    // The digest of `extent` and of the function bodies `bodies`, which are in
    // the order of the text.
    package(snakebite) Digest digestOf(
        in Extent extent,
        in DecidingBody[] bodies,
    ) const @safe nothrow pure {
        import std.digest.sha: SHA256, sha256Of;
        import std.string: representation;

        final switch (extent) with (Extent) {
            case declarations:
                break;
            case positions:
                return digestOfPositions(bodies);
            case everything:
                return sha256Of(_source.representation);
        }
        SHA256 digest;
        digest.put(_text.representation);
        putBodies(digest, bodies);
        return digest.finish;
    }

    private void putBodies(Digester)(
        ref Digester digest,
        in DecidingBody[] bodies,
    ) const {
        import std.string: representation;

        foreach (deciding; bodies) {
            // An edit outside the bodies can remove one, but it changes the
            // text too.
            if (deciding._number >= _bodies.length)
                break;
            const body_ = _bodies[deciding._number];
            if (deciding._hasPosition) {
                const position = Position.init.movedTo(_source, body_._start);
                digest.put(position.spelling.representation);
            }
            digest.put(_source[body_._start .. body_._end].representation);
        }
    }

    // The digest of the source outside the function bodies, of the space that
    // each body takes, and of the bodies `bodies`.
    private Digest digestOfPositions(in DecidingBody[] bodies) const
        @safe nothrow pure
    {
        import std.digest.sha: SHA256;
        import std.string: representation;

        SHA256 digest;
        // The import declarations in the bodies are only here.
        digest.put(_text.representation);
        Position position;
        foreach (body_; _bodies) {
            const start = position._offset;
            digest.put(_source[start .. body_._start].representation);
            position = position.movedTo(_source, body_._end);
            digest.put(position.spelling.representation);
        }
        digest.put(_source[position._offset .. $].representation);
        putBodies(digest, bodies);
        return digest.finish;
    }
}


// What `text`, the text of the file `fileName`, has at module level. Null when
// the text has a syntax error that the search finds, or an encoding that dmd
// changes before it reads the text.
package(snakebite) imported!"std.typecons".Nullable!ImportText importTextOf(
    in string fileName,
    in string text,
) @safe {
    if (isEncoded(text))
        return typeof(return).init;
    return ImportReader(fileName, text).read;
}


// Whether dmd can take the first bytes of `text` for a byte order mark, or for
// UTF-16 or UTF-32 with no mark (`Module.parse`).
private bool isEncoded(in string text) @safe @nogc nothrow pure {
    import std.algorithm.comparison: min;
    import std.algorithm.searching: any;
    import std.ascii: isASCII;
    import std.utf: byCodeUnit;

    enum numBytes = 2;
    return text[0 .. min(numBytes, $)].byCodeUnit
        .any!(c => c == '\0' || !c.isASCII);
}


// A function body or the block of a contract, as offsets in the source.
private struct FunctionBody {
    private uint _start;
    private uint _end;

    private bool has(in uint offset) const @safe @nogc nothrow pure {
        return offset >= _start && offset < _end;
    }
}


// The position of a byte of a text, as dmd counts it.
private struct Position {
    private uint _offset;
    private uint _numLineEnds;
    private uint _lineStart;

    // The position of the byte `offset` of `text`, which is not before this
    // one.
    private Position movedTo(in string text, in uint offset) const
        @safe @nogc nothrow pure
    {
        Position result = this;
        for (; result._offset != offset; ++result._offset)
            if (endsLine(text, result._offset)) {
                ++result._numLineEnds;
                result._lineStart = result._offset + 1;
            }
        return result;
    }

    // Whether a line ends with the byte `offset` of `text`: with a `\n`, a
    // `\r`, a `\r\n`, or one of the two Unicode line ends of D.
    private static bool endsLine(in string text, in uint offset)
        @safe @nogc nothrow pure
    {
        import std.algorithm.searching: endsWith, startsWith;
        import std.utf: byCodeUnit;

        const c = text[offset];
        if (c == '\n')
            return true;
        if (c == '\r')
            return !text[offset + 1 .. $].byCodeUnit.startsWith('\n');
        const end = offset + 1;
        return text[0 .. end].byCodeUnit.endsWith("\u2028".byCodeUnit)
            || text[0 .. end].byCodeUnit.endsWith("\u2029".byCodeUnit);
    }

    // The line and the column. The two marks are not together in a text of D
    // outside a literal, so this is not the text of a declaration.
    private string spelling() const @safe nothrow pure {
        import std.conv: text;

        return text("\\", _numLineEnds, "\\", _offset - _lineStart, " ");
    }
}


// Reads the tokens of a source file, and knows only as much of the grammar of
// D as it needs to find the function bodies. A block that is not surely a
// function body counts: too much text makes the check run too often, never too
// rarely.
//
// It is not the `Skimmer`, which passes over what the program does not need,
// and which ends the process at what the fused frontend does not have. The
// text of a program that dmd accepts must be readable here.
private struct ImportReader {
    import snakebite.frontends.syntax.lexer: Lexer;
    import snakebite.frontends.syntax.source: Source;
    import snakebite.frontends.syntax.token: Keyword, Token;
    import std.array: Appender;
    import std.typecons: Nullable;

    private Source _source;
    private Lexer _lexer;
    private Token _token;
    private Token _previous;
    private Appender!string _text;
    private FunctionBody[] _bodies;
    private bool _hasError;

    private this(in string fileName, in string text) @safe {
        import snakebite.frontends.syntax.identifiers: Identifiers;

        // An estimate for a small file.
        enum numExpectedIdentifiers = 256;

        _source = Source(fileName, text ~ Source.end);
        _lexer = Lexer(_source, new Identifiers(numExpectedIdentifiers));
        _token = _lexer.next;
        _hasError = _token == Token.Kind.malformed;
    }

    private Nullable!ImportText read() @safe {
        import std.typecons: nullable;

        while (!_hasError && _token != Token.Kind.end) {
            // No scope is open.
            if (_token == Token.Kind.braceClose)
                _hasError = true;
            else
                readDeclaration;
        }
        if (_hasError)
            return typeof(return).init;
        const text = _source.text[0 .. $ - Source.end.sizeof];
        return ImportText(text, _text[], _bodies).nullable;
    }

    // Whether `token` starts a contract or the function body after one.
    private static bool startsContract(in Token token)
        @safe @nogc nothrow pure
    {
        return token == Keyword.in_ || token == Keyword.out_
            || token == Keyword.do_;
    }

    // Reads to the byte after the `;` or the block that ends the declaration,
    // or to the `}` of the scope that it is in.
    private void readDeclaration() @safe {
        // A contract follows a function body, and so does the body after it.
        bool isFunction = startsContract(_token);
        bool isAggregate;
        // Whether the text is in a value. No block in it is a function body
        // of the module, and all of the text counts.
        bool isValue;

        while (!_hasError && _token != Token.Kind.braceClose) {
            if (_token == Token.Kind.semicolon)
                return take;
            if (_token == Token.Kind.braceOpen && !isValue)
                return isFunction && !isAggregate ? skipBody : readScope;
            if (_token == Token.Kind.parenOpen) {
                isFunction = isFunction || _previous.isName
                    || _previous == Keyword.this_;
                readGroup;
            } else if (_token == Token.Kind.braceOpen
                    || _token == Token.Kind.bracketOpen)
                readGroup;
            else if (_token == Token.Kind.at_)
                readAttribute;
            else {
                // `int f() => value;`
                const isShortFunction =
                    _token == Token.Kind.arrow && isFunction && !isValue;
                isValue = isValue || isShortFunction
                    || _token == Token.Kind.assign;
                isFunction = isFunction || _token == Keyword.unittest_
                    || _token == Keyword.invariant_;
                isAggregate = isAggregate || startsAggregate(_token);
                take;
            }
        }
    }

    private static bool startsAggregate(in Token token)
        @safe @nogc nothrow pure
    {
        return token == Keyword.struct_ || token == Keyword.class_
            || token == Keyword.union_ || token == Keyword.interface_
            || token == Keyword.enum_ || token == Keyword.template_;
    }

    // Reads the block at the token with the declarations in it.
    private void readScope() @safe {
        take;
        while (!_hasError && _token != Token.Kind.braceClose)
            readDeclaration;
        take;
    }

    // Reads the `(...)`, `[...]` or `{...}` at the token.
    private void readGroup() @safe {
        const close = closeOf(_token);
        take;
        while (!_hasError && _token != close) {
            if (closeOf(_token) == Token.Kind.end)
                take;
            else
                readGroup;
        }
        take;
    }

    // What ends the group that `token` starts, or the end of the text when it
    // starts none.
    private static Token.Kind closeOf(in Token token)
        @safe @nogc nothrow pure
    {
        if (token == Token.Kind.parenOpen)
            return Token.Kind.parenClose;
        if (token == Token.Kind.bracketOpen)
            return Token.Kind.bracketClose;
        return token == Token.Kind.braceOpen
            ? Token.Kind.braceClose
            : Token.Kind.end;
    }

    // Reads a `@name`, a `@name!argument(...)` or a `@(...)`. The name and the
    // parentheses are not those of a function.
    private void readAttribute() @safe {
        take;
        if (_token.isName)
            take;
        while (_token == Token.Kind.dot || _token == Token.Kind.bang) {
            take;
            if (closeOf(_token) == Token.Kind.end)
                take;
            else
                readGroup;
        }
        if (_token == Token.Kind.parenOpen)
            readGroup;
    }

    // Reads the function body at the token. Only its import declarations go in
    // the text.
    private void skipBody() @safe {
        const start = _token.start;
        skipGroup;
        _bodies ~= FunctionBody(start, _previous.end);
        _text.put("{} ");
    }

    // Reads the group at the token, in a function body.
    private void skipGroup() @safe {
        const close = closeOf(_token);
        advance;
        while (!_hasError && _token != close) {
            if (closeOf(_token) != Token.Kind.end) {
                skipGroup;
                continue;
            }
            const isImport = _token == Keyword.import_;
            advance;
            // `import("file")` is an expression.
            if (isImport && _token != Token.Kind.parenOpen)
                takeImport;
        }
        advance;
    }

    // Takes the import declaration whose first token is before the token.
    private void takeImport() @safe {
        _text.put("import ");
        while (!_hasError && _token != Token.Kind.semicolon)
            take;
        take;
    }

    // Puts the token in the text and goes to the next one.
    private void take() @safe {
        if (_hasError)
            return;
        _text.put(_source.text[_token.start .. _token.end]);
        _text.put(' ');
        advance;
    }

    // Goes to the next token. The text must not end in a declaration.
    private void advance() @safe {
        if (_token == Token.Kind.end) {
            _hasError = true;
            return;
        }
        _previous = _token;
        _token = _lexer.next;
        if (_token == Token.Kind.malformed)
            _hasError = true;
    }
}
