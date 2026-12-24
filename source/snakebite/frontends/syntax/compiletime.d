module snakebite.frontends.syntax.compiletime;


private:


import snakebite.frontends.syntax.parser: Parser, Validity;
import snakebite.frontends.syntax.representation:
    Node, Operator, TypeKeyword;
import snakebite.frontends.syntax.token: Keyword, Token;


package void traitsExpression(ref Parser parser) @safe {
    const traits = parser.open(Node.Kind.traits);
    parser.advance;
    parser.expect(Token.Kind.parenOpen);
    const position = parser.token.start;
    const name = parser.syntax.nameOf(parser.name);
    parser.add(Node.Kind.name, /*small*/ 1, name, position);
    while (parser.accept(Token.Kind.comma)) {
        if (parser.token == Token.Kind.parenClose)
            break;
        parser.assignmentOrType;
    }
    parser.expect(Token.Kind.parenClose);
    parser.close(traits);
}


// `is(T)`, `is(T name == U, parameters...)` and the forms between them.
package void isExpression(ref Parser parser) @safe {
    import snakebite.frontends.syntax.templates: bindUses, matchedSlot;
    import snakebite.frontends.syntax.types: type;

    const is_ = parser.open(Node.Kind.is_, Operator.none);
    parser.advance;
    parser.expect(Token.Kind.parenOpen);
    type(parser);

    if (parser.token.isName) {
        const position = parser.token.start;
        const nameIndex = parser.syntax.nameOf(parser.name);
        const slot = matchedSlot(parser, parser.syntax.names[nameIndex]);
        const pattern = parser.nextNode;
        parser.add(Node.Kind.slot, slot, nameIndex, position);
        specification(parser, is_);
        bindUses(parser, pattern, parser.syntax.names[nameIndex], slot);
    } else {
        parser.absent;
        specification(parser, is_);
    }
    parser.expect(Token.Kind.parenClose);
    parser.close(is_);
}


// What the type is compared with, and the parameters. The operator goes to the
// node `is_`.
private void specification(ref Parser parser, in uint is_) @safe {
    import snakebite.frontends.syntax.templates: matchedSlot, parameters;
    import snakebite.frontends.syntax.types: type;

    const isEqual = parser.accept(Token.Kind.equal);
    if (!isEqual && !parser.accept(Token.Kind.colon))
        return parser.absent;
    if (isEqual)
        parser.syntax.nodes[is_].small = Operator.equal;

    const pattern = parser.nextNode;
    TypeKeyword keyword;
    if (isEqual && typeKeywordOf(parser, keyword)) {
        parser.add(
            Node.Kind.typeKeyword, keyword, 0, parser.token.start);
        parser.advance;
    } else
        type(parser);
    if (!parser.accept(Token.Kind.comma))
        return;

    parameters!matchedSlot(parser);
    // A use in the pattern comes before the declaration of the name.
    for (uint node = parser.syntax.after(pattern);
            node < parser.nextNode && parser.validity == Validity.valid;
            node = parser.syntax.after(node))
        bindParameter(parser, pattern, node);
}


private void bindParameter(
    ref Parser parser, in uint pattern, in uint parameter,
) @safe {
    import snakebite.frontends.syntax.representation:
        ParameterUse;
    import snakebite.frontends.syntax.templates: bindUses;

    const slot = ParameterUse(parser.syntax.nodes[parameter]).slot;
    bindUses(parser, pattern, parser.templates.identifierOf(slot), slot);
}


// Whether the token is a keyword that `is()` compares a type with. A
// qualifier is one only when no type follows it.
private bool typeKeywordOf(ref Parser parser, out TypeKeyword keyword) @safe {
    if (!parser.token.isKeyword)
        return false;
    with (Keyword) switch (parser.token.identifier) {
        case struct_: keyword = TypeKeyword.struct_; return true;
        case union_: keyword = TypeKeyword.union_; return true;
        case class_: keyword = TypeKeyword.class_; return true;
        case interface_: keyword = TypeKeyword.interface_; return true;
        case enum_: keyword = TypeKeyword.enum_; return true;
        case function_: keyword = TypeKeyword.function_; return true;
        case delegate_: keyword = TypeKeyword.delegate_; return true;
        case return_: keyword = TypeKeyword.return_; return true;
        case super_: keyword = TypeKeyword.super_; return true;
        case module_: keyword = TypeKeyword.module_; return true;
        case package_: keyword = TypeKeyword.package_; return true;
        case __parameters_: keyword = TypeKeyword.parameters; return true;
        case const_: keyword = TypeKeyword.const_; break;
        case immutable_: keyword = TypeKeyword.immutable_; break;
        case shared_: keyword = TypeKeyword.shared_; break;
        case inout_: keyword = TypeKeyword.inout_; break;
        case __vector_: keyword = TypeKeyword.vector; break;
        default: return false;
    }
    const next = parser.peek;
    return next == Token.Kind.parenClose || next == Token.Kind.comma;
}
