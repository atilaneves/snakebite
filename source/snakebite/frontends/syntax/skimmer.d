module snakebite.frontends.syntax.skimmer;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.lexer: Lexer;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, GroupIndex, IdentifierNumber, ImportIndex;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation:
    AttributeGroup, Condition, Declaration, Import, Representation,
    Visibility;
import snakebite.frontends.syntax.token: Keyword, Token;
import snakebite.frontends.syntax.tokenreader: TokenReader;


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
    // `auto`: it goes over the text.
    auto skimmer = Skimmer(TokenReader(syntax, identifiers));
    skimmer.advance;
    skimmer.declarations(Skimmer.Context.init, Token.Kind.end);
    return skimmer.validity;
}


// Moves `lexer` from the start of a declaration to the byte after it.
package Validity skipDeclaration(Representation* syntax, ref Lexer lexer)
    @safe
{
    // `auto`: it goes over the text.
    auto skimmer = Skimmer(TokenReader(syntax, lexer));
    skimmer._isDiscarded = true;
    return skimmer.readOne(lexer);
}


// Reads the import declaration at the start of the text of `lexer`, and moves
// `lexer` after it. The names that it binds are declared in the module, which
// has them when `condition` is true.
package Validity readImport(
    Representation* syntax,
    ref Lexer lexer,
    in ConditionIndex condition,
) @safe {
    // `auto`: it goes over the text.
    auto skimmer = Skimmer(TokenReader(syntax, lexer));
    return skimmer.readOne(lexer, condition);
}


// As `readImport`, for an import in a template. The names that it binds are
// the last ones of `Representation.declarations`, but not names of the module.
package Validity readLocalImport(Representation* syntax, ref Lexer lexer)
    @safe
{
    // `auto`: it goes over the text.
    auto skimmer = Skimmer(TokenReader(syntax, lexer));
    skimmer._isLocal = true;
    return skimmer.readOne(lexer);
}


private struct Skimmer {
    @safe:

    private TokenReader _tokens;
    alias _tokens this;

    // Whether the text is in a branch of a `version` that is not taken.
    private bool _isDiscarded;
    // Whether the text is in a template: its names are not of the module.
    private bool _isLocal;

    // What the text around a declaration says of it.
    private static struct Context {
        private Visibility _visibility;
        private ConditionIndex _condition;
        // An import is private unless the source says `public`.
        private bool _isPublicImport;
        // The attributes that the text around the declaration has, or none.
        private GroupIndex _group;
        // Whether the declaration itself has an attribute that is not a
        // visibility.
        private bool _hasAttributes;
    }

    // Reads the declaration at the start of the text, and moves `lexer` after
    // it.
    private Validity readOne(
        ref Lexer lexer,
        in ConditionIndex condition = ConditionIndex.init,
    ) {
        advance;
        // `auto`: an attribute can change it.
        auto context = Context(_condition: condition);
        declaration(context);
        lexer.moveTo(previousEnd);
        return validity;
    }

    // Moves after the parentheses that the token opens.
    private void skipParentheses() {
        size_t depth;
        do {
            if (token == Token.Kind.parenOpen)
                ++depth;
            else if (token == Token.Kind.parenClose)
                --depth;
            else if (token == Token.Kind.braceOpen) {
                skipBlock;
                continue;
            } else if (token == Token.Kind.end)
                return fail;
            advance;
        } while (depth != 0);
    }

    private void skipOptionalParentheses() {
        if (token == Token.Kind.parenOpen)
            skipParentheses;
    }

    // The declarations up to the token `end`, which stays the token.
    private void declarations(Context context, in Token.Kind end) {
        while (token != end) {
            if (token == Token.Kind.end || token == Token.Kind.braceClose)
                return fail;
            declaration(context);
        }
    }

    // One declaration. An attribute with `:` after it changes `context`.
    private void declaration(ref Context context) {
        // A function starts with its attributes.
        const functionStart = token.start;
        // `auto`: the attributes of the declaration change it.
        auto own = context;
        while (true) {
            const attribute = token;
            const hadAttributes = own._hasAttributes;
            if (!acceptAttribute(own))
                break;
            if (accept(Token.Kind.colon)) {
                context._visibility = own._visibility;
                context._isPublicImport = own._isPublicImport;
                context._group = grouped(own, functionStart)._group;
                return;
            }
            // `static` is an attribute too, but not of a declaration that
            // the compile runs.
            if (attribute == Keyword.static_)
                own._hasAttributes = hadAttributes || token != Keyword.if_;
            if (attribute == Keyword.static_ && token == Keyword.if_)
                return staticIf(grouped(own, functionStart));
            if (attribute == Keyword.static_ && (token == Keyword.foreach_
                    || token == Keyword.foreach_reverse_)) {
                hideNames;
                advance;
                skipParentheses;
                return skipped(own);
            }
            if (token == Token.Kind.semicolon)
                return advance;
        }
        if (token == Token.Kind.braceOpen)
            return block(grouped(own, functionStart));
        if (!token.isKeyword)
            return functionOrVariables(own, functionStart);

        const start = token.start;
        with (Keyword) switch (token.keyword) {
            case import_:
                return importDeclaration(own);
            case version_:
                return versionDeclaration(grouped(own, functionStart));
            case debug_:
                advance;
                skipOptionalParentheses;
                if (accept(Token.Kind.assign))
                    return skipTo(Token.Kind.semicolon);
                return branches(
                    grouped(own, functionStart),
                    /*isTaken*/ false,
                );
            case alias_:
                return aliasDeclaration(own);
            case enum_:
                return enumDeclaration(own);
            case mixin_:
                advance;
                if (token == template_)
                    return named(grouped(own, functionStart), start);
                const isText = token == Token.Kind.parenOpen;
                skipOptionalParentheses;
                // The text can be the type of a function or a variable.
                if (isText && token != Token.Kind.semicolon)
                    return functionOrVariables(own, functionStart);
                hideNames;
                return skipTo(Token.Kind.semicolon);
            case template_, struct_, class_, union_, interface_:
                return named(grouped(own, functionStart), start);
            case unittest_:
                advance;
                return token == Token.Kind.braceOpen ? skipBlock : fail;
            default:
                return functionOrVariables(own, functionStart);
        }
    }

    // `own` for what the text with the attributes of `own` has: they start at
    // the byte `start`.
    private Context grouped(Context own, in uint start) {
        if (own._hasAttributes && !_isDiscarded && !isInvalid)
            own._group = addGroup(AttributeGroup(start, own._group));
        own._hasAttributes = false;
        return own;
    }

    // The declaration can declare names that nothing knows.
    private void hideNames() {
        if (!_isDiscarded)
            hasHiddenNames = true;
    }

    // Accepts an attribute, which is not the start of a type.
    private bool acceptAttribute(ref Context context) {
        if (accept(Token.Kind.at_)) {
            // `@name`, `@name(...)`, `@name!(...)(...)` or `@(...)`.
            if (token.kind == Token.Kind.identifier)
                advance;
            while (accept(Token.Kind.dot))
                advance;
            if (accept(Token.Kind.bang) && token != Token.Kind.parenOpen)
                advance;
            while (token == Token.Kind.parenOpen)
                skipParentheses;
            context._hasAttributes = true;
            return true;
        }
        if (!token.isKeyword)
            return false;
        with (Keyword) switch (token.keyword) {
            case public_, export_:
                context._visibility = Visibility.public_;
                context._isPublicImport = true;
                advance;
                return true;
            case private_, protected_:
                context._visibility = Visibility.private_;
                context._isPublicImport = false;
                advance;
                return true;
            case package_:
                advance;
                context._visibility = token == Token.Kind.parenOpen
                    ? Visibility.namedPackage
                    : Visibility.package_;
                context._isPublicImport = false;
                skipOptionalParentheses;
                return true;
            case extern_, align_, deprecated_, pragma_:
                advance;
                skipOptionalParentheses;
                context._hasAttributes = true;
                return true;
            case const_, immutable_, shared_, inout_: {
                // With parentheses it is a type.
                const start = token;
                advance;
                if (token != Token.Kind.parenOpen) {
                    context._hasAttributes = true;
                    return true;
                }
                backTo(start);
                return false;
            }
            case static_, final_, abstract_, override_, synchronized_, auto_,
                scope_, ref_, pure_, nothrow_, __gshared_:
                advance;
                context._hasAttributes = true;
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
        if (token == Token.Kind.braceOpen)
            block(context);
        else if (!accept(Token.Kind.colon))
            declaration(context);
        else
            declarations(context, Token.Kind.end);
    }

    // A block or a declaration that the module does not have.
    private void skipped(Context context) {
        if (token == Token.Kind.braceOpen)
            return skipBlock;
        const outer = _isDiscarded;
        _isDiscarded = true;
        declaration(context);
        _isDiscarded = outer;
    }

    private void versionDeclaration(Context context) {
        advance;
        if (accept(Token.Kind.assign)) {
            if (!_isDiscarded && token.isName)
                defineVersion(token.identifier);
            advance;
            return expect(Token.Kind.semicolon);
        }
        expect(Token.Kind.parenOpen);
        const isTaken = token.kind == Token.Kind.identifier
            && hasVersion(token.identifier);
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
        const start = token.start;
        skipParentheses;
        const outer = context._condition;
        context._condition =
            addCondition(Condition(start: start, outer: outer));
        blockOrDeclaration(context);
        if (!accept(Keyword.else_))
            return;
        context._condition =
            addCondition(Condition(start: start, isElse: true, outer: outer));
        blockOrDeclaration(context);
    }

    private void importDeclaration(in Context context) {
        // `import a.b, c = d, e: x, y = z;`
        do {
            advance;
            const import_ = importedModule(context);
            if (isInvalid)
                return;
            const index = _isDiscarded ? ImportIndex.init : addImport(import_);
            if (token == Token.Kind.colon)
                return bindings(context, index, import_.isPublic);
        } while (token == Token.Kind.comma);
        expect(Token.Kind.semicolon);
    }

    // `a.b` or `c = a.b`, and whether a `:` follows it.
    private Import importedModule(in Context context) {
        // `auto`: the loop below gives it its parts.
        auto import_ = Import(
            start: token.start,
            isPublic: context._isPublicImport,
            isOpen: true,
            isLocal: _isLocal,
            condition: context._condition,
        );
        void addPart(in IdentifierNumber part) {
            if (isInvalid)
                return;
            const numBefore = addPathPart(part);
            if (import_.numParts++ == 0)
                import_.firstPart = numBefore;
        }
        do {
            const part = token;
            expectName;
            if (accept(Token.Kind.assign)) {
                // The name before it is one for the module.
                if (!_isLocal && !isInvalid)
                    declareName(context, part.identifier, import_.start);
                import_.isOpen = false;
                import_.isRenamed = true;
                const first = token;
                expectName;
                addPart(first.identifier);
            } else
                addPart(part.identifier);
        } while (accept(Token.Kind.dot));
        import_.isOpen = import_.isOpen && token != Token.Kind.colon;
        return import_;
    }

    // Goes past a name of a module or of a declaration.
    private void expectName() {
        if (token == Token.Kind.foreignIdentifier)
            notImplementedAt(
                token.start,
                "an identifier with a character that is not ASCII",
            );
        if (!token.isName)
            return fail;
        advance;
    }

    private void bindings(
        in Context context,
        in ImportIndex import_,
        in bool isPublic,
    ) {
        do {
            advance;
            const name = token;
            expectName;
            const isRenamed = accept(Token.Kind.assign);
            const imported = isRenamed ? token : name;
            if (isRenamed)
                expectName;
            if (_isDiscarded || isInvalid)
                continue;
            const declaration = Declaration(
                visibility: isPublic ? Visibility.public_ : Visibility.private_,
                name: nameOf(name.identifier),
                start: name.start,
                condition: context._condition,
                import_: import_,
                importedName: nameOf(imported.identifier),
                isLocal: _isLocal,
            );
            if (_isLocal)
                addDeclaration(declaration);
            else
                declare(declaration);
        } while (token == Token.Kind.comma);
        expect(Token.Kind.semicolon);
    }

    private void declareName(
        in Context context,
        in IdentifierNumber identifier,
        in uint start,
    ) {
        if (_isDiscarded)
            return;
        const declaration = Declaration(
            visibility: context._visibility,
            name: nameOf(identifier),
            start: start,
            condition: context._condition,
            group: context._group,
        );
        declare(declaration);
    }

    private void aliasDeclaration(in Context context) {
        const start = token.start;
        advance;
        const name = token;
        advance;
        if (name.isName && (token == Token.Kind.assign
                || token == Token.Kind.parenOpen)) {
            declareName(context, name.identifier, start);
            return skipTo(Token.Kind.semicolon);
        }
        // `alias Type name;`
        backTo(name);
        functionOrVariables(context, start);
    }

    private void enumDeclaration(in Context context) {
        const start = token.start;
        advance;
        if (token == Token.Kind.braceOpen || token == Token.Kind.colon) {
            while (token != Token.Kind.braceOpen && token != Token.Kind.end)
                advance;
            return anonymousMembers(context, start);
        }
        const name = token;
        advance;
        if (name.isName) with (Token.Kind) switch (token.kind) {
            case assign:
                declareName(context, name.identifier, start);
                return skipTo(semicolon);
            case braceOpen, colon, semicolon:
                declareName(context, name.identifier, start);
                return skipToBlock;
            default:
        }
        // `enum Type name = value;`, `enum name(T) = value;` or
        // `enum name() { }`, which is a function.
        backTo(name);
        functionOrVariables(context, start);
    }

    // The members of an `enum` with no name are names of the module.
    private void anonymousMembers(in Context context, in uint start) {
        size_t depth;
        // `auto`: the tokens change it.
        auto isName = true;
        advance;
        while (token != Token.Kind.braceClose || depth != 0) {
            with (Token.Kind) switch (token.kind) {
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
                    if (isName && token.isName)
                        declareName(context, token.identifier, start);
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
        if (token.isName)
            declareName(context, token.identifier, start);
        else if (token != Token.Kind.braceOpen)
            // The members of an aggregate with no name are names of the
            // module, which D does not permit.
            return fail;
        skipToBlock;
    }

    // Moves after the first block, or after a `;` if it comes first.
    private void skipToBlock() {
        while (token != Token.Kind.braceOpen) {
            if (token == Token.Kind.end)
                return fail;
            if (accept(Token.Kind.semicolon))
                return;
            if (token == Token.Kind.parenOpen)
                skipParentheses;
            else
                advance;
        }
        skipBlock;
    }

    // Moves after the next `kind` that is in no parentheses and no block.
    private void skipTo(in Token.Kind kind) {
        while (token != kind) {
            if (token == Token.Kind.end)
                return fail;
            if (token == Token.Kind.braceOpen)
                skipBlock;
            else if (token == Token.Kind.parenOpen)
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
            const endsName = token == Token.Kind.parenOpen
                || token == Token.Kind.assign
                || token == Token.Kind.semicolon
                || token == Token.Kind.comma;
            if (previous.isName && !isJoined && !isPart && endsName) {
                declareName(context, previous.identifier, start);
                isFunction = token == Token.Kind.parenOpen;
            }
            isJoined = previous == Token.Kind.bang
                || previous == Token.Kind.dot;
            previous = token;
            with (Token.Kind) switch (token.kind) {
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
                    if (isOutside && !isValue && token != Keyword.do_
                            && token != Keyword.in_ && token != Keyword.out_)
                        return;
                    continue;
                default:
            }
            advance;
        }
    }
}
