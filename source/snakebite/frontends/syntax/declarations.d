module snakebite.frontends.syntax.declarations;


private:


import snakebite.frontends.syntax.functions: AttributesOf;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.members: IsClassOrInterface, members;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, DeclarationIndex, GroupIndex, IdentifierNumber,
    ImportIndex, MemberSlot, NameIndex, NodeIndex;
import snakebite.frontends.syntax.parser: Parser, Validity;
import snakebite.frontends.syntax.representation:
    aggregateAs, Declaration, EnumConstantParts, ForeachUse,
    FunctionAttributes, IsSyntaxKnown, Node, StaticVariableParts, Template,
    TemplateName, TemplateParts, TypeKeyword, Visibility;
import snakebite.frontends.syntax.restored: setUntilEnd;
import snakebite.frontends.syntax.templates:
    addName, declaredSlot, endOfDeclaration, newSlot, templateDeclaration;
import snakebite.frontends.syntax.token: Keyword, Token;
import snakebite.frontends.syntax.types: aliased;
import snakebite.frontends.syntax.versions: Versions;
import std.typecons: Nullable;


// Reads the declaration `index` of a module that was skimmed.
package(snakebite.frontends) Validity parseDeclaration(
    ref Parser parser,
    in DeclarationIndex index,
) @safe {
    import snakebite.frontends.syntax.attributes: readPassedAttributes;

    const start = parser.declaration(index).start;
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
    readPassedAttributes(parser, /*numBefore*/ 0);
    return parser.validity;
}


// The attributes of `group`, which can be none, and of the ones around it.
private FunctionAttributes attributesOf(
    ref Parser parser,
    in GroupIndex group,
) @safe {
    import snakebite.frontends.syntax.attributes: readPassedAttributes;
    import snakebite.frontends.syntax.functions: attributesOfGroup;

    if (group.isNone)
        return FunctionAttributes.init;
    const known = parser.group(group);
    if (!known.attributes.isNull)
        return known.attributes.get;
    parser.outerAttributes = attributesOf(parser, known.outer);
    parser.moveTo(known.start);
    const attributes = attributesOfGroup(parser).within(parser.outerAttributes);
    readPassedAttributes(parser, /*numBefore*/ 0);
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


// Whether a declaration is all of a branch of a condition.
package enum IsBranch : bool {
    no,
    yes,
}


// Reads a declaration of a module of the program, or attributes and the
// declarations in the `{}` after them.
package void moduleDeclaration(
    ref Parser parser,
    in IsBranch isBranch = IsBranch.no,
) @safe {
    import snakebite.frontends.syntax.attributes: readPassedAttributes;
    import snakebite.frontends.syntax.mixins:
        readsMixedText, startsTemplateMixin, templateMixin;
    import snakebite.frontends.syntax.moduleblocks:
        moduleBlock, moduleStaticForeach, moduleStaticIf, moduleVersion;

    if (startsImport(parser))
        return moduleImport(parser);
    if (parser.token == Keyword.version_ || parser.token == Keyword.debug_)
        return moduleVersion(parser);
    if (parser.token == Keyword.static_) {
        const next = parser.peek;
        if (next == Keyword.assert_)
            return staticAssert(parser);
        if (next == Keyword.if_)
            return moduleStaticIf(parser);
        if (next == Keyword.foreach_ || next == Keyword.foreach_reverse_)
            return moduleStaticForeach(parser);
    }
    if (readsMixedText(parser))
        return;
    // D refuses it only when it analyses it.
    if (parser.token.isName && parser.peek == Token.Kind.assign)
        parser.missing("an assignment to a name of the module");
    const start = parser.token.start;
    const node = parser.nextNode;
    if (startsTemplateMixin(parser)) {
        const name = templateMixin(parser);
        if (!parser.isInvalid && !name.isNone)
            declare(parser, name, start, node, parser.outerVisibility);
        return;
    }
    const outer = parser.outerAttributes;
    parser.ownVisibility.nullify;
    const numPassed = parser.numPassedAttributes;
    const of = moduleMember(parser);
    const visibility = parser.ownVisibility.isNull
        ? parser.outerVisibility
        : parser.ownVisibility;
    if (of == AttributesOf.manyDeclarations) {
        if (parser.token == Token.Kind.colon && isBranch)
            parser.missing("a condition whose branch is attributes with a `:`");
        if (parser.accept(Token.Kind.colon)) {
            parser.outerVisibility = visibility;
            return;
        }
        const aroundBlock = parser.outerVisibility.setUntilEnd(visibility);
        moduleBlock(parser);
        parser.outerAttributes = outer;
        return;
    }
    if (of == AttributesOf.nextDeclaration) {
        // What the mixin declares gets the attributes too.
        const aroundMixin = parser.outerVisibility.setUntilEnd(visibility);
        moduleDeclaration(parser);
        parser.outerAttributes = outer;
        return readPassedAttributes(parser, numPassed);
    }
    if (parser.isInvalid)
        return;
    foreach (declared; parser.nodesFrom(node))
        if (!isStartFunction(parser, declared))
            declare(
                parser,
                nameAt(parser, declared),
                start,
                declared,
                visibility,
            );
    readPassedAttributes(parser, numPassed);
}


// Adds the declaration at `node`, whose text starts at the byte `start`, to the
// module. `visibility` is null when the text says none.
private void declare(
    ref Parser parser,
    in NameIndex name,
    in uint start,
    in NodeIndex node,
    in Nullable!Visibility visibility,
) @safe {
    if (parser.isDiscarded)
        return;
    const declaration = Declaration(
        visibility: visibility.get(Visibility.public_),
        name: name,
        start: start,
        node: node,
        condition: parser.moduleCondition,
    );
    parser.syntax.declare(declaration);
}


// Whether an `import` is at the position, maybe with a visibility or `static`
// before it.
private bool startsImport(ref Parser parser) @safe {
    if (parser.token == Keyword.import_)
        return true;
    if (!canStartImport(parser.token))
        return false;
    // `auto`: `next` moves it.
    auto lexer = parser.lexerAfterToken;
    // Not `auto`, which is `const` here: it goes over the keywords.
    Token next = lexer.next;
    while (canStartImport(next))
        next = lexer.next;
    return next == Keyword.import_;
}


private bool canStartImport(in Token token) @safe @nogc nothrow pure {
    if (!token.isKeyword)
        return false;
    with (Keyword) switch (token.keyword) {
        case public_, private_, protected_, package_, export_, static_:
            return true;
        default:
            return false;
    }
}


private void moduleImport(ref Parser parser) @safe {
    import snakebite.frontends.syntax.skimmer: readImport;

    parser.readWith!readImport(
        parser.outerVisibility,
        parser.moduleCondition,
        parser.isDiscarded,
    );
}


// Whether the node at `node` is a function that only the start of the program
// calls: no source can name it.
private bool isStartFunction(ref Parser parser, in NodeIndex node) @safe {
    if (parser.node(node).kind != Node.Kind.template_)
        return false;
    const record = parser.parts!TemplateParts(node).record;
    return !parser.template_(parser.node(record).template_).startRole.isNull;
}


// Reads the condition after a `version`, or after a `debug`, which can have
// none. Returns whether it is true in the module.
package bool versionCondition(ref Parser parser, in bool isDebug) @safe {
    if (isDebug && parser.token != Token.Kind.parenOpen)
        return parser.isDebug;
    parser.expect(Token.Kind.parenOpen);
    const isTaken = readVersion(parser, isDebug);
    parser.expect(Token.Kind.parenClose);
    return isTaken;
}


// Reads the identifier of a `version(...)`, or of a `debug(...)`. Returns
// whether the module has it.
private bool readVersion(ref Parser parser, in bool isDebug) @safe {
    const token = parser.token;
    const isWord = token.isName || (!isDebug
        && (token == Keyword.unittest_ || token == Keyword.assert_));
    if (!isWord) {
        if (token == Token.Kind.integer)
            parser.missing("a number in a `version` or a `debug`");
        parser.fail;
        return false;
    }
    parser.advance;
    const kind = kindOf(isDebug);
    const isDefined = parser.hasVersion(kind, token.identifier);
    // dmd reads the functions after all definitions, and also the members of a
    // type, which this parser reads now.
    const isInMembers = parser.isInMembers;
    const isReadNow = isInMembers || !parser.isInTemplate;
    if (!isDefined && isReadNow && !parser.isDiscarded)
        parser.useAbsentVersion(
            kind,
            token.identifier,
            /*isReadLater*/ isInMembers || !parser.moduleCondition.isNone,
        );
    return isDefined;
}


package Versions.Kind kindOf(in bool isDebug) @safe @nogc nothrow pure {
    return isDebug ? Versions.Kind.debug_ : Versions.Kind.version_;
}


// A declaration that gives a name to the module, as one node, or more for
// `int a, b;`.
private AttributesOf moduleMember(ref Parser parser) @safe {
    import snakebite.frontends.syntax.functions: functionOrVariables;

    if (knownDeclaration(parser))
        return AttributesOf.oneDeclaration;
    const outer = parser.outerAttributes;
    const of = functionOrVariables(parser);
    if (of != AttributesOf.nextDeclaration)
        return of;
    if (!knownDeclaration(parser))
        return AttributesOf.nextDeclaration;
    parser.outerAttributes = outer;
    return AttributesOf.oneDeclaration;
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


// An alias, a constant, an enum, a struct, a union, a class, an interface or a
// template. False, with nothing read, for another declaration.
private bool knownDeclaration(ref Parser parser) @safe {
    if (parser.token == Keyword.alias_)
        aliasDeclaration(parser);
    else if (parser.token == Keyword.enum_)
        enumDeclaration(parser);
    else if (parser.token == Keyword.template_
            || (parser.token == Keyword.mixin_
                && parser.peek == Keyword.template_))
        blockTemplate(parser);
    else if (startsAggregate(parser.token))
        aggregate(parser, FunctionAttributes.init);
    else
        return false;
    return true;
}


package bool startsAggregate(in Token token) @safe @nogc nothrow pure {
    return token == Keyword.struct_ || token == Keyword.union_
        || startsClass(token);
}


package bool startsClass(in Token token) @safe @nogc nothrow pure {
    return token == Keyword.class_ || token == Keyword.interface_;
}


// The declarations in the block of a template or in a struct.
package void declarationsUntilClose(ref Parser parser) @safe {
    const braces = parser.enterBraces;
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


// One declaration of a template, of a function or of a struct, with its
// attributes after it.
package void declaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.attributes: readPassedAttributes;

    const numPassed = parser.numPassedAttributes;
    withoutPassed(parser);
    readPassedAttributes(parser, numPassed);
}


// As `declaration`, without the attributes that the parser only goes past.
private void withoutPassed(ref Parser parser) @safe {
    import snakebite.frontends.syntax.functions:
        functionOrVariables, startsFunction;
    import snakebite.frontends.syntax.members: memberDeclaration;
    import snakebite.frontends.syntax.mixins:
        readsMixedText, startsTemplateMixin, templateMixin;

    if (parser.isInMembers)
        return memberDeclaration(parser);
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
    if (parser.accept(Token.Kind.semicolon) || commonDeclaration(parser))
        return;
    const isInFunction = parser.templatePosition.isFunction;
    if (!isInFunction && readsMixedText(parser))
        return;
    if (startsTemplateMixin(parser)) {
        templateMixin(parser);
        return;
    }
    if (startsFunction(parser))
        return memberFunction(parser);
    // The mixin can be in a function.
    if (parser.templatePosition.mixinLevel != 0 && !isInFunction
            && parser.startsVariables)
        return parser.variables;

    const outer = parser.outerAttributes;
    const firstSlot = parser.templatePosition.numSlots;
    const aroundThis =
        parser.ownVisibility.setUntilEnd(Nullable!Visibility.init);
    if (functionOrVariables(parser) == AttributesOf.nextDeclaration) {
        if (!commonDeclaration(parser))
            parser.missing("this declaration with an attribute");
        parser.outerAttributes = outer;
    }
    // The rules stop when another module uses the name.
    if (parser.hasLimitedVisibility)
        parser.makePrivate(firstSlot);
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


// A function in the block of a template or in a function.
package void memberFunction(ref Parser parser) @safe {
    import snakebite.frontends.syntax.functions: functionOrVariables;

    const node = parser.nextNode;
    functionOrVariables(parser, /*isKnownFunction*/ true);
    // One that this frontend does not have gives no template.
    if (parser.isInvalid || parser.node(node).kind == Node.Kind.missing)
        return;
    const template_ =
        parser.node(parser.parts!TemplateParts(node).record).template_;
    const record = parser.template_(template_);
    setSlot(parser, node, record.name, TemplateName.Kind.numbered);
    if (parser.isInvalid)
        return;
    if (!parser.templatePosition.isFunction)
        return parser.chainToLast(template_);
    // The function can call itself.
    parser.showSlot(
        parser.node(node).memberSlot,
        parser.positionOf(record.nameNode),
    );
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
            const FunctionAttributes static_ = { isStatic: true };
            aggregate(parser, static_);
        } else
            return false;
        return true;
    }
    if (parser.token == Keyword.import_) {
        localImport(parser);
        return true;
    }
    // A function has it as a statement.
    if (parser.token == Keyword.version_ || parser.token == Keyword.debug_) {
        versionOfScope(parser);
        return true;
    }
    if (isMessage(parser)) {
        message(parser);
        return true;
    }
    if (parser.token.isName && parser.peek == Token.Kind.assign) {
        aliasAssign(parser);
        return true;
    }
    return knownDeclaration(parser);
}


// A condition on a `version` or a `debug` in a template or in a type.
private void versionOfScope(ref Parser parser) @safe {
    const start = parser.token.start;
    const isDebug = parser.token == Keyword.debug_;
    // The file of a library has no error in the branch that the program does
    // not have, but it can have something that this frontend does not know.
    if (parser.isImported)
        return takenBranch(parser, isDebug);
    // As a `static if` whose condition is `true` or `false`.
    const staticIf = parser.open(Node.Kind.staticIf);
    parser.advance;
    // D permits a definition only in a module.
    if (parser.token == Token.Kind.assign)
        return parser.fail;
    parser.addBoolean(versionCondition(parser, isDebug), start);
    conditional(parser, staticIf);
}


// Goes over a condition on a `version`, or on a `debug` when `isDebug`. The
// declarations of the branch that the program has are those of the scope.
private void takenBranch(ref Parser parser, in bool isDebug) @safe {
    import snakebite.frontends.syntax.skimmer: skipDeclaration;

    parser.advance;
    const isTaken = versionCondition(parser, isDebug);
    parser.branches((in isElse) {
        const isBlock = parser.token == Token.Kind.braceOpen;
        if (parser.token == Token.Kind.colon
                || parser.token == Token.Kind.semicolon)
            parser.missing("this branch of a `version` or a `debug`");
        if (isTaken == isElse) {
            if (isBlock)
                parser.skipBlock;
            else {
                parser.moveTo(parser.token.start);
                parser.readWith!skipDeclaration;
            }
            return;
        }
        if (!isBlock)
            return declaration(parser);
        const braces = parser.enterBraces;
        const attributes = parser.outerAttributes;
        const visibility = parser.memberVisibility;
        parser.advance;
        declarationsUntilClose(parser);
        parser.outerAttributes = attributes;
        parser.memberVisibility = visibility;
    });
}


// `{ ... }` or one declaration, as one node. In a function, it can have each
// statement.
private void blockOrDeclaration(ref Parser parser) @safe {
    if (parser.templatePosition.isFunction)
        return parser.branchOfStaticIf;
    const block = parser.open(Node.Kind.compound);
    if (parser.accept(Token.Kind.braceOpen)) {
        // The attributes with a `:` in it end with it.
        const attributes = parser.outerAttributes;
        const visibility = parser.memberVisibility;
        declarationsUntilClose(parser);
        parser.outerAttributes = attributes;
        parser.memberVisibility = visibility;
    } else {
        const first = parser.nextNode;
        someDeclaration(parser);
        // Attributes with a `:` declare nothing: for D, all that follows is in
        // the branch.
        if (parser.nextNode == first && !parser.isInvalid)
            parser.missing("a condition with a `:`");
    }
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
    conditional(parser, staticIf);
}


// The branches of the condition whose node, at `node`, is open.
private void conditional(ref Parser parser, in NodeIndex node) @safe {
    const position = parser.templatePosition;
    const hasElse = parser.branchesOfStaticIf(position, {
        const outer = parser.enterConditional;
        blockOrDeclaration(parser);
    });
    if (!hasElse)
        parser.absent;
    parser.close(node);
}


package void staticForeach(ref Parser parser) @safe {
    if (parser.templatePosition.isFunction && !hasPlainLoopNames(parser)) {
        parser.addMissing(
            typedLoopName,
            parser.token.start,
            IsSyntaxKnown.no,
        );
        return parser.skipStatement;
    }
    parser.advance;
    loop(parser);
}


private enum typedLoopName = "a variable of a `static foreach` with a type";


// Whether each variable of the `static foreach` that starts at the position is
// only a name.
private bool hasPlainLoopNames(ref Parser parser) @safe {
    // `auto`: `next` moves it.
    auto lexer = parser.lexerAfterToken;
    lexer.next;
    if (lexer.next != Token.Kind.parenOpen || !lexer.next.isName)
        return false;
    const afterFirst = lexer.next;
    return afterFirst == Token.Kind.semicolon
        || (afterFirst == Token.Kind.comma && lexer.next.isName
            && lexer.next == Token.Kind.semicolon);
}


// A `static foreach`, from its keyword `foreach` on. Its variables are only
// names.
private void loop(ref Parser parser) @safe {
    const isReverse = parser.token == Keyword.foreach_reverse_;
    const loop = parser.open(Node.Kind.staticForeach);
    parser.advance;
    parser.expect(Token.Kind.parenOpen);

    const formPosition = parser.token.start;
    const first = loopName(parser);
    const hasIndex = parser.accept(Token.Kind.comma);
    const element = hasIndex ? loopName(parser) : first;
    parser.expect(Token.Kind.semicolon);
    const use = ForeachUse(hasIndex: hasIndex, isReverse: isReverse);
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
        blockOrDeclaration(parser);
        parser.endLoop(formPosition);
    } else
        parser.unscopedStatements;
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
    return newSlot(parser, name, TemplateName.Kind.loopVariable);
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
    const staticAssert = openAfterTwoKeywords(parser, Node.Kind.staticAssert);
    parser.expect(Token.Kind.parenOpen);
    parser.conditionWith!(Parser.wholeAssignment);
    parser.close(staticAssert);
    messageUntilEnd(parser);
}


// The arguments that dmd makes a message of, after the one before them, and
// the end of the declaration. They have no meaning here, only a syntax: it is
// dmd that prints the message.
private void messageUntilEnd(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: basicTypeOf;
    import snakebite.frontends.syntax.templates: hideFrom;

    const firstSlot = parser.templatePosition.numSlots;
    const start = parser.nextNode;
    while (parser.accept(Token.Kind.comma)
            && parser.token != Token.Kind.parenClose)
        // For D, an argument that starts with a basic type can be a type.
        if (basicTypeOf(parser.token).isNull)
            parser.wholeAssignment;
        else
            parser.typeOrAssignment;
    parser.takeBack(start);
    hideFrom(parser, firstSlot);
    parser.expect(Token.Kind.parenClose);
    parser.expect(Token.Kind.semicolon);
}


private void localImport(ref Parser parser) @safe {
    import snakebite.frontends.syntax.skimmer: readLocalImport;

    const position = parser.token.start;
    const firstImport = parser.nextImport;
    const firstName = parser.nextDeclaration;
    parser.readWith!readLocalImport(parser.isDiscarded);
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
        if (!import_.isOpen && !import_.isRenamed)
            continue;
        parser.add(Node.ofFullImport(ImportIndex(i)), position);
        const isInBlock = import_.isOpen && !parser.isConditional
            && parser.templatePosition.isFunction
            && !parser.syntax.source.isMixed(position);
        if (isInBlock)
            parser.syntax.addToFunction(ImportIndex(i));
    }
}


// Whether a `pragma(msg, ...);` is at the token.
package bool isMessage(ref Parser parser) @safe {
    if (parser.token != Keyword.pragma_
            || parser.peek != Token.Kind.parenOpen)
        return false;
    // `auto`: `next` and `skipGroup` move it.
    auto lexer = parser.lexerAfterToken;
    lexer.next;
    const isNamed = parser.syntax.textOf(lexer.next) == "msg";
    return isNamed && lexer.skipGroup && lexer.next == Token.Kind.semicolon;
}


private void message(ref Parser parser) @safe {
    parser.add(Node.ofMessage, parser.token.start);
    parser.advance;
    parser.expect(Token.Kind.parenOpen);
    // `msg`: `isMessage` read it.
    parser.advance;
    messageUntilEnd(parser);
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
// template. `kindInFunction` is as for `declaredSlot`.
private void setSlot(
    ref Parser parser,
    in NodeIndex node,
    in NameIndex name,
    in TemplateName.Kind kindInFunction = TemplateName.Kind.other,
) @safe {
    if (!parser.isInTemplate || parser.isInvalid)
        return;
    const identifier = parser.identifierOf(name);
    if (parser.isInMembers && Identifiers.isOperator(identifier)
            && identifier != Identifiers.WellKnown.opAssign_
            && identifier != Identifiers.WellKnown.opDollar_)
        parser.missing("an operator of a type");
    const slot = declaredSlot(parser, identifier, kindInFunction);
    if (!parser.isInvalid)
        parser.setMemberSlot(node, slot);
}


private void aliasDeclaration(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: checkQualifiers;

    const alias_ = parser.open(Node.Kind.alias_);
    parser.advance;
    const next = parser.peek;
    if (parser.token == Keyword.this_
            || (parser.token.isName && next == Keyword.this_))
        return aliasThisDeclaration(parser, alias_);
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
    checkQualifiers(parser);
    parser.aliased;
    setSlot(parser, alias_, name);
    endOfDeclaration(parser);
    parser.close(alias_);
}

// The keyword has a member slot so that the aggregate can resolve the target
// with the same declaration storage it uses for other aliases.
private void aliasThisDeclaration(ref Parser parser, in NodeIndex alias_)
    @safe
{
    if (!parser.isInMembers)
        return missingInstead(parser, alias_, "`alias this` in this scope");
    const first = parser.token.start;
    if (parser.accept(Keyword.this_)) {
        parser.addPlainName(aliasThisIdentifier, first);
        parser.expect(Token.Kind.assign);
        parser.plainName;
    } else {
        const target = parser.identifier;
        parser.addPlainName(aliasThisIdentifier, parser.token.start);
        parser.accept(Keyword.this_);
        parser.addPlainName(target, first);
    }
    setSlot(parser, alias_, parser.nameOf(aliasThisIdentifier));
    endOfDeclaration(parser);
    parser.close(alias_);
}

// This keyword cannot name an ordinary member. The `this` slot remains the
// receiver of a method.
package(snakebite.frontends) enum aliasThisIdentifier =
    IdentifierNumber(Keyword.alias_);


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
    parser.addMissing(construct, position, IsSyntaxKnown.no);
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
    setSlot(parser, node, name, TemplateName.Kind.numbered);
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


// Adds a parent for the declaration at the position, which gets the attributes
// around it.
private NodeIndex openWithAttributes(
    ref Parser parser,
    in Node.Kind kind,
    in FunctionAttributes attributes = FunctionAttributes.init,
) @safe {
    const node = parser.open(kind);
    const last = attributes.lastUserAttribute.isNone
        ? parser.outerAttributes.lastUserAttribute
        : attributes.lastUserAttribute;
    parser.setAttributes(node, last);
    return node;
}


// Whether the `enum` at the position is a type and not a constant.
package bool startsEnumType(ref Parser parser) @safe {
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
    const enum_ = openWithAttributes(parser, Node.Kind.enumConstant);
    parser.advance;
    if (parser.outerAttributes.isFuture)
        return missingInstead(parser, enum_, "`@__future` on a constant");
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
    setSlot(parser, enum_, name, TemplateName.Kind.numbered);
    endOfDeclaration(parser);
    parser.close(enum_);
}


private void enumType(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: hasBareQualifier;

    if (!parser.peek.isName)
        return enumWithNoName(parser);
    const enum_ = openWithAttributes(parser, Node.Kind.enumType);
    parser.advance;
    const name = parser.plainName;
    if (parser.accept(Token.Kind.colon)) {
        // A qualifier needs parentheses here.
        if (hasBareQualifier(parser))
            return parser.fail;
        parser.wholeType;
    } else
        parser.absent;
    if (parser.token == Token.Kind.semicolon) {
        setSlot(parser, enum_, name, TemplateName.Kind.numbered);
        parser.close(enum_);
        return parser.advance;
    }
    parser.expect(Token.Kind.braceOpen);
    // dmd refuses it, but not in a template that nothing asks for.
    if (parser.token == Token.Kind.braceClose)
        parser.missing("an enum with no member in its braces");
    while (parser.token != Token.Kind.braceClose && !parser.isInvalid)
        enumMember(parser);
    parser.expect(Token.Kind.braceClose);
    setSlot(parser, enum_, name, TemplateName.Kind.numbered);
    parser.close(enum_);
}


// `enum { a, b }`: each member is a constant of its own.
private void enumWithNoName(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: hasBareQualifier;

    const around = parser.outerAttributes;
    // dmd gives the other attributes to what comes after the enum in a group
    // of a user attribute too: `@a: @safe enum { b } void f() {}`.
    const isLeaving = !around.lastUserAttribute.isNone
        && around.withoutUserAttributes != FunctionAttributes.init;
    if (isLeaving)
        parser.missing("an enum with no name and with these attributes");
    const numPassed = parser.numPassedAttributes;
    const first = parser.open(Node.ofMemberOfEnum);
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
    attributesOfMember(parser, first);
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
    if (parser.numPassedAttributes != numPassed)
        checkNamesInAttributes(parser, first, numPassed);
}


// Stops when an attribute of a member of the enum whose first one is at `first`
// names a member of it: dmd refuses that in most cases, as a circular
// reference. The parser went past `numPassed` attributes before the enum.
private void checkNamesInAttributes(
    ref Parser parser,
    in NodeIndex first,
    in uint numPassed,
) @safe {
    import snakebite.frontends.syntax.attributes: hasPassedName;

    if (parser.isInvalid)
        return;
    bool isMember(in IdentifierNumber name) {
        foreach (member; parser.nodesFrom(first))
            if (parser.identifierOf(nameAt(parser, member)) == name)
                return true;
        return false;
    }
    if (hasPassedName!isMember(parser, numPassed))
        parser.missing("an enum member in the attribute of one");
}


// Reads a member of an enum with no name that is after the one with the name
// `before`; returns its name. The first member, `base`, has the type of the
// enum, if that has one.
private IdentifierNumber laterMember(
    ref Parser parser,
    in IdentifierNumber before,
    in IdentifierNumber base,
) @safe {
    const member = parser.open(Node.ofMemberOfEnum);
    attributesOfMember(parser, member);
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


// Goes past the attributes at the position, of the member at `member` of an enum
// with no name.
private void attributesOfMember(ref Parser parser, in NodeIndex member) @safe {
    import snakebite.frontends.syntax.attributes: passUserAttribute;

    FunctionAttributes own;
    while (startsUserAttribute(parser)) {
        parser.advance;
        passUserAttribute(parser, own, Node.AttributeForm.ofEnumMember);
    }
    const all = own.within(parser.outerAttributes);
    parser.setAttributes(member, all.lastUserAttribute);
}


private bool startsUserAttribute(ref Parser parser) @safe {
    import snakebite.frontends.syntax.functions: isKnownAttribute;

    if (parser.token != Token.Kind.at_)
        return false;
    if (isKnownAttribute(parser.peek))
        parser.missing("this attribute of an enum member");
    return true;
}


// Whether the member of an enum at the position has a type of its own.
private bool startsWithType(ref Parser parser) @safe {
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
    setSlot(parser, member, name, TemplateName.Kind.enumMember);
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
    import snakebite.frontends.syntax.attributes:
        passOwnAttributes, readPassedAttributes;

    const member = parser.open(Node.Kind.enumMember);
    const numPassed = parser.numPassedAttributes;
    if (startsUserAttribute(parser))
        passOwnAttributes(parser, Node.AttributeForm.ofEnumMember);
    if (!parser.token.isName)
        parser.missing("this form of an enum member");
    parser.plainName;
    if (parser.accept(Token.Kind.assign))
        parser.wholeAssignment;
    else
        parser.absent;
    const hasAttributes = parser.numPassedAttributes != numPassed;
    readPassedAttributes(parser, numPassed);
    parser.close(member);
    if (hasAttributes) {
        // `auto`: it gets what the text says.
        auto node = parser.node(member);
        node.setUserAttributes;
        parser.setNode(member, node);
    }
    if (parser.token != Token.Kind.braceClose)
        parser.expect(Token.Kind.comma);
}


// A struct, a union, a class or an interface, from its keyword on. `attributes`
// are those before it.
package void aggregate(
    ref Parser parser,
    in FunctionAttributes attributes,
) @safe {
    const aggregate = openWithAttributes(parser, Node.Kind.aggregate, attributes);
    const keyword = parser.token.keyword.aggregateAs!TypeKeyword;
    const isOfObjects = startsClass(parser.token)
        ? IsClassOrInterface.yes
        : IsClassOrInterface.no;
    if (!canBeOfAggregate(attributes, isOfObjects))
        parser.missingAtToken("this attribute of a declaration of a type");
    if (parser.outerAttributes.isOfClass)
        parser.missingAtToken(
            "a type in a block with an attribute of a member of a class",
        );
    const keywordPosition = parser.token.start;
    parser.advance;
    const next = parser.peek;
    const startsBases = isOfObjects && next == Token.Kind.colon;
    if (!parser.token.isName || (next != Token.Kind.braceOpen
            && next != Token.Kind.parenOpen && !startsBases))
        return missingInstead(
            parser,
            aggregate,
            "a type with no name or with no body",
        );
    const name = parser.plainName;
    if (next == Token.Kind.parenOpen) {
        // The members of an instance get the attributes from the record.
        const outer = parser.outerAttributes;
        parser.outerAttributes = attributes.within(outer);
        const form = keyword.aggregateAs!(Template.Form);
        templateAfterName(parser, form, aggregate, name);
        parser.outerAttributes = outer;
        return;
    }
    if (isOfObjects)
        bases(parser, keyword);
    else
        parser.add(Node.ofTypeKeyword(keyword), keywordPosition);
    parser.expect(Token.Kind.braceOpen);
    // The members can use the name.
    setSlot(parser, aggregate, name, TemplateName.Kind.numbered);
    members(parser, isOfObjects, attributes);
    parser.close(aggregate);
}


// Whether this frontend has all of `attributes` for a declaration of a type.
private bool canBeOfAggregate(
    in FunctionAttributes attributes,
    in IsClassOrInterface isClassOrInterface,
) @safe @nogc nothrow pure {
    import snakebite.ffi.argumentplan: Linkage;

    // A linkage of a class can also change its layout.
    const hasKnownLinkage =
        !isClassOrInterface || attributes.linkage == Linkage.default_
            || attributes.linkage == Linkage.d;
    const FunctionAttributes known = {
        safety: attributes.safety,
        linkage: attributes.linkage,
        isStatic: attributes.isStatic,
        isFinal: isClassOrInterface && attributes.isFinal,
        isAbstract: isClassOrInterface && attributes.isAbstract,
    };
    return hasKnownLinkage && attributes.withoutUserAttributes == known;
}


// The `bases` of the class or the interface that `keyword` declares, from the
// `:` before them on, or from the `{` or the constraint when it has none.
package void bases(ref Parser parser, in TypeKeyword keyword) @safe {
    const bases = parser.open(Node.ofBases(keyword));
    if (parser.accept(Token.Kind.colon))
        do
            parser.wholeType;
        while (!parser.isInvalid && parser.accept(Token.Kind.comma));
    parser.close(bases);
}


// The declaration of the type that the instances of `template_` are. The text
// is after the `{` of the template, which has the bases of a class.
package void aggregateOfTemplate(
    ref Parser parser,
    in Template template_,
) @safe {
    const position = parser.token.start;
    const aggregate = openWithAttributes(parser, Node.Kind.aggregate);
    parser.add(Node.ofPlainName(template_.name), position);
    const keyword = template_.form.aggregateAs!TypeKeyword;
    const isOfObjects = template_.isClassOrInterface
        ? IsClassOrInterface.yes
        : IsClassOrInterface.no;
    if (isOfObjects)
        parser.close(parser.open(Node.ofBases(keyword)));
    else
        parser.add(Node.ofTypeKeyword(keyword), position);
    const FunctionAttributes attributes = {
        isFinal: template_.attributes.isFinal,
        isAbstract: template_.attributes.isAbstract,
    };
    members(parser, isOfObjects, attributes);
    setSlot(parser, aggregate, template_.name);
    parser.close(aggregate);
}
