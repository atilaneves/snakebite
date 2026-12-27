module snakebite.frontends.syntax.roottext;


private:


// The text of a root module, divided into the function bodies, the plain unit
// tests and the rest.
//
// The rest decides which modules dmd loads and in which order it analyses
// them. An import declaration is only one part of that: a declaration that
// uses a name of an imported module makes dmd analyse what has that name
// first, and a condition decides if there is an import at all.
//
// A plain unit test is a `unittest` block with no attribute that names
// something, in a module or in an aggregate that is no template. It has no name
// that a program can write without its position, so no other declaration can
// use it. dmd says when a program gets the unit tests in another way.
package(snakebite) struct RootText {
    import std.digest: DigestType;
    import std.digest.sha: SHA256;
    import std.typecons: Nullable;

    package(snakebite) alias Digest = DigestType!SHA256;

    // The text of the file.
    private string _source;
    // The tokens outside the function bodies and the plain unit tests, in the
    // order of the text and with a space after each token.
    private string _text;
    // What makes dmd number names while it parses the function bodies.
    private string _numberedNames;
    // The function bodies without those of the plain unit tests, in the order
    // of the text. A body can decide too, for example when dmd runs the
    // function to know a condition, but only dmd knows which bodies it read.
    private const(FunctionBody)[] _bodies;
    // In the order of the text.
    private const(PlainTest)[] _tests;
    // The declarations at module level.
    private const(Declaration)[] _declarations;
    // Whether an attribute with a `:` at module level makes one declaration of
    // all that follows it.
    private bool _hasSection;

    // How much of the text decides, besides some of the function bodies and
    // the first plain unit tests.
    package(snakebite) enum Extent : uint {
        // The tokens outside the function bodies.
        declarations,
        // These tokens, with the line and the column of each one.
        positions,
    }

    // A function body that decides.
    package(snakebite) static struct DecidingBody {
        // Its index in the order of the text, among the plain unit tests or
        // among the other function bodies.
        private uint _number;
        // These two are 0 or 1, so that the struct has no padding.
        private uint _isOfTest;
        // Whether its position decides too.
        private uint _hasPosition;
    }

    // The plain unit tests that decide: the first ones. The others do not, and
    // a new one does not when it is behind all that decides.
    package(snakebite) static struct DecidingTests {
        private uint _numTests;
        // The offset in `_text` that each other one has at least.
        private uint _end;
    }

    // The function bodies that have one of the offsets `statements` or
    // `located`. The position of what is at one of the second ones decides.
    package(snakebite) DecidingBody[] decidingBodies(
        in uint[] statements,
        in uint[] located,
    ) const @safe nothrow pure {
        import std.algorithm.iteration: map;
        import std.algorithm.searching: any;
        import std.range: enumerate;

        DecidingBody[] result;
        void add(Bodies)(Bodies bodies, in bool isOfTest) {
            foreach (number, body_; bodies) {
                const isLocated = located.any!(offset => body_.has(offset));
                if (isLocated || statements.any!(offset => body_.has(offset)))
                    result ~= DecidingBody(
                        cast(uint) number,
                        isOfTest,
                        isLocated,
                    );
            }
        }
        add(_bodies.enumerate, /*isOfTest*/ false);
        add(_tests.map!(test => test._body).enumerate, /*isOfTest*/ true);
        return result;
    }

    // Whether the byte `offset` of the source is in a function body.
    package(snakebite) bool isInBody(in uint offset) const
        @safe @nogc nothrow pure
    {
        import std.algorithm.searching: any;

        return _bodies.any!(body_ => body_.has(offset))
            || _tests.any!(test => test._body.has(offset));
    }

    package(snakebite) DecidingTests allTests() const @safe @nogc nothrow pure {
        return DecidingTests(cast(uint) _tests.length, uint.max);
    }

    // The tests up to the end of the declaration that has the byte `offset`.
    package(snakebite) DecidingTests testsUntil(in uint offset) const
        @safe @nogc nothrow pure
    {
        import std.algorithm.searching: count, find;

        const rest = _declarations.find!(
            declaration => declaration._sourceEnd > offset,
        );
        if (_hasSection || rest.length == 0)
            return allTests;
        const last = rest[0];
        const numTests =
            _tests.count!(test => test._body._start < last._sourceEnd);
        return DecidingTests(cast(uint) numTests, last._textEnd);
    }

    // The digest of `extent`, of the plain unit tests `tests`, and of the
    // function bodies `bodies`, which are in the order of `decidingBodies`.
    package(snakebite) Digest digestOf(
        in Extent extent,
        in DecidingTests tests,
        in DecidingBody[] bodies,
    ) const @safe nothrow pure {
        import std.string: representation;

        SHA256 digest;
        digest.put(_text.representation);
        digest.put(_numberedNames.representation);
        putTests(digest, tests);
        final switch (extent) with (Extent) {
            case declarations:
                break;
            case positions:
                putPositions(digest);
        }
        putBodies(digest, bodies);
        return digest.finish;
    }

    private void putTests(Digester)(
        ref Digester digest,
        in DecidingTests tests,
    ) const {
        import std.algorithm.comparison: min;
        import std.algorithm.searching: any;
        import std.conv: text;
        import std.string: representation;

        const numTests = min(tests._numTests, _tests.length);
        foreach (test; _tests[0 .. numTests])
            digest.put(
                text("\\", test._place, " ", test._attributes).representation,
            );
        // At the time of the record there is no such test.
        if (_tests[numTests .. $].any!(test => test._place < tests._end))
            digest.put("\\ a new test ".representation);
    }

    private void putBodies(Digester)(
        ref Digester digest,
        in DecidingBody[] bodies,
    ) const {
        import std.string: representation;

        foreach (deciding; bodies) {
            const numBodies = deciding._isOfTest
                ? _tests.length
                : _bodies.length;
            // An edit outside the bodies can remove one, but it changes the
            // text too.
            if (deciding._number >= numBodies)
                break;
            const body_ = deciding._isOfTest
                ? _tests[deciding._number]._body
                : _bodies[deciding._number];
            if (deciding._hasPosition) {
                const position = Position.init.movedTo(_source, body_._start);
                digest.put(position.spelling.representation);
            }
            digest.put(_source[body_._start .. body_._end].representation);
        }
    }

    // Puts the source outside the function bodies, and the space that each
    // body takes.
    private void putPositions(Digester)(ref Digester digest) const {
        import std.algorithm.iteration: map;
        import std.algorithm.sorting: merge;
        import std.array: array;
        import std.string: representation;

        Position position;
        const testBodies = _tests.map!(test => test._body).array;
        foreach (body_; merge!((a, b) => a._start < b._start)(
                _bodies, testBodies)) {
            const start = position._offset;
            digest.put(_source[start .. body_._start].representation);
            position = position.movedTo(_source, body_._end);
            digest.put(position.spelling.representation);
        }
        digest.put(_source[position._offset .. $].representation);
    }
}


// What `text`, the text of the file `fileName`, has at module level. Null when
// the text has a syntax error that the search finds, or an encoding that dmd
// changes before it reads the text.
package(snakebite) imported!"std.typecons".Nullable!RootText rootTextOf(
    in string fileName,
    in string text,
) @safe {
    if (isEncoded(text))
        return typeof(return).init;
    return RootTextReader(fileName, text).read;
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


// A `unittest` block that no other declaration can use.
private struct PlainTest {
    private FunctionBody _body;
    // Its offset in the text of the tokens that are not in one.
    private uint _place;
    // The tokens before the `unittest`.
    private string _attributes;
}


// Where a declaration at module level ends: in the source, and in the text of
// the tokens that decide.
private struct Declaration {
    private uint _sourceEnd;
    private uint _textEnd;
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
        // `auto` would be `const`: the loop changes it.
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
private struct RootTextReader {
    import snakebite.frontends.syntax.lexer: Lexer;
    import snakebite.frontends.syntax.source: Source;
    import snakebite.frontends.syntax.token: Keyword, Token;
    import std.array: Appender;
    import std.typecons: Nullable;

    private Source _source;
    private Lexer _lexer;
    private Token _token;
    private Token _previous;
    private Appender!(char[]) _text;
    private Appender!string _numberedNames;
    private FunctionBody[] _bodies;
    private PlainTest[] _tests;
    private Declaration[] _declarations;
    private bool _hasSection;
    // Whether a `unittest` block can be a plain one where the token is. It
    // cannot in a template, where each instance has one.
    private bool _canHavePlainTest = true;
    // The tokens of the function body that the token is in.
    private Appender!(Token[]) _bodyTokens;
    private bool _isInBody;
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

    private Nullable!RootText read() @safe {
        import std.typecons: nullable;

        while (!_hasError && _token != Token.Kind.end) {
            // No scope is open.
            if (_token == Token.Kind.braceClose)
                _hasError = true;
            else {
                // An `else` is in the declaration before it.
                const isElse = _token == Keyword.else_;
                _hasSection = readDeclaration || _hasSection;
                const read =
                    Declaration(_previous.end, cast(uint) _text[].length);
                if (isElse && _declarations.length)
                    _declarations[$ - 1] = read;
                else
                    _declarations ~= read;
            }
        }
        if (_hasError)
            return typeof(return).init;
        return RootText(
            _source.text[0 .. $ - Source.end.sizeof],
            _text[].idup,
            _numberedNames[],
            _bodies,
            _tests,
            _declarations,
            _hasSection,
        ).nullable;
    }

    // What the tokens of a declaration up to now say of the `unittest` blocks
    // that can follow.
    private static struct Prefix {
        // Whether all of it is attributes that a plain unit test can have,
        // each of them one time: dmd rejects a second one.
        private bool _isOfPlainTest = true;
        // Whether all of it is attributes and conditions, and dmd reads none of
        // them for a function in the group that they start.
        private bool _isOfGroup = true;
        // Whether there is a name, which an attribute or a condition is not.
        private bool _hasName;
        // dmd reads the arguments of a `pragma(inline)` again for each function
        // after it, also for one in an aggregate.
        private bool _hasPragma;
        // Whether it declares an aggregate that is no template.
        private bool _isPlainAggregate;
        private bool _isPure;
        private bool _isNothrow;
        private bool _isNogc;
        private bool _hasSafety;

        private void add(in Token token) @safe @nogc nothrow pure {
            const isAttribute = token == Keyword.private_
                || token == Keyword.public_ || token == Keyword.protected_
                || token == Keyword.package_ || token == Keyword.export_
                || token == Keyword.static_ || token == Keyword.pure_
                || token == Keyword.nothrow_;
            const isCondition = token == Keyword.version_
                || token == Keyword.debug_ || token == Keyword.if_
                || token == Keyword.else_;
            const isAggregate = token == Keyword.struct_
                || token == Keyword.class_ || token == Keyword.union_
                || token == Keyword.interface_;
            _hasPragma = _hasPragma || token == Keyword.pragma_;
            _isPlainAggregate = _isPlainAggregate || isAggregate && !_hasPragma;
            const isNew = token == Keyword.pure_ && !_isPure
                || token == Keyword.nothrow_ && !_isNothrow;
            _isPure = _isPure || token == Keyword.pure_;
            _isNothrow = _isNothrow || token == Keyword.nothrow_;
            _isOfPlainTest = _isOfPlainTest && isNew;
            _isOfGroup = _isOfGroup
                && (isAttribute || isCondition || token == Keyword.extern_);
            _hasName = _hasName || token.isName;
        }

        // Adds the `(...)` that follows.
        private void addGroup() @safe @nogc nothrow pure {
            _isOfPlainTest = false;
            _isPlainAggregate = false;
        }

        // Adds an attribute that starts with `@`.
        private void add(in Attribute attribute) @safe @nogc nothrow pure {
            final switch (attribute) with (Attribute) {
                case safety:
                    _isOfPlainTest = _isOfPlainTest && !_hasSafety;
                    _hasSafety = true;
                    break;
                case nogc:
                    _isOfPlainTest = _isOfPlainTest && !_isNogc;
                    _isNogc = true;
                    break;
                case texts:
                    break;
                case other:
                    _isOfPlainTest = false;
            }
        }
    }

    // What follows an `@`.
    private enum Attribute {
        // `safe`, `trusted` or `system`.
        safety,
        nogc,
        // A `(...)` with only literals of texts.
        texts,
        other,
    }

    // Reads to the byte after the `;` or the block that ends the declaration,
    // or after the `:` of an attribute for the declarations that follow, or to
    // the `}` of the scope that it is in. The result says if it was such an
    // attribute.
    private bool readDeclaration() @safe {
        const sourceStart = _token.start;
        const start = _text[].length;
        // A contract follows a function body, and so does the body after it.
        // `auto`: the loop changes it.
        auto isFunction = startsContract(_token);
        bool isAggregate;
        // Whether the text is in a value. No block in it is a function body
        // of the module, and all of the text counts.
        bool isValue;
        Prefix prefix;

        while (!_hasError && _token != Token.Kind.braceClose) {
            if (_token == Token.Kind.semicolon) {
                take;
                return false;
            }
            const isLabel = _token == Token.Kind.colon && !isAggregate
                && !isValue && !prefix._hasName;
            if (isLabel) {
                _canHavePlainTest = _canHavePlainTest && prefix._isOfGroup;
                take;
                return true;
            }
            if (_token == Token.Kind.braceOpen && !isValue) {
                if (!isFunction || isAggregate) {
                    readScope(prefix._isOfGroup || prefix._isPlainAggregate);
                    return false;
                }
                const isPlainTest = _canHavePlainTest && prefix._isOfPlainTest
                    && _previous == Keyword.unittest_;
                if (isPlainTest)
                    readPlainTest(sourceStart, start);
                else {
                    _bodies ~= readBody;
                    _text.put("{} ");
                }
                return false;
            }
            if (_token == Token.Kind.parenOpen) {
                isFunction = isFunction || _previous.isName
                    || _previous == Keyword.this_;
                prefix.addGroup;
                readGroup;
            } else if (_token == Token.Kind.braceOpen
                    || _token == Token.Kind.bracketOpen)
                readGroup;
            else if (_token == Token.Kind.at_)
                prefix.add(readAttribute);
            else {
                // `int f() => value;`
                const isShortFunction =
                    _token == Token.Kind.arrow && isFunction && !isValue;
                isValue = isValue || isShortFunction
                    || _token == Token.Kind.assign;
                isFunction = isFunction || _token == Keyword.unittest_
                    || _token == Keyword.invariant_;
                isAggregate = isAggregate || startsAggregate(_token);
                if (_token != Keyword.unittest_)
                    prefix.add(_token);
                take;
            }
        }
        return false;
    }

    // Whether `token` starts a contract or the function body after one.
    private static bool startsContract(in Token token)
        @safe @nogc nothrow pure
    {
        return token == Keyword.in_ || token == Keyword.out_
            || token == Keyword.do_;
    }

    private static bool startsAggregate(in Token token)
        @safe @nogc nothrow pure
    {
        return token == Keyword.struct_ || token == Keyword.class_
            || token == Keyword.union_ || token == Keyword.interface_
            || token == Keyword.enum_ || token == Keyword.template_;
    }

    // Reads the block at the token with the declarations in it.
    private void readScope(in bool canHavePlainTest) @safe {
        const outer = _canHavePlainTest;
        scope(exit) _canHavePlainTest = outer;
        _canHavePlainTest = outer && canHavePlainTest;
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
            if (closeOf(_token) != Token.Kind.end)
                readGroup;
            else
                take;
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
    private Attribute readAttribute() @safe {
        take;
        const hasName = _token.isName;
        // A program cannot declare the names that the language has.
        // `auto`: what follows the name can change it.
        auto attribute = attributeOf(spellingOf(_token));
        if (hasName)
            take;
        while (_token == Token.Kind.dot || _token == Token.Kind.bang) {
            attribute = Attribute.other;
            take;
            if (closeOf(_token) == Token.Kind.end)
                take;
            else
                readGroup;
        }
        if (_token != Token.Kind.parenOpen)
            return attribute;
        if (!hasName)
            return readTexts;
        readGroup;
        return Attribute.other;
    }

    private static Attribute attributeOf(in char[] name)
        @safe @nogc nothrow pure
    {
        switch (name) with (Attribute) {
            case "safe":
            case "trusted":
            case "system":
                return safety;
            case "nogc":
                return nogc;
            default:
                return other;
        }
    }

    // Reads the `(...)` at the token.
    private Attribute readTexts() @safe {
        bool areTexts = true;
        const close = closeOf(_token);
        take;
        while (!_hasError && _token != close) {
            areTexts = areTexts && (_token == Token.Kind.string_
                || _token == Token.Kind.comma);
            if (closeOf(_token) != Token.Kind.end)
                readGroup;
            else
                take;
        }
        take;
        return areTexts ? Attribute.texts : Attribute.other;
    }

    // Reads the body of the plain unit test that starts at `sourceStart`, and
    // takes the tokens before it out of the text, which starts at `start`.
    private void readPlainTest(in uint sourceStart, in size_t start) @safe {
        const attributes = _text[][start .. $].idup;
        _text.shrinkTo(start);
        _tests ~= PlainTest(readBody, cast(uint) start, attributes);
    }

    // Reads the function body at the token. The text gets no token of it.
    private FunctionBody readBody() @safe {
        const start = _token.start;
        _isInBody = true;
        readGroup;
        _isInBody = false;
        putNumberedNames(_bodyTokens[]);
        _bodyTokens.clear;
        return FunctionBody(start, _previous.end);
    }

    // Puts the tokens that say how many names with a number dmd makes while it
    // parses a function body: one for each class with no name, for each bit
    // field with no name, for each invariant, and for each parameter of a
    // function literal that has no type. An edit that changes the number gives
    // another number to each name that dmd makes later, also in the imported
    // modules. dmd parses the root modules first.
    private void putNumberedNames(in Token[] tokens) @safe {
        import std.algorithm.comparison: min;

        for (size_t i = 0; i < tokens.length; ++i) {
            const token = tokens[i];
            // `x => x + 1`
            const isParameter = token == Token.Kind.arrow
                && i > 1 && isAnyName(tokens[i - 1])
                && tokens[i - 2] != Token.Kind.at_;
            if (isParameter)
                _numberedNames.put("x => ");
            else if (startsAggregateBody(tokens[i .. $])) {
                // All of the last three are in an aggregate with a body.
                const end = i + lengthOfAggregate(tokens[i .. $]);
                putTokens(tokens[startOfGroups(tokens, i) .. end]);
                i = end - 1;
            } else if (token == Token.Kind.parenOpen) {
                const end = i + lengthOfGroup(tokens[i .. $]);
                // `(x, y) => x + y`
                const isLiteral = canStartLiteral(tokens, i, end)
                    && hasLoneName(tokens[i .. end]);
                if (isLiteral) {
                    const first = startOfGroups(tokens, i);
                    putTokens(tokens[first .. min(end + 1, tokens.length)]);
                }
            }
        }
    }

    private void putTokens(in Token[] tokens) @safe {
        foreach (token; tokens) {
            _numberedNames.put(spellingOf(token));
            _numberedNames.put(' ');
        }
        _numberedNames.put('\\');
    }

    // Whether `tokens` starts with the declaration of an aggregate, and not
    // with the keyword in an `is(T == struct)`.
    private static bool startsAggregateBody(in Token[] tokens)
        @safe @nogc nothrow pure
    {
        const token = tokens[0];
        const isAggregate = token == Keyword.struct_
            || token == Keyword.class_ || token == Keyword.union_
            || token == Keyword.interface_;
        return isAggregate && tokens.length > 1
            && tokens[1] != Token.Kind.parenClose
            && tokens[1] != Token.Kind.comma;
    }

    // The number of tokens up to the end of the block or of the `;`.
    private static size_t lengthOfAggregate(in Token[] tokens)
        @safe @nogc nothrow pure
    {
        size_t length = 0;
        while (length < tokens.length) {
            const token = tokens[length];
            const isGroup = closeOf(token) != Token.Kind.end;
            length += isGroup ? lengthOfGroup(tokens[length .. $]) : 1;
            if (token == Token.Kind.braceOpen || token == Token.Kind.semicolon)
                break;
        }
        return length;
    }

    // The number of tokens of the group that `tokens` starts with.
    private static size_t lengthOfGroup(in Token[] tokens)
        @safe @nogc nothrow pure
    {
        size_t depth;
        foreach (index, token; tokens) {
            if (closeOf(token) != Token.Kind.end)
                ++depth;
            else if (closesGroup(token) && --depth == 0)
                return index + 1;
        }
        return tokens.length;
    }

    private static bool closesGroup(in Token token) @safe @nogc nothrow pure {
        return token == Token.Kind.parenClose
            || token == Token.Kind.bracketClose
            || token == Token.Kind.braceClose;
    }

    // Whether the `(...)` from `start` to `end` can have the parameters of a
    // function literal: a body, a contract or an attribute follows it, and no
    // keyword of a statement is before it.
    private static bool canStartLiteral(
        in Token[] tokens,
        in size_t start,
        in size_t end,
    ) @safe @nogc nothrow pure {
        import std.algorithm.comparison: among;

        if (end >= tokens.length)
            return false;
        const next = tokens[end];
        const isNext = next == Token.Kind.arrow
            || next == Token.Kind.braceOpen || next == Token.Kind.at_
            || next.isKeyword;
        const isOfStatement = start != 0 && tokens[start - 1].isKeyword
            && tokens[start - 1].keyword.among(
                Keyword.if_,
                Keyword.while_,
                Keyword.for_,
                Keyword.foreach_,
                Keyword.foreach_reverse_,
                Keyword.switch_,
                Keyword.with_,
                Keyword.synchronized_,
                Keyword.catch_,
                Keyword.scope_,
                Keyword.version_,
                Keyword.debug_,
            ) != 0;
        return isNext && !isOfStatement;
    }

    // Whether the group `tokens` has a name with `,`, `)` or `...` after it.
    private static bool hasLoneName(in Token[] tokens)
        @safe @nogc nothrow pure
    {
        foreach (index, token; tokens[0 .. $ - 1]) {
            const next = tokens[index + 1];
            const endsParameter = next == Token.Kind.comma
                || next == Token.Kind.parenClose
                || next == Token.Kind.ellipsis;
            if (isAnyName(token) && endsParameter)
                return true;
        }
        return false;
    }

    private static bool isAnyName(in Token token) @safe @nogc nothrow pure {
        return token.isName || token == Token.Kind.foreignIdentifier;
    }

    // The index of the token before the token `index` and before the groups
    // that end there: `cast(T) (x) {` and `f(T)(x) {` are not the same.
    private static size_t startOfGroups(in Token[] tokens, size_t index)
        @safe @nogc nothrow pure
    {
        while (index != 0) {
            --index;
            if (tokens[index] != Token.Kind.parenClose)
                break;
            size_t depth = 1;
            while (index != 0 && depth != 0) {
                --index;
                if (closesGroup(tokens[index]))
                    ++depth;
                else if (closeOf(tokens[index]) != Token.Kind.end)
                    --depth;
            }
        }
        return index;
    }

    private string spellingOf(in Token token) const @safe @nogc nothrow pure {
        return _source.text[token.start .. token.end];
    }

    // Goes to the next token. Puts the token in the text if it is not in a
    // function body. The source must not end in a declaration.
    private void take() @safe {
        if (_hasError)
            return;
        if (_isInBody)
            _bodyTokens.put(_token);
        else {
            _text.put(spellingOf(_token));
            _text.put(' ');
        }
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
