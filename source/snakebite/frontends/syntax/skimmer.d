module snakebite.frontends.syntax.skimmer;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.lexer: Lexer;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, GroupIndex, IdentifierNumber, ImportIndex, NameIndex;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation:
    AttributeGroup, Condition, Declaration, Import, Representation,
    Visibility;
import snakebite.frontends.syntax.token: Keyword, Token;
import snakebite.frontends.syntax.tokenreader: TokenReader;
import snakebite.frontends.syntax.versions: Versions;
import std.typecons: Nullable;


// Skims the module of `syntax`, a module that the program imports. `syntax`
// gets the name and the place of each declaration, and the imports. Nothing
// else of the declarations is read: a block that makes a scope of its own,
// such as the body of a template, is only passed over.
//
// Nothing looks here for the characters that the parser stops at: the file of a
// library was compiled before.
package(snakebite.frontends) Validity skim(
    Representation* syntax,
    Identifiers* identifiers,
) @safe {
    // `auto`: it goes over the text.
    auto skimmer = Skimmer(TokenReader(syntax, identifiers));
    skimmer.advance;
    skimmer.readModuleName;
    skimmer.declarations(Skimmer.Context.init);
    if (skimmer.token != Token.Kind.end)
        skimmer.fail;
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
// `lexer` after it. The names that it binds are declared in the module.
// `visibility` is the one that the text around it gives, or null, and
// `condition` is the innermost condition around it, or none. The module does
// not have the import when `isDiscarded`.
package Validity readImport(
    Representation* syntax,
    ref Lexer lexer,
    in Nullable!Visibility visibility,
    in ConditionIndex condition,
    in bool isDiscarded,
) @safe {
    // `auto`: it goes over the text.
    auto skimmer = Skimmer(TokenReader(syntax, lexer));
    skimmer._isDiscarded = isDiscarded;
    const Skimmer.Context context = {
        _visibility: visibility,
        _condition: condition,
    };
    return skimmer.readOne(lexer, context);
}


// As `readImport`, for an import in a template. The names that it binds are
// the last ones of `Representation.declarations`, but not names of the module.
package Validity readLocalImport(
    Representation* syntax,
    ref Lexer lexer,
    in bool isDiscarded,
) @safe {
    // `auto`: it goes over the text.
    auto skimmer = Skimmer(TokenReader(syntax, lexer));
    skimmer._isLocal = true;
    skimmer._isDiscarded = isDiscarded;
    return skimmer.readOne(lexer);
}


// The visibility that the keyword `token` gives, or null. `package` can have a
// name after it.
package Nullable!Visibility visibilityOf(in Token token)
    @safe @nogc nothrow pure
{
    alias Result = Nullable!Visibility;

    if (!token.isKeyword)
        return Result.init;
    with (Keyword) switch (token.keyword) {
        case public_, export_:
            return Result(Visibility.public_);
        case private_:
            return Result(Visibility.private_);
        case protected_:
            return Result(Visibility.protected_);
        case package_:
            return Result(Visibility.package_);
        default:
            return Result.init;
    }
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
        // Null when nothing says one: then an import is private, and another
        // declaration is public.
        private Nullable!Visibility _visibility;
        private ConditionIndex _condition;
        // The attributes that the text around the declaration has, or none.
        private GroupIndex _group;
        // Whether the declaration itself has an attribute that is not a
        // visibility.
        private bool _hasAttributes;
        // Whether it has one that starts with `@`.
        private bool _hasNamedAttributes;

        // That of the names that an import binds.
        private Visibility importVisibility() const @nogc nothrow pure {
            return _visibility.get(Visibility.private_);
        }
    }

    // Reads the declaration at the start of the text, and moves `lexer` after
    // it.
    private Validity readOne(
        ref Lexer lexer,
        Context context = Context.init,
    ) {
        advance;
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

    // The declarations up to a `}` or the end of the text, which stays the token.
    private void declarations(Context context) {
        while (token != Token.Kind.braceClose && token != Token.Kind.end)
            declaration(context);
    }

    // One declaration. An attribute with `:` after it changes `context`.
    private void declaration(ref Context context) {
        // A function starts with its attributes.
        const functionStart = token.start;
        // `auto`: the attributes of the declaration change it.
        auto own = context;
        // Whether the last attribute is `static`.
        bool isStatic;
        while (true) {
            const attribute = token;
            const hadAttributes = own._hasAttributes;
            if (!acceptAttribute(own))
                break;
            if (accept(Token.Kind.colon)) {
                context._visibility = own._visibility;
                context._group = grouped(own, functionStart)._group;
                return;
            }
            isStatic = attribute == Keyword.static_;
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
                return importDeclaration(own, isStatic);
            case version_, debug_:
                return versionDeclaration(grouped(own, functionStart));
            case alias_:
                return aliasDeclaration(own);
            case enum_:
                // Only `__traits(getAttributes)` can ask for its attributes.
                return enumDeclaration(own._hasNamedAttributes
                    ? grouped(own, functionStart)
                    : own);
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
        own._hasNamedAttributes = false;
        return own;
    }

    // The declaration can declare names that nothing knows.
    private void hideNames() {
        if (!_isDiscarded)
            hasHiddenNames = true;
    }

    // Moves after `@name`, `@name(...)`, `@name!(...)(...)`, `@(...)` or an
    // attribute with one other token.
    private void skipNamedAttribute() {
        advance;
        if (token != Token.Kind.parenOpen) {
            const canHaveArguments = token.isName;
            advance;
            if (!canHaveArguments)
                return;
            if (accept(Token.Kind.bang)) {
                if (token == Token.Kind.parenOpen)
                    skipParentheses;
                else
                    advance;
            }
        }
        skipOptionalParentheses;
    }

    // Accepts an attribute, which is not the start of a type.
    private bool acceptAttribute(ref Context context) {
        if (token == Token.Kind.at_) {
            skipNamedAttribute;
            context._hasAttributes = true;
            context._hasNamedAttributes = true;
            return true;
        }
        if (!token.isKeyword)
            return false;
        const visibility = visibilityOf(token);
        if (!visibility.isNull) {
            context._visibility = visibility;
            const start = token.start;
            advance;
            if (token == Token.Kind.parenOpen
                    && visibility.get == Visibility.package_) {
                context._visibility = readNamedPackage;
                if (context._visibility.isNull && !isInvalid)
                    notImplementedAt(start, "a package that is not around");
            }
            return true;
        }
        with (Keyword) switch (token.keyword) {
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
        declarations(context);
        expect(Token.Kind.braceClose);
    }

    private void blockOrDeclaration(Context context) {
        if (token == Token.Kind.braceOpen)
            block(context);
        else if (!accept(Token.Kind.colon))
            declaration(context);
        else
            declarations(context);
    }

    // A block or a declaration that the module does not have.
    private void skipped(Context context) {
        if (token == Token.Kind.braceOpen)
            return skipBlock;
        const outer = _isDiscarded;
        _isDiscarded = true;
        blockOrDeclaration(context);
        _isDiscarded = outer;
    }

    private void versionDeclaration(Context context) {
        const isDebug = token == Keyword.debug_;
        const kind = isDebug ? Versions.Kind.debug_ : Versions.Kind.version_;
        advance;
        if (accept(Token.Kind.assign)) {
            // The file of a library has no error.
            if (!_isDiscarded && token.isName)
                defineVersion(kind, token.identifier);
            return endOfDefinition;
        }
        if (isDebug && token != Token.Kind.parenOpen)
            return branches(context, this.isDebug);
        expect(Token.Kind.parenOpen);
        // `version(unittest)` and `version(assert)` have a keyword.
        const isTaken = token.kind == Token.Kind.identifier
            && hasVersion(kind, token.identifier);
        advance;
        expect(Token.Kind.parenClose);
        branches(context, isTaken);
    }

    // The rest of `version = identifier;`, from the identifier on.
    private void endOfDefinition() {
        advance;
        expect(Token.Kind.semicolon);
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

    private void importDeclaration(in Context context, in bool isStatic) {
        // `import a.b, c = d, e: x, y = z;`
        do {
            advance;
            const first = token;
            const import_ = importedModule(context, isStatic);
            if (isInvalid)
                return;
            const index = _isDiscarded ? ImportIndex.init : addImport(import_);
            // The name before the `=` is one for the module.
            if (import_.isRenamed && !_isLocal && !_isDiscarded)
                bind(context, index, first, NameIndex.init);
            if (token == Token.Kind.colon)
                return bindings(context, index);
        } while (token == Token.Kind.comma);
        expect(Token.Kind.semicolon);
    }

    // `a.b` or `c = a.b`, and whether a `:` follows it.
    private Import importedModule(in Context context, in bool isStatic) {
        // `auto`: the loop below gives it its parts.
        auto import_ = Import(
            start: token.start,
            // dmd does not search a private import for another module.
            isPublic: context.importVisibility != Visibility.private_,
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
                import_.isRenamed = true;
                const first = token;
                expectName;
                addPart(first.identifier);
            } else
                addPart(part.identifier);
        } while (accept(Token.Kind.dot));
        import_.isSelective = token == Token.Kind.colon;
        import_.namesModule = !import_.isRenamed && !import_.isSelective;
        import_.isOpen = import_.namesModule && !isStatic;
        return import_;
    }

    private void bindings(in Context context, in ImportIndex import_) {
        do {
            advance;
            const name = token;
            expectName;
            const isRenamed = accept(Token.Kind.assign);
            const imported = isRenamed ? token : name;
            if (isRenamed)
                expectName;
            if (!_isDiscarded && !isInvalid)
                bind(context, import_, name, nameOf(imported.identifier));
        } while (token == Token.Kind.comma);
        expect(Token.Kind.semicolon);
    }

    // The import `import_` binds `name` to `importedName` of the module, or to
    // the module itself when that is none.
    private void bind(
        in Context context,
        in ImportIndex import_,
        in Token name,
        in NameIndex importedName,
    ) {
        const declaration = Declaration(
            visibility: context.importVisibility,
            name: nameOf(name.identifier),
            start: name.start,
            condition: context._condition,
            import_: import_,
            importedName: importedName,
            isLocal: _isLocal,
        );
        if (_isLocal)
            addDeclaration(declaration);
        else
            declare(declaration);
    }

    private void declareName(
        in Context context,
        in IdentifierNumber identifier,
        in uint start,
    ) {
        if (_isDiscarded)
            return;
        const declaration = Declaration(
            visibility: context._visibility.get(Visibility.public_),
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
            if (isName && token == Token.Kind.at_) {
                skipNamedAttribute;
                continue;
            }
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
