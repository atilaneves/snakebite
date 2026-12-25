module snakebite.frontends.syntax.moduleblocks;


// The declarations of a module that it has only when a condition is true, or
// more than one time.
private:


import snakebite.frontends.syntax.numbers: NameIndex, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.parser: Parser, Validity;
import snakebite.frontends.syntax.representation: Node, Template;
import snakebite.frontends.syntax.token: Keyword, Token;


// The `static if` at the position. Its branches are read when the rules know
// the condition: a branch that D takes has declarations of the module.
package void moduleStaticIf(ref Parser parser) @safe {
    import snakebite.frontends.syntax.declarations:
        conditionInParentheses, openAfterTwoKeywords;

    const staticIf = openAfterTwoKeywords(parser, Node.Kind.staticIf);
    conditionInParentheses(parser);
    passBranch(parser);
    if (parser.accept(Keyword.else_))
        passBranch(parser);
    else
        parser.absent;
    parser.close(staticIf);
    parser.addWaitingMixin;
}


// Adds a node for the place of the branch at the position, and goes after the
// branch.
private void passBranch(ref Parser parser) @safe {
    import snakebite.frontends.syntax.skimmer: skipDeclaration;

    if (parser.token == Token.Kind.colon)
        parser.missing("a `static if` with a `:`");
    const branch = parser.open(Node.Kind.compound);
    parser.close(branch);
    if (parser.token == Token.Kind.braceOpen)
        parser.skipBlock;
    else
        parser.readWith!skipDeclaration;
}


// Reads the branch at `branch` of a `static if` of the module.
package(snakebite.frontends) Validity parseBranch(
    ref Parser parser,
    in NodeIndex branch,
    in bool isTaken,
) @safe {
    import snakebite.frontends.syntax.mixins: blockOf;
    import snakebite.frontends.syntax.templates: addTemplate;

    parser.moveIntoTemplate(TemplateIndex.init, /*start*/ 0);
    parser.moveTo(parser.positionOf(branch));
    if (isTaken)
        moduleBranch(parser);
    else {
        // D checks only the syntax. The names are not of the module.
        const template_ = addTemplate(
            parser,
            Template.Form.mixedDeclarations,
            /*name*/ NameIndex.init,
        );
        blockOf!droppedBranch(parser, template_);
    }
    return parser.validity;
}


private void moduleBranch(ref Parser parser) @safe {
    import snakebite.frontends.syntax.declarations: moduleDeclaration;

    eachDeclaration!moduleDeclaration(parser);
}


private void droppedBranch(ref Parser parser) @safe {
    eachDeclaration!droppedDeclaration(parser);
}


private void droppedDeclaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.declarations: declaration;
    import snakebite.frontends.syntax.skimmer: skipDeclaration;

    // D does not read the module.
    if (parser.token == Keyword.import_)
        parser.readWith!skipDeclaration;
    else
        declaration(parser);
}


// Reads the declarations of the branch at the position with `read`.
private void eachDeclaration(alias read)(ref Parser parser) @safe {
    if (!parser.accept(Token.Kind.braceOpen))
        return read(parser);
    while (parser.token != Token.Kind.braceClose
            && parser.token != Token.Kind.end)
        if (!parser.accept(Token.Kind.semicolon))
            read(parser);
    // The token after it can be one that the lexer does not know.
    if (parser.token != Token.Kind.braceClose)
        parser.fail;
}


// The `static foreach` at the position. The declarations in it are not of the
// module, because they mean something else for each element. The module has
// their names as it has those of a mixin.
package void moduleStaticForeach(ref Parser parser) @safe {
    import snakebite.frontends.syntax.declarations: staticForeach;
    import snakebite.frontends.syntax.mixins: blockOf;
    import snakebite.frontends.syntax.templates: addTemplate;

    const mixin_ = parser.open(Node.Kind.mixinDeclaration);
    const template_ = addTemplate(
        parser,
        Template.Form.mixedDeclarations,
        /*name*/ NameIndex.init,
    );
    parser.add(Node.ofRecord(template_), parser.token.start);
    blockOf!staticForeach(parser, template_);
    parser.close(mixin_);
    parser.addWaitingMixin;
}
