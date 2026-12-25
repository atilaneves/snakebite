module snakebite.frontends.syntax.parser;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.lexer: Lexer;
import snakebite.frontends.syntax.nodewriter: NodeWriter;
import snakebite.frontends.syntax.numbers:
    BlockIndex, IdentifierNumber, NameIndex, NodeIndex;
import snakebite.frontends.syntax.representation:
    Block, Node, Operator, Qualifiers, Representation, Template;
import snakebite.frontends.syntax.templatescope: TemplateScope;
import snakebite.frontends.syntax.token: Keyword, Token;


// Whether a text is a D program as far as the function that says so looked.
// It gives no message: dmd prints the errors of an invalid program.
package(snakebite) enum Validity {
    invalid,
    valid,
}


// Stops at a text for which the lexer does not have all the rules of D: the
// characters that end a line and are not ASCII, and what is not UTF-8.
private void checkEncoding(ref const Representation syntax) @safe {
    import std.algorithm.searching: all, canFind;
    import std.ascii: isASCII;
    import std.uni: lineSep, paraSep;
    import std.utf: byCodeUnit, byDchar, replacementDchar;

    const text = syntax.source.text;
    if (text.byCodeUnit.all!isASCII)
        return;
    // `byDchar` gives the replacement character for what is not UTF-8.
    if (text.byDchar.canFind(lineSep, paraSep, replacementDchar))
        syntax.notImplementedAt(
            /*position*/ 0,
            "a text with a Unicode line end or with bytes that are not UTF-8",
        );
}


package BlockIndex addModuleBlock(ref Representation syntax) @safe nothrow {
    const textEnd = cast(uint) syntax.source.text.length - 1;
    return syntax.blocks.put(
        Block(Block.Kind.module_, /*textStart*/ 0, textEnd),
    );
}


// Reads the text of one module.
package(snakebite.frontends) struct Parser {
    @safe:

    import snakebite.frontends.syntax.compiletime:
        isExpression, traitsExpression;
    import snakebite.frontends.syntax.functions:
        functionLiteral, startsLiteral;
    import snakebite.frontends.syntax.templates: addName;
    import snakebite.frontends.syntax.types:
        basicPart, basicSuffixes, basicTypeOf, bracketSuffix, dotSuffix,
        instanceSuffix, pointerSuffix, qualifierOf, startsType,
        stopAtTwoQualifiers;

    private Representation* _syntax;
    private Identifiers* _identifiers;
    private NodeWriter _nodes;
    private Lexer _lexer;
    private Token _token;
    private bool _isAfterBareName;
    // Whether a `$` has a meaning.
    private bool _isInBrackets;
    // The first node of the text that can be a type or an expression, or none
    // when it can only be an expression, and whether it is a type that has a
    // qualifier or a `*`.
    private NodeIndex _typeStart;
    private bool _isType;
    private Validity _validity = Validity.valid;

    // The names of the templates and the functions that the text is in.
    package TemplateScope templates;

    // Whether the text is in a branch of a `static if` of a function, and in
    // no block of that branch.
    private bool _isConditional;

    // Whether the statement is the first part of an `if` whose `else` could
    // come next, with no `{` between them.
    private bool _isElseAwaited;

    // How many statements and expressions are around the token, each inside the
    // one before it: see `nested`.
    private uint _depth;
    // Whether the text is in an expression or a type.
    private bool _isInExpression;

    // Whether the text is in an operand of `typeof` or of
    // `__traits(compiles)`, but not in a function literal there.
    private bool _isInTrial;

    // `syntax` has the source, and gets what the parser reads.
    package(snakebite.frontends) this(
        Representation* syntax,
        Identifiers* identifiers,
    ) {
        _syntax = syntax;
        _identifiers = identifiers;
        _nodes = NodeWriter(syntax);
        templates = TemplateScope(identifiers.capacity);
        _lexer = Lexer(syntax.source, identifiers);
    }

    // What the modules of this package that read a part of the text use.

    package inout(Representation)* syntax() inout return {
        return _syntax;
    }

    package Token token() const {
        return _token;
    }

    package bool isInvalid() const {
        return _validity == Validity.invalid;
    }

    package Validity validity() const {
        return _validity;
    }

    package bool isInTrial() const {
        return _isInTrial;
    }

    package bool isConditional() const {
        return _isConditional;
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
        const outer = _isInTrial;
        scope(exit) _isInTrial = outer;
        _isInTrial = true;
        read;
    }

    // Goes to `position`, and reads the token there.
    package void moveTo(in uint position) {
        _lexer.moveTo(position);
        advance;
    }

    // The token after the present one.
    package Token peek() {
        // `auto`: `next` moves it.
        auto lexer = lexerAfterToken;
        return lexer.next;
    }

    // Reads on its own from the byte after the present token.
    package Lexer lexerAfterToken() {
        return _lexer;
    }

    // Reads the declaration that starts with the token with `read`, which has a
    // lexer of its own.
    package void readWith(alias read)() {
        // `auto`: `read` moves it.
        auto lexer = _lexer;
        lexer.moveTo(_token.start);
        if (read(_syntax, lexer) == Validity.invalid)
            return fail;
        moveTo(lexer.position);
    }

    // Moves after the block whose `{` is the token. Returns the block, which
    // is the body of a template, or none when the text has an error.
    package BlockIndex passTemplateBlock() {
        const start = _token.end;
        const end = passBlock;
        return isInvalid
            ? BlockIndex.init
            : _syntax.blocks.put(
                Block(Block.Kind.template_, start, end),
            );
    }

    // Moves after the block whose `{` is the token. Returns the place of its
    // `}`.
    package uint passBlock() {
        const end = _token == Token.Kind.braceOpen
            ? _lexer.skipBlock(_token.end)
            : typeof(_lexer.skipBlock(0)).init;
        if (end.isNull) {
            failInLexer;
            return 0;
        }
        advance;
        return end.get;
    }

    // Moves `lexer`, which is after a token that opens a group, after the
    // token that closes it. False when the text does not have that token.
    package static bool skipGroup(ref Lexer lexer) {
        size_t depth = 1;
        while (depth != 0) {
            const token = lexer.next;
            with (Token.Kind) switch (token.kind) {
                case parenOpen, bracketOpen:
                    ++depth;
                    break;
                case parenClose, bracketClose:
                    --depth;
                    break;
                case braceOpen:
                    if (lexer.skipBlock(token.end).isNull)
                        return false;
                    break;
                case end, malformed, braceClose:
                    return false;
                default:
            }
        }
        return true;
    }

    // Moves after an expression that no other one follows but with a comma.
    package void skipExpression() {
        // How many `?` have no `:` yet.
        size_t numOpen;
        while (true) {
            with (Token.Kind) switch (_token.kind) {
                case parenOpen, bracketOpen:
                    if (!skipGroup(_lexer))
                        return failInLexer;
                    break;
                case braceOpen:
                    passBlock;
                    continue;
                case question:
                    ++numOpen;
                    break;
                case colon:
                    if (numOpen-- == 0)
                        return;
                    break;
                case comma, semicolon, parenClose, bracketClose, braceClose,
                        range, end:
                    return;
                default:
            }
            advance;
        }
    }

    // Reads the type at the byte `start`, and goes back to the position.
    package void typeAt(in uint start) {
        const position = _token.start;
        if (isInvalid)
            return;
        moveTo(start);
        wholeType;
        if (!isInvalid)
            moveTo(position);
    }

    // The nodes. A parent gets its end when its children are there.

    // The index that the next node gets.
    package NodeIndex nextNode() const {
        return _nodes.next;
    }

    package NodeIndex add(in Node node, in uint position) {
        return _nodes.add(node, position);
    }

    // Adds `parent`, which starts at the token. `close` ends it.
    package NodeIndex open(in Node parent) {
        return _nodes.add(parent, _token.start);
    }

    package void close(in NodeIndex parent) {
        _nodes.close(parent);
    }

    // Makes the nodes from `first` to the last one the children of a node of
    // `kind`.
    package void wrap(in NodeIndex first, in Node.Kind kind) {
        _nodes.wrap(first, Node.ofKind(kind));
    }

    // Takes back the nodes from `first` on, which are not in an expression.
    package void takeBack(in NodeIndex first) {
        _nodes.takeBack(first);
    }

    // Adds a node for `construct`, which this frontend does not have. The
    // compile stops if something demands it.
    package void addMissing(in char[] construct, in uint position) {
        const name = _syntax.nameOf(_identifiers.numberOf(construct));
        _nodes.add(Node.ofMissing(name), position);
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
        return _validity;
    }

    package void advance() {
        if (_validity == Validity.invalid)
            return;
        _isAfterBareName = _token.isName;
        _token = _lexer.next;
        if (_token == Token.Kind.malformed)
            failInLexer;
    }

    // Whether the token before this one is a name that is no argument of a
    // template: only such a name takes arguments.
    package bool isAfterBareName() const @nogc {
        return _isAfterBareName;
    }

    // The parser is between the brackets of an index or a slice. Returns
    // whether it was in others, for `leaveBrackets`.
    package bool enterBrackets() @nogc {
        const isInBrackets = _isInBrackets;
        _isInBrackets = true;
        return isInBrackets;
    }

    package void leaveBrackets(in bool isInBrackets) @nogc {
        _isInBrackets = isInBrackets;
    }

    // The arguments of a template end before the token.
    package void endArguments() @nogc {
        _isAfterBareName = false;
    }

    // The lexer found an error, or something that it does not have.
    private void failInLexer() {
        if (_lexer.missing !is null)
            missing(_lexer.missing);
        fail;
    }

    // Records an error that dmd reports too. Each token after it is the end of
    // the text, so each function of the parser returns with no test of its
    // own.
    package void fail() {
        _validity = Validity.invalid;
        _token = Token(Token.Kind.end, _token.start, _token.start);
    }

    package void expect(in Token.Kind kind) {
        if (_token == kind)
            advance;
        else
            fail;
    }

    package bool accept(Wanted)(in Wanted wanted) {
        if (_token != wanted)
            return false;
        advance;
        return true;
    }

    package noreturn missing(in char[] construct) {
        _syntax.notImplementedAt(_token.start, construct);
    }

    // The construct that starts with the token at the position is missing.
    package noreturn missingAtToken() {
        import std.conv: text;

        const spelling = _syntax.source.text[_token.start .. _token.end];
        with (Token.Kind) switch (_token.kind) {
            case foreignIdentifier:
                missing("an identifier with a character that is not ASCII");
            case floating: missing("a floating point literal");
            case character: missing("a character literal");
            case string_: missing("a string literal");
            default: missing(text("`", spelling, "`"));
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

        if (++_depth > maxDepth)
            missing(text(
                "more than ",
                maxDepth,
                " statements and expressions inside each other",
            ));
        scope(exit) --_depth;
        return read(arguments);
    }

    // Adds a parent that starts at the token. `_nodes.close` ends it.
    package NodeIndex open(
        in Node.Kind kind,
        in Operator operator = Operator.none,
    ) {
        return _nodes.add(Node.ofKind(kind, operator), _token.start);
    }

    // Declarations.

    private void module_() {
        const block = addModuleBlock(*_syntax);
        advance;
        _syntax.blocks[block].firstNode = _nodes.next;
        if (accept(Keyword.module_)) {
            do
                declaredName;
            while (accept(Token.Kind.dot));
            expect(Token.Kind.semicolon);
        }
        while (_token != Token.Kind.end)
            if (!accept(Token.Kind.semicolon))
                declaration;
    }

    // Adds the node of the name at the position; returns the name.
    package NameIndex declaredName() {
        const position = _token.start;
        const name = _syntax.nameOf(identifier);
        _nodes.add(Node.ofName(name), position);
        return name;
    }

    // Goes over an identifier that the source declares or refers to; returns
    // its number.
    package IdentifierNumber identifier() {
        if (_token == Token.Kind.foreignIdentifier)
            missingAtToken;
        const number = _token.identifier;
        if (_token.isName)
            advance;
        else
            fail;
        return number;
    }

    private void declaration() {
        import snakebite.frontends.syntax.declarations: moduleDeclaration;

        moduleDeclaration(this);
    }

    // Statements.

    // Where one can use the variables that a statement in `{}` declares.
    private enum Visibility {
        inBlock,
        // Also after the `}`, up to the end of the statement around it.
        afterBlock,
    }

    // The statements up to the `}` that ends the body of a function, and that
    // `}`.
    package void statementsUntilClose() {
        statementsUntilClose(Visibility.afterBlock);
    }

    // The statements up to the `}` and that `}`.
    private void statementsUntilClose(in Visibility visibility) {
        const outer = templates.enterBlock;
        const isElseAwaited = _isElseAwaited;
        const isConditional = _isConditional;
        _isElseAwaited = false;
        _isConditional = false;
        while (_token != Token.Kind.braceClose && _token != Token.Kind.end)
            nested!statement(Place.inBlock);
        _isElseAwaited = isElseAwaited;
        _isConditional = isConditional;
        expect(Token.Kind.braceClose);
        if (visibility == Visibility.inBlock)
            templates.leaveBlock(outer, _token.start);
    }

    // A branch of a `static if` in a function: `{ ... }` or one statement. It
    // is one node. The text after it can use the names that it declares.
    package void branchOfStaticIf() {
        const branch = open(Node.Kind.compound);
        const isConditional = _isConditional;
        _isConditional = true;
        if (accept(Token.Kind.braceOpen)) {
            while (_token != Token.Kind.braceClose
                    && _token != Token.Kind.end)
                nested!statement(Place.inBlock);
            expect(Token.Kind.braceClose);
        } else
            nested!statement(Place.inBlock);
        _isConditional = isConditional;
        _nodes.close(branch);
    }

    // Where a statement is.
    private enum Place {
        // Between other statements.
        inBlock,
        // A part of an `if` or of a loop. It is one node, and not a `;` alone.
        inStatement,
    }

    // The body of an `if` or of a loop: its variables end with it.
    private void scopedStatement() {
        const outer = templates.enterBlock;
        const isConditional = _isConditional;
        _isConditional = false;
        nested!statement(Place.inStatement);
        _isConditional = isConditional;
        templates.leaveBlock(outer, _token.start);
    }

    // Reads one statement. It adds one node, or more for `int a, b;` in a
    // block.
    private void statement(in Place place) {
        if (_token == Token.Kind.semicolon) {
            if (place == Place.inStatement)
                return fail;
            const empty = open(Node.Kind.compound);
            advance;
            return _nodes.close(empty);
        }
        if (_token == Token.Kind.braceOpen)
            return compoundStatement(Visibility.inBlock);
        // An expression can start with these, but not a statement.
        if (_token == Token.Kind.ampersand || _token == Token.Kind.dollar)
            return fail;
        if (!_token.isKeyword)
            return startsVariable
                ? variablesIn(place)
                : expressionStatement;

        with (Keyword) switch (_token.keyword) {
            case if_: return ifStatement;
            case while_: return whileStatement;
            case do_: return doStatement;
            case for_: return forStatement;
            case return_: return returnStatement;
            case break_: return jumpStatement(Node.Kind.break_);
            case continue_: return jumpStatement(Node.Kind.continue_);
            case assert_: return assertStatement;
            case true_, false_, cast_, is_, null_, __traits_, ref_:
                return expressionStatement;
            case alias_, enum_, import_, template_, static_, struct_, union_:
                return declarationIn(place);
            case auto_, const_, immutable_, inout_, shared_, typeof_:
                return variablesIn(place);
            // No statement starts with these.
            case else_, in_: return fail;
            default:
        }
        if (startsType(_token)) {
            // `int(a)` and `int.max` are expressions.
            const next = peek;
            return next == Token.Kind.parenOpen || next == Token.Kind.dot
                ? expressionStatement
                : variablesIn(place);
        }
        missingStatement;
    }

    // A statement that this frontend does not have. The compile stops if
    // something demands it.
    private void missingStatement() {
        import std.conv: text;

        const spelling = _syntax.source.text[_token.start .. _token.end];
        addMissing(text("`", spelling, "` in a function"), _token.start);
        while (_token != Token.Kind.end) {
            const isEnd = _token == Token.Kind.semicolon;
            if (_token == Token.Kind.parenOpen
                    || _token == Token.Kind.bracketOpen) {
                if (!skipGroup(_lexer))
                    return failInLexer;
            } else if (_token == Token.Kind.braceOpen) {
                passBlock;
                break;
            } else if (_token == Token.Kind.braceClose)
                return fail;
            advance;
            if (isEnd)
                break;
        }
        // Then the end that was found is not the one of the statement.
        if (_token == Keyword.else_ || _token == Keyword.catch_
                || _token == Keyword.finally_)
            missingAtToken;
    }

    // A declaration that is not one of variables.
    private void declarationIn(in Place place) {
        import snakebite.frontends.syntax.declarations: declaration;

        const node = openFor(place);
        declaration(this);
        closeFor(node);
    }

    private void variablesIn(in Place place) {
        const node = openFor(place);
        variables;
        closeFor(node);
    }

    // Opens one node around a statement that can add more than one, or none
    // between other statements.
    private NodeIndex openFor(in Place place) {
        return place == Place.inBlock
            ? NodeIndex.init
            : open(Node.Kind.compound);
    }

    private void closeFor(in NodeIndex compound) {
        if (!compound.isNone)
            _nodes.close(compound);
    }

    // Whether the name at the position is the start of a type and the name of
    // a variable follows that type.
    private bool startsVariable() {
        // `auto`: the loop moves it.
        auto lexer = lexerAfterToken;
        const isName = _token.isName
            || (_token == Token.Kind.dot && lexer.next.isName);
        if (!isName)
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
                    // `!(a, b)`, or one token.
                    if (lexer.next == parenOpen && !skipGroup(lexer))
                        return false;
                    break;
                case bracketOpen:
                    if (!skipGroup(lexer))
                        return false;
                    break;
                case star:
                    break;
                default:
                    return next.isName;
            }
            next = lexer.next;
        }
    }

    private void compoundStatement(in Visibility visibility) {
        const compound = open(Node.Kind.compound);
        advance;
        statementsUntilClose(visibility);
        _nodes.close(compound);
    }

    // `int a, b = 2;`
    private void variables() {
        const start = _token.start;
        // How the type of the variables is known: from the text, or from the
        // values, which then get the qualifier.
        const isAuto = accept(Keyword.auto_);
        if (isAuto && _token == Keyword.auto_)
            return fail;
        if (isAuto && (!_token.isName || peek != Token.Kind.assign))
            missing("this form of a variable with `auto`");
        stopAtTwoQualifiers(this);
        const isQualified = !isAuto && isQualifiedValue;
        // `auto`: it goes after the qualifier.
        auto qualifier = _token;
        if (isQualified)
            advance;
        do {
            const variable = _nodes.add(
                Node.ofKind(Node.Kind.variable),
                start,
            );
            if (isAuto)
                absent;
            else if (isQualified) {
                const type = open(Node.ofQualified(qualifierOf(qualifier)));
                absent;
                _nodes.close(type);
            } else if (_token.start == start)
                wholeType;
            else
                typeAt(start);
            variableAfterType(variable, isAuto || isQualified);
        } while (accept(Token.Kind.comma));
        expect(Token.Kind.semicolon);
    }

    // Whether the text is as `const x = value;`.
    private bool isQualifiedValue() {
        if (qualifierOf(_token) == Qualifiers.none)
            return false;
        // `auto`: `next` moves it.
        auto lexer = lexerAfterToken;
        return lexer.next.isName && lexer.next == Token.Kind.assign;
    }

    // The name and the value of the variable whose open node is `variable`.
    private void variableAfterType(
        in NodeIndex variable,
        in bool needsValue,
    ) {
        import snakebite.frontends.syntax.templates: declaredSlot;

        const number = identifier;
        if (_token == Token.Kind.parenOpen)
            missing("a function in a function");
        const hasInitializer = accept(Token.Kind.assign);
        const isUninitialized = hasInitializer && accept(Keyword.void_);
        if (needsValue && (!hasInitializer || isUninitialized))
            return fail;
        // The initializer does not see the variable.
        if (!hasInitializer || isUninitialized)
            absent;
        else
            fullExpression!assignment;
        // An error in the text can leave the variable with no name.
        if (_validity == Validity.invalid)
            return;
        const slot = declaredSlot(this, number);
        if (_validity == Validity.invalid)
            return;
        // `auto`: it gets what the text says.
        auto node = &_syntax.nodes[variable];
        node.memberSlot = slot;
        if (isUninitialized)
            node.becomeUninitialized;
        _nodes.close(variable);
    }

    package void absent() {
        open(Node.Kind.absent);
    }

    private void ifStatement() {
        const if_ = open(Node.Kind.if_);
        advance;
        condition;
        const isElseAwaited = _isElseAwaited;
        _isElseAwaited = true;
        scopedStatement;
        _isElseAwaited = isElseAwaited;
        if (accept(Keyword.else_)) {
            scopedStatement;
            // D refuses an `else` that a reader could give to another `if`
            // than D does.
            if (_isElseAwaited && _token != Keyword.else_)
                fail;
        } else
            absent;
        _nodes.close(if_);
    }

    private void condition() {
        expect(Token.Kind.parenOpen);
        if (startsType(_token) || startsVariable || _token == Keyword.auto_
                || _token == Keyword.scope_)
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

    private void doStatement() {
        const do_ = open(Node.Kind.do_);
        advance;
        // The `while` ends the body, so no `else` after it is of an `if`
        // around the loop.
        const isElseAwaited = _isElseAwaited;
        _isElseAwaited = false;
        scopedStatement;
        _isElseAwaited = isElseAwaited;
        if (!accept(Keyword.while_))
            fail;
        condition;
        expect(Token.Kind.semicolon);
        _nodes.close(do_);
    }

    private void forStatement() {
        const for_ = open(Node.Kind.for_);
        const outer = templates.enterBlock;
        advance;
        expect(Token.Kind.parenOpen);
        initializer;
        if (_token == Token.Kind.semicolon)
            absent;
        else
            fullExpression!expression;
        expect(Token.Kind.semicolon);
        if (_token == Token.Kind.parenClose)
            absent;
        else
            fullExpression!expression;
        expect(Token.Kind.parenClose);
        scopedStatement;
        templates.leaveBlock(outer, _token.start);
        _nodes.close(for_);
    }

    // `assert(condition, message);`
    private void assertStatement() {
        const assert_ = open(Node.Kind.assert_);
        advance;
        expect(Token.Kind.parenOpen);
        fullExpression!assignment;
        if (accept(Token.Kind.comma) && _token != Token.Kind.parenClose)
            fullExpression!assignment;
        else
            absent;
        accept(Token.Kind.comma);
        expect(Token.Kind.parenClose);
        if (_token != Token.Kind.semicolon
                && _validity == Validity.valid)
            missing("an `assert` in an expression");
        expect(Token.Kind.semicolon);
        _nodes.close(assert_);
    }

    // The first statement of a `for`. The loop can use what it declares, also
    // when it is a block.
    private void initializer() {
        if (_token == Token.Kind.semicolon) {
            absent;
            return advance;
        }
        const isElseAwaited = _isElseAwaited;
        _isElseAwaited = false;
        if (_token == Token.Kind.braceOpen)
            compoundStatement(Visibility.afterBlock);
        else
            nested!statement(Place.inStatement);
        _isElseAwaited = isElseAwaited;
    }

    private void returnStatement() {
        const return_ = open(Node.Kind.return_);
        advance;
        if (_token == Token.Kind.semicolon)
            absent;
        else
            fullExpression!expression;
        expect(Token.Kind.semicolon);
        _nodes.close(return_);
    }

    private void jumpStatement(in Node.Kind kind) {
        open(kind);
        advance;
        if (_token.isName || _token == Token.Kind.foreignIdentifier)
            missing("a jump to a label");
        expect(Token.Kind.semicolon);
    }

    private void expressionStatement() {
        const statement = open(Node.Kind.expression);
        const isName = _token.isName;
        const first = _nodes.next;
        fullExpression!expression;
        const isLoneName = isName && _nodes.next.value == first.value + 1;
        if (isLoneName && _token == Token.Kind.colon)
            missing("a label");
        expect(Token.Kind.semicolon);
        _nodes.close(statement);
    }

    // Expressions, from the weakest operator to the strongest. Each function
    // adds the nodes of one expression.

    // Reads an expression or a type with `read`. The nodes of one that is a
    // part of no other one get their places at its end.
    private bool fullExpression(alias read, bool canBeType = false)() {
        const typeStart = _typeStart;
        const isType = _isType;
        scope(exit) {
            _typeStart = typeStart;
            _isType = isType;
        }
        _typeStart = canBeType ? _nodes.next : NodeIndex.init;
        _isType = false;
        if (_isInExpression) {
            nested!read;
            return _isType;
        }
        _isInExpression = true;
        _nodes.startExpression;
        read;
        if (_validity == Validity.valid)
            _nodes.endExpression;
        _isInExpression = false;
        return _isType;
    }

    package void wholeExpression() {
        fullExpression!expression;
    }

    // Reads an expression with no comma.
    package void wholeAssignment() {
        fullExpression!assignment;
    }

    // Reads a type or an expression with no comma, such as the argument of a
    // template: only the meaning of a name says which one it is. Returns
    // whether the text can only be a type.
    package bool typeOrAssignment() {
        return fullExpression!(assignment, /*canBeType*/ true);
    }

    // As `typeOrAssignment`, for a part that a `=` can come after.
    package void typeOrConditional() {
        fullExpression!(conditional, /*canBeType*/ true);
    }

    package void wholeType() {
        fullExpression!type;
    }

    private void type() {
        import snakebite.frontends.syntax.types: type;

        type(this);
    }

    // Returns whether the expression is a comma that is not in parentheses.
    private bool expression() {
        const first = _nodes.next;
        assignment;
        if (_token != Token.Kind.comma)
            return false;
        while (_token == Token.Kind.comma) {
            const comma =
                _nodes.startLate(first, Node.ofKind(Node.Kind.comma));
            advance;
            assignment;
            _nodes.endLate(comma);
        }
        return true;
    }

    private void assignment() {
        const first = _nodes.next;
        const isBareConditional = conditional;
        const operator = assignmentOf(_token.kind);
        if (operator.isNull) {
            if (_token == Token.Kind.concatenateAssign
                    || _token == Token.Kind.powerAssign
                    || _token == Token.Kind.arrow)
                missingAtToken;
            return;
        }
        // `a ? b : c = d` needs parentheses.
        if (isBareConditional)
            return fail;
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
        if (_token != Token.Kind.question)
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
        in Token.Kind token,
        in Node.Kind kind,
    ) {
        const first = _nodes.next;
        readOperand;
        while (_token == token) {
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
            const operator = operatorOf(_token.kind);
            if (operator.isNull)
                break;
            const level = levelOf(operator.get);
            if (level < weakest)
                break;
            if (operator.get == Operator.multiply && isPointerSuffix) {
                noteType(first);
                pointerSuffix(this, first);
                continue;
            }
            failIfType(first);
            // `a < b < c` is not D.
            if (isComparison && level == Level.comparison) {
                fail;
                break;
            }
            const parent = _nodes.startLate(
                first,
                Node.ofKind(Node.Kind.binary, operator.get),
            );
            advance;
            // An operator of the same level does not belong to the right
            // operand: `a - b - c` is `(a - b) - c`.
            const isRightComparison = binary(cast(Level) (level + 1));
            _nodes.endLate(parent);
            // `a & b < c` needs parentheses.
            if (level < Level.comparison
                    && (isComparison || isRightComparison))
                fail;
            isComparison = level == Level.comparison;
        }
        if (_token == Keyword.is_ || _token == Keyword.in_
                || _token == Token.Kind.bang)
            missing("`is`, `in` and their negations");
        return isComparison;
    }

    // An operator cannot come after a type.
    private void failIfType(in NodeIndex first) {
        if (_isType && first == _typeStart)
            fail;
    }

    // The nodes from `first` on are a type, not an expression.
    private void noteType(in NodeIndex first) {
        if (first != _typeStart)
            return fail;
        _isType = true;
    }

    // Whether the `*` makes a pointer type of what is before it: then the
    // token after it, and after each `*` that follows it, starts no operand.
    private bool isPointerSuffix() {
        // `auto`: the loop moves both.
        auto lexer = lexerAfterToken;
        auto next = lexer.next;
        while (next == Token.Kind.star)
            next = lexer.next;
        with (Token.Kind) switch (next.kind) {
            case parenClose, comma, semicolon, bracketClose, assign, equal,
                notEqual, colon, andAnd, orOr:
                return true;
            // No operand of `*` is an array literal.
            case bracketOpen:
                return true;
            default:
                return false;
        }
    }

    private void unary() {
        with (Token.Kind) switch (_token.kind) {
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
        if (_token != Keyword.cast_)
            return postfix;

        const cast_ = open(Node.Kind.cast_);
        advance;
        expect(Token.Kind.parenOpen);
        if (_token == Token.Kind.parenClose
                || (qualifierOf(_token) != Qualifiers.none
                    && peek == Token.Kind.parenClose))
            missing("a cast that only changes the qualifiers");
        wholeType;
        expect(Token.Kind.parenClose);
        nested!unary;
        _nodes.close(cast_);
    }

    private void prefix(in Node.Kind kind, in Operator operator) {
        const parent = open(kind, operator);
        advance;
        nested!unary;
        _nodes.close(parent);
    }

    private void postfix() {
        const first = _nodes.next;
        primary;
        postfixes(first);
    }

    // What follows the expression or the type whose nodes start at `first`.
    package void postfixes(in NodeIndex first) {
        while (true) {
            with (Token.Kind) switch (_token.kind) {
                case increment:
                    postfixStep(first, Operator.add);
                    break;
                case decrement:
                    postfixStep(first, Operator.subtract);
                    break;
                case parenOpen:
                    const call =
                        _nodes.startLate(first, Node.ofKind(Node.Kind.call));
                    arguments;
                    _nodes.endLate(call);
                    break;
                case dot:
                    dotSuffix(this, first);
                    break;
                case bracketOpen:
                    bracketSuffix(this, first);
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
                    missingAtToken;
                default:
                    if (_token == Keyword.function_
                            || _token == Keyword.delegate_)
                        missing("the type of a function");
                    return;
            }
        }
    }

    private void postfixStep(in NodeIndex first, in Operator operator) {
        const step = _nodes.startLate(
            first,
            Node.ofKind(Node.Kind.postfixStep, operator),
        );
        advance;
        _nodes.endLate(step);
    }

    private void arguments() {
        advance;
        while (_token != Token.Kind.parenClose) {
            nested!assignment;
            if (_token == Token.Kind.colon)
                missing("a named argument");
            if (_token != Token.Kind.parenClose)
                expect(Token.Kind.comma);
            if (_validity == Validity.invalid)
                return;
        }
        advance;
    }

    // The argument of a template that is not in parentheses is one token.
    package void singleArgument() {
        primary;
    }

    private void primary() {
        const position = _token.start;
        final switch (_token.kind) with (Token.Kind) {
            case integer:
                const literal = _syntax.addLiteral(_token.value);
                _nodes.add(Node.ofInteger(_token.type, literal), position);
                advance;
                return;

            case parenOpen:
                if (startsLiteral(this))
                    functionLiteral(this);
                else
                    parentheses;
                return;

            case identifier:
                if (_token.isKeyword)
                    return keywordExpression;
                const number = _token.identifier;
                advance;
                addName(this, number, position);
                return;

            case floating, character, string_:
                addLeaf(Node.Kind.text);
                return;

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
                missingAtToken;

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

    private void addLeaf(in Node.Kind kind) {
        _nodes.add(Node.ofKind(kind), _token.start);
        advance;
    }

    // Adds the node of the name at the position, for which no scope is
    // searched; returns the name.
    package NameIndex plainName() {
        const position = _token.start;
        const name = _syntax.nameOf(identifier);
        _nodes.add(Node.ofPlainName(name), position);
        return name;
    }

    private void dollarOutsideBrackets() {
        const template_ = templates.position.template_;
        // The text of a literal is not read with the text around it, which can
        // have the brackets.
        const isInLiteral = !template_.isNone
            && _syntax.template_(template_).form == Template.Form.literal;
        if (isInLiteral)
            missing("`$` in a function literal");
        fail;
    }

    private void parentheses() {
        const position = _token.start;
        const typeStart = _typeStart;
        const isType = _isType;
        scope(exit) {
            _typeStart = typeStart;
            _isType = isType;
        }
        // `(T*).init`.
        _typeStart = _nodes.next;
        _isType = false;
        advance;
        const isComma = nested!expression;
        expect(Token.Kind.parenClose);
        if (_isType && _token == Token.Kind.parenOpen)
            missing("a call of a type in parentheses");
        if (_isType && _token != Token.Kind.dot)
            return fail;
        if (_validity == Validity.invalid)
            return;
        if (isComma)
            _syntax.notImplementedAt(
                position,
                "a comma expression in parentheses",
            );
    }

    private void arrayLiteral() {
        const literal = open(Node.Kind.arrayLiteral);
        advance;
        while (_token != Token.Kind.bracketClose) {
            nested!assignment;
            if (_token == Token.Kind.colon)
                missing("an associative array literal");
            if (_token != Token.Kind.bracketClose)
                expect(Token.Kind.comma);
            if (_validity == Validity.invalid)
                return;
        }
        advance;
        _nodes.close(literal);
    }

    private void keywordExpression() {
        with (Keyword) switch (_token.keyword) {
            case true_, false_:
                _nodes.add(
                    Node.ofBoolean(_token == Keyword.true_),
                    _token.start,
                );
                advance;
                return;
            // No expression starts with these.
            case if_, else_, while_, do_, for_, return_, break_, continue_:
                fail;
                return;
            case null_:
                addLeaf(Node.Kind.null_);
                return;
            case ref_:
                if (!startsLiteral(this))
                    missingAtToken;
                functionLiteral(this);
                return;
            case is_:
                isExpression(this);
                return;
            case __traits_:
                traitsExpression(this);
                return;
            default:
                if (!startsType(_token))
                    missingAtToken;
                const isQualified = qualifierOf(_token) != Qualifiers.none;
                const isBasic = !basicTypeOf(_token).isNull;
                const first = _nodes.next;
                basicPart(this);
                // D reads `int * a` as a type and a name.
                if (isBasic)
                    basicSuffixes(this, first);
                // `const(T).init` or `const(T)(a)`.
                const isPart = _token == Token.Kind.dot
                    || _token == Token.Kind.parenOpen;
                if (isQualified && !isPart)
                    noteType(first);
                return;
        }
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
                notEqual:
            return Level.comparison;
        case shiftLeft, shiftRight, unsignedShiftRight: return Level.shift;
        case add, subtract, concatenate: return Level.sum;
        case multiply, divide, modulo: return Level.product;
        case none, negate, plus, complement:
            internalFailure("this operator does not have two operands");
    }
}
