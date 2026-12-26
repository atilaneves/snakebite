module snakebite.frontends.syntax.declarations;


private:


import snakebite.frontends.syntax.functions: AttributesOf;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.members: IsStatic, members;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, DeclarationIndex, GroupIndex, IdentifierNumber,
    ImportIndex, MemberSlot, NameIndex, NodeIndex;
import snakebite.frontends.syntax.parser: Parser, Validity;
import snakebite.frontends.syntax.representation:
    Declaration, EnumConstantParts, ForeachUse, FunctionAttributes, Node,
    StaticVariableParts, Template, TypeKeyword;
import snakebite.frontends.syntax.templates:
    addName, declaredSlot, endOfDeclaration, newSlot, templateDeclaration;
import snakebite.frontends.syntax.token: Keyword, Token;
import snakebite.frontends.syntax.types: aliased;
import std.typecons: Nullable;


// Reads the declaration `index` of a module that was skimmed.
package(snakebite.frontends) Validity parseDeclaration(
    ref Parser parser,
    in DeclarationIndex index,
) @safe {
    const start = parser.declaration(index).start;
    parser.isImported = true;
    parser.outerAttributes =
        attributesOf(parser, parser.declaration(index).group);
    parser.moveTo(start);
    const first = parser.nextNode;
    moduleMember(parser);
    if (parser.isInvalid)
        return parser.validity;
    // `int a, b;` is one text that gives a node to each of two declarations.
    foreach (node; parser.nodesFrom(first)) {
        // Not `auto`, which is `const` here: it goes over the declarations.
        DeclarationIndex each = parser.declarationOf(nameAt(parser, node));
        while (!each.isNone && parser.declaration(each).start != start)
            each = parser.declaration(each).next;
        // An attribute can be a name for the skimmer only.
        if (each.isNone)
            parser.missingAt(node);
        parser.setNode(each, node);
    }
    return parser.validity;
}


// The attributes of `group`, which can be none, and of the ones around it.
private FunctionAttributes attributesOf(
    ref Parser parser,
    in GroupIndex group,
) @safe {
    import snakebite.frontends.syntax.functions: attributesOfGroup;

    if (group.isNone)
        return FunctionAttributes.init;
    const known = parser.group(group);
    if (!known.attributes.isNull)
        return known.attributes.get;
    const outer = attributesOf(parser, known.outer);
    parser.moveTo(known.start);
    const attributes = attributesOfGroup(parser).within(outer);
    parser.setAttributes(group, attributes);
    return attributes;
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


// Reads a declaration of the module of the program, or attributes and the
// declarations in the `{}` after them.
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
    const outer = parser.outerAttributes;
    if (moduleMember(parser) == AttributesOf.manyDeclarations) {
        if (parser.accept(Token.Kind.colon))
            return;
        parser.advance;
        while (parser.token != Token.Kind.braceClose
                && parser.token != Token.Kind.end)
            if (!parser.accept(Token.Kind.semicolon))
                moduleDeclaration(parser);
        parser.expect(Token.Kind.braceClose);
        parser.outerAttributes = outer;
        return;
    }
    if (parser.isInvalid)
        return;
    foreach (declared; parser.nodesFrom(node)) {
        const declaration = Declaration(
            name: nameAt(parser, declared),
            start: start,
            node: declared,
        );
        parser.declare(declaration);
    }
}


// A declaration that gives a name to the module, as one node, or more for
// `int a, b;`.
private AttributesOf moduleMember(ref Parser parser) @safe {
    import snakebite.frontends.syntax.functions: functionOrVariables;

    const isKnown = knownDeclaration(parser);
    if (isKnown)
        return AttributesOf.oneDeclaration;
    if (parser.token == Keyword.class_ || parser.token == Keyword.interface_
            || parser.token == Keyword.mixin_)
        parser.missingAtToken("this declaration");
    return functionOrVariables(parser);
}


// The name of the declaration at `node`.
private NameIndex nameAt(ref Parser parser, in NodeIndex node) @safe {
    if (parser.node(node).kind == Node.Kind.missing)
        parser.missingAt(node);
    return parser.node(nameNodeOf(parser, node)).name;
}


private NodeIndex nameNodeOf(ref Parser parser, in NodeIndex node) @safe {
    const kind = parser.node(node).kind;
    if (kind == Node.Kind.enumConstant)
        return parser.parts!EnumConstantParts(node).name;
    return kind == Node.Kind.staticVariable
        ? parser.parts!StaticVariableParts(node).name
        : parser.firstChild(node);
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
    else if (startsAggregate(parser.token))
        aggregate(parser, IsStatic.no);
    else
        return false;
    return true;
}


private bool startsAggregate(in Token token) @safe @nogc nothrow pure {
    return token == Keyword.struct_ || token == Keyword.union_;
}


// The declarations in the block of a template or in a struct.
package void declarationsUntilClose(ref Parser parser) @safe {
    while (parser.token != Token.Kind.braceClose
            && parser.token != Token.Kind.end)
        declaration(parser);
    parser.expect(Token.Kind.braceClose);
}


// One declaration of a template, of a function or of a struct.
package void declaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.functions: functionOrVariables;
    import snakebite.frontends.syntax.members: memberDeclaration;

    if (parser.isInMembers)
        return memberDeclaration(parser);
    // Nothing outside the template or the function can name what it declares:
    // this frontend has no `a.b` for a template `a`.
    while (parser.token == Keyword.private_ || parser.token == Keyword.public_)
        parser.advance;
    if (parser.accept(Token.Kind.semicolon) || commonDeclaration(parser))
        return;

    functionOrVariables(parser);
}


// A declaration that a template, a function and a struct can have. False, with
// nothing read, for another one.
package bool commonDeclaration(ref Parser parser) @safe {
    if (parser.token == Keyword.static_) {
        const next = parser.peek;
        if (next == Keyword.if_)
            staticIf(parser);
        else if (next == Keyword.foreach_ || next == Keyword.foreach_reverse_)
            staticForeach(parser);
        else if (next == Keyword.assert_)
            staticAssert(parser);
        else if (startsAggregate(next)) {
            parser.advance;
            aggregate(parser, IsStatic.yes);
        } else
            return false;
        return true;
    }
    if (parser.token == Keyword.import_) {
        localImport(parser);
        return true;
    }
    if (parser.token.isName && parser.peek == Token.Kind.assign) {
        aliasAssign(parser);
        return true;
    }
    return knownDeclaration(parser);
}


// `{ ... }` or one declaration, as one node. In a function, it can have each
// statement.
private void blockOrDeclaration(ref Parser parser) @safe {
    if (parser.templatePosition.isFunction)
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
    if (parser.templatePosition.isFunction)
        parser.missing("a `static foreach` in a function");
    const isReverse = parser.peek == Keyword.foreach_reverse_;
    const staticForeach = openAfterTwoKeywords(parser, Node.Kind.staticForeach);
    parser.expect(Token.Kind.parenOpen);

    const formPosition = parser.token.start;
    const first = loopName(parser);
    const hasIndex = parser.accept(Token.Kind.comma);
    const element = hasIndex ? loopName(parser) : first;
    parser.expect(Token.Kind.semicolon);
    const use = ForeachUse(hasIndex, isReverse);
    parser.add(Node.ofForeach(use), formPosition);
    parser.wholeAssignment;
    if (parser.accept(Token.Kind.range))
        parser.wholeAssignment;
    else
        parser.absent;
    parser.expect(Token.Kind.parenClose);

    // The names are visible in the body, and not in the sequence.
    const slot = newSlot(parser, element);
    const indexSlot = hasIndex ? newSlot(parser, first) : MemberSlot.init;
    blockOrDeclaration(parser);
    parser.hideSlot(slot);
    if (hasIndex)
        parser.hideSlot(indexSlot);
    parser.setMemberSlot(staticForeach, slot);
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
    const identifier = parser.identifierOf(name);
    if (parser.isInMembers && Identifiers.isOperator(identifier))
        parser.missing("an operator of a struct");
    const slot = declaredSlot(parser, identifier);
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
package void missingInstead(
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
    if (parser.templatePosition.isFunction)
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
    parser.expect(Token.Kind.assign);
    parser.wholeAssignment;
    setSlot(parser, enum_, name);
    endOfDeclaration(parser);
    parser.close(enum_);
}


private void enumType(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: hasBareQualifier;

    if (!parser.peek.isName)
        return enumWithNoName(parser);
    const enum_ = parser.open(Node.Kind.enumType);
    parser.advance;
    const name = parser.plainName;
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
    setSlot(parser, enum_, name);
    parser.close(enum_);
}


// `enum { a, b }`: each member is a constant of its own.
private void enumWithNoName(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: hasBareQualifier;

    const first = parser.open(Node.Kind.enumConstant);
    parser.advance;
    const hasBase = parser.accept(Token.Kind.colon);
    if (hasBase) {
        // A qualifier needs parentheses here.
        if (hasBareQualifier(parser))
            return parser.fail;
        // The first member has the nodes of the type.
        parser.wholeType;
    }
    parser.expect(Token.Kind.braceOpen);
    const isTyped = startsWithType(parser);
    if (hasBase && isTyped)
        parser.missing("a type of the first member of an enum with a type");
    if (!hasBase)
        typeOfMember(parser, isTyped);
    // Not `auto`, which is `const` here: a member with no value follows from
    // the one before it.
    IdentifierNumber before = nameOfMember(parser);
    const base = hasBase ? before : IdentifierNumber.init;
    const position = parser.token.start;
    const name = parser.plainName;
    if (isTyped || parser.token == Token.Kind.assign)
        valueOfMember(parser);
    else if (hasBase)
        parser.absent;
    else
        parser.addInteger(/*value*/ 0, position);
    endOfMember(parser, first, name);
    while (parser.token != Token.Kind.braceClose && !parser.isInvalid)
        before = laterMember(parser, before, base);
    parser.expect(Token.Kind.braceClose);
    if (parser.templatePosition.isFunction && usesLaterName(parser, first))
        parser.missing("an enum member in the value of one before it");
}


// Reads a member of an enum with no name that is after the one with the name
// `before`; returns its name. The first member, `base`, has the type of the
// enum, if that has one.
private IdentifierNumber laterMember(
    ref Parser parser,
    in IdentifierNumber before,
    in IdentifierNumber base,
) @safe {
    const member = parser.open(Node.Kind.enumConstant);
    const position = parser.token.start;
    const isTyped = startsWithType(parser);
    const hasValue = isTyped || parser.peek == Token.Kind.assign;
    if (isTyped || !hasValue)
        typeOfMember(parser, isTyped);
    else
        typeOfEnum(parser, base, position);
    const identifier = nameOfMember(parser);
    const name = parser.plainName;
    if (hasValue)
        valueOfMember(parser);
    else {
        const successor = parser.open(Node.Kind.successor);
        addName(parser, before, position);
        typeOfEnum(parser, base, position);
        parser.close(successor);
    }
    endOfMember(parser, member, name);
    return identifier;
}


// Whether the member of an enum at the position has a type of its own.
private bool startsWithType(ref Parser parser) @safe {
    if (parser.token == Token.Kind.at_)
        parser.missing("an attribute of an enum member");
    const next = parser.peek;
    return !parser.token.isName || (next != Token.Kind.assign
        && next != Token.Kind.comma && next != Token.Kind.braceClose);
}


private void typeOfMember(ref Parser parser, in bool isTyped) @safe {
    if (isTyped)
        parser.wholeType;
    else
        parser.absent;
}


// Adds the type of the enum whose first member is `base`, if it has one.
private void typeOfEnum(
    ref Parser parser,
    in IdentifierNumber base,
    in uint position,
) @safe {
    if (base.isNone)
        return parser.absent;
    const type = parser.open(Node.Kind.typeof_);
    addName(parser, base, position);
    parser.close(type);
}


private IdentifierNumber nameOfMember(ref Parser parser) @safe {
    return parser.token.isName
        ? parser.token.identifier
        : IdentifierNumber.init;
}


private void valueOfMember(ref Parser parser) @safe {
    parser.expect(Token.Kind.assign);
    parser.wholeAssignment;
}


private void endOfMember(
    ref Parser parser,
    in NodeIndex member,
    in NameIndex name,
) @safe {
    if (parser.isInvalid)
        return;
    setSlot(parser, member, name);
    parser.close(member);
    if (parser.token != Token.Kind.braceClose)
        parser.expect(Token.Kind.comma);
}


// Whether one of the nodes from `first` on is a use of a name that the
// template of the position declares after it.
private bool usesLaterName(ref Parser parser, in NodeIndex first) @safe {
    foreach (i; first.value .. parser.nextNode.value) {
        const node = parser.node(NodeIndex(i));
        if (node.kind == Node.Kind.name
                && !parser.ownSlotOf(parser.identifierOf(node.name)).isNone)
            return true;
    }
    return false;
}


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


private void aggregate(ref Parser parser, in IsStatic isStatic) @safe {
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
    // The members can use the name.
    setSlot(parser, aggregate, name);
    members(parser, isStatic);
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
    members(parser, IsStatic.no);
    setSlot(parser, aggregate, template_.name);
    parser.close(aggregate);
}
