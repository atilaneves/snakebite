module snakebite.frontends.syntax.parser;


private:


import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.lexer: Lexer;
import snakebite.frontends.syntax.nodewriter: NodeWriter;
import snakebite.frontends.syntax.numbers:
    BlockIndex, IdentifierNumber, LocalIndex, NameIndex, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Block, Node, Operator, Representation;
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


// Skims the module of `syntax`, a module that the program imports. It finds
// the ends of the blocks that make a scope of their own, such as the body of a
// function or of a type, and reads none of them. `syntax` gets each name in
// the text outside them: a name that it does not have is not declared in the
// module.
//
// The module is not the one of the user, so a text that this function cannot
// follow is one that the frontend does not have, and no error in the program.
package(snakebite.frontends) void skim(
    Representation* syntax,
    Identifiers* identifiers,
) @safe {
    // `auto`: it goes over the text.
    auto lexer = Lexer(syntax.source, identifiers);
    size_t numOpenBlocks, numOpenParens;
    // Whether the declaration that the text is in makes a scope with its
    // block. One that has a name does, and a condition or an attribute does
    // not: its declarations are those of the module.
    bool hasScope, isAttribute;
    while (true) {
        const token = lexer.next;
        noreturn stop() {
            syntax.notImplementedAt(token.start, "the text of this module");
        }
        const isAttributeName = isAttribute;
        isAttribute = token == Token.Kind.at_;
        with (Token.Kind) switch (token.kind) {
            case end:
                if (numOpenBlocks != 0 || numOpenParens != 0)
                    stop;
                return;
            case malformed:
                stop;
            case identifier:
                if (token.isName)
                    syntax.nameOf(token.identifier);
                if (numOpenParens == 0 && !isAttributeName
                        && (token.isName || token == Keyword.this_
                            || token == Keyword.unittest_
                            || token == Keyword.invariant_))
                    hasScope = true;
                break;
            case parenOpen:
                ++numOpenParens;
                break;
            case parenClose:
                if (numOpenParens-- == 0)
                    stop;
                break;
            case semicolon:
                hasScope = false;
                break;
            case braceOpen:
                if (!hasScope && numOpenParens == 0) {
                    ++numOpenBlocks;
                    break;
                }
                if (!lexer.skipBlock(token.end))
                    stop;
                // A block in parentheses is part of an expression.
                hasScope = numOpenParens != 0;
                break;
            case braceClose:
                if (numOpenBlocks-- == 0)
                    stop;
                hasScope = false;
                break;
            default:
                break;
        }
    }
}


// Reads the text of one module.
package(snakebite.frontends) struct Parser {
    @safe:

    private Representation* _syntax;
    private Identifiers* _identifiers;
    private NodeWriter _nodes;
    private Lexer _lexer;
    private Token _token;
    private Validity _validity = Validity.valid;

    // The names of the parameters and variables that the statement can use,
    // the innermost last.
    private Column!IdentifierNumber _visible;
    // For each identifier, the variable of that name that the statement can
    // use, or none. An identifier with no item has none.
    private Column!(LocalIndex, IdentifierNumber) _localOf;
    private uint _numLocals;

    // Whether the statement is the first part of an `if` whose `else` could
    // come next, with no `{` between them.
    private bool _isElseAwaited;

    // How many statements and expressions are around the token, each inside the
    // one before it: see `nested`.
    private uint _depth;

    // `syntax` has the source, and gets what the parser reads.
    package(snakebite.frontends) this(
        Representation* syntax,
        Identifiers* identifiers,
    ) {
        _syntax = syntax;
        _identifiers = identifiers;
        _nodes = NodeWriter(syntax);
        _localOf = typeof(_localOf)(identifiers.capacity);
        _lexer = Lexer(syntax.source, identifiers);
    }

    // Reads the declarations of the module and finds the ends of the function
    // bodies. It does not read the bodies.
    package(snakebite.frontends) Validity parseModule() {
        checkEncoding(*_syntax);
        _syntax.reserve;
        module_;
        return _validity;
    }

    // Reads the function body `block` of the module.
    package(snakebite.frontends) Validity parseBody(in BlockIndex block) {
        hideVariablesAfter(0);
        _numLocals = 0;
        functionBody(block);
        return _validity;
    }

    private void advance() {
        if (_validity == Validity.invalid)
            return;
        _token = _lexer.next;
        if (_token == Token.Kind.malformed)
            failInLexer;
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
    private void fail() {
        _validity = Validity.invalid;
        _token = Token(Token.Kind.end, _token.start, _token.start);
    }

    private void expect(in Token.Kind kind) {
        if (_token == kind)
            advance;
        else
            fail;
    }

    private bool accept(Wanted)(in Wanted wanted) {
        if (_token != wanted)
            return false;
        advance;
        return true;
    }

    private noreturn missing(in char[] construct) {
        _syntax.notImplementedAt(_token.start, construct);
    }

    // The construct that starts with the token is missing. `construct` names
    // it, when the token does not say what it is.
    private noreturn missingAtToken(in string construct) {
        import std.conv: text;

        const spelling = _syntax.source.text[_token.start .. _token.end];
        if (_token.isKeyword)
            missing(text(isType(_token) ? "the type `" : "`", spelling, "`"));
        with (Token.Kind) switch (_token.kind) {
            case foreignIdentifier:
                missing("an identifier with a character that is not ASCII");
            case floating: missing("a floating point literal");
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
    private NodeIndex open(
        in Node.Kind kind,
        in Operator operator = Operator.none,
    ) {
        return _nodes.add(Node.ofKind(kind, operator), _token.start);
    }

    // Declarations.

    private void module_() {
        advance;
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
    private NameIndex declaredName() {
        const position = _token.start;
        const name = _syntax.nameOf(identifier);
        _nodes.add(Node.ofName(name), position);
        return name;
    }

    // Goes over an identifier that the source declares or refers to; returns
    // its number.
    private IdentifierNumber identifier() {
        if (_token == Token.Kind.foreignIdentifier)
            missingAtToken("an identifier");
        const number = _token.identifier;
        if (_token.isName)
            advance;
        else
            fail;
        return number;
    }

    private void declaration() {
        const position = _token.start;
        const type = basicTypeOf(_token);
        if (type.isNull) {
            // Only these can start a declaration.
            with (Token.Kind) switch (_token.kind) {
                case identifier, foreignIdentifier, at_, dot:
                    missingAtToken(unknownType);
                case tilde:
                    missing("a destructor");
                case braceOpen:
                    missing("a block of declarations");
                default:
                    return fail;
            }
        }

        const function_ = open(Node.Kind.function_);
        typeNode(type.get);
        const name = declaredName;
        if (_validity == Validity.invalid)
            return;
        with (Token.Kind) switch (_token.kind) {
            case parenOpen:
                break;
            case semicolon, assign, comma:
                _syntax.notImplementedAt(position, "a variable of a module");
            case colon:
                missing("a bit field");
            default:
                return fail;
        }

        parameters;
        if (_validity == Validity.invalid)
            return;
        with (Token.Kind) switch (_token.kind) {
            case braceOpen:
                break;
            case semicolon:
                missing("a function with no body");
            case identifier, foreignIdentifier, at_:
                missingAtToken("an attribute");
            case arrow:
                missing("a function that is one expression");
            case parenOpen:
                missing("a template");
            default:
                return fail;
        }

        const start = _token.end;
        if (!_lexer.skipBlock(start))
            return failInLexer;
        const body_ = _syntax.addBlock(Block(start, function_));
        _nodes.add(Node.ofBlock(body_), start);
        advance;
        _nodes.close(function_);

        if (!_syntax.declarationOf(name).isNone)
            _syntax.notImplementedAt(position, "two declarations of one name");
        _syntax.declare(name, function_);
    }

    private void parameters() {
        expect(Token.Kind.parenOpen);
        while (_token != Token.Kind.parenClose) {
            const position = _token.start;
            const type = basicTypeOf(_token);
            if (type.isNull) {
                with (Token.Kind) switch (_token.kind) {
                    case identifier, foreignIdentifier, at_, dot:
                        missingAtToken(
                            "a parameter that does not start with a basic type",
                        );
                    case ellipsis:
                        missing(variadic);
                    default:
                        return fail;
                }
            }
            advance;
            endOfType;
            const name = _token.isName
                ? _syntax.nameOf(identifier)
                : NameIndex.init;
            _nodes.add(Node.ofParameter(type.get, name), position);
            if (_token == Token.Kind.assign)
                missing("a default argument");
            if (_token == Token.Kind.ellipsis
                    || _token == Token.Kind.foreignIdentifier)
                missingAtToken(variadic);
            if (_token != Token.Kind.parenClose)
                expect(Token.Kind.comma);
            if (_validity == Validity.invalid)
                return;
        }
        advance;
    }

    private enum unknownType =
        "a declaration with a type that is not a basic type";
    private enum variadic = "a variadic function";

    // Adds the node of `type`, whose keyword is at the position.
    private void typeNode(in BasicType type) {
        _nodes.add(Node.ofType(type), _token.start);
        advance;
        endOfType;
    }

    // The type ends here, unless a suffix makes another type of it.
    private void endOfType() {
        with (Token.Kind) switch (_token.kind) {
            case star:
                missing("a pointer type");
            case bracketOpen:
                missing("an array type");
            case dot:
                missing("a property of a type");
            case parenOpen:
                missing("a value that a type makes, such as `int(3)`");
            default:
        }
        if (_token == Keyword.function_ || _token == Keyword.delegate_)
            missing("a type of a function");
    }

    // Stops at an expression that starts with a basic type.
    private noreturn missingWithType() {
        advance;
        endOfType;
        missing("a type in an expression");
    }

    // Statements.

    private void functionBody(in BlockIndex index) {
        const block = _syntax.block(index);
        // The parameters are the first variables.
        foreach (parameter; _syntax.parameters(block.declaration))
            if (parameter.name.isNone)
                ++_numLocals;
            else
                declareVariable(_syntax.identifierOf(parameter.name));
        _lexer.moveTo(block.textStart);
        advance;
        _syntax.startBlock(index);
        const body_ = open(Node.Kind.compound);
        statementsUntilClose(Visibility.inBlock);
        _nodes.close(body_);
    }

    // Makes `identifier` the name of the next variable. D does not permit a
    // variable with the name of another one that is visible in the function.
    private void declareVariable(in IdentifierNumber identifier) {
        if (!localOf(identifier).isNone)
            fail;
        // An error in the text can leave the variable with no name.
        if (_validity == Validity.invalid)
            return;
        if (identifier.value >= _localOf.length)
            _localOf.extend(identifier.value + 1 - _localOf.length);
        _localOf[identifier] = LocalIndex(_numLocals++);
        _visible.put(identifier);
    }

    // The visible variable `identifier`, or none.
    private LocalIndex localOf(in IdentifierNumber identifier) const {
        return identifier.value < _localOf.length
            ? _localOf[identifier]
            : LocalIndex.init;
    }

    // Ends the scope of each visible variable but the first `numKept`.
    private void hideVariablesAfter(in size_t numKept) {
        foreach (identifier; _visible.items[numKept .. $])
            _localOf[identifier] = LocalIndex.init;
        _visible.truncate(numKept);
    }

    // Where one can use the variables that a statement in `{}` declares.
    private enum Visibility {
        inBlock,
        // Also after the `}`, up to the end of the statement around it.
        afterBlock,
    }

    // The statements up to the `}` and that `}`.
    private void statementsUntilClose(in Visibility visibility) {
        const numOuter = _visible.length;
        const isElseAwaited = _isElseAwaited;
        _isElseAwaited = false;
        while (_token != Token.Kind.braceClose && _token != Token.Kind.end)
            nested!statement(Place.inBlock);
        _isElseAwaited = isElseAwaited;
        expect(Token.Kind.braceClose);
        if (visibility == Visibility.inBlock)
            hideVariablesAfter(numOuter);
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
        const numOuter = _visible.length;
        nested!statement(Place.inStatement);
        hideVariablesAfter(numOuter);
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
        if (!_token.isKeyword)
            return expressionStatement;

        with (Keyword) switch (_token.keyword) {
            case if_: return ifStatement;
            case while_: return whileStatement;
            case do_: return doStatement;
            case for_: return forStatement;
            case return_: return returnStatement;
            case break_: return jumpStatement(Node.Kind.break_);
            case continue_: return jumpStatement(Node.Kind.continue_);
            case true_, false_, cast_: return expressionStatement;
            // No statement starts with these.
            case else_, in_: return fail;
            default:
        }
        const type = basicTypeOf(_token);
        if (type.isNull)
            missingAtToken("a statement");
        if (place == Place.inBlock)
            return variables(type.get);
        const compound = open(Node.Kind.compound);
        variables(type.get);
        _nodes.close(compound);
    }

    private void compoundStatement(in Visibility visibility) {
        const compound = open(Node.Kind.compound);
        advance;
        statementsUntilClose(visibility);
        _nodes.close(compound);
    }

    // `int a, b = 2;`
    private void variables(in BasicType type) {
        const typePosition = _token.start;
        advance;
        endOfType;
        do
            variable(type, typePosition);
        while (accept(Token.Kind.comma));
        expect(Token.Kind.semicolon);
    }

    private void variable(in BasicType type, in uint typePosition) {
        const position = _token.start;
        const number = identifier;
        if (_token == Token.Kind.parenOpen)
            missing("a function in a function");
        const hasInitializer = accept(Token.Kind.assign);
        const isUninitialized = hasInitializer && accept(Keyword.void_);
        const kind = isUninitialized
            ? Node.Kind.uninitialized
            : Node.Kind.variable;
        const variable = _nodes.add(Node.ofKind(kind), position);
        _nodes.add(Node.ofType(type), typePosition);
        // The initializer does not see the variable.
        if (!hasInitializer)
            absent;
        else if (!isUninitialized)
            fullExpression!assignment;
        declareVariable(number);
        _nodes.close(variable);
    }

    private void absent() {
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
        if (!basicTypeOf(_token).isNull || _token == Keyword.auto_
                || _token == Keyword.const_ || _token == Keyword.immutable_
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
        const numOuter = _visible.length;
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
        hideVariablesAfter(numOuter);
        _nodes.close(for_);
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

    // Reads an expression that is a part of no other one, with `read`.
    private void fullExpression(alias read)() {
        _nodes.startExpression;
        read;
        if (_validity == Validity.valid)
            _nodes.endExpression;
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
            with (Token.Kind) switch (_token.kind) {
                case concatenateAssign: missing("the operator `~=`");
                case powerAssign: missing("the operator `^^=`");
                case arrow: missing(functionLiteral);
                case range: missing("a range of values, such as `1 .. 3`");
                default: return;
            }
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
        if (_token == Keyword.is_)
            missing("the operator `is`");
        if (_token == Keyword.in_)
            missing("the operator `in`");
        if (_token == Token.Kind.bang)
            missing("a template instance, `!is` or `!in`");
        if (_token == Token.Kind.tilde)
            missing("the operator `~` of two operands");
        return isComparison;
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
            default:
        }
        if (_token != Keyword.cast_)
            return postfix;

        const cast_ = open(Node.Kind.cast_);
        advance;
        expect(Token.Kind.parenOpen);
        const type = basicTypeOf(_token);
        if (type.isNull) {
            if (_validity == Validity.valid)
                missing("a cast to a type that is not a basic type");
            return;
        }
        typeNode(type.get);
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
        if (primary == Primary.freeName && _token.isName)
            missing(unknownType);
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
                    missing("a property or a member of an expression");
                case bracketOpen:
                    missing("an index or a slice");
                case power:
                    missing("the operator `^^`");
                default:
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

    private enum Primary {
        // A name that is not a parameter or a variable of the function.
        freeName,
        other,
    }

    private Primary primary() {
        const position = _token.start;
        final switch (_token.kind) with (Token.Kind) {
            case integer:
                const literal = _syntax.addLiteral(_token.value);
                _nodes.add(Node.ofInteger(_token.type, literal), position);
                advance;
                return Primary.other;

            case parenOpen:
                parentheses;
                return Primary.other;

            case identifier:
                if (_token.isKeyword) {
                    keywordExpression;
                    return Primary.other;
                }
                const local = localOf(_token.identifier);
                if (local.isNone) {
                    declaredName;
                    return Primary.freeName;
                }
                _nodes.add(Node.ofLocal(local), position);
                advance;
                return Primary.other;

            case foreignIdentifier, floating, character, string_, at_:
                missingAtToken("a literal");
            case bracketOpen: missing("an array literal");
            case braceOpen: missing(functionLiteral);
            case dollar: missing("the length of an array, `$`");
            case dot: missing("a name of the module, such as `.name`");
            case star: missing("the value that a pointer refers to");
            case ampersand: missing("the address of an expression");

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
                return Primary.other;
        }
    }

    private void parentheses() {
        const position = _token.start;
        advance;
        if (!basicTypeOf(_token).isNull)
            missingWithType;
        if (_token == Token.Kind.parenClose)
            missing(functionLiteral);
        const isComma = nested!expression;
        expect(Token.Kind.parenClose);
        if (_validity == Validity.invalid)
            return;
        if (isComma)
            _syntax.notImplementedAt(
                position,
                "a comma expression in parentheses",
            );
        if (_token == Token.Kind.arrow || _token == Token.Kind.braceOpen)
            missing(functionLiteral);
    }

    private enum functionLiteral = "a function literal";

    private void keywordExpression() {
        with (Keyword) switch (_token.keyword) {
            case true_, false_:
                _nodes.add(
                    Node.ofBoolean(_token == Keyword.true_),
                    _token.start,
                );
                return advance;
            // No expression starts with these.
            case if_, else_, while_, do_, for_, return_, break_, continue_:
                return fail;
            default:
                if (!basicTypeOf(_token).isNull)
                    missingWithType;
                missingAtToken("an expression");
        }
    }
}


// Whether `token` is the keyword of a type.
private bool isType(in Token token) @safe @nogc nothrow pure
in (token.isKeyword)
{
    with (Keyword) switch (token.keyword) {
        case bool_, byte_, cdouble_, cent_, cfloat_, char_, creal_, dchar_,
                double_, float_, idouble_, ifloat_, int_, ireal_, long_,
                real_, short_, ubyte_, ucent_, uint_, ulong_, ushort_, void_,
                wchar_:
            return true;
        default:
            return false;
    }
}


// The `BasicType` that `token` names, when it is the keyword of one.
private imported!"std.typecons".Nullable!BasicType basicTypeOf(
    in Token token,
) @safe @nogc nothrow pure {
    import std.typecons: nullable, Nullable;

    if (!token.isKeyword)
        return Nullable!BasicType.init;
    with (Keyword) switch (token.keyword) {
        case void_: return BasicType.void_.nullable;
        case bool_: return BasicType.bool_.nullable;
        case byte_: return BasicType.byte_.nullable;
        case ubyte_: return BasicType.ubyte_.nullable;
        case short_: return BasicType.short_.nullable;
        case ushort_: return BasicType.ushort_.nullable;
        case int_: return BasicType.int_.nullable;
        case uint_: return BasicType.uint_.nullable;
        case long_: return BasicType.long_.nullable;
        case ulong_: return BasicType.ulong_.nullable;
        default: return Nullable!BasicType.init;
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
        case add, subtract: return Level.sum;
        case multiply, divide, modulo: return Level.product;
        case none, negate, plus, complement:
            internalFailure("this operator does not have two operands");
    }
}
