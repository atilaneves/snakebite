module snakebite.frontends.syntax.moduleblocks;


// The declarations of a module that it has only when a condition is true, or
// more than one time.
private:


import snakebite.frontends.syntax.mixins: startWaiting;
import snakebite.frontends.syntax.numbers: ConditionIndex, NameIndex;
import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation:
    Condition, Node, Representation, Template;
import snakebite.frontends.syntax.restored: setUntilEnd;
import snakebite.frontends.syntax.token: Keyword, Token;
import snakebite.frontends.syntax.versions: Versions;


// `{ ... }` with declarations of the module.
package void moduleBlock(ref Parser parser) @safe {
    const braces = parser.enterBraces;
    parser.advance;
    declarationsUntilBrace(parser);
    parser.expect(Token.Kind.braceClose);
}


// The declarations of the module up to the `}` or the end of the text, which
// stays the token.
private void declarationsUntilBrace(ref Parser parser) @safe {
    import snakebite.frontends.syntax.declarations: moduleDeclaration;

    while (parser.token != Token.Kind.braceClose
            && parser.token != Token.Kind.end)
        if (!parser.accept(Token.Kind.semicolon))
            moduleDeclaration(parser);
}


// The `static if` at the position. The module has the declarations of a branch
// when the rules know the condition.
package void moduleStaticIf(ref Parser parser) @safe {
    import snakebite.frontends.syntax.declarations:
        conditionInParentheses, openAfterTwoKeywords;

    const staticIf = openAfterTwoKeywords(parser, Node.Kind.staticIf);
    const start = parser.token.start;
    const node = parser.nextNode;
    conditionInParentheses(parser);
    ConditionIndex add(in bool isElse) {
        const condition = Condition(
            start: start,
            isElse: isElse,
            state: Condition.State.waiting,
            outer: parser.moduleCondition,
            node: node,
        );
        return parser.addCondition(condition);
    }
    const first = add(/*isElse*/ false);
    const second = add(/*isElse*/ true);
    const hasElse = parser.branches((in isElse) {
        moduleBranch(parser, isElse ? second : first);
    });
    if (!hasElse)
        parser.absent;
    parser.close(staticIf);
    startWaiting(parser, Representation.Waiting.staticIf);
}


// The declarations in the branch of `condition`, as one node.
private void moduleBranch(ref Parser parser, in ConditionIndex condition)
    @safe
{
    const branch = parser.open(Node.Kind.compound);
    parser.startBranch(condition);
    {
        const inside = parser.enterCondition(condition);
        branchDeclarations(parser);
    }
    parser.endBranch(condition);
    parser.close(branch);
}


// `{ ... }`, one declaration, or those after a `:`. The attributes with a `:` in
// it end with it.
private void branchDeclarations(ref Parser parser) @safe {
    import snakebite.frontends.syntax.declarations:
        IsBranch, moduleDeclaration;

    const attributes =
        parser.outerAttributes.setUntilEnd(parser.outerAttributes);
    const visibility =
        parser.outerVisibility.setUntilEnd(parser.outerVisibility);
    if (parser.token == Token.Kind.braceOpen)
        moduleBlock(parser);
    else if (parser.accept(Token.Kind.colon))
        declarationsUntilBrace(parser);
    else if (parser.token == Token.Kind.semicolon)
        parser.fail;
    else
        moduleDeclaration(parser, IsBranch.yes);
}


// The `version` or the `debug` at the position: its definition, or a condition.
// D knows the condition before it reads a declaration, so what is in the branch
// that it takes is as what is around it.
package void moduleVersion(ref Parser parser) @safe {
    import snakebite.frontends.syntax.declarations: versionCondition;

    const isDebug = parser.token == Keyword.debug_;
    parser.advance;
    if (parser.accept(Token.Kind.assign))
        return versionDefinition(parser, isDebug);
    const isTaken = versionCondition(parser, isDebug);
    parser.branches((in isElse) {
        if (isTaken != isElse)
            return branchDeclarations(parser);
        const isDiscarded = parser.isDiscarded.setUntilEnd(true);
        // The rules do not look into this node.
        const branch = parser.open(Node.Kind.compound);
        branchDeclarations(parser);
        parser.close(branch);
    });
}


// The rest of `version = identifier;`, from the identifier on.
private void versionDefinition(ref Parser parser, in bool isDebug) @safe {
    import snakebite.frontends.syntax.declarations: kindOf;
    import snakebite.frontends.syntax.versions: isReservedVersion;

    const name = parser.token;
    if (!name.isName)
        return parser.fail;
    parser.advance;
    parser.expect(Token.Kind.semicolon);
    if (parser.isDiscarded || parser.isInvalid)
        return;
    // dmd reads it only when it takes the branch.
    if (!parser.moduleCondition.isNone)
        parser.missing("a definition of a `version` in a `static if`");
    if (!isDebug && isReservedVersion(parser.textOf(name)))
        return parser.fail;
    final switch (parser.defineVersion(kindOf(isDebug), name.identifier))
            with (Versions.Definition) {
        case valid:
            return;
        case afterUse:
            return parser.fail;
        case afterUseInStaticIf:
            parser.missing("a definition of a `version` after its use");
    }
}


// The `static foreach` at the position. The declarations in it are not of the
// module, because they mean something else for each element. The module has
// their names as it has those of a mixin.
package void moduleStaticForeach(ref Parser parser) @safe {
    import snakebite.frontends.syntax.declarations: staticForeach;
    import snakebite.frontends.syntax.mixins: blockOf;
    import snakebite.frontends.syntax.templates: addTemplate;

    const mixin_ = parser.open(Node.Kind.expansion);
    const template_ = addTemplate(
        parser,
        Template.Form.mixedDeclarations,
        /*name*/ NameIndex.init,
    );
    parser.add(Node.ofRecord(template_), parser.token.start);
    blockOf!staticForeach(parser, template_);
    parser.close(mixin_);
    startWaiting(parser, Representation.Waiting.staticForeach);
}
