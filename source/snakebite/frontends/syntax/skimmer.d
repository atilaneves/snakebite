module snakebite.frontends.syntax.skimmer;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.lexer: Lexer;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, IdentifierNumber, ImportIndex;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation:
    Condition, Declaration, Import, Representation, Visibility;
import snakebite.frontends.syntax.token: Keyword, Token;


// Skims the module of `syntax`, a module that the program imports. `syntax`
// gets the name and the place of each declaration, and the imports. Nothing
// else of the declarations is read: a block that makes a scope of its own,
// such as the body of a template, is only passed over.
//
// The files of the compiler are the only modules that a program can import, so
// nothing looks here for the characters that the parser stops at.
package(snakebite.frontends) Validity skim(
    Representation* syntax,
    Identifiers* identifiers,
) @safe {
    import snakebite.frontends.syntax.parser: addModuleBlock;

    addModuleBlock(*syntax);
    // `auto`: it goes over the text.
    auto skimmer = Skimmer(syntax, Lexer(syntax.source, identifiers));
    skimmer.advance;
    skimmer.declarations(Skimmer.Context.init, Token.Kind.end);
    return skimmer._validity;
}


// Moves `lexer` from the start of a declaration to the byte after it.
package Validity skipDeclaration(Representation* syntax, ref Lexer lexer)
    @safe
{
    // `auto`: it goes over the text.
    auto skimmer = Skimmer(syntax, lexer);
    skimmer._isDiscarded = true;
    return skimmer.readOne(lexer);
}


// Reads the import declaration at the start of the text of `lexer`, and moves
// `lexer` after it. The names that it binds are declared in the module.
package Validity readImport(Representation* syntax, ref Lexer lexer) @safe {
    // `auto`: it goes over the text.
    auto skimmer = Skimmer(syntax, lexer);
    return skimmer.readOne(lexer);
}


// As `readImport`, for an import in a template. The names that it binds are
// the last ones of `Representation.declarations`, but not names of the module.
package Validity readLocalImport(Representation* syntax, ref Lexer lexer)
    @safe
{
    // `auto`: it goes over the text.
    auto skimmer = Skimmer(syntax, lexer);
    skimmer._isLocal = true;
    return skimmer.readOne(lexer);
}


private struct Skimmer {
    @safe:

    private Representation* _syntax;
    private Lexer _lexer;
    private Token _token;
    // The byte after the token before `_token`.
    private uint _previousEnd;
    private Validity _validity = Validity.valid;
    // Whether the text is in a branch of a `version` that is not taken.
    private bool _isDiscarded;
    // Whether the text is in a template: its names are not of the module.
    private bool _isLocal;

    // What the text around a declaration says of it.
    private static struct Context {
        private Visibility visibility;
        private ConditionIndex condition;
        // An import is private unless the source says `public`.
        private bool isPublicImport;
        // Whether there is an attribute that is not a visibility.
        private bool hasAttributes;
    }

    private this(Representation* syntax, Lexer lexer) {
        _syntax = syntax;
        _lexer = lexer;
    }

    // Reads the declaration at the start of the text, and moves `lexer` after
    // it.
    private Validity readOne(ref Lexer lexer) {
        advance;
        Context context;
        declaration(context);
        lexer.moveTo(_previousEnd);
        return _validity;
    }

    private void advance() {
        _previousEnd = _token.end;
        if (_validity == Validity.invalid)
            return;
        _token = _lexer.next;
        if (_token == Token.Kind.malformed)
            failInLexer;
    }

    // As in the parser: the lexer found an error, or something that it does
    // not have.
    private void failInLexer() {
        if (_lexer.missing !is null)
            _syntax.notImplementedAt(_token.start, _lexer.missing);
        fail;
    }

    // As in the parser, each token after an error is the end of the text.
    private void fail() {
        _validity = Validity.invalid;
        _token = Token(Token.Kind.end, _token.start, _token.start);
    }

    private bool accept(Wanted)(in Wanted wanted) {
        if (_token != wanted)
            return false;
        advance;
        return true;
    }

    private void expect(in Token.Kind kind) {
        if (!accept(kind))
            fail;
    }

    // Moves after the block whose `{` is the token.
    private void skipBlock() {
        if (_lexer.skipBlock(_token.end).isNull)
            return failInLexer;
        _token.end = _lexer.position;
        advance;
    }

    // Moves after the parentheses that the token opens.
    private void skipParentheses() {
        size_t depth;
        do {
            if (_token == Token.Kind.parenOpen)
                ++depth;
            else if (_token == Token.Kind.parenClose)
                --depth;
            else if (_token == Token.Kind.braceOpen) {
                skipBlock;
                continue;
            } else if (_token == Token.Kind.end)
                return fail;
            advance;
        } while (depth != 0);
    }

    private void skipOptionalParentheses() {
        if (_token == Token.Kind.parenOpen)
            skipParentheses;
    }

    // The declarations up to the token `end`, which stays the token.
    private void declarations(Context context, in Token.Kind end) {
        while (_token != end) {
            if (_token == Token.Kind.end || _token == Token.Kind.braceClose)
                return fail;
            declaration(context);
        }
    }

    // One declaration. An attribute with `:` after it changes `context`.
    private void declaration(ref Context context) {
        // A function starts with its attributes.
        const functionStart = _token.start;
        // `auto`: the attributes of the declaration change it.
        auto own = context;
        // Those of the text around it are not a part of its text.
        own.hasAttributes = false;
        while (true) {
            const attribute = _token;
            if (!acceptAttribute(own))
                break;
            if (accept(Token.Kind.colon)) {
                context.visibility = own.visibility;
                context.isPublicImport = own.isPublicImport;
                context.hasAttributes =
                    context.hasAttributes || own.hasAttributes;
                return;
            }
            // `static` is an attribute too, but not of a declaration that
            // the compile runs.
            if (attribute == Keyword.static_ && _token == Keyword.if_)
                return staticIf(own);
            if (attribute == Keyword.static_ && (_token == Keyword.foreach_
                    || _token == Keyword.foreach_reverse_)) {
                hideNames;
                advance;
                skipParentheses;
                return skipped(own);
            }
            if (_token == Token.Kind.semicolon)
                return advance;
        }
        if (_token == Token.Kind.braceOpen) {
            own.hasAttributes = context.hasAttributes || own.hasAttributes;
            return block(own);
        }
        own.hasAttributes = context.hasAttributes;
        if (!_token.isKeyword)
            return functionOrVariables(own, functionStart);

        const start = _token.start;
        with (Keyword) switch (_token.keyword) {
            case import_:
                return importDeclaration(own);
            case version_:
                return versionDeclaration(own);
            case debug_:
                advance;
                skipOptionalParentheses;
                if (accept(Token.Kind.assign))
                    return skipTo(Token.Kind.semicolon);
                return branches(own, /*isTaken*/ false);
            case alias_:
                return aliasDeclaration(own);
            case enum_:
                return enumDeclaration(own);
            case mixin_:
                advance;
                if (_token == template_)
                    return named(own, start);
                hideNames;
                return skipTo(Token.Kind.semicolon);
            case template_, struct_, class_, union_, interface_:
                return named(own, start);
            case unittest_:
                advance;
                return _token == Token.Kind.braceOpen ? skipBlock : fail;
            default:
                return functionOrVariables(own, functionStart);
        }
    }

    // The declaration can declare names that nothing knows.
    private void hideNames() {
        if (!_isDiscarded)
            _syntax.hasHiddenNames = true;
    }

    // Accepts an attribute, which is not the start of a type.
    private bool acceptAttribute(ref Context context) {
        if (accept(Token.Kind.at_)) {
            // `@name`, `@name(...)`, `@name!(...)(...)` or `@(...)`.
            if (_token.kind == Token.Kind.identifier)
                advance;
            while (accept(Token.Kind.dot))
                advance;
            if (accept(Token.Kind.bang) && _token != Token.Kind.parenOpen)
                advance;
            while (_token == Token.Kind.parenOpen)
                skipParentheses;
            context.hasAttributes = true;
            return true;
        }
        if (!_token.isKeyword)
            return false;
        with (Keyword) switch (_token.keyword) {
            case public_, export_:
                context.visibility = Visibility.public_;
                context.isPublicImport = true;
                advance;
                return true;
            case private_, protected_:
                context.visibility = Visibility.private_;
                context.isPublicImport = false;
                advance;
                return true;
            case package_:
                advance;
                context.visibility = _token == Token.Kind.parenOpen
                    ? Visibility.namedPackage
                    : Visibility.package_;
                context.isPublicImport = false;
                skipOptionalParentheses;
                return true;
            case extern_, align_, deprecated_, pragma_:
                advance;
                skipOptionalParentheses;
                context.hasAttributes = true;
                return true;
            case const_, immutable_, shared_, inout_: {
                // With parentheses it is a type.
                const start = _token;
                const end = _lexer.position;
                advance;
                if (_token != Token.Kind.parenOpen) {
                    context.hasAttributes = true;
                    return true;
                }
                _token = start;
                _lexer.moveTo(end);
                return false;
            }
            case static_, final_, abstract_, override_, synchronized_, auto_,
                scope_, ref_, pure_, nothrow_, __gshared_:
                advance;
                context.hasAttributes = true;
                return true;
            default:
                return false;
        }
    }

    private void block(Context context) {
        advance;
        declarations(context, Token.Kind.braceClose);
        expect(Token.Kind.braceClose);
    }

    private void blockOrDeclaration(Context context) {
        if (_token == Token.Kind.braceOpen)
            block(context);
        else if (!accept(Token.Kind.colon))
            declaration(context);
        else
            declarations(context, Token.Kind.end);
    }

    // A block or a declaration that the module does not have.
    private void skipped(Context context) {
        if (_token == Token.Kind.braceOpen)
            return skipBlock;
        const outer = _isDiscarded;
        _isDiscarded = true;
        declaration(context);
        _isDiscarded = outer;
    }

    private void versionDeclaration(Context context) {
        advance;
        if (accept(Token.Kind.assign)) {
            if (!_isDiscarded && _token.isName)
                _syntax.versions.define(_token.identifier);
            advance;
            return expect(Token.Kind.semicolon);
        }
        expect(Token.Kind.parenOpen);
        const isTaken = _token.kind == Token.Kind.identifier
            && _syntax.versions.has(_token.identifier);
        advance;
        expect(Token.Kind.parenClose);
        branches(context, isTaken);
    }

    private void branches(Context context, in bool isTaken) {
        if (isTaken)
            blockOrDeclaration(context);
        else
            skipped(context);
        if (!accept(Keyword.else_))
            return;
        if (isTaken)
            skipped(context);
        else
            blockOrDeclaration(context);
    }

    private void staticIf(Context context) {
        advance;
        const start = _token.start;
        skipParentheses;
        const outer = context.condition;
        context.condition =
            _syntax.conditions.put(Condition(start, /*isElse*/ false, outer));
        blockOrDeclaration(context);
        if (!accept(Keyword.else_))
            return;
        context.condition =
            _syntax.conditions.put(Condition(start, /*isElse*/ true, outer));
        blockOrDeclaration(context);
    }

    private void importDeclaration(in Context context) {
        // `import a.b, c = d, e: x, y = z;`
        do {
            advance;
            const import_ = importedModule(context);
            const index = _isDiscarded
                ? ImportIndex.init
                : _syntax.imports.put(import_);
            if (_token == Token.Kind.colon)
                return bindings(context, index, import_.isPublic);
        } while (_token == Token.Kind.comma);
        expect(Token.Kind.semicolon);
    }

    // `a.b` or `c = a.b`, and whether a `:` follows it.
    private Import importedModule(in Context context) {
        Import import_ = {
            start: _token.start,
            isPublic: context.isPublicImport,
            isOpen: true,
            condition: context.condition,
            firstPart: _syntax.paths.length,
        };
        do {
            const part = _token;
            advance;
            if (accept(Token.Kind.assign)) {
                // The name before it is one for the module.
                declare(context, part.identifier, import_.start);
                import_.isOpen = false;
                _syntax.paths.put(_token.identifier);
                advance;
            } else
                _syntax.paths.put(part.identifier);
        } while (accept(Token.Kind.dot));
        import_.numParts = _syntax.paths.length - import_.firstPart;
        import_.isOpen = import_.isOpen && _token != Token.Kind.colon;
        return import_;
    }

    private void bindings(
        in Context context,
        in ImportIndex import_,
        in bool isPublic,
    ) {
        do {
            advance;
            const name = _token;
            advance;
            const isRenamed = accept(Token.Kind.assign);
            const importedName =
                isRenamed ? _token.identifier : name.identifier;
            if (isRenamed)
                advance;
            if (_isDiscarded || _validity == Validity.invalid)
                continue;
            const Declaration declaration = {
                visibility: isPublic
                    ? Visibility.public_
                    : Visibility.private_,
                name: _syntax.nameOf(name.identifier),
                start: name.start,
                condition: context.condition,
                import_: import_,
                importedName: _syntax.nameOf(importedName),
                isLocal: _isLocal,
            };
            if (_isLocal)
                _syntax.declarations.put(declaration);
            else
                _syntax.declare(declaration);
        } while (_token == Token.Kind.comma);
        expect(Token.Kind.semicolon);
    }

    private void declare(
        in Context context,
        in IdentifierNumber identifier,
        in uint start,
    ) {
        if (_isDiscarded)
            return;
        const Declaration declaration = {
            visibility: context.visibility,
            name: _syntax.nameOf(identifier),
            start: start,
            condition: context.condition,
            hasOuterAttributes: context.hasAttributes,
        };
        _syntax.declare(declaration);
    }

    private void aliasDeclaration(in Context context) {
        const start = _token.start;
        advance;
        const name = _token;
        const end = _lexer.position;
        advance;
        if (name.isName && (_token == Token.Kind.assign
                || _token == Token.Kind.parenOpen)) {
            declare(context, name.identifier, start);
            return skipTo(Token.Kind.semicolon);
        }
        // `alias Type name;`
        _token = name;
        _lexer.moveTo(end);
        functionOrVariables(context, start);
    }

    private void enumDeclaration(in Context context) {
        const start = _token.start;
        advance;
        if (_token == Token.Kind.braceOpen || _token == Token.Kind.colon) {
            while (_token != Token.Kind.braceOpen && _token != Token.Kind.end)
                advance;
            return anonymousMembers(context, start);
        }
        const name = _token;
        const end = _lexer.position;
        advance;
        if (name.isName) with (Token.Kind) switch (_token.kind) {
            case assign, parenOpen:
                declare(context, name.identifier, start);
                return skipTo(semicolon);
            case braceOpen, colon, semicolon:
                declare(context, name.identifier, start);
                return skipToBlock;
            default:
        }
        // `enum Type name = value;`
        _token = name;
        _lexer.moveTo(end);
        functionOrVariables(context, start);
    }

    // The members of an `enum` with no name are names of the module.
    private void anonymousMembers(in Context context, in uint start) {
        size_t depth;
        bool isName = true;
        advance;
        while (_token != Token.Kind.braceClose || depth != 0) {
            with (Token.Kind) switch (_token.kind) {
                case end:
                    return fail;
                case parenOpen, bracketOpen, braceOpen:
                    ++depth;
                    break;
                case parenClose, bracketClose, braceClose:
                    --depth;
                    break;
                case comma:
                    isName = depth == 0;
                    break;
                case identifier:
                    if (isName && _token.isName)
                        declare(context, _token.identifier, start);
                    isName = false;
                    break;
                default:
            }
            advance;
        }
        advance;
    }

    // A declaration whose name follows a keyword and that has a block.
    private void named(in Context context, in uint start) {
        advance;
        if (_token.isName)
            declare(context, _token.identifier, start);
        else if (_token != Token.Kind.braceOpen)
            // The members of an aggregate with no name are names of the
            // module, which D does not permit.
            return fail;
        skipToBlock;
    }

    // Moves after the first block, or after a `;` if it comes first.
    private void skipToBlock() {
        while (_token != Token.Kind.braceOpen) {
            if (_token == Token.Kind.end)
                return fail;
            if (accept(Token.Kind.semicolon))
                return;
            if (_token == Token.Kind.parenOpen)
                skipParentheses;
            else
                advance;
        }
        skipBlock;
    }

    // Moves after the next `kind` that is in no parentheses and no block.
    private void skipTo(in Token.Kind kind) {
        while (_token != kind) {
            if (_token == Token.Kind.end)
                return fail;
            if (_token == Token.Kind.braceOpen)
                skipBlock;
            else if (_token == Token.Kind.parenOpen)
                skipParentheses;
            else
                advance;
        }
        advance;
    }

    // A function, or variables. Its name is the first one in no parentheses
    // that is not a part of a type: `(`, `=`, `;` or `,` follows it.
    private void functionOrVariables(in Context context, in uint start) {
        size_t numOpen;
        // Whether the text is in the value of a variable.
        bool isValue;
        bool isFunction;
        Token previous;
        // Whether `previous` is a part of another name, as `B` in `A!B`.
        bool isJoined;
        while (true) {
            const isOutside = numOpen == 0;
            const isPart = isValue || isFunction || !isOutside;
            const endsName = _token == Token.Kind.parenOpen
                || _token == Token.Kind.assign
                || _token == Token.Kind.semicolon
                || _token == Token.Kind.comma;
            if (previous.isName && !isJoined && !isPart && endsName) {
                declare(context, previous.identifier, start);
                isFunction = _token == Token.Kind.parenOpen;
            }
            isJoined = previous == Token.Kind.bang
                || previous == Token.Kind.dot;
            previous = _token;
            with (Token.Kind) switch (_token.kind) {
                case end, braceClose:
                    return fail;
                case parenOpen, bracketOpen:
                    ++numOpen;
                    break;
                case parenClose, bracketClose:
                    if (numOpen-- == 0)
                        return fail;
                    break;
                case assign, arrow:
                    isValue = isValue || isOutside;
                    break;
                case comma:
                    isValue = isValue && !isOutside;
                    break;
                case semicolon:
                    if (isOutside)
                        return advance;
                    break;
                case braceOpen:
                    skipBlock;
                    if (isOutside && !isValue && _token != Keyword.do_
                            && _token != Keyword.in_ && _token != Keyword.out_)
                        return;
                    continue;
                default:
            }
            advance;
        }
    }
}
