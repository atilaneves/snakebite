module snakebite.frontends.syntax.types;


private:


import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation:
    BasicType, makesContainerType, Node, Qualifiers, Representation;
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
        case ifloat_: return BasicType.ifloat_.nullable;
        case idouble_: return BasicType.idouble_.nullable;
        case ireal_: return BasicType.ireal_.nullable;
        case cfloat_: return BasicType.cfloat_.nullable;
        case cdouble_: return BasicType.cdouble_.nullable;
        case creal_: return BasicType.creal_.nullable;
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


// Whether a type comes after `new`.
package enum IsNew : bool {
    no,
    yes,
}


// A type, with each suffix. `Parser.wholeType` calls it.
package void type(ref Parser parser, in IsNew isNew) @safe {
    import snakebite.frontends.syntax.mixins: mixedPart;

    const first = parser.nextNode;
    if (hasBareQualifier(parser)) {
        const qualifier = qualifierOf(parser.token);
        const qualified = parser.open(Node.ofQualified(qualifier));
        parser.advance;
        if (isNew)
            parser.typeOfNew;
        else
            parser.wholeType;
        return parser.close(qualified);
    }

    const isName = parser.token.isName || parser.token == Token.Kind.dot;
    const isTypeof = parser.token == Keyword.typeof_;
    const isMixin = parser.token == Keyword.mixin_;
    if (isMixin)
        mixedPart(parser, /*canBeType*/ true);
    else if (isName || parser.token == Keyword.__traits_)
        parser.primaryOfType;
    else if (startsType(parser.token))
        basicPart(parser);
    else if (parser.token.isKeyword
            || parser.token == Token.Kind.foreignIdentifier)
        parser.missingAtToken("a type");
    else
        parser.fail;
    suffixes(parser, first, isName || isTypeof || isMixin, isNew);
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


// Stops at a declaration that starts with two qualifiers, as `const shared int
// a`: D does not permit all of these. Stops also at `const @a int b`.
package void stopAtTwoQualifiers(ref Parser parser) @safe {
    if (qualifierOf(parser.token) == Qualifiers.none)
        return;
    // `auto`: `next` moves it.
    auto lexer = parser.lexerAfterToken;
    const second = lexer.next;
    if (second == Token.Kind.at_ || second == Keyword.pure_
            || second == Keyword.nothrow_)
        parser.missing(attributeAfterQualifier);
    const hasTwo = qualifierOf(second) != Qualifiers.none
        && lexer.next != Token.Kind.parenOpen;
    if (hasTwo)
        parser.missing("a declaration with two qualifiers");
}


private enum attributeAfterQualifier = "an attribute after a qualifier";


// Refuses the qualifiers with no parentheses at the position when D reads them
// as attributes of a declaration and one is there two times, or also `const`
// and `immutable` are there.
package void checkQualifiers(ref Parser parser) @safe {
    enum contradiction = Qualifiers.const_ | Qualifiers.immutable_;

    // `auto`: `next` moves it.
    auto lexer = parser.lexerAfterToken;
    // `auto`: each token can add one.
    auto all = Qualifiers.none;
    // Not `auto`, which is `const` here: it goes to each qualifier.
    Token token = parser.token;
    while (true) {
        const qualifier = qualifierOf(token);
        token = lexer.next;
        if (qualifier != Qualifiers.none && token == Token.Kind.at_)
            parser.missing(attributeAfterQualifier);
        if (qualifier == Qualifiers.none || token == Token.Kind.parenOpen)
            return;
        if (all & qualifier)
            return parser.fail;
        all |= qualifier;
        if ((all & contradiction) == contradiction)
            return parser.fail;
    }
}


// `hasMembers` says whether a `.` can follow the type before them.
private void suffixes(
    ref Parser parser,
    in NodeIndex first,
    bool hasMembers,
    in IsNew isNew,
) @safe {
    import snakebite.frontends.syntax.functions:
        functionSuffix, startsFunctionType;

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
                // After `new` it is always an array.
                hasMembers =
                    hasMembers && kind == Node.Kind.index && !isNew;
                break;
            case dot:
                // `new int[3].length` is a member of the new value.
                if (!hasMembers && isNew)
                    return;
                if (!hasMembers)
                    return parser.fail;
                dotSuffix(parser, first);
                break;
            case bang:
                // `new int !is a` is a comparison, but `new A !is a` is an
                // error: D takes the `!` as the start of the arguments of `A`.
                if (isNew && !parser.isAfterBareName && startsNegation(parser))
                    return;
                instanceSuffix(parser, first);
                break;
            default:
                if (!startsFunctionType(parser.token))
                    return;
                parser.functionSuffix(first);
                hasMembers = false;
                break;
        }
    }
}


// Whether the `!` at the position is a part of `!is` or of `!in`.
package bool isComparison(ref Parser parser) @safe {
    const next = parser.peek;
    return next == Keyword.is_ || next == Keyword.in_;
}


package(snakebite.frontends) enum functionTypeMessage =
    "the type of a function";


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
// parses as one. The only other expressions there are `__traits` and a function
// literal.
package void aliased(ref Parser parser) @safe {
    import snakebite.frontends.syntax.functions: startsLiteral;
    import snakebite.frontends.syntax.restored: setUntilEnd;
    import std.typecons: nullable;

    if (parser.token == Keyword.__traits_ || startsLiteral(parser))
        return parser.wholeAssignment;
    if (parser.token == Token.Kind.at_)
        parser.missing("an attribute of an `alias`");
    const returnsRef = parser.accept(Keyword.ref_);
    const first = parser.nextNode;
    const outerOfType =
        parser.typeAttributes.setUntilEnd(parser.outerAttributes.nullable);
    parser.wholeType;
    if (parser.token == Token.Kind.parenOpen)
        parser.missing(functionTypeMessage);
    if (returnsRef && !parser.isInvalid)
        refReturnOfAlias(parser, first);
}


// The `ref` after the `=` applies to the first function suffix of each type.
// The function's return type and parameter types have no such attribute.
private void refReturnOfAlias(ref Parser parser, in NodeIndex first) @safe {
    const end = parser.after(first);
    // Not `auto`, which keeps the `const` of `first`.
    NodeIndex part = first;
    while (part != end) {
        const node = parser.node(part);
        if (node.kind == Node.Kind.functionType)
            parser.setNode(part, node.withRefReturn);
        part = node.kind == Node.Kind.qualified || node.kind.makesContainerType
            ? Representation.firstChild(part)
            : parser.after(part);
    }
}


// `[]`, `[a .. b]` or `[a]`. `readFirst` reads the `a`. `isInParentheses` says
// whether what is before it is in parentheses. Returns the kind of the node.
package Node.Kind bracketSuffix(alias readFirst = Parser.typeOrAssignment)(
    ref Parser parser,
    in NodeIndex first,
    in bool isInParentheses,
) @safe {
    parser.advance;
    // No type starts with a parenthesis: `(int)` is an expression for D.
    const isValueAsked = parser.token == Token.Kind.parenOpen;
    // `auto`: a `..` changes it.
    auto kind = Node.Kind.index;
    if (parser.token == Token.Kind.bracketClose) {
        kind = Node.Kind.slice;
        parser.absent;
        parser.absent;
    } else {
        const outer = parser.enterBrackets;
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
    parser.wrap(first, Node.ofBrackets(kind, isInExpression, isValueAsked));
    return kind;
}


package void dotSuffix(ref Parser parser, in NodeIndex first) @safe {
    parser.advance;
    if (parser.token.isKeyword)
        parser.missingAtToken("a property");
    parser.plainName;
    parser.wrap(first, Node.Kind.dot);
}


// Whether `token` is all of an argument of a template that has no parentheses
// around it. `__vector(T)` is one too.
package bool canBeSingleArgument(in Token token) @safe @nogc nothrow pure {
    if (!basicTypeOf(token).isNull || token.isObsolete)
        return true;
    if (!token.isKeyword)
        with (Token.Kind) switch (token.kind) {
            case identifier, foreignIdentifier, integer, floating, character,
                    string_:
                return true;
            default:
                return false;
        }
    with (Keyword) switch (token.keyword) {
        case __vector_, null_, true_, false_, this_, __FILE___,
                __FILE_FULL_PATH___, __FUNCTION___, __LINE___, __MODULE___,
                __PRETTY_FUNCTION___, __DATE___, __TIME___, __TIMESTAMP___,
                __VENDOR___, __VERSION___:
            return true;
        default:
            return false;
    }
}


// `!argument` or `!(argument, ...)`.
package void instanceSuffix(ref Parser parser, in NodeIndex first) @safe {
    if (!parser.isAfterBareName)
        return parser.fail;
    parser.advance;
    if (parser.accept(Token.Kind.parenOpen)) {
        while (parser.token != Token.Kind.parenClose && !parser.isInvalid) {
            parser.typeOrAssignment;
            if (parser.token != Token.Kind.parenClose)
                parser.expect(Token.Kind.comma);
        }
        parser.expect(Token.Kind.parenClose);
    } else if (canBeSingleArgument(parser.token))
        parser.singleArgument;
    else
        parser.fail;
    parser.endArguments;
    parser.wrap(first, Node.Kind.instance);
    // `a!b!c` is an error, but `a!b !is c` is not.
    if (parser.token == Token.Kind.bang && !startsNegation(parser))
        parser.fail;
}


// Whether the `!` at the position is the one of `!is` or `!in`.
private bool startsNegation(ref Parser parser) @safe {
    const next = parser.peek;
    return next == Keyword.is_ || next == Keyword.in_;
}
