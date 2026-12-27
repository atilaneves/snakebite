module snakebite.frontends.syntax.functions;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.lexer: Lexer;
import snakebite.frontends.syntax.numbers:
    BlockIndex, IdentifierNumber, NameIndex, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation:
    Block, FunctionAttributes, Node, PassedAs, Qualifiers, Safety, Template,
    Visibility;
import snakebite.frontends.syntax.templates:
    addTemplate, constraint, finish, newSlot, templateBlock,
    templateParameters;
import snakebite.frontends.syntax.token: Keyword, Token;
import snakebite.frontends.syntax.types: qualifierOf;
import std.typecons: Nullable;


// What the text says of a function before its parameters.
package struct FunctionHead {
    // The type of what the function returns.
    package enum Result {
        // The text does not say it.
        inferred,
        // The type is at the byte `typeStart`.
        typed,
        // The function is a constructor or another one that can have no type.
        nothing,
    }

    package NodeIndex nameNode;
    package FunctionAttributes attributes;
    package Result result;
    package uint typeStart;
    // Whether the text after the name is `(this)`, which is no parameter.
    package bool isPostblit;
    // The keywords before the name.
    package SeenKeywords seen;
}


// Reads a function of a module, with its attributes, up to the end of its
// body, which is only passed over. `node` is the node that the declaration is
// to get, and it is the next one.
package void functionDeclaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: hasBareQualifier;

    const node = parser.open(Node.Kind.template_);
    const position = parser.token.start;
    FunctionHead head;
    const last =
        readAttributes(parser, head.attributes, head.seen, Place.before);
    const hasAttributes = last != Attribute.none;
    if (hasAttributes && parser.token == Token.Kind.colon)
        parser.missing("an attribute for all declarations after it");
    if (hasAttributes && parser.token.isName
            && parser.peek == Token.Kind.assign)
        parser.notImplementedAt(position, moduleVariable);
    head.typeStart = parser.token.start;
    const hasType = !parser.token.isName || parser.peek != Token.Kind.parenOpen;
    if (hasType) {
        if (!startsDeclaration(parser))
            return parser.fail;
        // It qualifies the function and not its type, and only a member can
        // have one. dmd refuses a template with it only when something
        // uses it.
        if (hasBareQualifier(parser))
            parser.missing(functionQualifier);
        // The parameters are after the type, and it can use them.
        const type = parser.nextNode;
        parser.wholeType;
        parser.takeBack(type);
        head.result = FunctionHead.Result.typed;
    } else if (last != Attribute.storageClass)
        return parser.fail;

    head.nameNode = parser.nextNode;
    parser.plainName;
    if (parser.isInvalid)
        return;
    with (Token.Kind) switch (parser.token.kind) {
        case parenOpen:
            break;
        case semicolon, assign, comma:
            parser.notImplementedAt(position, moduleVariable);
        case colon:
            parser.missing(bitField);
        default:
            return parser.fail;
    }
    functionAfterName(parser, head);
    parser.close(node);
}


private enum functionQualifier =
    "a qualifier before a variable of a module or before a function";


package enum bitField = "a bit field";


private enum moduleVariable = "a variable of a module";


// Whether a token of the kind `kind` cannot be between the start of a function
// and its name. A type or an attribute can have each other token.
private bool isNotBeforeName(in Token.Kind kind) @safe @nogc nothrow pure {
    import std.algorithm.comparison: among;

    with (Token.Kind)
        return kind.among!(
            semicolon,
            assign,
            comma,
            braceOpen,
            braceClose,
            colon,
            end,
            malformed,
            parenOpen,
            bracketOpen,
        ) != 0;
}


// Whether a function that `functionDeclaration` reads starts at the position. A
// template can have other declarations, which only an instance demands.
package bool startsFunction(ref Parser parser) @safe {
    // `auto`: the loops move it.
    auto lexer = parser.lexerAfterToken;
    // Not `auto`, which is `const` here: it goes from token to token.
    Token token = parser.token;
    // The name is the first identifier with a parenthesis after it.
    while (true) {
        const isName = token.isName;
        const next = lexer.next;
        if (isName && next == Token.Kind.parenOpen)
            break;
        const isOtherAttribute = token == Token.Kind.at_
            && !isNamedAttribute(next);
        if (isOtherAttribute || token.kind.isNotBeforeName)
            return false;
        const isGroup = next == Token.Kind.parenOpen
            || next == Token.Kind.bracketOpen;
        if (isGroup && !lexer.skipGroup)
            return false;
        token = isGroup ? lexer.next : next;
    }
    if (!hasKnownParameters(lexer))
        return false;
    token = lexer.next;
    if (token == Token.Kind.parenOpen) {
        if (!hasKnownParameters(lexer))
            return false;
        token = lexer.next;
    }
    while (token != Token.Kind.braceOpen) {
        const isKnown = token == Token.Kind.at_
            ? isNamedAttribute(lexer.next)
            : token == Keyword.pure_ || token == Keyword.nothrow_;
        const isConstraint = token == Keyword.if_
            && lexer.next == Token.Kind.parenOpen && lexer.skipGroup;
        if (!isKnown && !isConstraint)
            return false;
        token = lexer.next;
    }
    return true;
}


// Moves `lexer` from the byte after a `(` to the one after the `)`. Returns
// whether `parameter` reads what is between them.
private bool hasKnownParameters(
    ref imported!"snakebite.frontends.syntax.lexer".Lexer lexer,
) @safe {
    // `auto`: it moves over the parameters.
    auto inside = lexer;
    if (!lexer.skipGroup)
        return false;
    while (inside.position != lexer.position) {
        const token = inside.next;
        const isUnknown = token == Token.Kind.at_
            || token == Token.Kind.ellipsis || token == Keyword.in_
            || token == Keyword.out_ || token == Keyword.lazy_
            || token == Keyword.final_ || token == Keyword.static_;
        if (isUnknown)
            return false;
    }
    return true;
}


// Stops at a token that can start only a declaration that this frontend does
// not have. Returns whether a function can start with the token.
private bool startsDeclaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: startsType;

    if (parser.token.isName || startsType(parser.token))
        return true;
    with (Token.Kind) switch (parser.token.kind) {
        case identifier, foreignIdentifier, at_, tilde, braceOpen, dot:
            parser.missingAtToken("this declaration");
        default:
            return false;
    }
}


// The rest of the declaration of the function `head`, from its parameters on.
// Returns the function.
package TemplateIndex functionAfterName(
    ref Parser parser,
    in FunctionHead head,
) @safe {
    import snakebite.frontends.syntax.representation: BasicType;
    import snakebite.frontends.syntax.templates: thisIdentifier;

    // `auto`: `skipGroup` moves it.
    auto lexer = parser.lexerAfterToken;
    const isTemplate = lexer.skipGroup && lexer.next == Token.Kind.parenOpen;
    const form = isTemplate
        ? Template.Form.functionTemplate
        : Template.Form.function_;
    const isMember = parser.isInMembers;
    const template_ =
        addTemplate(parser, form, parser.node(head.nameNode).name);
    parser.add(Node.ofRecord(template_), parser.token.start);
    const outer = parser.enterTemplate(template_);
    // Not `auto`, which is `const` here: it gets what the text says. The names
    // of the function go into it at the end.
    Template record = parser.template_(template_);
    record.nameNode = head.nameNode;
    record.attributes = head.attributes;
    if (isTemplate)
        templateParameters(parser, record);
    else
        record.parameters = record.parametersEnd = parser.nextNode;

    if (isMember && !head.attributes.isStatic)
        record.thisSlot = newSlot(parser, thisIdentifier);

    record.type = parser.nextNode;
    final switch (head.result) with (FunctionHead.Result) {
        case inferred:
            parser.absent;
            break;
        case typed:
            parser.typeAt(head.typeStart);
            break;
        case nothing:
            parser.open(Node.ofType(BasicType.void_));
            break;
    }
    if (isTemplate && !parser.isInvalid)
        bindTemplateParameters(parser, record.parameters);

    if (head.isPostblit) {
        record.calledWith = record.calledWithEnd = parser.nextNode;
        parser.skipGroup;
    } else
        calledWith(parser, record);
    const place = isMember ? Place.afterMember : Place.after;
    // Not `auto`, which is `const` here: it gets the keywords after the name.
    SeenKeywords seen = head.seen;
    readAttributes(parser, record.attributes, seen, place);
    if (isTemplate)
        constraint(parser, record);
    else {
        record.constraint = parser.nextNode;
        parser.absent;
    }
    record.block = functionBlock(parser);
    // Without a body, nothing says what it returns. D permits that only for a
    // template.
    const hasNoResult =
        head.result == FunctionHead.Result.inferred && record.block.isNone;
    if (hasNoResult && !isTemplate)
        parser.fail;

    parser.setTemplate(template_, record);
    finish(parser);
    parser.leaveTemplate(outer);
    return template_;
}


// A parameter of a template can be used before its declaration, in another
// one.
private void bindTemplateParameters(ref Parser parser, in NodeIndex first)
    @safe
{
    import snakebite.frontends.syntax.templates: bindLaterNames;

    bindLaterNames(parser, first, parser.nextNode, /*depth*/ 0);
}


// The body of a function, which is only passed over, or none when there is a
// `;` in its place.
private BlockIndex functionBlock(ref Parser parser) @safe {
    with (Token.Kind) switch (parser.token.kind) {
        case braceOpen:
            return templateBlock(parser);
        case semicolon:
            parser.advance;
            return BlockIndex.init;
        case identifier, foreignIdentifier, arrow, at_, parenOpen:
            parser.missingAtToken("this body of a function");
        default:
            parser.fail;
            return BlockIndex.init;
    }
}


// Where the attributes of a function are.
private enum Place {
    before,
    // After the parameters, where D has less of them.
    after,
    // The same for a member of a struct, which can have a qualifier there.
    afterMember,
}


// The attributes and the qualifiers at the position, of a function or a field
// of a struct. False when there is one that this frontend does not have.
// `visibility` gets the one among them, if any, and D starts a new declaration
// after it: `start` gets the byte of that declaration.
package bool readAttributesOfMember(
    ref Parser parser,
    ref FunctionAttributes attributes,
    ref Nullable!Visibility visibility,
    ref uint start,
    ref SeenKeywords seen,
) @safe {
    import snakebite.frontends.syntax.types: hasBareQualifier;

    while (true) {
        if (hasBareQualifier(parser))
            readQualifier(parser, attributes, seen);
        else if (readVisibility(parser, visibility))
            start = parser.token.start;
        else if (parser.token == Token.Kind.at_
                && !isNamedAttribute(parser.peek))
            return false;
        else if (readAttribute(parser, attributes, seen, Place.before)
                == Attribute.none)
            return true;
    }
}


// Reads the visibility at the position, if any, of a member of a struct.
// `visibility` is the one that the member has before that: D does not permit
// two of them.
package bool readVisibility(
    ref Parser parser,
    ref Nullable!Visibility visibility,
) @safe {
    const isPrivate = parser.token == Keyword.private_;
    if (!isPrivate && parser.token != Keyword.public_)
        return false;
    if (!visibility.isNull)
        parser.fail;
    visibility = isPrivate ? Visibility.private_ : Visibility.public_;
    parser.advance;
    return true;
}


// The qualifier at the position, of a member of a struct.
private void readQualifier(
    ref Parser parser,
    ref FunctionAttributes attributes,
    ref SeenKeywords seen,
) @safe {
    const qualifier = qualifierOf(parser.token);
    const both = cast(Qualifiers) (attributes.qualifiers | qualifier);
    // D permits one of them only.
    enum contradiction = Qualifiers.const_ | Qualifiers.immutable_;
    if ((both & contradiction) == contradiction)
        return parser.fail;
    // Nothing can change an `immutable` value, so it is also not `shared`.
    attributes.qualifiers = (both & Qualifiers.immutable_)
        ? Qualifiers.immutable_
        : both;
    seen.add(parser);
    parser.advance;
}


// Whether `@` and `name` are an attribute that this frontend has.
private bool isNamedAttribute(in Token name) @safe @nogc nothrow pure {
    with (Identifiers.WellKnown) switch (name.identifier.value) {
        case safe_.value, trusted_.value, system_.value, nogc_.value,
                property_.value, disable_.value:
            return name.isName;
        default:
            return false;
    }
}


// What the parser reads at a place where an attribute can be.
private enum Attribute {
    none,
    // It cannot be in the place of the type of a function.
    visibility,
    storageClass,
}


// The attributes at the position. Returns the last one.
private Attribute readAttributes(
    ref Parser parser,
    ref FunctionAttributes attributes,
    ref SeenKeywords seen,
    in Place place,
) @safe {
    Attribute last;
    while (true) {
        const next = readAttribute(parser, attributes, seen, place);
        if (next == Attribute.none)
            return last;
        last = next;
    }
}


// The keywords before and after the name of a declaration, or of a parameter.
// D does not permit one of them two times.
package struct SeenKeywords {
    private bool[Keyword.max + 1] _isSeen;

    // Adds the token of `parser`, which is a keyword.
    private void add(ref Parser parser) @safe {
        // Both say the visibility, and a declaration has one.
        const keyword = parser.token == Keyword.private_
            ? Keyword.public_
            : parser.token.keyword;
        // `auto`: it changes.
        auto isSeen = &_isSeen[keyword];
        if (*isSeen)
            return parser.fail;
        *isSeen = true;
    }
}


// Sets `attribute`. D does not permit one attribute two times.
private void addAttribute(ref Parser parser, ref bool attribute) @safe {
    if (attribute)
        return parser.fail;
    attribute = true;
}


private Attribute readAttribute(
    ref Parser parser,
    ref FunctionAttributes attributes,
    ref SeenKeywords seen,
    in Place place,
) @safe {
    if (parser.token == Token.Kind.at_)
        return readNamedAttribute(parser, attributes);
    if (!parser.token.isKeyword)
        return Attribute.none;
    const isElsewhere = place == Place.before
        ? parser.token == Keyword.return_
        : isOnlyBefore(parser.token);
    if (isElsewhere)
        return Attribute.none;
    if (place == Place.afterMember
            && qualifierOf(parser.token) != Qualifiers.none) {
        readQualifier(parser, attributes, seen);
        return Attribute.storageClass;
    }
    // `auto`: the keyword can change it.
    auto result = Attribute.storageClass;
    with (Keyword) switch (parser.token.keyword) {
        case pure_:
            addAttribute(parser, attributes.isPure);
            break;
        case nothrow_:
            addAttribute(parser, attributes.isNothrow);
            break;
        case ref_:
            addAttribute(parser, attributes.isRef);
            break;
        case auto_:
            attributes.isAuto = true;
            break;
        case static_:
            // It is an attribute only of a function or a variable.
            if (startsStatic(parser.peek))
                parser.missing("an attribute of this declaration");
            attributes.isStatic = true;
            break;
        // `readVisibility` has the visibility of a member of a struct, and the
        // skimmer has that of another function.
        case private_, public_:
            result = Attribute.visibility;
            break;
        case return_:
            attributes.isReturn = true;
            attributes.isReturnScope = parser.peek == Keyword.scope_;
            break;
        // It only says where an address can go.
        case scope_:
            break;
        default:
            return Attribute.none;
    }
    // D found the attribute two times.
    if (parser.isInvalid)
        return Attribute.none;
    seen.add(parser);
    parser.advance;
    return result;
}


// Whether `static` and the token `next` start a declaration.
private bool startsStatic(in Token next) @safe @nogc nothrow pure {
    return next == Keyword.assert_ || next == Keyword.if_
        || next == Keyword.foreach_ || next == Keyword.foreach_reverse_
        || next == Keyword.import_;
}


private bool isOnlyBefore(in Token token) @safe @nogc nothrow pure {
    with (Keyword) switch (token.keyword) {
        case ref_, auto_, private_, public_, static_:
            return true;
        default:
            return false;
    }
}


private Attribute readNamedAttribute(
    ref Parser parser,
    ref FunctionAttributes attributes,
) @safe {
    parser.advance;
    with (Identifiers.WellKnown) switch (parser.token.identifier.value) {
        case safe_.value:
            addSafety(parser, attributes, Safety.safe);
            break;
        case trusted_.value:
            addSafety(parser, attributes, Safety.trusted);
            break;
        case system_.value:
            addSafety(parser, attributes, Safety.system);
            break;
        case nogc_.value:
            addAttribute(parser, attributes.isNogc);
            break;
        case property_.value:
            addAttribute(parser, attributes.isProperty);
            break;
        case disable_.value:
            addAttribute(parser, attributes.isDisabled);
            break;
        default:
            parser.missing("this attribute of a function");
    }
    parser.advance;
    return Attribute.storageClass;
}


// D does not permit two attributes that say what the safety is.
private void addSafety(
    ref Parser parser,
    ref FunctionAttributes attributes,
    in Safety safety,
) @safe {
    if (attributes.safety != Safety.inferred)
        return parser.fail;
    attributes.safety = safety;
}


// The parameters that a call gives an argument, with their parentheses.
private void calledWith(ref Parser parser, ref Template record) @safe {
    record.calledWith = parser.nextNode;
    parser.expect(Token.Kind.parenOpen);
    while (parser.token != Token.Kind.parenClose && !parser.isInvalid) {
        parameter(parser, record.attributes);
        ++record.numCalledWith;
        if (parser.token != Token.Kind.parenClose)
            parser.expect(Token.Kind.comma);
    }
    parser.expect(Token.Kind.parenClose);
    record.calledWithEnd = parser.nextNode;
    showParameters(parser, record);
}


// D looks up a name in the parameters of a function only in its constraint and
// in its body, not in its types and in its default arguments.
private void showParameters(ref Parser parser, in Template record) @safe {
    if (parser.isInvalid)
        return;
    // Not `auto`, which is `const` here: it goes over the parameters.
    NodeIndex index = record.calledWith;
    while (index != record.calledWithEnd) {
        const node = parser.node(index);
        const identifier = parser.identifierOf(node.memberSlot);
        // Two parameters with one name are an error, and one can have the name
        // of a parameter of the template, which it then hides.
        if (!identifier.isNone && !parser.ownSlotOf(identifier).isNone)
            parser.notImplementedAt(
                parser.positionOf(index),
                "two parameters of a function with one name",
            );
        parser.showSlot(node.memberSlot);
        index = node.end;
    }
}


// A parameter of a function that has `attributes`.
private void parameter(
    ref Parser parser,
    ref FunctionAttributes attributes,
) @safe {
    import snakebite.frontends.syntax.representation: TemplateName;
    import snakebite.frontends.syntax.types: stopAtTwoQualifiers;

    PassedAs passedAs;
    const parameter = parser.open(Node.Kind.parameter);
    SeenKeywords seen;
    // `auto`: the loop sets it. `const ref int a` is `ref const int a`.
    auto early = Qualifiers.none;
    while (true) {
        if (readStorage(parser, passedAs, attributes, seen))
            continue;
        if (!hasStorageAfterQualifier(parser))
            break;
        if (early != Qualifiers.none)
            parser.missing("a declaration with two qualifiers");
        early = qualifierOf(parser.token);
        parser.advance;
    }
    // `(a) => a`: such a literal is a template.
    const isUntyped = parser.token.isName && isInLiteral(parser)
        && (parser.peek == Token.Kind.comma
            || parser.peek == Token.Kind.parenClose);
    if (isUntyped)
        parser.missing(untypedParameter);

    stopAtTwoQualifiers(parser);
    if (early != Qualifiers.none)
        typeWithQualifier(parser, early);
    else if (parser.token.isKeyword || parser.token.isName)
        parser.wholeType;
    else if (parser.token == Token.Kind.foreignIdentifier
            || parser.token == Token.Kind.ellipsis
            || parser.token == Token.Kind.at_ || parser.token == Token.Kind.dot)
        parser.missingAtToken(otherParameter);
    else
        parser.fail;
    const identifier = parser.token.isName
        ? parser.identifier
        : IdentifierNumber.init;
    if (parser.token == Token.Kind.ellipsis
            || parser.token == Token.Kind.foreignIdentifier)
        parser.missingAtToken(otherParameter);
    if (parser.accept(Token.Kind.assign))
        parser.typeOrAssignment;
    else
        parser.absent;
    parser.close(parameter);
    if (parser.isInvalid)
        return;

    const slot = newSlot(parser, identifier, TemplateName.Kind.variable);
    parser.hideSlot(slot);
    // `auto`: it gets what the text says.
    auto node = parser.node(parameter);
    node.passedAs(passedAs, slot);
    parser.setNode(parameter, node);
}


private enum otherParameter = "this parameter of a function";


private enum untypedParameter =
    "a function literal with a parameter with no type";


// Whether a qualifier with no parentheses is at the position, and after it what
// `readStorage` reads.
private bool hasStorageAfterQualifier(ref Parser parser) @safe {
    if (qualifierOf(parser.token) == Qualifiers.none)
        return false;
    const next = parser.peek;
    return next == Keyword.ref_ || next == Keyword.auto_
        || next == Keyword.scope_ || next == Keyword.return_;
}


// The type of a parameter that has `qualifier` before its `ref`.
private void typeWithQualifier(ref Parser parser, in Qualifiers qualifier)
    @safe
{
    import snakebite.frontends.syntax.types: hasBareQualifier;

    if (hasBareQualifier(parser))
        parser.missing("a declaration with two qualifiers");
    const qualified = parser.open(Node.ofQualified(qualifier));
    parser.wholeType;
    parser.close(qualified);
}


private bool isInLiteral(ref Parser parser) @safe {
    return parser.ownTemplate.form == Template.Form.literal;
}


// Reads what is before the type of a parameter. Returns whether there was
// something. `attributes` are those of the function.
private bool readStorage(
    ref Parser parser,
    ref PassedAs passedAs,
    ref FunctionAttributes attributes,
    ref SeenKeywords seen,
) @safe {
    if (!parser.token.isKeyword)
        return false;
    with (Keyword) switch (parser.token.keyword) {
        case ref_:
            passedAs.isRef = true;
            break;
        case auto_:
            if (parser.peek != ref_)
                parser.missing("`auto` before a parameter");
            passedAs.isAuto = true;
            break;
        // They only say where the address in an argument can go.
        case scope_, return_:
            attributes.saysWhere = true;
            break;
        case in_, out_, lazy_, final_, alias_, this_, static_:
            parser.missingAtToken(otherParameter);
        default:
            return false;
    }
    seen.add(parser);
    parser.advance;
    return true;
}


// Whether a function that is an expression starts at the position.
package bool startsLiteral(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: startsType;

    if (parser.token == Token.Kind.braceOpen)
        return true;
    if (parser.token == Keyword.ref_)
        return parser.peek == Token.Kind.parenOpen;
    if (parser.token.isName)
        return parser.peek == Token.Kind.arrow;
    if (parser.token != Token.Kind.parenOpen)
        return false;
    // `auto`: `next` and `skipGroup` move it.
    auto lexer = parser.lexerAfterToken;
    const first = lexer.next;
    const isPossible = first == Token.Kind.parenClose || first.isName
        || first == Token.Kind.ellipsis
        || startsType(first) || first == Keyword.ref_
        || first == Keyword.scope_ || first == Keyword.return_
        || first == Keyword.auto_ || first == Keyword.in_
        || first == Keyword.out_ || first == Keyword.lazy_;
    if (!isPossible)
        return false;
    lexer = parser.lexerAfterToken;
    if (!lexer.skipGroup)
        return false;
    const after = lexer.next;
    return after == Token.Kind.arrow || after == Token.Kind.braceOpen
        || after == Token.Kind.at_ || after == Keyword.pure_
        || after == Keyword.nothrow_ || after == Keyword.return_
        || after == Keyword.scope_ || qualifierOf(after) != Qualifiers.none;
}


// A function that is an expression. Nothing reads its text before a rule
// demands it: the text can use other names in each instance of the template
// around it.
package void functionLiteral(ref Parser parser) @safe {
    const start = parser.token.start;
    const template_ =
        addTemplate(parser, Template.Form.literal, /*name*/ NameIndex.init);
    parser.accept(Keyword.ref_);
    if (parser.token == Token.Kind.parenOpen) {
        parser.skipGroup;
        FunctionAttributes attributes;
        SeenKeywords seen;
        readAttributes(parser, attributes, seen, Place.after);
        if (qualifierOf(parser.token) != Qualifiers.none)
            parser.missing(functionQualifier);
    } else if (parser.token.isName)
        parser.advance;
    else if (parser.token == Token.Kind.braceOpen
            && !hasStatement(parser.lexerAfterToken))
        parser.missing("a value in braces");
    if (parser.token == Token.Kind.arrow) {
        parser.advance;
        parser.skipExpression;
    } else
        parser.skipBlock;
    if (parser.isInvalid)
        return;
    // Not `auto`, which is `const` here: it gets its text.
    Template record = parser.template_(template_);
    record.block = parser.addBlock(Block(start));
    parser.setTemplate(template_, record);
    parser.add(Node.ofLiteral(template_), start);
}


// Whether the block after a `{`, where `lexer` is, has the text of a statement.
// As dmd, which reads any other `{}` in an initializer as the value of a
// struct, and not as a function literal.
private bool hasStatement(Lexer lexer) @safe {
    // `auto`: each brace changes it.
    auto numBraces = 1U;
    // `auto`: each parenthesis changes it. A `)` can come first.
    auto numParentheses = 0;
    while (true) {
        const token = lexer.next;
        with (Token.Kind) switch (token.kind) {
            case parenOpen:
                ++numParentheses;
                continue;
            case parenClose:
                --numParentheses;
                continue;
            case braceOpen:
                ++numBraces;
                continue;
            case braceClose:
                if (--numBraces == 0)
                    return false;
                continue;
            case end, malformed:
                return false;
            default:
        }
        const isStatement = token == Token.Kind.semicolon
            || (token.isKeyword && token.keyword.isOfStatement
                && (token != Keyword.scope_ || numParentheses == 0));
        if (isStatement && numBraces == 1)
            return true;
    }
}


// Whether `keyword` is of a statement that can have no `;`.
private bool isOfStatement(in Keyword keyword)
    @safe @nogc nothrow pure
{
    import std.algorithm.comparison: among;

    with (Keyword)
        return keyword.among!(asm_, class_, debug_, enum_, if_, interface_,
            pragma_, scope_, struct_, switch_, synchronized_, try_, union_,
            version_, while_, with_) != 0;
}


// The full text of the function literal that the text is in: its parameters
// and its body.
package void literalBody(ref Parser parser) @safe {
    const template_ = parser.templatePosition.template_;
    // Not `auto`, which is `const` here: it gets what the text says.
    Template record = parser.ownTemplate;
    record.parameters = record.parametersEnd = parser.nextNode;
    record.attributes.isRef = parser.accept(Keyword.ref_);
    if (parser.token == Token.Kind.parenOpen) {
        calledWith(parser, record);
        SeenKeywords seen;
        readAttributes(parser, record.attributes, seen, Place.after);
    } else {
        if (parser.token.isName)
            parser.missing(untypedParameter);
        record.calledWith = record.calledWithEnd = parser.nextNode;
    }
    record.type = record.constraint = parser.nextNode;
    parser.absent;

    parser.startBlock(record.block);
    const body_ = parser.open(Node.Kind.compound);
    if (parser.accept(Token.Kind.arrow)) {
        const return_ = parser.open(Node.Kind.return_);
        parser.wholeAssignment;
        parser.close(return_);
        // The text of the literal ends where its expression does.
        if (!parser.isAfterExpression)
            parser.fail;
    } else {
        parser.expect(Token.Kind.braceOpen);
        parser.statementsUntilClose;
    }
    parser.close(body_);
    parser.setTemplate(template_, record);
}
