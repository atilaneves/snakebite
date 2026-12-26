module snakebite.frontends.syntax.mixins;


private:


import snakebite.frontends.syntax.numbers:
    IdentifierNumber, NameIndex, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.parser: Parser, Validity;
import snakebite.frontends.syntax.representation:
    Block, Extent, Node, Template;
import snakebite.frontends.syntax.templates: newSlot;
import snakebite.frontends.syntax.token: Keyword, Token;


// The `mixin(...)` at the position, which is a part of an expression or of a
// type.
package void mixedPart(ref Parser parser, in bool canBeType) @safe {
    const mixin_ = parser.open(Node.ofMixin(canBeType));
    parser.advance;
    if (parser.token != Token.Kind.parenOpen)
        return parser.fail;
    parser.arguments;
    if (!parser.isInvalid)
        parser.close(mixin_);
}


// Reads the `mixin(...);` at the position, whose text has statements or
// declarations. The text after it can use the names that it declares. False,
// with nothing read, when something else than a `;` comes after the `)`: a
// program has few of these, so the caller can read the arguments again.
package bool readsMixedText(ref Parser parser) @safe {
    if (parser.token != Keyword.mixin_
            || parser.peek != Token.Kind.parenOpen)
        return false;
    const start = parser.syntax.end;
    const position = parser.token.start;
    const mixin_ = parser.open(Node.Kind.mixinDeclaration);
    parser.advance;
    parser.advance;
    while (!parser.isInvalid && parser.token != Token.Kind.parenClose) {
        parser.wholeAssignment;
        if (parser.token != Token.Kind.parenClose)
            parser.expect(Token.Kind.comma);
    }
    parser.expect(Token.Kind.parenClose);
    if (parser.isInvalid)
        return true;
    if (!parser.accept(Token.Kind.semicolon)) {
        parser.takeBack(start);
        parser.moveTo(position);
        return false;
    }
    parser.close(mixin_);
    if (!parser.isInTemplate) {
        startWaiting(parser, /*isMixin*/ true);
        return true;
    }
    const slot = newSlot(parser, IdentifierNumber.init);
    if (parser.isInvalid)
        return true;
    parser.setMixin(slot);
    parser.setMemberSlot(mixin_, slot);
    return true;
}


// The module has a mixin, or a block, that can declare names. The one in a
// branch of a condition waits only when the rules come to the branch.
package void startWaiting(ref Parser parser, in bool isMixin) @safe {
    if (parser.moduleCondition.isNone)
        parser.syntax.startWaiting(isMixin);
}


// The mixin of a template at the position, as `mixin a!int;` or
// `mixin a!int name;`. Returns the name, or none.
package NameIndex templateMixin(ref Parser parser) @safe {
    import snakebite.frontends.syntax.templates: declaredSlot;

    const mixin_ = parser.open(Node.Kind.templateMixin);
    parser.advance;
    if (parser.token.isName && parser.peek == Token.Kind.assign)
        parser.missing("a mixin with `=` after its name");
    const template_ = parser.nextNode;
    parser.wholeType;
    if (parser.isInvalid)
        return NameIndex.init;
    const kind = parser.node(template_).kind;
    const canBeTemplate = kind == Node.Kind.name || kind == Node.Kind.slot
        || kind == Node.Kind.lateName || kind == Node.Kind.dot
        || kind == Node.Kind.instance || kind == Node.Kind.moduleScope;
    if (!canBeTemplate) {
        parser.fail;
        return NameIndex.init;
    }
    // Not `auto`, which is `const` here: the text can have one.
    NameIndex name;
    if (parser.token.isName)
        name = parser.plainName;
    else
        parser.absent;
    parser.expect(Token.Kind.semicolon);
    parser.close(mixin_);
    if (parser.isInvalid)
        return name;
    if (!parser.isInTemplate) {
        startWaiting(parser, /*isMixin*/ true);
        return name;
    }
    // For D, the name is that of the mixin in the arguments too.
    if (parser.templatePosition.isFunction && !name.isNone
            && hasName(parser, template_, parser.identifierOf(name)))
        parser.missing("a mixin whose arguments have its name");
    const slot = name.isNone
        ? newSlot(parser, IdentifierNumber.init)
        : declaredSlot(parser, parser.identifierOf(name));
    parser.setMixin(slot);
    parser.setMemberSlot(mixin_, slot);
    return name;
}


// Whether a node from `first` on is a use of `identifier`.
private bool hasName(
    ref Parser parser,
    in NodeIndex first,
    in IdentifierNumber identifier,
) @safe {
    foreach (value; first.value .. parser.nextNode.value) {
        const node = parser.node(NodeIndex(value));
        const isName = node.kind == Node.Kind.name
            || node.kind == Node.Kind.lateName || node.kind == Node.Kind.slot;
        if (isName && parser.identifierOf(node.name) == identifier)
            return true;
    }
    return false;
}


// What the text of a mixin is.
package(snakebite.frontends) struct MixedText {
    // The expression or the type, or the node of the statements or the
    // declarations. None for a text that is not valid.
    package(snakebite.frontends) NodeIndex node;
    // The template that has the names of the statements or the declarations.
    package(snakebite.frontends) TemplateIndex template_;
}


// Reads `text`, the one of the mixin at `mixin_` in the template `around`,
// which can be none. The mixin is an expression or a type.
package(snakebite.frontends) MixedText parseMixedPart(
    ref Parser parser,
    in NodeIndex mixin_,
    in TemplateIndex around,
    in char[] text,
) @safe {
    const start = parser.syntax.end;
    startMixed(parser, mixin_, around, text);
    const numSlots = parser.templatePosition.numSlots;
    const node = parser.nextNode;
    if (parser.node(mixin_).hasMixedType)
        parser.typeOrAssignment;
    else
        parser.wholeExpression;
    if (parser.templatePosition.numSlots != numSlots)
        parser.missing("a mixin in an expression that declares a name");
    return endMixed(parser, start)
        ? MixedText(node)
        : MixedText.init;
}


// As `parseMixedPart`, for a mixin of statements or of declarations. When
// `around` is none, the declarations are of the module, and the node is the
// first one of them.
package(snakebite.frontends) MixedText parseMixedDeclarations(
    ref Parser parser,
    in NodeIndex mixin_,
    in TemplateIndex around,
    in char[] text,
) @safe {
    import snakebite.frontends.syntax.declarations: declarationsUntilEnd;
    import snakebite.frontends.syntax.templates: addTemplate;

    const start = parser.syntax.end;
    startMixed(parser, mixin_, around, text);
    if (around.isNone) {
        const first = parser.nextNode;
        parser.syntax.endWaiting(/*isMixin*/ true);
        parser.declarationsOfModule;
        return endMixed(parser, start) ? MixedText(first) : MixedText.init;
    }
    const isInFunction = parser.template_(around).isFunction;
    const form = isInFunction
        ? Template.Form.mixedStatements
        : Template.Form.mixedDeclarations;
    const template_ = addTemplate(parser, form, /*name*/ NameIndex.init);
    const body_ = isInFunction
        ? blockOf!statementsUntilEnd(parser, template_)
        : blockOf!declarationsUntilEnd(parser, template_);
    return endMixed(parser, start)
        ? MixedText(body_, template_)
        : MixedText.init;
}


private void statementsUntilEnd(ref Parser parser) @safe {
    parser.statementsUntilEnd;
}


// Reads the block of `template_`, a new template with no parameters, from the
// position on with `read`. Returns the node of it.
package NodeIndex blockOf(alias read)(
    ref Parser parser,
    in TemplateIndex template_,
) @safe {
    import snakebite.frontends.syntax.templates: bindInBlock, finish;

    // Not `auto`, which is `const` here: it gets its block.
    Template record = parser.template_(template_);
    record.block = parser.addBlock(Block(parser.token.start));
    parser.setTemplate(template_, record);
    const outer = parser.enterTemplate(template_);
    parser.startBlock(record.block);
    const body_ = parser.open(Node.Kind.compound);
    read(parser);
    if (!parser.isInvalid) {
        parser.close(body_);
        if (!record.isFunction)
            bindInBlock(parser, body_);
    }
    finish(parser);
    parser.leaveTemplate(outer);
    return body_;
}


// Goes to the start of the text of the mixin.
private void startMixed(
    ref Parser parser,
    in NodeIndex mixin_,
    in TemplateIndex around,
    in char[] text,
) @safe {
    const place = parser.positionOf(mixin_);
    if (Parser.hasForeignEnds(text))
        parser.notImplementedAt(place, "a mixin of a text with a Unicode end");
    const start = parser.addMixedText(text, mixin_);
    parser.moveAroundMixin(around, place);
    parser.startAt(start);
}


// Ends the text of a mixin, whose last token has to be before the position.
// Returns whether the text is valid. If it is not, what it added from `start`
// on goes away: the program can go on, because the error can be the answer of
// a test.
private bool endMixed(ref Parser parser, in Extent start) @safe {
    if (parser.token != Token.Kind.end)
        parser.fail;
    parser.moveIntoTemplate(TemplateIndex.init, /*start*/ 0);
    const isValid = !parser.isInvalid;
    if (!isValid) {
        parser.takeBack(start);
        parser.forgetError;
    }
    return isValid;
}
