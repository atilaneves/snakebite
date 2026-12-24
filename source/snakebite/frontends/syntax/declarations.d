module snakebite.frontends.syntax.declarations;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.parser: Parser, Validity;
import snakebite.frontends.syntax.representation:
    BasicType, Declaration, ForeachUse, Node, Representation, Template,
    TypeKeyword;
import snakebite.frontends.syntax.templates:
    declaredSlot, templateDeclaration;
import snakebite.frontends.syntax.token: Keyword, Token;


// Reads the declaration with the index `declaration` of a module that was
// skimmed.
package(snakebite.frontends) Validity parseDeclaration(
    Representation* syntax, Identifiers* identifiers, in uint declaration,
) @safe {
    auto parser = Parser(syntax, identifiers);
    parser.moveTo(syntax.declarations[declaration].start);
    const node = parser.nextNode;
    if (!knownDeclaration(parser))
        parser.addMissing("this declaration",
            syntax.declarations[declaration].start);
    syntax.declarations[declaration].node = node;
    return parser.validity;
}


// Reads the condition with the index `condition` of a module that was
// skimmed.
package(snakebite.frontends) Validity parseCondition(
    Representation* syntax, Identifiers* identifiers, in uint condition,
) @safe {
    auto parser = Parser(syntax, identifiers);
    parser.moveTo(syntax.conditions[condition].start);
    const node = parser.nextNode;
    parser.expect(Token.Kind.parenOpen);
    parser.expression;
    parser.expect(Token.Kind.parenClose);
    syntax.conditions[condition].node = node;
    return parser.validity;
}


// Reads a declaration of the module of the program, unless it is a function
// or a variable. Returns whether it did.
package bool moduleDeclaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.skimmer: readImport;

    if (parser.token == Keyword.import_) {
        parser.readWith!readImport;
        return true;
    }
    if (parser.token == Keyword.static_ && parser.peek == Keyword.assert_) {
        staticAssert(parser);
        return true;
    }
    const start = parser.token.start;
    const node = parser.nextNode;
    if (!knownDeclaration(parser))
        return false;
    if (parser.validity == Validity.invalid)
        return true;
    Declaration declaration = {
        name: nameOf(*parser.syntax, node),
        start: start,
        node: node,
    };
    parser.syntax.declare(declaration);
    return true;
}


// The index of the name of the declaration at `node`.
private uint nameOf(ref const Representation syntax, in uint node)
    @safe @nogc nothrow pure
{
    // The name of a constant is after its type.
    const nameNode = syntax.nodes[node].kind == Node.Kind.enumConstant
        ? syntax.after(node + 1) : node + 1;
    return syntax.nodes[nameNode].operand;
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


// The declarations in the block of a template or of a function literal.
package void declarationsUntilClose(ref Parser parser) @safe {
    while (parser.token != Token.Kind.braceClose
            && parser.token != Token.Kind.end)
        declaration(parser);
    parser.expect(Token.Kind.braceClose);
}


private void declaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.skimmer: skipDeclaration;

    if (parser.accept(Token.Kind.semicolon))
        return;
    // Only a use from another scope reads the visibility of a member, and
    // this frontend has no such use.
    if (parser.token == Keyword.private_ || parser.token == Keyword.public_) {
        parser.advance;
        return declaration(parser);
    }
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
        "this declaration in a template", parser.token.start);
    parser.readWith!skipDeclaration;
}


// `{ ... }` or one declaration, as one node.
private void blockOrDeclaration(ref Parser parser) @safe {
    const block = parser.open(Node.Kind.compound);
    if (parser.accept(Token.Kind.braceOpen))
        declarationsUntilClose(parser);
    else
        declaration(parser);
    parser.close(block);
}


private void staticIf(ref Parser parser) @safe {
    const staticIf = parser.open(Node.Kind.staticIf);
    parser.advance;
    parser.advance;
    parser.expect(Token.Kind.parenOpen);
    parser.expression;
    parser.expect(Token.Kind.parenClose);
    blockOrDeclaration(parser);
    if (parser.accept(Keyword.else_))
        blockOrDeclaration(parser);
    else
        parser.absent;
    parser.close(staticIf);
}


private void staticForeach(ref Parser parser) @safe {
    const staticForeach = parser.open(Node.Kind.staticForeach);
    parser.advance;
    const isReverse = parser.token == Keyword.foreach_reverse_;
    parser.advance;
    parser.expect(Token.Kind.parenOpen);

    const formPosition = parser.token.start;
    const first = loopName(parser);
    const hasIndex = parser.accept(Token.Kind.comma);
    const element = hasIndex ? loopName(parser) : first;
    parser.expect(Token.Kind.semicolon);
    parser.add(Node.Kind.foreachForm,
        ForeachUse(hasIndex, isReverse).packed, 0, formPosition);
    parser.assignment;
    if (parser.accept(Token.Kind.range))
        parser.assignment;
    else
        parser.absent;
    parser.expect(Token.Kind.parenClose);

    // The names are visible in the body, and not in the sequence.
    const slot = parser.templates.add(element);
    if (hasIndex)
        parser.templates.add(first);
    blockOrDeclaration(parser);
    parser.templates.hide(slot);
    if (hasIndex)
        parser.templates.hide(slot + 1);
    parser.syntax.nodes[staticForeach].small = cast(ushort) slot;
    parser.close(staticForeach);
}


private uint loopName(ref Parser parser) @safe {
    if (!parser.token.isName)
        parser.missing("a `static foreach` variable with a type");
    const identifier = parser.name;
    if (parser.token.isName)
        parser.missing("a `static foreach` variable with a type");
    return identifier;
}


private void staticAssert(ref Parser parser) @safe {
    const staticAssert = parser.open(Node.Kind.staticAssert);
    parser.advance;
    parser.advance;
    parser.expect(Token.Kind.parenOpen);
    parser.assignment;
    parser.close(staticAssert);
    // The message has no meaning: dmd makes it, for a program with an error.
    const messageStart = parser.nextNode;
    const mark = parser.templates.mark;
    while (parser.accept(Token.Kind.comma)
            && parser.token != Token.Kind.parenClose)
        parser.assignment;
    parser.takeBack(messageStart, mark);
    parser.expect(Token.Kind.parenClose);
    parser.expect(Token.Kind.semicolon);
}


private void localImport(ref Parser parser) @safe {
    import snakebite.frontends.syntax.skimmer: readLocalImport;

    auto syntax = parser.syntax;
    const position = parser.token.start;
    const firstImport = syntax.imports.length;
    const firstName = syntax.declarations.length;
    parser.readWith!readLocalImport;
    foreach (index; firstName .. syntax.declarations.length) {
        const identifier =
            syntax.names[syntax.declarations[index].name];
        parser.add(Node.Kind.importedName, declaredSlot(parser, identifier),
            index, syntax.declarations[index].start);
    }
    foreach (index; firstImport .. syntax.imports.length) {
        if (!syntax.imports[index].isOpen)
            continue;
        // It gives names to the template only.
        syntax.imports[index].isOpen = false;
        parser.addMissing(
            "an import of all names of a module in a template", position);
    }
}


private void aliasAssign(ref Parser parser) @safe {
    const aliasAssign = parser.open(Node.Kind.aliasAssign);
    const known = parser.templates.find(parser.name);
    if (known.isNull || known.get.level != parser.templates.level)
        parser.missing("an assignment to a name of another scope");
    parser.syntax.nodes[aliasAssign].small = cast(ushort) known.get.slot;
    parser.advance;
    parser.assignmentOrType;
    parser.expect(Token.Kind.semicolon);
    parser.close(aliasAssign);
}


// Adds the node of the name that a declaration gives. Returns its index in
// `Representation.names`.
private uint nameNode(ref Parser parser) @safe {
    const position = parser.token.start;
    const name = parser.syntax.nameOf(parser.name);
    parser.add(Node.Kind.name, 0, name, position);
    return name;
}


// Gives the declaration at `node` the slot of its name, when it is in a
// template.
private void setSlot(ref Parser parser, in uint node, in uint name) @safe {
    if (parser.templates.level == 0
            || parser.validity == Validity.invalid)
        return;
    parser.syntax.nodes[node].small = cast(ushort)
        declaredSlot(parser, parser.syntax.names[name]);
}


private void aliasDeclaration(ref Parser parser) @safe {
    const alias_ = parser.open(Node.Kind.alias_);
    parser.advance;
    if (!parser.token.isName || (parser.peek != Token.Kind.assign
            && parser.peek != Token.Kind.parenOpen))
        return missingInstead(
            parser, alias_, "this form of an alias declaration");
    const name = nameNode(parser);
    if (parser.token == Token.Kind.parenOpen) {
        templateDeclaration(parser, Template.Form.alias_, name);
        return endTemplate(parser, alias_, name);
    }
    parser.expect(Token.Kind.assign);
    parser.assignmentOrType;
    setSlot(parser, alias_, name);
    parser.expect(Token.Kind.semicolon);
    parser.close(alias_);
}


// Makes the node at `node`, which has no children yet, one for a construct
// that this frontend does not have, and goes after the declaration.
private void missingInstead(
    ref Parser parser, in uint node, in char[] construct,
) @safe {
    import snakebite.frontends.syntax.skimmer: skipDeclaration;

    const position = parser.syntax.positions[node];
    parser.takeBack(node, parser.templates.mark);
    parser.addMissing(construct, position);
    parser.moveTo(position);
    parser.readWith!skipDeclaration;
}


// Ends the declaration of a template at `node`.
private void endTemplate(ref Parser parser, in uint node, in uint name) @safe {
    auto syntax = parser.syntax;
    syntax.nodes[node].kind = Node.Kind.template_;
    parser.close(node);
    if (parser.templates.level == 0
            || parser.validity == Validity.invalid)
        return;
    setSlot(parser, node, name);

    // The one before it with the same name gets it as an overload.
    const record = syntax.nodes[node + 2].operand;
    foreach_reverse (index; 0 .. record) {
        auto before = &syntax.templates[index];
        if (before.outer != syntax.templates[record].outer
                || before.name != name)
            continue;
        before.nextOverload = record;
        return;
    }
}


private void blockTemplate(ref Parser parser) @safe {
    const template_ = parser.open(Node.Kind.template_);
    parser.advance;
    const name = nameNode(parser);
    templateDeclaration(parser, Template.Form.block, name);
    endTemplate(parser, template_, name);
}


// Whether the `enum` at the position is a type and not a constant.
private bool startsEnumType(ref Parser parser) @safe {
    auto lexer = parser.lexerAfterToken;
    const first = lexer.next;
    if (first == Token.Kind.braceOpen || first == Token.Kind.colon)
        return true;
    const second = lexer.next;
    return first.isName && (second == Token.Kind.braceOpen
        || second == Token.Kind.colon || second == Token.Kind.semicolon);
}


private void enumDeclaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: type;

    if (startsEnumType(parser))
        return enumType(parser);
    const enum_ = parser.open(Node.Kind.enumConstant);
    parser.advance;
    const typeStart = parser.token.start;
    const mark = parser.templates.mark;
    const next = parser.peek;
    const hasType = !parser.token.isName
        || (next != Token.Kind.assign && next != Token.Kind.parenOpen);
    if (hasType)
        type(parser);
    else
        parser.absent;
    if (parser.token.isName && parser.peek == Token.Kind.parenOpen) {
        // The parameters are after the type, and it can use them.
        parser.takeBack(enum_ + 1, mark);
        const name = nameNode(parser);
        enum uint noType = 0;
        templateDeclaration(parser, Template.Form.constant, name,
            hasType ? typeStart : noType);
        return endTemplate(parser, enum_, name);
    }

    const name = nameNode(parser);
    parser.expect(Token.Kind.assign);
    parser.assignment;
    setSlot(parser, enum_, name);
    if (parser.token == Token.Kind.comma)
        parser.missing("two constants in one declaration");
    parser.expect(Token.Kind.semicolon);
    parser.close(enum_);
}


private void enumType(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: type;

    const enum_ = parser.open(Node.Kind.enumType);
    parser.advance;
    if (!parser.token.isName)
        return missingInstead(parser, enum_, "an enum with no name");
    nameNode(parser);
    if (parser.accept(Token.Kind.colon))
        type(parser);
    else
        parser.absent;
    if (parser.token == Token.Kind.semicolon)
        parser.missing("an enum with no members");
    parser.expect(Token.Kind.braceOpen);
    while (parser.token != Token.Kind.braceClose) {
        const member = parser.open(Node.Kind.enumMember);
        if (!parser.token.isName)
            parser.missing("this form of an enum member");
        nameNode(parser);
        if (parser.accept(Token.Kind.assign))
            parser.assignment;
        else
            parser.absent;
        parser.close(member);
        if (parser.token != Token.Kind.braceClose)
            parser.expect(Token.Kind.comma);
        if (parser.validity == Validity.invalid)
            return;
    }
    parser.advance;
    parser.close(enum_);
}


private void aggregate(ref Parser parser) @safe {
    import snakebite.frontends.syntax.skimmer: skipDeclaration;
    import snakebite.frontends.syntax.types: startsType, type;

    const aggregate = parser.open(Node.Kind.aggregate);
    const keyword = parser.token == Keyword.union_
        ? TypeKeyword.union_ : TypeKeyword.struct_;
    const keywordPosition = parser.token.start;
    parser.advance;
    if (!parser.token.isName || parser.peek != Token.Kind.braceOpen)
        return missingInstead(parser, aggregate,
            "a struct with parameters, with no name or with no body");
    nameNode(parser);
    parser.add(Node.Kind.typeKeyword, keyword, 0, keywordPosition);
    parser.expect(Token.Kind.braceOpen);
    while (parser.token != Token.Kind.braceClose) {
        if (parser.token == Token.Kind.end)
            return parser.fail;
        const start = parser.token.start;
        const first = parser.nextNode;
        const mark = parser.templates.mark;
        const field = parser.open(Node.Kind.field);
        if (parser.token.isName || startsType(parser.token)) {
            type(parser);
            if (parser.token.isName && parser.peek == Token.Kind.semicolon) {
                nameNode(parser);
                parser.advance;
                parser.close(field);
                continue;
            }
        }
        parser.takeBack(first, mark);
        parser.addMissing("this member of a struct", start);
        parser.moveTo(start);
        parser.readWith!skipDeclaration;
    }
    parser.advance;
    parser.close(aggregate);
}
