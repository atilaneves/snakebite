module snakebite.frontends.syntax.declarations;


private:


import snakebite.frontends.syntax.numbers:
    ConditionIndex, DeclarationIndex, IdentifierNumber, ImportIndex,
    MemberSlot, NameIndex, NodeIndex;
import snakebite.frontends.syntax.parser: Parser, Validity;
import snakebite.frontends.syntax.representation:
    Declaration, EnumConstantParts, ForeachUse, Node, Template,
    TemplateParts, TypeKeyword;
import snakebite.frontends.syntax.templates:
    declaredSlot, endOfDeclaration, newSlot, templateDeclaration;
import snakebite.frontends.syntax.token: Keyword, Token;
import snakebite.frontends.syntax.types: aliased;
import std.typecons: Nullable;


// Reads the declaration `index` of a module that was skimmed.
package(snakebite.frontends) Validity parseDeclaration(
    ref Parser parser,
    in DeclarationIndex index,
) @safe {
    const start = parser.declaration(index).start;
    parser.moveTo(start);
    const node = parser.nextNode;
    moduleMember(parser);
    parser.setNode(index, node);
    return parser.validity;
}


// Reads the condition `index` of a module that was skimmed.
package(snakebite.frontends) Validity parseCondition(
    ref Parser parser,
    in ConditionIndex index,
) @safe {
    parser.moveTo(parser.condition(index).start);
    const node = parser.nextNode;
    conditionInParentheses(parser);
    parser.setNode(index, node);
    return parser.validity;
}


package void conditionInParentheses(ref Parser parser) @safe {
    parser.expect(Token.Kind.parenOpen);
    parser.conditionWith!(Parser.wholeExpression);
    parser.expect(Token.Kind.parenClose);
}


// Reads a declaration of the module of the program.
package void moduleDeclaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.mixins:
        readsMixedText, templateMixin;
    import snakebite.frontends.syntax.moduleblocks:
        moduleImport, moduleStaticForeach, moduleStaticIf, moduleVersion;

    if (parser.token == Keyword.import_)
        return moduleImport(parser);
    if (parser.token == Keyword.version_)
        return moduleVersion(parser);
    if (parser.token == Keyword.static_ && parser.peek == Keyword.assert_) {
        staticAssert(parser);
        return;
    }
    if (parser.token == Keyword.static_ && parser.peek == Keyword.if_)
        return moduleStaticIf(parser);
    if (parser.token == Keyword.static_ && (parser.peek == Keyword.foreach_
            || parser.peek == Keyword.foreach_reverse_))
        return moduleStaticForeach(parser);
    if (readsMixedText(parser))
        return;
    const start = parser.token.start;
    const node = parser.nextNode;
    if (startsTemplateMixin(parser)) {
        const name = templateMixin(parser);
        if (!parser.isInvalid && !name.isNone)
            declare(parser, name, start, node);
        return;
    }
    moduleMember(parser);
    if (parser.isInvalid)
        return;
    declare(parser, nameAt(parser, node), start, node);
}


// Adds the declaration at `node`, whose text starts at the byte `start`, to the
// module.
private void declare(
    ref Parser parser,
    in NameIndex name,
    in uint start,
    in NodeIndex node,
) @safe {
    const declaration = Declaration(
        name: name,
        start: start,
        node: node,
        condition: parser.moduleCondition,
    );
    parser.syntax.declare(declaration);
}


// A declaration that gives a name to the module, as one node.
private void moduleMember(ref Parser parser) @safe {
    import snakebite.frontends.syntax.functions: functionDeclaration;

    const isKnown = knownDeclaration(parser);
    if (isKnown)
        return;
    if (parser.token == Keyword.class_ || parser.token == Keyword.interface_)
        parser.missingAtToken("this declaration");
    functionDeclaration(parser);
}


// Whether a mixin of a template is at the position, and not a declaration of a
// template or a mixin of a text.
private bool startsTemplateMixin(ref Parser parser) @safe {
    return parser.token == Keyword.mixin_ && parser.peek != Keyword.template_
        && parser.peek != Token.Kind.parenOpen;
}


// The name of the declaration at `node`.
private NameIndex nameAt(ref Parser parser, in NodeIndex node) @safe {
    if (parser.node(node).kind == Node.Kind.missing)
        parser.missingAt(node);
    const nameNode = parser.node(node).kind == Node.Kind.enumConstant
        ? parser.parts!EnumConstantParts(node).name
        : parser.firstChild(node);
    return parser.node(nameNode).name;
}


// An alias, a constant, an enum, a struct, a union or a template. False, with
// nothing read, for another declaration.
private bool knownDeclaration(ref Parser parser) @safe {
    if (parser.token == Keyword.alias_)
        aliasDeclaration(parser);
    else if (parser.token == Keyword.enum_)
        enumDeclaration(parser);
    else if (parser.token == Keyword.template_
            || (parser.token == Keyword.mixin_
                && parser.peek == Keyword.template_))
        blockTemplate(parser);
    else if (parser.token == Keyword.struct_ || parser.token == Keyword.union_)
        aggregate(parser);
    else
        return false;
    return true;
}


// The declarations in the block of a template.
package void declarationsUntilClose(ref Parser parser) @safe {
    while (parser.token != Token.Kind.braceClose
            && parser.token != Token.Kind.end)
        declaration(parser);
    parser.expect(Token.Kind.braceClose);
}


// The declarations up to the end of the text of a mixin.
package void declarationsUntilEnd(ref Parser parser) @safe {
    while (parser.token != Token.Kind.end) {
        if (parser.token == Token.Kind.braceClose)
            return parser.fail;
        declaration(parser);
    }
}


// One declaration of a template or of a function.
package void declaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.functions: startsFunction;
    import snakebite.frontends.syntax.mixins:
        readsMixedText, templateMixin;
    import snakebite.frontends.syntax.skimmer: skipDeclaration;

    if (isVisibility(parser.token)) {
        const isPrivate = parser.token == Keyword.private_;
        const firstSlot = parser.templatePosition.numSlots;
        parser.advance;
        if (parser.token == Token.Kind.colon)
            parser.missing("an attribute with a `:`");
        if (parser.token == Token.Kind.braceOpen)
            parser.missing("an attribute with a block");
        // D permits one of them only.
        if (isVisibility(parser.token))
            return parser.fail;
        someDeclaration(parser);
        if (isPrivate)
            parser.makePrivate(firstSlot);
        return;
    }
    if (parser.accept(Token.Kind.semicolon))
        return;
    if (parser.token == Keyword.static_) {
        const next = parser.peek;
        if (next == Keyword.if_)
            return staticIf(parser);
        if (next == Keyword.foreach_ || next == Keyword.foreach_reverse_)
            return staticForeach(parser);
        if (next == Keyword.assert_)
            return staticAssert(parser);
    }
    if (parser.token == Keyword.import_)
        return localImport(parser);
    if (parser.token.isName && parser.peek == Token.Kind.assign)
        return aliasAssign(parser);
    const isInFunction = parser.templatePosition.isFunction;
    const isLocalEnum = isInFunction && parser.token == Keyword.enum_
        && startsEnumType(parser);
    if (!isLocalEnum && knownDeclaration(parser))
        return;
    if (!isInFunction && readsMixedText(parser))
        return;
    if (startsTemplateMixin(parser)) {
        templateMixin(parser);
        return;
    }
    if (!isInFunction && startsFunction(parser))
        return memberFunction(parser);
    // The mixin can be in a function.
    if (parser.templatePosition.mixinLevel != 0 && !isInFunction
            && parser.startsVariables)
        return parser.variables;

    parser.addMissing(
        "this declaration in a template or a function",
        parser.token.start,
    );
    parser.readWith!skipDeclaration;
}


private bool isVisibility(in Token token)
    @safe @nogc nothrow pure
{
    return token == Keyword.private_ || token == Keyword.public_;
}


// A declaration that is not a `;` alone, which D permits only in a block.
private void someDeclaration(ref Parser parser) @safe {
    if (parser.token == Token.Kind.semicolon)
        return parser.fail;
    declaration(parser);
}


// A function in the block of a template.
private void memberFunction(ref Parser parser) @safe {
    import snakebite.frontends.syntax.functions: functionDeclaration;

    const node = parser.nextNode;
    functionDeclaration(parser);
    if (parser.isInvalid)
        return;
    const template_ =
        parser.node(parser.parts!TemplateParts(node).record).template_;
    setSlot(parser, node, parser.template_(template_).name);
    parser.chainToLast(template_);
}


// `{ ... }` or one declaration, as one node. In a function, it can have each
// statement.
private void blockOrDeclaration(ref Parser parser) @safe {
    if (parser.templatePosition.isFunction)
        return parser.branchOfStaticIf;
    const block = parser.open(Node.Kind.compound);
    if (parser.accept(Token.Kind.braceOpen)) {
        const braces = parser.enterBraces;
        declarationsUntilClose(parser);
    } else
        someDeclaration(parser);
    parser.close(block);
}


// Adds a parent for a declaration that starts with two keywords, and goes
// after them.
package NodeIndex openAfterTwoKeywords(
    ref Parser parser,
    in Node.Kind kind,
) @safe {
    const node = parser.open(kind);
    parser.advance;
    parser.advance;
    return node;
}


private void staticIf(ref Parser parser) @safe {
    const staticIf = openAfterTwoKeywords(parser, Node.Kind.staticIf);
    conditionInParentheses(parser);
    parser.branches((in isElse) {
        const outer = parser.enterConditional;
        blockOrDeclaration(parser);
    });
    parser.close(staticIf);
}


package void staticForeach(ref Parser parser) @safe {
    if (parser.templatePosition.isFunction && !hasPlainLoopNames(parser)) {
        parser.addMissing(typedLoopName, parser.token.start);
        return parser.skipStatement;
    }
    parser.advance;
    loop(parser, /*isStatic*/ true);
}


private enum typedLoopName = "a variable of a `foreach` with a type";


// Whether each variable of the `foreach` that starts at the position, or at the
// token after it, is only a name.
package bool hasPlainLoopNames(ref Parser parser) @safe {
    // `auto`: `next` moves it.
    auto lexer = parser.lexerAfterToken;
    if (parser.token == Keyword.static_)
        lexer.next;
    if (lexer.next != Token.Kind.parenOpen || !lexer.next.isName)
        return false;
    const afterFirst = lexer.next;
    return afterFirst == Token.Kind.semicolon
        || (afterFirst == Token.Kind.comma && lexer.next.isName
            && lexer.next == Token.Kind.semicolon);
}


// A `foreach` or a `static foreach`, from its keyword `foreach` on. Its
// variables are only names.
package void loop(ref Parser parser, in bool isStatic) @safe {
    const isReverse = parser.token == Keyword.foreach_reverse_;
    const loop = parser.open(Node.Kind.staticForeach);
    parser.advance;
    parser.expect(Token.Kind.parenOpen);

    const formPosition = parser.token.start;
    const first = loopName(parser);
    const hasIndex = parser.accept(Token.Kind.comma);
    const element = hasIndex ? loopName(parser) : first;
    parser.expect(Token.Kind.semicolon);
    const use = ForeachUse(
        hasIndex: hasIndex,
        isReverse: isReverse,
        isStatic: isStatic,
    );
    const form = parser.nextNode;
    parser.add(Node.ofForeach(use, /*slotsEnd*/ 0), formPosition);
    parser.wholeAssignment;
    if (parser.accept(Token.Kind.range))
        parser.wholeAssignment;
    else
        parser.absent;
    parser.expect(Token.Kind.parenClose);

    // The names are visible in the body, and not in the sequence.
    const slot = loopSlot(parser, element);
    const indexSlot = hasIndex ? loopSlot(parser, first) : MemberSlot.init;
    if (!parser.templatePosition.isFunction) {
        // Its names are not directly in the block, as for a `static if`.
        const outer = parser.enterConditional;
        const template_ = parser.templatePosition.template_;
        if (!template_.isNone)
            parser.syntax.setCanDeclareTwice(template_);
        blockOrDeclaration(parser);
    } else if (isStatic)
        parser.unscopedStatements;
    else
        parser.bodyOfLoop;
    parser.hideSlot(slot);
    if (hasIndex)
        parser.hideSlot(indexSlot);
    if (parser.isInvalid)
        return;
    parser.setNode(
        form,
        Node.ofForeach(use, parser.templatePosition.numSlots),
    );
    parser.setMemberSlot(loop, slot);
    parser.close(loop);
}


private MemberSlot loopSlot(ref Parser parser, in IdentifierNumber name)
    @safe
{
    if (!parser.templatePosition.isFunction)
        return newSlot(parser, name);
    const around = parser.templateNameOf(name);
    // D refuses it only when it analyses the loop.
    if (!around.isNull
            && around.get.level == parser.templatePosition.level)
        parser.missing("a second declaration of this name in a function");
    return newSlot(parser, name);
}


private IdentifierNumber loopName(ref Parser parser) @safe {
    if (!parser.token.isName)
        parser.missing(typedLoopName);
    const name = parser.identifier;
    if (parser.token.isName)
        parser.missing(typedLoopName);
    return name;
}


private void staticAssert(ref Parser parser) @safe {
    import snakebite.frontends.syntax.templates: hideFrom;

    const staticAssert = openAfterTwoKeywords(parser, Node.Kind.staticAssert);
    const firstSlot = parser.templatePosition.numSlots;
    parser.expect(Token.Kind.parenOpen);
    parser.conditionWith!(Parser.wholeAssignment);
    parser.close(staticAssert);
    // The message has no meaning: dmd makes it, for a program with an error.
    const messageStart = parser.nextNode;
    while (parser.accept(Token.Kind.comma)
            && parser.token != Token.Kind.parenClose)
        parser.wholeAssignment;
    parser.takeBack(messageStart);
    hideFrom(parser, firstSlot);
    parser.expect(Token.Kind.parenClose);
    parser.expect(Token.Kind.semicolon);
}


private void localImport(ref Parser parser) @safe {
    import snakebite.frontends.syntax.skimmer: readLocalImport;

    const position = parser.token.start;
    const firstImport = parser.nextImport;
    const firstName = parser.nextDeclaration;
    parser.readWith!readLocalImport;
    const own = parser.ownTemplate.name;
    foreach (i; firstName.value .. parser.nextDeclaration.value) {
        const index = DeclarationIndex(i);
        const bound = parser.declaration(index);
        // For dmd, the template has no member with its name then.
        if (bound.name == own)
            parser.missing("an import that binds the name of the template");
        const slot = declaredSlot(parser, parser.identifierOf(bound.name));
        parser.add(Node.ofImportedName(slot, index), bound.start);
    }
    foreach (i; firstImport.value .. parser.nextImport.value) {
        const import_ = parser.import_(ImportIndex(i));
        if (import_.isOpen || import_.isRenamed)
            parser.addMissing(
                "an import of a full module in a template",
                position,
            );
    }
}


private void aliasAssign(ref Parser parser) @safe {
    const aliasAssign = parser.open(Node.Kind.aliasAssign);
    const slot = parser.ownSlotOf(parser.identifier);
    if (slot.isNone)
        parser.missing("an assignment to a name of another scope");
    parser.setMemberSlot(aliasAssign, slot);
    parser.advance;
    // For dmd such a text is an expression, and not a type.
    if (parser.token == Token.Kind.parenOpen)
        parser.missing("an assignment that starts with a parenthesis");
    parser.aliased;
    endOfDeclaration(parser);
    parser.close(aliasAssign);
}


// Gives the declaration at `node` the slot of its name, when it is in a
// template.
private void setSlot(
    ref Parser parser,
    in NodeIndex node,
    in NameIndex name,
) @safe {
    if (!parser.isInTemplate || parser.isInvalid)
        return;
    const slot = declaredSlot(parser, parser.identifierOf(name));
    if (!parser.isInvalid)
        parser.setMemberSlot(node, slot);
}


private void aliasDeclaration(ref Parser parser) @safe {
    const alias_ = parser.open(Node.Kind.alias_);
    parser.advance;
    const next = parser.peek;
    if (!parser.token.isName
            || (next != Token.Kind.assign && next != Token.Kind.parenOpen))
        return missingInstead(
            parser,
            alias_,
            "this form of an alias declaration",
        );
    const name = parser.plainName;
    if (parser.token == Token.Kind.parenOpen)
        return templateAfterName(parser, Template.Form.alias_, alias_, name);
    parser.expect(Token.Kind.assign);
    parser.aliased;
    setSlot(parser, alias_, name);
    endOfDeclaration(parser);
    parser.close(alias_);
}


// Puts a node for `construct`, which this frontend does not have, in the place
// of the nodes from `node` on, and goes after the declaration.
private void missingInstead(
    ref Parser parser,
    in NodeIndex node,
    in char[] construct,
) @safe {
    import snakebite.frontends.syntax.skimmer: skipDeclaration;

    const position = parser.positionOf(node);
    parser.takeBack(node);
    parser.addMissing(construct, position);
    parser.moveTo(position);
    parser.readWith!skipDeclaration;
}


// The rest of the declaration of the template `name`. Its node, at `node`, is
// open and has the name.
private void templateAfterName(
    ref Parser parser,
    in Template.Form form,
    in NodeIndex node,
    in NameIndex name,
    in Nullable!uint typeStart = Nullable!uint.init,
) @safe {
    if (parser.templatePosition.isFunction
            && form != Template.Form.mixinTemplate)
        parser.missing("a template in a function");
    const template_ = templateDeclaration(parser, form, name, typeStart);
    // `auto`: it changes.
    auto declaration = parser.node(node);
    declaration.becomeTemplate;
    parser.setNode(node, declaration);
    parser.close(node);
    setSlot(parser, node, name);
    if (!parser.isInTemplate || parser.isInvalid)
        return;

    // For a module, the rules do this: a condition can be between two of them.
    parser.chainToLast(template_);
}


private void blockTemplate(ref Parser parser) @safe {
    const template_ = parser.open(Node.Kind.template_);
    const isMixin = parser.accept(Keyword.mixin_);
    parser.advance;
    const name = parser.plainName;
    const form = isMixin ? Template.Form.mixinTemplate : Template.Form.block;
    templateAfterName(parser, form, template_, name);
}


// Whether the `enum` at the position is a type and not a constant.
private bool startsEnumType(ref Parser parser) @safe {
    // `auto`: `next` moves it.
    auto lexer = parser.lexerAfterToken;
    const first = lexer.next;
    if (first == Token.Kind.braceOpen || first == Token.Kind.colon)
        return true;
    const second = lexer.next;
    return first.isName && (second == Token.Kind.braceOpen
        || second == Token.Kind.colon || second == Token.Kind.semicolon);
}


private void enumDeclaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: hasBareQualifier;

    if (startsEnumType(parser))
        return enumType(parser);
    const enum_ = parser.open(Node.Kind.enumConstant);
    parser.advance;
    // dmd permits some of them only, by rules for each combination.
    if (hasBareQualifier(parser) || parser.token == Token.Kind.at_)
        return missingInstead(parser, enum_, "an `enum` with an attribute");
    const start = parser.token.start;
    const typeNode = parser.nextNode;
    const next = parser.peek;
    const hasType = !parser.token.isName
        || (next != Token.Kind.assign && next != Token.Kind.parenOpen);
    if (hasType)
        parser.wholeType;
    else
        parser.absent;
    if (parser.token.isName && parser.peek == Token.Kind.parenOpen) {
        // The parameters are after the type, and it can use them.
        parser.takeBack(typeNode);
        const name = parser.plainName;
        const typeStart = hasType ? Nullable!uint(start) : Nullable!uint.init;
        return templateAfterName(
            parser,
            Template.Form.constant,
            enum_,
            name,
            typeStart,
        );
    }

    const name = parser.plainName;
    // It is an error only for what uses it.
    if (hasType && parser.token != Token.Kind.assign)
        return missingInstead(parser, enum_, "a constant with no value");
    parser.expect(Token.Kind.assign);
    parser.wholeAssignment;
    setSlot(parser, enum_, name);
    endOfDeclaration(parser);
    parser.close(enum_);
}


private void enumType(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: hasBareQualifier;

    const enum_ = parser.open(Node.Kind.enumType);
    parser.advance;
    if (!parser.token.isName)
        return missingInstead(parser, enum_, "an enum with no name");
    const name = parser.plainName;
    if (parser.accept(Token.Kind.colon)) {
        // A qualifier needs parentheses here.
        if (hasBareQualifier(parser))
            return parser.fail;
        parser.wholeType;
    } else
        parser.absent;
    if (parser.token == Token.Kind.semicolon)
        parser.missing(emptyEnum);
    parser.expect(Token.Kind.braceOpen);
    while (parser.token != Token.Kind.braceClose && !parser.isInvalid)
        enumMember(parser);
    parser.expect(Token.Kind.braceClose);
    setSlot(parser, enum_, name);
    parser.close(enum_);
}


package(snakebite.frontends) enum emptyEnum = "an enum with no members";


private void enumMember(ref Parser parser) @safe {
    const member = parser.open(Node.Kind.enumMember);
    if (!parser.token.isName)
        parser.missing("this form of an enum member");
    parser.plainName;
    if (parser.accept(Token.Kind.assign))
        parser.wholeAssignment;
    else
        parser.absent;
    parser.close(member);
    if (parser.token != Token.Kind.braceClose)
        parser.expect(Token.Kind.comma);
}


private void aggregate(ref Parser parser) @safe {
    const aggregate = parser.open(Node.Kind.aggregate);
    const keyword = parser.token == Keyword.union_
        ? TypeKeyword.union_
        : TypeKeyword.struct_;
    const keywordPosition = parser.token.start;
    parser.advance;
    const next = parser.peek;
    if (!parser.token.isName
            || (next != Token.Kind.braceOpen && next != Token.Kind.parenOpen))
        return missingInstead(
            parser,
            aggregate,
            "a struct with no name or with no body",
        );
    const name = parser.plainName;
    if (next == Token.Kind.parenOpen) {
        const form = keyword == TypeKeyword.union_
            ? Template.Form.union_
            : Template.Form.struct_;
        return templateAfterName(parser, form, aggregate, name);
    }
    parser.add(Node.ofTypeKeyword(keyword), keywordPosition);
    parser.expect(Token.Kind.braceOpen);
    // The fields can use the name, as in `S* next;`.
    setSlot(parser, aggregate, name);
    fieldsUntilClose(parser);
    parser.close(aggregate);
}


// The declaration of the struct or the union that the instances of `template_`
// are. The text is after the `{` of the template.
package void aggregateOfTemplate(
    ref Parser parser,
    in Template template_,
) @safe {
    const position = parser.token.start;
    const aggregate = parser.open(Node.Kind.aggregate);
    parser.add(Node.ofPlainName(template_.name), position);
    const keyword = template_.form == Template.Form.union_
        ? TypeKeyword.union_
        : TypeKeyword.struct_;
    parser.add(Node.ofTypeKeyword(keyword), position);
    fieldsUntilClose(parser);
    setSlot(parser, aggregate, template_.name);
    parser.close(aggregate);
}


private void fieldsUntilClose(ref Parser parser) @safe {
    while (parser.token != Token.Kind.braceClose && !parser.isInvalid)
        aggregateMember(parser);
    parser.expect(Token.Kind.braceClose);
}


// Fields of one type, as in `int a, b = 2;`, or a member that this frontend
// does not have.
private void aggregateMember(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: startsType;

    if (parser.token == Token.Kind.end)
        return parser.fail;
    const start = parser.token.start;
    // `auto`: each name gets a field.
    auto field = parser.open(Node.Kind.field);
    if (!parser.token.isName && !startsType(parser.token))
        return missingInstead(parser, field, missingMember);
    parser.wholeType;
    while (true) {
        const next = parser.peek;
        const isField = parser.token.isName && (next == Token.Kind.semicolon
            || next == Token.Kind.comma || next == Token.Kind.assign);
        if (!isField)
            return missingInstead(parser, field, missingMember);
        parser.plainName;
        if (!parser.accept(Token.Kind.assign))
            parser.absent;
        else if (parser.token == Keyword.void_)
            return missingInstead(parser, field, missingMember);
        else
            parser.wholeAssignment;
        parser.close(field);
        if (!parser.accept(Token.Kind.comma))
            return endOfDeclaration(parser);
        field = parser.open(Node.Kind.field);
        parser.typeAt(start);
    }
}


private enum missingMember = "this member of a struct";
