module snakebite.frontends.syntax.declarations;


private:


import snakebite.frontends.syntax.numbers:
    ConditionIndex, DeclarationIndex, IdentifierNumber, MemberSlot, NameIndex,
    NodeIndex;
import snakebite.frontends.syntax.parser: Parser, Validity;
import snakebite.frontends.syntax.representation:
    Declaration, EnumConstantParts, ForeachUse, Node, Template, TypeKeyword;
import snakebite.frontends.syntax.templates:
    declaredSlot, newSlot, templateDeclaration;
import snakebite.frontends.syntax.token: Keyword, Token;
import std.typecons: Nullable;


// Reads the declaration `index` of a module that was skimmed.
package(snakebite.frontends) Validity parseDeclaration(
    ref Parser parser,
    in DeclarationIndex index,
) @safe {
    const start = parser.syntax.declaration(index).start;
    parser.moveTo(start);
    const node = parser.nextNode;
    moduleMember(parser);
    parser.syntax.declarations[index].node = node;
    return parser.validity;
}


// Reads the condition `index` of a module that was skimmed.
package(snakebite.frontends) Validity parseCondition(
    ref Parser parser,
    in ConditionIndex index,
) @safe {
    parser.moveTo(parser.syntax.condition(index).start);
    const node = parser.nextNode;
    conditionInParentheses(parser);
    parser.syntax.conditions[index].node = node;
    return parser.validity;
}


private void conditionInParentheses(ref Parser parser) @safe {
    parser.expect(Token.Kind.parenOpen);
    parser.wholeExpression;
    parser.expect(Token.Kind.parenClose);
}


// Reads a declaration of the module of the program.
package void moduleDeclaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.skimmer: readImport;

    if (parser.token == Keyword.import_) {
        parser.readWith!readImport;
        return;
    }
    if (parser.token == Keyword.static_ && parser.peek == Keyword.assert_) {
        staticAssert(parser);
        return;
    }
    const start = parser.token.start;
    const node = parser.nextNode;
    moduleMember(parser);
    if (parser.isInvalid)
        return;
    const Declaration declaration = {
        name: nameAt(parser, node),
        start: start,
        node: node,
    };
    parser.syntax.declare(declaration);
}


// A declaration that gives a name to the module, as one node.
private void moduleMember(ref Parser parser) @safe {
    import snakebite.frontends.syntax.functions: functionDeclaration;

    const isKnown = knownDeclaration(parser);
    if (isKnown)
        return;
    if (parser.token == Keyword.class_ || parser.token == Keyword.interface_
            || parser.token == Keyword.mixin_)
        parser.missingAtToken;
    functionDeclaration(parser);
}


// The name of the declaration at `node`.
private NameIndex nameAt(ref Parser parser, in NodeIndex node) @safe {
    // `const`: the function only reads it.
    const syntax = parser.syntax;
    if (syntax.node(node).kind == Node.Kind.missing)
        parser.missingAt(node);
    const nameNode = syntax.node(node).kind == Node.Kind.enumConstant
        ? syntax.parts!EnumConstantParts(node).name
        : syntax.firstChild(node);
    return syntax.node(nameNode).name;
}


// An alias, a constant, an enum, a struct, a union or a template. False, with
// nothing read, for another declaration.
private bool knownDeclaration(ref Parser parser) @safe {
    if (parser.token == Keyword.alias_)
        aliasDeclaration(parser);
    else if (parser.token == Keyword.enum_)
        enumDeclaration(parser);
    else if (parser.token == Keyword.template_)
        blockTemplate(parser);
    else if (parser.token == Keyword.struct_
            || parser.token == Keyword.union_)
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


// One declaration of a template or of a function.
package void declaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.skimmer: skipDeclaration;

    // Only a use from another scope reads the visibility of a member, and
    // this frontend has no such use.
    while (parser.token == Keyword.private_ || parser.token == Keyword.public_)
        parser.advance;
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
    const isLocalType = parser.token == Keyword.struct_
        || parser.token == Keyword.union_
        || (parser.token == Keyword.enum_ && startsEnumType(parser));
    if (!isLocalType && knownDeclaration(parser))
        return;

    parser.addMissing(
        "this declaration in a template or a function",
        parser.token.start,
    );
    parser.readWith!skipDeclaration;
}


// `{ ... }` or one declaration, as one node. In a function, it can have each
// statement.
private void blockOrDeclaration(ref Parser parser) @safe {
    if (parser.templates.position.isFunction)
        return parser.branchOfStaticIf;
    const block = parser.open(Node.Kind.compound);
    if (parser.accept(Token.Kind.braceOpen))
        declarationsUntilClose(parser);
    else
        declaration(parser);
    parser.close(block);
}


// Adds a parent for a declaration that starts with two keywords, and goes
// after them.
private NodeIndex openAfterTwoKeywords(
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
    blockOrDeclaration(parser);
    if (parser.accept(Keyword.else_))
        blockOrDeclaration(parser);
    else
        parser.absent;
    parser.close(staticIf);
}


private void staticForeach(ref Parser parser) @safe {
    if (parser.templates.position.isFunction)
        parser.missing("a `static foreach` in a function");
    const isReverse = parser.peek == Keyword.foreach_reverse_;
    const staticForeach =
        openAfterTwoKeywords(parser, Node.Kind.staticForeach);
    parser.expect(Token.Kind.parenOpen);

    const formPosition = parser.token.start;
    const first = loopName(parser);
    const hasIndex = parser.accept(Token.Kind.comma);
    const element = hasIndex ? loopName(parser) : first;
    parser.expect(Token.Kind.semicolon);
    const use = ForeachUse(hasIndex, isReverse);
    parser.add(Node.ofForeach(use), formPosition);
    parser.typeOrAssignment;
    if (parser.accept(Token.Kind.range))
        parser.typeOrAssignment;
    else
        parser.absent;
    parser.expect(Token.Kind.parenClose);

    // The names are visible in the body, and not in the sequence.
    const slot = newSlot(parser, element);
    const indexSlot = hasIndex ? newSlot(parser, first) : MemberSlot.init;
    blockOrDeclaration(parser);
    parser.templates.hide(slot, parser.token.start);
    if (hasIndex)
        parser.templates.hide(indexSlot, parser.token.start);
    parser.syntax.nodes[staticForeach].memberSlot = slot;
    parser.close(staticForeach);
}


private IdentifierNumber loopName(ref Parser parser) @safe {
    enum withType = "a `static foreach` variable with a type";

    if (!parser.token.isName)
        parser.missing(withType);
    const name = parser.identifier;
    if (parser.token.isName)
        parser.missing(withType);
    return name;
}


private void staticAssert(ref Parser parser) @safe {
    const staticAssert =
        openAfterTwoKeywords(parser, Node.Kind.staticAssert);
    parser.expect(Token.Kind.parenOpen);
    parser.typeOrAssignment;
    parser.close(staticAssert);
    // The message has no meaning: dmd makes it, for a program with an error.
    const messageStart = parser.nextNode;
    while (parser.accept(Token.Kind.comma)
            && parser.token != Token.Kind.parenClose)
        parser.typeOrAssignment;
    parser.takeBack(messageStart);
    parser.expect(Token.Kind.parenClose);
    parser.expect(Token.Kind.semicolon);
}


private void localImport(ref Parser parser) @safe {
    import snakebite.frontends.syntax.skimmer: readLocalImport;

    // `auto`: the imports change.
    auto syntax = parser.syntax;
    const position = parser.token.start;
    const firstImport = syntax.imports.length;
    const firstName = syntax.declarations.length;
    parser.readWith!readLocalImport;
    foreach (i; firstName .. syntax.declarations.length) {
        const index = DeclarationIndex(i);
        const bound = syntax.declaration(index);
        const slot = declaredSlot(parser, syntax.identifierOf(bound.name));
        parser.add(Node.ofImportedName(slot, index), bound.start);
    }
    foreach (ref import_; syntax.imports.items[firstImport .. $]) {
        if (!import_.isOpen)
            continue;
        // It gives names to the template only.
        import_.isOpen = false;
        parser.addMissing(
            "an import of all names of a module in a template",
            position,
        );
    }
}


private void aliasAssign(ref Parser parser) @safe {
    const aliasAssign = parser.open(Node.Kind.aliasAssign);
    const slot = parser.templates.ownSlotOf(parser.identifier);
    if (slot.isNone)
        parser.missing("an assignment to a name of another scope");
    parser.syntax.nodes[aliasAssign].memberSlot = slot;
    parser.advance;
    parser.typeOrAssignment;
    parser.expect(Token.Kind.semicolon);
    parser.close(aliasAssign);
}


// Gives the declaration at `node` the slot of its name, when it is in a
// template.
private void setSlot(
    ref Parser parser,
    in NodeIndex node,
    in NameIndex name,
) @safe {
    if (!parser.templates.isInTemplate || parser.isInvalid)
        return;
    const slot = declaredSlot(parser, parser.syntax.identifierOf(name));
    if (!parser.isInvalid)
        parser.syntax.nodes[node].memberSlot = slot;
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
    parser.typeOrAssignment;
    setSlot(parser, alias_, name);
    parser.expect(Token.Kind.semicolon);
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

    const position = parser.syntax.positionOf(node);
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
    const outer = parser.templates.position;
    if (outer.isFunction)
        parser.missing("a template in a function");
    const template_ = templateDeclaration(parser, form, name, typeStart);
    parser.syntax.nodes[node].becomeTemplate;
    parser.close(node);
    setSlot(parser, node, name);
    if (!parser.templates.isInTemplate || parser.isInvalid)
        return;

    // The one before it with the same name gets it as an overload. For a
    // module, the rules do this: a condition can be between two of them.
    // `auto`: one of them gets it.
    auto older = parser.syntax.templates.items[0 .. template_.value];
    foreach_reverse (ref before; older)
        if (before.outer == outer.template_ && before.name == name) {
            before.nextOverload = template_;
            return;
        }
}


private void blockTemplate(ref Parser parser) @safe {
    const template_ = parser.open(Node.Kind.template_);
    parser.advance;
    const name = parser.plainName;
    templateAfterName(parser, Template.Form.block, template_, name);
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
    if (startsEnumType(parser))
        return enumType(parser);
    const enum_ = parser.open(Node.Kind.enumConstant);
    parser.advance;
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
        const typeStart =
            hasType ? Nullable!uint(start) : Nullable!uint.init;
        return templateAfterName(
            parser,
            Template.Form.constant,
            enum_,
            name,
            typeStart,
        );
    }

    const name = parser.plainName;
    parser.expect(Token.Kind.assign);
    parser.typeOrAssignment;
    setSlot(parser, enum_, name);
    if (parser.token == Token.Kind.comma)
        parser.missing("two constants in one declaration");
    parser.expect(Token.Kind.semicolon);
    parser.close(enum_);
}


private void enumType(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: hasBareQualifier;

    const enum_ = parser.open(Node.Kind.enumType);
    parser.advance;
    if (!parser.token.isName)
        return missingInstead(parser, enum_, "an enum with no name");
    parser.plainName;
    if (parser.accept(Token.Kind.colon)) {
        // A qualifier needs parentheses here.
        if (hasBareQualifier(parser))
            return parser.fail;
        parser.wholeType;
    } else
        parser.absent;
    if (parser.token == Token.Kind.semicolon)
        parser.missing("an enum with no members");
    parser.expect(Token.Kind.braceOpen);
    while (parser.token != Token.Kind.braceClose && !parser.isInvalid)
        enumMember(parser);
    parser.expect(Token.Kind.braceClose);
    parser.close(enum_);
}


private void enumMember(ref Parser parser) @safe {
    const member = parser.open(Node.Kind.enumMember);
    if (!parser.token.isName)
        parser.missing("this form of an enum member");
    parser.plainName;
    if (parser.accept(Token.Kind.assign))
        parser.typeOrAssignment;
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
    if (!parser.token.isName || parser.peek != Token.Kind.braceOpen)
        return missingInstead(
            parser,
            aggregate,
            "a struct with parameters, with no name or with no body",
        );
    parser.plainName;
    parser.add(Node.ofTypeKeyword(keyword), keywordPosition);
    parser.expect(Token.Kind.braceOpen);
    while (parser.token != Token.Kind.braceClose && !parser.isInvalid)
        aggregateMember(parser);
    parser.expect(Token.Kind.braceClose);
    parser.close(aggregate);
}


// A field with a type and a name only, or a member that this frontend does not
// have.
private void aggregateMember(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: startsType;

    if (parser.token == Token.Kind.end)
        return parser.fail;
    const field = parser.open(Node.Kind.field);
    if (parser.token.isName || startsType(parser.token)) {
        parser.wholeType;
        if (parser.token.isName && parser.peek == Token.Kind.semicolon) {
            parser.plainName;
            parser.advance;
            return parser.close(field);
        }
    }
    missingInstead(parser, field, "this member of a struct");
}
