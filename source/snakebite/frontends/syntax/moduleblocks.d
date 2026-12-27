module snakebite.frontends.syntax.moduleblocks;


// The declarations of a module that it has only when a condition is true, or
// more than one time.
private:


import snakebite.frontends.syntax.mixins: startWaiting;
import snakebite.frontends.syntax.numbers: ConditionIndex, NameIndex;
import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation: Condition, Node, Template;
import snakebite.frontends.syntax.token: Token;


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
    parser.branches((in isElse) {
        moduleBranch(parser, isElse ? second : first);
    });
    parser.close(staticIf);
    startWaiting(parser, /*isMixin*/ false);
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


// `{ ... }` or one declaration. The attributes with a `:` in it end with it.
private void branchDeclarations(ref Parser parser) @safe {
    import snakebite.frontends.syntax.declarations:
        conditionWithColon, IsBranch, moduleDeclaration;

    if (parser.token == Token.Kind.colon)
        parser.missing(conditionWithColon);
    if (parser.token == Token.Kind.semicolon)
        return parser.fail;
    if (!parser.accept(Token.Kind.braceOpen))
        return moduleDeclaration(parser, IsBranch.yes);
    const outer = parser.outerAttributes;
    const braces = parser.enterBraces;
    while (parser.token != Token.Kind.braceClose
            && parser.token != Token.Kind.end)
        if (!parser.accept(Token.Kind.semicolon))
            moduleDeclaration(parser);
    parser.expect(Token.Kind.braceClose);
    parser.outerAttributes = outer;
}


// Goes over `version (name)`. The result says whether the program has it.
package bool versionTruth(ref Parser parser) @safe {
    parser.advance;
    if (parser.token == Token.Kind.assign)
        parser.missing("a `version` that the module sets");
    parser.expect(Token.Kind.parenOpen);
    if (!parser.token.isName && !parser.isInvalid)
        parser.missing("this condition of a `version`");
    const truth = parser.hasVersion(parser.identifier);
    parser.expect(Token.Kind.parenClose);
    return truth;
}


// The `version` at the position. D knows its condition before it reads a
// declaration, so what is in the branch that it takes is as what is around it.
package void moduleVersion(ref Parser parser) @safe {
    const start = parser.token.start;
    const truth = versionTruth(parser);
    parser.branches((in isElse) {
        if (truth != isElse)
            return branchDeclarations(parser);
        // The conditions are in the order of their nodes, so this one comes
        // after those in the first branch.
        const Condition left = {
            start: start,
            state: Condition.State.left,
            outer: parser.moduleCondition,
            node: parser.nextNode,
        };
        moduleBranch(parser, parser.addCondition(left));
    });
}


// The import at the position.
package void moduleImport(ref Parser parser) @safe {
    import snakebite.frontends.syntax.skimmer: readImport;

    parser.readWith!readImport(parser.moduleCondition);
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
    startWaiting(parser, /*isMixin*/ false);
}
