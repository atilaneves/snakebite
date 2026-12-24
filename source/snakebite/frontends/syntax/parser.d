module snakebite.frontends.syntax.parser;


private:


import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.lexer: Lexer;
import snakebite.frontends.syntax.numbertable: NumberTable;
import snakebite.frontends.syntax.representation:
    BasicType, Block, Node, Operator, Representation;
import snakebite.frontends.syntax.token: Keyword, Token;


// Whether a text is a D program as far as the function that says so looked.
// It gives no message: dmd prints the errors of an invalid program.
package(snakebite) enum Validity {
    invalid,
    valid,
}


// Reads the declarations of the module of `syntax` and finds the ends of the
// function bodies. It does not read the bodies.
package(snakebite.frontends) Validity parseModule(
    Representation* syntax, Identifiers* identifiers,
) @safe {
    syntax.reserve;
    auto parser = Parser(syntax, identifiers);
    parser.module_;
    return parser._validity;
}


// Reads the function body `block`.
package(snakebite.frontends) Validity parseBody(
    Representation* syntax, Identifiers* identifiers, in uint block,
) @safe {
    auto parser = Parser(syntax, identifiers);
    parser.functionBody(block);
    return parser._validity;
}


// Skims the module of `syntax`, a module that the program imports. It finds
// the ends of the blocks that make a scope of their own, such as the body of a
// function or of a type, and reads none of them. `syntax` gets each name in
// the text outside them: a name that it does not have is not declared in the
// module.
package(snakebite.frontends) Validity skim(
    Representation* syntax, Identifiers* identifiers,
) @safe nothrow {
    auto lexer = Lexer(syntax.source, identifiers);
    const module_ = addModuleBlock(*syntax);
    size_t numOpenBlocks, numOpenParens;
    // Whether the declaration that the text is in makes a scope with its
    // block. One that has a name does, and a condition or an attribute does
    // not: its declarations are those of the module.
    bool hasScope, isAttribute;
    while (true) {
        const token = lexer.next;
        const isAttributeName = isAttribute;
        isAttribute = token == Token.Kind.at_;
        with (Token.Kind) switch (token.kind) {
            case end:
                return numOpenBlocks == 0 && numOpenParens == 0
                    ? Validity.valid : Validity.invalid;
            case malformed:
                return Validity.invalid;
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
                    return Validity.invalid;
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
                    return Validity.invalid;
                syntax.blocks.put(Block(Block.Kind.unread, module_, token.end,
                    lexer.position - 1));
                // A block in parentheses is part of an expression.
                hasScope = numOpenParens != 0;
                break;
            case braceClose:
                if (numOpenBlocks-- == 0)
                    return Validity.invalid;
                hasScope = false;
                break;
            default:
                break;
        }
    }
}


private uint addModuleBlock(ref Representation syntax) @safe nothrow {
    const index = syntax.blocks.length;
    const textEnd = cast(uint) syntax.source.text.length - 1;
    return syntax.blocks.put(
        Block(Block.Kind.module_, /*parent*/ index, /*textStart*/ 0, textEnd));
}


private struct Parser {
    @safe:

    private Representation* _syntax;
    private Identifiers* _identifiers;
    private Lexer _lexer;
    private Token _token;
    private Validity _validity = Validity.valid;

    // The parameters and variables that the statement can use, the innermost
    // last.
    private static struct Variable {
        uint identifier;
        uint slot;
    }
    private Column!Variable _variables;
    private uint _numSlots;

    this(Representation* syntax, Identifiers* identifiers) {
        _syntax = syntax;
        _identifiers = identifiers;
        _lexer = Lexer(syntax.source, identifiers);
    }

    private void advance() {
        if (_validity == Validity.invalid)
            return;
        _token = _lexer.next;
        if (_token == Token.Kind.malformed)
            fail;
    }

    // Records a syntax error. Each token after it is the end of the text, so
    // each function of the parser returns with no test of its own.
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

    private bool accept(in Token.Kind kind) {
        if (_token != kind)
            return false;
        advance;
        return true;
    }

    private bool accept(in Keyword keyword) {
        if (_token != keyword)
            return false;
        advance;
        return true;
    }

    private noreturn missing(in char[] construct) {
        _syntax.source.notImplemented(_token.start, construct);
    }

    // The construct that starts with the token at the position is missing.
    private noreturn missingAtToken() {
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

    // The nodes. A parent gets its end when its children are there.

    private uint add(
        in Node.Kind kind, in uint small, in uint operand, in uint position,
    ) {
        _syntax.positions.put(position);
        return _syntax.nodes.put(Node(kind, small, operand));
    }

    private uint open(in Node.Kind kind, in uint small = 0) {
        return add(kind, small, /*operand*/ 0, _token.start);
    }

    private void close(in uint parent) {
        _syntax.nodes[parent].operand = _syntax.nodes.length;
    }

    // Makes the nodes from `first` to the last one the children of a new
    // parent before them. An operator is known only after its left operand.
    // The nodes that move are those of that operand.
    private void wrap(in uint first, in Node.Kind kind, in uint small = 0) {
        foreach (index; first .. _syntax.nodes.length)
            if (_syntax.nodes[index].isParent)
                ++_syntax.nodes[index].operand;
        _syntax.positions.insert(first, _syntax.positions[first]);
        _syntax.nodes.insert(first, Node(kind, small, 0));
    }

    private uint nextNode() const {
        return _syntax.nodes.length;
    }

    // Declarations.

    private void module_() {
        const block = addModuleBlock(*_syntax);
        advance;
        _syntax.blocks[block].firstNode = nextNode;
        if (accept(Keyword.module_)) {
            do {
                const position = _token.start;
                add(Node.Kind.name, 0, _syntax.nameOf(name), position);
            } while (accept(Token.Kind.dot));
            expect(Token.Kind.semicolon);
        }
        while (_token != Token.Kind.end)
            if (!accept(Token.Kind.semicolon))
                declaration(block);
    }

    // A name that the source declares or refers to; returns its number.
    private uint name() {
        if (_token == Token.Kind.foreignIdentifier)
            missingAtToken;
        const identifier = _token.identifier;
        if (_token.isName)
            advance;
        else
            fail;
        return identifier;
    }

    private void declaration(in uint block) {
        const position = _token.start;
        const type = basicTypeOf(_token);
        if (type == noType) {
            // No declaration starts with one of these.
            with (Token.Kind) switch (_token.kind) {
                case identifier, foreignIdentifier, at_, tilde, braceOpen, dot:
                    missingAtToken;
                default:
                    return fail;
            }
        }

        const function_ = open(Node.Kind.function_);
        typeNode(type);
        const nameStart = _token.start;
        const nameIndex = _syntax.nameOf(name);
        add(Node.Kind.name, 0, nameIndex, nameStart);
        if (_token != Token.Kind.parenOpen) {
            if (_token == Token.Kind.semicolon || _token == Token.Kind.assign
                    || _token == Token.Kind.comma)
                _syntax.source.notImplemented(
                    position, "a variable of a module");
            return fail;
        }

        parameters;
        if (_validity == Validity.invalid)
            return;
        if (_token != Token.Kind.braceOpen) {
            if (_token == Token.Kind.semicolon)
                missing("a function with no body");
            if (_token.isKeyword || _token == Token.Kind.arrow
                    || _token == Token.Kind.at_
                    || _token == Token.Kind.parenOpen)
                missingAtToken;
            return fail;
        }

        const start = _token.end;
        if (!_lexer.skipBlock(start))
            return fail;
        const body_ = _syntax.blocks.put(Block(Block.Kind.functionBody, block,
            start, _lexer.position - 1, function_));
        add(Node.Kind.block, 0, body_, start);
        advance;
        close(function_);

        if (_syntax.members.find(nameIndex) != NumberTable.none)
            _syntax.source.notImplemented(position,
                "two declarations of one name");
        _syntax.members.add(nameIndex, function_);
    }

    private void parameters() {
        expect(Token.Kind.parenOpen);
        while (_token != Token.Kind.parenClose) {
            const position = _token.start;
            const type = basicTypeOf(_token);
            if (type == noType) {
                if (_token.kind == Token.Kind.identifier
                        || _token == Token.Kind.foreignIdentifier
                        || _token == Token.Kind.ellipsis
                        || _token == Token.Kind.at_)
                    missingAtToken;
                return fail;
            }
            advance;
            endOfType;
            uint nameIndex = Node.noName;
            if (_token.isName)
                nameIndex = _syntax.nameOf(name);
            add(Node.Kind.parameter, type, nameIndex, position);
            if (_token == Token.Kind.assign)
                missing("a default argument");
            if (_token == Token.Kind.ellipsis)
                missingAtToken;
            if (_token != Token.Kind.parenClose)
                expect(Token.Kind.comma);
            if (_validity == Validity.invalid)
                return;
        }
        advance;
    }

    // Adds the node of `type`, whose keyword is at the position.
    private void typeNode(in uint type) {
        add(Node.Kind.basicType, type, 0, _token.start);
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
            case dot, parenOpen:
                missing("a type in an expression");
            default:
        }
        if (_token == Keyword.function_ || _token == Keyword.delegate_)
            missingAtToken;
    }

    // Statements.

    private void functionBody(in uint blockIndex) {
        const block = _syntax.blocks[blockIndex];
        // The parameters have the first slots. In the function, they are the
        // nodes after its type and its name.
        for (uint index = block.declaration + 3;
                _syntax.nodes[index].kind == Node.Kind.parameter; ++index)
            declareParameter(_syntax.nodes[index]);
        _lexer.moveTo(block.textStart);
        advance;
        _syntax.blocks[blockIndex].firstNode = nextNode;
        const body_ = open(Node.Kind.compound);
        statementsUntilClose;
        close(body_);
    }

    private void declareParameter(in Node parameter) {
        if (parameter.operand == Node.noName)
            ++_numSlots;
        else
            declareName(_syntax.names[parameter.operand]);
    }

    // Gives the variable `identifier` a slot. D does not permit a variable
    // with the name of another one that is visible in the function.
    private uint declareName(in uint identifier) {
        if (slotOf(identifier) != noSlot)
            fail;
        const slot = _numSlots++;
        if (slot > ushort.max)
            missing("a function with more than 65536 variables");
        _variables.put(Variable(identifier, slot));
        return slot;
    }

    private enum uint noSlot = uint.max;

    private uint slotOf(in uint identifier) const {
        foreach_reverse (variable; _variables.items)
            if (variable.identifier == identifier)
                return variable.slot;
        return noSlot;
    }

    // The statements up to the `}` and that `}`.
    private void statementsUntilClose() {
        const outer = _variables.length;
        while (_token != Token.Kind.braceClose && _token != Token.Kind.end)
            statement(Semicolon.permitted);
        expect(Token.Kind.braceClose);
        _variables.truncate(outer);
    }

    // Whether `;` alone is a statement: not as the body of an `if` or a loop.
    private enum Semicolon { refused, permitted }

    // The body of an `if` or of a loop: its variables end with it.
    private void scopedStatement() {
        const outer = _variables.length;
        statement(Semicolon.refused);
        _variables.truncate(outer);
    }

    private void statement(in Semicolon semicolon) {
        if (_token == Token.Kind.semicolon) {
            if (semicolon == Semicolon.refused)
                return fail;
            const empty = open(Node.Kind.compound);
            advance;
            return close(empty);
        }
        if (_token == Token.Kind.braceOpen) {
            const compound = open(Node.Kind.compound);
            advance;
            statementsUntilClose;
            return close(compound);
        }
        if (!_token.isKeyword)
            return expressionStatement;

        with (Keyword) switch (_token.identifier) {
            case if_: return ifStatement;
            case while_: return whileStatement;
            case do_: return doStatement;
            case for_: return forStatement;
            case return_: return returnStatement;
            case break_: return jumpStatement(Node.Kind.break_);
            case continue_: return jumpStatement(Node.Kind.continue_);
            case true_, false_, cast_:
                return expressionStatement;
            case else_, in_, is_, body_:
                // No statement starts with these.
                return fail;
            default:
        }
        const type = basicTypeOf(_token);
        if (type == noType)
            missingAtToken;
        variables(type);
    }

    // `int a, b = 2;`
    private void variables(in uint type) {
        const first = nextNode;
        const typePosition = _token.start;
        size_t numVariables;
        advance;
        endOfType;
        do {
            ++numVariables;
            const variable = open(Node.Kind.variable);
            const identifier = name;
            if (_token == Token.Kind.parenOpen)
                missing("a function in a function");
            add(Node.Kind.basicType, type, 0, typePosition);
            if (accept(Token.Kind.assign)) {
                if (_token == Keyword.void_) {
                    advance;
                    _syntax.nodes[variable].kind = Node.Kind.uninitialized;
                } else
                    // The initializer does not see the variable.
                    assignment;
            } else
                absent;
            _syntax.nodes[variable].small =
                cast(ushort) declareName(identifier);
            close(variable);
        } while (accept(Token.Kind.comma));
        if (numVariables > 1) {
            // One statement of the source is one node.
            wrap(first, Node.Kind.compound);
            close(first);
        }
        expect(Token.Kind.semicolon);
    }

    private void absent() {
        add(Node.Kind.absent, 0, 0, _token.start);
    }

    private void ifStatement() {
        const if_ = open(Node.Kind.if_);
        advance;
        condition;
        scopedStatement;
        if (accept(Keyword.else_))
            scopedStatement;
        else
            absent;
        close(if_);
    }

    private void condition() {
        expect(Token.Kind.parenOpen);
        if (basicTypeOf(_token) != noType || _token == Keyword.auto_
                || _token == Keyword.const_ || _token == Keyword.immutable_
                || _token == Keyword.scope_)
            missing("a variable in a condition");
        expression;
        expect(Token.Kind.parenClose);
    }

    private void whileStatement() {
        const while_ = open(Node.Kind.while_);
        advance;
        condition;
        scopedStatement;
        close(while_);
    }

    private void doStatement() {
        const do_ = open(Node.Kind.do_);
        advance;
        scopedStatement;
        if (!accept(Keyword.while_))
            fail;
        condition;
        expect(Token.Kind.semicolon);
        close(do_);
    }

    private void forStatement() {
        const for_ = open(Node.Kind.for_);
        const outer = _variables.length;
        advance;
        expect(Token.Kind.parenOpen);
        if (accept(Token.Kind.semicolon))
            absent;
        else
            statement(Semicolon.refused);
        if (_token == Token.Kind.semicolon)
            absent;
        else
            expression;
        expect(Token.Kind.semicolon);
        if (_token == Token.Kind.parenClose)
            absent;
        else
            expression;
        expect(Token.Kind.parenClose);
        scopedStatement;
        _variables.truncate(outer);
        close(for_);
    }

    private void returnStatement() {
        const return_ = open(Node.Kind.return_);
        advance;
        if (_token == Token.Kind.semicolon)
            absent;
        else
            expression;
        expect(Token.Kind.semicolon);
        close(return_);
    }

    private void jumpStatement(in Node.Kind kind) {
        add(kind, 0, 0, _token.start);
        advance;
        if (_token.isName)
            missing("a jump to a label");
        expect(Token.Kind.semicolon);
    }

    private void expressionStatement() {
        const statement = open(Node.Kind.expression);
        const isLoneName = _token.isName;
        const first = nextNode;
        expression;
        if (isLoneName && nextNode == first + 1) {
            if (_token.isName)
                missing("a declaration with a type that is not a basic type");
            if (_token == Token.Kind.colon)
                missing("a label");
        }
        expect(Token.Kind.semicolon);
        close(statement);
    }

    // Expressions, from the weakest operator to the strongest. Each function
    // adds the nodes of one expression.

    private void expression() {
        const first = nextNode;
        assignment;
        while (_token == Token.Kind.comma) {
            wrap(first, Node.Kind.comma);
            advance;
            assignment;
            close(first);
        }
    }

    private void assignment() {
        const first = nextNode;
        const isBareConditional = conditional;
        const operator = assignmentOf(_token.kind);
        if (operator == noOperator) {
            if (_token == Token.Kind.concatenateAssign
                    || _token == Token.Kind.powerAssign
                    || _token == Token.Kind.arrow
                    || _token == Token.Kind.range)
                missingAtToken;
            return;
        }
        // `a ? b : c = d` needs parentheses.
        if (isBareConditional)
            return fail;
        wrap(first, Node.Kind.assign, operator);
        advance;
        assignment;
        close(first);
    }

    // Returns whether the expression is a `?:` that is not in parentheses.
    private bool conditional() {
        const first = nextNode;
        logicalOr;
        if (_token != Token.Kind.question)
            return false;
        wrap(first, Node.Kind.conditional);
        advance;
        expression;
        expect(Token.Kind.colon);
        conditional;
        close(first);
        return true;
    }

    private void logicalOr() {
        const first = nextNode;
        logicalAnd;
        while (_token == Token.Kind.orOr) {
            wrap(first, Node.Kind.orOr);
            advance;
            logicalAnd;
            close(first);
        }
    }

    private void logicalAnd() {
        const first = nextNode;
        bitwise(Token.Kind.pipe);
        while (_token == Token.Kind.andAnd) {
            wrap(first, Node.Kind.andAnd);
            advance;
            bitwise(Token.Kind.pipe);
            close(first);
        }
    }

    // `|`, `^` and `&`, of which each binds more strongly than the one before
    // it. A comparison that is an operand of one needs parentheses. Returns
    // whether the expression is a comparison that is not in parentheses.
    private bool bitwise(in Token.Kind kind) {
        bool operand() {
            return kind == Token.Kind.ampersand
                ? comparison
                : bitwise(kind == Token.Kind.pipe
                    ? Token.Kind.caret : Token.Kind.ampersand);
        }

        const first = nextNode;
        bool isBareComparison = operand;
        if (_token != kind)
            return isBareComparison;
        while (_token == kind) {
            wrap(first, Node.Kind.binary, operatorOf(kind));
            advance;
            isBareComparison = operand || isBareComparison;
            close(first);
        }
        if (isBareComparison)
            fail;
        return false;
    }

    // Returns whether the expression is a comparison that is not in
    // parentheses. A second comparison is not part of it.
    private bool comparison() {
        const first = nextNode;
        binary(shifts);
        if (_token == Keyword.is_ || _token == Keyword.in_
                || _token == Token.Kind.bang)
            missingAtToken;
        if (_token.kind < Token.Kind.lessThan
                || _token.kind > Token.Kind.notEqual)
            return false;
        wrap(first, Node.Kind.binary, operatorOf(_token.kind));
        advance;
        binary(shifts);
        close(first);
        return true;
    }

    // The levels of the operators that associate to the left with no other
    // rule: `<<`, then `+`, then `*`.
    private enum shifts = 0;
    private enum sums = 1;
    private enum products = 2;

    private static bool isOfLevel(in Token.Kind kind, in uint level) {
        with (Token.Kind) final switch (level) {
            case shifts:
                return kind == shiftLeft || kind == shiftRight
                    || kind == unsignedShiftRight;
            case sums:
                return kind == plus || kind == minus;
            case products:
                return kind == star || kind == slash || kind == percent;
        }
    }

    private void binary(in uint level) {
        const first = nextNode;
        void readOperand() {
            if (level == products)
                unary;
            else
                binary(level + 1);
        }
        readOperand;
        while (isOfLevel(_token.kind, level)) {
            wrap(first, Node.Kind.binary, operatorOf(_token.kind));
            advance;
            readOperand;
            close(first);
        }
        if (level == sums && _token == Token.Kind.tilde)
            missingAtToken;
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
        if (type == noType) {
            if (_validity == Validity.valid)
                missing("a cast to a type that is not a basic type");
            return;
        }
        typeNode(type);
        expect(Token.Kind.parenClose);
        unary;
        close(cast_);
    }

    private void prefix(in Node.Kind kind, in Operator operator) {
        const parent = open(kind, operator);
        advance;
        unary;
        close(parent);
    }

    private void postfix() {
        const first = nextNode;
        primary;
        while (true) {
            with (Token.Kind) switch (_token.kind) {
                case increment, decrement:
                    wrap(first, Node.Kind.postfixStep,
                        _token == increment
                            ? Operator.add : Operator.subtract);
                    advance;
                    close(first);
                    break;
                case parenOpen:
                    wrap(first, Node.Kind.call);
                    arguments;
                    close(first);
                    break;
                case dot, bracketOpen, power:
                    missingAtToken;
                case bang:
                    missing("`!` after an expression");
                default:
                    return;
            }
        }
    }

    private void arguments() {
        advance;
        while (_token != Token.Kind.parenClose) {
            assignment;
            if (_token == Token.Kind.colon)
                missing("a named argument");
            if (_token != Token.Kind.parenClose)
                expect(Token.Kind.comma);
            if (_validity == Validity.invalid)
                return;
        }
        advance;
    }

    private void primary() {
        const position = _token.start;
        with (Token.Kind) switch (_token.kind) {
            case integer:
                add(Node.Kind.integer, _token.type,
                    _syntax.literals.put(_token.value), position);
                return advance;

            case parenOpen: {
                advance;
                if (basicTypeOf(_token) != noType)
                    missing("a type in an expression");
                if (_token == Token.Kind.parenClose)
                    missing("a function literal");
                const start = nextNode;
                expression;
                if (_syntax.nodes.length > start
                        && _syntax.nodes[start].kind == Node.Kind.comma)
                    _syntax.source.notImplemented(
                        position, "a comma expression in parentheses");
                expect(Token.Kind.parenClose);
                if (_token == arrow || _token == braceOpen)
                    missing("a function literal");
                return;
            }

            case identifier:
                if (_token.isKeyword)
                    return keywordExpression;
                const number = _token.identifier;
                const slot = slotOf(number);
                if (slot == noSlot)
                    add(Node.Kind.name, 0, _syntax.nameOf(number), position);
                else
                    add(Node.Kind.local, 0, slot, position);
                return advance;

            case foreignIdentifier, floating, character, string_,
                bracketOpen, braceOpen, dollar, dot, star, ampersand:
                missingAtToken;

            default:
                return fail;
        }
    }

    private void keywordExpression() {
        const isTrue = _token == Keyword.true_;
        if (isTrue || _token == Keyword.false_) {
            add(Node.Kind.boolean, 0, isTrue, _token.start);
            return advance;
        }
        with (Keyword) switch (_token.identifier) {
            // No expression starts with these.
            case if_, else_, while_, do_, for_, return_, break_, continue_:
                return fail;
            default:
                missingAtToken;
        }
    }
}


private enum uint noType = uint.max;

// The `BasicType` that the keyword `token` names, or `noType`.
private uint basicTypeOf(in Token token) @safe {
    if (!token.isKeyword)
        return noType;
    with (Keyword) switch (token.identifier) {
        case void_: return BasicType.void_;
        case bool_: return BasicType.bool_;
        case byte_: return BasicType.byte_;
        case ubyte_: return BasicType.ubyte_;
        case short_: return BasicType.short_;
        case ushort_: return BasicType.ushort_;
        case int_: return BasicType.int_;
        case uint_: return BasicType.uint_;
        case long_: return BasicType.long_;
        case ulong_: return BasicType.ulong_;
        default: return noType;
    }
}


private enum uint noOperator = uint.max;

// The `Operator` of the assignment `kind`, or `noOperator`.
private uint assignmentOf(in Token.Kind kind) @safe @nogc nothrow pure {
    with (Token.Kind) switch (kind) {
        case assign: return Operator.none;
        case addAssign: return Operator.add;
        case subtractAssign: return Operator.subtract;
        case multiplyAssign: return Operator.multiply;
        case divideAssign: return Operator.divide;
        case moduloAssign: return Operator.modulo;
        case bitAndAssign: return Operator.bitAnd;
        case bitOrAssign: return Operator.bitOr;
        case bitXorAssign: return Operator.bitXor;
        case shiftLeftAssign: return Operator.shiftLeft;
        case shiftRightAssign: return Operator.shiftRight;
        case unsignedShiftRightAssign: return Operator.unsignedShiftRight;
        default: return noOperator;
    }
}


// The `Operator` of two operands that `kind` is, or `noOperator`.
private uint operatorOf(in Token.Kind kind) @safe @nogc nothrow pure {
    with (Token.Kind) switch (kind) {
        case plus: return Operator.add;
        case minus: return Operator.subtract;
        case star: return Operator.multiply;
        case slash: return Operator.divide;
        case percent: return Operator.modulo;
        case ampersand: return Operator.bitAnd;
        case pipe: return Operator.bitOr;
        case caret: return Operator.bitXor;
        case shiftLeft: return Operator.shiftLeft;
        case shiftRight: return Operator.shiftRight;
        case unsignedShiftRight: return Operator.unsignedShiftRight;
        case lessThan: return Operator.lessThan;
        case lessOrEqual: return Operator.lessOrEqual;
        case greaterThan: return Operator.greaterThan;
        case greaterOrEqual: return Operator.greaterOrEqual;
        case equal: return Operator.equal;
        case notEqual: return Operator.notEqual;
        default: return noOperator;
    }
}
