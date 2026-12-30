module snakebite.frontends.syntax.tokenreader;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.lexer: Lexer;
import snakebite.frontends.syntax.numbers: IdentifierNumber;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation: Representation, Visibility;
import snakebite.frontends.syntax.token: Keyword, Token;
import std.typecons: Nullable;


// Reads the text of a representation token by token, up to its end or the
// first error.
package struct TokenReader {
    @safe:

    private Representation* _syntax;
    private Lexer _lexer;
    private Token _token;
    private uint _previousEnd;
    private bool _isAfterBareName;
    private Validity _validity = Validity.valid;

    // Reads from the start of the text.
    package this(Representation* syntax, Identifiers* identifiers) {
        this(syntax, Lexer(syntax.source, identifiers));
    }

    // Reads from the place of `lexer`.
    package this(Representation* syntax, Lexer lexer) {
        _syntax = syntax;
        _lexer = lexer;
    }

    package inout(Representation)* syntax() inout return {
        return _syntax;
    }
    alias syntax this;

    package ref const(Token) token() const return {
        return _token;
    }

    // The byte after the token before the present one.
    package uint previousEnd() const {
        return _previousEnd;
    }

    // Whether the token before this one is a name that is no argument of a
    // template: only such a name takes arguments.
    package bool isAfterBareName() const {
        return _isAfterBareName;
    }

    // The arguments of a template end before the token.
    package void endArguments() {
        _isAfterBareName = false;
    }

    package bool isInvalid() const {
        return _validity == Validity.invalid;
    }

    package Validity validity() const {
        return _validity;
    }

    // The error was in a text that does not count any more.
    package void forgetError() {
        _validity = Validity.valid;
    }

    package void advance() {
        _previousEnd = _token.end;
        if (isInvalid)
            return;
        _isAfterBareName = _token.isName;
        _token = _lexer.next;
        if (_token == Token.Kind.malformed)
            failInLexer;
    }

    // The lexer found an error, or something that it does not have.
    private void failInLexer() {
        if (_lexer.missing !is null)
            _syntax.notImplementedAt(_token.start, _lexer.missing);
        fail;
    }

    // Records an error that dmd reports too. Each token after it is the end of
    // the text, so each function that reads returns with no test of its own.
    package void fail() {
        _validity = Validity.invalid;
        _token = Token(Token.Kind.end, _token.start, _token.start);
    }

    package bool accept(Wanted)(in Wanted wanted) {
        if (_token != wanted)
            return false;
        advance;
        return true;
    }

    // Goes past a name of a module or of a declaration.
    package void expectName() {
        if (_token == Token.Kind.foreignIdentifier)
            _syntax.notImplementedAt(
                _token.start,
                "an identifier with a character that is not ASCII",
            );
        if (!_token.isName)
            return fail;
        advance;
    }

    // Reads the `(name)` after a `package`. Returns the visibility, or null when
    // the module is not in the package.
    package Nullable!Visibility readNamedPackage() {
        import snakebite.frontends.syntax.moduletext: isPackageFile;
        import std.conv: to;
        import std.typecons: nullable;

        const moduleName = _syntax.moduleName;
        // Not `const`: they change with each part.
        size_t numParts;
        // `auto`: each part can change it.
        auto isAround = true;
        IdentifierNumber last;
        expect(Token.Kind.parenOpen);
        do {
            last = _token.identifier;
            isAround = isAround && numParts < moduleName.length
                && moduleName[numParts] == last;
            ++numParts;
            expectName;
        } while (accept(Token.Kind.dot));
        expect(Token.Kind.parenClose);
        if (isInvalid)
            return Nullable!Visibility.init;
        // dmd compares only this part with the name of the module.
        const isUnknown = !isAround && moduleName.length != 0
            && last == moduleName[$ - 1];
        if (isUnknown)
            _syntax.notImplementedAt(
                previousEnd,
                "a package with the last name of the module",
            );
        // The module can name itself only when it is the one of a package.
        const isIn = isAround && (numParts < moduleName.length
            || _syntax.fileName.isPackageFile);
        return isIn
            ? Visibility(Visibility.Kind.namedPackage, numParts.to!ubyte)
                .nullable
            : Nullable!Visibility.init;
    }

    // Reads the declaration of the name of the module, when the token starts
    // one. A `deprecated` before it has no effect on the program.
    package void readModuleName() {
        if (isDeprecatedModule)
            while (_token != Keyword.module_)
                advance;
        if (!accept(Keyword.module_))
            return;
        do {
            const part = _token;
            expectName;
            if (!isInvalid)
                _syntax.addNamePart(part.identifier);
        } while (accept(Token.Kind.dot));
        expect(Token.Kind.semicolon);
    }

    // Whether `deprecated` or `deprecated("text")` and then `module` are at the
    // position.
    private bool isDeprecatedModule() {
        if (_token != Keyword.deprecated_)
            return false;
        // `auto`: `next` moves it.
        auto lexer = lexerAfterToken;
        // Not `auto`, which is `const` here: it goes over the tokens.
        Token next = lexer.next;
        if (next == Token.Kind.parenOpen) {
            if (lexer.next != Token.Kind.string_
                    || lexer.next != Token.Kind.parenClose)
                return false;
            next = lexer.next;
        }
        return next == Keyword.module_;
    }

    package void expect(in Token.Kind kind) {
        if (!accept(kind))
            fail;
    }

    // Moves after the block whose `{` is the token.
    package void skipBlock() {
        if (!_lexer.skipBlock(_token.end))
            return failInLexer;
        _token.end = _lexer.position;
        advance;
    }

    // Moves after the group that the token, a `(` or a `[`, opens.
    package void skipGroup() {
        if (!_lexer.skipGroup)
            return failInLexer;
        advance;
    }

    // Moves after an attribute of the source, whose `@` is before the token.
    package void skipAttribute() {
        if (isInvalid)
            return;
        // The lexer moves the token too, so that it reads no token twice.
        const isInText = _lexer.skipAttribute(_token);
        _isAfterBareName = false;
        if (!isInText || _token == Token.Kind.malformed)
            failInLexer;
    }

    // Moves after an expression that no other one follows but with a comma.
    package void skipExpression() {
        // How many `?` have no `:` yet.
        size_t numOpen;
        while (true) {
            with (Token.Kind) switch (_token.kind) {
                case parenOpen, bracketOpen:
                    skipGroup;
                    continue;
                case braceOpen:
                    skipBlock;
                    continue;
                case question:
                    ++numOpen;
                    break;
                case colon:
                    if (numOpen-- == 0)
                        return;
                    break;
                default:
                    if (isAfterExpression)
                        return;
            }
            advance;
        }
    }

    // Whether the token is one that `skipExpression` can stop at.
    package bool isAfterExpression() const {
        with (Token.Kind) switch (_token.kind) {
            case colon, comma, semicolon, parenClose, bracketClose,
                    braceClose, range, end:
                return true;
            default:
                return false;
        }
    }

    // Goes to `position`, and reads the token there.
    package void moveTo(in uint position) {
        _lexer.moveTo(position);
        advance;
    }

    // Goes to `position`, in a text that the representation got after this was
    // made.
    package void startAt(in uint position) {
        _lexer.moveTo(_syntax.source, position);
        advance;
    }

    // Makes `earlier`, a token that this read before, the present one again.
    package void backTo(in Token earlier) {
        _token = earlier;
        _lexer.moveTo(earlier.end);
    }

    // The token after the present one.
    package Token peek() {
        // `auto`: `next` moves it.
        auto lexer = lexerAfterToken;
        return lexer.next;
    }

    // Reads on its own from the byte after the present token.
    package Lexer lexerAfterToken() {
        return _lexer;
    }
}
