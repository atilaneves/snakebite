module snakebite.frontends.syntax.loops;


private:


import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation:
    ForeachUse, Node, TemplateName;
import snakebite.frontends.syntax.token: Keyword, Token;


// `foreach (a, b; c) statement`, or a loop over `c .. d`, at the keyword.
package void foreachStatement(ref Parser parser) @safe {
    const loop = parser.open(Node.Kind.foreach_);
    const isReverse = parser.token == Keyword.foreach_reverse_;
    const outer = parser.enterBlock;
    parser.advance;
    parser.expect(Token.Kind.parenOpen);
    const form = parser.nextNode;
    parser.add(
        Node.ofForeach(ForeachUse.init, /*slotsEnd*/ 0),
        parser.token.start,
    );
    const first = loopVariable(parser);
    // `auto`: there can be one.
    auto second = LoopVariable.init;
    if (parser.accept(Token.Kind.comma))
        second = loopVariable(parser);
    else
        parser.absent;
    if (parser.token == Token.Kind.comma)
        parser.missing("a `foreach` with more than two variables");
    parser.expect(Token.Kind.semicolon);
    parser.wholeExpression;
    const isRange = parser.accept(Token.Kind.range);
    if (isRange) {
        // D has one variable here.
        if (!second.node.isNone)
            return parser.fail;
        parser.wholeExpression;
    } else
        parser.absent;
    parser.expect(Token.Kind.parenClose);
    if (parser.isInvalid)
        return;
    // What the loop goes over does not see its variables.
    const kind = isRange
        ? TemplateName.Kind.numbered
        : TemplateName.Kind.loopVariable;
    declare(parser, first, kind);
    if (!second.node.isNone)
        declare(parser, second, kind);
    parser.bodyOfLoop;
    const use =
        ForeachUse(hasIndex: !second.node.isNone, isReverse: isReverse);
    parser.setNode(
        form,
        Node.ofForeach(use, parser.templatePosition.numSlots),
    );
    parser.leaveBlock(outer);
    parser.close(loop);
}


private struct LoopVariable {
    private NodeIndex node;
    private IdentifierNumber name;
    private bool isRef;
}


private LoopVariable loopVariable(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: qualifierOf;

    const token = parser.token;
    if (token == Keyword.alias_ || token == Keyword.enum_
            || token == Keyword.scope_ || token == Keyword.auto_)
        parser.missing("this form of a variable of a `foreach`");
    LoopVariable result;
    result.node = parser.open(Node.Kind.parameter);
    result.isRef = parser.accept(Keyword.ref_);
    if (endsAfterName(parser.token, parser.peek))
        parser.absent;
    else if (isOnlyQualifier(parser)) {
        const qualifier = qualifierOf(parser.token);
        const type = parser.open(Node.ofQualified(qualifier));
        parser.advance;
        if (parser.accept(Keyword.ref_)) {
            if (result.isRef)
                parser.fail;
            result.isRef = true;
        }
        parser.absent;
        parser.close(type);
    } else
        parser.wholeType;
    parser.absent;
    result.name = parser.identifier;
    parser.close(result.node);
    return result;
}


// Whether the text is `const a` or `const ref a`, with no type.
private bool isOnlyQualifier(ref Parser parser) @safe {
    import snakebite.frontends.syntax.representation: Qualifiers;
    import snakebite.frontends.syntax.types: qualifierOf;

    if (qualifierOf(parser.token) == Qualifiers.none)
        return false;
    // `auto`: `next` moves it.
    auto lexer = parser.lexerAfterToken;
    // `auto`: the name can be after `ref`.
    auto name = lexer.next;
    if (name == Keyword.ref_)
        name = lexer.next;
    return endsAfterName(name, lexer.next);
}


// Whether `name` is the name of a variable with no type, when `next` is after
// it.
private bool endsAfterName(in Token name, in Token next)
    @safe @nogc nothrow pure
{
    return name.isName
        && (next == Token.Kind.comma || next == Token.Kind.semicolon);
}


// Gives `variable` its slot.
private void declare(
    ref Parser parser,
    in LoopVariable variable,
    in TemplateName.Kind kind,
) @safe {
    import snakebite.frontends.syntax.representation: PassedAs;
    import snakebite.frontends.syntax.templates: declaredSlot;

    const slot = declaredSlot(parser, variable.name, kind);
    if (parser.isInvalid)
        return;
    // `auto`: it gets what the text says.
    auto node = parser.node(variable.node);
    node.passedAs(PassedAs(isRef: variable.isRef), slot);
    parser.setNode(variable.node, node);
}
