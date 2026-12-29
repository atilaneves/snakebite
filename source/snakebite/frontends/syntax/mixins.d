module snakebite.frontends.syntax.mixins;


private:


import snakebite.frontends.syntax.numbers:
    IdentifierNumber, NameIndex, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation:
    Block, Extent, FunctionAttributes, Node, Representation, Template;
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
    const mixin_ = parser.open(Node.Kind.expansion);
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
    checkAttributes(parser);
    if (!parser.isInTemplate) {
        startWaiting(parser, Representation.Waiting.mixin_);
        if (!parser.outerVisibility.isNull)
            parser.setMixedVisibility(mixin_, parser.outerVisibility.get);
        return true;
    }
    const slot = newSlot(parser, IdentifierNumber.init);
    if (parser.isInvalid)
        return true;
    parser.setMixin(slot);
    parser.setMemberSlot(mixin_, slot);
    return true;
}


// Stops when the text around a mixin has attributes: dmd gives them to the
// declarations of the mixin too.
private void checkAttributes(ref Parser parser) @safe {
    if (parser.outerAttributes != FunctionAttributes.init)
        parser.missing("a mixin with attributes around it");
}


// The module has a mixin, or a block, that can declare names. The one in a
// branch of a condition waits only when the rules come to the branch.
package void startWaiting(
    ref Parser parser,
    in Representation.Waiting part,
) @safe {
    if (parser.moduleCondition.isNone && !parser.isDiscarded)
        parser.syntax.startWaiting(part);
}


// Whether a mixin of a template is at the position.
package bool startsTemplateMixin(ref Parser parser) @safe {
    return parser.token == Keyword.mixin_ && parser.peek != Keyword.template_
        && parser.peek != Token.Kind.parenOpen;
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
    const canBeTemplate = parser.node(template_).isIdentifier
        || kind == Node.Kind.dot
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
    checkAttributes(parser);
    if (!parser.isInTemplate) {
        startWaiting(parser, Representation.Waiting.mixin_);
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
    if (!name.isNone)
        parser.syntax.setCanHideRepeat(parser.templatePosition.template_);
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
        if (node.isIdentifier && parser.identifierOf(node.name) == identifier)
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
// which can be none. When the mixin is one of declarations and `around` is
// none, the declarations are of the module, and the node is the first one of
// them.
package(snakebite.frontends) MixedText parseMixed(
    ref Parser parser,
    in NodeIndex mixin_,
    in TemplateIndex around,
    in char[] text,
) @safe {
    const start = parser.syntax.end;
    startMixed(parser, mixin_, around, text);
    const result = parser.node(mixin_).kind == Node.Kind.mixedPart
        ? partOf(parser, mixin_)
        : declarationsOf(parser, around);
    return endMixed(parser, start) ? result : MixedText.init;
}


// Reads the text of the mixin at `mixin_`, an expression or a type.
private MixedText partOf(ref Parser parser, in NodeIndex mixin_) @safe {
    const numSlots = parser.templatePosition.numSlots;
    const node = parser.nextNode;
    if (parser.node(mixin_).hasMixedType)
        parser.typeOrAssignment;
    else
        parser.wholeExpression;
    if (parser.templatePosition.numSlots != numSlots)
        parser.missing("a mixin in an expression that declares a name");
    return MixedText(node);
}


// As `partOf`, for the text of a mixin of statements or of declarations.
private MixedText declarationsOf(ref Parser parser, in TemplateIndex around)
    @safe
{
    import snakebite.frontends.syntax.declarations: declarationsUntilEnd;
    import snakebite.frontends.syntax.templates: addTemplate;

    if (around.isNone) {
        const first = parser.nextNode;
        parser.syntax.endWaiting(Representation.Waiting.mixin_);
        parser.declarationsOfModule;
        return MixedText(first);
    }
    const isInFunction = parser.template_(around).isFunction;
    const form = isInFunction
        ? Template.Form.mixedStatements
        : Template.Form.mixedDeclarations;
    const template_ = addTemplate(parser, form, /*name*/ NameIndex.init);
    const body_ = isInFunction
        ? blockOf!statementsUntilEnd(parser, template_)
        : blockOf!declarationsUntilEnd(parser, template_);
    return MixedText(body_, template_);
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
    import snakebite.frontends.syntax.lineends: hasScriptLine;

    const place = parser.positionOf(mixin_);
    if (text.hasScriptLine)
        parser.notImplementedAt(place, "a mixin of a text that starts with `#!`");
    const start = parser.addMixedText(text, mixin_);
    parser.moveAroundMixin(around, place);
    // `checkAttributes` permits no others.
    parser.outerAttributes = FunctionAttributes.init;
    parser.outerVisibility = parser.mixedVisibilityOf(mixin_);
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
