module snakebite.frontends.syntax.token;


private:


import snakebite.frontends.syntax.numbers: IdentifierNumber;
import snakebite.frontends.syntax.representation: BasicType;


// The reserved words of D, in the order of their numbers in `Identifiers`.
package enum string[] keywords = [
    "abstract", "alias", "align", "asm", "assert", "auto", "bool",
    "break", "byte", "case", "cast", "catch", "cdouble", "cent", "cfloat",
    "char", "class", "const", "continue", "creal", "dchar", "debug",
    "default", "delegate", "deprecated", "do", "double", "else",
    "enum", "export", "extern", "false", "final", "finally", "float", "for",
    "foreach", "foreach_reverse", "function", "goto", "idouble", "if",
    "ifloat", "immutable", "import", "in", "inout", "int", "interface",
    "invariant", "ireal", "is", "lazy", "long", "macro", "mixin", "module",
    "new", "nothrow", "null", "out", "override", "package", "pragma",
    "private", "protected", "public", "pure", "real", "ref", "return",
    "scope", "shared", "short", "static", "struct", "super", "switch",
    "synchronized", "template", "this", "throw", "true", "try", "typeid",
    "typeof", "ubyte", "ucent", "uint", "ulong", "union", "unittest",
    "ushort", "version", "void", "wchar", "while", "with",
    "__FILE__", "__FILE_FULL_PATH__", "__FUNCTION__", "__LINE__",
    "__MODULE__", "__PRETTY_FUNCTION__", "__argTypes", "__gshared",
    "__parameters", "__rvalue", "__traits", "__vector",
    // The lexer of D gives a literal for each of these.
    "__DATE__", "__TIME__", "__TIMESTAMP__", "__VENDOR__", "__VERSION__",
];

// The number of each keyword, with a `_` after its spelling.
package(snakebite.frontends) mixin(() {
    // `auto`: each keyword adds to it.
    auto text = "enum Keyword : uint { ";
    foreach (keyword; keywords)
        text ~= keyword ~ "_, ";
    return text ~ "}";
}());


package(snakebite.frontends) struct Token {
    package(snakebite.frontends) enum Kind : ubyte {
        // The end of the text, and each token after a syntax error.
        end,
        // A character or a literal that is no token of D, or one that the
        // lexer does not have: see `Lexer.missing`.
        malformed,
        // A keyword is an identifier too: its number is less than the number
        // of keywords.
        identifier,
        // An identifier with a character that is not ASCII. The lexer does not
        // know which of these characters D permits.
        foreignIdentifier,
        integer,
        floating,
        character,
        string_,

        braceOpen, braceClose, parenOpen, parenClose, bracketOpen,
        bracketClose, semicolon, comma, colon, dot, range, ellipsis,
        question, dollar, at_, arrow,

        assign, addAssign, subtractAssign, multiplyAssign, divideAssign,
        moduloAssign, bitAndAssign, bitOrAssign, bitXorAssign,
        shiftLeftAssign, shiftRightAssign, unsignedShiftRightAssign,
        concatenateAssign, powerAssign,

        plus, minus, star, slash, percent, power, ampersand, pipe, caret,
        shiftLeft, shiftRight, unsignedShiftRight, tilde, bang, andAnd, orOr,
        increment, decrement,

        lessThan, lessOrEqual, greaterThan, greaterOrEqual, equal, notEqual,
    }

    package(snakebite.frontends) Kind kind;
    // The first byte and the byte after the last one.
    package(snakebite.frontends) uint start;
    package(snakebite.frontends) uint end;
    // The number of an identifier in `Identifiers`.
    package(snakebite.frontends) IdentifierNumber identifier;
    // The type and the value of an integer literal.
    package(snakebite.frontends)
        BasicType type;
    package(snakebite.frontends) ulong value;

    package(snakebite.frontends) bool isKeyword() const
        @safe @nogc nothrow pure
    {
        return kind == Kind.identifier && identifier.value < keywords.length;
    }

    // Which keyword this is, for a token that is one.
    package(snakebite.frontends) Keyword keyword() const
        @safe @nogc nothrow pure
    in (isKeyword)
    {
        return cast(Keyword) identifier.value;
    }

    package(snakebite.frontends) bool opEquals(in Keyword keyword) const
        @safe @nogc nothrow pure
    {
        return isKeyword && this.keyword == keyword;
    }

    package(snakebite.frontends) bool opEquals(in Kind kind) const
        @safe @nogc nothrow pure
    {
        return this.kind == kind;
    }

    // Whether this is an identifier that is not a keyword.
    package(snakebite.frontends) bool isName() const
        @safe @nogc nothrow pure
    {
        return kind == Kind.identifier && !isKeyword;
    }
}
