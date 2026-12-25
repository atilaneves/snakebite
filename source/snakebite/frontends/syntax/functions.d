module snakebite.frontends.syntax.functions;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    BlockIndex, IdentifierNumber, NameIndex, NodeIndex;
import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation:
    Block, FunctionAttributes, Node, PassedAs, Template;
import snakebite.frontends.syntax.templates:
    addTemplate, constraint, finish, newSlot, templateBlock,
    templateParameters;
import snakebite.frontends.syntax.token: Keyword, Token;


// Reads a function of a module, with its attributes, up to the end of its
// body, which is only passed over. `node` is the node that the declaration is
// to get, and it is the next one.
package void functionDeclaration(ref Parser parser) @safe {
    const node = parser.open(Node.Kind.template_);
    const position = parser.token.start;
    FunctionAttributes attributes;
    const hasAttributes = readAttributes(parser, attributes);
    const typeStart = parser.token.start;
    const hasType =
        !parser.token.isName || parser.peek != Token.Kind.parenOpen;
    if (hasType) {
        if (!startsDeclaration(parser))
            return parser.fail;
        // The parameters are after the type, and it can use them.
        const type = parser.nextNode;
        parser.wholeType;
        parser.takeBack(type);
    } else if (!hasAttributes)
        return parser.fail;

    const name = parser.plainName;
    if (parser.isInvalid)
        return;
    with (Token.Kind) switch (parser.token.kind) {
        case parenOpen:
            break;
        case semicolon, assign, comma:
            parser.syntax.notImplementedAt(
                position,
                "a variable of a module",
            );
        case colon:
            parser.missing("a bit field");
        default:
            return parser.fail;
    }
    functionAfterName(parser, name, attributes, hasType, typeStart);
    parser.close(node);
}


// Stops at a token that can start only a declaration that this frontend does
// not have. Returns whether a function can start with the token.
private bool startsDeclaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: startsType;

    if (parser.token.isName || startsType(parser.token))
        return true;
    with (Token.Kind) switch (parser.token.kind) {
        case identifier, foreignIdentifier, at_, tilde, braceOpen, dot:
            parser.missingAtToken;
        default:
            return false;
    }
}


// The rest of the declaration of the function `name`, from its parameters on.
// The type that it returns is at the byte `typeStart` when it has one.
private void functionAfterName(
    ref Parser parser,
    in NameIndex name,
    in FunctionAttributes attributes,
    in bool hasType,
    in uint typeStart,
) @safe {
    // `auto`: `skipGroup` moves it.
    auto lexer = parser.lexerAfterToken;
    const isTemplate = parser.skipGroup(lexer)
        && lexer.next == Token.Kind.parenOpen;
    const form = isTemplate
        ? Template.Form.functionTemplate
        : Template.Form.function_;
    const template_ = addTemplate(parser, form, name);
    parser.add(Node.ofRecord(template_), parser.token.start);
    const outer = parser.templates.start(template_, /*isFunction*/ true);
    // `auto`: it gets what the text says. The names of the function go into
    // it at the end.
    Template record = parser.syntax.template_(template_);
    record.attributes = attributes;
    if (isTemplate)
        templateParameters(parser, record);
    else
        record.parameters = record.parametersEnd = parser.nextNode;

    record.type = parser.nextNode;
    if (hasType)
        parser.typeAt(typeStart);
    else
        parser.absent;
    if (isTemplate && !parser.isInvalid)
        bindTemplateParameters(parser, record.parameters);

    calledWith(parser, record);
    readAttributes(parser, record.attributes);
    if (isTemplate)
        constraint(parser, record);
    else {
        record.constraint = parser.nextNode;
        parser.absent;
    }
    record.block = functionBlock(parser);

    parser.syntax.templates[template_] = record;
    finish(parser);
    parser.templates.leave(outer);
}


// A parameter of a template can be used before its declaration, in another
// one.
private void bindTemplateParameters(ref Parser parser, in NodeIndex first)
    @safe
{
    import snakebite.frontends.syntax.templates: bindLaterNames;

    bindLaterNames(parser, first, parser.nextNode, /*depth*/ 0);
}


// The body of a function, which is only passed over, or none when there is a
// `;` in its place.
private BlockIndex functionBlock(ref Parser parser) @safe {
    with (Token.Kind) switch (parser.token.kind) {
        case braceOpen:
            return templateBlock(parser);
        case semicolon:
            parser.advance;
            return BlockIndex.init;
        case identifier, foreignIdentifier, arrow, at_, parenOpen:
            parser.missingAtToken;
        default:
            parser.fail;
            return BlockIndex.init;
    }
}


// The attributes at the position. Returns whether there is one.
private bool readAttributes(
    ref Parser parser,
    ref FunctionAttributes attributes,
) @safe {
    bool isAny;
    for (; readAttribute(parser, attributes); isAny = true) {}
    return isAny;
}


private bool readAttribute(
    ref Parser parser,
    ref FunctionAttributes attributes,
) @safe {
    if (parser.token == Token.Kind.at_)
        return readNamedAttribute(parser, attributes);
    if (!parser.token.isKeyword)
        return false;
    with (Keyword) switch (parser.token.keyword) {
        case pure_:
            attributes.isPure = true;
            break;
        case nothrow_:
            attributes.isNothrow = true;
            break;
        case ref_:
            attributes.isRef = true;
            break;
        case auto_:
            // `auto ref`, or a function with no type.
            attributes.isAuto = parser.peek == ref_;
            break;
        // Only a use from another scope reads the visibility, which the
        // skimmer has. `return` and `scope` have no effect on a function that
        // is not a member.
        case private_, public_, static_, return_, scope_:
            break;
        default:
            return false;
    }
    parser.advance;
    return true;
}


private bool readNamedAttribute(
    ref Parser parser,
    ref FunctionAttributes attributes,
) @safe {
    parser.advance;
    with (Identifiers.WellKnown) switch (parser.token.identifier.value) {
        case safe_.value:
            attributes.isSafe = true;
            break;
        case trusted_.value:
            attributes.isTrusted = true;
            break;
        case system_.value:
            attributes.isSystem = true;
            break;
        case nogc_.value:
            attributes.isNogc = true;
            break;
        // It has no effect on a call that is not an assignment.
        case property_.value:
            break;
        default:
            parser.missing("this attribute of a function");
    }
    parser.advance;
    return true;
}


// The parameters that a call gives an argument, with their parentheses.
private void calledWith(ref Parser parser, ref Template record) @safe {
    record.calledWith = parser.nextNode;
    parser.expect(Token.Kind.parenOpen);
    while (parser.token != Token.Kind.parenClose && !parser.isInvalid) {
        parameter(parser);
        ++record.numCalledWith;
        if (parser.token != Token.Kind.parenClose)
            parser.expect(Token.Kind.comma);
    }
    parser.expect(Token.Kind.parenClose);
    record.calledWithEnd = parser.nextNode;
}


private void parameter(ref Parser parser) @safe {
    import snakebite.frontends.syntax.representation: TemplateName;

    PassedAs passedAs;
    const parameter = parser.open(Node.Kind.parameter);
    while (readStorage(parser, passedAs)) {}

    if (parser.token.isKeyword || parser.token.isName)
        parser.wholeType;
    else if (parser.token == Token.Kind.foreignIdentifier
            || parser.token == Token.Kind.ellipsis
            || parser.token == Token.Kind.at_ || parser.token == Token.Kind.dot)
        parser.missingAtToken;
    else
        parser.fail;
    const start = parser.token.start;
    const identifier = parser.token.isName
        ? parser.identifier
        : IdentifierNumber.init;
    if (parser.token == Token.Kind.ellipsis
            || parser.token == Token.Kind.foreignIdentifier)
        parser.missingAtToken;
    if (parser.accept(Token.Kind.assign))
        parser.typeOrAssignment;
    else
        parser.absent;
    parser.close(parameter);
    if (parser.isInvalid)
        return;

    // Two parameters with one name are an error, and one can have the name of
    // a parameter of the template, which it then hides.
    if (!identifier.isNone && !parser.templates.ownSlotOf(identifier).isNone)
        parser.syntax.notImplementedAt(
            start,
            "two parameters of a function with one name",
        );
    const slot = newSlot(parser, identifier, TemplateName.Kind.other);
    parser.syntax.nodes[parameter].passedAs(passedAs, slot);
}


// Reads what is before the type of a parameter. Returns whether there was
// something.
private bool readStorage(ref Parser parser, ref PassedAs passedAs) @safe {
    if (!parser.token.isKeyword)
        return false;
    with (Keyword) switch (parser.token.keyword) {
        case ref_:
            passedAs.isRef = true;
            break;
        case auto_:
            if (parser.peek != ref_)
                parser.missing("`auto` before a parameter");
            passedAs.isAuto = true;
            break;
        // They only say where the address in an argument can go.
        case scope_, return_:
            break;
        case in_, out_, lazy_, final_, alias_, this_, static_:
            parser.missingAtToken;
        default:
            return false;
    }
    parser.advance;
    return true;
}


// Whether a function that is an expression starts at the position.
package bool startsLiteral(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: startsType;

    if (parser.token == Token.Kind.braceOpen)
        return true;
    if (parser.token == Keyword.ref_)
        return parser.peek == Token.Kind.parenOpen;
    if (parser.token != Token.Kind.parenOpen)
        return false;
    // `auto`: `next` and `skipGroup` move it.
    auto lexer = parser.lexerAfterToken;
    const first = lexer.next;
    const isPossible = first == Token.Kind.parenClose || first.isName
        || startsType(first) || first == Keyword.ref_
        || first == Keyword.scope_ || first == Keyword.return_
        || first == Keyword.auto_ || first == Keyword.in_
        || first == Keyword.out_ || first == Keyword.lazy_;
    if (!isPossible)
        return false;
    lexer = parser.lexerAfterToken;
    if (!parser.skipGroup(lexer))
        return false;
    const after = lexer.next;
    return after == Token.Kind.arrow || after == Token.Kind.braceOpen
        || after == Token.Kind.at_ || after == Keyword.pure_
        || after == Keyword.nothrow_;
}


// A function that is an expression. Nothing reads its text before a rule
// demands it: the text can use other names in each instance of the template
// around it.
package void functionLiteral(ref Parser parser) @safe {
    const start = parser.token.start;
    const template_ =
        addTemplate(parser, Template.Form.literal, /*name*/ NameIndex.init);
    parser.accept(Keyword.ref_);
    if (parser.token == Token.Kind.parenOpen) {
        // `auto`: `skipGroup` moves it.
        auto lexer = parser.lexerAfterToken;
        parser.skipGroup(lexer);
        parser.moveTo(lexer.position);
        FunctionAttributes attributes;
        readAttributes(parser, attributes);
    }
    if (parser.token == Token.Kind.arrow) {
        parser.advance;
        parser.skipExpression;
    } else
        parser.passBlock;
    if (parser.isInvalid)
        return;
    parser.syntax.templates[template_].block = parser.syntax.blocks.put(
        Block(Block.Kind.template_, start, parser.token.start),
    );
    parser.add(Node.ofLiteral(template_), start);
}


// The full text of the function literal that the text is in: its parameters
// and its body.
package void literalBody(ref Parser parser) @safe {
    // `auto`: it gets what the text says.
    auto syntax = parser.syntax;
    const template_ = parser.templates.position.template_;
    // `auto`: as `syntax`.
    Template record = syntax.template_(template_);
    record.parameters = record.parametersEnd = parser.nextNode;
    record.attributes.isRef = parser.accept(Keyword.ref_);
    if (parser.token == Token.Kind.parenOpen) {
        stopAtUntyped(parser);
        calledWith(parser, record);
        readAttributes(parser, record.attributes);
    } else
        record.calledWith = record.calledWithEnd = parser.nextNode;
    record.type = record.constraint = parser.nextNode;
    parser.absent;

    const body_ = parser.open(Node.Kind.compound);
    if (parser.accept(Token.Kind.arrow)) {
        const return_ = parser.open(Node.Kind.return_);
        parser.typeOrAssignment;
        parser.close(return_);
        // The text of the literal ends where its expression does.
        if (parser.token.start != syntax.blocks[record.block].textEnd)
            parser.fail;
    } else {
        parser.expect(Token.Kind.braceOpen);
        parser.statementsUntilClose;
    }
    parser.close(body_);
    syntax.templates[template_] = record;
    syntax.blocks[record.block].firstNode = body_;
}


// Stops at a parameter with no type, as in `(a) => a`: such a literal is a
// template.
private void stopAtUntyped(ref Parser parser) @safe {
    // `auto`: `next` moves it.
    auto lexer = parser.lexerAfterToken;
    if (!lexer.next.isName)
        return;
    const after = lexer.next;
    if (after == Token.Kind.comma || after == Token.Kind.parenClose)
        parser.missing("a function literal with a parameter with no type");
}
