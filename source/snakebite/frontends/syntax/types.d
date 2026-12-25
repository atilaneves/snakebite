module snakebite.frontends.syntax.types;


private:


import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation:
    BasicType, Node, Qualifiers;
import snakebite.frontends.syntax.token: Keyword, Token;


// Whether `token` starts a type and no expression.
package bool startsType(in Token token) @safe @nogc nothrow pure {
    return !basicTypeOf(token).isNull || qualifierOf(token) != Qualifiers.none
        || token == Keyword.typeof_ || token == Keyword.__vector_
        || isObsolete(token);
}


private bool isObsolete(in Token token) @safe @nogc nothrow pure {
    return token == Keyword.cent_ || token == Keyword.ucent_;
}


// The `BasicType` that `token` names, when it is the keyword of one.
package imported!"std.typecons".Nullable!BasicType basicTypeOf(
    in Token token,
) @safe @nogc nothrow pure {
    import std.typecons: nullable, Nullable;

    if (!token.isKeyword)
        return Nullable!BasicType.init;
    with (Keyword) switch (token.keyword) {
        case void_: return BasicType.void_.nullable;
        case bool_: return BasicType.bool_.nullable;
        case byte_: return BasicType.byte_.nullable;
        case ubyte_: return BasicType.ubyte_.nullable;
        case short_: return BasicType.short_.nullable;
        case ushort_: return BasicType.ushort_.nullable;
        case int_: return BasicType.int_.nullable;
        case uint_: return BasicType.uint_.nullable;
        case long_: return BasicType.long_.nullable;
        case ulong_: return BasicType.ulong_.nullable;
        case char_: return BasicType.char_.nullable;
        case wchar_: return BasicType.wchar_.nullable;
        case dchar_: return BasicType.dchar_.nullable;
        case float_: return BasicType.float_.nullable;
        case double_: return BasicType.double_.nullable;
        case real_: return BasicType.real_.nullable;
        default: return Nullable!BasicType.init;
    }
}


package Qualifiers qualifierOf(in Token token) @safe @nogc nothrow pure {
    if (!token.isKeyword)
        return Qualifiers.none;
    with (Keyword) switch (token.keyword) {
        case const_: return Qualifiers.const_;
        case immutable_: return Qualifiers.immutable_;
        case shared_: return Qualifiers.shared_;
        case inout_: return Qualifiers.inout_;
        default: return Qualifiers.none;
    }
}


// A type, with each suffix. `Parser.wholeType` calls it.
package void type(ref Parser parser) @safe {
    const first = parser.nextNode;
    if (hasBareQualifier(parser)) {
        const qualifier = qualifierOf(parser.token);
        const qualified = parser.open(Node.ofQualified(qualifier));
        parser.advance;
        parser.wholeType;
        return parser.close(qualified);
    }

    const isName = parser.token.isName || parser.token == Token.Kind.dot;
    const isTypeof = parser.token == Keyword.typeof_;
    if (isName || parser.token == Keyword.__traits_)
        parser.primaryOfType;
    else if (startsType(parser.token))
        basicPart(parser);
    else if (parser.token.isKeyword
            || parser.token == Token.Kind.foreignIdentifier)
        parser.missingAtToken("a type");
    else
        parser.fail;
    suffixes(parser, first, isName, isName || isTypeof);
}


// Whether a qualifier with no parentheses after it is at the position, as in
// `const int`.
package bool hasBareQualifier(ref Parser parser) @safe {
    return qualifierOf(parser.token) != Qualifiers.none
        && parser.peek != Token.Kind.parenOpen;
}


// The `*` and the `[a]` after a basic type. The nodes of the type start at
// `first`. Returns whether the last one is an `[a]`.
package bool basicSuffixes(ref Parser parser, in NodeIndex first) @safe {
    // `auto`: it is the kind of the last suffix.
    auto kind = Node.Kind.basicType;
    while (true) {
        if (parser.token == Token.Kind.star) {
            pointerSuffix(parser, first);
            kind = Node.Kind.pointer;
        } else if (parser.token == Token.Kind.bracketOpen)
            kind = bracketSuffix(parser, first, /*isInParentheses*/ false);
        else
            return kind == Node.Kind.index;
    }
}


// `isAfterName` says whether the type before them ends with a name: only then
// can a `!` follow. `hasMembers` says whether a `.` can follow.
private void suffixes(
    ref Parser parser,
    in NodeIndex first,
    bool isAfterName,
    bool hasMembers,
) @safe {
    while (true) {
        with (Token.Kind) switch (parser.token.kind) {
            case star:
                pointerSuffix(parser, first);
                hasMembers = false;
                break;
            case bracketOpen:
                const kind =
                    bracketSuffix(parser, first, /*isInParentheses*/ false);
                // It can be an item of a sequence, but `a[]` is an array.
                hasMembers = hasMembers && kind == Node.Kind.index;
                break;
            case dot:
                if (!hasMembers)
                    return parser.fail;
                dotSuffix(parser, first);
                isAfterName = true;
                continue;
            case bang:
                if (!isAfterName)
                    return parser.fail;
                instanceSuffix(parser, first);
                break;
            default:
                if (parser.token == Keyword.function_
                        || parser.token == Keyword.delegate_)
                    parser.missing("the type of a function");
                return;
        }
        isAfterName = false;
    }
}


// The part of a type that a keyword starts, with no suffix.
package void basicPart(ref Parser parser) @safe {
    const token = parser.token;
    const basic = basicTypeOf(token);
    if (!basic.isNull || isObsolete(token)) {
        const node = basic.isNull
            ? Node.ofKind(Node.Kind.obsoleteType)
            : Node.ofType(basic.get);
        parser.add(node, token.start);
        return parser.advance;
    }
    if (token == Keyword.typeof_)
        return typeofPart(parser);

    const qualifier = qualifierOf(token);
    const isVector = qualifier == Qualifiers.none;
    const parent = isVector
        ? parser.open(Node.Kind.vector)
        : parser.open(Node.ofQualified(qualifier));
    parser.advance;
    // `const T`, where an expression can be too.
    const hasParentheses = isVector || parser.token == Token.Kind.parenOpen;
    if (hasParentheses)
        parser.expect(Token.Kind.parenOpen);
    parser.wholeType;
    if (hasParentheses)
        parser.expect(Token.Kind.parenClose);
    parser.close(parent);
}


private void typeofPart(ref Parser parser) @safe {
    const typeof_ = parser.open(Node.Kind.typeof_);
    parser.advance;
    parser.expect(Token.Kind.parenOpen);
    if (parser.token == Keyword.return_)
        parser.missing("`typeof(return)`");
    parser.typeofOperand;
    parser.expect(Token.Kind.parenClose);
    parser.close(typeof_);
}


// The suffixes. The nodes of what is before one start at `first`.

package void pointerSuffix(ref Parser parser, in NodeIndex first) @safe {
    parser.advance;
    parser.wrap(first, Node.Kind.pointer);
}


// What an `alias` declaration gives a name to: a type, or something that dmd
// parses as one. An expression is possible only as a function.
package void aliased(ref Parser parser) @safe {
    if (parser.token == Token.Kind.braceOpen)
        return parser.typeOrAssignment;
    if (parser.token == Token.Kind.parenOpen || parser.peek == Token.Kind.arrow)
        return functionLiteralWithParameters(parser);
    parser.wholeType;
    if (parser.token == Token.Kind.parenOpen)
        parser.missing("the type of a function");
}


// A function literal starts with the token at the position, or the text is not
// valid.
private void functionLiteralWithParameters(ref Parser parser) @safe {
    // `auto`: the loop moves it.
    auto lexer = parser.lexerAfterToken;
    // Not `auto`, which is `const` here: it goes to each token.
    Token next = parser.token;
    uint numOpen;
    do {
        numOpen += next == Token.Kind.parenOpen;
        numOpen -= next == Token.Kind.parenClose;
        next = lexer.next;
    } while (numOpen != 0 && next != Token.Kind.end);
    const isFunction = next == Token.Kind.arrow
        || next == Token.Kind.braceOpen || next == Token.Kind.at_
        || next.isKeyword;
    if (isFunction)
        parser.missing("a function literal with parameters");
    parser.fail;
}


// `[]`, `[a .. b]` or `[a]`. `readFirst` reads the `a`. `isInParentheses` says
// whether what is before it is in parentheses. Returns the kind of the node.
package Node.Kind bracketSuffix(alias readFirst = Parser.typeOrAssignment)(
    ref Parser parser,
    in NodeIndex first,
    in bool isInParentheses,
) @safe {
    parser.advance;
    // `auto`: a `..` changes it.
    auto kind = Node.Kind.index;
    if (parser.token == Token.Kind.bracketClose) {
        kind = Node.Kind.slice;
        parser.absent;
        parser.absent;
    } else {
        __traits(child, parser, readFirst);
        if (parser.accept(Token.Kind.range)) {
            kind = Node.Kind.slice;
            parser.wholeAssignment;
        }
        if (parser.token == Token.Kind.comma)
            parser.missing("an index with more than one part");
    }
    parser.expect(Token.Kind.bracketClose);
    // `(a)[b]` and `a[b].c` are no types.
    const isInExpression =
        isInParentheses || parser.token == Token.Kind.dot;
    parser.wrap(first, Node.ofBrackets(kind, isInExpression));
    return kind;
}


package void dotSuffix(ref Parser parser, in NodeIndex first) @safe {
    parser.advance;
    if (parser.token.isKeyword)
        parser.missingAtToken("a property");
    parser.plainName;
    parser.wrap(first, Node.Kind.dot);
}


// `!argument` or `!(argument, ...)`.
package void instanceSuffix(ref Parser parser, in NodeIndex first) @safe {
    parser.advance;
    if (parser.accept(Token.Kind.parenOpen)) {
        while (parser.token != Token.Kind.parenClose && !parser.isInvalid) {
            parser.typeOrAssignment;
            if (parser.token != Token.Kind.parenClose)
                parser.expect(Token.Kind.comma);
        }
        parser.expect(Token.Kind.parenClose);
    } else
        parser.singleArgument;
    parser.wrap(first, Node.Kind.instance);
    // `a!b!c` is an error, but `a!b !is c` is not.
    if (parser.token == Token.Kind.bang) {
        const next = parser.peek;
        if (next != Keyword.is_ && next != Keyword.in_)
            parser.fail;
    }
}
