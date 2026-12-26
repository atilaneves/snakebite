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
    // each token. A function body also has a mark for each thing to which the
    // parser of dmd gives a number: one counter counts them for all files, and
    // the number is in a name that a program can read. A declaration whose
    // value can depend on its position is here a second time, with its position
    // and with the spaces of the source.
    private string _text;
    // The function bodies, in the order of the text. A body can decide too,
    // for example when dmd runs the function to know a condition, but only
    // dmd knows which bodies it read.
    private const(FunctionBody)[] _bodies;
    // Whether the source asks for the position of a symbol, which can be each
    // one.
    private bool _asksForPositions;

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
                result ~= DecidingBody(
                    cast(uint) number,
                    isLocated || body_._dependsOnPosition,
                );
        }
        return result;
    }

    // The digest of the text and of the function bodies `bodies`, which are in
    // the order of the text.
    package(snakebite) Digest digestOf(in DecidingBody[] bodies) const
        @safe nothrow pure
    {
        import std.digest.sha: SHA256;
        import std.string: representation;

        if (_asksForPositions)
            return digestOfSource;
        SHA256 digest;
        digest.put(_text.representation);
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
        return digest.finish;
    }

    // The digest of the text of the file.
    package(snakebite) Digest digestOfSource() const @safe @nogc nothrow pure {
        import std.digest.sha: sha256Of;
        import std.string: representation;

        return sha256Of(_source.representation);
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
    const start = 0;
    return ImportReader(fileName, text, start).read;
}


// Whether the declaration at the byte `start` of `text`, the text of the file
// `fileName`, can ask for the position of a symbol.
package(snakebite) bool declarationAsksForPositions(
    in string fileName,
    in string text,
    in uint start,
) @safe {
    return ImportReader(fileName, text, start).asksForPositions;
}


// The traits that give the position of a symbol: a unit test has it in its
// name.
package(snakebite) immutable string[] positionTraits =
    ["getLocation", "getUnitTests"];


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
    // Whether a value in it can depend on its position.
    private bool _dependsOnPosition;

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

    // The line and the column. The two marks are in no token of D, so this is
    // not the text of a declaration.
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
    private bool _asksForPositions;
    // The start of the present part of a declaration: a part ends at a `;`, at
    // a function body and at each end of a scope.
    private uint _partStart;
    // Whether a value in the part can depend on its position.
    private bool _dependsOnPosition;
    // The position of the last part that is in the text with its position.
    private Position _position;
    // Whether the token is in the parameters of a declaration.
    private bool _isInParameters;
    private bool _hasError;

    // Reads from the byte `start` of `text`.
    private this(in string fileName, in string text, in uint start) @safe {
        import snakebite.frontends.syntax.identifiers: Identifiers;

        // An estimate for a small file.
        enum numExpectedIdentifiers = 256;

        _source = Source(fileName, text ~ Source.end);
        _lexer = Lexer(_source, new Identifiers(numExpectedIdentifiers));
        _lexer.moveTo(start);
        _token = _lexer.next;
        _partStart = _token.start;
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
        return ImportText(text, _text[], _bodies, _asksForPositions).nullable;
    }

    // Whether the declaration at the token can ask for the position of a
    // symbol.
    private bool asksForPositions() @safe {
        // A contract ends what `readDeclaration` reads.
        do
            readDeclaration;
        while (!_hasError && startsContract(_token));
        return _asksForPositions || _hasError;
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
            if (_token == Token.Kind.semicolon) {
                take;
                return endPart;
            }
            if (_token == Token.Kind.braceOpen && !isValue) {
                endPart;
                return isFunction && !isAggregate ? skipBody : readScope;
            }
            if (_token == Token.Kind.parenOpen) {
                const isAfterName = _previous.isName
                    || _previous == Keyword.this_;
                isFunction = isFunction || isAfterName;
                _isInParameters = isAfterName && !isValue;
                readGroup;
                _isInParameters = false;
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
                if (isValue && !isShortFunction)
                    takeInValue;
                else
                    take;
            }
        }
        endPart;
    }

    private static bool startsAggregate(in Token token)
        @safe @nogc nothrow pure
    {
        return token == Keyword.struct_ || token == Keyword.class_
            || token == Keyword.union_ || token == Keyword.interface_
            || token == Keyword.enum_ || token == Keyword.template_;
    }

    // Ends the part of a declaration before the token.
    private void endPart() @safe {
        if (_dependsOnPosition && !_hasError) {
            _position = _position.movedTo(_source.text, _partStart);
            _text.put(_position.spelling);
            _text.put(_source.text[_partStart .. _previous.end]);
            _text.put(' ');
        }
        _dependsOnPosition = false;
        _partStart = _token.start;
    }

    // Reads the block at the token with the declarations in it.
    private void readScope() @safe {
        take;
        endPart;
        while (!_hasError && _token != Token.Kind.braceClose)
            readDeclaration;
        take;
        endPart;
    }

    // Reads the `(...)`, `[...]` or `{...}` at the token.
    private void readGroup() @safe {
        const close = closeOf(_token);
        takeInValue;
        while (!_hasError && _token != close) {
            if (closeOf(_token) == Token.Kind.end)
                takeInValue;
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

    // Reads the function body at the token. Only its import declarations and
    // the marks go in the text.
    private void skipBody() @safe {
        const start = _token.start;
        // The part before the body has ended.
        _dependsOnPosition = false;
        skipGroup(/*isParameters*/ false);
        _bodies ~= FunctionBody(start, _previous.end, _dependsOnPosition);
        _text.put("{} ");
        _dependsOnPosition = false;
        _partStart = _token.start;
    }

    // Reads the group at the token, in a function body. `isParameters` says
    // that it can be the parameters of a function literal.
    private void skipGroup(in bool isParameters) @safe {
        const close = closeOf(_token);
        // Whether the next `:` is one of a `? :`, a `case` or a `default`, and
        // not one of a bit field.
        bool hasColon;
        // The token before the last group.
        Token groupOwner;
        advance;
        while (!_hasError && _token != close) {
            if (closeOf(_token) != Token.Kind.end) {
                if (_token == Token.Kind.braceOpen
                        && !startsStatement(_previous, groupOwner))
                    _dependsOnPosition = true;
                groupOwner = _previous;
                skipGroup(canStartLiteral(_previous));
                continue;
            }
            const before = _previous;
            const token = _token;
            advance;
            if (token == Token.Kind.arrow || hasPosition(token, _token))
                _dependsOnPosition = true;
            if (token == Keyword.import_ && _token != Token.Kind.parenOpen)
                // `import("file")` is an expression.
                takeImport;
            else if (isNumbered(before, token, isParameters)
                    || (token == Token.Kind.colon && !hasColon
                        && close == Token.Kind.braceClose))
                _text.put("# ");
            hasColon = token == Token.Kind.question || token == Keyword.case_
                || token == Keyword.default_
                || (hasColon && token != Token.Kind.colon
                    && token != Token.Kind.semicolon);
        }
        advance;
    }

    // Whether a `{` after `before` is surely a block of statements, and not a
    // function literal or a class with no name. `groupOwner` is the token
    // before the last group, which ends with `before` if that is a `)`.
    private static bool startsStatement(in Token before, in Token groupOwner)
        @safe @nogc nothrow pure
    {
        import std.algorithm.comparison: among;

        if (before == Token.Kind.parenClose)
            return groupOwner.isKeyword && groupOwner.keyword.among(
                Keyword.if_,
                Keyword.while_,
                Keyword.for_,
                Keyword.foreach_,
                Keyword.foreach_reverse_,
                Keyword.switch_,
                Keyword.with_,
                Keyword.catch_,
                Keyword.version_,
            ) != 0;
        return before == Token.Kind.semicolon || before == Token.Kind.braceOpen
            || before == Token.Kind.braceClose || before == Keyword.else_
            || before == Keyword.do_ || before == Keyword.try_
            || before == Keyword.finally_;
    }

    // Takes the import declaration whose first token is before the token.
    private void takeImport() @safe {
        _text.put("import ");
        while (!_hasError && _token != Token.Kind.semicolon)
            take;
        take;
    }

    // Whether a `(` after `token` can start a function literal.
    private static bool canStartLiteral(in Token token)
        @safe @nogc nothrow pure
    {
        if (token.isKeyword)
            return token == Keyword.ref_ || token == Keyword.return_
                || token == Keyword.function_ || token == Keyword.delegate_;
        return !token.isName && token != Token.Kind.bang
            && token != Token.Kind.at_;
    }

    // Whether the parser of dmd gives a number to `token`, which is between
    // `before` and the present token: to a class with no name, an invariant, or
    // a parameter with no type. A bit field with no name has one too, and
    // `skipGroup` finds it.
    private bool isNumbered(
        in Token before,
        in Token token,
        in bool isInParameters,
    ) const @safe @nogc nothrow pure {
        if (token.isKeyword)
            return token == Keyword.invariant_
                || (token == Keyword.class_ && before == Keyword.new_);
        const endsParameter = _token == Token.Kind.comma
            || _token == Token.Kind.parenClose
            || _token == Token.Kind.ellipsis;
        const isParameter = _token == Token.Kind.arrow
            || (isInParameters && endsParameter);
        return token.isName && isParameter;
    }

    // As `take`, for a token that is in a value. A function literal and a class
    // with no name have their line in the name that dmd gives them.
    private void takeInValue() @safe {
        const isUnnamed =
            _token == Token.Kind.arrow || _token == Token.Kind.braceOpen;
        take;
        _dependsOnPosition = _dependsOnPosition || isUnnamed;
    }

    // Puts the token in the text and goes to the next one.
    private void take() @safe {
        if (_hasError)
            return;
        // A default argument has the position of the call.
        const isDefault = _isInParameters && _previous == Token.Kind.assign;
        const token = _token;
        _text.put(_source.text[token.start .. token.end]);
        _text.put(' ');
        advance;
        if (!isDefault && hasPosition(token, /*next*/ _token))
            _dependsOnPosition = true;
    }

    // Whether what starts with `token` can get a value from its position in
    // the file. A static constructor or destructor has its line in the name
    // that dmd gives it, and a mixin has it in the name of its file.
    private static bool hasPosition(in Token token, in Token next)
        @safe @nogc nothrow pure
    {
        const isStatic = token == Keyword.static_
            && (next == Keyword.this_ || next == Token.Kind.tilde);
        const isMixin =
            token == Keyword.mixin_ && next != Keyword.template_;
        return isStatic || isMixin || token == Keyword.__LINE___
            || token == Keyword.__FUNCTION___
            || token == Keyword.__PRETTY_FUNCTION___;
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
        if (_token.kind == Token.Kind.identifier && asksForPosition(_token))
            _asksForPositions = true;
    }

    // Whether `token` is the name of a trait that gives the position of a
    // symbol, or a name that has it.
    private bool asksForPosition(in Token token) const
        @safe @nogc nothrow pure
    {
        const spelling = _source.text[token.start .. token.end];
        foreach (trait; positionTraits)
            if (spelling == trait)
                return true;
        return false;
    }
}
