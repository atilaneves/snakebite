module snakebite.frontends.syntax.tokenreader;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.lexer: Lexer;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation: Representation;
import snakebite.frontends.syntax.token: Token;


// Reads the text of a representation token by token, up to its end or the
// first error.
package struct TokenReader {
    @safe:

    private Representation* _syntax;
    private Lexer _lexer;
    private Token _token;
    private uint _previousEnd;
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

    package bool isInvalid() const {
        return _validity == Validity.invalid;
    }

    package Validity validity() const {
        return _validity;
    }

    package void advance() {
        _previousEnd = _token.end;
        if (isInvalid)
            return;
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

    // Goes to `position`, and reads the token there.
    package void moveTo(in uint position) {
        _lexer.moveTo(position);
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
