module snakebite.frontends.syntax.attributes;


// The attributes that a source declares itself, such as `@a`, `@b!int(1)` and
// `@(c, 2)`, and the message of a `deprecated`.
//
// Such an attribute is before the declaration or after the parameters of a
// function, and its nodes cannot be in the middle of those of the declaration.
// So the parser goes past the text of it, and reads that when it has the
// declaration.
private:


import snakebite.frontends.syntax.lexer: Lexer;
import snakebite.frontends.syntax.numbers:
    AttributeIndex, IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation:
    FunctionAttributes, Node, UserAttribute;
import snakebite.frontends.syntax.token: Keyword, Token;


// The text of an attribute that the parser went past and did not read yet.
package struct PendingAttribute {
    // The byte after its `@`, or after the `(` of a `deprecated(...)`.
    private uint _start;
    // The byte after its text.
    private uint _end;
    // The attribute that gets the node, or none: a parameter and a member of
    // an enum have the node in their own one, and the module does not have
    // what is in a branch of a `version` that is not taken.
    private AttributeIndex _attribute;
    private Node.AttributeForm _form;
}


// Goes past the attribute whose `@` is before the token, and adds it to
// `attributes`, the ones of one declaration.
package void passUserAttribute(
    ref Parser parser,
    ref FunctionAttributes attributes,
    in Node.AttributeForm form = Node.AttributeForm.user,
) @safe {
    const start = parser.token.start;
    const before = attributes.lastUser.isNone
        ? parser.outerAttributes.lastUser
        : attributes.lastUser;
    if (!skipAttribute(parser))
        return;
    attributes.lastUser =
        parser.syntax.addAttribute(UserAttribute(before: before));
    addPending(
        parser,
        start,
        parser.token.start,
        attributes.lastUser,
        form,
    );
}


private void addPending(
    ref Parser parser,
    in uint start,
    in uint end,
    in AttributeIndex attribute,
    in Node.AttributeForm form,
) @safe {
    const counted = parser.isDiscarded ? AttributeIndex.init : attribute;
    parser.pendingAttributes.put(PendingAttribute(start, end, counted, form));
}


// Goes past the attributes at the position of a parameter or of a member of an
// enum, whose node gets them. Returns whether there is one.
package bool passOwnAttributes(
    ref Parser parser,
    in Node.AttributeForm form,
) @safe {
    import snakebite.frontends.syntax.functions: isKnownAttribute;

    if (parser.token != Token.Kind.at_)
        return false;
    while (parser.accept(Token.Kind.at_)) {
        // dmd: "attribute for function parameter is not supported".
        if (isKnownAttribute(parser.token)) {
            parser.fail;
            return false;
        }
        const start = parser.token.start;
        if (!skipAttribute(parser))
            return false;
        addPending(
            parser,
            start,
            parser.token.start,
            AttributeIndex.init,
            form,
        );
    }
    // dmd: "variadic parameter cannot have user-defined attributes".
    if (parser.token == Token.Kind.ellipsis)
        parser.fail;
    return true;
}


// Goes past the message of a `deprecated`, whose `(` is at the position.
package void passMessage(ref Parser parser) @safe {
    const start = parser.token.end;
    parser.skipGroup;
    addPending(
        parser,
        start,
        parser.token.start,
        parser.syntax.addAttribute(UserAttribute.init),
        Node.AttributeForm.message,
    );
}


// Whether an attribute that the parser went past since there were `numBefore`
// of them has a name for which `isSearched` is true.
package bool hasPassedName(
    ref Parser parser,
    in uint numBefore,
    scope bool delegate(in IdentifierNumber name) @safe isSearched,
) @safe {
    foreach (i; numBefore .. parser.pendingAttributes.length) {
        const pending = parser.pendingAttributes[i];
        // `auto`: it goes over the text.
        auto lexer = parser.lexerAfterToken;
        lexer.moveTo(pending._start);
        // `auto`: it goes to the end of the attribute.
        auto token = lexer.next;
        while (token.start < pending._end) {
            if (token.isName && isSearched(token.identifier))
                return true;
            token = lexer.next;
        }
    }
    return false;
}


// Reads the attributes that the parser went past since there were `numBefore`
// of them, as nodes at the end, and goes back to the position.
package void readPassedAttributes(ref Parser parser, in uint numBefore) @safe {
    if (parser.pendingAttributes.length == numBefore)
        return;
    const next = parser.token.start;
    foreach (i; numBefore .. parser.pendingAttributes.length) {
        if (parser.isInvalid)
            break;
        const pending = parser.pendingAttributes[i];
        parser.moveTo(pending._start);
        const node = parser.nextNode;
        readAttribute(parser, pending._form);
        if (pending._attribute.isNone)
            continue;
        // `auto`: it gets its place.
        auto attribute = parser.syntax.attribute(pending._attribute);
        attribute.node = node;
        attribute.template_ = parser.templatePosition.template_;
        attribute.condition = parser.moduleCondition;
        parser.syntax.setAttribute(pending._attribute, attribute);
    }
    parser.pendingAttributes.truncate(numBefore);
    if (!parser.isInvalid)
        parser.moveTo(next);
}


private void readAttribute(ref Parser parser, in Node.AttributeForm form)
    @safe
{
    const attribute = parser.open(Node.ofAttribute(form));
    const isMessage = form == Node.AttributeForm.message;
    if (isMessage) {
        parser.wholeAssignment;
        parser.expect(Token.Kind.parenClose);
    } else if (parser.accept(Token.Kind.parenOpen)) {
        // dmd: "empty attribute list is not allowed".
        if (parser.token == Token.Kind.parenClose)
            return parser.fail;
        while (!parser.isInvalid && parser.token != Token.Kind.parenClose) {
            parser.typeOrAssignment;
            if (parser.token != Token.Kind.parenClose)
                parser.expect(Token.Kind.comma);
        }
    } else
        parser.wholeAttribute;
    if (!parser.isInvalid)
        parser.close(attribute);
}


// Whether `lexer` could go past the attribute whose first token after the `@` is
// `next`. `next` gets the token after the attribute.
package bool skipAttribute(ref Lexer lexer, ref Token next) @safe {
    if (next.isName) {
        next = lexer.next;
        if (next == Token.Kind.bang) {
            next = lexer.next;
            if (next == Token.Kind.parenOpen && !lexer.skipGroup)
                return false;
            next = lexer.next;
        }
        if (next != Token.Kind.parenOpen)
            return true;
    }
    if (next == Token.Kind.parenOpen && !lexer.skipGroup)
        return false;
    next = lexer.next;
    return true;
}


private bool skipAttribute(ref Parser parser) @safe {
    // `auto`: it moves.
    auto lexer = parser.lexerAfterToken;
    // Not `auto`, which is `const` here: it moves too.
    Token next = parser.token;
    if (!skipAttribute(lexer, next)) {
        parser.fail;
        return false;
    }
    parser.moveTo(next.start);
    return !parser.isInvalid;
}
