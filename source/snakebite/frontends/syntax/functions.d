module snakebite.frontends.syntax.functions;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.lexer: Lexer;
import snakebite.frontends.syntax.numbers:
    BlockIndex, IdentifierNumber, NameIndex, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation:
    Block, FunctionAttributes, FunctionTypeUse, Node, ParameterStorage,
    PassedAs, Passing, Qualifiers, Safety, Template, Visibility;
import snakebite.frontends.syntax.skimmer: visibilityOf;
import snakebite.frontends.syntax.templates:
    addTemplate, constraint, finish, newSlot, templateBlock,
    templateParameters;
import snakebite.frontends.syntax.restored: setUntilEnd;
import snakebite.frontends.syntax.token: Keyword, Token;
import snakebite.ffi.argumentplan: Linkage;
import snakebite.start.data: StartRole;
import snakebite.frontends.syntax.types: qualifierOf;
import std.typecons: nullable, Nullable;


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
    // Of a function that the start of the program calls, or null.
    package Nullable!StartRole startRole;
}


// What the attributes at a place of a module are for.
package enum AttributesOf {
    oneDeclaration,
    // The one that the token starts, which is no function and no variable.
    nextDeclaration,
    manyDeclarations,
}


// Reads a function, with its attributes, up to the end of its body, which is
// only passed over, or the variables of one declaration.
//
// The text can instead be attributes with a `:` or a `{}` after them, for each
// declaration that follows or is in it. Then nothing is added, and the token is
// the `:` or the `{`: `outerAttributes` gets the attributes. It gets them also
// when they are before an alias, a type or a template, which the token starts
// then.
//
// Of these, a template or a function has only the variables here, and an alias,
// a type or a template after attributes of the source. A template also has a
// function that `startsFunction` knows: `isKnownFunction` says so.
package AttributesOf functionOrVariables(
    ref Parser parser,
    in bool isKnownFunction = false,
) @safe {
    import snakebite.frontends.syntax.declarations: aggregate, startsClass;
    import snakebite.frontends.syntax.types: startsType;
    import snakebite.frontends.syntax.variables: variables;

    const numPassed = parser.numPassedAttributes;
    const node = parser.open(Node.Kind.template_);
    const position = parser.token.start;
    FunctionHead head;
    const last = readAttributesBefore(parser, head.attributes, head.seen);
    const hasAttributes = last != Attribute.none;
    const outerOfType = parser.typeAttributes.setUntilEnd(
        head.attributes.within(parser.outerAttributes).nullable,
    );
    const isGroup = parser.token == Token.Kind.colon
        || parser.token == Token.Kind.braceOpen;
    if (hasAttributes && parser.token == Keyword.module_)
        parser.missing("an attribute of a module");
    const isNamed = hasAttributes && startsNamedDeclaration(parser);
    // A template can have such a declaration with no other attribute.
    const canStart = parser.token.isName || startsType(parser.token)
        || (isNamed && hasOnlyUserAttributes(head.attributes));
    if (parser.isInTemplate && (isGroup || !canStart)) {
        missingInTemplate(parser, node);
        return AttributesOf.oneDeclaration;
    }
    if (hasAttributes
            && startsGroup(parser, node, head.attributes, numPassed))
        return AttributesOf.manyDeclarations;
    if (hasAttributes && startsClass(parser.token)) {
        parser.takeBack(node);
        aggregate(parser, head.attributes);
        return AttributesOf.oneDeclaration;
    }
    if (isNamed) {
        applyToOthers(parser, node, head.attributes);
        return AttributesOf.nextDeclaration;
    }
    if (startsStartFunction(parser)) {
        startFunction(parser, head);
        parser.close(node);
        return AttributesOf.oneDeclaration;
    }
    if (hasAttributes && parser.token.isName
            && parser.peek == Token.Kind.assign) {
        if (last != Attribute.storageClass) {
            parser.fail;
            return AttributesOf.oneDeclaration;
        }
        variables(parser, node, head.attributes, position);
        return AttributesOf.oneDeclaration;
    }
    if (hasAttributes && parser.token == Keyword.mixin_)
        parser.missing("a `mixin` after an attribute");
    head.typeStart = parser.token.start;
    const hasType = !parser.token.isName || parser.peek != Token.Kind.parenOpen;
    if (hasType) {
        if (!startsDeclaration(parser)) {
            parser.fail;
            return AttributesOf.oneDeclaration;
        }
        // The parameters are after the type, and it can use them.
        const type = parser.nextNode;
        parser.wholeType;
        parser.takeBack(type);
        head.result = FunctionHead.Result.typed;
        // dmd reads `int:3;` also where there can be no field.
        if (parser.token == Token.Kind.colon)
            parser.missing(bitField);
    } else if (last != Attribute.storageClass) {
        parser.fail;
        return AttributesOf.oneDeclaration;
    }

    head.nameNode = parser.nextNode;
    const name = parser.token;
    parser.plainName;
    if (parser.isInvalid)
        return AttributesOf.oneDeclaration;
    with (Token.Kind) switch (parser.token.kind) {
        case parenOpen:
            break;
        case semicolon, assign, comma:
            parser.backTo(name);
            const typeStart = Nullable!uint(head.typeStart);
            variables(parser, node, head.attributes, position, typeStart);
            return AttributesOf.oneDeclaration;
        case colon:
            parser.missing(bitField);
        default:
            parser.fail;
            return AttributesOf.oneDeclaration;
    }
    if (parser.isInTemplate && !isKnownFunction) {
        missingInTemplate(parser, node);
        return AttributesOf.oneDeclaration;
    }
    // Only a member can have one. dmd refuses a template with it only when
    // something uses it.
    if (head.attributes.qualifiers != Qualifiers.none)
        parser.missing(functionQualifier);
    functionAfterName(parser, head);
    parser.close(node);
    return AttributesOf.oneDeclaration;
}


// The declaration whose nodes start at `node` is one that a template or a
// function cannot have in this frontend.
private void missingInTemplate(ref Parser parser, in NodeIndex node) @safe {
    import snakebite.frontends.syntax.declarations: missingInstead;

    missingInstead(
        parser,
        node,
        "this declaration in a template or a function",
    );
}


// The attributes and the qualifiers at the position. Returns whether there is
// one.
private Attribute readAttributesBefore(
    ref Parser parser,
    ref FunctionAttributes attributes,
    ref SeenKeywords seen,
) @safe {
    import snakebite.frontends.syntax.types: hasBareQualifier;

    // Not `auto`, which is `const` here: the loop changes it.
    Attribute last;
    while (!startsStartFunction(parser) && !startsStaticAggregate(parser)) {
        // `auto`: a qualifier changes it.
        auto next = Attribute.storageClass;
        if (hasBareQualifier(parser))
            readQualifier(parser, attributes, seen);
        else
            next = readAttribute(parser, attributes, seen, Place.before);
        if (next == Attribute.none)
            return last;
        last = next;
    }
    return last;
}


// Whether the `attributes` before the position are for more than one
// declaration: a `:` or a `{` is there. Then `outerAttributes` gets them, and
// the node at `node`, which was for one declaration, goes. The parser went past
// `numPassed` attributes of the source before them.
package bool startsGroup(
    ref Parser parser,
    in NodeIndex node,
    in FunctionAttributes attributes,
    in uint numPassed,
) @safe {
    import snakebite.frontends.syntax.attributes: readPassedAttributes;

    if (parser.token != Token.Kind.colon
            && parser.token != Token.Kind.braceOpen)
        return false;
    applyToOthers(parser, node, attributes);
    readPassedAttributes(parser, numPassed);
    return true;
}


// The `attributes` before the position are not for a function or a variable
// alone: `outerAttributes` gets them, and the node at `node` goes.
package void applyToOthers(
    ref Parser parser,
    in NodeIndex node,
    in FunctionAttributes attributes,
) @safe {
    parser.takeBack(node);
    if (attributes.isRef || attributes.isAuto
            || attributes.isCrtConstructor || attributes.isCrtDestructor
            || !attributes.symbolName.isNone)
        parser.missing("this attribute for this declaration");
    if (attributes.isOfClass && !parser.isInClassMembers)
        parser.missing(attributeOfClass);
    parser.outerAttributes = attributes.within(parser.outerAttributes);
}


// Whether there is an attribute of the source, and no other one.
package bool hasOnlyUserAttributes(in FunctionAttributes attributes)
    @safe @nogc nothrow pure
{
    return !attributes.lastUserAttribute.isNone
        && attributes.withoutUserAttributes == FunctionAttributes.init;
}


// Whether an alias, an enum, a struct, a template or another declaration that
// has a keyword before its name is at the position.
package bool startsNamedDeclaration(ref Parser parser) @safe {
    return isBeforeName(parser.token) || startsStaticAggregate(parser);
}


private bool isBeforeName(in Token token) @safe @nogc nothrow pure {
    if (!token.isKeyword)
        return false;
    with (Keyword) switch (token.keyword) {
        case alias_, enum_, struct_, union_, class_, interface_, template_,
                mixin_:
            return true;
        default:
            return false;
    }
}


// Whether a type declaration at the position starts with `static`, where
// `static` belongs to that declaration.
private bool startsStaticAggregate(ref Parser parser) @safe {
    import snakebite.frontends.syntax.declarations: startsAggregate;

    if (parser.token != Keyword.static_ || !parser.isInTemplate)
        return false;
    return startsAggregate(parser.peek);
}


package enum attributeOfClass = "an attribute of a member of a class";


private enum functionQualifier =
    "a qualifier before a variable of a module or before a function";


package enum bitField = "a bit field";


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


// Whether a function that `functionOrVariables` reads starts at the position. A
// template can have other declarations, which only an instance demands.
package bool startsFunction(ref Parser parser) @safe {
    // `auto`: the loops move it.
    auto lexer = parser.lexerAfterToken;
    // Not `auto`, which is `const` here: it goes from token to token.
    Token token = parser.token;
    // The name is the first identifier with a parenthesis after it.
    while (true) {
        if (token == Token.Kind.at_) {
            token = lexer.next;
            if (!lexer.skipAttribute(token))
                return false;
            continue;
        }
        const isName = token.isName;
        const next = lexer.next;
        if (isName && next == Token.Kind.parenOpen)
            break;
        if (token.kind.isNotBeforeName || isBeforeName(token))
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
        if (token == Keyword.in_)
            return lexer.next == Token.Kind.braceOpen;
        if (token == Token.Kind.at_) {
            token = lexer.next;
            if (!lexer.skipAttribute(token))
                return false;
            continue;
        }
        const isKnown = token == Keyword.pure_ || token == Keyword.nothrow_;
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
        const isUnknown = token == Token.Kind.ellipsis || token == Keyword.in_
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


// Whether a function that the start of the program calls is at the position: a
// `unittest`, or a constructor or a destructor of the module with no attribute
// before it.
package bool startsStartFunction(ref Parser parser) @safe {
    if (parser.token == Keyword.unittest_)
        return true;
    if (parser.token != Keyword.static_ && parser.token != Keyword.shared_)
        return false;
    // `auto`: `next` moves it.
    auto lexer = parser.lexerAfterToken;
    if (parser.token == Keyword.shared_ && lexer.next != Keyword.static_)
        return false;
    const first = lexer.next;
    return first == Keyword.this_
        || (first == Token.Kind.tilde && lexer.next == Keyword.this_);
}


// Reads the function that `startsStartFunction` found. `head` has the
// attributes before it.
package void startFunction(ref Parser parser, ref FunctionHead head) @safe {
    const hasMore = head.attributes.isStatic || head.attributes.isRef
        || head.attributes.isAuto || head.attributes.isGshared
        || head.attributes.isExtern
        || head.attributes.qualifiers != Qualifiers.none
        || !head.attributes.symbolName.isNone;
    if (hasMore)
        parser.missing("this attribute of a function that starts the program");

    const start = parser.token;
    if (parser.accept(Keyword.unittest_))
        head.startRole = StartRole.unitTest;
    else {
        const isShared = parser.accept(Keyword.shared_);
        parser.expect(Token.Kind.identifier);
        const isDestructor = parser.accept(Token.Kind.tilde);
        parser.expect(Token.Kind.identifier);
        with (StartRole) {
            const destructor = isShared ? sharedDestructor : threadDestructor;
            const constructor =
                isShared ? sharedConstructor : threadConstructor;
            head.startRole = isDestructor ? destructor : constructor;
        }
    }
    head.result = FunctionHead.Result.nothing;
    head.nameNode = parser.addPlainName(
        parser.numberOf(nameOfStartFunction(parser, head.startRole.get, start)),
        start.start,
    );
    const template_ = functionAfterName(parser, head);
    if (parser.isInvalid || !parser.template_(template_).block.isNone)
        return;
    // Only a `unittest` always has a body.
    if (head.startRole.get == StartRole.unitTest)
        return parser.fail;
    parser.missing("a function with no body that starts the program");
}


// The name that dmd gives the function with `role` that starts with the token
// `start`.
private string nameOfStartFunction(
    ref Parser parser,
    in StartRole role,
    in Token start,
) @safe {
    import snakebite.failure.report: internalFailure;
    import std.conv: text;

    const place = parser.placeOf(start.start);
    string named(in string prefix) {
        return text(prefix, "_L", place.line, "_C", place.column);
    }
    final switch (role) with (StartRole) {
        case unitTest:
            return named("__unittest");
        case threadConstructor:
            return named("_staticCtor");
        case threadDestructor:
            return named("_staticDtor");
        case sharedConstructor:
            return named("_sharedStaticCtor");
        case sharedDestructor:
            return named("_sharedStaticDtor");
        case independentConstructor, crtConstructor, crtDestructor:
            internalFailure("this function has a name in the text");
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
    const isTemplate = head.startRole.isNull
        && lexer.skipGroup && lexer.next == Token.Kind.parenOpen;
    const form = isTemplate
        ? Template.Form.functionTemplate
        : Template.Form.function_;
    const isMember = parser.isInMembers;
    if (head.attributes.isOfClass && !parser.isInClassMembers)
        parser.missing(attributeOfClass);
    const template_ =
        addTemplate(parser, form, parser.node(head.nameNode).name);
    parser.add(Node.ofRecord(template_), parser.token.start);
    const isCrt =
        head.attributes.isCrtConstructor || head.attributes.isCrtDestructor;
    if (isCrt && (isTemplate || parser.isInTemplate))
        parser.missing("a function of the C runtime that is not in the module");
    const outer = parser.enterTemplate(template_);
    // Not `auto`, which is `const` here: it gets what the text says. The names
    // of the function go into it at the end.
    Template record = parser.template_(template_);
    // The types in the type of a function get no more of its attributes.
    const FunctionAttributes ofParts = {
        linkage: head.attributes.within(parser.outerAttributes).linkage,
    };
    const outerOfType = parser.typeAttributes
        .setUntilEnd(Nullable!FunctionAttributes(ofParts));
    record.nameNode = head.nameNode;
    record.attributes = head.attributes;
    if (isTemplate)
        templateParameters(parser, record);
    else
        record.parameters = record.parametersEnd = parser.nextNode;

    const isStatic =
        head.attributes.isStatic || parser.outerAttributes.isStatic;
    if (isMember && !isStatic && head.startRole.isNull)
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

    const isUnitTest = !head.startRole.isNull
        && head.startRole.get == StartRole.unitTest;
    if (head.isPostblit || isUnitTest) {
        record.calledWith = record.calledWithEnd = parser.nextNode;
        if (head.isPostblit)
            parser.skipGroup;
    } else
        calledWith(parser, record);
    const place = isMember ? Place.afterMember : Place.after;
    // Not `auto`, which is `const` here: it gets the keywords after the name.
    SeenKeywords seen = head.seen;
    const numPassed = parser.numPassedAttributes;
    readAttributes(parser, record.attributes, seen, place);
    // They can use the parameters of the template, unlike those before it.
    const isAfter = record.attributes.lastUserAttribute
        != head.attributes.lastUserAttribute;
    if (isAfter && isAttributeRefused(parser, head, numPassed))
        parser.fail;
    if (isTemplate && isAfter)
        parser.missing("an attribute after the parameters of a template");
    if (parser.outerAttributes.qualifiers != Qualifiers.none)
        parser.missing("a qualifier for more than one function");
    record.attributes = record.attributes.within(parser.outerAttributes);
    // D refuses each instance of it, and accepts one that has no instance.
    if (isTemplate
            && (record.attributes.isOverride || record.attributes.isAbstract))
        parser.missing("a template with `override` or `abstract`");
    record.startRole = head.startRole;
    if (!head.startRole.isNull) {
        // It takes no argument, and it is a function of D, whatever is around
        // it.
        if (record.numCalledWith != 0
                || record.extraArguments != Template.ExtraArguments.none)
            parser.fail;
        record.attributes.linkage = Linkage.d;
    }
    if (isTemplate)
        constraint(parser, record);
    else {
        record.constraint = parser.nextNode;
        parser.absent;
    }
    if (parser.token == Keyword.in_ && isInsideFunction(parser, record.outer))
        parser.missingAtToken("a contract of a declaration in a function");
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


// A change to the body of a function can add a declaration that dmd checks
// even when the fused frontend does not read that declaration's body.
private bool isInsideFunction(ref Parser parser, TemplateIndex outer) @safe {
    while (!outer.isNone) {
        const declaration = parser.template_(outer);
        if (declaration.isFunction)
            return true;
        outer = declaration.outer;
    }
    return false;
}


// Whether D refuses an attribute of the source after the parameters of the
// function that `head` starts. The parser went past these attributes since there
// were `numBefore` of them.
private bool isAttributeRefused(
    ref Parser parser,
    in FunctionHead head,
    in uint numBefore,
) @safe {
    import snakebite.frontends.syntax.attributes: hasPassedLiteral;

    // dmd: "user-defined attributes cannot appear as postfixes".
    if (!head.startRole.isNull) {
        const role = head.startRole.get;
        return role == StartRole.threadConstructor
            || role == StartRole.sharedConstructor;
    }
    // dmd looks for the body to find a function with no type, and goes past no
    // attribute such as `@8` (`skipAttributes` of `parse.d`).
    return head.result == FunctionHead.Result.inferred
        && hasPassedLiteral(parser, numBefore);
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
    if (parser.token == Keyword.in_)
        return parser.passFunctionWithPreconditions;
    with (Token.Kind) switch (parser.token.kind) {
        case braceOpen:
            return templateBlock(parser);
        case semicolon:
            parser.advance;
            return BlockIndex.init;
        // dmd takes what is after a `=`, also with nothing that can use it.
        case identifier, foreignIdentifier, arrow, at_, parenOpen, assign:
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
    // The same for a member of a type, which can have a qualifier there.
    afterMember,
}


// The attributes and the qualifiers at the position, of a function or a field
// of a struct. False when there is one that this frontend does not have.
// `visibility` gets the one among them, if any. D starts a new declaration
// after a visibility, a linkage and the like, so that a name alone cannot come
// after it: `start` gets the byte of that declaration.
package bool readAttributesOfMember(
    ref Parser parser,
    ref FunctionAttributes attributes,
    ref Nullable!Visibility visibility,
    ref uint start,
    ref SeenKeywords seen,
) @safe {
    import snakebite.frontends.syntax.types: hasBareQualifier;

    while (!startsStartFunction(parser) && !startsStaticAggregate(parser)) {
        if (hasBareQualifier(parser))
            readQualifier(parser, attributes, seen);
        else if (readVisibility(parser, visibility))
            start = parser.token.start;
        else if (parser.token == Token.Kind.at_ && isLive(parser.peek))
            return false;
        else {
            const read =
                readAttribute(parser, attributes, seen, Place.before);
            if (read == Attribute.none)
                return true;
            if (read == Attribute.notInPlaceOfType)
                start = parser.token.start;
        }
    }
    return true;
}


// Reads the visibility at the position, if any, of a member of a type.
// `visibility` is the one that the member has before that: D does not permit
// two of them.
package bool readVisibility(
    ref Parser parser,
    ref Nullable!Visibility visibility,
) @safe {
    const read = visibilityOf(parser.token);
    if (read.isNull)
        return false;
    if (!visibility.isNull)
        parser.fail;
    if (read.get == Visibility.package_)
        visibility = readPackage(parser);
    else {
        visibility = read;
        parser.advance;
    }
    return true;
}


// The qualifier at the position, of a member of a type.
private void readQualifier(
    ref Parser parser,
    ref FunctionAttributes attributes,
    ref SeenKeywords seen,
) @safe {
    const qualifier = qualifierOf(parser.token);
    if (!canBeTogether(attributes.qualifiers, qualifier))
        return parser.fail;
    const both = cast(Qualifiers) (attributes.qualifiers | qualifier);
    seen.add(parser);
    if (seen.has(Keyword.const_) && seen.has(Keyword.immutable_))
        parser.fail;
    // Nothing can change an `immutable` value, so it is also not `shared`.
    attributes.qualifiers = (both & Qualifiers.immutable_)
        ? Qualifiers.immutable_
        : both;
    parser.advance;
}


// Whether D permits both qualifiers in front of one declaration.
private bool canBeTogether(in Qualifiers one, in Qualifiers other)
    @safe @nogc nothrow pure
{
    enum fixed = Qualifiers.const_ | Qualifiers.immutable_;
    return !(one & other) && (!(one & fixed) || !(other & fixed));
}


// Whether `@` and `name` are an attribute of D, and not of a source.
package bool isKnownAttribute(in Token name) @safe @nogc nothrow pure {
    return isNamedAttribute(name) || isLive(name);
}


private bool isLive(in Token name) @safe @nogc nothrow pure {
    return name.isName && name.identifier == Identifiers.WellKnown.live_;
}


// Whether `@` and `name` are an attribute that this frontend has.
private bool isNamedAttribute(in Token name) @safe @nogc nothrow pure {
    with (Identifiers.WellKnown) switch (name.identifier.value) {
        case safe_.value, trusted_.value, system_.value, nogc_.value,
                property_.value, disable_.value, __future_.value:
            return name.isName;
        default:
            return false;
    }
}


// What the parser reads at a place where an attribute can be.
private enum Attribute {
    none,
    // It cannot be in the place of the type of a function.
    notInPlaceOfType,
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
        // A declaration has one visibility.
        const keyword = isVisibility(parser.token)
            ? Keyword.public_
            : parser.token.keyword;
        // `auto`: it changes.
        auto isSeen = &_isSeen[keyword];
        // dmd permits one with a message and one with none.
        if (*isSeen && keyword == Keyword.deprecated_)
            parser.missing("two `deprecated` for one declaration");
        if (*isSeen)
            return parser.fail;
        *isSeen = true;
    }

    private bool has(in Keyword keyword) const @safe @nogc nothrow pure {
        return _isSeen[keyword];
    }
}


private bool isVisibility(in Token token) @safe @nogc nothrow pure {
    with (Keyword) switch (token.keyword) {
        case private_, public_, protected_, export_, package_:
            return true;
        default:
            return false;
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
        return readAttributeWithAt(parser, attributes);
    if (!parser.token.isKeyword)
        return Attribute.none;
    if (place == Place.before) {
        const read = readAttributeWithArgument(parser, attributes, seen);
        if (read != Attribute.none)
            return read;
    }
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
        case __gshared_:
            attributes.isGshared = true;
            break;
        case scope_:
            attributes.isScope = true;
            break;
        case override_:
            attributes.isOverride = true;
            break;
        case final_:
            attributes.isFinal = true;
            break;
        case abstract_:
            attributes.isAbstract = true;
            break;
        case return_:
            attributes.isReturn = true;
            attributes.isReturnScope = parser.peek == scope_;
            break;
        // `readVisibility` has the visibility of a member of a type, and the
        // skimmer has that of another function.
        case private_, public_, protected_, export_:
            parser.ownVisibility = visibilityOf(parser.token);
            result = Attribute.notInPlaceOfType;
            break;
        default:
            return Attribute.none;
    }
    // D found the attribute two times, and the token is no keyword now.
    if (parser.isInvalid)
        return Attribute.none;
    seen.add(parser);
    parser.advance;
    return result;
}


// Reads the attribute at the position if it is one that can have something in
// parentheses after it, which makes it one that cannot be in the place of a
// type.
private Attribute readAttributeWithArgument(
    ref Parser parser,
    ref FunctionAttributes attributes,
    ref SeenKeywords seen,
) @safe {
    const hasArgument = parser.peek == Token.Kind.parenOpen;
    const isVisibility = parser.token.isVisibility;
    with (Keyword) switch (parser.token.keyword) {
        case extern_:
            parser.advance;
            readLinkage(parser, attributes);
            break;
        case pragma_:
            readPragma(parser, attributes);
            break;
        case package_, deprecated_:
            seen.add(parser);
            if (parser.isInvalid)
                return Attribute.none;
            if (isVisibility)
                parser.ownVisibility = readPackage(parser);
            else
                readDeprecated(parser);
            break;
        default:
            return Attribute.none;
    }
    return hasArgument || isVisibility
        ? Attribute.notInPlaceOfType
        : Attribute.storageClass;
}


// The visibility that `package` at the position gives to the declaration.
private Visibility readPackage(ref Parser parser) @safe {
    parser.advance;
    if (parser.token != Token.Kind.parenOpen)
        return Visibility.package_;
    // The skimmer has the visibility of a declaration of an imported module.
    if (parser.isImported) {
        parser.skipGroup;
        return Visibility.package_;
    }
    const visibility = parser.readNamedPackage;
    if (!visibility.isNull)
        return visibility.get;
    // D checks the package only in a declaration that it analyses.
    if (!parser.isInvalid && !parser.isDiscarded) {
        if (parser.isInTemplate || !parser.moduleCondition.isNone)
            parser.missing("a package that is not around the module");
        // dmd: "does not bind to one of ancestor packages".
        parser.fail;
    }
    return Visibility.package_;
}


// Reads the `deprecated` at the position. dmd only prints a message for a use
// of what has it.
private void readDeprecated(ref Parser parser) @safe {
    import snakebite.frontends.syntax.attributes: passMessage;

    parser.advance;
    if (parser.token != Token.Kind.parenOpen)
        return;
    if (parser.isImported)
        return parser.skipGroup;
    passMessage(parser);
}


// What is after an `extern`: the language in parentheses, or nothing.
private void readLinkage(
    ref Parser parser,
    ref FunctionAttributes attributes,
) @safe {
    if (!parser.accept(Token.Kind.parenOpen)) {
        addAttribute(parser, attributes.isExtern);
        return;
    }
    if (attributes.linkage != Linkage.default_)
        return parser.fail;
    // `extern()`, which dmd takes for `extern(D)`.
    if (parser.accept(Token.Kind.parenClose)) {
        attributes.linkage = Linkage.d;
        return;
    }
    with (Identifiers.WellKnown) switch (parser.token.identifier.value) {
        case C_.value:
            attributes.linkage = Linkage.c;
            break;
        case D_.value:
            attributes.linkage = Linkage.d;
            break;
        case System_.value:
            attributes.linkage = Linkage.system;
            break;
        case Windows_.value:
            attributes.linkage = Linkage.windows;
            break;
        case Objective_.value:
            parser.missing("`extern(Objective-C)`");
        default:
            return parser.fail;
    }
    parser.advance;
    if (parser.token == Token.Kind.increment)
        parser.missing("`extern(C++)`");
    parser.expect(Token.Kind.parenClose);
}


// The `pragma` at the position.
private void readPragma(ref Parser parser, ref FunctionAttributes attributes)
    @safe
{
    parser.advance;
    parser.expect(Token.Kind.parenOpen);
    with (Identifiers.WellKnown) switch (parser.token.identifier.value) {
        case mangle_.value: {
            parser.advance;
            parser.expect(Token.Kind.comma);
            const name = symbolName(parser);
            // dmd uses the first one of two.
            if (attributes.symbolName.isNone)
                attributes.symbolName = name;
            break;
        }
        case LDC_intrinsic_.value:
            if (!parser.isImported)
                parser.missing("this `pragma`");
            attributes.isIntrinsic = true;
            goto case mangle_.value;
        // How to compile the function, which has no effect on the result.
        case inline_.value:
            readInline(parser);
            break;
        case crt_constructor_.value:
            attributes.isCrtConstructor = true;
            endCrt(parser);
            break;
        case crt_destructor_.value:
            attributes.isCrtDestructor = true;
            endCrt(parser);
            break;
        // D asks for a linkage and for parameters that the function must have
        // with them. They give messages that `bin/sb` does not print.
        case printf_.value, scanf_.value:
            if (!parser.isImported)
                parser.missing("a `pragma` for a format");
            parser.advance;
            break;
        default:
            parser.missing("this `pragma`");
    }
    parser.expect(Token.Kind.parenClose);
}


// The rest of a `pragma` of the C runtime, up to its `)`.
private void endCrt(ref Parser parser) @safe {
    parser.advance;
    if (parser.token == Token.Kind.comma)
        parser.missing("an argument of this `pragma`");
}


// The rest of a `pragma(inline)`, up to its `)`.
private void readInline(ref Parser parser) @safe {
    parser.advance;
    if (!parser.accept(Token.Kind.comma))
        return;
    const isPlain = parser.token == Keyword.true_
        || parser.token == Keyword.false_;
    if (!isPlain || parser.peek != Token.Kind.parenClose)
        parser.missing("this argument of `pragma(inline)`");
    parser.advance;
}


// The string literal at the position, as the name of a symbol.
private NameIndex symbolName(ref Parser parser) @safe {
    import snakebite.frontends.syntax.textliterals: Finding;

    const next = parser.peek;
    if (parser.token != Token.Kind.string_
            || next != Token.Kind.parenClose)
        parser.missing("this name of a symbol");
    const read = parser.stringAt;
    if (read.finding != Finding.valid)
        parser.missing("this name of a symbol");
    if (read.text.length == 0) {
        parser.fail;
        return NameIndex.init;
    }
    parser.advance;
    return parser.nameOf(parser.numberOf(read.text));
}


// Whether `static` and the token `next` start a declaration.
private bool startsStatic(in Token next) @safe @nogc nothrow pure {
    return next == Keyword.assert_ || next == Keyword.if_
        || next == Keyword.foreach_ || next == Keyword.foreach_reverse_
        || next == Keyword.import_;
}


private bool isOnlyBefore(in Token token) @safe @nogc nothrow pure {
    with (Keyword) switch (token.keyword) {
        case ref_, auto_, private_, public_, protected_, export_, static_,
                override_, final_, abstract_, __gshared_:
            return true;
        default:
            return false;
    }
}


private Attribute readAttributeWithAt(
    ref Parser parser,
    ref FunctionAttributes attributes,
) @safe {
    import snakebite.frontends.syntax.attributes: passUserAttribute;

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
        case live_.value:
            addAttribute(parser, attributes.isLive);
            break;
        case __future_.value:
            addAttribute(parser, attributes.isFuture);
            break;
        default:
            passUserAttribute(parser, attributes);
            return Attribute.storageClass;
    }
    parser.advance;
    return Attribute.storageClass;
}


// The attributes of the group at the position, which has the text up to the
// `:` or the `{` after it or up to a declaration with a condition.
package FunctionAttributes attributesOfGroup(ref Parser parser) @safe {
    FunctionAttributes attributes;
    SeenKeywords seen;
    while (true) {
        const isCondition = parser.token == Keyword.static_
            && parser.peek == Keyword.if_;
        if (isCondition
                || readAttribute(parser, attributes, seen, Place.before)
                    == Attribute.none)
            return attributes;
    }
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
        if (acceptUntyped(parser)) {
            record.extraArguments = Template.ExtraArguments.untyped;
            break;
        }
        const isTyped = parameter(parser);
        ++record.numCalledWith;
        if (isTyped) {
            record.extraArguments = Template.ExtraArguments.typed;
            break;
        }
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


// Goes past a `...` that is alone, and past the attributes before it: they say
// only how the function reads what it gets. Returns whether there is one.
private bool acceptUntyped(ref Parser parser) @safe {
    // `auto`: it goes to the `...`.
    auto lexer = parser.lexerAfterToken;
    // Not `auto`, which is `const` here: it goes to the `...`.
    Token next = parser.token;
    while (next.isKeyword && isOfUntyped(next.keyword))
        next = lexer.next;
    if (next != Token.Kind.ellipsis)
        return false;
    while (parser.token != Token.Kind.ellipsis)
        parser.advance;
    parser.advance;
    return true;
}


private bool isOfUntyped(in Keyword keyword) @safe @nogc nothrow pure {
    with (Keyword)
        return keyword == scope_ || keyword == return_ || keyword == const_
            || keyword == immutable_ || keyword == shared_;
}


// One parameter. Returns whether there is a `...` after it.
private bool parameter(ref Parser parser) @safe {
    import snakebite.frontends.syntax.attributes: readPassedAttributes;
    import snakebite.frontends.syntax.representation: TemplateName;

    PassedAs passedAs;
    const numPassed = parser.numPassedAttributes;
    const parameter = parser.open(Node.Kind.parameter);
    ParameterStorage storage;
    typeOfParameter(parser, passedAs, storage, isInLiteral(parser));
    const identifier = parser.token.isName
        ? parser.identifier
        : IdentifierNumber.init;
    if (parser.token == Token.Kind.foreignIdentifier)
        parser.missingAtToken("this parameter of a function");
    if (parser.accept(Token.Kind.assign)) {
        const default_ = parser.nextNode;
        parser.wholeAssignment;
        parser.stopAtPartOfPlace(default_);
    } else
        parser.absent;
    // dmd: "user-defined attributes cannot appear as postfixes".
    if (parser.token == Token.Kind.at_)
        parser.fail;
    const hasAttributes = parser.numPassedAttributes != numPassed;
    readPassedAttributes(parser, numPassed);
    parser.close(parameter);
    const isTyped = parser.accept(Token.Kind.ellipsis);
    if (isTyped && (passedAs.isRef || storage.isOut))
        parser.fail;
    if (parser.isInvalid)
        return false;

    const slot = newSlot(parser, identifier, TemplateName.Kind.variable);
    parser.hideSlot(slot);
    // `auto`: it gets what the text says.
    auto node = parser.node(parameter);
    passedAs.hasStorage = storage != ParameterStorage.init;
    if (passedAs.hasStorage)
        parser.setStorage(parameter, storage);
    if (hasAttributes)
        node.setUserAttributes;
    node.passedAs(passedAs, slot);
    parser.setNode(parameter, node);
    return isTyped;
}


// What is before the name of a parameter. `canBeName` says whether a name alone
// is the name of the parameter, and not its type.
private void typeOfParameter(
    ref Parser parser,
    ref PassedAs passedAs,
    ref ParameterStorage storage,
    in bool canBeName,
) @safe {
    import snakebite.frontends.syntax.attributes: passOwnAttributes;
    import snakebite.frontends.syntax.types: stopAtTwoQualifiers;

    SeenKeywords seen;
    // Those that are before a storage class: `const scope int* a`.
    Qualifiers qualifiers;
    while (readStorage(parser, passedAs, storage, seen)
        || readQualifier(parser, qualifiers)
        || passOwnAttributes(parser, Node.AttributeForm.ofParameter)) {}
    if (!canQualify(parser, qualifiers, storage.isIn))
        parser.fail;
    // An `in` parameter is a `const` one.
    if (storage.isIn)
        qualifiers |= Qualifiers.const_;
    // `(a) => a`: such a literal is a template.
    const isUntyped = parser.token.isName && canBeName
        && (parser.peek == Token.Kind.comma
            || parser.peek == Token.Kind.parenClose);
    if (isUntyped)
        parser.missing(untypedParameter);

    stopAtTwoQualifiers(parser);
    if (parser.token.isKeyword || parser.token.isName) {
        const isQualified = qualifiers != Qualifiers.none;
        const outer = isQualified
            ? parser.open(Node.ofQualified(qualifiers))
            : NodeIndex.init;
        parser.wholeType;
        if (isQualified)
            parser.close(outer);
    } else if (parser.token == Token.Kind.foreignIdentifier
            || parser.token == Token.Kind.ellipsis
            || parser.token == Token.Kind.dot)
        parser.missingAtToken(otherParameter);
    else
        parser.fail;
}


// The `function (int, ref long) pure` or the `delegate () const` after the type
// of the result, whose nodes start at `first`. The type is a pointer to a
// function, or a delegate.
package void functionSuffix(ref Parser parser, in NodeIndex first) @safe {
    const isDelegate = parser.token == Keyword.delegate_;
    parser.advance;
    const known = parser.typeAttributes;
    // D gives them to a type of a function in this declaration too.
    const around = parser.outerAttributes.withoutUserAttributes;
    if (known.isNull && around != FunctionAttributes.init)
        parser.missing("the type of a function in this declaration");
    const outer = known.get(FunctionAttributes.init);
    const FunctionAttributes ofParts = { linkage: outer.linkage };
    // They are those of the outermost type of a function only.
    if (outer != ofParts && hasFunctionType(parser, first))
        parser.missing("the type of a function that returns one, in this place");
    // `auto`: it gets the `...`.
    auto extra = Template.ExtraArguments.none;
    parser.expect(Token.Kind.parenOpen);
    {
        const outerOfType = parser.typeAttributes
            .setUntilEnd(Nullable!FunctionAttributes(ofParts));
        while (parser.token != Token.Kind.parenClose && !parser.isInvalid) {
            extra = parameterOfType(parser);
            if (extra != Template.ExtraArguments.none)
                break;
            if (parser.token != Token.Kind.parenClose)
                parser.expect(Token.Kind.comma);
        }
        parser.expect(Token.Kind.parenClose);
    }

    FunctionAttributes own;
    SeenKeywords seen;
    readAttributes(parser, own, seen, Place.afterMember);
    if (parser.isInvalid)
        return;
    // dmd: "user-defined attributes cannot appear as postfixes".
    if (!own.lastUserAttribute.isNone)
        return parser.fail;
    // D: "attributes are only valid for non-static member functions".
    if (!isDelegate && (own.qualifiers != Qualifiers.none || own.isReturn))
        return parser.fail;
    const all = own.within(outer);
    const isOther = all.isAuto || all.isProperty || all.isLive
        || all.isScope || all.isReturn || all.isDisabled || all.isFuture;
    if (isOther || !hasKnownCall(all.linkage))
        parser.missing("a type of a function with this attribute");
    const FunctionTypeUse use = {
        linkage: all.linkage,
        safety: all.safety,
        isPure: all.isPure,
        isNothrow: all.isNothrow,
        isNogc: all.isNogc,
        extraArguments: extra,
        qualifiers: own.qualifiers,
    };
    parser.wrap(first, Node.ofFunctionType(use, isDelegate));
    if (!isDelegate)
        parser.wrap(first, Node.Kind.pointer);
    if (parser.token == Token.Kind.dot)
        parser.missing("a property of the type of a function");
}


// Whether the nodes from `first` on have the type of a function in them.
private bool hasFunctionType(ref Parser parser, in NodeIndex first) @safe {
    foreach (index; first.value .. parser.nextNode.value)
        if (parser.node(NodeIndex(index)).kind == Node.Kind.functionType)
            return true;
    return false;
}


// Whether `token`, which is after a type, makes it the type of the result of a
// function.
package bool startsFunctionType(in Token token) @safe @nogc nothrow pure {
    return token == Keyword.function_ || token == Keyword.delegate_;
}


private bool hasKnownCall(
    in imported!"snakebite.ffi.argumentplan".Linkage linkage,
) @safe @nogc nothrow pure {
    import snakebite.ffi.argumentplan: Linkage;

    final switch (linkage) with (Linkage) {
        case default_, d, c, system:
            return true;
        case cpp, windows, objc:
            return false;
    }
}


// One parameter of a type of a function, or its `...`. Nothing can use the name
// of the parameter. Returns what a `...` there says.
private Template.ExtraArguments parameterOfType(ref Parser parser) @safe {
    const isPlain = parser.token == Token.Kind.ellipsis;
    if (acceptUntyped(parser)) {
        if (!isPlain)
            parser.missing("an attribute of the `...` in the type of a function");
        return Template.ExtraArguments.untyped;
    }
    PassedAs passedAs;
    ParameterStorage storage;
    const numPassed = parser.numPassedAttributes;
    const parameter = parser.open(Node.ofParameterType(Passing.init));
    typeOfParameter(parser, passedAs, storage, /*canBeName*/ false);
    if (parser.numPassedAttributes != numPassed)
        parser.missing("a type of a function whose parameter has an attribute");
    if (passedAs.isAuto) {
        parser.fail;
        return Template.ExtraArguments.none;
    }
    if (parser.token.isName)
        parser.advance;
    if (parser.token == Token.Kind.assign)
        parser.missing("a default argument in the type of a function");
    const isTyped = parser.accept(Token.Kind.ellipsis);
    // D: "variadic argument cannot be `out` or `ref`".
    if (isTyped && passedAs.isRef)
        parser.fail;
    if (parser.isInvalid)
        return Template.ExtraArguments.none;
    // The end comes after this.
    const passing = Passing.of(passedAs.isRef, storage);
    parser.setNode(parameter, Node.ofParameterType(passing));
    parser.close(parameter);
    return isTyped
        ? Template.ExtraArguments.typed
        : Template.ExtraArguments.none;
}


private enum otherParameter = "this parameter of a function";


private enum untypedParameter =
    "a function literal with a parameter with no type";


// Whether D permits the qualifier with no parentheses at the position, if any,
// after the `qualifiers` of the same parameter and, when `isIn`, its `in`.
private bool canQualify(
    ref Parser parser,
    in Qualifiers qualifiers,
    in bool isIn,
) @safe {
    import snakebite.frontends.syntax.types: hasBareQualifier, qualifierOf;

    const own = hasBareQualifier(parser)
        ? qualifierOf(parser.token)
        : Qualifiers.none;
    return canBeTogether(qualifiers, own)
        && !(isIn && ((qualifiers | own) & Qualifiers.const_));
}


private bool isInLiteral(ref Parser parser) @safe {
    return parser.ownTemplate.form == Template.Form.literal;
}


// Reads what is before the type of a parameter. Returns whether there was
// something.
private bool readStorage(
    ref Parser parser,
    ref PassedAs passedAs,
    ref ParameterStorage storage,
    ref SeenKeywords seen,
) @safe {
    if (!parser.token.isKeyword)
        return false;
    const isPassedBefore = passedAs.isRef || storage.isIn || storage.isLazy;
    with (Keyword) switch (parser.token.keyword) {
        case ref_:
            if (storage.isIn)
                parser.missing("an `in ref` parameter");
            if (isPassedBefore)
                parser.fail;
            passedAs.isRef = true;
            break;
        case auto_:
            if (parser.peek != ref_)
                parser.missing("`auto` before a parameter");
            passedAs.isAuto = true;
            break;
        // They only say where the address in an argument can go.
        case scope_:
            // Without an option of dmd, `in` is `const` alone.
            if (storage.isIn)
                parser.fail;
            storage.isScope = true;
            break;
        case return_:
            storage.isReturn = true;
            storage.isReturnScope = parser.peek == scope_;
            break;
        case in_:
            if (passedAs.isRef && !storage.isOut)
                parser.missing("an `in ref` parameter");
            if (isPassedBefore || storage.isScope)
                parser.fail;
            storage.isIn = true;
            break;
        case out_:
            if (isPassedBefore)
                parser.fail;
            storage.isOut = true;
            passedAs.isRef = true;
            break;
        case lazy_:
            if (isPassedBefore)
                parser.fail;
            storage.isLazy = true;
            break;
        case final_, alias_, this_, static_:
            parser.missingAtToken(otherParameter);
        default:
            return false;
    }
    // The token is no keyword now.
    if (parser.isInvalid)
        return false;
    seen.add(parser);
    parser.advance;
    return true;
}


// Reads the qualifier at the position if a storage class comes after it: it is
// of the type that comes later. Returns whether it did.
private bool readQualifier(ref Parser parser, ref Qualifiers qualifiers)
    @safe
{
    if (!parser.token.isKeyword)
        return false;
    // `auto`: the switch gives it a value.
    auto own = Qualifiers.none;
    with (Keyword) switch (parser.token.keyword) {
        case const_:
            own = Qualifiers.const_;
            break;
        case immutable_:
            own = Qualifiers.immutable_;
            break;
        case shared_:
            own = Qualifiers.shared_;
            break;
        case inout_:
            own = Qualifiers.inout_;
            break;
        default:
            return false;
    }
    const next = parser.peek;
    if (!next.isKeyword)
        return false;
    with (Keyword) switch (next.keyword) {
        case ref_, auto_, scope_, return_, in_, out_, lazy_:
            break;
        default:
            return false;
    }
    if (qualifiers != Qualifiers.none)
        parser.missing("two qualifiers of a parameter");
    qualifiers = own;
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
        if (!attributes.lastUserAttribute.isNone)
            return parser.fail;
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
