module snakebite.frontends.syntax.members;


private:


import snakebite.frontends.syntax.functions: FunctionHead;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation:
    Block, FunctionAttributes, Node, Qualifiers, Template, Visibility;
import snakebite.frontends.syntax.token: Keyword, Token;
import std.typecons: Nullable;


// Whether the struct or the union can use the variables of the function that
// it is in.
package enum IsStatic : bool {
    no,
    yes,
}


// The members of a struct or a union, up to its `}` and that `}`. They have a
// scope of their own, and a use of a name can come before its declaration.
package void members(ref Parser parser, in IsStatic isStatic) @safe {
    import snakebite.frontends.syntax.declarations: declarationsUntilClose;
    import snakebite.frontends.syntax.numbers: NameIndex;
    import snakebite.frontends.syntax.templates:
        addTemplate, bindLaterNames, finish;

    const template_ =
        addTemplate(parser, Template.Form.members, /*name*/ NameIndex.init);
    const start = parser.token.start;
    parser.add(Node.ofRecord(template_), start);
    // Not `auto`, which is `const` here: it gets what is known.
    Template record = parser.template_(template_);
    const outerAttributes = parser.outerAttributes;
    if (outerAttributes.qualifiers != Qualifiers.none)
        parser.missing("a qualifier of a struct");
    parser.outerAttributes = outerAttributes.ofMembers;
    record.attributes.isStatic = isStatic;
    record.block = parser.addBlock(Block(start));
    parser.setTemplate(template_, record);

    const outer = parser.enterTemplate(template_);
    const isPrivate = parser.areMembersPrivate;
    parser.areMembersPrivate = false;
    parser.startBlock(record.block);
    const body_ = parser.open(Node.Kind.compound);
    declarationsUntilClose(parser);
    parser.close(body_);
    parser.areMembersPrivate = isPrivate;
    parser.outerAttributes = outerAttributes;
    if (!parser.isInvalid)
        bindLaterNames(parser, body_, parser.nextNode, /*depth*/ 0);
    finish(parser);
    parser.leaveTemplate(outer);
}


// One declaration of a struct or a union.
package void memberDeclaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.declarations: commonDeclaration;

    import snakebite.frontends.syntax.functions: readVisibility;

    Nullable!Visibility visibility;
    // With a `:`, it is for each member after it.
    if (readVisibility(parser, visibility) && parser.accept(Token.Kind.colon)) {
        parser.areMembersPrivate = visibility.get == Visibility.private_;
        return;
    }
    if (parser.accept(Token.Kind.semicolon))
        return;
    const first = parser.nextNode;
    const isCommon = commonDeclaration(parser);
    if (!isCommon)
        functionOrFields(parser, visibility);
    const isPrivate = visibility.isNull
        ? parser.areMembersPrivate
        : visibility.get == Visibility.private_;
    if (isPrivate && !parser.isInvalid)
        makePrivate(parser, first);
}


// Makes the members whose nodes start at `first` private.
private void makePrivate(ref Parser parser, in NodeIndex first) @safe {
    // Not `auto`, which is `const` here: it goes over the members.
    NodeIndex index = first;
    for (; index != parser.nextNode; index = parser.after(index)) {
        // `auto`: it changes.
        auto node = parser.node(index);
        if (!node.declaresMember)
            continue;
        node.becomePrivate;
        parser.setNode(index, node);
    }
}


// `visibility` gets the one that is after another attribute.
private void functionOrFields(
    ref Parser parser,
    ref Nullable!Visibility visibility,
) @safe {
    import snakebite.frontends.syntax.declarations: missingInstead;
    import snakebite.frontends.syntax.functions:
        readAttributesOfMember, startsGroup;
    import snakebite.frontends.syntax.types: startsType;
    import snakebite.frontends.syntax.variables: variables;

    const start = parser.token.start;
    // Not `auto`, which is `const` here: it can move.
    uint declarationStart = start;
    const node = parser.open(Node.Kind.template_);
    FunctionHead head;
    const isKnown = readAttributesOfMember(
        parser,
        head.attributes,
        visibility,
        declarationStart,
    );
    if (!isKnown)
        return missingInstead(parser, node, missingMember);
    if (head.attributes != FunctionAttributes.init) {
        const outer = parser.outerAttributes;
        if (startsGroup(parser, node, head.attributes))
            return group(parser, outer, visibility);
    }
    const isDestructor = parser.token == Token.Kind.tilde;
    if (parser.token == Keyword.this_ || isDestructor) {
        if (head.attributes.isStatic || parser.outerAttributes.isStatic
                || (isDestructor && parser.peek != Keyword.this_))
            return missingInstead(parser, node, missingMember);
        return lifetimeFunction(parser, node, head);
    }

    head.typeStart = parser.token.start;
    const isStatic = head.attributes.isStatic || head.attributes.isGshared
        || parser.outerAttributes.isStatic || parser.outerAttributes.isGshared;
    if (isStatic && parser.token.isName && parser.peek == Token.Kind.assign)
        return variables(parser, node, head.attributes, start);
    const hasNoType =
        parser.token.isName && parser.peek == Token.Kind.parenOpen;
    if (!hasNoType) {
        if (!parser.token.isName && !startsType(parser.token))
            return missingInstead(parser, node, missingMember);
        const type = parser.nextNode;
        if (isBeforeFunction(parser))
            // Most types have one token.
            parser.advance;
        else
            parser.wholeType;
        const isFunction =
            parser.token.isName && parser.peek == Token.Kind.parenOpen;
        if (!isFunction && isStatic && parser.token.isName) {
            const typeStart = Nullable!uint(head.typeStart);
            return variables(parser, node, head.attributes, start, typeStart);
        }
        if (!isFunction) {
            const FunctionAttributes onlyQualified = {
                qualifiers: head.attributes.qualifiers,
            };
            const isInGroup =
                parser.outerAttributes.qualifiers != Qualifiers.none;
            if (head.attributes != onlyQualified || declarationStart != start
                    || isInGroup)
                return missingInstead(parser, node, missingMember);
            if (head.typeStart == start)
                return fieldsAfterType(parser, node, start);
            // The qualifiers are a part of the type.
            parser.takeBack(node);
            parser.moveTo(start);
            const field = parser.open(Node.Kind.field);
            parser.wholeType;
            return fieldsAfterType(parser, field, start);
        }
        // The parameters are after the type, and it can use them.
        parser.takeBack(type);
        head.result = FunctionHead.Result.typed;
    } else if (head.typeStart == declarationStart)
        // Neither a type nor an attribute is before the name.
        return parser.fail;

    if (Identifiers.isOperator(parser.token.identifier))
        return missingInstead(parser, node, "an operator of a struct");
    const identifier = parser.token.identifier;
    head.nameNode = parser.nextNode;
    parser.plainName;
    member(parser, node, head, identifier);
}


// The `:` or the `{}` after attributes of more than one member. `outer` are the
// attributes around them, and `visibility` is the one among them.
private void group(
    ref Parser parser,
    in FunctionAttributes outer,
    in Nullable!Visibility visibility,
) @safe {
    import snakebite.frontends.syntax.declarations: declarationsUntilClose;

    if (!visibility.isNull)
        parser.missing("this attribute for more than one member");
    if (parser.accept(Token.Kind.colon))
        return;
    parser.advance;
    declarationsUntilClose(parser);
    parser.outerAttributes = outer;
}


// Whether the name of a function comes after the present token.
private bool isBeforeFunction(ref Parser parser) @safe {
    // `auto`: `next` moves it.
    auto lexer = parser.lexerAfterToken;
    return lexer.next.isName && lexer.next == Token.Kind.parenOpen;
}


private enum missingMember = "this member of a struct";


// A constructor, a destructor or a postblit, whose attributes are read. They
// have the names that dmd gives them.
private void lifetimeFunction(
    ref Parser parser,
    in NodeIndex node,
    FunctionHead head,
) @safe {
    alias WellKnown = Identifiers.WellKnown;

    const position = parser.token.start;
    const isDestructor = parser.accept(Token.Kind.tilde);
    // `auto`: `next` moves it.
    auto lexer = parser.lexerAfterToken;
    head.isPostblit = !isDestructor && lexer.next == Token.Kind.parenOpen
        && lexer.next == Keyword.this_
        && lexer.next == Token.Kind.parenClose;
    head.result = FunctionHead.Result.nothing;
    const identifier = isDestructor
        ? WellKnown.__dtor_
        : (head.isPostblit ? WellKnown.__postblit_ : WellKnown.__ctor_);
    head.nameNode =
        parser.add(Node.ofPlainName(parser.nameOf(identifier)), position);
    parser.advance;
    member(parser, node, head, identifier);
}


// The function `identifier` from its parameters on. Its node, at `node`, is
// open and has the name.
private void member(
    ref Parser parser,
    in NodeIndex node,
    in FunctionHead head,
    in IdentifierNumber identifier,
) @safe {
    import snakebite.frontends.syntax.functions: functionAfterName;
    import snakebite.frontends.syntax.templates: declaredSlot;

    const template_ = functionAfterName(parser, head);
    parser.close(node);
    if (parser.isInvalid)
        return;
    const isOverload = !parser.ownSlotOf(identifier).isNone;
    parser.setMemberSlot(node, declaredSlot(parser, identifier));
    if (isOverload)
        parser.chainToLast(template_);
}


// The names and the values of fields of one type, as in `int a, b = 2;`, or a
// member that this frontend does not have. The type starts at the byte `start`,
// and the parser made its nodes in the node `first`.
private void fieldsAfterType(
    ref Parser parser,
    in NodeIndex first,
    in uint start,
) @safe {
    import snakebite.frontends.syntax.declarations: missingInstead;
    import snakebite.frontends.syntax.templates:
        declaredSlot, endOfDeclaration;

    parser.setNode(first, Node.ofKind(Node.Kind.field));
    // Not `auto`, which is `const` here: each name gets a field.
    NodeIndex field = first;
    while (true) {
        const next = parser.peek;
        const isField = parser.token.isName && (next == Token.Kind.semicolon
            || next == Token.Kind.comma || next == Token.Kind.assign);
        if (!isField)
            return missingInstead(parser, field, missingMember);
        const identifier = parser.token.identifier;
        parser.plainName;
        if (!parser.accept(Token.Kind.assign))
            parser.absent;
        else if (parser.token == Keyword.void_)
            return missingInstead(parser, field, missingMember);
        else
            parser.wholeAssignment;
        if (parser.isInvalid)
            return;
        parser.close(field);
        parser.setMemberSlot(field, declaredSlot(parser, identifier));
        if (!parser.accept(Token.Kind.comma))
            return endOfDeclaration(parser);
        field = parser.open(Node.Kind.field);
        parser.typeAt(start);
    }
}
