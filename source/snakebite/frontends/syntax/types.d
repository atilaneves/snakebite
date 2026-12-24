module snakebite.frontends.syntax.types;


private:


import snakebite.frontends.syntax.parser: Parser, Validity;
import snakebite.frontends.syntax.representation:
    BasicType, Node, Qualifiers;
import snakebite.frontends.syntax.token: Keyword, Token;


// Whether the token `token` starts a type and no expression.
package bool startsType(in Token token) @safe @nogc nothrow pure {
    BasicType basic;
    return basicTypeOf(token, basic) || qualifierOf(token) != Qualifiers.none
        || token == Keyword.typeof_ || token == Keyword.__vector_
        || isObsolete(token);
}


private bool isObsolete(in Token token) @safe @nogc nothrow pure {
    return token == Keyword.cent_ || token == Keyword.ucent_;
}


private bool basicTypeOf(in Token token, out BasicType type)
    @safe @nogc nothrow pure
{
    if (!token.isKeyword)
        return false;
    with (Keyword) with (BasicType) switch (token.identifier) {
        case Keyword.void_: type = BasicType.void_; break;
        case Keyword.bool_: type = BasicType.bool_; break;
        case Keyword.byte_: type = BasicType.byte_; break;
        case Keyword.ubyte_: type = BasicType.ubyte_; break;
        case Keyword.short_: type = BasicType.short_; break;
        case Keyword.ushort_: type = BasicType.ushort_; break;
        case Keyword.int_: type = BasicType.int_; break;
        case Keyword.uint_: type = BasicType.uint_; break;
        case Keyword.long_: type = BasicType.long_; break;
        case Keyword.ulong_: type = BasicType.ulong_; break;
        case Keyword.char_: type = BasicType.char_; break;
        case Keyword.wchar_: type = BasicType.wchar_; break;
        case Keyword.dchar_: type = BasicType.dchar_; break;
        case Keyword.float_: type = BasicType.float_; break;
        case Keyword.double_: type = BasicType.double_; break;
        case Keyword.real_: type = BasicType.real_; break;
        default: return false;
    }
    return true;
}


private Qualifiers qualifierOf(in Token token) @safe @nogc nothrow pure {
    if (!token.isKeyword)
        return Qualifiers.none;
    with (Keyword) switch (token.identifier) {
        case const_: return Qualifiers.const_;
        case immutable_: return Qualifiers.immutable_;
        case shared_: return Qualifiers.shared_;
        case inout_: return Qualifiers.inout_;
        default: return Qualifiers.none;
    }
}


// A type, with each suffix.
package void type(ref Parser parser) @safe {
    const first = parser.nextNode;
    const qualifier = qualifierOf(parser.token);
    if (qualifier != Qualifiers.none
            && parser.peek != Token.Kind.parenOpen) {
        const qualified = parser.open(Node.Kind.qualified, qualifier);
        parser.advance;
        type(parser);
        return parser.close(qualified);
    }

    if (parser.token.isName || parser.token == Token.Kind.dot)
        nameOfType(parser);
    else if (startsType(parser.token))
        basicPart(parser);
    else if (parser.token.isKeyword
            || parser.token == Token.Kind.foreignIdentifier)
        parser.missingAtToken;
    else
        parser.fail;
    suffixes(parser, first);
}


private void suffixes(ref Parser parser, in uint first) @safe {
    while (true) {
        with (Token.Kind) switch (parser.token.kind) {
            case star:
                pointerSuffix(parser, first);
                break;
            case bracketOpen:
                bracketSuffix(parser, first);
                break;
            case dot:
                dotSuffix(parser, first);
                break;
            case bang:
                instanceSuffix(parser, first);
                break;
            default:
                if (parser.token == Keyword.function_
                        || parser.token == Keyword.delegate_)
                    parser.missing("the type of a function");
                return;
        }
    }
}


private void nameOfType(ref Parser parser) @safe {
    import snakebite.frontends.syntax.templates: addName;

    const position = parser.token.start;
    if (parser.token.isName)
        return addName(parser, parser.name, position);
    const scope_ = parser.open(Node.Kind.moduleScope);
    parser.advance;
    addPlainName(parser);
    parser.close(scope_);
}


// A name that is looked up in what is before it.
private void addPlainName(ref Parser parser) @safe {
    const position = parser.token.start;
    const name = parser.syntax.nameOf(parser.name);
    parser.add(Node.Kind.name, /*small*/ 1, name, position);
}


// The part of a type that a keyword starts, with no suffix.
package void basicPart(ref Parser parser) @safe {
    const token = parser.token;
    BasicType basic;
    if (basicTypeOf(token, basic)) {
        parser.add(Node.Kind.basicType, basic, 0, token.start);
        return parser.advance;
    }
    if (isObsolete(token)) {
        parser.add(Node.Kind.obsoleteType, 0, 0, token.start);
        return parser.advance;
    }

    const isTypeof = token == Keyword.typeof_;
    const kind = isTypeof ? Node.Kind.typeof_
        : token == Keyword.__vector_ ? Node.Kind.vector : Node.Kind.qualified;
    const parent = parser.open(kind, qualifierOf(token));
    parser.advance;
    if (kind == Node.Kind.qualified && parser.token != Token.Kind.parenOpen) {
        // `const T`, where an expression can be too.
        type(parser);
        return parser.close(parent);
    }
    parser.expect(Token.Kind.parenOpen);
    if (!isTypeof)
        type(parser);
    else if (parser.token == Keyword.return_)
        parser.missing("`typeof(return)`");
    else
        parser.expression;
    parser.expect(Token.Kind.parenClose);
    parser.close(parent);
}


// The suffixes. The nodes of what is before one start at `first`.

package void pointerSuffix(ref Parser parser, in uint first) @safe {
    parser.wrap(first, Node.Kind.pointer);
    parser.advance;
    parser.close(first);
    if (parser.token == Token.Kind.bracketOpen)
        parser.postfixes(first);
}


// `[]`, `[a .. b]` or `[a]`.
package void bracketSuffix(ref Parser parser, in uint first) @safe {
    parser.wrap(first, Node.Kind.index);
    parser.advance;
    if (parser.token == Token.Kind.bracketClose) {
        parser.syntax.nodes[first].kind = Node.Kind.slice;
        parser.absent;
        parser.absent;
    } else {
        parser.assignmentOrType;
        if (parser.accept(Token.Kind.range)) {
            parser.syntax.nodes[first].kind = Node.Kind.slice;
            parser.assignmentOrType;
        }
        if (parser.token == Token.Kind.comma)
            parser.missing("an index with more than one part");
    }
    parser.expect(Token.Kind.bracketClose);
    parser.close(first);
}


package void dotSuffix(ref Parser parser, in uint first) @safe {
    parser.wrap(first, Node.Kind.dot);
    parser.advance;
    if (parser.token.isKeyword)
        parser.missingAtToken;
    addPlainName(parser);
    parser.close(first);
}


// `!argument` or `!(argument, ...)`.
package void instanceSuffix(ref Parser parser, in uint first) @safe {
    parser.wrap(first, Node.Kind.instance);
    parser.advance;
    if (parser.accept(Token.Kind.parenOpen)) {
        while (parser.token != Token.Kind.parenClose) {
            parser.assignmentOrType;
            if (parser.token != Token.Kind.parenClose)
                parser.expect(Token.Kind.comma);
            if (parser.validity == Validity.invalid)
                return;
        }
        parser.advance;
    } else
        parser.singleArgument;
    parser.close(first);
}
