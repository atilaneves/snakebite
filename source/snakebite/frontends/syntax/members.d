module snakebite.frontends.syntax.members;


private:


import snakebite.frontends.syntax.functions: FunctionHead;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    AttributeIndex, IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation:
    Block, FieldParts, FunctionAttributes, Node, Qualifiers, Template,
    Visibility;
import snakebite.frontends.syntax.restored: setUntilEnd;
import snakebite.frontends.syntax.token: Keyword, Token;
import std.typecons: nullable, Nullable;


// Whether the members are those of a class or an interface.
package enum IsClassOrInterface : bool {
    no,
    yes,
}


// The members of a type, up to its `}` and that `}`. A use of a name can come
// before its declaration, so the members have a scope of their own. Most
// structs of C have fields only and use none of their names in the text: such a
// struct gets no scope. `attributes` are those of the declaration.
package void members(
    ref Parser parser,
    in IsClassOrInterface isClassOrInterface,
    in FunctionAttributes attributes,
) @safe {
    import snakebite.frontends.syntax.declarations: declarationsUntilClose;
    import snakebite.frontends.syntax.templates: bindLaterNames, finish;

    const outerAttributes = parser.outerAttributes;
    if (outerAttributes.qualifiers != Qualifiers.none)
        parser.missing("a qualifier of a type with members");
    const attributesAround = parser.outerAttributes
        .setUntilEnd(attributes.within(outerAttributes).ofMembers);
    const visibilityAround =
        parser.memberVisibility.setUntilEnd(Visibility.public_);
    const outer = parser.templatePosition;
    auto scope_ = MembersScope(isClassOrInterface, attributes, parser.nextNode);
    parser.absent;
    const body_ = parser.open(Node.Kind.compound);
    if (isClassOrInterface)
        scope_.start(parser);
    const isEnd = !isClassOrInterface && plainFields(parser, scope_);
    if (!isEnd)
        declarationsUntilClose(parser);
    parser.close(body_);
    if (isEnd && scope_.usesField(parser))
        scope_.start(parser);
    if (!scope_.isStarted)
        return;
    if (!parser.isInvalid)
        bindLaterNames(parser, body_, parser.nextNode, /*depth*/ 0);
    finish(parser);
    parser.leaveTemplate(outer);
}


// The scope of the members of a type, a `Template` of the form `members` or
// `classMembers`, which the parser can make after it read some of the fields.
private struct MembersScope {
    private IsClassOrInterface _isClass;
    // Those of the declaration of the type.
    private FunctionAttributes _attributes;
    // The node of the record of the scope, before the one of the members. It is
    // absent when there is no scope.
    private NodeIndex _record;
    private bool _isStarted;

    // One that is started already.
    private static MembersScope started() @safe @nogc nothrow pure {
        MembersScope result;
        result._isStarted = true;
        return result;
    }

    private bool isStarted() const @safe @nogc nothrow pure {
        return _isStarted;
    }

    private NodeIndex members() const @safe @nogc nothrow pure {
        return NodeIndex(_record.value + 1);
    }

    private NodeIndex firstField() const @safe @nogc nothrow pure {
        return NodeIndex(members.value + 1);
    }

    // Goes into the scope if it did not start before. It gets the fields before
    // the node `open`.
    private void start(ref Parser parser, in NodeIndex open) @safe {
        import snakebite.frontends.syntax.numbers: NameIndex;
        import snakebite.frontends.syntax.templates:
            addTemplate, declaredSlot, moveInto;

        if (isStarted)
            return;
        const template_ = addTemplate(
            parser,
            _isClass ? Template.Form.classMembers : Template.Form.members,
            /*name*/ NameIndex.init,
        );
        parser.setNode(_record, Node.ofRecord(template_));
        // Not `auto`, which is `const` here: it gets what is known.
        Template record = parser.template_(template_);
        record.attributes = _attributes;
        record.block =
            parser.addBlock(Block(parser.positionOf(members), members));
        parser.setTemplate(template_, record);
        parser.enterTemplate(template_);
        _isStarted = true;
        moveInto(parser, firstField);
        // Not `auto`, which is `const` here: it goes over the fields.
        NodeIndex field = firstField;
        for (; field != open; field = parser.after(field)) {
            const name = parser.parts!FieldParts(field).name;
            const identifier = parser.identifierOf(parser.node(name).name);
            parser.setMemberSlot(field, declaredSlot(parser, identifier));
        }
    }

    private void start(ref Parser parser) @safe {
        start(parser, parser.nextNode);
    }

    // Whether the text of the fields has the name of one of them.
    private bool usesField(ref Parser parser) const @safe {
        foreach (i; firstField.value .. parser.nextNode.value) {
            const node = parser.node(NodeIndex(i));
            if (!node.isIdentifier)
                continue;
            const used = parser.identifierOf(node.name);
            // Not `auto`, which is `const` here: it goes over the fields.
            NodeIndex field = firstField;
            for (; field != parser.nextNode; field = parser.after(field)) {
                const name = parser.parts!FieldParts(field).name;
                if (parser.identifierOf(parser.node(name).name) == used)
                    return true;
            }
        }
        return false;
    }
}


// Reads fields up to another member, or up to the `}` of the struct and that
// `}`. The first thing that needs `scope_` starts it. Returns whether the
// struct ended.
private bool plainFields(ref Parser parser, ref MembersScope scope_) @safe {
    import snakebite.frontends.syntax.types: basicTypeOf;

    while (!parser.isInvalid) {
        if (parser.token == Token.Kind.braceClose) {
            parser.advance;
            return true;
        }
        const start = parser.token.start;
        const field = parser.nextNode;
        const numTemplates = parser.numTemplates;
        const canBeField =
            parser.token.isName || !basicTypeOf(parser.token).isNull;
        if (canBeField) {
            parser.open(Node.Kind.field);
            parser.wholeType;
            if (parser.numTemplates == numTemplates && startsField(parser)) {
                fieldsAfterType(
                    parser,
                    field,
                    TypeOfFields(start),
                    parser.outerAttributes.lastUserAttribute,
                    scope_,
                );
                if (scope_.isStarted)
                    return false;
                continue;
            }
            parser.takeBack(field);
            parser.moveTo(start);
        }
        scope_.start(parser);
        return false;
    }
    return true;
}


// Whether the name of a field is at the position.
private bool startsField(ref Parser parser) @safe {
    if (!parser.token.isName)
        return false;
    const next = parser.peek;
    return next == Token.Kind.semicolon || next == Token.Kind.comma
        || next == Token.Kind.assign;
}


// Whether the initializer at the position is one literal.
private bool isLiteral(ref Parser parser) @safe {
    const isOne = parser.token == Token.Kind.integer
        || parser.token == Keyword.true_ || parser.token == Keyword.false_
        || parser.token == Keyword.null_;
    const next = parser.peek;
    return isOne && (next == Token.Kind.semicolon || next == Token.Kind.comma);
}


// One declaration of a struct, a union or a class.
package void memberDeclaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.declarations:
        commonDeclaration, declarationsUntilClose;
    import snakebite.frontends.syntax.functions: readVisibility;

    Nullable!Visibility visibility;
    // With a `:`, it is for each member after it.
    if (readVisibility(parser, visibility) && parser.accept(Token.Kind.colon)) {
        parser.memberVisibility = visibility.get;
        return;
    }
    // It is for each member in the braces.
    if (!visibility.isNull && parser.token == Token.Kind.braceOpen) {
        const outer = parser.memberVisibility;
        parser.memberVisibility = visibility.get;
        parser.advance;
        declarationsUntilClose(parser);
        parser.memberVisibility = outer;
        return;
    }
    if (parser.accept(Token.Kind.semicolon))
        return;
    const first = parser.nextNode;
    const aroundThis =
        parser.ownVisibility.setUntilEnd(Nullable!Visibility.init);
    const isCommon = commonDeclaration(parser);
    if (!isCommon)
        functionOrFields(parser, visibility);
    // dmd: "conflicting visibility attribute".
    if (!visibility.isNull && !parser.ownVisibility.isNull)
        return parser.fail;
    const own = visibility.get(parser.ownVisibility.get(parser.memberVisibility));
    if (own != Visibility.public_ && !parser.isInvalid)
        restrictUse(parser, first);
}


// Makes the members whose nodes start at `index` ones that not each module can
// use.
private void restrictUse(ref Parser parser, NodeIndex index) @safe {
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
    import snakebite.frontends.syntax.declarations:
        aggregate, commonDeclaration, missingInstead, startsAggregate;
    import snakebite.frontends.syntax.attributes: passUserAttribute;
    import snakebite.frontends.syntax.functions:
        applyToOthers, hasOnlyUserAttributes, isKnownAttribute,
        readAttributesOfMember, startFunction, startsGroup,
        startsNamedDeclaration, startsStartFunction;
    import snakebite.frontends.syntax.restored: setUntilEnd;
    import snakebite.frontends.syntax.templates: declaredSlot;
    import snakebite.frontends.syntax.types: functionTypeMessage, startsType;
    import snakebite.frontends.syntax.variables: variables;

    const numPassed = parser.numPassedAttributes;
    const node = parser.open(Node.Kind.template_);
    FunctionHead head;
    while (parser.token == Token.Kind.at_ && !isKnownAttribute(parser.peek)) {
        parser.advance;
        passUserAttribute(parser, head.attributes);
    }
    const start = parser.token.start;
    // Not `auto`, which is `const` here: it can move.
    uint declarationStart = start;
    const firstUser = head.attributes.lastUserAttribute;
    const isKnown = readAttributesOfMember(
        parser,
        head.attributes,
        visibility,
        declarationStart,
        head.seen,
    );
    if (!isKnown)
        return missingInstead(parser, node, "an attribute of a member");
    if (head.attributes != FunctionAttributes.init) {
        const outer = parser.outerAttributes;
        if (startsGroup(parser, node, head.attributes, numPassed))
            return group(parser, outer, visibility);
        if (startsAggregate(parser.token)) {
            parser.takeBack(node);
            return aggregate(parser, head.attributes);
        }
        if (hasOnlyUserAttributes(head.attributes)
                && startsNamedDeclaration(parser)) {
            applyToOthers(parser, node, head.attributes);
            commonDeclaration(parser);
            parser.outerAttributes = outer;
            return;
        }
    }
    if (startsStartFunction(parser)) {
        startFunction(parser, head);
        parser.close(node);
        if (parser.isInvalid)
            return;
        // Each has a name that nothing else has.
        const name = parser.identifierOf(parser.node(head.nameNode).name);
        return parser.setMemberSlot(node, declaredSlot(parser, name));
    }
    head.attributes.visibility = visibility.get(parser.memberVisibility);
    const isDestructor = parser.token == Token.Kind.tilde;
    if (parser.token == Keyword.this_ || isDestructor) {
        if (isDestructor && parser.peek != Keyword.this_)
            return missingInstead(parser, node, "an unknown member of a type");
        // `static { this() {} }`, and forms like it.
        if (head.attributes.isStatic || parser.outerAttributes.isStatic)
            return missingInstead(
                parser,
                node,
                "a static constructor or destructor in this form",
            );
        return lifetimeFunction(parser, node, head);
    }

    head.typeStart = parser.token.start;
    const isStatic = head.attributes.isStatic || head.attributes.isGshared
        || parser.outerAttributes.isStatic || parser.outerAttributes.isGshared;
    if (isStatic && parser.token.isName && parser.peek == Token.Kind.assign) {
        // One has to be directly before the name.
        const hasStorageClass = declarationStart != parser.token.start
            || (declarationStart == start && !firstUser.isNone);
        return hasStorageClass
            ? variables(parser, node, head.attributes, start)
            : parser.fail;
    }
    const hasNoType =
        parser.token.isName && parser.peek == Token.Kind.parenOpen;
    if (!hasNoType) {
        if (!parser.token.isName && !startsType(parser.token))
            return missingInstead(parser, node, missingAt(parser.token));
        const outerOfType = parser.typeAttributes.setUntilEnd(
            head.attributes.within(parser.outerAttributes).nullable,
        );
        const type = parser.nextNode;
        if (isBeforeFunction(parser))
            // Most types have one token.
            parser.advance;
        else if (isDelegateType(parser))
            return missingInstead(parser, node, functionTypeMessage);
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
                visibility: head.attributes.visibility,
            };
            const all = head.attributes.within(parser.outerAttributes);
            if (head.attributes.withoutUserAttributes != onlyQualified
                    || parser.outerAttributes.qualifiers != Qualifiers.none)
                return missingInstead(
                    parser,
                    node,
                    "a field with an attribute",
                );
            const TypeOfFields typeOfFields = {
                start: head.typeStart,
                qualifiers: all.qualifiers,
            };
            parser.takeBack(node);
            return fieldsAfterType(parser, typeOfFields, all.lastUserAttribute);
        }
        // The parameters are after the type, and it can use them.
        parser.takeBack(type);
        head.result = FunctionHead.Result.typed;
    } else if (head.typeStart == declarationStart && firstUser.isNone)
        // Neither a type nor an attribute is before the name.
        return parser.fail;

    const identifier = parser.token.identifier;
    // The rules have no comparison of two objects, the one use of these.
    const canBeInClass = identifier == Identifiers.WellKnown.opEquals_
        || identifier == Identifiers.WellKnown.opCmp_;
    const isMissing = Identifiers.isOperator(identifier)
        && !(canBeInClass && parser.isInClassMembers);
    if (isMissing)
        return missingInstead(parser, node, "an operator of a type");
    head.nameNode = parser.nextNode;
    parser.plainName;
    member(parser, node, head, identifier);
}


// Whether the type at the position, before the name of a member, is the one of
// a delegate.
private bool isDelegateType(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: basicTypeOf;

    // Most types have one token.
    if (parser.peek.isName)
        return false;
    // `auto`: `next` and `skipGroup` move it.
    auto lexer = parser.lexerAfterToken;
    static bool isWholeType(in Token token) {
        return token.isName || !basicTypeOf(token).isNull;
    }
    // `auto`: each token can change it. A name after a whole type is that of
    // the member.
    auto endsType = isWholeType(parser.token);
    // `auto`: each token can move it.
    auto token = lexer.next;
    while (true) {
        with (Token.Kind) switch (token.kind) {
            case parenOpen, bracketOpen:
                if (!lexer.skipGroup)
                    return false;
                endsType = true;
                break;
            case star:
                endsType = true;
                break;
            case dot, bang:
                endsType = false;
                break;
            default:
                if (token == Keyword.delegate_)
                    return true;
                if (endsType || !(token.isName || token.isKeyword))
                    return false;
                endsType = isWholeType(token);
                break;
        }
        token = lexer.next;
    }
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


// The member that `token` starts, or that the attributes before it are for, as
// the text of a construct that this frontend does not have.
private string missingAt(in Token token) @safe @nogc nothrow pure {
    if (token == Token.Kind.colon || token == Token.Kind.braceOpen)
        return "an attribute for more than one member";
    if (token.isKeyword)
        with (Keyword) switch (token.keyword) {
            case mixin_:
                return "a `mixin` in a type";
            case invariant_:
                return "an invariant";
            case unittest_:
                return "a unittest in a type";
            default:
                break;
        }
    return "an unknown member of a type";
}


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
        && lexer.next == Keyword.this_ && lexer.next == Token.Kind.parenClose;
    // A destructor has no parameters, and only a struct has a postblit.
    const isRefused = isDestructor
        ? lexer.next != Token.Kind.parenOpen
            || lexer.next != Token.Kind.parenClose
        : head.isPostblit && parser.isInClassMembers;
    if (isRefused)
        return parser.fail;
    const isConstructor = !isDestructor && !head.isPostblit;
    // dmd takes the object for the result, which is not in a place that a
    // reference could have the address of.
    if (isConstructor && head.attributes.isRef && parser.isInClassMembers)
        parser.missing("a `ref` constructor of a class");
    // It says nothing of a constructor, and D accepts it.
    if (isConstructor)
        head.attributes.isAuto = false;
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


// The type that the fields of one declaration share.
private struct TypeOfFields {
    // The byte that it starts at.
    private uint start;
    // Those before it in the text: they are for all of it.
    private Qualifiers qualifiers;

    // Adds the nodes of the type, from its text.
    private void add(ref Parser parser) const @safe {
        const isQualified = qualifiers != Qualifiers.none;
        const outer = isQualified
            ? parser.open(Node.ofQualified(qualifiers))
            : NodeIndex.init;
        parser.typeAt(start);
        if (isQualified && !parser.isInvalid)
            parser.close(outer);
    }
}


// As below, in a scope that is started, before the nodes of the first field.
private void fieldsAfterType(
    ref Parser parser,
    in TypeOfFields type,
    in AttributeIndex attributes,
) @safe {
    import snakebite.frontends.syntax.declarations: missingInstead;

    const first = parser.open(Node.Kind.field);
    type.add(parser);
    if (parser.isInvalid)
        return;
    if (!startsField(parser))
        return missingInstead(parser, first, formOfField);
    auto scope_ = MembersScope.started;
    fieldsAfterType(parser, first, type, attributes, scope_);
}


private enum formOfField = "a field that is no name with a plain type";


// The names and the values of fields of one type, as in `int a, b = 2;`, up to
// one that this frontend does not have. The parser made the nodes of the type in
// the node `first`. The position is at the
// first name. Each field gets `attributes`, the last one of them, or none. What
// is not a field with at most a literal as its value starts `scope_`.
private void fieldsAfterType(
    ref Parser parser,
    in NodeIndex first,
    in TypeOfFields type,
    in AttributeIndex attributes,
    ref MembersScope scope_,
) @safe {
    import snakebite.frontends.syntax.declarations: missingInstead;
    import snakebite.frontends.syntax.templates:
        declaredSlot, endOfDeclaration;

    parser.setNode(first, Node.ofKind(Node.Kind.field));
    // Not `auto`, which is `const` here: each name gets a field.
    NodeIndex field = first;
    while (true) {
        const identifier = parser.token.identifier;
        parser.plainName;
        if (!parser.accept(Token.Kind.assign))
            parser.absent;
        else {
            if (!isLiteral(parser))
                scope_.start(parser, field);
            if (parser.token == Keyword.void_)
                return missingInstead(
                    parser,
                    field,
                    "a field that starts with no value",
                );
            parser.wholeAssignment;
        }
        if (parser.isInvalid)
            return;
        parser.close(field);
        parser.setAttributes(field, attributes);
        if (scope_.isStarted)
            parser.setMemberSlot(field, declaredSlot(parser, identifier));
        if (!parser.accept(Token.Kind.comma))
            return endOfDeclaration(parser);
        field = parser.open(Node.Kind.field);
        type.add(parser);
        if (!startsField(parser)) {
            scope_.start(parser, field);
            return missingInstead(parser, field, formOfField);
        }
    }
}
