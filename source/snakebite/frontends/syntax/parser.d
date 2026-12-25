module snakebite.frontends.syntax.parser;


private:


import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.nodewriter: NodeWriter;
import snakebite.frontends.syntax.numbers:
    BlockIndex, IdentifierNumber, LocalIndex, MemberSlot, NameIndex,
    NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Block, Declaration, isOfFunctions, Node, Operator, Qualifiers,
    Representation, Template, TemplateName;
import snakebite.frontends.syntax.templatescope: TemplateScope;
import snakebite.frontends.syntax.token: Keyword, Token;
import snakebite.frontends.syntax.tokenreader: TokenReader;
import std.typecons: Nullable;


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


// Reads the text of one module.
package(snakebite.frontends) struct Parser {
    @safe:

    import snakebite.frontends.syntax.compiletime:
        isExpression, traitsExpression;
    import snakebite.frontends.syntax.templates: addName, functionLiteral;
    import snakebite.frontends.syntax.types:
        basicPart, basicSuffixes, basicTypeOf, bracketSuffix, dotSuffix,
        instanceSuffix, pointerSuffix, qualifierOf, startsType;

    private Representation* _syntax;
    private Identifiers* _identifiers;
    private NodeWriter _nodes;
    private TokenReader _tokens;
    private PossibleType _possibleType;

    // The names of the templates that the text is in.
    private TemplateScope _templates;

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
        _localOf = typeof(_localOf)(identifiers.capacity);
        _tokens = TokenReader(syntax, identifiers);
    }

    // What the modules of this package that read a part of the text use.

    package ref inout(TokenReader) tokens() inout return {
        return _tokens;
    }
    alias tokens this;

    // The names of the templates that the text is in: see `TemplateScope`.

    package bool isInTemplate() const {
        return _templates.isInTemplate;
    }

    package TemplateScope.Position templatePosition() const {
        return _templates.position;
    }

    // The template that the text is in.
    package ref const(Template) ownTemplate() const return {
        return _syntax.template_(templatePosition.template_);
    }

    // Goes out of each template, and into `template_` if it is not none.
    package void moveIntoTemplate(in TemplateIndex template_) {
        _templates.moveInto(_syntax, template_);
    }

    package TemplateScope.Position enterTemplate(in TemplateIndex template_) {
        return _templates.start(template_);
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
    ) const {
        return _templates.find(identifier);
    }

    package IdentifierNumber identifierOf(in MemberSlot slot) const {
        return _templates.identifierOf(slot);
    }

    package IdentifierNumber identifierOf(in NameIndex name) const {
        return _syntax.identifierOf(name);
    }

    package MemberSlot addSlot(in IdentifierNumber identifier) {
        return _templates.add(identifier);
    }

    package void hideSlot(in MemberSlot slot) {
        _templates.hide(slot);
    }

    package bool isInTrial() const {
        return _isInTrial;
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

    // Reads the declaration that starts with the token with `read`, which has a
    // lexer of its own.
    package void readWith(alias read)() {
        // `auto`: `read` moves it.
        auto lexer = lexerAfterToken;
        lexer.moveTo(token.start);
        if (read(_syntax, lexer) == Validity.invalid)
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
        return validity;
    }

    // Reads the function body `block` of the module.
    package(snakebite.frontends) Validity parseBody(in BlockIndex block) {
        hideVariablesAfter(0);
        _numLocals = 0;
        functionBody(block);
        return validity;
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
            missing(text(isType(token) ? "the type `" : "`", spelling, "`"));
        with (Token.Kind) switch (token.kind) {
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
    package NodeIndex open(
        in Node.Kind kind,
        in Operator operator = Operator.none,
    ) {
        return _nodes.add(Node.ofKind(kind, operator), token.start);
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
        while (token != Token.Kind.end)
            if (!accept(Token.Kind.semicolon))
                moduleMember;
    }

    // Adds the node of the name at the position; returns the name.
    package NameIndex declaredName() {
        const position = token.start;
        const name = _syntax.nameOf(identifier);
        _nodes.add(Node.ofName(name), position);
        return name;
    }

    // Goes over an identifier that the source declares or refers to; returns
    // its number.
    package IdentifierNumber identifier() {
        if (token == Token.Kind.foreignIdentifier)
            missingAtToken("an identifier");
        const number = token.identifier;
        if (token.isName)
            advance;
        else
            fail;
        return number;
    }

    private void moduleMember() {
        import snakebite.frontends.syntax.declarations: moduleDeclaration;

        const position = token.start;
        if (moduleDeclaration(this))
            return;
        const type = functionTypeOf(token);
        if (type.isNull) {
            // Only these can start a declaration.
            with (Token.Kind) switch (token.kind) {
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
        if (isInvalid)
            return;
        with (Token.Kind) switch (token.kind) {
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
        if (isInvalid)
            return;
        with (Token.Kind) switch (token.kind) {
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

        const start = token.end;
        skipBlock;
        if (isInvalid)
            return;
        const body_ = _syntax.addBlock(Block(start, function_));
        _nodes.add(Node.ofBlock(body_), start);
        _nodes.close(function_);

        const declaration = Declaration(
            name: name,
            start: position,
            node: function_,
        );
        _syntax.declare(declaration);
    }

    private void parameters() {
        expect(Token.Kind.parenOpen);
        while (token != Token.Kind.parenClose) {
            const position = token.start;
            const type = functionTypeOf(token);
            if (type.isNull) {
                with (Token.Kind) switch (token.kind) {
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
            const name = token.isName
                ? _syntax.nameOf(identifier)
                : NameIndex.init;
            _nodes.add(Node.ofParameter(type.get, name), position);
            if (token == Token.Kind.assign)
                missing("a default argument");
            if (token == Token.Kind.ellipsis
                    || token == Token.Kind.foreignIdentifier)
                missingAtToken(variadic);
            if (token != Token.Kind.parenClose)
                expect(Token.Kind.comma);
            if (isInvalid)
                return;
        }
        advance;
    }

    private enum unknownType =
        "a declaration with a type that is not a basic type";
    private enum variadic = "a variadic function";

    // Adds the node of `type`, whose keyword is at the position.
    private void typeNode(in BasicType type) {
        _nodes.add(Node.ofType(type), token.start);
        advance;
        endOfType;
    }

    // The type ends here, unless a suffix makes another type of it.
    private void endOfType() {
        with (Token.Kind) switch (token.kind) {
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
        if (token == Keyword.function_ || token == Keyword.delegate_)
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
        moveTo(block.textStart);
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
        if (isInvalid)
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
        while (token != Token.Kind.braceClose && token != Token.Kind.end)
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
        if (token == Token.Kind.semicolon) {
            if (place == Place.inStatement)
                return fail;
            const empty = open(Node.Kind.compound);
            advance;
            return _nodes.close(empty);
        }
        if (token == Token.Kind.braceOpen)
            return compoundStatement(Visibility.inBlock);
        if (!token.isKeyword)
            return expressionStatement;

        with (Keyword) switch (token.keyword) {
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
        const type = functionTypeOf(token);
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
        const typePosition = token.start;
        advance;
        endOfType;
        do
            variable(type, typePosition);
        while (accept(Token.Kind.comma));
        expect(Token.Kind.semicolon);
    }

    private void variable(in BasicType type, in uint typePosition) {
        const position = token.start;
        const number = identifier;
        if (token == Token.Kind.parenOpen)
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
            if (_isElseAwaited && token != Keyword.else_)
                fail;
        } else
            absent;
        _nodes.close(if_);
    }

    private void condition() {
        expect(Token.Kind.parenOpen);
        if (!functionTypeOf(token).isNull || token == Keyword.auto_
                || token == Keyword.const_ || token == Keyword.immutable_
                || token == Keyword.scope_)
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
        hideVariablesAfter(numOuter);
        _nodes.close(for_);
    }

    // The first statement of a `for`. The loop can use what it declares, also
    // when it is a block.
    private void initializer() {
        if (token == Token.Kind.semicolon) {
            absent;
            return advance;
        }
        const isElseAwaited = _isElseAwaited;
        _isElseAwaited = false;
        if (token == Token.Kind.braceOpen)
            compoundStatement(Visibility.afterBlock);
        else
            nested!statement(Place.inStatement);
        _isElseAwaited = isElseAwaited;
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

    private void jumpStatement(in Node.Kind kind) {
        open(kind);
        advance;
        if (token.isName || token == Token.Kind.foreignIdentifier)
            missing("a jump to a label");
        expect(Token.Kind.semicolon);
    }

    private void expressionStatement() {
        const statement = open(Node.Kind.expression);
        const isName = token.isName;
        const first = _nodes.next;
        fullExpression!expression;
        const isLoneName = isName && _nodes.next.value == first.value + 1;
        if (isLoneName && token == Token.Kind.colon)
            missing("a label");
        expect(Token.Kind.semicolon);
        _nodes.close(statement);
    }

    // Expressions, from the weakest operator to the strongest. Each function
    // adds the nodes of one expression.

    // Reads an expression or a type with `read`. The nodes of one that is a
    // part of no other one get their places at its end.
    private void fullExpression(alias read, bool canBeType = false)() {
        const outer = _possibleType;
        scope(exit) _possibleType = outer;
        _possibleType =
            canBeType ? PossibleType(_nodes.next) : PossibleType.init;
        if (_isInExpression) {
            nested!read;
            return;
        }
        _isInExpression = true;
        _nodes.startExpression;
        read;
        if (!isInvalid)
            _nodes.endExpression;
        _isInExpression = false;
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
                case concatenateAssign: missing("the operator `~=`");
                case powerAssign: missing("the operator `^^=`");
                case arrow: missing(functionLiteralText);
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
            const operator = operatorOf(token.kind);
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
                    postfixes(
                        first,
                        /*isAfterName*/ false,
                        /*isInParentheses*/ false,
                    );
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
        if (token == Keyword.is_)
            missing("the operator `is`");
        if (token == Keyword.in_)
            missing("the operator `in`");
        if (token == Token.Kind.bang)
            missing("the operator `!is` or `!in`");
        return isComparison;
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
        const type = functionTypeOf(token);
        if (type.isNull) {
            if (!isInvalid)
                missing("a cast to a type that is not a basic type");
            return;
        }
        typeNode(type.get);
        expect(Token.Kind.parenClose);
        nested!unary;
        _nodes.close(cast_);
        noteExpression(cast_);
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
        const isName = token.isName || token == Token.Kind.dot;
        const isInParentheses = token == Token.Kind.parenOpen;
        const isExpression = isInParentheses || startsNoType(token);
        const isTypeOrName = primary == Primary.typeOrFreeName;
        if (isExpression)
            noteExpression(first);
        postfixes(first, isName, isInParentheses);
        if (isTypeOrName && token.isName)
            missing("a declaration with a type that is not a basic type");
    }

    // What follows the expression or the type whose nodes start at `first`.
    // `isAfterName` says whether it ends with a name: only then can a `!` with
    // arguments follow. `isInParentheses` says whether it is in parentheses.
    package void postfixes(
        in NodeIndex first,
        bool isAfterName,
        bool isInParentheses,
    ) {
        while (true) {
            with (Token.Kind) switch (token.kind) {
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
                    noteExpression(first);
                    break;
                case dot:
                    failIfType(first);
                    dotSuffix(this, first);
                    isAfterName = true;
                    isInParentheses = false;
                    continue;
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
                    if (!isAfterName)
                        return fail;
                    instanceSuffix(this, first);
                    break;
                }
                case power:
                    missing("the operator `^^`");
                default:
                    if (token == Keyword.function_
                            || token == Keyword.delegate_)
                        missing("the type of a function");
                    return;
            }
            isAfterName = false;
            isInParentheses = false;
        }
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

    private void arguments() {
        advance;
        while (token != Token.Kind.parenClose) {
            nested!assignment;
            if (token == Token.Kind.colon)
                missing("a named argument");
            if (token != Token.Kind.parenClose)
                expect(Token.Kind.comma);
            if (isInvalid)
                return;
        }
        advance;
    }

    // The name or the `__traits()` at the start of a type.
    package void primaryOfType() {
        primary;
    }

    // The argument of a template that is not in parentheses is one token.
    package void singleArgument() {
        const isLonger = token == Keyword.typeof_
            || token == Keyword.__traits_ || token == Token.Kind.dot
            || token == Token.Kind.bracketOpen
            || (token.isKeyword && qualifierOf(token) != Qualifiers.none);
        if (isLonger)
            fail;
        else if (token.isKeyword && startsType(token))
            basicPart(this);
        else
            primary;
    }

    private enum Primary {
        // A type, or a name that is not a parameter or a variable of the
        // function: it can be the start of a declaration.
        typeOrFreeName,
        other,
    }

    private Primary primary() {
        const position = token.start;
        final switch (token.kind) with (Token.Kind) {
            case integer:
                const literal = _syntax.addLiteral(token.value);
                _nodes.add(Node.ofInteger(token.type, literal), position);
                advance;
                return Primary.other;

            case parenOpen:
                parentheses;
                return Primary.other;

            case identifier:
                if (token.isKeyword)
                    return keywordExpression;
                if (isInTemplate) {
                    const number = token.identifier;
                    advance;
                    addName(this, number, position);
                    return Primary.other;
                }
                const local = localOf(token.identifier);
                if (local.isNone) {
                    declaredName;
                    return Primary.typeOrFreeName;
                }
                _nodes.add(Node.ofLocal(local), position);
                advance;
                return Primary.other;

            case floating, character, string_:
                addLeaf(Node.Kind.otherLiteral);
                return Primary.other;

            case dollar:
                addLeaf(Node.Kind.dollar);
                return Primary.other;

            case dot: {
                const scope_ = open(Node.Kind.moduleScope);
                advance;
                plainName;
                _nodes.close(scope_);
                return Primary.other;
            }

            case bracketOpen:
                arrayLiteral;
                return Primary.other;

            case braceOpen:
                if (!isInTemplate)
                    missing(functionLiteralText);
                functionLiteral(this);
                return Primary.other;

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
                return Primary.other;
        }
    }

    private void addLeaf(in Node.Kind kind) {
        _nodes.add(Node.ofKind(kind), token.start);
        advance;
    }

    // Adds the node of the name at the position, for which no scope is
    // searched; returns the name.
    package NameIndex plainName() {
        const position = token.start;
        const name = _syntax.nameOf(identifier);
        _nodes.add(Node.ofPlainName(name), position);
        return name;
    }

    private void parentheses() {
        const position = token.start;
        // `(T*).init`.
        const outer = _possibleType;
        scope(exit) _possibleType = outer;
        _possibleType = PossibleType(_nodes.next, /*isInParentheses*/ true);
        advance;
        if (token == Token.Kind.parenClose)
            missing(functionLiteralText);
        const isComma = nested!expression;
        // `(T value) => value`: what came before is the type of a parameter.
        if (token.isName || token == Token.Kind.ellipsis)
            missing(functionLiteralText);
        expect(Token.Kind.parenClose);
        if (isInvalid)
            return;
        if (isComma)
            _syntax.notImplementedAt(
                position,
                "a comma expression in parentheses",
            );
        if (token == Token.Kind.arrow || token == Token.Kind.braceOpen
                || token == Token.Kind.at_ || token == Keyword.pure_
                || token == Keyword.nothrow_)
            missing(functionLiteralText);
        if (_possibleType._isType && token == Token.Kind.parenOpen)
            missing("a call of a type in parentheses");
        const isStep = token == Token.Kind.increment
            || token == Token.Kind.decrement;
        if (_possibleType._isType && isStep)
            missing("a `++` or a `--` after a type");
        if (_possibleType._isType && token != Token.Kind.dot)
            failAtPointer(_possibleType._canBeProduct);
    }

    private enum functionLiteralText = "a function literal";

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

    // The name of a property comes after `int[a]` or a type like it, whose nodes
    // start at `first`. dmd takes `int[a].name` as a type when there is nothing
    // else in a text that can be a type or an expression, and no type has this
    // form.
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

    private Primary keywordExpression() {
        with (Keyword) switch (token.keyword) {
            case true_, false_:
                _nodes.add(Node.ofBoolean(token == Keyword.true_), token.start);
                advance;
                return Primary.other;
            // No expression starts with these.
            case if_, else_, while_, do_, for_, return_, break_, continue_:
                fail;
                return Primary.other;
            case null_:
                addLeaf(Node.Kind.null_);
                return Primary.other;
            case is_:
                isExpression(this);
                return Primary.other;
            case __traits_:
                traitsExpression(this);
                return Primary.other;
            default:
                if (!startsType(token))
                    missingAtToken("an expression");
                const isQualified = qualifierOf(token) != Qualifiers.none;
                const isBasic = !basicTypeOf(token).isNull;
                const first = _nodes.next;
                basicPart(this);
                // D reads `int * a` as a type and a name.
                const endsWithIndex = isBasic && basicSuffixes(this, first);
                if (endsWithIndex && token == Token.Kind.dot)
                    propertyAfterIndex(first);
                // `const(T).init` or `const(T)(a)`.
                const isPart = token == Token.Kind.dot
                    || token == Token.Kind.parenOpen;
                if (isQualified && !isPart)
                    noteType(first);
                return Primary.typeOrFreeName;
        }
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
                || token == Keyword.true_ || token == Keyword.false_;
        default:
            return false;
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


// The type that `token` names, when it is the keyword of one that the rules
// for functions have.
private imported!"std.typecons".Nullable!BasicType functionTypeOf(
    in Token token,
) @safe @nogc nothrow pure {
    import snakebite.frontends.syntax.types: basicTypeOf;
    import std.typecons: Nullable;

    const type = basicTypeOf(token);
    return !type.isNull && type.get.isOfFunctions
        ? type
        : Nullable!BasicType.init;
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
