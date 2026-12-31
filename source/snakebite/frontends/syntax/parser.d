module snakebite.frontends.syntax.parser;


private:


import snakebite.frontends.syntax.attributes: PendingAttribute;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.functions: bitField;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.nodewriter: NodeWriter;
import snakebite.frontends.syntax.numbers:
    AttributeIndex, BlockIndex, ConditionIndex, IdentifierNumber, MemberSlot,
    NameIndex, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    Block, Extent, FunctionAttributes, IsSyntaxKnown, Node, Operator,
    Qualifiers, Representation, ScopeGuard, Template, TemplateName, Visibility;
import snakebite.frontends.syntax.restored: setUntilEnd;
import snakebite.frontends.syntax.templatescope: TemplateScope;
import snakebite.frontends.syntax.textliterals: Finding;
import snakebite.frontends.syntax.token: Keyword, Token;
import snakebite.frontends.syntax.tokenreader: TokenReader;
import snakebite.frontends.syntax.types: IsNew;
import std.typecons: Flag, Nullable;


// Whether a text is a D program as far as the function that says so looked.
// It gives no message: dmd prints the errors of an invalid program.
package(snakebite) enum Validity {
    invalid,
    valid,
}


// Stops at a text that dmd does not read as UTF-8, and at one with a mark of
// its encoding. The first characters say which it is, as D has it.
private void checkEncoding(ref const Representation syntax) @safe {
    import snakebite.frontends.syntax.moduletext: ModuleText;
    import std.algorithm.comparison: min;
    import std.algorithm.searching: canFind;
    import std.ascii: isASCII;
    import std.string: representation;

    // A character of UTF-16 or UTF-32 that is ASCII has a byte 0.
    enum numChecked = 2;

    const text = syntax.text[0 .. $ - 1];
    const start = text[0 .. min(numChecked, text.length)];
    const isUtf8 = start.length == 0 || (start[0].isASCII
        && !start.representation.canFind(ModuleText.end));
    if (!isUtf8)
        syntax.notImplementedAt(/*position*/ 0, "the encoding of this file");
}


// The first branch of a `static if` of a function, whose text is before the
// position.
private struct FirstBranch {
    // That of the function.
    private uint level;
    // The slots from `firstSlot` to `endSlot` are of the names that the branch
    // declares.
    private uint firstSlot;
    private uint endSlot;
}


// Reads the text of one module.
package(snakebite.frontends) struct Parser {
    @safe:

    import snakebite.frontends.syntax.classes: superExpression;
    import snakebite.frontends.syntax.compiletime:
        isExpression, traitsExpression;
    import snakebite.frontends.syntax.functions:
        functionLiteral, startsLiteral;
    import snakebite.frontends.syntax.loops: foreachStatement;
    import snakebite.frontends.syntax.mixins: mixedPart, readsMixedText;
    import snakebite.frontends.syntax.templates: addName, addThis;
    import snakebite.frontends.syntax.types:
        basicPart, basicSuffixes, basicTypeOf, bracketSuffix, dotSuffix,
        hasBareQualifier, instanceSuffix, pointerSuffix, qualifierOf,
        startsType, stopAtTwoQualifiers;

    private Representation* _syntax;
    private Identifiers* _identifiers;
    private NodeWriter _nodes;
    private TokenReader _tokens;
    // Whether a `$` has a meaning.
    private bool _isInBrackets;
    private PossibleType _possibleType;

    // The names of the templates and the functions that the text is in.
    private TemplateScope _templates;

    // The level of the template or the function whose text is now in a branch
    // of a `static if`, or of the block whose text is in a `static foreach`.
    // It is 0 when the text is in neither, or in a block of a function in the
    // branch.
    private uint _conditionalLevel;

    // The first branches of the `static if`s of functions that the text is in
    // the `else` of.
    private Column!FirstBranch _firstBranches;

    // Whether the text is in the first branch of a condition whose `else` could
    // come next, with no `{` between them.
    private bool _isElseAwaited;

    // The condition of the module that the text is in, or none.
    private ConditionIndex _moduleCondition;

    // How many statements and expressions are around the token, each inside the
    // one before it: see `nested`.
    private uint _depth;
    // Whether the text is in an expression or a type.
    private bool _isInExpression;

    // Whether the text is in an operand of `typeof` or of
    // `__traits(compiles)`, but not in a function literal there.
    private bool _isInTrial;

    // Whether the text is in the condition of a `static if`, of a
    // `static assert` or of a constraint.
    private bool _isInCondition;

    // `syntax` has the source, and gets what the parser reads.
    package(snakebite.frontends) this(
        Representation* syntax,
        Identifiers* identifiers,
    ) {
        _syntax = syntax;
        _identifiers = identifiers;
        _nodes = NodeWriter(syntax);
        _templates = TemplateScope(syntax, identifiers.capacity);
        _tokens = TokenReader(syntax, identifiers);
    }

    // The visibility of the members of the type that the text is in, from the
    // position on.
    package Visibility memberVisibility;

    // The visibility that the text around the position gives each declaration of
    // the module, or null when nothing says one.
    package Nullable!Visibility outerVisibility;
    // Whether the module does not have the text, because of a `version` or a
    // `debug`: only its syntax counts.
    package bool isDiscarded;
    // The visibility among the attributes of the declaration that the parser
    // reads, or null.
    package Nullable!Visibility ownVisibility;

    // The attributes of the source that the parser went past and has to read
    // after the declaration that has them.
    private Column!PendingAttribute _passedAttributes;

    // The attributes that the text around the position gives each function.
    package FunctionAttributes outerAttributes;
    // The attributes of the declaration whose type is at the position, with
    // those around it: a type of a function in it gets them. Null for a
    // declaration that says none.
    package Nullable!FunctionAttributes typeAttributes;

    // Whether the text is one of a module that the program imports: it has no
    // error.
    package(snakebite.frontends) bool isImported;

    // What the modules of this package that read a part of the text use.

    package ref inout(TokenReader) tokens() inout return {
        return _tokens;
    }
    alias tokens this;

    // The names of the templates and the functions that the text is in: see
    // `TemplateScope`.

    package bool isInTemplate() const {
        return _templates.isInTemplate;
    }

    // Whether `ownVisibility` says that not all modules see the declaration.
    package bool hasLimitedVisibility() const {
        return !ownVisibility.isNull
            && ownVisibility.get != Visibility.public_;
    }

    // Whether the text is in a type, and in no function of it.
    package bool isInMembers() const {
        return isInTemplate && ownTemplate.hasMembers;
    }

    // Whether that type is a class or an interface.
    package bool isInClassMembers() const {
        return isInTemplate && ownTemplate.hasClassMembers;
    }

    package TemplateScope.Position templatePosition() const {
        return _templates.position;
    }

    // The template that the text is in.
    package ref const(Template) ownTemplate() const return {
        return _syntax.template_(templatePosition.template_);
    }

    // Goes out of each template, and into `template_` if it is not none, to
    // read its text from the byte `start` on.
    package void moveIntoTemplate(in TemplateIndex template_, in uint start) {
        _templates.moveInto(template_, start);
    }

    // As above, to read the text of a mixin at the byte `start`, which declares
    // no names of the template.
    package void moveAroundMixin(in TemplateIndex template_, in uint start) {
        _templates.moveAround(template_, start);
    }

    package TemplateScope.Position enterTemplate(in TemplateIndex template_) {
        return _templates
            .start(template_, _syntax.template_(template_).isFunction);
    }

    package void leaveTemplate(in TemplateScope.Position outer) {
        _templates.leave(outer);
    }

    // The representation gets the names of the template that the text is in.
    package void keepNames() {
        const position = templatePosition;
        _syntax.setNames(
            position.template_,
            _templates.ownNames,
            position.numSlots,
        );
    }

    package MemberSlot ownSlotOf(in IdentifierNumber identifier) const {
        return _templates.ownSlotOf(identifier);
    }

    package Nullable!TemplateName templateNameOf(
        in IdentifierNumber identifier,
    ) {
        return _templates.find(identifier);
    }

    package bool isLate(
        in IdentifierNumber identifier,
        in Nullable!TemplateName name,
    ) const {
        return _templates.isLate(identifier, name);
    }

    package bool hasOwnMixin() const {
        return _templates.hasOwnMixin;
    }

    // The number of the identifier `spelling`.
    package IdentifierNumber numberOf(in char[] spelling) {
        return _identifiers.numberOf(spelling);
    }

    package IdentifierNumber identifierOf(in MemberSlot slot) const {
        return _templates.identifierOf(slot);
    }

    package IdentifierNumber identifierOf(in NameIndex name) const {
        return _syntax.identifierOf(name);
    }

    package MemberSlot addSlot(
        in IdentifierNumber identifier,
        in TemplateName.Kind kind,
    ) {
        return _templates.add(identifier, kind, token.start);
    }

    package void setMixin(in MemberSlot slot) {
        _templates.setMixin(slot);
    }

    // Lets the text from the position on use the name with `slot`, which was
    // hidden.
    package void showSlot(in MemberSlot slot) {
        showSlot(slot, token.start);
    }

    // As above, from the byte `start` on.
    package void showSlot(in MemberSlot slot, in uint start) {
        _templates.show(slot, start);
    }

    // The token declares `identifier`, a name of the template, again.
    package void declareAgain(in IdentifierNumber identifier) {
        _templates.declareAgain(identifier, token.start);
    }

    // The token is after a loop that starts at the byte `start`.
    package void endLoop(in uint start) {
        _templates.endLoop(start, token.start);
    }

    package void hideSlot(in MemberSlot slot) {
        _templates.hide(slot, token.start);
    }

    package void makePrivate(in uint firstSlot) {
        _templates.makePrivate(firstSlot);
    }

    package bool isInInnermostBlock(in IdentifierNumber identifier) const {
        return _templates.isInBlock(identifier);
    }

    // Whether an instance of the function with the text at the position has no
    // `slot`: a `static if` has one of the two.
    package bool isAlternative(in MemberSlot slot) const {
        foreach (branch; _firstBranches.items)
            if (branch.level == templatePosition.level
                    && slot.value >= branch.firstSlot
                    && slot.value < branch.endSlot)
                return true;
        return false;
    }

    package bool isInTrial() const {
        return _isInTrial;
    }

    package bool isInCondition() const {
        return _isInCondition;
    }

    package bool isConditional() const {
        return _conditionalLevel != 0
            && _conditionalLevel == templatePosition.level;
    }

    // Reads the operand of `typeof`.
    package void typeofOperand() {
        trial!wholeExpression;
    }

    // Reads an operand of `__traits(compiles)`.
    package void compilesOperand() {
        trial!typeOrAssignment;
    }

    private void trial(alias read)() {
        const outer = _isInTrial.setUntilEnd(true);
        read;
    }

    // Reads a condition that is known at compile time with `read`.
    package void conditionWith(alias read)() {
        const outer = _isInCondition.setUntilEnd(true);
        __traits(child, this, read);
    }

    // Reads the declaration that starts with the token with `read`, which has a
    // lexer of its own. `read` also gets `arguments`.
    package void readWith(alias read, Arguments...)(in Arguments arguments) {
        // `auto`: `read` moves it.
        auto lexer = lexerAfterToken;
        lexer.moveTo(token.start);
        if (read(_syntax, lexer, arguments) == Validity.invalid)
            return fail;
        moveTo(lexer.position);
    }

    // Moves after the block whose `{` is the token. Returns the block, which
    // is the body of a template, or none when the text has an error.
    package BlockIndex passTemplateBlock() {
        const start = token.end;
        skipBlock;
        return isInvalid ? BlockIndex.init : _syntax.addBlock(Block(start));
    }

    // The contracts belong to the same lazy range as the function body.
    package BlockIndex passFunctionWithPreconditions() {
        const start = token.start;
        functionPreconditions!false;
        if (isInvalid)
            return BlockIndex.init;
        skipBlock;
        return isInvalid ? BlockIndex.init : _syntax.addBlock(Block(start));
    }

    // The preconditions and the body have distinct scopes and entry points.
    package void readFunctionWithPreconditions() {
        const clauses = open(Node.Kind.compound);
        functionPreconditions!true;
        close(clauses);
        if (!isInvalid)
            compoundStatement(Scoping.afterBlock);
    }

    private void functionPreconditions(bool readsStatements)() {
        while (accept(Keyword.in_)) {
            if (token != Token.Kind.braceOpen)
                return missingAtToken("an expression precondition");
            static if (readsStatements)
                compoundStatement(Scoping.inBlock);
            else
                skipBlock;
            if (isInvalid)
                return;
        }
        if (token == Keyword.out_)
            return missingAtToken("a postcondition");
        if (!accept(Keyword.do_) && token.isName
                && _syntax.textOf(token) == "body")
            advance;
        if (token != Token.Kind.braceOpen)
            missingAtToken("the body of a function after its preconditions");
    }

    // Reads the type at the byte `start`, and goes back to the position.
    package void typeAt(in uint start) {
        if (isInvalid)
            return;
        const position = token;
        moveTo(start);
        wholeType;
        if (!isInvalid)
            backTo(position);
    }

    // The nodes. A parent gets its end when its children are there.

    // The index that the next node gets.
    package uint numPassedAttributes() const @nogc nothrow pure {
        return _passedAttributes.length;
    }

    // Keeps an attribute that the parser went past.
    package void addPassed(in PendingAttribute attribute) nothrow pure {
        _passedAttributes.put(attribute);
    }

    package PendingAttribute passedAttribute(in uint index) const
        @nogc nothrow pure
    {
        return _passedAttributes[index];
    }

    // The attributes from the number `numBefore` on are nodes now.
    package void dropPassedAttributes(in uint numBefore) @nogc nothrow pure {
        _passedAttributes.truncate(numBefore);
    }

    // The attribute `index` is the node at `node`, which is at the position.
    package void placeAttribute(in AttributeIndex index, in NodeIndex node) {
        // `auto`: it gets its place.
        auto attribute = _syntax.attribute(index);
        attribute.node = node;
        attribute.template_ = templatePosition.template_;
        attribute.condition = moduleCondition;
        _syntax.setAttribute(index, attribute);
    }

    package NodeIndex nextNode() const {
        return _nodes.next;
    }

    package NodeIndex add(in Node node, in uint position) {
        return _nodes.add(node, position);
    }

    // Adds `parent`, which starts at the token. `close` ends it.
    package NodeIndex open(in Node parent) {
        return _nodes.add(parent, token.start);
    }

    package void close(in NodeIndex parent) {
        _nodes.close(parent);
    }

    // Makes the nodes from `first` to the last one the children of a node of
    // `kind`.
    package void wrap(in NodeIndex first, in Node.Kind kind) {
        wrap(first, Node.ofKind(kind));
    }

    package void wrap(in NodeIndex first, in Node parent) {
        _nodes.wrap(first, parent);
    }

    // Stops at a `__FILE__` or a `__LINE__` that is a part of the default
    // argument whose nodes start at `first`: it means the place that uses the
    // argument.
    package void stopAtPartOfPlace(in NodeIndex first) {
        foreach (i; first.value + 1 .. nextNode.value) {
            const kind = _syntax.node(NodeIndex(i)).kind;
            if (kind == Node.Kind.fileName || kind == Node.Kind.lineNumber)
                missing("a `__FILE__` or a `__LINE__` in a default argument");
        }
    }

    // Takes back the nodes from `first` on, which are not in an expression.
    package void takeBack(in NodeIndex first) {
        _nodes.takeBack(first);
    }

    // Adds the node of an `int` that the source does not write.
    package void addInteger(in ulong value, in uint position) {
        import snakebite.frontends.syntax.representation: BasicType;

        const literal = _syntax.addLiteral(value);
        _nodes.add(Node.ofInteger(BasicType.int_, literal), position);
    }

    // Takes back the nodes and the templates from `start` on, which are not in
    // an expression.
    package void takeBack(in Extent start) {
        takeBack(start.node);
        _syntax.takeBackTemplates(start);
    }

    // Adds a node for `construct`, which this frontend does not have. The
    // compile stops if something demands it.
    package void addMissing(
        in char[] construct,
        in uint position,
        in IsSyntaxKnown isSyntaxKnown,
    ) {
        const name = _syntax.nameOf(_identifiers.numberOf(construct));
        _nodes.add(Node.ofMissing(name, isSyntaxKnown), position);
    }

    // Stops at the construct that the node `node` of `addMissing` is for.
    package noreturn missingAt(in NodeIndex node) {
        const name = _syntax.node(node).name;
        const construct = _identifiers.spellingOf(_syntax.identifierOf(name));
        _syntax.notImplemented(node, construct);
    }

    // Reads the declarations of the module and finds the ends of the function
    // bodies. It does not read the bodies.
    package(snakebite.frontends) Validity parseModule() {
        checkEncoding(*_syntax);
        _syntax.reserve;
        module_;
        return validity;
    }

    // The text is in the `[]` of an index or a slice until the result goes.
    package auto enterBrackets() return @nogc {
        return _isInBrackets.setUntilEnd(true);
    }

    // The statements up to the end of the text.
    package void statementsUntilEnd() {
        while (token != Token.Kind.end) {
            // D permits an empty statement in a block only.
            if (token == Token.Kind.semicolon)
                return fail;
            nested!statement(Place.inBlock);
        }
    }

    package noreturn missing(in char[] construct) {
        _syntax.notImplementedAt(token.start, construct);
    }

    // The construct that starts with the token is missing. `construct` names
    // it, when the token does not say what it is.
    package noreturn missingAtToken(in string construct) {
        import std.conv: text;

        const spelling = _syntax.textOf(token);
        if (token.isKeyword)
            missing(text("`", spelling, "`"));
        with (Token.Kind) switch (token.kind) {
            case foreignIdentifier:
                missing("an identifier with a character that is not ASCII");
            case character: missing("a character literal");
            case string_: missing("a string literal");
            case at_: missing("an attribute");
            default: missing(construct);
        }
    }

    // Reads, with `read`, a statement or an expression that is inside another
    // one. The parser and the rules call themselves for it, so the stack sets
    // a limit.
    private auto nested(alias read, Arguments...)(in Arguments arguments) {
        import std.conv: text;

        // The rules need up to 4 KiB of the stack for one level, and the
        // stack has 8 MiB: this is not more than half of it.
        enum maxDepth = 1_000;

        const outer = _depth.setUntilEnd(_depth + 1);
        if (_depth > maxDepth)
            missing(text(
                "more than ",
                maxDepth,
                " statements and expressions inside each other",
            ));
        return read(arguments);
    }

    // Adds a parent that starts at the token. `_nodes.close` ends it.
    package NodeIndex open(
        in Node.Kind kind,
        in Operator operator = Operator.none,
    ) {
        return _nodes.add(Node.ofKind(kind, operator), token.start);
    }

    // Declarations.

    private void module_() {
        advance;
        readModuleName;
        declarationsOfModule;
    }

    // The declarations up to the end of the text.
    package void declarationsOfModule() {
        while (token != Token.Kind.end)
            if (!accept(Token.Kind.semicolon))
                declaration;
    }

    // The condition of the module that the text is in, or none.
    package ConditionIndex moduleCondition() const @nogc {
        return _moduleCondition;
    }

    // The text is in `condition` until the result goes.
    package auto enterCondition(in ConditionIndex condition) return @nogc {
        return _moduleCondition.setUntilEnd(condition);
    }

    // The branches after the `)` of a condition. `read` reads each of them, and
    // gets whether it is the one after `else`. D refuses an `else` that a
    // reader could give to another condition than D does. A condition with a `:`
    // has all that follows, and waits for no `else`. The result says whether
    // there is an `else`.
    package bool branches(scope void delegate(in bool isElse) @safe read) {
        {
            const awaited = _isElseAwaited.setUntilEnd(
                _isElseAwaited || token != Token.Kind.colon,
            );
            read(/*isElse*/ false);
        }
        if (!accept(Keyword.else_))
            return false;
        read(/*isElse*/ true);
        const isPaired = token == Keyword.else_ || token == Keyword.catch_
            || token == Keyword.finally_;
        if (_isElseAwaited && !isPaired)
            fail;
        return true;
    }

    // The text is in a `{}` until the result goes: an `else` in it is of no
    // condition around it.
    package auto enterBraces() return @nogc {
        return _isElseAwaited.setUntilEnd(false);
    }

    // Until the result goes, the text is in a branch of a `static if`, or in a
    // `static foreach`, of the template or the function at the position.
    package auto enterConditional() return {
        return _conditionalLevel.setUntilEnd(templatePosition.level);
    }

    package void addBoolean(in bool value, in uint position) {
        _nodes.add(Node.ofBoolean(value), position);
    }

    // Goes over an identifier that the source declares or refers to; returns
    // its number.
    package IdentifierNumber identifier() {
        if (token == Token.Kind.foreignIdentifier)
            missingAtToken("an identifier");
        const number = token.identifier;
        expectName;
        return number;
    }

    private void declaration() {
        import snakebite.frontends.syntax.declarations: moduleDeclaration;

        moduleDeclaration(this);
    }

    // Statements.

    // Where one can use the variables that a statement in `{}` declares.
    private enum Scoping {
        inBlock,
        // Also after the `}`, up to the end of the statement around it.
        afterBlock,
    }

    // The statements up to the `}` that ends the body of a function, and that
    // `}`.
    package void statementsUntilClose() {
        statementsUntilClose(Scoping.afterBlock);
    }

    // The statements up to the `}` and that `}`.
    private void statementsUntilClose(in Scoping scoping) {
        const outer = _templates.enterBlock;
        const isElseAwaited = _isElseAwaited.setUntilEnd(false);
        const conditionalLevel = _conditionalLevel.setUntilEnd(0);
        const numImports = _syntax.functionImports.length;
        while (token != Token.Kind.braceClose && token != Token.Kind.end)
            nested!statement(Place.inBlock);
        expect(Token.Kind.braceClose);
        _syntax.endBlockOfImports(numImports, token.start);
        if (scoping == Scoping.inBlock)
            _templates.leaveBlock(outer, token.start);
    }

    // A branch of a `static if` in a function: `{ ... }` or one statement. It
    // is one node. The text after it can use the names that it declares.
    package void branchOfStaticIf() {
        const outer = enterConditional;
        unscopedStatements;
    }

    // As `branches`, for a `static if` that starts at `position`.
    package bool branchesOfStaticIf(
        in TemplateScope.Position position,
        scope void delegate() @safe read,
    ) {
        const numBranches = _firstBranches.length;
        const hasElse = branches((in isElse) {
            if (isElse && position.isFunction) {
                const endSlot = templatePosition.numSlots;
                _firstBranches.put(
                    FirstBranch(position.level, position.numSlots, endSlot),
                );
            }
            read();
        });
        _firstBranches.truncate(numBranches);
        return hasElse;
    }

    // `{ ... }` or one statement, as one node. The text after it can use the
    // names that it declares.
    package void unscopedStatements() {
        const statements = open(Node.Kind.compound);
        statementsOfBranch;
        _nodes.close(statements);
    }

    // As `unscopedStatements`, with no node around them.
    private void statementsOfBranch() {
        if (accept(Token.Kind.braceOpen)) {
            const braces = enterBraces;
            while (token != Token.Kind.braceClose && token != Token.Kind.end)
                nested!statement(Place.inBlock);
            expect(Token.Kind.braceClose);
        } else if (token == Token.Kind.semicolon)
            fail;
        else
            nested!statement(Place.inBlock);
    }

    private enum EndsAtBreak : bool { no, yes }

    // Where a statement is.
    private enum Place {
        // Between other statements.
        inBlock,
        // Between the statements after a `case` or a `default`. It is not a `;`
        // alone.
        afterCase,
        // A part of an `if` or of a loop. It is one node, and not a `;` alone.
        inStatement,
    }

    // The body of an `if` or of a loop: its variables end with it.
    private void scopedStatement() {
        const outer = _templates.enterBlock;
        const conditionalLevel = _conditionalLevel.setUntilEnd(0);
        const numImports = _syntax.functionImports.length;
        nested!statement(Place.inStatement);
        _syntax.endBlockOfImports(numImports, token.start);
        _templates.leaveBlock(outer, token.start);
    }

    // Reads one statement. It adds one node, or more for `int a, b;` in a
    // block.
    private void statement(in Place place) {
        import snakebite.frontends.syntax.declarations: isMessage;
        import snakebite.frontends.syntax.functions: startsFunction;

        if (token == Token.Kind.semicolon) {
            if (place != Place.inBlock)
                return fail;
            const empty = open(Node.Kind.compound);
            advance;
            return _nodes.close(empty);
        }
        if (token == Token.Kind.braceOpen)
            return compoundStatement(Scoping.inBlock);
        // An expression can start with these, but not a statement.
        if (token == Token.Kind.ampersand || token == Token.Kind.dollar)
            return fail;
        if (token == Token.Kind.at_)
            return startsFunction(this)
                ? functionIn(place)
                : declarationWithAttributes(place);
        if (!token.isKeyword)
            return startsVariable
                ? variablesIn(place)
                : expressionStatement(place);

        with (Keyword) switch (token.keyword) {
            case if_: return ifStatement;
            case while_: return whileStatement;
            case with_: return withStatement;
            case try_: return tryStatement;
            case scope_:
                if (peek == Token.Kind.parenOpen)
                    return scopeGuardStatement(place);
                break;
            case do_: return doStatement;
            case for_: return forStatement;
            case return_: return returnStatement;
            case throw_: return throwStatement;
            case break_: return jumpStatement(Node.Kind.break_);
            case continue_: return jumpStatement(Node.Kind.continue_);
            case goto_: return gotoStatement;
            case switch_: return switchStatement(Node.Kind.switch_);
            case final_:
                if (peek != Keyword.switch_)
                    break;
                advance;
                return switchStatement(Node.Kind.finalSwitch);
            case case_: return caseStatement(place);
            case default_: return defaultStatement(place);
            case foreach_, foreach_reverse_: return foreachStatement(this);
            case assert_: return assertStatement;
            case version_, debug_: return versionStatement(place);
            case ref_:
                return startsFunction(this)
                    ? functionIn(place)
                    : expressionStatement(place);
            case pure_, nothrow_, extern_:
                if (startsFunction(this))
                    return functionIn(place);
                break;
            case true_, false_, cast_, is_, null_, __traits_, this_,
                    super_, new_, typeid_:
                return expressionStatement(place);
            case import_:
                if (peek == Token.Kind.parenOpen)
                    missing("an `import` expression");
                return declarationIn(place);
            case alias_, enum_, template_, static_, struct_, union_, class_,
                    interface_, __gshared_:
                return declarationIn(place);
            case pragma_:
                if (isMessage(this))
                    return declarationIn(place);
                break;
            case auto_, const_, immutable_, inout_, shared_:
                return variablesIn(place);
            case mixin_:
                return peek == Token.Kind.parenOpen
                    ? mixinIn(place)
                    : declarationIn(place);
            // `typeof(a);` is an expression with no effect.
            case typeof_:
                return startsVariable
                    ? variablesIn(place)
                    : expressionStatement(place);
            case asm_: return asmStatement;
            // A literal, which can have a `}` before the end of the statement.
            case function_, delegate_: return expressionStatement(place);
            // No statement starts with these.
            case else_, in_: return fail;
            default:
        }
        if (startsType(token)) {
            // `int(a)` and `int.max` are expressions.
            const next = peek;
            return next == Token.Kind.parenOpen || next == Token.Kind.dot
                ? expressionStatement(place)
                : variablesIn(place);
        }
        missingStatement;
    }

    // Only the syntax of `asm` is known, which is all that dmd reads of it
    // before the analysis: tokens, with a `;` after each instruction.
    private void asmStatement() {
        const position = token.start;
        advance;
        while (token != Token.Kind.braceOpen) {
            // The other attributes are not permitted here, or need more than
            // one token.
            const isAttribute =
                token == Keyword.pure_ || token == Keyword.nothrow_;
            if (!isAttribute && token != Token.Kind.at_)
                missing("this attribute of an `asm`");
            if (accept(Token.Kind.at_) && !token.isName)
                missing("this attribute of an `asm`");
            advance;
        }
        advance;
        uint numOpenBraces;
        // `auto`: it is that of each instruction in turn.
        auto isInInstruction = false;
        while (token != Token.Kind.end) {
            if (token == Token.Kind.braceClose) {
                if (numOpenBraces == 0)
                    break;
                --numOpenBraces;
            } else if (token == Token.Kind.braceOpen)
                ++numOpenBraces;
            else if (token == Token.Kind.semicolon && numOpenBraces != 0)
                return fail;
            isInInstruction = token != Token.Kind.semicolon;
            advance;
        }
        if (isInInstruction || !accept(Token.Kind.braceClose))
            return fail;
        addMissing("`asm` in a function", position, IsSyntaxKnown.yes);
    }

    // A statement that this frontend does not have. The compile stops if
    // something demands it.
    private void missingStatement() {
        import std.conv: text;

        const spelling = _syntax.textOf(token);
        const isTry = token == Keyword.try_;
        addMissing(
            text("`", spelling, "` in a function"),
            token.start,
            IsSyntaxKnown.no,
        );
        skipStatement;
        if (isInvalid)
            return;
        if (isTry)
            while (token == Keyword.catch_ || token == Keyword.finally_) {
                advance;
                if (token == Token.Kind.parenOpen)
                    skipGroup;
                skipStatement;
                if (isInvalid)
                    return;
            }
        // Then the end that was found is not the one of the statement.
        if (token == Keyword.else_ || token == Keyword.catch_
                || token == Keyword.finally_)
            missingAtToken("a statement");
    }

    // Goes to the end of the statement at the position, which nothing reads.
    package void skipStatement() {
        // The `do` loops that still need their `while`.
        size_t numOpenLoops;
        while (token != Token.Kind.end) {
            // `auto`: a block is an end too.
            auto isEnd = token == Token.Kind.semicolon;
            if (token == Token.Kind.parenOpen
                    || token == Token.Kind.bracketOpen) {
                skipGroup;
                continue;
            } else if (token == Token.Kind.braceOpen) {
                skipBlock;
                isEnd = true;
            } else if (token == Token.Kind.braceClose)
                return fail;
            else {
                numOpenLoops += token == Keyword.do_;
                advance;
            }
            if (!isEnd)
                continue;
            if (numOpenLoops == 0 || token != Keyword.while_)
                break;
            --numOpenLoops;
        }
    }

    // A declaration that is not one of variables in the frame.
    private void declarationIn(in Place place) {
        import snakebite.frontends.syntax.declarations: declaration;

        const node = openFor(place);
        declaration(this);
        closeFor(node);
    }

    private void functionIn(in Place place) {
        import snakebite.frontends.syntax.declarations: memberFunction;

        const node = openFor(place);
        memberFunction(this);
        closeFor(node);
    }

    // A declaration that starts with an attribute of the source.
    private void declarationWithAttributes(in Place place) {
        import snakebite.frontends.syntax.attributes:
            passUserAttribute, readPassedAttributes;
        import snakebite.frontends.syntax.functions: isKnownAttribute;

        const node = openFor(place);
        const numPassed = numPassedAttributes;
        FunctionAttributes own;
        while (token == Token.Kind.at_) {
            if (isKnownAttribute(peek))
                missingAtToken("an attribute");
            advance;
            passUserAttribute(this, own);
        }
        // In a function, only a type can use its own name in its attributes.
        const isType = startsLocalType;
        if (!isType)
            readPassedAttributes(this, numPassed);
        {
            const outer = outerAttributes.setUntilEnd(own);
            if (token != Keyword.mixin_ && startsVariables)
                variables;
            else
                declarationAfterAttribute;
        }
        if (isType)
            readPassedAttributes(this, numPassed);
        closeFor(node);
    }

    private bool startsLocalType() {
        import snakebite.frontends.syntax.declarations: startsEnumType;

        const keyword = token == Keyword.static_ ? peek : token;
        return keyword == Keyword.struct_ || keyword == Keyword.union_
            || (token == Keyword.enum_ && peek.isName && startsEnumType(this));
    }

    private void declarationAfterAttribute() {
        import snakebite.frontends.syntax.declarations: declaration;

        with (Keyword) switch (token.keyword) {
            case enum_, struct_, union_, __gshared_:
                return declaration(this);
            case static_:
                const next = peek;
                const isDeclaration = next.isName || startsType(next)
                    || next == struct_ || next == union_;
                if (isDeclaration)
                    return declaration(this);
                break;
            // dmd: "basic type expected".
            case alias_, template_, if_, while_, for_, foreach_, import_,
                    pragma_, assert_, return_:
                return fail;
            default:
        }
        if (token == Token.Kind.braceOpen)
            return fail;
        missing("this statement with an attribute");
    }

    // A statement that starts with `mixin(`.
    private void mixinIn(in Place place) {
        const node = openFor(place);
        if (readsMixedText(this))
            return closeFor(node);
        if (!node.isNone)
            takeBack(node);
        return startsVariable
            ? variablesIn(place)
            : expressionStatement(place);
    }

    private void variablesIn(in Place place) {
        const node = openFor(place);
        variables;
        closeFor(node);
    }

    // Opens one node around a statement that can add more than one, or none
    // between other statements.
    private NodeIndex openFor(in Place place) {
        return place == Place.inStatement
            ? open(Node.Kind.compound)
            : NodeIndex.init;
    }

    private void closeFor(in NodeIndex compound) {
        if (!compound.isNone)
            _nodes.close(compound);
    }

    // Whether the declaration at the position, which is no function, is one of
    // variables.
    package bool startsVariables() {
        with (Keyword)
            if (token == auto_ || token == const_ || token == immutable_
                    || token == inout_ || token == shared_)
                return true;
        const isBasic = startsType(token) && token != Keyword.typeof_;
        return isBasic || startsVariable;
    }

    // Whether the name, the `typeof` or the `mixin` at the position is the
    // start of a type, and the name of a variable follows that type. With
    // `needsValue`, the declaration must have an initializer.
    private bool startsVariable(in bool needsValue = false) {
        import snakebite.frontends.syntax.functions: startsFunctionType;

        // `auto`: the loop moves it.
        auto lexer = lexerAfterToken;
        const isTypeof = (token == Keyword.typeof_ || token == Keyword.mixin_)
            && lexer.next == Token.Kind.parenOpen && lexer.skipGroup;
        const isName = token.isName
            || (token == Token.Kind.dot && lexer.next.isName);
        if (!isName && !isTypeof)
            return false;
        // `auto`: as `lexer`.
        auto next = lexer.next;
        while (true) {
            with (Token.Kind) switch (next.kind) {
                case dot:
                    if (!lexer.next.isName)
                        return false;
                    break;
                case bang:
                    // `!(a, b)`, or one token, but not `!is`.
                    const argument = lexer.next;
                    if (argument == Keyword.is_ || argument == Keyword.in_
                            || (argument == parenOpen && !lexer.skipGroup))
                        return false;
                    break;
                case bracketOpen:
                    if (!lexer.skipGroup)
                        return false;
                    break;
                case star:
                    break;
                default:
                    return startsFunctionType(next) || (next.isName
                        && (!needsValue || lexer.next == assign));
            }
            next = lexer.next;
        }
    }

    private void compoundStatement(in Scoping scoping) {
        const compound = open(Node.Kind.compound);
        advance;
        statementsUntilClose(scoping);
        _nodes.close(compound);
    }

    // `int a, b = 2;`, or a function.
    package void variables() {
        import snakebite.frontends.syntax.declarations: memberFunction;

        const start = token;
        const first = _nodes.next;
        if (variableDeclaration(IsLast.no) == Declared.variables)
            return expect(Token.Kind.semicolon);
        takeBack(first);
        backTo(start);
        memberFunction(this);
    }

    // What the text of a declaration of variables turns out to declare.
    private enum Declared {
        variables,
        // The position is somewhere in its text.
        function_,
    }

    // Whether nothing can follow the first variable of a declaration.
    private alias IsLast = Flag!"IsLast";

    // As `variables`, with no `;`.
    private Declared variableDeclaration(in IsLast isFirstLast) {
        const start = token.start;
        // How the type of the variables is known: from the text, or from the
        // values, which then get the qualifier.
        const isAuto = accept(Keyword.auto_);
        if (isAuto && token == Keyword.auto_) {
            fail;
            return Declared.variables;
        }
        if (isAuto && token.isName && peek == Token.Kind.parenOpen)
            return Declared.function_;
        if (isAuto && (!token.isName || peek != Token.Kind.assign))
            missing("this form of a variable with `auto`");
        stopAtTwoQualifiers(this);
        const isQualified = !isAuto && isQualifiedName(Token.Kind.assign);
        if (!isAuto && isQualifiedName(Token.Kind.parenOpen))
            return Declared.function_;
        const hasNoType = isAuto || isQualified;
        const hasAttributes = !outerAttributes.lastUserAttribute.isNone;
        // `auto`: it goes after the qualifier.
        auto qualifier = token;
        if (isQualified)
            advance;
        do {
            const variable = _nodes.add(Node.ofKind(Node.Kind.variable), start);
            _syntax.setAttributes(variable, outerAttributes.lastUserAttribute);
            if (isAuto)
                absent;
            else if (isQualified) {
                const type = open(Node.ofQualified(qualifierOf(qualifier)));
                absent;
                _nodes.close(type);
            } else if (token.start == start)
                wholeType;
            else
                typeAt(start);
            const needsValue = hasNoType || isFirstLast;
            const declared = variableAfterType(variable, needsValue);
            if (declared == Declared.function_)
                return declared;
            // dmd: such names are not visible.
            if (hasNoType && hasAttributes && token == Token.Kind.comma)
                missing("two variables with an attribute and with no type");
        } while (!isFirstLast && accept(Token.Kind.comma));
        return Declared.variables;
    }

    // Whether the text is as `const x =`, when `next` is the token after the
    // name.
    private bool isQualifiedName(in Token.Kind next) {
        if (qualifierOf(token) == Qualifiers.none)
            return false;
        // `auto`: `next` moves it.
        auto lexer = lexerAfterToken;
        return lexer.next.isName && lexer.next == next;
    }

    // The name and the value of the variable whose open node is `variable`. A
    // `(` after the name says that it is a function.
    private Declared variableAfterType(
        in NodeIndex variable,
        in bool needsValue,
    ) {
        import snakebite.frontends.syntax.templates: declaredSlot;

        const isNamed = token != Token.Kind.colon;
        const number = isNamed ? identifier : IdentifierNumber.init;
        if (token == Token.Kind.colon)
            missing(bitField);
        if (token == Token.Kind.parenOpen)
            return Declared.function_;
        // The initializer does not see the variable.
        const isUninitialized = variableInitializer(needsValue);
        // An error in the text can leave the variable with no name.
        if (isInvalid)
            return Declared.variables;
        const slot = declaredSlot(this, number, TemplateName.Kind.variable);
        if (isInvalid)
            return Declared.variables;
        if (isInTemplate)
            _syntax.setCanHideRepeat(templatePosition.template_);
        // `auto`: it gets what the text says.
        auto node = _syntax.node(variable);
        node.memberSlot = slot;
        if (isUninitialized)
            node.becomeUninitialized;
        _syntax.setNode(variable, node);
        _nodes.close(variable);
        return Declared.variables;
    }

    // The `= value` after the name of a variable, if any, which has to be there
    // when `needsValue`. Returns whether it is `= void`.
    package bool variableInitializer(in bool needsValue) {
        const hasInitializer = accept(Token.Kind.assign);
        // `void*.init` is a value.
        const isUninitialized = hasInitializer && token == Keyword.void_
            && (peek == Token.Kind.semicolon || peek == Token.Kind.comma);
        if (isUninitialized)
            advance;
        if (needsValue && (!hasInitializer || isUninitialized))
            fail;
        else if (!hasInitializer || isUninitialized)
            absent;
        else if (startsStructInitializer)
            fullExpression!structInitializer;
        else
            fullExpression!assignment;
        return isUninitialized;
    }

    // Whether the text is as `{ a: b }`, which gives a struct its fields.
    // Another block is a function literal: D looks for a token that only a
    // statement has.
    private bool startsStructInitializer() {
        if (token != Token.Kind.braceOpen)
            return false;
        // `auto`: `next` moves it.
        auto lexer = lexerAfterToken;
        uint numBraces = 1;
        uint numParentheses;
        while (numBraces != 0) {
            const each = lexer.next;
            const isScope = each == Keyword.scope_ && numParentheses == 0;
            if (numBraces == 1 && (isScope || isOfStatement(each)))
                return false;
            if (each == Token.Kind.end)
                return true;
            if (each == Token.Kind.braceOpen)
                ++numBraces;
            else if (each == Token.Kind.braceClose)
                --numBraces;
            else if (each == Token.Kind.parenOpen)
                ++numParentheses;
            else if (each == Token.Kind.parenClose && numParentheses != 0)
                --numParentheses;
        }
        return true;
    }

    private static bool isOfStatement(in Token token)
        @safe @nogc nothrow pure
    {
        if (!token.isKeyword)
            return token == Token.Kind.semicolon;
        // The other keywords are not a set that this function decides on.
        with (Keyword) switch (token.keyword) {
            case asm_, class_, debug_, enum_, if_, interface_, pragma_,
                    struct_, switch_, synchronized_, try_, union_, version_,
                    while_, with_:
                return true;
            default:
                return false;
        }
    }

    private void structInitializer() {
        const literal = open(Node.Kind.call);
        absent;
        arguments(Token.Kind.braceClose);
        close(literal);
    }

    package void absent() {
        open(Node.Kind.absent);
    }

    private void ifStatement() {
        const start = token.start;
        advance;
        expect(Token.Kind.parenOpen);
        // `if (T a = b) c else d` is as `{ T a = b; if (a) c else d }`, but `d`
        // cannot use `a`.
        const hasVariable = startsVariableOfCondition;
        const outer = _templates.enterBlock;
        const block =
            hasVariable ? open(Node.Kind.compound) : NodeIndex.init;
        const variable =
            hasVariable ? variableOfCondition : IdentifierNumber.init;
        const if_ = _nodes.add(Node.ofKind(Node.Kind.if_), start);
        if (hasVariable)
            addName(this, variable, start);
        else
            fullExpression!expression;
        expect(Token.Kind.parenClose);
        const hasElse = branches((in isElse) {
            scopedStatement;
            if (!isElse)
                _templates.leaveBlock(outer, token.start);
        });
        if (!hasElse)
            absent;
        _nodes.close(if_);
        if (hasVariable)
            _nodes.close(block);
    }

    // Whether a condition starts with the declaration of a variable.
    private bool startsVariableOfCondition() {
        if (startsType(token)) {
            // `int(a)` and `int.max` are expressions.
            const next = peek;
            return next != Token.Kind.parenOpen && next != Token.Kind.dot
                || qualifierOf(token) != Qualifiers.none;
        }
        return startsVariable(/*needsValue*/ true) || token == Keyword.auto_
            || token == Keyword.scope_;
    }

    // The variable of the condition of an `if`, with no `;`. Returns its name.
    private IdentifierNumber variableOfCondition() {
        import snakebite.frontends.syntax.representation: VariableParts;

        if (token == Keyword.scope_)
            missing("a `scope` variable in a condition");
        const conditionalLevel = _conditionalLevel.setUntilEnd(0);
        const first = nextNode;
        // dmd: "`=` expected".
        if (variableDeclaration(IsLast.yes) == Declared.function_)
            fail;
        if (isInvalid)
            return IdentifierNumber.init;
        const value = _syntax.parts!VariableParts(first).initializer;
        const item = _syntax.node(value);
        // D refuses `=` as a condition, also as the value of the variable.
        if (item.kind == Node.Kind.assign && item.operator == Operator.none)
            missing("an assignment to a variable of a condition");
        return identifierOf(_syntax.node(first).memberSlot);
    }

    // `version (a) b else c` or `debug b else c`. The names that a branch
    // declares are also visible after it.
    private void versionStatement(in Place place) {
        import snakebite.frontends.syntax.declarations: versionCondition;

        const isDebug = token == Keyword.debug_;
        const node = openFor(place);
        advance;
        const isTaken = versionCondition(this, isDebug);
        branches((in isElse) { branchOfVersion(isTaken != isElse); });
        closeFor(node);
    }

    private void branchOfVersion(in bool isTaken) {
        if (isTaken)
            return statementsOfBranch;
        // Only the syntax counts, and no name of it is visible.
        const first = nextNode;
        const outer = _templates.enterBlock;
        const outerDiscarded = isDiscarded.setUntilEnd(true);
        statementsOfBranch;
        _templates.leaveBlock(outer, token.start);
        if (isInvalid)
            return;
        // The file of a library has no error.
        if (!isImported)
            foreach (index; first.value .. nextNode.value) {
                const place = NodeIndex(index);
                const node = _syntax.node(place);
                if (node.kind == Node.Kind.missing && !node.isSyntaxKnown)
                    missingAt(place);
            }
        takeBack(first);
    }

    private void condition() {
        expect(Token.Kind.parenOpen);
        const hasVariable = startsType(token)
            || startsVariable(/*needsValue*/ true) || token == Keyword.auto_
            || token == Keyword.scope_;
        if (hasVariable)
            missing("a variable in a condition");
        fullExpression!expression;
        expect(Token.Kind.parenClose);
    }

    private void whileStatement() {
        const while_ = open(Node.Kind.while_);
        advance;
        condition;
        scopedStatement;
        _nodes.close(while_);
    }

    private void withStatement() {
        import snakebite.frontends.syntax.numbers: MemberSlot;
        import snakebite.frontends.syntax.representation: SlotUse;

        const numSlots = templatePosition.numSlots;
        if (numSlots == SlotUse.numSlots)
            missing("a `with` after so many declarations");
        const with_ = open(Node.Kind.with_);
        // `auto`: it gets the slot.
        auto node = _syntax.node(with_);
        node.memberSlot = MemberSlot(numSlots);
        _syntax.setNode(with_, node);
        advance;
        expect(Token.Kind.parenOpen);
        fullExpression!(expression, /*canBeType*/ true);
        expect(Token.Kind.parenClose);
        scopedStatement;
        _nodes.close(with_);
    }

    // `scope(exit) a;`
    private void scopeGuardStatement(in Place place) {
        const outer = openFor(place);
        const start = token.start;
        advance;
        expect(Token.Kind.parenOpen);
        const guard = guardNamed(_syntax.textOf(token));
        if (guard.isNull)
            return fail;
        advance;
        expect(Token.Kind.parenClose);
        const node = _nodes.add(Node.ofGuard(guard.get), start);
        scopedStatement;
        _nodes.close(node);
        closeFor(outer);
    }

    private static Nullable!ScopeGuard guardNamed(in char[] name)
        @safe @nogc nothrow pure
    {
        import std.conv: text;
        import std.traits: EnumMembers;

        enum nameOf(ScopeGuard guard) = guard.text;
        static foreach (guard; EnumMembers!ScopeGuard)
            if (name == nameOf!guard)
                return Nullable!ScopeGuard(guard);
        return Nullable!ScopeGuard.init;
    }

    private void tryStatement() {
        const try_ = open(Node.Kind.tryFinally);
        advance;
        scopedStatement;
        if (token == Keyword.catch_) {
            addMissing("`catch`", token.start, IsSyntaxKnown.no);
            skipHandlers;
        } else if (accept(Keyword.finally_))
            scopedStatement;
        else
            return fail;
        _nodes.close(try_);
    }

    // Goes over the `catch` and the `finally` parts of a `try`, which nothing
    // reads.
    private void skipHandlers() {
        while (token == Keyword.catch_ || token == Keyword.finally_) {
            advance;
            if (token == Token.Kind.parenOpen)
                skipGroup;
            if (token != Token.Kind.braceOpen)
                missingAtToken("a `catch` with no `{`");
            skipBlock;
        }
    }

    private void doStatement() {
        const do_ = open(Node.Kind.do_);
        advance;
        {
            // The `while` ends the body, so no `else` in it is of an `if`
            // around the loop.
            const isElseAwaited = _isElseAwaited.setUntilEnd(false);
            scopedStatement;
        }
        if (!accept(Keyword.while_))
            fail;
        condition;
        expect(Token.Kind.semicolon);
        _nodes.close(do_);
    }

    private void forStatement() {
        const for_ = open(Node.Kind.for_);
        const outer = _templates.enterBlock;
        advance;
        expect(Token.Kind.parenOpen);
        initializer;
        if (token == Token.Kind.semicolon)
            absent;
        else
            fullExpression!expression;
        expect(Token.Kind.semicolon);
        if (token == Token.Kind.parenClose)
            absent;
        else
            fullExpression!expression;
        expect(Token.Kind.parenClose);
        scopedStatement;
        _templates.leaveBlock(outer, token.start);
        _nodes.close(for_);
    }

    // `assert(condition, message);`
    private void assertStatement() {
        const assert_ = open(Node.Kind.assert_);
        advance;
        expect(Token.Kind.parenOpen);
        fullExpression!assignment;
        if (accept(Token.Kind.comma) && token != Token.Kind.parenClose)
            fullExpression!assignment;
        else
            absent;
        accept(Token.Kind.comma);
        expect(Token.Kind.parenClose);
        if (token != Token.Kind.semicolon && !isInvalid)
            missing("an `assert` in an expression");
        expect(Token.Kind.semicolon);
        _nodes.close(assert_);
    }

    // The first statement of a `for`. The loop can use what it declares, also
    // when it is a block.
    private void initializer() {
        if (token == Token.Kind.semicolon) {
            absent;
            return advance;
        }
        const outer = _isElseAwaited.setUntilEnd(false);
        if (token == Token.Kind.braceOpen)
            compoundStatement(Scoping.afterBlock);
        else
            nested!statement(Place.inStatement);
    }

    private void returnStatement() {
        const return_ = open(Node.Kind.return_);
        advance;
        if (token == Token.Kind.semicolon)
            absent;
        else
            fullExpression!expression;
        expect(Token.Kind.semicolon);
        _nodes.close(return_);
    }

    private void throwStatement() {
        const throw_ = open(Node.Kind.throw_);
        advance;
        fullExpression!expression;
        expect(Token.Kind.semicolon);
        _nodes.close(throw_);
    }

    private void jumpStatement(in Node.Kind kind) {
        const position = token.start;
        advance;
        if (token.isName || token == Token.Kind.foreignIdentifier) {
            const isBreak = kind == Node.Kind.break_;
            jumpToLabel(
                isBreak ? Node.Kind.breakTo : Node.Kind.continueTo,
                position,
            );
        } else
            _nodes.add(Node.ofKind(kind), position);
        expect(Token.Kind.semicolon);
    }

    private void jumpToLabel(in Node.Kind kind, in uint position) {
        const name = _syntax.nameOf(identifier);
        _nodes.add(Node.ofJump(kind, name), position);
    }

    private void gotoStatement() {
        const position = token.start;
        advance;
        if (token == Keyword.default_) {
            _nodes.add(Node.ofKind(Node.Kind.gotoDefault), position);
            advance;
        } else if (accept(Keyword.case_)) {
            const jump =
                _nodes.add(Node.ofKind(Node.Kind.gotoCase), position);
            if (token == Token.Kind.semicolon)
                absent;
            else
                fullExpression!expression;
            _nodes.close(jump);
        } else
            jumpToLabel(Node.Kind.goto_, position);
        expect(Token.Kind.semicolon);
    }

    // `name: statement`, at the `:`. The name was read as the statement whose
    // node is `expression`: the node of the label takes its place.
    private void labelStatement(
        in NodeIndex expression,
        in IdentifierNumber name,
        in uint position,
        in Place place,
    ) {
        _nodes.takeBack(expression);
        const label = _nodes.add(Node.ofKind(Node.Kind.label), position);
        _nodes.add(Node.ofPlainName(_syntax.nameOf(name)), position);
        expect(Token.Kind.colon);
        if (token == Token.Kind.semicolon) {
            // Also where a `;` alone is no statement.
            const empty = open(Node.Kind.compound);
            advance;
            _nodes.close(empty);
        } else if (token != Token.Kind.braceClose)
            nested!statement(place);
        _nodes.close(label);
    }

    // A `switch`, at that keyword.
    private void switchStatement(in Node.Kind kind) {
        const switch_ = open(kind);
        advance;
        condition;
        scopedStatement;
        _nodes.close(switch_);
    }

    // `case a, b:` or `case a: .. case b:`, and the statements after it.
    private void caseStatement(in Place place) {
        const case_ = open(Node.Kind.case_);
        size_t numValues;
        advance;
        do {
            fullExpression!assignment;
            ++numValues;
        } while (accept(Token.Kind.comma) && token != Token.Kind.colon);
        expect(Token.Kind.colon);
        if (accept(Token.Kind.range)) {
            if (numValues != 1 || !accept(Keyword.case_))
                return fail;
            fullExpression!assignment;
            expect(Token.Kind.colon);
            // `auto`: it keeps the rest of the node.
            auto range = _syntax.node(case_);
            range.kind = Node.Kind.caseRange;
            _syntax.setNode(case_, range);
        }
        statementsOfCase(place, EndsAtBreak.yes);
        _nodes.close(case_);
    }

    private void defaultStatement(in Place place) {
        const default_ = open(Node.Kind.default_);
        advance;
        expect(Token.Kind.colon);
        statementsOfCase(place, EndsAtBreak.no);
        _nodes.close(default_);
    }

    // The statements after `case a:` or `default:`, as one block. D takes the
    // ones after a `break` as statements of the `switch`, but only for `case`.
    private void statementsOfCase(in Place place, in EndsAtBreak endsAtBreak) {
        const outer = _templates.enterBlock;
        const conditionalLevel = _conditionalLevel.setUntilEnd(0);
        const block = open(Node.Kind.compound);
        const numImports = _syntax.functionImports.length;
        if (place == Place.inStatement)
            nested!statement(Place.inStatement);
        else
            while (token != Keyword.case_ && token != Keyword.default_
                    && token != Token.Kind.braceClose
                    && token != Token.Kind.end) {
                const isBreak = token == Keyword.break_;
                nested!statement(Place.afterCase);
                if (isBreak && endsAtBreak)
                    break;
            }
        _nodes.close(block);
        _syntax.endBlockOfImports(numImports, token.start);
        _templates.leaveBlock(outer, token.start);
    }

    // The body of a `foreach`, whose variables are in the block at the
    // position.
    package void bodyOfLoop() {
        scopedStatement;
    }

    package auto enterBlock() @nogc {
        return _templates.enterBlock;
    }

    package void leaveBlock(in TemplateScope.Position outer) {
        _templates.leaveBlock(outer, token.start);
    }

    private void expressionStatement(in Place place) {
        const statement = open(Node.Kind.expression);
        const isName = token.isName;
        const name = token;
        const first = _nodes.next;
        fullExpression!expression;
        const isLoneName = isName && _nodes.next.value == first.value + 1;
        if (isLoneName && token == Token.Kind.colon)
            return labelStatement(
                statement,
                name.identifier,
                name.start,
                place,
            );
        expect(Token.Kind.semicolon);
        _nodes.close(statement);
    }

    // Expressions, from the weakest operator to the strongest. Each function
    // adds the nodes of one expression.

    // Reads an expression or a type with `read`. The nodes of one that is a
    // part of no other one get their places at its end.
    private void fullExpression(alias read, bool canBeType = false)() {
        const possible =
            canBeType ? PossibleType(_nodes.next) : PossibleType.init;
        const outer = _possibleType.setUntilEnd(possible);
        const isTypeof = canBeType && token == Keyword.typeof_;
        if (_isInExpression) {
            const first = _nodes.next;
            nested!read;
            if (isTypeof && !isInvalid)
                _nodes.noteType(first);
            return;
        }
        const isInOther = _isInExpression.setUntilEnd(true);
        _nodes.startExpression;
        const first = _nodes.next;
        read;
        if (isTypeof && !isInvalid)
            _nodes.noteType(first);
        if (!isInvalid)
            _nodes.endExpression;
    }

    package void wholeExpression() {
        fullExpression!expression;
    }

    // Reads an expression with no comma.
    package void wholeAssignment() {
        fullExpression!assignment;
    }

    // As `wholeAssignment`, for a part that a `=` can come after.
    package void wholeConditional() {
        fullExpression!conditional;
    }

    // Reads a type or an expression with no comma, such as the argument of a
    // template: only the meaning of a name says which one it is.
    package void typeOrAssignment() {
        fullExpression!(assignment, /*canBeType*/ true);
    }

    // Reads what is after the `@` of an attribute of the source that has no
    // parentheses there.
    package void wholeAttribute() {
        fullExpression!(attribute, /*canBeType*/ true);
    }

    private void attribute() {
        import snakebite.frontends.syntax.types: canBeSingleArgument;

        if (!canBeSingleArgument(token))
            return fail;
        const first = _nodes.next;
        const canHaveArguments = token.isName;
        singleArgument;
        if (!canHaveArguments || isInvalid)
            return;
        if (token == Token.Kind.bang)
            instanceSuffix(this, first);
        if (token == Token.Kind.parenOpen)
            callSuffix(first);
    }

    // As `typeOrAssignment`, for a part that a `=` can come after.
    package void typeOrConditional() {
        fullExpression!(conditional, /*canBeType*/ true);
    }

    package void wholeType() {
        fullExpression!(type!(IsNew.no));
    }

    // The type after `new`.
    package void typeOfNew() {
        fullExpression!(type!(IsNew.yes));
    }

    private void type(IsNew isNew)() {
        import snakebite.frontends.syntax.types: type;

        type(this, isNew);
    }

    // Returns whether the expression is a comma that is not in parentheses.
    private bool expression() {
        const first = _nodes.next;
        assignment;
        if (token != Token.Kind.comma)
            return false;
        while (token == Token.Kind.comma) {
            const comma = _nodes.startLate(first, Node.ofKind(Node.Kind.comma));
            advance;
            assignment;
            _nodes.endLate(comma);
        }
        return true;
    }

    private void assignment() {
        const first = _nodes.next;
        const isBareConditional = conditional;
        const operator = assignmentOf(token.kind);
        if (operator.isNull) {
            with (Token.Kind) switch (token.kind) {
                case powerAssign: missing("the operator `^^=`");
                default: return;
            }
        }
        // `a ? b : c = d` needs parentheses.
        if (isBareConditional)
            return fail;
        failIfType(first);
        const assign = _nodes.startLate(
            first,
            Node.ofKind(Node.Kind.assign, operator.get),
        );
        advance;
        nested!assignment;
        _nodes.endLate(assign);
    }

    // Returns whether the expression is a `?:` that is not in parentheses.
    private bool conditional() {
        const first = _nodes.next;
        logicalOr;
        if (token != Token.Kind.question)
            return false;
        failIfType(first);
        const conditional =
            _nodes.startLate(first, Node.ofKind(Node.Kind.conditional));
        advance;
        nested!expression;
        expect(Token.Kind.colon);
        nested!(this.conditional);
        _nodes.endLate(conditional);
        return true;
    }

    private void logicalOr() {
        logical!logicalAnd(Token.Kind.orOr, Node.Kind.orOr);
    }

    private void logicalAnd() {
        logical!bitwise(Token.Kind.andAnd, Node.Kind.andAnd);
    }

    private void bitwise() {
        binary(Level.bitOr);
    }

    private void logical(alias readOperand)(
        in Token.Kind operator,
        in Node.Kind kind,
    ) {
        const first = _nodes.next;
        readOperand;
        while (token == operator) {
            failIfType(first);
            const parent = _nodes.startLate(first, Node.ofKind(kind));
            advance;
            readOperand;
            _nodes.endLate(parent);
        }
    }

    // Reads an expression whose operators of two operands are of the level
    // `weakest` or of a stronger one. Returns whether it is a comparison that
    // is not in parentheses.
    private bool binary(in Level weakest) {
        const first = _nodes.next;
        unary;
        // Whether all that was read is such a comparison.
        bool isComparison;
        while (true) {
            const operator = operatorAtToken;
            if (operator.isNull)
                break;
            const level = levelOf(operator.get);
            if (level < weakest)
                break;
            if (operator.get == Operator.multiply && isPointerSuffix) {
                notePointer(first);
                pointerSuffix(this, first);
                if (isInvalid)
                    break;
                if (token == Token.Kind.bracketOpen)
                    postfixes(first, /*isInParentheses*/ false);
                continue;
            }
            // `a < b < c` is not D.
            if (isComparison && level == Level.comparison) {
                fail;
                break;
            }
            failIfType(first);
            const parent = _nodes.startLate(
                first,
                Node.ofKind(Node.Kind.binary, operator.get),
            );
            if (operator.get == Operator.notIdentical)
                advance;
            advance;
            // An operator of the same level does not belong to the right
            // operand: `a - b - c` is `(a - b) - c`.
            const isRightComparison = binary(cast(Level) (level + 1));
            _nodes.endLate(parent);
            noteExpression(first);
            // `a & b < c` needs parentheses.
            if (level < Level.comparison && (isComparison || isRightComparison))
                fail;
            isComparison = level == Level.comparison;
        }
        if (token == Keyword.in_ || token == Token.Kind.bang)
            missing("`in` and its negation");
        return isComparison;
    }

    // The operator of two operands at the position, when there is one.
    private Nullable!Operator operatorAtToken() {
        import std.typecons: nullable;

        if (token == Keyword.is_)
            return Operator.identical.nullable;
        return token == Token.Kind.bang && peek == Keyword.is_
            ? Operator.notIdentical.nullable
            : operatorOf(token.kind);
    }

    // An operator cannot come after a type.
    private void failIfType(in NodeIndex first) {
        if (_possibleType._isType && first == _possibleType._first)
            failAtPointer(_possibleType._canBeProduct);
    }

    // The type before the position cannot be there. `canBeProduct` says
    // whether it can also be a product: see `PossibleType._canBeProduct`.
    private void failAtPointer(in bool canBeProduct) {
        if (canBeProduct)
            missing("a product with an array literal");
        fail;
    }

    // Whether the nodes from `first` on are a type that starts with a keyword
    // and has a `*` or a `[]`. For D a `(` after it is a syntax error.
    private bool isPointerOrArray(in NodeIndex first) const {
        if (_syntax.node(first).kind != Node.Kind.basicType)
            return false;
        const kind = _nodes.kindOfLate(first);
        return kind == Node.Kind.pointer || kind == Node.Kind.index
            || kind == Node.Kind.slice;
    }

    // The nodes from `first` on are an expression, not a type.
    private void noteExpression(in NodeIndex first) {
        if (first == _possibleType._first)
            _possibleType = PossibleType.init;
    }

    // The nodes from `first` on are a type, not an expression.
    private void noteType(in NodeIndex first) {
        if (first != _possibleType._first)
            return fail;
        _possibleType._isType = true;
    }

    // The nodes from `first` on are the type that the `*` at the position makes
    // a pointer of.
    private void notePointer(in NodeIndex first) {
        const canBeProduct = tokenAfterStars == Token.Kind.bracketOpen;
        if (first != _possibleType._first)
            return failAtPointer(canBeProduct);
        _possibleType._isType = true;
        _possibleType._canBeProduct =
            _possibleType._canBeProduct || canBeProduct;
    }

    // The token after the `*` at the position and each `*` that follows it.
    private Token tokenAfterStars() {
        // `auto`: the loop moves both.
        auto lexer = lexerAfterToken;
        auto next = lexer.next;
        while (next == Token.Kind.star)
            next = lexer.next;
        return next;
    }

    // Whether the `*` makes a pointer type of what is before it: then the
    // token after it, and after each `*` that follows it, starts no operand.
    private bool isPointerSuffix() {
        with (Token.Kind) switch (tokenAfterStars.kind) {
            case parenClose, comma, semicolon, bracketClose, assign, equal,
                notEqual, colon, andAnd, orOr:
                return true;
            // The text of a mixin ends there.
            case end:
                return true;
            // See `PossibleType._canBeProduct`.
            case bracketOpen:
                return true;
            default:
                return false;
        }
    }

    private void unary() {
        with (Token.Kind) switch (token.kind) {
            case minus:
                return prefix(Node.Kind.unary, Operator.negate);
            case plus:
                return prefix(Node.Kind.unary, Operator.plus);
            case tilde:
                return prefix(Node.Kind.unary, Operator.complement);
            case bang:
                return prefix(Node.Kind.not, Operator.none);
            case increment:
                return prefix(Node.Kind.prefixStep, Operator.add);
            case decrement:
                return prefix(Node.Kind.prefixStep, Operator.subtract);
            case ampersand:
                return prefix(Node.Kind.addressOf, Operator.none);
            case star:
                return prefix(Node.Kind.dereference, Operator.none);
            default:
        }
        if (token != Keyword.cast_)
            return postfix;

        const cast_ = open(Node.Kind.cast_);
        advance;
        expect(Token.Kind.parenOpen);
        if (hasOnlyQualifiers)
            onlyQualifiers;
        else
            wholeType;
        expect(Token.Kind.parenClose);
        nested!unary;
        _nodes.close(cast_);
        noteExpression(cast_);
    }

    // Whether nothing but qualifiers is before the next `)`, which is near.
    private bool hasOnlyQualifiers() {
        // `auto`: `next` moves it.
        auto lexer = lexerAfterToken;
        // Not `auto`, which is `const` here: it goes to the next token.
        Token each = token;
        while (qualifierOf(each) != Qualifiers.none)
            each = lexer.next;
        return each == Token.Kind.parenClose;
    }

    // The qualifiers up to the `)`, as a type with nothing in it.
    private void onlyQualifiers() {
        // `auto`: each token adds one.
        auto all = Qualifiers.none;
        const start = token.start;
        while (token != Token.Kind.parenClose) {
            const qualifier = qualifierOf(token);
            const isWrong = (all & qualifier) != 0
                || (all != Qualifiers.none
                    && (all | qualifier) & Qualifiers.immutable_);
            if (isWrong)
                return fail;
            all = cast(Qualifiers) (all | qualifier);
            advance;
        }
        if (all == Qualifiers.none)
            return absent;
        const qualified = add(Node.ofQualified(all), start);
        absent;
        _nodes.close(qualified);
    }

    private void prefix(in Node.Kind kind, in Operator operator) {
        const parent = open(kind, operator);
        advance;
        nested!unary;
        _nodes.close(parent);
        noteExpression(parent);
    }

    private void postfix() {
        const first = _nodes.next;
        const isInParentheses = token == Token.Kind.parenOpen;
        const isExpression = isInParentheses || startsNoType(token);
        primary;
        if (isExpression)
            noteExpression(first);
        postfixes(first, isInParentheses);
    }

    // What follows the expression or the type whose nodes start at `first`.
    // `isInParentheses` says whether it is in parentheses.
    package void postfixes(in NodeIndex first, bool isInParentheses) {
        import snakebite.frontends.syntax.functions:
            functionSuffix, startsFunctionType;

        while (true) {
            with (Token.Kind) switch (token.kind) {
                case increment:
                    postfixStep(first, Operator.add);
                    break;
                case decrement:
                    postfixStep(first, Operator.subtract);
                    break;
                case parenOpen:
                    if (!isInParentheses && isPointerOrArray(first))
                        return fail;
                    callSuffix(first);
                    break;
                case dot:
                    failIfType(first);
                    stopAfterSlicedIndex(first);
                    dotSuffix(this, first);
                    break;
                case bracketOpen:
                    if (first == _possibleType._first)
                        bracketSuffix(this, first, isInParentheses);
                    else
                        bracketSuffix!(Parser.wholeAssignment)(
                            this,
                            first,
                            isInParentheses,
                        );
                    break;
                case bang: {
                    // `a !is b` and `a !in b` are comparisons.
                    const next = peek;
                    if (next == Keyword.is_ || next == Keyword.in_)
                        return;
                    instanceSuffix(this, first);
                    break;
                }
                case power:
                    missing("the operator `^^`");
                default:
                    if (!startsFunctionType(token))
                        return;
                    // First, because it stops where a property of the type
                    // follows, which makes it an expression.
                    functionSuffix(this, first);
                    noteType(first);
                    break;
            }
            isInParentheses = false;
        }
    }

    // The `(...)` after the function whose nodes start at `first`.
    private void callSuffix(in NodeIndex first) {
        const call = _nodes.startLate(first, Node.ofKind(Node.Kind.call));
        arguments;
        _nodes.endLate(call);
        noteExpression(first);
    }

    // Stops at the `.` of `a[][b].c`, whose nodes start at `first`, in a text
    // that can be a type: dmd takes `a[][b]` for a type then, or for a part of
    // an expression, by rules that look at the text after it.
    private void stopAfterSlicedIndex(in NodeIndex first) {
        if (first == _possibleType._first && _nodes.isIndexOfSlice(first))
            missing("a property after a slice and an index");
    }

    private void postfixStep(in NodeIndex first, in Operator operator) {
        const step = _nodes.startLate(
            first,
            Node.ofKind(Node.Kind.postfixStep, operator),
        );
        advance;
        _nodes.endLate(step);
        noteExpression(first);
    }

    // The arguments of a call, or the values of `{ a, b }`, whose last token is
    // `end`.
    package void arguments(in Token.Kind end = Token.Kind.parenClose) {
        advance;
        while (token != end) {
            const isNamed = token.isName
                && !lexerAfterToken.isAtEndOfArgument
                && peek == Token.Kind.colon;
            const named =
                isNamed ? open(Node.Kind.namedArgument) : NodeIndex.init;
            if (isNamed) {
                plainName;
                advance;
            }
            nested!assignment;
            if (isNamed)
                close(named);
            if (token != end)
                expect(Token.Kind.comma);
            if (isInvalid)
                return;
        }
        advance;
    }

    // The argument of a template that is not in parentheses is one token: the
    // `*` in `S!int*` is not a part of it.
    package void singleArgument() {
        if (!basicTypeOf(token).isNull)
            return basicPart(this);
        const isLiteral = token == Token.Kind.integer
            || token == Token.Kind.floating || token == Token.Kind.character
            || token == Token.Kind.string_;
        const isOther = token == Token.Kind.foreignIdentifier
            || (token.isKeyword && token != Keyword.is_
                && token != Keyword.__traits_ && token != Keyword.typeof_
                && token != Keyword.ref_
                && qualifierOf(token) == Qualifiers.none);
        if (!token.isName && !isLiteral && !isOther)
            return fail;
        primary;
    }

    // The name or the `__traits()` at the start of a type.
    package void primaryOfType() {
        primary;
    }

    private void primary() {
        const position = token.start;
        final switch (token.kind) with (Token.Kind) {
            case integer:
                const literal = _syntax.addLiteral(token.value);
                _nodes.add(Node.ofInteger(token.type, literal), position);
                advance;
                return;

            case parenOpen:
                if (startsLiteral(this))
                    functionLiteral(this);
                else
                    parentheses;
                return;

            case identifier:
                if (token.isKeyword)
                    return keywordExpression;
                const number = token.identifier;
                advance;
                // `a => b`: only here is the next token known at no cost.
                if (token == Token.Kind.arrow) {
                    moveTo(position);
                    return functionLiteral(this);
                }
                addName(this, number, position);
                return;

            case floating:
                return floatingLiteral;

            case character:
                return characterLiteral;

            case string_:
                return stringLiteral;

            case dollar:
                if (!_isInBrackets)
                    return dollarOutsideBrackets;
                addLeaf(Node.Kind.dollar);
                return;

            case dot: {
                const scope_ = open(Node.Kind.moduleScope);
                advance;
                plainName;
                _nodes.close(scope_);
                return;
            }

            case bracketOpen:
                arrayLiteral;
                return;

            case braceOpen:
                functionLiteral(this);
                return;

            case foreignIdentifier, star, ampersand, at_:
                missingAtToken("an expression");

            // No expression starts with these. The operators that can come
            // before one are gone.
            case end, malformed, braceClose, parenClose, bracketClose,
                semicolon, comma, colon, range, ellipsis, question, arrow,
                assign, addAssign, subtractAssign, multiplyAssign,
                divideAssign, moduloAssign, bitAndAssign, bitOrAssign,
                bitXorAssign, shiftLeftAssign, shiftRightAssign,
                unsignedShiftRightAssign, concatenateAssign, powerAssign,
                plus, minus, slash, percent, power, pipe, caret, shiftLeft,
                shiftRight, unsignedShiftRight, tilde, bang, andAnd, orOr,
                increment, decrement, lessThan, lessOrEqual, greaterThan,
                greaterOrEqual, equal, notEqual:
                fail;
                return;
        }
    }

    private void characterLiteral() {
        import snakebite.frontends.syntax.textliterals: characterOf;

        const character = characterOf(_syntax.textOf(token));
        if (!isRead(character.finding))
            return;
        const literal = _syntax.addLiteral(character.value);
        _nodes.add(Node.ofInteger(character.type, literal), token.start);
        advance;
    }

    private void floatingLiteral() {
        import snakebite.frontends.syntax.reals: realOf;

        const value = realOf(_syntax.textOf(token), token.type);
        if (value.isNull)
            return fail;
        const literal = _syntax.addLiteral(value.get);
        _nodes.add(Node.ofFloating(token.type, literal), token.start);
        advance;
    }

    private void stringLiteral() {
        import snakebite.frontends.syntax.numbers: StringIndex;

        StringIndex index;
        const string_ = _syntax.addString(_syntax.textOf(token), index);
        if (!isRead(string_.finding))
            return;
        _nodes.add(Node.ofString(index), token.start);
        advance;
    }

    // The text of the string literal that is the token, in UTF-8, and whether
    // it is one.
    package auto stringAt() {
        import snakebite.frontends.syntax.numbers: StringIndex;

        static struct Read {
            package Finding finding;
            package const(char)[] text;
        }

        StringIndex index;
        const string_ = _syntax.addString(_syntax.textOf(token), index);
        return string_.finding == Finding.valid
            ? Read(string_.finding, _syntax.stringOf(Node.ofString(index)))
            : Read(string_.finding);
    }

    // Whether the literal at the position has a value.
    private bool isRead(in Finding finding) {
        final switch (finding) with (Finding) {
            case valid:
                return true;
            case invalid:
                fail;
                return false;
            case missing:
                this.missing("this form of a literal");
                return false;
        }
    }

    private void addLeaf(in Node.Kind kind) {
        _nodes.add(Node.ofKind(kind), token.start);
        advance;
    }

    // Adds a node for the name `identifier`, which the text does not have.
    package NodeIndex addPlainName(
        in IdentifierNumber identifier,
        in uint position,
    ) {
        return _nodes
            .add(Node.ofPlainName(_syntax.nameOf(identifier)), position);
    }

    // Adds the node of the name at the position, for which no scope is
    // searched; returns the name.
    package NameIndex plainName() {
        const position = token.start;
        const name = _syntax.nameOf(identifier);
        _nodes.add(Node.ofPlainName(name), position);
        return name;
    }

    private void dollarOutsideBrackets() {
        const template_ = templatePosition.template_;
        // The text of a literal is not read with the text around it, which can
        // have the brackets.
        const isInLiteral = !template_.isNone
            && _syntax.template_(template_).form == Template.Form.literal;
        if (isInLiteral)
            missing("`$` in a function literal");
        fail;
    }

    private void parentheses() {
        const position = token.start;
        // `(T*).init`.
        const first = _nodes.next;
        const possible = PossibleType(first, /*isInParentheses*/ true);
        const outer = _possibleType.setUntilEnd(possible);
        advance;
        const isTypeof = token == Keyword.typeof_;
        const isComma = nested!expression;
        expect(Token.Kind.parenClose);
        // `(T).name` is a property of a type.
        if (isTypeof && token == Token.Kind.dot && !isInvalid)
            _nodes.noteType(first);
        if (_possibleType._isType && token == Token.Kind.parenOpen)
            missing("a call of a type in parentheses");
        const isStep = token == Token.Kind.increment
            || token == Token.Kind.decrement;
        if (_possibleType._isType && isStep)
            missing("a `++` or a `--` after a type");
        if (_possibleType._isType && token != Token.Kind.dot)
            return failAtPointer(_possibleType._canBeProduct);
        if (isInvalid)
            return;
        if (isComma)
            _syntax.notImplementedAt(
                position,
                "a comma expression in parentheses",
            );
        _nodes.noteParentheses(first);
    }

    private void arrayLiteral() {
        const literal = open(Node.Kind.arrayLiteral);
        advance;
        while (token != Token.Kind.bracketClose) {
            nested!assignment;
            if (token == Token.Kind.colon)
                missing("an associative array literal");
            if (token != Token.Kind.bracketClose)
                expect(Token.Kind.comma);
            if (isInvalid)
                return;
        }
        advance;
        _nodes.close(literal);
    }

    // The name of a property comes after `int[a]` or a type like it, whose
    // nodes start at `first`. dmd takes `int[a].name` as a type when there is
    // nothing else in a text that can be a type or an expression, and no type
    // has this form.
    private void propertyAfterIndex(in NodeIndex first) {
        // `auto`: `next` moves it.
        auto lexer = lexerAfterToken;
        lexer.next;
        const end = lexer.next;
        const isEnd = _possibleType._isInParentheses
            ? end == Token.Kind.parenClose && lexer.next == Token.Kind.dot
            : end == Token.Kind.parenClose || end == Token.Kind.bracketClose
                || end == Token.Kind.comma || end == Token.Kind.semicolon;
        if (first == _possibleType._first && isEnd)
            return fail;
        noteExpression(first);
    }

    private void typeidExpression() {
        const typeid_ = open(Node.Kind.typeid_);
        advance;
        expect(Token.Kind.parenOpen);
        typeOrAssignment;
        expect(Token.Kind.parenClose);
        _nodes.close(typeid_);
    }

    private void newExpression() {
        const position = token.start;
        const new_ = open(Node.Kind.new_);
        advance;
        const hasPlace = accept(Token.Kind.parenOpen);
        if (hasPlace) {
            nested!assignment;
            expect(Token.Kind.parenClose);
        }
        if (token == Keyword.class_)
            missing("a class with no name");
        const type = _nodes.next;
        typeOfNew;
        if (token == Token.Kind.parenOpen) {
            const firstArgument = _nodes.next;
            arguments;
            // The rules have to see the parentheses of `new int[2]()`.
            if (_nodes.next == firstArgument && _nodes.isIndexedType(type))
                absent;
        }
        _nodes.close(new_);
        if (!hasPlace || isInvalid)
            return;
        takeBack(new_);
        addMissing("`new` in a given place", position, IsSyntaxKnown.yes);
    }

    private void keywordExpression() {
        with (Keyword) switch (token.keyword) {
            case true_, false_:
                addBoolean(token == Keyword.true_, token.start);
                advance;
                return;
            // No expression starts with these.
            case if_, else_, while_, do_, for_, return_, break_, continue_:
                fail;
                return;
            case null_:
                addLeaf(Node.Kind.null_);
                return;
            case this_:
                addThis(this);
                return;
            case super_:
                superExpression(this);
                return;
            case ref_:
                if (!startsLiteral(this))
                    missingAtToken("an expression");
                functionLiteral(this);
                return;
            case is_:
                isExpression(this);
                return;
            case __traits_:
                traitsExpression(this);
                return;
            case __FILE___:
                return addLeaf(Node.Kind.fileName);
            case __LINE___:
                return addLeaf(Node.Kind.lineNumber);
            case __FILE_FULL_PATH___, __FUNCTION___, __MODULE___,
                    __PRETTY_FUNCTION___: {
                import std.conv: text;

                // A template default can contain a keyword whose meaning
                // DMD asks for only when it instantiates the template.
                const construct = text("`", _syntax.textOf(token), "`");
                addMissing(construct, token.start, IsSyntaxKnown.yes);
                advance;
                return;
            }
            case typeid_:
                return typeidExpression;
            case new_:
                return newExpression;
            case mixin_:
                // Such a text can only be a type where this text can be one.
                mixedPart(
                    this,
                    /*canBeType*/ _nodes.next == _possibleType._first,
                );
                return;
            default:
                if (!startsType(token))
                    missingAtToken("an expression");
                const isQualified = qualifierOf(token) != Qualifiers.none;
                const isBare = hasBareQualifier(this);
                const isTrait = isQualified && isQualifiedTrait;
                const isBasic = !basicTypeOf(token).isNull;
                const first = _nodes.next;
                basicPart(this);
                // D reads `int * a` as a type and a name.
                const endsWithIndex = isBasic && basicSuffixes(this, first);
                if (endsWithIndex && token == Token.Kind.dot)
                    propertyAfterIndex(first);
                // `const T(a)`: `T` can also be a function.
                if (isBare && token == Token.Kind.parenOpen)
                    missing("a call after a qualifier with no parentheses");
                // `const(T).init` or `const(T)(a)`.
                const isPart = token == Token.Kind.dot
                    || token == Token.Kind.parenOpen;
                if (isQualified && !isPart) {
                    // D takes a trait there for a function that it calls.
                    if (isTrait)
                        return fail;
                    noteType(first);
                }
                return;
        }
    }

    // Whether the type that starts with the token is a `__traits` with only
    // qualifiers before it.
    private bool isQualifiedTrait() {
        // `auto`: the loop moves it.
        auto lexer = lexerAfterToken;
        // Not `auto`, which is `const` here: as `lexer`.
        Token next = token;
        while (qualifierOf(next) != Qualifiers.none
                || next == Token.Kind.parenOpen)
            next = lexer.next;
        return next == Keyword.__traits_;
    }
}


// A text that can be a type or an expression, while the parser reads it. The
// default one can only be an expression.
private struct PossibleType {
    // The first node of the text.
    private NodeIndex _first;
    private bool _isInParentheses;
    // Whether what was read has a qualifier or a `*` of a type.
    private bool _isType;
    // Whether D reads it as a product when it is a part of an expression: `a *
    // [b]` is the type "array of pointers", or a product with an array literal.
    private bool _canBeProduct;
}


// Whether `token` starts an expression that cannot be the start of a type.
private bool startsNoType(in Token token) @safe @nogc nothrow pure {
    with (Token.Kind) switch (token.kind) {
        case integer, floating, character, string_, dollar, bracketOpen,
                braceOpen:
            return true;
        case identifier:
            return token == Keyword.is_ || token == Keyword.null_
                || token == Keyword.true_ || token == Keyword.false_
                || token == Keyword.new_ || token == Keyword.super_
                || token == Keyword.typeid_;
        default:
            return false;
    }
}


// The operator of the assignment `kind`, when it is one.
private imported!"std.typecons".Nullable!Operator assignmentOf(
    in Token.Kind kind,
) @safe @nogc nothrow pure {
    import std.typecons: nullable, Nullable;

    with (Token.Kind) switch (kind) {
        case assign: return Operator.none.nullable;
        case addAssign: return Operator.add.nullable;
        case subtractAssign: return Operator.subtract.nullable;
        case multiplyAssign: return Operator.multiply.nullable;
        case divideAssign: return Operator.divide.nullable;
        case moduloAssign: return Operator.modulo.nullable;
        case bitAndAssign: return Operator.bitAnd.nullable;
        case bitOrAssign: return Operator.bitOr.nullable;
        case bitXorAssign: return Operator.bitXor.nullable;
        case shiftLeftAssign: return Operator.shiftLeft.nullable;
        case shiftRightAssign: return Operator.shiftRight.nullable;
        case unsignedShiftRightAssign:
            return Operator.unsignedShiftRight.nullable;
        case concatenateAssign: return Operator.concatenate.nullable;
        default: return Nullable!Operator.init;
    }
}


// The operator of two operands that `kind` is, when it is one.
private imported!"std.typecons".Nullable!Operator operatorOf(
    in Token.Kind kind,
) @safe @nogc nothrow pure {
    import std.typecons: nullable, Nullable;

    with (Token.Kind) switch (kind) {
        case plus: return Operator.add.nullable;
        case minus: return Operator.subtract.nullable;
        case star: return Operator.multiply.nullable;
        case slash: return Operator.divide.nullable;
        case percent: return Operator.modulo.nullable;
        case ampersand: return Operator.bitAnd.nullable;
        case pipe: return Operator.bitOr.nullable;
        case caret: return Operator.bitXor.nullable;
        case shiftLeft: return Operator.shiftLeft.nullable;
        case shiftRight: return Operator.shiftRight.nullable;
        case unsignedShiftRight: return Operator.unsignedShiftRight.nullable;
        case tilde: return Operator.concatenate.nullable;
        case lessThan: return Operator.lessThan.nullable;
        case lessOrEqual: return Operator.lessOrEqual.nullable;
        case greaterThan: return Operator.greaterThan.nullable;
        case greaterOrEqual: return Operator.greaterOrEqual.nullable;
        case equal: return Operator.equal.nullable;
        case notEqual: return Operator.notEqual.nullable;
        default: return Nullable!Operator.init;
    }
}


// How strongly an operator of two operands binds, from the weakest to the
// strongest.
private enum Level {
    bitOr,
    bitXor,
    bitAnd,
    comparison,
    shift,
    sum,
    product,
    // Stronger than each operator of two operands.
    operand,
}


private Level levelOf(in Operator operator) @safe @nogc nothrow pure {
    import snakebite.failure.report: internalFailure;

    final switch (operator) with (Operator) {
        case bitOr: return Level.bitOr;
        case bitXor: return Level.bitXor;
        case bitAnd: return Level.bitAnd;
        case lessThan, lessOrEqual, greaterThan, greaterOrEqual, equal,
                notEqual, identical, notIdentical:
            return Level.comparison;
        case shiftLeft, shiftRight, unsignedShiftRight: return Level.shift;
        case add, subtract, concatenate: return Level.sum;
        case multiply, divide, modulo: return Level.product;
        case none, negate, plus, complement:
            internalFailure("this operator does not have two operands");
    }
}
