module snakebite.frontends.syntax.compiletime;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation:
    Node, Operator, SlotUse, TypeKeyword;
import snakebite.frontends.syntax.token: Keyword, Token;


package void traitsExpression(ref Parser parser) @safe {
    const traits = parser.open(Node.Kind.traits);
    parser.advance;
    parser.expect(Token.Kind.parenOpen);
    // With no name here, it is the number of no identifier.
    const name = parser.token.identifier;
    parser.plainName;
    const isTrial = name == Identifiers.WellKnown.compiles_;
    const isComparison = name == Identifiers.WellKnown.isSame_;
    while (parser.accept(Token.Kind.comma)) {
        if (parser.token == Token.Kind.parenClose)
            break;
        const isInParentheses = parser.token == Token.Kind.parenOpen;
        const argument = parser.nextNode;
        if (isTrial)
            parser.compilesOperand;
        else
            parser.typeOrAssignment;
        // For D it is then an expression, and not the thing that it names.
        // The nodes have no parentheses.
        const isLoneName = isInParentheses
            && parser.nextNode.value == argument.value + 1;
        if (isComparison && isLoneName)
            parser.missing(
                "`__traits(isSame)` of an expression in parentheses",
            );
    }
    parser.expect(Token.Kind.parenClose);
    parser.close(traits);
}


// `is(T)`, `is(T name == U, parameters...)` and the forms between them.
package void isExpression(ref Parser parser) @safe {
    import snakebite.frontends.syntax.templates: bindUses, matchedSlot;

    const is_ = parser.open(Node.Kind.is_);
    parser.advance;
    parser.expect(Token.Kind.parenOpen);
    parser.wholeType;

    if (parser.token.isName) {
        const position = parser.token.start;
        stopInTrial(parser);
        // D refuses most of them, and permits some for an `enum`.
        if (!parser.isInCondition)
            parser.missing("an `is()` with a name that is not in a condition");
        const identifier = parser.identifier;
        const use = SlotUse(/*depth*/ 0, matchedSlot(parser, identifier));
        const name = parser.nameOf(identifier);
        parser.add(Node.ofSlot(use, name), position);
        const pattern = parser.nextNode;
        specification(parser, is_);
        if (!parser.isInvalid)
            bindUses(parser, pattern, identifier, use.slot);
    } else {
        parser.absent;
        specification(parser, is_);
    }
    parser.expect(Token.Kind.parenClose);
    parser.close(is_);
}


// Stops at an `is()` that declares a name in an operand of `typeof` or of
// `__traits(compiles)`: dmd reads such an operand two times, and refuses the
// second declaration of the name.
private void stopInTrial(ref Parser parser) @safe {
    if (parser.isInTrial)
        parser.missing("an `is()` in `typeof` that declares a name");
}


// What the type is compared with, and the parameters. The operator goes to the
// node `is_`.
private void specification(ref Parser parser, in NodeIndex is_) @safe {
    import snakebite.frontends.syntax.templates: matchedSlot, parameters;

    const isEqual = parser.accept(Token.Kind.equal);
    if (!isEqual && !parser.accept(Token.Kind.colon))
        return parser.absent;
    if (isEqual)
        parser.setIsOperator(is_, Operator.equal);

    const pattern = parser.nextNode;
    const keyword = typeKeywordOf(parser.token);
    if (isEqual && !keyword.isNull && isAlone(parser)) {
        parser.add(Node.ofTypeKeyword(keyword.get), parser.token.start);
        // D permits no parameters after a keyword.
        return parser.advance;
    }
    parser.wholeType;
    if (!parser.accept(Token.Kind.comma))
        return;

    stopInTrial(parser);
    const first = parser.nextNode;
    parameters!matchedSlot(parser);
    // A use in the pattern comes before the declaration of the name.
    // Not `auto`, which is `const` here: it goes over the parameters.
    NodeIndex parameter = first;
    while (!parser.isInvalid && parameter != parser.nextNode) {
        bindParameter(parser, pattern, parameter);
        parameter = parser.after(parameter);
    }
}


private void bindParameter(
    ref Parser parser,
    in NodeIndex pattern,
    in NodeIndex parameter,
) @safe {
    import snakebite.frontends.syntax.templates: bindUses;

    const slot = parser.node(parameter).parameterUse.slot;
    bindUses(parser, pattern, parser.identifierOf(slot), slot);
}


// Whether the keyword at the position, a qualifier or `__vector`, is what
// `is()` compares with: then no type follows it.
private bool isAlone(ref Parser parser) @safe {
    const next = parser.peek;
    return next == Token.Kind.parenClose || next == Token.Kind.comma;
}


// What `is()` compares a type with when the keyword `token` is alone.
private imported!"std.typecons".Nullable!TypeKeyword typeKeywordOf(
    in Token token,
) @safe @nogc nothrow pure {
    import std.typecons: nullable, Nullable;

    if (!token.isKeyword)
        return Nullable!TypeKeyword.init;
    with (Keyword) switch (token.keyword) {
        case struct_: return TypeKeyword.struct_.nullable;
        case union_: return TypeKeyword.union_.nullable;
        case class_: return TypeKeyword.class_.nullable;
        case interface_: return TypeKeyword.interface_.nullable;
        case enum_: return TypeKeyword.enum_.nullable;
        case function_: return TypeKeyword.function_.nullable;
        case delegate_: return TypeKeyword.delegate_.nullable;
        case return_: return TypeKeyword.return_.nullable;
        case super_: return TypeKeyword.super_.nullable;
        case module_: return TypeKeyword.module_.nullable;
        case package_: return TypeKeyword.package_.nullable;
        case __parameters_: return TypeKeyword.parameters.nullable;
        case const_: return TypeKeyword.const_.nullable;
        case immutable_: return TypeKeyword.immutable_.nullable;
        case shared_: return TypeKeyword.shared_.nullable;
        case inout_: return TypeKeyword.inout_.nullable;
        case __vector_: return TypeKeyword.vector.nullable;
        default: return Nullable!TypeKeyword.init;
    }
}
