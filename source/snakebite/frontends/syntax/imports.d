module snakebite.frontends.syntax.imports;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.source: Source;


// The part of a source file that decides, at module level, which modules dmd
// loads and in which order it analyses them. An import declaration is only one
// part of that: a declaration that uses a name of an imported module makes dmd
// analyse what has that name first, and a condition decides if there is an
// import at all.
package(snakebite) struct ImportText {
    // The tokens outside the function bodies, and the import declarations in
    // the function bodies, in the order of the text and with a space after
    // each token.
    package(snakebite) string text;
    // The function bodies, in the order of the text. A body can decide too,
    // for example when dmd runs the function to know a condition, but only
    // dmd knows which bodies it read.
    package(snakebite) FunctionBody[] bodies;
}


// A function body or the block of a contract, as positions in the source.
package(snakebite) struct FunctionBody {
    package(snakebite) uint start;
    package(snakebite) uint end;
}


// Null when the text has a syntax error that the search finds.
package(snakebite) imported!"std.typecons".Nullable!ImportText importTextOf(
    Source source,
    Identifiers* identifiers,
) @safe {
    return ImportReader(source, identifiers).read;
}


// Reads the tokens of a source file, and knows only as much of the grammar of
// D as it needs to find the function bodies. A block that is not surely a
// function body is read as a scope with declarations: then its text counts,
// and too much text makes the check run too often, never too rarely.
private struct ImportReader {
    import snakebite.frontends.syntax.lexer: Lexer;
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

    private this(Source source, Identifiers* identifiers) @safe {
        _source = source;
        _lexer = Lexer(source, identifiers);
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
            return Nullable!ImportText.init;
        return ImportText(_text[], _bodies).nullable;
    }

    // Reads to the byte after the `;` or the block that ends the declaration,
    // or to the `}` of the scope that it is in.
    private void readDeclaration() @safe {
        // A contract follows a function body, and so does the body after it.
        bool isFunction = _token == Keyword.in_ || _token == Keyword.out_
            || _token == Keyword.do_;
        bool isAggregate, isInitialised;

        while (!_hasError && _token != Token.Kind.braceClose) {
            if (_token == Token.Kind.semicolon) {
                take;
                return;
            }
            if (_token == Token.Kind.braceOpen) {
                if (isFunction && !isAggregate && !isInitialised) {
                    skipBody;
                    return;
                }
                readScope;
                if (!isInitialised)
                    return;
            } else if (_token == Token.Kind.parenOpen) {
                const isAfterName = _previous.isName
                    || _previous == Keyword.this_;
                isFunction = isFunction || isAfterName;
                readGroup;
            } else if (_token == Token.Kind.at_)
                readAttribute;
            else {
                isInitialised =
                    isInitialised || _token == Token.Kind.assign;
                isFunction = isFunction || _token == Keyword.unittest_
                    || _token == Keyword.invariant_;
                isAggregate = isAggregate || startsAggregate(_token);
                take;
            }
        }
    }

    private static bool startsAggregate(in Token token) @safe {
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

    // Reads the `(...)` or `[...]` at the token.
    private void readGroup() @safe {
        const close = _token == Token.Kind.parenOpen
            ? Token.Kind.parenClose
            : Token.Kind.bracketClose;
        take;
        while (!_hasError && _token != close) {
            if (_token == Token.Kind.parenOpen
                    || _token == Token.Kind.bracketOpen)
                readGroup;
            else if (_token == Token.Kind.braceOpen)
                readScope;
            else
                take;
        }
        take;
    }

    // Reads a `@name`, a `@name!argument(...)` or a `@(...)`. The name and the
    // parentheses are not those of a function.
    private void readAttribute() @safe {
        take;
        if (_token.isName)
            take;
        while (_token == Token.Kind.dot || _token == Token.Kind.bang) {
            take;
            if (_token == Token.Kind.parenOpen
                    || _token == Token.Kind.bracketOpen)
                readGroup;
            else
                take;
        }
        if (_token == Token.Kind.parenOpen)
            readGroup;
    }

    // Reads the function body at the token. Only its import declarations go
    // in the text.
    private void skipBody() @safe {
        const start = _token.start;
        size_t depth;
        do {
            if (_token == Token.Kind.braceOpen)
                ++depth;
            else if (_token == Token.Kind.braceClose)
                --depth;
            const isImport = _token == Keyword.import_;
            advance;
            // `import("file")` is an expression.
            if (isImport && _token != Token.Kind.parenOpen) {
                _text.put("import ");
                while (!_hasError && _token != Token.Kind.semicolon)
                    take;
                take;
            }
        } while (!_hasError && depth != 0);
        _bodies ~= FunctionBody(start, _previous.end);
        _text.put("{} ");
    }

    // Puts the token in the text and goes to the next one.
    private void take() @safe {
        if (_hasError)
            return;
        _text.put(spellingOf(_token));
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

    private const(char)[] spellingOf(in Token token) const @safe {
        return _source.text[token.start .. token.end];
    }
}
